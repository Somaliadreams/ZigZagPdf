//! Documento PDF: tabla xref, objetos, object streams, streams con filtros y árbol de páginas.
const std = @import("std");
const syn = @import("syntax.zig");
const filters = @import("filters.zig");
const inflate = @import("inflate.zig");
const pinflate = @import("pinflate.zig");
const platform = @import("platform.zig");
const parallel = @import("parallel.zig");
const crypt = @import("crypt.zig");

pub const Obj = syn.Obj;
pub const Dict = syn.Dict;
pub const Ref = syn.Ref;
pub const Stream = syn.Stream;
const Allocator = std.mem.Allocator;

pub const Error = error{ NotPdf, Damaged, OutOfMemory, Encrypted, Unsupported, BadData, PageNotFound };

// Entrada xref compacta, una palabra por objeto:
//   0      libre o ausente
//   impar  en el fichero: desplazamiento = v >> 1
//   par    en el object stream nº (v >> 1) - 1
// La generación no se guarda (se lee del propio objeto) ni el índice dentro del object stream
// (se busca el número en la cabecera del stream, ya descomprimida): así cabe en 32 bits si el
// fichero mide menos de 2 GB, la mitad que antes en ficheros con millones de objetos.
inline fn xFile(off: u64) u64 {
    return (off << 1) | 1;
}
inline fn xStm(stm: u64) u64 {
    return (stm + 1) << 1;
}

/// Tabla xref: u32 por objeto si el fichero mide menos de 2 GB; si no, u64.
pub const XrefTab = struct {
    len: usize = 0,
    wide: bool = false,
    w32: []u32 = &.{},
    w64: []u64 = &.{},

    pub inline fn get(t: *const XrefTab, n: usize) u64 {
        return if (t.wide) t.w64[n] else t.w32[n];
    }
    inline fn put(t: *XrefTab, n: usize, v: u64) void {
        if (t.wide) t.w64[n] = v else t.w32[n] = @intCast(v);
    }
    fn clear(t: *XrefTab) void {
        if (t.wide) @memset(t.w64, 0) else @memset(t.w32, 0);
    }
};

/// Las tablas grandes van directas al sistema: llegan a cero sin pasada de memset y sus páginas
/// solo cuentan cuando se escriben.
const XREF_BIG: usize = 1 << 16;
fn xrefAlloc(gpa: Allocator, comptime T: type, n: usize) ![]T {
    if (n >= XREF_BIG) {
        const s = try @import("heap.zig").page.alloc(T, n);
        if (!@import("heap.zig").pageFreshZero()) @memset(s, 0);
        return s;
    }
    const s = try gpa.alloc(T, n);
    @memset(s, 0);
    return s;
}
fn xrefFree(gpa: Allocator, s: anytype) void {
    if (s.len == 0) return;
    if (s.len >= XREF_BIG) @import("heap.zig").page.free(s) else gpa.free(s);
}

pub const ObjStm = struct {
    data: []u8,
    first: usize,
    nums: []u32,
    offs: []u32,
    alloc_len: usize = 0,
    sorted: bool = false,

    /// Posición del objeto `num` (la primera, si se repite; solo se busca una vez por objeto:
    /// luego manda la caché de objetos).
    fn find(os: *const ObjStm, num: u32) ?usize {
        if (os.sorted) {
            var lo: usize = 0;
            var hi: usize = os.nums.len;
            while (lo < hi) {
                const mid = lo + ((hi - lo) >> 1);
                if (os.nums[mid] < num) lo = mid + 1 else hi = mid;
            }
            if (lo < os.nums.len and os.nums[lo] == num) return lo;
            return null;
        }
        return std.mem.indexOfScalar(u32, os.nums, num);
    }
};

pub const PageInfo = struct {
    ref: Ref,
    dict: Dict,
    media: [4]f64,
    crop: [4]f64,
    rotate: i32,
    user_unit: f64,
    resources: Dict,
    /// Tamaño visible en puntos (con /UserUnit), antes de girar.
    pub fn width(self: PageInfo) f64 {
        return @abs(self.crop[2] - self.crop[0]) * self.user_unit;
    }
    pub fn height(self: PageInfo) f64 {
        return @abs(self.crop[3] - self.crop[1]) * self.user_unit;
    }
};

/// Índice plano de páginas. Los nodos de los que heredan atributos casi nunca cambian de una
/// página a la siguiente: se guardan por tramos.
const PageIndex = struct {
    pages: []u32,
    runs: []AttrRun,

    fn runOf(pi: *const PageIndex, index: usize) ?*const AttrRun {
        // último tramo que empieza en index o antes
        var lo: usize = 0;
        var hi: usize = pi.runs.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (pi.runs[mid].first <= index) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else &pi.runs[lo - 1];
    }
};

/// Tramo de páginas que heredan MediaBox, CropBox, Rotate y Resources de los mismos nodos
/// (0: de ninguno).
const AttrRun = struct { first: u32, m: u32, c: u32, r: u32, res: u32 };

pub const Doc = struct {
    gpa: Allocator,
    file: platform.MappedFile,
    data: []const u8,
    base: usize = 0,
    arena_state: std.heap.ArenaAllocator,
    xref: XrefTab = .{},
    trailer: Dict = .{},
    cache: std.AutoHashMapUnmanaged(u32, Obj) = .empty,
    objstms: std.AutoHashMapUnmanaged(u32, *ObjStm) = .empty,
    /// object streams descomprimidos hasta ahora (para acotar el descenso)
    objstm_loads: usize = 0,
    depth: u32 = 0,
    reconstructed: bool = false,
    crypt: ?*crypt.Crypt = null,
    /// durante load(): nadie guarda todavía punteros a los object streams
    opening: bool = true,
    page_count: usize = 0,
    page_index: ?PageIndex = null,
    pages_root: ?Ref = null,
    /// última búsqueda de un `endstream` (findEndstream): desde dónde << 32 | dónde (o el final, si no hay)
    endstream_hint: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    version: [3]u8 = "1.7".*,

    pub fn arena(self: *Doc) Allocator {
        return self.arena_state.allocator();
    }

    pub fn openFile(gpa: Allocator, path: []const u8) !*Doc {
        const f = try platform.MappedFile.open(gpa, path);
        return openMapped(gpa, f);
    }

    pub fn openMemory(gpa: Allocator, data: []const u8) !*Doc {
        return openMapped(gpa, platform.MappedFile.fromMemory(data));
    }

    fn openMapped(gpa: Allocator, f: platform.MappedFile) !*Doc {
        const d = try gpa.create(Doc);
        d.* = .{ .gpa = gpa, .file = f, .data = f.data, .arena_state = std.heap.ArenaAllocator.init(gpa) };
        errdefer d.close();
        try d.load();
        return d;
    }

    pub fn close(self: *Doc) void {
        const gpa = self.gpa;
        var it = self.objstms.valueIterator();
        while (it.next()) |s| freeObjStm(gpa, s.*);
        self.objstms.deinit(gpa);
        self.cache.deinit(gpa);
        xrefFree(gpa, self.xref.w32);
        xrefFree(gpa, self.xref.w64);
        if (self.page_index) |pi| {
            gpa.free(pi.pages);
            gpa.free(pi.runs);
        }
        if (self.crypt) |c| c.deinit(gpa);
        self.arena_state.deinit();
        self.file.close(gpa);
        gpa.destroy(self);
    }

    // ------------------------------------------------------------ carga

    fn load(self: *Doc) !void {
        const d = self.data;
        if (d.len < 8) return Error.NotPdf;
        const hdr_lim = @min(d.len, 1024);
        if (std.mem.indexOf(u8, d[0..hdr_lim], "%PDF-")) |h| {
            self.base = h;
            if (h + 8 <= d.len) @memcpy(&self.version, d[h + 5 .. h + 8]);
        } else if (std.mem.indexOf(u8, d[0..@min(d.len, 1 << 20)], "%PDF-") == null) {
            return Error.NotPdf;
        }
        var ok = false;
        if (self.findStartxref()) |sx| {
            ok = self.loadXrefChain(sx) catch false;
        }
        // antes de leer nada más: el catálogo o el árbol pueden ir en object streams cifrados
        if (ok) try self.setupCrypt();
        if (ok) ok = self.rootValid();
        if (!ok) try self.reconstruct();
        try self.setupCrypt();
        const tp = std.time.nanoTimestamp();
        try self.initPages();
        self.opening = false;
        if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("initPages {d} ms\n", .{@divTrunc(std.time.nanoTimestamp() - tp, 1000000)});
    }

    fn rootValid(self: *Doc) bool {
        const r = self.trailer.get("Root") orelse return false;
        const root = self.resolve(r);
        const rd = root.getDict() orelse return false;
        const pages = rd.get("Pages") orelse return false;
        return self.resolve(pages).getDict() != null;
    }

    fn findStartxref(self: *Doc) ?u64 {
        const d = self.data;
        var win: usize = 2048;
        while (true) {
            const s = d.len -| win;
            if (std.mem.lastIndexOf(u8, d[s..], "startxref")) |p| {
                var lx = syn.Lexer.init(d[s + p + 9 ..]);
                const t = lx.next();
                if (t == .int and t.int >= 0) return @intCast(t.int);
                return null;
            }
            if (s == 0 or win >= (1 << 20)) return null;
            win *= 8;
        }
    }

    fn ensureXrefSize(self: *Doc, n: usize) !void {
        if (n <= self.xref.len) return;
        if (n > 50_000_000) return Error.Damaged;
        const cap = @min(@as(usize, 50_000_000), @max(n, self.xref.len *| 2));
        const old = self.xref;
        var t = XrefTab{ .len = cap, .wide = self.data.len >= (1 << 31) };
        // (llega a cero de la reserva)
        if (t.wide) {
            t.w64 = try xrefAlloc(self.gpa, u64, cap);
            @memcpy(t.w64[0..old.len], old.w64);
        } else {
            t.w32 = try xrefAlloc(self.gpa, u32, cap);
            @memcpy(t.w32[0..old.len], old.w32);
        }
        xrefFree(self.gpa, old.w32);
        xrefFree(self.gpa, old.w64);
        self.xref = t;
    }

    /// Entrada "en el fichero" (desplazamientos imposibles se quedan en el final del fichero:
    /// fallan igual al leerlos y caben en la tabla).
    inline fn fileEntry(self: *const Doc, off: u64) u64 {
        return xFile(@min(off, self.data.len));
    }
    inline fn stmEntry(stm: u64) u64 {
        // (un número de stream imposible sigue siéndolo: la tabla no pasa de 50 M)
        return xStm(@min(stm, (1 << 31) - 2));
    }

    inline fn setEntry(self: *Doc, num: usize, e: u64) !void {
        if (num >= self.xref.len) try self.ensureXrefSize(@max(num + 1, self.xref.len * 2));
        if (self.xref.get(num) == 0) self.xref.put(num, e);
    }

    fn loadXrefChain(self: *Doc, start: u64) !bool {
        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited.deinit(self.gpa);
        var off: ?u64 = start;
        var first = true;
        var guard: u32 = 0;
        while (off) |o| {
            guard += 1;
            if (guard > 2000) break;
            if ((try visited.getOrPut(self.gpa, o)).found_existing) break;
            const sect = try self.loadXrefSection(o);
            if (sect == null) {
                if (first) return false;
                break;
            }
            const tr = sect.?;
            if (first) {
                self.trailer = tr;
                first = false;
            }
            // Ficheros híbridos: /XRefStm
            if (tr.get("XRefStm")) |xs| {
                if (xs.asInt()) |xo| {
                    if (xo >= 0 and !(try visited.getOrPut(self.gpa, @intCast(xo))).found_existing)
                        _ = self.loadXrefSection(@intCast(xo)) catch null;
                }
            }
            off = null;
            if (tr.get("Prev")) |p| {
                if (p.asInt()) |po| {
                    if (po >= 0) off = @intCast(po);
                }
            }
        }
        return !first;
    }

    /// Carga una sección xref (tabla clásica o xref stream) en `off`. Devuelve su trailer.
    fn loadXrefSection(self: *Doc, off_in: u64) !?Dict {
        // Algunos ficheros cuentan los desplazamientos desde %PDF y no desde el principio.
        const cands = [_]u64{ off_in, off_in + self.base };
        for (cands, 0..) |off, ci| {
            if (ci == 1 and self.base == 0) break;
            if (off >= self.data.len) continue;
            var lx = syn.Lexer.init(self.data);
            lx.pos = @intCast(off);
            const t = lx.next();
            if (t == .keyword and std.mem.eql(u8, t.keyword, "xref")) {
                return try self.loadXrefTable(&lx);
            }
            if (t == .int) {
                const t2 = lx.next();
                const t3 = lx.next();
                if (t2 == .int and t3 == .keyword and std.mem.eql(u8, t3.keyword, "obj")) {
                    return try self.loadXrefStream(@intCast(off));
                }
            }
        }
        return null;
    }

    fn loadXrefTable(self: *Doc, lx: *syn.Lexer) !?Dict {
        const d = self.data;
        const table_start = lx.pos;
        while (true) {
            const t = lx.next();
            if (t == .keyword and std.mem.eql(u8, t.keyword, "trailer")) break;
            if (t != .int) return null;
            const startn = t.int;
            const tc = lx.next();
            if (tc != .int) return null;
            const count = tc.int;
            if (startn < 0 or count < 0 or count > 50_000_000) return null;
            const fin = std.math.add(i64, startn, count) catch return null;
            try self.ensureXrefSize(@intCast(fin));
            // Filas de 20 bytes "oooooooooo ggggg n\r\n"; se analiza con tolerancia.
            var i: i64 = 0;
            while (i < count) : (i += 1) {
                lx.skipWs();
                const p = lx.pos;
                var offv: u64 = 0;
                var genv: u64 = 0;
                var typ: u8 = 0;
                // camino rápido
                if (p + 18 <= d.len and d[p + 10] == ' ' and d[p + 16] == ' ') {
                    var ok = true;
                    for (d[p .. p + 10]) |c| {
                        if (c < '0' or c > '9') {
                            ok = false;
                            break;
                        }
                        offv = offv * 10 + (c - '0');
                    }
                    for (d[p + 11 .. p + 16]) |c| {
                        if (c < '0' or c > '9') {
                            ok = false;
                            break;
                        }
                        genv = genv * 10 + (c - '0');
                    }
                    if (ok) {
                        typ = d[p + 17];
                        lx.pos = p + 18;
                    } else {
                        offv = 0;
                        genv = 0;
                    }
                }
                if (typ == 0) {
                    const a = lx.next();
                    const b = lx.next();
                    const c = lx.next();
                    if (a != .int or b != .int or c != .keyword) return null;
                    offv = @intCast(@max(0, a.int));
                    genv = @intCast(@max(0, b.int));
                    typ = c.keyword[0];
                }
                const num: usize = @intCast(startn + i);
                if (typ == 'n' and offv > 0) {
                    try self.setEntry(num, self.fileEntry(offv));
                }
            }
        }
        // una tabla de texto grande ya no se vuelve a leer: fuera del conjunto de trabajo
        if (lx.pos > table_start + (1 << 20)) self.releaseRaw(d[table_start..lx.pos]);
        var ps = syn.Parser.init(self.data, self.arena());
        ps.lex.pos = lx.pos;
        const tr = ps.parseObj() catch return null;
        return tr.getDict();
    }

    fn loadXrefStream(self: *Doc, off: usize) !?Dict {
        const o = self.parseIndirectAt(off, null) catch return null;
        const s = switch (o) {
            .stream => |s| s,
            else => return null,
        };
        const dict = s.dict;
        const size: usize = @intCast(std.math.clamp((dict.get("Size") orelse Obj{ .int = 0 }).asInt() orelse 0, 0, 50_000_000));
        try self.ensureXrefSize(size);
        const warr = (dict.get("W") orelse return null).getArray() orelse return null;
        if (warr.len < 3) return null;
        var w: [3]usize = undefined;
        for (0..3) |k| w[k] = @intCast(std.math.clamp(warr[k].asInt() orelse 0, 0, 8));
        const esz = w[0] + w[1] + w[2];
        if (esz == 0) return null;
        const tx0 = std.time.nanoTimestamp();
        // subsecciones, en el orden del flujo
        var idx_buf = [_]Obj{ .{ .int = 0 }, .{ .int = @intCast(size) } };
        var index: []const Obj = &idx_buf;
        if (dict.get("Index")) |ix| {
            if (ix.getArray()) |a| index = a;
        }
        var subs: std.ArrayList(XrefSub) = .empty;
        defer subs.deinit(self.gpa);
        var total: usize = 0;
        var k: usize = 0;
        while (k + 1 < index.len) : (k += 2) {
            const st: i64 = index[k].asInt() orelse 0;
            const cnt: i64 = index[k + 1].asInt() orelse 0;
            if (st < 0 or cnt < 0) continue;
            const end = std.math.add(i64, st, cnt) catch return Error.Damaged;
            try self.ensureXrefSize(@intCast(end));
            try subs.append(self.gpa, .{ .st = @intCast(st), .cnt = @intCast(cnt), .e0 = total });
            total += @intCast(cnt);
        }
        var core = XrefCore{ .doc = self, .subs = subs.items, .w = w, .esz = esz, .total = total };
        const how = self.xrefStreamPlan(s, &core);
        const tx1 = std.time.nanoTimestamp();
        var nbytes: usize = 0;
        switch (how) {
            .buffered => {
                // flujos pequeños o filtros raros: se descomprime entero (como cualquier stream)
                const xref_cap = @min(@as(usize, 128 << 20), @max(@as(usize, 64 << 10), total *| esz *| 2 +| 4096));
                const data = (self.decodeStream(s, self.gpa, xref_cap) catch return null).data;
                defer self.gpa.free(data);
                nbytes = data.len;
                core.applyBuffer(data);
            },
            .raw => {
                nbytes = s.raw.len;
                core.applyBuffer(s.raw);
            },
            .flate => |pr| {
                nbytes = (self.xrefStreamFlate(s.raw, &core, pr) catch return null) orelse return null;
            },
        }
        if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("xref: {d} KB ({s}), plan {d} ms, entradas {d} ms (w {d} {d} {d})\n", .{ nbytes >> 10, @tagName(how), @divTrunc(tx1 - tx0, 1000000), @divTrunc(std.time.nanoTimestamp() - tx1, 1000000), w[0], w[1], w[2] });
        return dict;
    }

    const XrefPlan = union(enum) { buffered, raw, flate: ?PngPred };

    /// ¿Se puede leer el xref stream en flujo? Solo Flate (con o sin predictor PNG) o sin filtro;
    /// lo demás pasa por decodeStream.
    fn xrefStreamPlan(self: *Doc, s: *const Stream, core: *const XrefCore) XrefPlan {
        if (self.crypt != null) return .buffered;
        const fobj = self.resolve(s.dict.get("Filter") orelse s.dict.get("F") orelse Obj.null);
        const pobj = self.resolve(s.dict.get("DecodeParms") orelse s.dict.get("DP") orelse Obj.null);
        var fname: ?[]const u8 = null;
        var parms: ?Dict = null;
        switch (fobj) {
            .null => return if (s.raw.len >= (1 << 16)) .raw else .buffered,
            .name => |n| {
                fname = n;
                parms = pobj.getDict();
            },
            .array => |a| {
                if (a.len != 1) return .buffered;
                fname = self.resolve(a[0]).getName();
                parms = if (pobj.getArray()) |pa| (if (pa.len > 0) self.resolve(pa[0]).getDict() else null) else pobj.getDict();
            },
            else => return .buffered,
        }
        const f = fname orelse return .buffered;
        if (!(eq(f, "FlateDecode") or eq(f, "Fl"))) return .buffered;
        // lo pequeño no merece la pena
        if (s.raw.len < (256 << 10) and core.total * core.esz < (1 << 20)) return .buffered;
        var pred: ?PngPred = null;
        if (parms) |p| {
            const pv = self.resolve(p.get("Predictor") orelse Obj{ .int = 1 }).asInt() orelse 1;
            if (pv == 2) return .buffered; // TIFF: no merece la pena en flujo
            if (pv > 1) {
                const colors: usize = @intCast(std.math.clamp(self.resolve(p.get("Colors") orelse Obj{ .int = 1 }).asInt() orelse 1, 1, 32));
                const bpc: usize = @intCast(std.math.clamp(self.resolve(p.get("BitsPerComponent") orelse Obj{ .int = 8 }).asInt() orelse 8, 1, 16));
                const cols: usize = @intCast(std.math.clamp(self.resolve(p.get("Columns") orelse Obj{ .int = 1 }).asInt() orelse 1, 1, 1 << 24));
                const row = (colors * bpc * cols + 7) / 8;
                if (row > (1 << 20)) return .buffered;
                pred = .{ .row = row, .bpp = @max(1, (colors * bpc + 7) / 8) };
            }
        }
        return .{ .flate = pred };
    }

    /// Descomprime el xref stream entregando las entradas a la tabla según salen: sin búfer del
    /// flujo entero. Devuelve los bytes descomprimidos (null: sin memoria).
    fn xrefStreamFlate(self: *Doc, raw: []const u8, core: *XrefCore, pred: ?PngPred) !?usize {
        const z = raw[inflate.skipZlibHeader(raw)..];
        const gpa = self.gpa;
        var ord = XrefOrdered{ .core = core };
        defer ord.deinit(gpa);
        if (pred) |p| try ord.initPng(gpa, p);
        const expect_entries = core.total *| core.esz;
        const expect_bytes = if (pred) |p| blk: {
            const rows = if (p.row > 0) (expect_entries +| p.row - 1) / p.row else 0;
            break :blk rows *| (p.row +| 1);
        } else expect_entries;
        const max_out: usize = @min(@as(usize, 1 << 30), @max(@as(usize, 64 << 10), expect_bytes +| (1 << 20)));
        if (z.len < (4 << 20)) {
            // secuencial, con una ventana deslizante y tope de salida anti-bomba Zlib
            const WIN = 32768;
            const buf = try gpa.alloc(u8, WIN + (256 << 10));
            defer gpa.free(buf);
            var inf = inflate.Inflater(u8).init(z);
            var o: usize = 0;
            var n: usize = 0;
            while (n < max_out and ord.e < core.total) {
                if (o > WIN and o + 300 > buf.len) {
                    std.mem.copyForwards(u8, buf[0..WIN], buf[o - WIN .. o]);
                    o = WIN;
                }
                const r = inf.run(buf, o, null, true) catch break; // dañado: vale lo leído
                try ord.consume(buf[o..r.o]);
                n += r.o - o;
                o = r.o;
                if (r.status == .done) break;
            }
            return n;
        }
        const expect = expect_entries;
        // salida de ~256 KB por trozo y poco en vuelo: la memoria la marcan las casillas
        // trozos de ~256 KB descomprimidos y como mucho 8 MB en vuelo: memoria acotada sin
        // perder paralelismo
        const chunk: usize = if (expect > 0) std.math.clamp(z.len * (256 << 10) / expect, 32 << 10, 2 << 20) else 0;
        const opts = pinflate.Opts{ .expect = expect, .max_out = max_out, .chunk = chunk, .inflight_max = 8 << 20, .release_input = self.isMapped(raw) };
        if (pred != null or core.overlapping()) {
            // con predictor (cada fila depende de la anterior) o subsecciones solapadas (gana la
            // primera en el orden del flujo): en orden
            return pinflate.runOpts(gpa, z, &ord, opts) catch |e| if (e == error.OutOfMemory) null else return e;
        }
        var un = XrefUnordered{ .core = core, .gpa = gpa };
        defer un.stash.deinit(gpa);
        const n = pinflate.runUnorderedOpts(gpa, z, &un, core.esz, opts) catch |e| if (e == error.OutOfMemory) return null else return e;
        if (un.oom) return null;
        return n;
    }

    pub fn isMapped(self: *const Doc, raw: []const u8) bool {
        // (también en POSIX: si no, en macOS los object streams leídos para el índice de
        // páginas de infinito, cientos de MB del fichero, seguían contando en la memoria)
        const mapped = if (platform.is_windows) self.file.map_handle != null else self.file.mapped;
        if (!mapped) return false;
        const a = @intFromPtr(raw.ptr);
        const b = @intFromPtr(self.data.ptr);
        return a >= b and a + raw.len <= b + self.data.len;
    }

    /// Saca del conjunto de trabajo un trozo ya leído del fichero proyectado (sigue en la caché
    /// del sistema y se vuelve a leer sin disco si hace falta).
    fn releaseRaw(self: *const Doc, raw: []const u8) void {
        if (!self.isMapped(raw)) return;
        // redondeo hacia fuera (sin salir del fichero): las páginas de los bordes, que comparte
        // con el diccionario y el objeto vecino, son del fichero y vuelven a leerse si hacen falta
        const pg: usize = 4096;
        const base = @intFromPtr(self.data.ptr);
        const a = @max(base, std.mem.alignBackward(usize, @intFromPtr(raw.ptr), pg));
        const e = @min(base + self.data.len, std.mem.alignForward(usize, @intFromPtr(raw.ptr) + raw.len, pg));
        platform.releasePages(self.data[a - base .. e - base]);
    }

    /// Reconstruye la xref recorriendo el fichero en busca de "n g obj".
    fn reconstruct(self: *Doc) !void {
        if (self.reconstructed) return;
        self.reconstructed = true;
        const d = self.data;
        // Se vacía la xref: en un fichero dañado, lo escaneado manda.
        self.xref.clear();
        self.cache.clearRetainingCapacity();
        var last_trailer: ?Dict = null;
        var stms: std.ArrayList(u32) = .empty;
        defer stms.deinit(self.gpa);
        var seen_stms: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen_stms.deinit(self.gpa);
        var xrefs: std.ArrayList(usize) = .empty; // xref streams
        defer xrefs.deinit(self.gpa);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, d, pos, "obj")) |p| {
            pos = p + 3;
            // "obj" debe ir seguido de delimitador y precedido de "num gen "
            if (p + 3 < d.len and syn.isRegular(d[p + 3])) continue;
            if (p == 0 or !syn.isWs(d[p - 1])) continue;
            var q = p - 1;
            while (q > 0 and syn.isWs(d[q])) q -= 1;
            const ge = q + 1;
            while (q > 0 and d[q] >= '0' and d[q] <= '9') q -= 1;
            const gs = q + 1;
            if (gs >= ge or !syn.isWs(d[q])) continue;
            while (q > 0 and syn.isWs(d[q])) q -= 1;
            const ne = q + 1;
            while (q > 0 and d[q] >= '0' and d[q] <= '9') q -= 1;
            const ns = if (d[q] >= '0' and d[q] <= '9') q else q + 1;
            if (ns >= ne) continue;
            const num = std.fmt.parseInt(u32, d[ns..ne], 10) catch continue;
            const gen = std.fmt.parseInt(u16, d[gs..ge], 10) catch continue;
            if (num == 0 or num > 50_000_000) continue;
            try self.ensureXrefSize(num + 1);
            _ = gen;
            self.xref.put(num, xFile(ns)); // el último gana (actualizaciones incrementales)
            // ¿object stream?
            const look = d[p + 3 .. @min(d.len, p + 3 + 200)];
            if (std.mem.indexOf(u8, look, "/ObjStm") != null and stms.items.len < 4096) {
                const gop = try seen_stms.getOrPut(self.gpa, num);
                if (!gop.found_existing) try stms.append(self.gpa, num);
            }
            if (std.mem.indexOf(u8, look, "/XRef") != null) try xrefs.append(self.gpa, ns);
        }
        // Vale el último trailer con /Root y, si no hay, el último xref stream. Desde el final y con un
        // tope de intentos: uno roto puede obligar a leer hasta el final del fichero, y puede haber miles.
        const tries = 16 + (128 << 20) / (d.len + 1);
        var left = tries;
        var end = d.len;
        while (left > 0) : (left -= 1) {
            const p = std.mem.lastIndexOf(u8, d[0..end], "trailer") orelse break;
            end = p;
            var ps = syn.Parser.init(d, self.arena());
            ps.lex.pos = p + 7;
            const t = ps.parseObj() catch continue;
            const td = t.getDict() orelse continue;
            if (td.get("Root") == null) continue;
            last_trailer = td;
            break;
        }
        if (last_trailer == null) {
            var i = xrefs.items.len;
            left = tries;
            while (i > 0 and left > 0) : (left -= 1) {
                i -= 1;
                const xo = self.parseIndirectAt(xrefs.items[i], null) catch continue;
                const xd = xo.getDict() orelse continue;
                if (xd.get("Root") == null) continue;
                last_trailer = xd;
                break;
            }
        }
        if (last_trailer) |t| {
            self.trailer = t;
            // (los object streams pueden ir cifrados)
            try self.setupCrypt();
        }
        // Objetos dentro de object streams (si no están ya como objetos directos).
        for (stms.items) |sn| {
            const st = self.getObjStm(sn) catch continue;
            for (st.nums) |n| {
                if (n < self.xref.len and self.xref.get(n) == 0) self.xref.put(n, xStm(sn));
            }
        }
        if (last_trailer != null and self.rootValid()) return;
        // Sin trailer válido: buscar un /Catalog.
        for (0..self.xref.len) |n| {
            if (self.xref.get(n) == 0) continue;
            const o = self.resolve(.{ .ref = .{ .num = @intCast(n), .gen = 0 } });
            const od = o.getDict() orelse continue;
            if ((od.get("Type") orelse continue).isName("Catalog")) {
                const ents = try self.arena().alloc(syn.Entry, 1);
                ents[0] = .{ .key = "Root", .val = .{ .ref = .{ .num = @intCast(n) } } };
                self.trailer = .{ .entries = ents };
                if (self.rootValid()) return;
            }
        }
        return Error.Damaged;
    }

    fn setupCrypt(self: *Doc) Error!void {
        if (self.crypt != null) return;
        const e = self.trailer.get("Encrypt") orelse return;
        const ed = self.resolve(e).getDict() orelse return;
        var id0: []const u8 = "";
        if (self.trailer.get("ID")) |idv| {
            if (self.resolve(idv).getArray()) |a| {
                if (a.len > 0) id0 = self.resolve(a[0]).getString() orelse "";
            }
        }
        const c = crypt.Crypt.init(self.gpa, self, ed, id0) catch |err| switch (err) {
            error.Unsupported => return Error.Encrypted,
            error.BadPassword => return Error.Encrypted,
            else => return Error.Damaged,
        };
        if (self.crypt != null) {
            // (resolver el diccionario reconstruyó la xref, que ya lo preparó)
            c.deinit(self.gpa);
            return;
        }
        self.crypt = c;
        // Lo ya cacheado se leyó sin descifrar.
        self.cache.clearRetainingCapacity();
        if (self.opening) {
            var it = self.objstms.valueIterator();
            while (it.next()) |os| freeObjStm(self.gpa, os.*);
            self.objstms.clearRetainingCapacity();
        }
        var encrypt_ref: u32 = 0;
        if (e == .ref) encrypt_ref = e.ref.num;
        c.encrypt_obj = encrypt_ref;
    }

    // ------------------------------------------------------------ objetos

    /// Devuelve el objeto (resolviendo referencias). Nunca falla: los errores dan .null.
    pub fn resolve(self: *Doc, o: Obj) Obj {
        var cur = o;
        var hops: u32 = 0;
        while (cur == .ref) : (hops += 1) {
            if (hops > 32) return .null;
            cur = self.getObj(cur.ref);
        }
        return cur;
    }

    pub fn getObj(self: *Doc, r: Ref) Obj {
        if (self.cache.get(r.num)) |c| return c;
        if (self.depth > 64) return .null;
        self.depth += 1;
        defer self.depth -= 1;
        const o = self.loadObj(r) catch |err| blk: {
            if (err == error.OutOfMemory) break :blk Obj.null;
            // Desplazamiento erróneo: reconstruir una vez y reintentar.
            if (!self.reconstructed) {
                self.reconstruct() catch {};
                break :blk self.loadObj(r) catch Obj.null;
            }
            break :blk Obj.null;
        };
        self.cache.put(self.gpa, r.num, o) catch {};
        return o;
    }

    fn loadObj(self: *Doc, r: Ref) !Obj {
        if (r.num >= self.xref.len) return .null;
        const e = self.xref.get(r.num);
        if (e == 0) return .null;
        if (e & 1 != 0) return try self.parseIndirectAt(@intCast(e >> 1), r.num);
        const stm: u32 = @intCast((e >> 1) - 1);
        if (stm == r.num) return .null;
        const os = try self.getObjStm(stm);
        const k = os.find(r.num) orelse return .null;
        const start = os.first + os.offs[k];
        if (start >= os.data.len) return .null;
        var ps = syn.Parser.init(os.data, self.arena());
        ps.lex.pos = start;
        return ps.parseObj() catch .null;
    }

    /// Analiza "num gen obj ... endobj" en `off`. Si `expect` no es null, comprueba el número.
    pub fn parseIndirectAt(self: *Doc, off: usize, expect: ?u32) !Obj {
        const d = self.data;
        if (off >= d.len) return Error.Damaged;
        var ps = syn.Parser.init(d, self.arena());
        ps.lex.pos = off;
        const tn = ps.lex.next();
        const tg = ps.lex.next();
        const to = ps.lex.next();
        if (tn != .int or tg != .int or to != .keyword or !std.mem.eql(u8, to.keyword, "obj")) return Error.Damaged;
        if (expect) |n| {
            if (tn.int != n) return Error.Damaged;
        }
        const ref = Ref{ .num = @intCast(@max(0, @min(tn.int, std.math.maxInt(u32)))), .gen = @intCast(std.math.clamp(tg.int, 0, 65535)) };
        if (self.crypt) |c| {
            if (ref.num != c.encrypt_obj) {
                ps.decrypt_ctx = c;
                ps.decrypt_fn = crypt.Crypt.decryptStringCb;
                ps.cur_ref = ref;
            }
        }
        const obj = ps.parseObj() catch |err| switch (err) {
            error.OutOfMemory => return Error.OutOfMemory,
            else => return Error.Damaged,
        };
        const dict = obj.getDict() orelse return obj;
        if (obj != .dict) return obj;
        // ¿stream?
        const save = ps.lex.pos;
        const t = ps.lex.next();
        if (!(t == .keyword and std.mem.eql(u8, t.keyword, "stream"))) {
            ps.lex.pos = save;
            return obj;
        }
        var start = ps.lex.pos;
        // Tolerar espacios/tabulaciones horizontales entre `stream` y el salto de línea (escritores permisivos).
        {
            var p = start;
            while (p < d.len and (d[p] == ' ' or d[p] == '\t')) p += 1;
            if (p < d.len and (d[p] == '\r' or d[p] == '\n')) start = p;
        }
        if (start < d.len and d[start] == '\r') start += 1;
        if (start < d.len and d[start] == '\n') start += 1;
        var len: ?usize = null;
        if (dict.get("Length")) |lo| {
            const lv = if (lo == .ref) self.getObj(lo.ref) else lo;
            if (lv.asInt()) |l| {
                if (l >= 0 and start + @as(usize, @intCast(l)) <= d.len) len = @intCast(l);
            }
        }
        // Comprobar que tras los datos viene "endstream"; si no, buscarlo.
        if (len) |l| {
            var q = start + l;
            while (q < d.len and syn.isWs(d[q])) q += 1;
            if (!(q + 9 <= d.len and std.mem.eql(u8, d[q .. q + 9], "endstream"))) len = null;
        }
        if (len == null) {
            if (self.findEndstream(start)) |q| {
                var e = q;
                if (e > start and d[e - 1] == '\n') e -= 1;
                if (e > start and d[e - 1] == '\r') e -= 1;
                len = e - start;
            } else len = d.len - start;
        }
        const s = try self.arena().create(Stream);
        s.* = .{ .dict = dict, .raw = d[start .. start + len.?], .ref = ref };
        return .{ .stream = s };
    }

    /// Primer `endstream` desde `from`. Recuerda la última búsqueda: en un fichero sin ellos, buscarlos hasta el
    /// final por cada stream sería cuadrático.
    fn findEndstream(self: *Doc, from: usize) ?usize {
        const d = self.data;
        const small = d.len < std.math.maxInt(u32);
        if (small) {
            const h = self.endstream_hint.load(.monotonic);
            const a: usize = @intCast(h >> 32);
            const q: usize = @intCast(h & std.math.maxInt(u32));
            // (entre `a` y `q` no hay ninguno)
            if (a <= from and from <= q) return if (q < d.len) q else null;
        }
        const q = std.mem.indexOfPos(u8, d, from, "endstream");
        if (small) self.endstream_hint.store(@as(u64, from) << 32 | (q orelse d.len), .monotonic);
        return q;
    }

    pub fn getObjStm(self: *Doc, num: u32) !*ObjStm {
        if (self.objstms.get(num)) |s| return s;
        const o = self.getObj(.{ .num = num });
        const s = switch (o) {
            .stream => |s| s,
            else => return Error.Damaged,
        };
        const os = try decodeObjStm(self.gpa, self, s);
        self.objstm_loads += 1;
        try self.objstms.put(self.gpa, num, os);
        return os;
    }

    // ------------------------------------------------------------ streams

    pub const Decoded = struct {
        data: []u8,
        /// Filtro de imagen pendiente (DCTDecode, JPXDecode, CCITTFaxDecode, JBIG2Decode)
        image_filter: ?[]const u8 = null,
        image_parms: ?Dict = null,
    };

    /// Decodifica un stream aplicando todos sus filtros (salvo los de imagen, que quedan pendientes).
    pub fn decodeStream(self: *Doc, s: *const Stream, alloc: Allocator, max_out: usize) !Decoded {
        return self.decodeStreamHint(s, alloc, max_out, 0);
    }

    /// Como decodeStream; `hint`: tamaño esperado de la salida del primer filtro (0: no se sabe).
    pub fn decodeStreamHint(self: *Doc, s: *const Stream, alloc: Allocator, max_out: usize, hint: usize) !Decoded {
        var data: []u8 = undefined;
        var owned = false;
        errdefer if (owned) alloc.free(data);
        var raw: []const u8 = s.raw;
        var dec_buf: ?[]u8 = null;
        errdefer if (dec_buf) |b| alloc.free(b);
        if (self.crypt) |c| {
            if (c.needsStreamDecrypt(s)) {
                dec_buf = try c.decryptStream(alloc, s);
                raw = dec_buf.?;
            }
        }
        const fobj = self.resolve(s.dict.get("Filter") orelse s.dict.get("F") orelse Obj.null);
        const pobj = self.resolve(s.dict.get("DecodeParms") orelse s.dict.get("DP") orelse Obj.null);
        var flist: [8]Obj = undefined;
        var plist: [8]Obj = undefined;
        var nf: usize = 0;
        switch (fobj) {
            .name => {
                flist[0] = fobj;
                plist[0] = pobj;
                nf = 1;
            },
            .array => |a| {
                for (a, 0..) |f, i| {
                    if (nf == 8) break;
                    flist[nf] = self.resolve(f);
                    plist[nf] = if (pobj.getArray()) |pa| (if (i < pa.len) self.resolve(pa[i]) else .null) else if (i == 0) pobj else .null;
                    nf += 1;
                }
            },
            else => {},
        }
        var cur: []const u8 = raw;
        var i: usize = 0;
        while (i < nf) : (i += 1) {
            const fname = flist[i].getName() orelse continue;
            const parms = plist[i].getDict();
            // Las etapas intermedias de una cadena de filtros se acotan para neutralizar bombas
            // de filtros anidados (p. ej. 4x RunLengthDecode o FlateDecode en cascada).
            const stage_max = if (i + 1 < nf) @min(max_out, @as(usize, 128 << 20)) else max_out;
            var next: []u8 = undefined;
            if (eq(fname, "FlateDecode") or eq(fname, "Fl")) {
                next = try filters.flate(alloc, cur, if (i == 0) hint else 0, stage_max);
                if (parms) |p| next = try self.applyPredictor(alloc, next, p);
            } else if (eq(fname, "LZWDecode") or eq(fname, "LZW")) {
                var early = true;
                if (parms) |p| {
                    if (p.get("EarlyChange")) |ec| early = (ec.asInt() orelse 1) != 0;
                }
                next = try filters.lzw(alloc, cur, early, stage_max);
                if (parms) |p| next = try self.applyPredictor(alloc, next, p);
            } else if (eq(fname, "ASCII85Decode") or eq(fname, "A85")) {
                next = try filters.ascii85Limit(alloc, cur, stage_max);
            } else if (eq(fname, "ASCIIHexDecode") or eq(fname, "AHx")) {
                next = try filters.asciiHexLimit(alloc, cur, stage_max);
            } else if (eq(fname, "RunLengthDecode") or eq(fname, "RL")) {
                next = try filters.runLength(alloc, cur, stage_max);
            } else if (eq(fname, "Crypt")) {
                continue; // /Identity
            } else {
                // filtro de imagen: queda pendiente
                const out = try alloc.dupe(u8, cur);
                if (owned) alloc.free(data);
                if (dec_buf) |b| alloc.free(b);
                return .{ .data = out, .image_filter = fname, .image_parms = parms };
            }
            if (owned) {
                alloc.free(data);
                owned = false;
            }
            // Si una etapa intermedia ya llenó el tope y aún quedan filtros, es una bomba o flujo truncado.
            if (i + 1 < nf and next.len >= stage_max) {
                alloc.free(next);
                return filters.Error.BadData;
            }
            data = next;
            owned = true;
            cur = data;
        }
        if (!owned) {
            data = try alloc.dupe(u8, cur);
        }
        if (dec_buf) |b| alloc.free(b);
        return .{ .data = data };
    }

    /// Como decodeStream pero exige que no quede filtro de imagen.
    pub fn decodeStreamRaw(self: *Doc, s: *const Stream, alloc: Allocator, max_out: usize) ![]u8 {
        const r = try self.decodeStream(s, alloc, max_out);
        return r.data;
    }

    fn applyPredictor(self: *Doc, alloc: Allocator, data: []u8, p: Dict) ![]u8 {
        const pred = self.resolve(p.get("Predictor") orelse return data).asInt() orelse 1;
        if (pred <= 1) return data;
        const colors = self.resolve(p.get("Colors") orelse Obj{ .int = 1 }).asInt() orelse 1;
        const bpc = self.resolve(p.get("BitsPerComponent") orelse Obj{ .int = 8 }).asInt() orelse 8;
        const cols = self.resolve(p.get("Columns") orelse Obj{ .int = 1 }).asInt() orelse 1;
        const out = filters.unpredict(alloc, data, pred, colors, bpc, cols) catch return data;
        alloc.free(data);
        return out;
    }

    // ------------------------------------------------------------ ayudas

    pub fn getDictKey(self: *Doc, d: Dict, key: []const u8) Obj {
        return self.resolve(d.get(key) orelse return .null);
    }
    pub fn getNum(self: *Doc, d: Dict, key: []const u8, def: f64) f64 {
        return self.getDictKey(d, key).asNum() orelse def;
    }
    pub fn getInt(self: *Doc, d: Dict, key: []const u8, def: i64) i64 {
        return self.getDictKey(d, key).asInt() orelse def;
    }

    pub fn catalog(self: *Doc) Dict {
        return self.resolve(self.trailer.get("Root") orelse return .{}).getDict() orelse .{};
    }

    // ------------------------------------------------------------ páginas

    fn initPages(self: *Doc) !void {
        const cat = self.catalog();
        const p = cat.get("Pages") orelse return Error.Damaged;
        if (p == .ref) self.pages_root = p.ref;
        const pd = self.resolve(p).getDict() orelse return Error.Damaged;
        if (p == .ref and pd.get("Kids") == null and self.getDictKey(pd, "Type").isName("Page"))
            return self.singlePage(p.ref.num, pd);
        const cnt = self.resolve(pd.get("Count") orelse Obj{ .int = 0 }).asInt() orelse 0;
        if (cnt > 0 and cnt < 100_000_000) {
            self.page_count = @intCast(cnt);
        } else {
            try self.buildPageIndex();
        }
    }

    /// /Pages apunta a una página en vez de al árbol: el documento es esa página. Lo que no traiga
    /// lo hereda de sus /Parent.
    fn singlePage(self: *Doc, num: u32, pd: Dict) !void {
        var run = AttrRun{ .first = 0, .m = 0, .c = 0, .r = 0, .res = 0 };
        var cur = pd;
        for (0..64) |_| {
            const po = cur.get("Parent") orelse break;
            if (po != .ref) break;
            cur = self.resolve(po).getDict() orelse break;
            const n = po.ref.num;
            if (run.m == 0 and cur.get("MediaBox") != null) run.m = n;
            if (run.c == 0 and cur.get("CropBox") != null) run.c = n;
            if (run.r == 0 and cur.get("Rotate") != null) run.r = n;
            if (run.res == 0 and cur.get("Resources") != null) run.res = n;
        }
        const pages = try self.gpa.dupe(u32, &.{num});
        errdefer self.gpa.free(pages);
        const runs = try self.gpa.dupe(AttrRun, &.{run});
        self.page_index = .{ .pages = pages, .runs = runs };
        self.page_count = 1;
    }

    fn isPageNode(self: *Doc, d: Dict) bool {
        if (d.get("Type")) |t| {
            const tt = self.resolve(t);
            if (tt.isName("Pages")) return true;
            if (tt.isName("Page")) return false;
        }
        return d.get("Kids") != null;
    }

    pub fn getPage(self: *Doc, index: usize) !PageInfo {
        const pi = try self.findPage(index);
        // sin la contraseña solo se ve la página si su contenido va sin cifrar
        if (self.crypt) |c| if (c.locked) {
            switch (self.getDictKey(pi.dict, "Contents")) {
                .stream => |s| if (c.needsStreamDecrypt(s)) return Error.Encrypted,
                .array => |a| for (a) |o| switch (self.resolve(o)) {
                    .stream => |s| if (c.needsStreamDecrypt(s)) return Error.Encrypted,
                    else => {},
                },
                else => {},
            }
        };
        return pi;
    }

    fn findPage(self: *Doc, index: usize) !PageInfo {
        if (index >= self.page_count) return Error.PageNotFound;
        if (self.page_index == null) {
            const td = std.time.nanoTimestamp();
            defer if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("descenso {d} ms\n", .{@divTrunc(std.time.nanoTimestamp() - td, 1000000)});
            if (self.descend(index)) |pi| return pi else |err| switch (err) {
                error.TooDeep => try self.buildPageIndex(),
                else => return err,
            }
        }
        const pi = self.page_index.?;
        if (index >= pi.pages.len) return Error.PageNotFound;
        const ref = Ref{ .num = pi.pages[index] };
        const pd = self.resolve(.{ .ref = ref }).getDict() orelse return Error.PageNotFound;
        var inh = Inherited{};
        if (self.pages_root == null) {
            if (self.catalog().get("Pages")) |po| {
                if (self.resolve(po).getDict()) |root_d| takeInherited(&inh, root_d);
            }
        }
        if (pi.runOf(index)) |run| {
            if (run.m != 0) inh.media = self.nodeAttr(run.m, "MediaBox");
            if (run.c != 0) inh.crop = self.nodeAttr(run.c, "CropBox");
            if (run.r != 0) inh.rotate = self.nodeAttr(run.r, "Rotate");
            if (run.res != 0) inh.resources = self.nodeAttr(run.res, "Resources");
        }
        return self.makePage(ref, pd, inh);
    }

    fn nodeAttr(self: *Doc, num: u32, key: []const u8) ?Obj {
        const d = self.resolve(.{ .ref = .{ .num = num } }).getDict() orelse return null;
        return d.get(key);
    }

    const Inherited = struct { media: ?Obj = null, crop: ?Obj = null, rotate: ?Obj = null, resources: ?Obj = null };

    fn takeInherited(inh: *Inherited, d: Dict) void {
        if (d.get("MediaBox")) |v| inh.media = v;
        if (d.get("CropBox")) |v| inh.crop = v;
        if (d.get("Rotate")) |v| inh.rotate = v;
        if (d.get("Resources")) |v| inh.resources = v;
    }

    /// Descenso usando /Count para saltar subárboles. Error.TooDeep si cuesta demasiado.
    fn descend(self: *Doc, index_in: usize) !PageInfo {
        var node = self.catalog().get("Pages") orelse return Error.Damaged;
        var idx = index_in;
        var inh = Inherited{};
        var steps: u32 = 0;
        // cada nodo de un árbol degenerado suele estar en otro object stream: si hay que
        // descomprimir muchos, el índice (en paralelo) sale más barato
        const loads0 = self.objstm_loads;
        outer: while (true) {
            const nd = self.resolve(node).getDict() orelse return Error.PageNotFound;
            takeInherited(&inh, nd);
            const kids = self.resolve(nd.get("Kids") orelse return Error.PageNotFound).getArray() orelse return Error.PageNotFound;
            for (kids) |k| {
                steps += 1;
                if (steps > 64 or self.objstm_loads - loads0 > 16) return error.TooDeep;
                const kd = self.resolve(k).getDict() orelse continue;
                if (self.isPageNode(kd)) {
                    const c = self.resolve(kd.get("Count") orelse Obj{ .int = 0 }).asInt() orelse 0;
                    const cu: usize = @intCast(@max(0, c));
                    if (idx < cu) {
                        node = k;
                        continue :outer;
                    }
                    idx -= cu;
                } else {
                    if (idx == 0) {
                        const r = if (k == .ref) k.ref else Ref{ .num = 0 };
                        return self.makePage(r, kd, inh);
                    }
                    idx -= 1;
                }
            }
            return Error.PageNotFound;
        }
    }

    fn rect(self: *Doc, o: ?Obj) ?[4]f64 {
        const a = self.resolve(o orelse return null).getArray() orelse return null;
        if (a.len < 4) return null;
        var r: [4]f64 = undefined;
        for (0..4) |i| r[i] = self.resolve(a[i]).asNum() orelse return null;
        if (!std.math.isFinite(r[0]) or !std.math.isFinite(r[1]) or !std.math.isFinite(r[2]) or !std.math.isFinite(r[3])) return null;
        return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
    }

    fn makePage(self: *Doc, ref: Ref, pd: Dict, inh_in: Inherited) PageInfo {
        var inh = inh_in;
        takeInherited(&inh, pd);
        var media = self.rect(inh.media) orelse .{ 0, 0, 612, 792 };
        if (media[2] - media[0] < 1e-9 or media[3] - media[1] < 1e-9) media = .{ 0, 0, 612, 792 };
        var crop = self.rect(inh.crop) orelse media;
        // CropBox recortado a MediaBox
        crop = .{ @max(crop[0], media[0]), @max(crop[1], media[1]), @min(crop[2], media[2]), @min(crop[3], media[3]) };
        if (crop[2] - crop[0] < 1e-9 or crop[3] - crop[1] < 1e-9) crop = media;
        var rot: i64 = if (inh.rotate) |r| (self.resolve(r).asInt() orelse 0) else 0;
        rot = @mod(rot, 360);
        rot = @divTrunc(rot + 45, 90) * 90;
        rot = @mod(rot, 360);
        var uu = self.getNum(pd, "UserUnit", 1.0);
        if (!(uu > 0) or !std.math.isFinite(uu)) uu = 1.0;
        const res = if (inh.resources) |r| (self.resolve(r).getDict() orelse Dict{}) else Dict{};
        return .{ .ref = ref, .dict = pd, .media = media, .crop = crop, .rotate = @intCast(rot), .user_unit = uu, .resources = res };
    }

    /// Índice plano del árbol de páginas, para árboles enormes o muy profundos. Analiza en paralelo
    /// todos los object streams: de los nodos guarda solo sus hijos; las páginas y demás objetos
    /// quedan clasificados por mapas de bits. Luego recorre el árbol sin recursión.
    pub fn buildPageIndex(self: *Doc) !void {
        if (self.page_index != null) return;
        const gpa = self.gpa;
        const prof = std.process.hasEnvVarConstant("ZPDF_PROF");
        const tp0 = std.time.nanoTimestamp();
        defer if (prof) std.debug.print("indice total {d} ms\n", .{@divTrunc(std.time.nanoTimestamp() - tp0, 1000000)});
        var ix = NodeIndex{ .nbits = self.xref.len };
        defer ix.deinit(gpa);
        // 1. object streams que usa la xref (y cuántas entradas apuntan a cada uno)
        const stm_list = try self.objStmList(&ix);
        defer gpa.free(stm_list);
        const tq1 = std.time.nanoTimestamp();
        // Los diccionarios de los object streams deben estar cargados antes (no es seguro entre hilos).
        var streams = try gpa.alloc(?*const Stream, stm_list.len);
        defer gpa.free(streams);
        const HasRef = struct {
            fn check(o: Obj, depth: u32) bool {
                if (depth > 8) return true;
                return switch (o) {
                    .ref => true,
                    .array => |a| for (a) |it| {
                        if (check(it, depth + 1)) break true;
                    } else false,
                    .dict => |dd| for (dd.entries) |e| {
                        if (check(e.val, depth + 1)) break true;
                    } else false,
                    else => false,
                };
            }
        };
        for (stm_list, 0..) |sn, i| {
            streams[i] = switch (self.getObj(.{ .num = sn })) {
                .stream => |s| blk: {
                    // Si /Filter, /F, /DecodeParms, /DP, /N o /First contienen alguna referencia indirecta
                    // (directa o anidada en array/dict), decodeObjStmWith/decodeStreamRaw llamarían a
                    // doc.resolve() desde el pool (carrera sobre doc.cache); omitir aquí para cargarlo en serie.
                    for ([_][]const u8{ "Filter", "F", "DecodeParms", "DP", "N", "First" }) |k| {
                        if (s.dict.get(k)) |v| if (HasRef.check(v, 0)) break :blk null;
                    }
                    break :blk s;
                },
                else => null,
            };
        }
        const ok = try gpa.alloc(bool, stm_list.len);
        defer gpa.free(ok);
        @memset(ok, false);
        ix.found = try gpa.alloc(u32, stm_list.len);
        @memset(ix.found, 0);
        const tq2 = std.time.nanoTimestamp();
        if (prof) std.debug.print("indice: lista {d} ms, diccionarios {d} ms\n", .{ @divTrunc(tq1 - tp0, 1000000), @divTrunc(tq2 - tq1, 1000000) });
        const nthreads = parallel.threadCount();
        const locals = try gpa.alloc(NodeIndex.Local, nthreads);
        defer {
            for (locals) |*l| l.deinit(gpa);
            gpa.free(locals);
        }
        for (locals) |*l| l.* = .{};
        ix.locals = locals;
        ix.shift = @intCast(30 - @max(1, std.math.log2_int_ceil(usize, nthreads)));
        if (stm_list.len > 0) {
            const Ctx = struct {
                doc: *Doc,
                ix: *NodeIndex,
                nums: []const u32,
                streams: []?*const Stream,
                ok: []bool,
                fn run(c: *const @This(), w: usize, i: usize) void {
                    const s = c.streams[i] orelse return;
                    c.ix.scanObjStm(c.doc, i, c.nums[i], s, &c.ix.locals[w], &c.ok[i]);
                }
            };
            const ctx = Ctx{ .doc = self, .ix = &ix, .nums = stm_list, .streams = streams, .ok = ok };
            parallel.forEachWorker(streams.len, &ctx, Ctx.run);
        }
        const t1 = std.time.nanoTimestamp();
        try ix.finish(self, gpa, ok, stm_list);
        const t2 = std.time.nanoTimestamp();
        try self.walkIndex(&ix);
        if (prof) std.debug.print("indice: {d} object streams ({d} MB, inflate {d} ms cpu, analisis {d} ms cpu), escaneo {d} ms, mapas {d} ms, recorrido {d} ms\n", .{ streams.len, scan_bytes.load(.monotonic) >> 20, scan_inflate_ns.load(.monotonic) / 1000000, scan_rest_ns.load(.monotonic) / 1000000, @divTrunc(t1 - tq2, 1000000), @divTrunc(t2 - t1, 1000000), @divTrunc(std.time.nanoTimestamp() - t2, 1000000) });
    }

    /// Números de los object streams que usa la xref, en orden. Deja en ix.stm_bits su mapa y en
    /// ix.xcount cuántas entradas apuntan a cada uno.
    fn objStmList(self: *Doc, ix: *NodeIndex) ![]u32 {
        const gpa = self.gpa;
        const n = self.xref.len;
        const nw = n / 64 + 1;
        const words = try gpa.alloc(u64, nw);
        ix.stm_bits = words;
        @memset(words, 0);
        const nch = (n + 0xFFFF) >> 16;
        const J = struct {
            t: *const XrefTab,
            words: []u64,
            rank: []const u32 = &.{},
            counts: [][]u32 = &.{},
            sums: [][]u64 = &.{},
            fn mark(j: *const @This(), ci: usize) void {
                const a0 = ci << 16;
                const a1 = @min(a0 + (1 << 16), j.t.len);
                var last: u64 = 0;
                for (a0..a1) |i| {
                    const e = j.t.get(i);
                    if (e == 0 or e & 1 != 0 or e == last) continue;
                    last = e;
                    const sn = (e >> 1) - 1;
                    if (sn >= j.t.len) continue;
                    // leer antes de escribir: tras los primeros, casi todos ya están puestos y la
                    // línea de caché no salta de un núcleo a otro
                    const m = @as(u64, 1) << @intCast(sn & 63);
                    if (@atomicLoad(u64, &j.words[sn >> 6], .monotonic) & m == 0)
                        _ = @atomicRmw(u64, &j.words[sn >> 6], .Or, m, .monotonic);
                }
            }
            fn count(j: *const @This(), w: usize, ci: usize) void {
                const a0 = ci << 16;
                const a1 = @min(a0 + (1 << 16), j.t.len);
                const c = j.counts[w];
                const h = j.sums[w];
                for (a0..a1) |i| {
                    const e = j.t.get(i);
                    if (e == 0 or e & 1 != 0) continue;
                    const sn = (e >> 1) - 1;
                    if (sn >= j.t.len) continue;
                    const r = NodeIndex.rankIn(j.words, j.rank, sn);
                    c[r] += 1;
                    h[r] +%= NodeIndex.mix(i);
                }
            }
        };
        var job = J{ .t = &self.xref, .words = words };
        if (nch > 1) parallel.forEach(nch, &job, J.mark) else if (nch == 1) job.mark(0);
        const rank = try NodeIndex.buildRank(gpa, words);
        defer gpa.free(rank);
        const cnt = rank[rank.len - 1];
        const list = try gpa.alloc(u32, cnt);
        errdefer gpa.free(list);
        var k: usize = 0;
        for (words, 0..) |wd, wi| {
            var b = wd;
            while (b != 0) : (b &= b - 1) {
                list[k] = @intCast(wi * 64 + @ctz(b));
                k += 1;
            }
        }
        // entradas por stream: cuentas por hilo, luego sumadas
        ix.xcount = try gpa.alloc(u32, cnt);
        @memset(ix.xcount, 0);
        ix.xsum = try gpa.alloc(u64, cnt);
        @memset(ix.xsum, 0);
        if (cnt > 0) {
            const nt = parallel.threadCount();
            const counts = try gpa.alloc([]u32, nt);
            defer gpa.free(counts);
            const flat = try gpa.alloc(u32, nt * cnt);
            defer gpa.free(flat);
            @memset(flat, 0);
            for (counts, 0..) |*c, w| c.* = flat[w * cnt ..][0..cnt];
            const sums = try gpa.alloc([]u64, nt);
            defer gpa.free(sums);
            const flat64 = try gpa.alloc(u64, nt * cnt);
            defer gpa.free(flat64);
            @memset(flat64, 0);
            for (sums, 0..) |*c, w| c.* = flat64[w * cnt ..][0..cnt];
            job.rank = rank;
            job.counts = counts;
            job.sums = sums;
            if (nch > 1) parallel.forEachWorker(nch, &job, J.count) else job.count(0, 0);
            for (counts, sums) |c, h| {
                for (ix.xcount, c) |*x, v| x.* += v;
                for (ix.xsum, h) |*x, v| x.* +%= v;
            }
        }
        return list;
    }

    fn walkIndex(self: *Doc, ix: *NodeIndex) !void {
        const gpa = self.gpa;
        var pages: std.ArrayList(u32) = .empty;
        var runs: std.ArrayList(AttrRun) = .empty;
        errdefer {
            pages.deinit(gpa);
            runs.deinit(gpa);
        }
        const root_opt = self.pages_root;
        // cada marco guarda sus hijos: del índice (traducidos) o, si no, números de objeto
        // copiados en `owned` (`raw`)
        const Frame = struct { kids: []const u32, owned: ?[]u32, kid: u32, raw: bool, m: u32, c: u32, r: u32, res: u32 };
        var stack: std.ArrayList(Frame) = .empty;
        defer {
            for (stack.items) |f| if (f.owned) |o| gpa.free(o);
            stack.deinit(gpa);
        }
        // visitados: los nodos del índice lo llevan en su cabecera; los demás, aquí (perezoso)
        var visited: ?std.DynamicBitSetUnmanaged = null;
        defer if (visited) |*v| v.deinit(gpa);
        var kids_tmp: std.ArrayList(u32) = .empty;
        defer kids_tmp.deinit(gpa);
        // Acotar la pre-reserva para que un /Count falsificado (p. ej. 99 999 999 en un PDF
        // diminuto) no reserve 400 MiB por adelantado; páginas reales crecen geométricamente.
        const cap_hint = @min(self.page_count, @min(self.xref.len, @as(usize, 262_144)));
        if (cap_hint > 0) try pages.ensureTotalCapacity(gpa, cap_hint);
        const Push = struct {
            fn frame(g: Allocator, got: NodeIndex.Got, parent: ?Frame) !Frame {
                var kids = got.kids;
                var owned: ?[]u32 = null;
                if (got.tmp) {
                    owned = try g.dupe(u32, kids);
                    kids = owned.?;
                }
                const p = parent orelse Frame{ .kids = &.{}, .owned = null, .kid = 0, .raw = false, .m = 0, .c = 0, .r = 0, .res = 0 };
                const num = got.num;
                return .{
                    .kids = kids,
                    .owned = owned,
                    .kid = 0,
                    .raw = got.raw,
                    .m = if (got.flags & F_MEDIA != 0) num else p.m,
                    .c = if (got.flags & F_CROP != 0) num else p.c,
                    .r = if (got.flags & F_ROT != 0) num else p.r,
                    .res = if (got.flags & F_RES != 0) num else p.res,
                };
            }
            /// ¿Ya visitado? Si no, queda marcado.
            fn seen(g: Allocator, vis: *?std.DynamicBitSetUnmanaged, max_n: usize, got: NodeIndex.Got) !bool {
                if (got.hdr) |h| {
                    if (h.* & NodeIndex.H_VISITED != 0) return true;
                    h.* |= NodeIndex.H_VISITED;
                    return false;
                }
                if (vis.* == null) vis.* = try std.DynamicBitSetUnmanaged.initEmpty(g, max_n);
                if (vis.*.?.isSet(got.num)) return true;
                vis.*.?.set(got.num);
                return false;
            }
        };
        if (root_opt) |root| {
            const rr = (try ix.get(self, root.num, &kids_tmp)) orelse return Error.Damaged;
            _ = try Push.seen(gpa, &visited, self.xref.len + 1, rr);
            try stack.append(gpa, try Push.frame(gpa, rr, null));
        } else {
            // /Pages directo (no referencia) en /Catalog: leer /Kids del diccionario raíz inline
            const pd = self.resolve(self.catalog().get("Pages") orelse return Error.Damaged).getDict() orelse return Error.Damaged;
            const ka = self.resolve(pd.get("Kids") orelse return Error.Damaged).getArray() orelse return Error.Damaged;
            kids_tmp.clearRetainingCapacity();
            for (ka) |k| if (k == .ref) try kids_tmp.append(gpa, k.ref.num);
            const owned = try gpa.dupe(u32, kids_tmp.items);
            errdefer gpa.free(owned);
            try stack.append(gpa, .{ .kids = owned, .owned = owned, .kid = 0, .raw = true, .m = 0, .c = 0, .r = 0, .res = 0 });
        }
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.kid >= top.kids.len) {
                if (top.owned) |o| gpa.free(o);
                _ = stack.pop();
                continue;
            }
            const kv = top.kids[top.kid];
            top.kid += 1;
            const fr = top.*;
            if (top.kid >= top.kids.len) {
                // recursión de cola: árboles degenerados sin pila
                if (top.owned) |o| gpa.free(o);
                _ = stack.pop();
            }
            var got: NodeIndex.Got = undefined;
            if (!fr.raw and kv & NodeIndex.T_MASK == NodeIndex.T_PAGE) {
                got = .{ .kind = K_PAGE, .flags = 0, .num = kv & ~NodeIndex.T_MASK, .kids = &.{}, .tmp = false, .raw = false };
            } else if (!fr.raw and kv & NodeIndex.T_MASK == NodeIndex.T_NODE) {
                got = ix.atLoc(kv & ~NodeIndex.T_MASK);
            } else {
                const kn = kv & ~NodeIndex.T_MASK;
                if (kn == 0 or kn >= self.xref.len) continue;
                got = (try ix.get(self, kn, &kids_tmp)) orelse continue;
            }
            if (got.kind == K_NODE) {
                if (try Push.seen(gpa, &visited, self.xref.len + 1, got)) continue;
                try stack.append(gpa, try Push.frame(gpa, got, fr));
            } else {
                const pi: u32 = @intCast(pages.items.len);
                if (pages.items.len < pages.capacity) pages.appendAssumeCapacity(got.num) else try pages.append(gpa, got.num);
                if (runs.items.len == 0 or !runSame(runs.items[runs.items.len - 1], fr.m, fr.c, fr.r, fr.res))
                    try runs.append(gpa, .{ .first = pi, .m = fr.m, .c = fr.c, .r = fr.r, .res = fr.res });
            }
        }
        self.page_index = .{
            .pages = try pages.toOwnedSlice(gpa),
            .runs = try runs.toOwnedSlice(gpa),
        };
        self.page_count = self.page_index.?.pages.len;
    }

    fn runSame(a: AttrRun, m: u32, c: u32, r: u32, res: u32) bool {
        return a.m == m and a.c == c and a.r == r and a.res == res;
    }
};

// ------------------------------------------------------------ xref stream en flujo

const XrefSub = struct { st: usize, cnt: usize, e0: usize };
const PngPred = struct { row: usize, bpp: usize };

/// Reparto de las entradas de un xref stream en la tabla, común a todos los caminos. Las
/// entradas son independientes: se pueden aplicar en cualquier orden y desde varios hilos
/// (cada número de objeto aparece una sola vez si las subsecciones no se solapan). Gana la
/// primera entrada vista: solo se escribe donde la tabla está a cero.
const XrefCore = struct {
    doc: *Doc,
    subs: []const XrefSub,
    w: [3]usize,
    esz: usize,
    total: usize,

    fn overlapping(c: *const XrefCore) bool {
        if (c.subs.len > 64) return true; // muchas: se asume que sí (en orden, igual de correcto)
        for (c.subs, 0..) |a, i| {
            for (c.subs[i + 1 ..]) |b| {
                if (a.st < b.st + b.cnt and b.st < a.st + a.cnt) return true;
            }
        }
        return false;
    }

    /// Primera subsección que contiene la entrada e (null: no hay tantas entradas).
    fn subOf(c: *const XrefCore, e: usize) ?usize {
        var lo: usize = 0;
        var hi: usize = c.subs.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (c.subs[mid].e0 + c.subs[mid].cnt <= e) lo = mid + 1 else hi = mid;
        }
        return if (lo < c.subs.len) lo else null;
    }

    /// Aplica las entradas completas de `b`, la primera de las cuales es la nº e.
    fn applyRange(c: *const XrefCore, e_in: usize, b: []const u8) void {
        var e = e_in;
        var p: usize = 0;
        var si = c.subOf(e) orelse return;
        while (p + c.esz <= b.len) {
            while (e >= c.subs[si].e0 + c.subs[si].cnt) {
                si += 1;
                if (si >= c.subs.len) return;
            }
            const sub = c.subs[si];
            const n = @min(sub.e0 + sub.cnt - e, (b.len - p) / c.esz);
            c.applySub(sub.st + (e - sub.e0), b[p..][0 .. n * c.esz], n);
            e += n;
            p += n * c.esz;
        }
    }

    fn applySub(c: *const XrefCore, num0: usize, b: []const u8, n: usize) void {
        if (c.doc.xref.wide) c.applySubT(u64, c.doc.xref.w64, num0, b, n) else c.applySubT(u32, c.doc.xref.w32, num0, b, n);
    }

    fn applySubT(c: *const XrefCore, comptime T: type, tab: []T, num0: usize, b: []const u8, n: usize) void {
        const w0 = c.w[0];
        const w1 = c.w[1];
        const esz = c.esz;
        const dlen = c.doc.data.len;
        const sh: u6 = @intCast(64 - 8 * @as(u32, @intCast(@max(w1, 1))));
        var q: usize = 0;
        for (0..n) |j| {
            // (el tercer campo, generación o índice, no se guarda)
            const f0: u64 = if (w0 == 1) b[q] else if (w0 == 0) 1 else readBE(b[q..][0..w0]);
            // campo 2: lectura de 8 bytes de una vez si cabe
            const f1: u64 = if (w1 == 0) 0 else if (q + w0 + 8 <= b.len) std.mem.readInt(u64, b[q + w0 ..][0..8], .big) >> sh else readBE(b[q + w0 ..][0..w1]);
            q += esz;
            const num = num0 + j;
            const v: u64 = switch (f0) {
                1 => if (f1 > 0) xFile(@min(f1, dlen)) else continue,
                2 => Doc.stmEntry(f1),
                else => continue,
            };
            if (tab[num] == 0) tab[num] = @intCast(v);
        }
    }

    /// Todo el flujo ya en memoria: en paralelo por trozos.
    fn applyBuffer(c: *const XrefCore, data: []const u8) void {
        const n = @min(c.total, data.len / c.esz);
        const J = struct {
            c: *const XrefCore,
            data: []const u8,
            n: usize,
            fn run(j: *const @This(), ci: usize) void {
                const a0 = ci * 65536;
                const a1 = @min(a0 + 65536, j.n);
                j.c.applyRange(a0, j.data[a0 * j.c.esz .. a1 * j.c.esz]);
            }
        };
        const job = J{ .c = c, .data = data, .n = n };
        const nch = (n + 65535) / 65536;
        if (nch > 1) parallel.forEach(nch, &job, J.run) else if (nch == 1) job.run(0);
    }
};

/// Consumidor en orden: entradas partidas entre entregas y, si hay, predictor PNG por filas.
const XrefOrdered = struct {
    core: *const XrefCore,
    e: usize = 0,
    part: [24]u8 = undefined,
    np: usize = 0,
    png: ?PngPred = null,
    cur: []u8 = &.{},
    prev: []u8 = &.{},
    outr: []u8 = &.{},
    have: usize = 0,

    fn initPng(o: *XrefOrdered, gpa: Allocator, p: PngPred) !void {
        o.cur = try gpa.alloc(u8, 1 + p.row);
        o.prev = try gpa.alloc(u8, p.row);
        @memset(o.prev, 0);
        o.outr = try gpa.alloc(u8, p.row);
        o.png = p;
    }
    fn deinit(o: *XrefOrdered, gpa: Allocator) void {
        if (o.cur.len > 0) gpa.free(o.cur);
        if (o.prev.len > 0) gpa.free(o.prev);
        if (o.outr.len > 0) gpa.free(o.outr);
    }

    pub fn consume(o: *XrefOrdered, b: []const u8) !void {
        if (o.e >= o.core.total) return;
        if (o.png == null) return o.feed(b);
        var i: usize = 0;
        while (i < b.len) {
            const n = @min(b.len - i, o.cur.len - o.have);
            @memcpy(o.cur[o.have..][0..n], b[i..][0..n]);
            o.have += n;
            i += n;
            if (o.have == o.cur.len) {
                o.unfilter();
                o.feed(o.outr);
                std.mem.swap([]u8, &o.prev, &o.outr);
                o.have = 0;
            }
        }
    }

    /// Una fila PNG (como filters.unpredict).
    fn unfilter(o: *XrefOrdered) void {
        const bpp = o.png.?.bpp;
        const s = o.cur[1..];
        const up = o.prev;
        const cur = o.outr;
        const row = cur.len;
        switch (o.cur[0]) {
            1 => for (0..row) |k| {
                cur[k] = s[k] +% (if (k >= bpp) cur[k - bpp] else 0);
            },
            2 => for (0..row) |k| {
                cur[k] = s[k] +% up[k];
            },
            3 => for (0..row) |k| {
                const a: u16 = if (k >= bpp) cur[k - bpp] else 0;
                cur[k] = s[k] +% @as(u8, @intCast((a + up[k]) / 2));
            },
            4 => for (0..row) |k| {
                const a: i16 = if (k >= bpp) cur[k - bpp] else 0;
                const bb: i16 = up[k];
                const cc: i16 = if (k >= bpp) up[k - bpp] else 0;
                const p = a + bb - cc;
                const pa = @abs(p - a);
                const pb = @abs(p - bb);
                const pc = @abs(p - cc);
                const pred: i16 = if (pa <= pb and pa <= pc) a else if (pb <= pc) bb else cc;
                cur[k] = s[k] +% @as(u8, @intCast(pred));
            },
            else => @memcpy(cur, s),
        }
    }

    fn feed(o: *XrefOrdered, b: []const u8) void {
        const esz = o.core.esz;
        var p: usize = 0;
        if (o.np > 0) {
            const n = @min(esz - o.np, b.len);
            @memcpy(o.part[o.np..][0..n], b[0..n]);
            o.np += n;
            p = n;
            if (o.np < esz) return;
            o.core.applyRange(o.e, o.part[0..esz]);
            o.e += 1;
            o.np = 0;
        }
        const whole = (b.len - p) / esz;
        if (whole > 0) {
            o.core.applyRange(o.e, b[p..][0 .. whole * esz]);
            o.e += whole;
            p += whole * esz;
        }
        if (p < b.len) {
            @memcpy(o.part[0 .. b.len - p], b[p..]);
            o.np = b.len - p;
        }
    }
};

/// Consumidor desordenado (varios hilos): las entradas enteras se aplican directamente; los
/// trozos de entradas partidas entre entregas esperan en `stash` a completarse.
const XrefUnordered = struct {
    core: *const XrefCore,
    gpa: Allocator,
    mu: std.Thread.Mutex = .{},
    stash: std.AutoHashMapUnmanaged(usize, Part) = .empty,
    oom: bool = false,
    const Part = struct { b: [24]u8 = undefined, n: usize = 0 };

    pub fn consumeAt(u: *XrefUnordered, _: usize, off: usize, bytes: []const u8) void {
        const esz = u.core.esz;
        var p = off;
        var b = bytes;
        const r = p % esz;
        if (r != 0) {
            const n = @min(esz - r, b.len);
            u.partial(p / esz, r, b[0..n]);
            p += n;
            b = b[n..];
        }
        const whole = b.len / esz;
        if (whole > 0) {
            u.core.applyRange(p / esz, b[0 .. whole * esz]);
            p += whole * esz;
            b = b[whole * esz ..];
        }
        if (b.len > 0) u.partial(p / esz, 0, b);
    }

    fn partial(u: *XrefUnordered, e: usize, at: usize, b: []const u8) void {
        if (e >= u.core.total) return;
        var full: [24]u8 = undefined;
        {
            u.mu.lock();
            defer u.mu.unlock();
            const gop = u.stash.getOrPut(u.gpa, e) catch {
                u.oom = true;
                return;
            };
            if (!gop.found_existing) gop.value_ptr.* = .{};
            @memcpy(gop.value_ptr.b[at..][0..b.len], b);
            gop.value_ptr.n += b.len;
            if (gop.value_ptr.n < u.core.esz) return;
            full = gop.value_ptr.b;
            _ = u.stash.remove(e);
        }
        u.core.applyRange(e, full[0..u.core.esz]);
    }
};

const K_NODE: u8 = 1;
const K_PAGE: u8 = 2;
const F_MEDIA: u8 = 1;
const F_CROP: u8 = 2;
const F_ROT: u8 = 4;
const F_RES: u8 = 8;

/// Registros compactos de nodos y páginas, rellenados en paralelo.
var scan_bytes = std.atomic.Value(usize).init(0);
var scan_inflate_ns = std.atomic.Value(u64).init(0);
var scan_rest_ns = std.atomic.Value(u64).init(0);

const NodeIndex = struct {
    const Rec = struct { kind: u8, flags: u8, kids_off: u32, kids_len: u32, worker: u8 };
    const Local = struct {
        /// registros de nodo seguidos: [cabecera, (nº de objeto si hereda algo), hijos...]
        words: std.ArrayList(u32) = .empty,
        /// nº de objeto de cada registro, en orden (solo hasta traducir los hijos)
        nums: std.ArrayList(u32) = .empty,
        /// objetos que se resuelven con el analizador completo (raros)
        others: std.ArrayList(u32) = .empty,
        /// memoria de trabajo del hilo, reutilizada de un object stream a otro
        arena: ?std.heap.ArenaAllocator = null,
        fn deinit(l: *Local, gpa: Allocator) void {
            l.words.deinit(gpa);
            l.nums.deinit(gpa);
            l.others.deinit(gpa);
            if (l.arena) |*a| a.deinit();
        }
    };
    const NONE: u32 = 0xFFFF_FFFF;
    // Cabecera de registro: bits 0..3 atributos heredables (F_*), bit 4 visitado, bits 5.. nº de
    // hijos. Si hay atributos, la palabra siguiente es el nº de objeto del nodo.
    const H_VISITED: u32 = 16;
    // Hijos traducidos (tras `finish`): 2 bits de tipo arriba.
    const T_SLOW: u32 = 0 << 30; // nº de objeto: analizador completo
    const T_PAGE: u32 = 1 << 30; // nº de objeto de una página
    const T_NODE: u32 = 2 << 30; // posición del registro: (hilo << shift) | palabra
    const T_MASK: u32 = 3 << 30;

    // Clases de los objetos de los object streams, sin escribir nada compartido mientras se
    // analizan (los hilos solo llenan sus listas; los mapas se hacen después, por tramos):
    //   nodo: tiene registro (node_bits)
    //   otro: no se entiende sin el analizador completo, no es diccionario o está repetido (other_bits)
    //   hoja: el resto de los objetos de un object stream en buen estado (stm_bits): diccionarios
    //         que no son nodos (si son hijos, páginas)
    // Solo cuenta el object stream al que apunta la xref y la primera copia del número, como en
    // loadObj; un stream cuyos objetos no cuadran con las entradas de la xref que apuntan a él
    // queda fuera de stm_bits (sus hojas se resuelven una a una): lo que dice el índice coincide
    // con lo que daría resolve.
    node_bits: []u64 = &.{},
    other_bits: []u64 = &.{},
    /// object streams usados por la xref y analizados sin problemas
    stm_bits: []u64 = &.{},
    /// por stream (en el orden de la lista): entradas de la xref que apuntan a él y objetos
    /// encontrados en él
    xcount: []u32 = &.{},
    found: []u32 = &.{},
    /// suma de mix(nº) de esas entradas: comparar conjuntos sin mirar la xref objeto a objeto
    xsum: []u64 = &.{},
    /// nodos (bits de node_bits) antes de cada bloque de 512 bits
    rank: []u32 = &.{},
    /// nº de orden entre los nodos -> (hilo << shift) | posición del registro en su `words`
    index: []u32 = &.{},
    locals: []Local = &.{},
    shift: u5 = 26,
    nbits: usize = 0,

    fn deinit(self: *NodeIndex, gpa: Allocator) void {
        inline for (.{ "node_bits", "other_bits", "stm_bits" }) |f| if (@field(self, f).len > 0) gpa.free(@field(self, f));
        inline for (.{ "xcount", "found", "xsum", "rank", "index" }) |f| if (@field(self, f).len > 0) gpa.free(@field(self, f));
    }

    /// Mezcla de 64 bits (splitmix64): la suma de mix(nº) identifica el conjunto de números.
    inline fn mix(x: u64) u64 {
        var z = x +% 0x9E3779B97F4A7C15;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    inline fn bitOf(bits: []const u64, n: usize) bool {
        return (bits[n >> 6] >> @intCast(n & 63)) & 1 != 0;
    }

    /// Rangos por bloques de 512 bits.
    fn buildRank(gpa: Allocator, bits: []const u64) ![]u32 {
        const nb = (bits.len + 7) / 8;
        const r = try gpa.alloc(u32, nb + 1);
        var acc: u32 = 0;
        for (0..nb) |b| {
            r[b] = acc;
            for (bits[b * 8 .. @min(b * 8 + 8, bits.len)]) |x| acc += @popCount(x);
        }
        r[nb] = acc;
        return r;
    }
    inline fn rankIn(bits: []const u64, rank: []const u32, n: usize) usize {
        const wi = n >> 6;
        const b = wi >> 3;
        var r: usize = rank[b];
        for (bits[b * 8 .. wi]) |x| r += @popCount(x);
        return r + @popCount(bits[wi] & ((@as(u64, 1) << @intCast(n & 63)) - 1));
    }

    /// ¿Hoja? Objeto de un object stream en buen estado que no es nodo ni otro.
    inline fn leafByXref(self: *const NodeIndex, doc: *const Doc, num: usize) bool {
        const e = doc.xref.get(num);
        if (e == 0 or e & 1 != 0) return false;
        const s = (e >> 1) - 1;
        return s < self.nbits and bitOf(self.stm_bits, s);
    }

    /// Tras el escaneo: mapas de bits, rangos y traducción de los hijos de cada registro.
    fn finish(self: *NodeIndex, doc: *Doc, gpa: Allocator, ok: []const bool, stm_list: []const u32) !void {
        // streams que no cuadran: fuera
        for (stm_list, 0..) |sn, i| {
            if (!ok[i] or self.found[i] != self.xcount[i]) self.stm_bits[sn >> 6] &= ~(@as(u64, 1) << @intCast(sn & 63));
        }
        const nw = self.nbits / 64 + 1;
        self.node_bits = try gpa.alloc(u64, nw);
        self.other_bits = try gpa.alloc(u64, nw);
        // mapas por tramos de palabras: cada hilo escribe solo el suyo (sin atómicas)
        const B = struct {
            ix: *NodeIndex,
            nch: usize,
            fn run(j: *const @This(), ci: usize) void {
                const ix = j.ix;
                const per = (ix.node_bits.len + j.nch - 1) / j.nch;
                const w0 = ci * per;
                const w1 = @min(w0 + per, ix.node_bits.len);
                if (w0 >= w1) return;
                @memset(ix.node_bits[w0..w1], 0);
                @memset(ix.other_bits[w0..w1], 0);
                const lo = w0 * 64;
                const hi = w1 * 64;
                for (ix.locals) |*l| {
                    for (l.nums.items) |n| {
                        if (n >= lo and n < hi) ix.node_bits[n >> 6] |= @as(u64, 1) << @intCast(n & 63);
                    }
                    for (l.others.items) |n| {
                        if (n >= lo and n < hi) ix.other_bits[n >> 6] |= @as(u64, 1) << @intCast(n & 63);
                    }
                }
            }
        };
        const bch = parallel.threadCount();
        const bj = B{ .ix = self, .nch = bch };
        parallel.forEach(bch, &bj, B.run);
        // un nodo que además salió como otro (no debería): otro
        for (self.node_bits, self.other_bits) |*a, b| a.* &= ~b;
        self.rank = try buildRank(gpa, self.node_bits);
        const nn = self.rank[self.rank.len - 1];
        if (nn > 0) {
            self.index = try gpa.alloc(u32, nn);
            @memset(self.index, NONE);
        }
        const J = struct {
            ix: *NodeIndex,
            doc: *Doc,
            fn place(j: *const @This(), w: usize) void {
                const ix = j.ix;
                const l = &ix.locals[w];
                const ws = l.words.items;
                var off: usize = 0;
                for (l.nums.items) |num| {
                    const h = ws[off];
                    if (bitOf(ix.node_bits, num)) ix.index[rankIn(ix.node_bits, ix.rank, num)] = (@as(u32, @intCast(w)) << ix.shift) | @as(u32, @intCast(off));
                    off += 1 + @as(usize, @intFromBool(h & 15 != 0)) + (h >> 5);
                }
            }
            fn translate(j: *const @This(), w: usize) void {
                const ix = j.ix;
                const l = &ix.locals[w];
                const ws = l.words.items;
                var off: usize = 0;
                for (l.nums.items) |_| {
                    const h = ws[off];
                    off += 1 + @as(usize, @intFromBool(h & 15 != 0));
                    for (ws[off..][0 .. h >> 5]) |*kid| kid.* = ix.tr(j.doc, kid.*);
                    off += h >> 5;
                }
            }
        };
        const job = J{ .ix = self, .doc = doc };
        parallel.forEach(self.locals.len, &job, J.place);
        parallel.forEach(self.locals.len, &job, J.translate);
        for (self.locals) |*l| {
            l.nums.deinit(gpa);
            l.nums = .empty;
        }
    }

    /// Hijo (nº de objeto) -> valor traducido.
    inline fn tr(self: *const NodeIndex, doc: *const Doc, k: u32) u32 {
        if (k == 0 or k >= self.nbits or k >= (1 << 30)) return T_SLOW | (k & ~T_MASK);
        if (bitOf(self.node_bits, k)) {
            const v = self.index[rankIn(self.node_bits, self.rank, k)];
            return if (v == NONE) T_SLOW | k else T_NODE | v;
        }
        if (bitOf(self.other_bits, k)) return T_SLOW | k;
        if (self.leafByXref(doc, k)) return T_PAGE | k;
        return T_SLOW | k;
    }

    const Got = struct { kind: u8, flags: u8, num: u32, kids: []const u32, tmp: bool, raw: bool, hdr: ?*u32 = null };

    /// Registro de un nodo del índice por su posición.
    inline fn atLoc(self: *NodeIndex, v: u32) Got {
        const ws = self.locals[v >> self.shift].words.items;
        const off = v & ((@as(u32, 1) << self.shift) - 1);
        const h = ws[off];
        const fl: u8 = @intCast(h & 15);
        const ko = off + 1 + @intFromBool(fl != 0);
        return .{ .kind = K_NODE, .flags = fl, .num = if (fl != 0) ws[off + 1] else 0, .kids = ws[ko..][0 .. h >> 5], .tmp = false, .raw = false, .hdr = &ws[off] };
    }

    /// Registro del objeto `num`: del índice (hijos traducidos) o, si no está, analizándolo
    /// ahora (los hijos quedan entonces en kids_tmp: `tmp`, sin traducir: `raw`).
    fn get(self: *NodeIndex, doc: *Doc, num: u32, kids_tmp: *std.ArrayList(u32)) !?Got {
        const v = self.tr(doc, num);
        switch (v & T_MASK) {
            T_PAGE => return .{ .kind = K_PAGE, .flags = 0, .num = num, .kids = &.{}, .tmp = false, .raw = false },
            T_NODE => return self.atLoc(v & ~T_MASK),
            else => {},
        }
        const d = doc.resolve(.{ .ref = .{ .num = num } }).getDict() orelse return null;
        kids_tmp.clearRetainingCapacity();
        const r = try recFromDict(doc.gpa, doc, d, kids_tmp);
        return .{ .kind = r.kind, .flags = r.flags, .num = num, .kids = kids_tmp.items[r.kids_off..][0..r.kids_len], .tmp = true, .raw = true };
    }

    fn recFromDict(gpa: Allocator, doc: ?*Doc, d: Dict, kids: *std.ArrayList(u32)) !Rec {
        var flags: u8 = 0;
        if (d.get("MediaBox") != null) flags |= F_MEDIA;
        if (d.get("CropBox") != null) flags |= F_CROP;
        if (d.get("Rotate") != null) flags |= F_ROT;
        if (d.get("Resources") != null) flags |= F_RES;
        var is_node = d.get("Kids") != null;
        if (d.get("Type")) |t| {
            if (t.isName("Page")) is_node = false;
            if (t.isName("Pages")) is_node = true;
        }
        const off: u32 = @intCast(kids.items.len);
        if (is_node) {
            var ko = d.get("Kids") orelse Obj.null;
            if (ko == .ref) {
                if (doc) |dd| ko = dd.resolve(ko) else ko = .null;
            }
            if (ko.getArray()) |a| {
                for (a) |k| {
                    if (k == .ref) try kids.append(gpa, k.ref.num);
                }
            }
        }
        return .{ .kind = if (is_node) K_NODE else K_PAGE, .flags = flags, .kids_off = off, .kids_len = @intCast(kids.items.len - off), .worker = 0 };
    }

    const Fast = union(enum) { skip, unknown, rec: Rec };

    inline fn isDelim(c: u8) bool {
        return switch (c) {
            ' ', '\n', '\r', '\t', 0x0C, 0, '/', '[', ']', '<', '>', '(', ')', '{', '}', '%' => true,
            else => false,
        };
    }

    /// Siguiente posición >= i con un carácter estructural (/ [ ] < > ( ) % { }); t.len si no hay.
    inline fn nextSpecial(t: []const u8, i_in: usize) usize {
        var i = i_in;
        const V = @Vector(32, u8);
        while (i + 32 <= t.len) : (i += 32) {
            const v: V = t[i..][0..32].*;
            const m = (v == @as(V, @splat('/'))) | (v == @as(V, @splat('['))) | (v == @as(V, @splat(']'))) |
                (v == @as(V, @splat('<'))) | (v == @as(V, @splat('>'))) | (v == @as(V, @splat('('))) |
                (v == @as(V, @splat(')'))) | (v == @as(V, @splat('%'))) | (v == @as(V, @splat('{'))) | (v == @as(V, @splat('}')));
            const bits: u32 = @bitCast(m);
            if (bits != 0) return i + @ctz(bits);
        }
        while (i < t.len) : (i += 1) {
            switch (t[i]) {
                '/', '[', ']', '<', '>', '(', ')', '%', '{', '}' => return i,
                else => {},
            }
        }
        return t.len;
    }

    /// Lectura directa, byte a byte, de un diccionario sencillo (sin cadenas, comentarios ni '#').
    /// .skip: no es nodo ni página; .unknown: forma rara, que decida quickRec.
    fn fastRec(t: []const u8, gpa: Allocator, kids: *std.ArrayList(u32)) !Fast {
        var i: usize = 0;
        while (i < t.len and (t[i] == ' ' or t[i] == '\n' or t[i] == '\r' or t[i] == '\t')) i += 1;
        if (i + 1 >= t.len or t[i] != '<' or t[i + 1] != '<') return .skip;
        i += 2;
        var flags: u8 = 0;
        var has_kids = false;
        var typ: u8 = 0;
        const off: u32 = @intCast(kids.items.len);
        var depth: u32 = 0; // anidamiento dentro de valores ([ ] y << >>)
        while (i < t.len) {
            const c = t[i];
            switch (c) {
                ' ', '\n', '\r', '\t', 0x0C, 0 => i += 1,
                '/' => {
                    var e = i + 1;
                    while (e < t.len and !isDelim(t[e])) : (e += 1) {
                        if (t[e] == '#') {
                            kids.items.len = off;
                            return .unknown;
                        }
                    }
                    const n = t[i + 1 .. e];
                    i = e;
                    if (depth != 0) continue;
                    if (n.len < 4) continue;
                    switch (n[0]) {
                        'K' => if (eq(n, "Kids")) {
                            if (has_kids) {
                                kids.items.len = off;
                                return .unknown;
                            }
                            has_kids = true;
                            while (i < t.len and (t[i] == ' ' or t[i] == '\n' or t[i] == '\r' or t[i] == '\t')) i += 1;
                            if (i >= t.len or t[i] != '[') {
                                kids.items.len = off;
                                return .unknown;
                            }
                            i += 1;
                            // [ n g R n g R ... ]
                            var nums: [3]u64 = undefined;
                            var k: u32 = 0;
                            while (true) {
                                while (i < t.len and (t[i] == ' ' or t[i] == '\n' or t[i] == '\r' or t[i] == '\t')) i += 1;
                                if (i >= t.len) {
                                    kids.items.len = off;
                                    return .unknown;
                                }
                                const d = t[i];
                                if (d == ']') {
                                    if (k != 0) {
                                        kids.items.len = off;
                                        return .unknown;
                                    }
                                    i += 1;
                                    break;
                                }
                                if (d >= '0' and d <= '9' and k < 2) {
                                    var v: u64 = 0;
                                    while (i < t.len and t[i] >= '0' and t[i] <= '9') : (i += 1) {
                                        v = v * 10 + (t[i] - '0');
                                        if (v > std.math.maxInt(u32)) {
                                            kids.items.len = off;
                                            return .unknown;
                                        }
                                    }
                                    nums[k] = v;
                                    k += 1;
                                } else if (d == 'R' and k == 2 and (i + 1 >= t.len or isDelim(t[i + 1]))) {
                                    try kids.append(gpa, @intCast(nums[0]));
                                    k = 0;
                                    i += 1;
                                } else {
                                    kids.items.len = off;
                                    return .unknown;
                                }
                            }
                        },
                        'T' => if (eq(n, "Type")) {
                            // el valor debe ser un nombre directo
                            while (i < t.len and (t[i] == ' ' or t[i] == '\n' or t[i] == '\r' or t[i] == '\t')) i += 1;
                            if (i >= t.len or t[i] != '/') {
                                kids.items.len = off;
                                return .unknown;
                            }
                            var e2 = i + 1;
                            while (e2 < t.len and !isDelim(t[e2])) : (e2 += 1) {
                                if (t[e2] == '#') {
                                    kids.items.len = off;
                                    return .unknown;
                                }
                            }
                            const tn = t[i + 1 .. e2];
                            i = e2;
                            if (eq(tn, "Page")) typ = 1 else if (eq(tn, "Pages")) typ = 2;
                        },
                        'M' => if (eq(n, "MediaBox")) {
                            flags |= F_MEDIA;
                        },
                        'C' => if (eq(n, "CropBox")) {
                            flags |= F_CROP;
                        },
                        'R' => if (eq(n, "Rotate")) {
                            flags |= F_ROT;
                        } else if (eq(n, "Resources")) {
                            flags |= F_RES;
                        },
                        else => {},
                    }
                },
                '[' => {
                    depth += 1;
                    i += 1;
                },
                ']' => {
                    if (depth == 0) {
                        kids.items.len = off;
                        return .unknown;
                    }
                    depth -= 1;
                    i += 1;
                },
                '<' => {
                    if (i + 1 < t.len and t[i + 1] == '<') {
                        depth += 1;
                        i += 2;
                    } else {
                        // cadena hexadecimal
                        const e = std.mem.indexOfScalarPos(u8, t, i + 1, '>') orelse {
                            kids.items.len = off;
                            return .unknown;
                        };
                        i = e + 1;
                    }
                },
                '>' => {
                    if (i + 1 < t.len and t[i + 1] == '>') {
                        if (depth == 0) {
                            if (!has_kids and typ == 0) {
                                kids.items.len = off;
                                return .skip;
                            }
                            var is_node = has_kids;
                            if (typ == 1) is_node = false;
                            if (typ == 2) is_node = true;
                            if (!is_node) kids.items.len = off;
                            return .{ .rec = .{ .kind = if (is_node) K_NODE else K_PAGE, .flags = flags, .kids_off = off, .kids_len = @intCast(kids.items.len - off), .worker = 0 } };
                        }
                        depth -= 1;
                        i += 2;
                    } else {
                        kids.items.len = off;
                        return .unknown;
                    }
                },
                '(' => {
                    // cadena literal: paréntesis equilibrados y escapes
                    var lvl: u32 = 1;
                    i += 1;
                    while (i < t.len and lvl > 0) : (i += 1) {
                        switch (t[i]) {
                            '\\' => i += 1,
                            '(' => lvl += 1,
                            ')' => lvl -= 1,
                            else => {},
                        }
                    }
                    if (lvl != 0) {
                        kids.items.len = off;
                        return .unknown;
                    }
                },
                ')', '%', '{', '}' => {
                    kids.items.len = off;
                    return .unknown;
                },
                else => {
                    // números, palabras clave, espacios: salto directo al siguiente carácter estructural
                    i = nextSpecial(t, i + 1);
                },
            }
        }
        kids.items.len = off;
        return .unknown;
    }

    /// Lectura rápida (sin reservar memoria) de un diccionario de nodo o página. null: no se
    /// entiende sin el analizador completo (nombres con #, Kids indirecto, rarezas); se resolverá luego.
    fn quickRec(data: []const u8, start: usize, gpa: Allocator, kids: *std.ArrayList(u32)) !?Rec {
        var lx = syn.Lexer.init(data);
        lx.pos = start;
        if (lx.next() != .dict_open) return null;
        var flags: u8 = 0;
        var has_kids = false;
        var typ: u8 = 0; // 1 Page, 2 Pages
        const off: u32 = @intCast(kids.items.len);
        errdefer kids.items.len = off;
        while (true) {
            const k = lx.next();
            switch (k) {
                .dict_close => break,
                .name => |n| {
                    if (std.mem.indexOfScalar(u8, n, '#') != null) {
                        kids.items.len = off;
                        return null;
                    }
                    if (std.mem.eql(u8, n, "Kids")) {
                        has_kids = true;
                        if (lx.next() != .array_open) {
                            kids.items.len = off;
                            return null;
                        }
                        while (true) {
                            const a = lx.next();
                            switch (a) {
                                .array_close => break,
                                .int => |num| {
                                    const g = lx.next();
                                    const r = lx.next();
                                    if (g != .int or r != .keyword or !std.mem.eql(u8, r.keyword, "R") or num < 0 or num > std.math.maxInt(u32)) {
                                        kids.items.len = off;
                                        return null;
                                    }
                                    try kids.append(gpa, @intCast(num));
                                },
                                else => {
                                    kids.items.len = off;
                                    return null;
                                },
                            }
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, n, "Type")) {
                        const t = lx.next();
                        if (t == .name) {
                            if (std.mem.eql(u8, t.name, "Page")) typ = 1;
                            if (std.mem.eql(u8, t.name, "Pages")) typ = 2;
                            continue;
                        }
                        if (!skipValue(&lx, t)) {
                            kids.items.len = off;
                            return null;
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, n, "MediaBox")) flags |= F_MEDIA;
                    if (std.mem.eql(u8, n, "CropBox")) flags |= F_CROP;
                    if (std.mem.eql(u8, n, "Rotate")) flags |= F_ROT;
                    if (std.mem.eql(u8, n, "Resources")) flags |= F_RES;
                    if (!skipValue(&lx, lx.next())) {
                        kids.items.len = off;
                        return null;
                    }
                },
                else => {
                    kids.items.len = off;
                    return null;
                },
            }
        }
        var is_node = has_kids;
        if (typ == 1) is_node = false;
        if (typ == 2) is_node = true;
        if (!is_node) kids.items.len = off;
        return .{ .kind = if (is_node) K_NODE else K_PAGE, .flags = flags, .kids_off = off, .kids_len = @intCast(kids.items.len - off), .worker = 0 };
    }

    /// Salta un valor ya empezado por `t` (referencias "n g R" incluidas). false si no se entiende.
    fn skipValue(lx: *syn.Lexer, t: syn.Tok) bool {
        switch (t) {
            .int => {
                const save = lx.pos;
                const g = lx.next();
                if (g == .int) {
                    const r = lx.next();
                    if (r == .keyword and std.mem.eql(u8, r.keyword, "R")) return true;
                }
                lx.pos = save;
                return true;
            },
            .real, .name, .lit_string, .hex_string => return true,
            .keyword => |kw| return std.mem.eql(u8, kw, "true") or std.mem.eql(u8, kw, "false") or std.mem.eql(u8, kw, "null"),
            .array_open, .dict_open => {
                var depth: usize = 1;
                while (depth > 0) {
                    switch (lx.next()) {
                        .eof => return false,
                        .array_open, .dict_open => depth += 1,
                        .array_close, .dict_close => depth -= 1,
                        else => {},
                    }
                }
                return true;
            },
            else => return false,
        }
    }

    /// ¿Hay en p "/Kids", "/Pages" o un '#'? Solo los objetos con alguno pueden ser nodos (o
    /// llevar nombres escritos con escapes): los demás no hace falta analizarlos.
    inline fn hitAt(t: []const u8, p: usize) bool {
        if (t[p] == '#') return true;
        if (t[p] != '/') return false;
        const r = t[p + 1 ..];
        return std.mem.startsWith(u8, r, "Kids") or std.mem.startsWith(u8, r, "Pages");
    }

    /// Marca en `cand` los objetos (desplazamientos crecientes) con algún hitAt. Prefiltro
    /// vectorial: '/' seguido de "Ki" o "Pag", o '#'.
    fn markCandidates(data: []const u8, first: usize, offs: []const u32, cand: []u8) void {
        const n = offs.len;
        var k: usize = 0;
        var next: usize = if (n > 1) first + offs[1] else data.len;
        const V = @Vector(32, u8);
        var i: usize = first + offs[0];
        while (i + 37 <= data.len) : (i += 32) {
            const v0: V = data[i..][0..32].*;
            const v1: V = data[i + 1 ..][0..32].*;
            const v2: V = data[i + 2 ..][0..32].*;
            const v3: V = data[i + 3 ..][0..32].*;
            const v4: V = data[i + 4 ..][0..32].*;
            const v5: V = data[i + 5 ..][0..32].*;
            const sl: @Vector(32, bool) = v0 == @as(V, @splat('/'));
            const ki = (v1 == @as(V, @splat('K'))) & (v2 == @as(V, @splat('i')));
            const pag = (v1 == @as(V, @splat('P'))) & (v2 == @as(V, @splat('a'))) & (v3 == @as(V, @splat('g'))) & (v4 == @as(V, @splat('e'))) & (v5 == @as(V, @splat('s')));
            const m = (sl & (ki | pag)) | (v0 == @as(V, @splat('#')));
            var bits: u32 = @bitCast(m);
            while (bits != 0) : (bits &= bits - 1) {
                const p = i + @ctz(bits);
                if (!hitAt(data, p)) continue;
                while (p >= next and k + 1 < n) {
                    k += 1;
                    next = if (k + 1 < n) first + offs[k + 1] else data.len;
                }
                cand[k] = 1;
            }
        }
        while (i < data.len) : (i += 1) {
            if (!hitAt(data, i)) continue;
            while (i >= next and k + 1 < n) {
                k += 1;
                next = if (k + 1 < n) first + offs[k + 1] else data.len;
            }
            cand[k] = 1;
        }
    }

    inline fn isWs(c: u8) bool {
        return c == ' ' or c == '\n' or c == '\r' or c == '\t' or c == 0x0C or c == 0;
    }
    fn startsDict(t: []const u8) bool {
        var i: usize = 0;
        while (i < t.len and isWs(t[i])) i += 1;
        return i + 1 < t.len and t[i] == '<' and t[i + 1] == '<';
    }
    /// Diccionario corriente: empieza por "<<" y acaba en ">>".
    fn plainDict(t: []const u8) bool {
        var e = t.len;
        while (e > 0 and isWs(t[e - 1])) e -= 1;
        return e >= 4 and t[e - 1] == '>' and t[e - 2] == '>' and startsDict(t[0..e]);
    }

    /// Descomprime el object stream nº i de la lista y clasifica sus objetos. Solo escribe en
    /// lo del hilo (`local`) y en found[i]/ok[i].
    fn scanObjStm(self: *NodeIndex, doc: *Doc, i: usize, sn: u32, s: *const Stream, local: *Local, ok: *bool) void {
        const gpa = doc.gpa;
        if (local.arena == null) local.arena = std.heap.ArenaAllocator.init(@import("heap.zig").page);
        const arena_state = &local.arena.?;
        defer _ = arena_state.reset(.retain_capacity);
        const ar = arena_state.allocator();
        const t0 = std.time.nanoTimestamp();
        const os = decodeObjStmWith(ar, ar, doc, s, false) catch return;
        // lo comprimido ya no hace falta: fuera del conjunto de trabajo
        doc.releaseRaw(s.raw);
        _ = scan_bytes.fetchAdd(os.data.len, .monotonic);
        const t1 = std.time.nanoTimestamp();
        _ = scan_inflate_ns.fetchAdd(@intCast(t1 - t0), .monotonic);
        defer _ = scan_rest_ns.fetchAdd(@intCast(std.time.nanoTimestamp() - t1), .monotonic);
        const n = os.nums.len;
        const data = os.data;
        // con desplazamientos crecientes cada objeto acaba donde empieza el siguiente y basta el
        // prefiltro; si no, todo por el análisis exacto
        var mono = n > 0 and os.first + os.offs[n - 1] < data.len;
        for (1..n) |k| {
            if (os.offs[k] <= os.offs[k - 1]) {
                mono = false;
                break;
            }
        }
        const cand = ar.alloc(u8, n) catch return;
        @memset(cand, 0);
        if (mono) markCandidates(data, os.first, os.offs, cand);
        // números ya vistos en este stream (tabla abierta: la primera copia manda)
        var hb: u6 = 4;
        while ((@as(usize, 1) << hb) < 2 * n and hb < 40) hb += 1;
        const seen = ar.alloc(u32, @as(usize, 1) << hb) catch return;
        @memset(seen, 0);
        const hmask = seen.len - 1;
        const want = xStm(sn);
        const lim: usize = (@as(usize, 1) << self.shift) - 2;
        const t = &doc.xref;
        // 1. repetidos (marcados con el bit 1 de cand) y conjunto de números del stream
        var dcount: u32 = 0;
        var dsum: u64 = 0;
        for (os.nums, 0..) |num, k| {
            if (num >= t.len) continue;
            var h = (@as(usize, num) *% 0x9E3779B1) >> 7 & hmask;
            var dup = false;
            while (seen[h] != 0) : (h = (h + 1) & hmask) {
                if (seen[h] == num + 1) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                cand[k] |= 2;
                continue;
            }
            seen[h] = num + 1;
            dcount += 1;
            dsum +%= mix(num);
        }
        // si coincide con el de las entradas de la xref que apuntan aquí, todos los números son
        // de este stream y no hace falta mirar la xref objeto a objeto (accesos al azar)
        const same = dcount == self.xcount[i] and dsum == self.xsum[i];
        var nfound: u32 = 0;
        for (0..n) |k| {
            const num = os.nums[k];
            if (num >= t.len) continue;
            if (!same and t.get(num) != want) continue;
            if (cand[k] & 2 != 0) {
                // repetido: que lo resuelva loadObj (la primera copia)
                if (t.get(num) == want) local.others.append(gpa, num) catch return;
                continue;
            }
            nfound += 1;
            const start = os.first + os.offs[k];
            if (start >= data.len) {
                local.others.append(gpa, num) catch return;
                continue;
            }
            const nx = if (k + 1 < n) os.first + os.offs[k + 1] else 0;
            if (mono and k + 1 < n and cand[k] & 1 == 0) {
                // hoja si es un diccionario corriente (no se apunta nada)
                if (!plainDict(data[start..nx])) local.others.append(gpa, num) catch return;
                continue;
            }
            const end = if (k + 1 < n and nx > start and nx <= data.len) nx else @min(data.len, start + 4096);
            const txt = data[start..end];
            const base = local.words.items.len;
            if (base >= lim) {
                local.others.append(gpa, num) catch return;
                continue;
            }
            // cabecera y hueco para el número; se quita si no hereda nada
            local.words.appendSlice(gpa, &.{ 0, num }) catch return;
            const fast = fastRec(txt, gpa, &local.words) catch null;
            const rec: ?Rec = if (fast) |f| switch (f) {
                .skip => null,
                .rec => |r| r,
                .unknown => blk: {
                    if (std.mem.indexOf(u8, txt, "/Kids") == null and std.mem.indexOf(u8, txt, "/Page") == null) break :blk null;
                    break :blk quickRec(data, start, gpa, &local.words) catch null;
                },
            } else null;
            const r = rec orelse {
                local.words.items.len = base;
                // .skip de un diccionario (ni Kids ni Type): una hoja
                const leaf = fast != null and fast.? == .skip and startsDict(txt);
                if (!leaf) local.others.append(gpa, num) catch return;
                continue;
            };
            if (r.kind != K_NODE) {
                local.words.items.len = base;
                continue;
            }
            if (base + 2 + r.kids_len >= lim or r.kids_len >= (1 << 26)) {
                local.words.items.len = base;
                local.others.append(gpa, num) catch return;
                continue;
            }
            local.nums.append(gpa, num) catch return;
            const ws = local.words.items;
            ws[base] = @as(u32, r.flags) | (r.kids_len << 5);
            if (r.flags == 0) {
                // sin atributos: fuera el hueco del número
                std.mem.copyForwards(u32, ws[base + 1 ..][0..r.kids_len], ws[base + 2 ..][0..r.kids_len]);
                local.words.items.len -= 1;
            }
        }
        self.found[i] = nfound;
        ok.* = true;
    }
};

fn freeObjStm(gpa: Allocator, s: *ObjStm) void {
    gpa.free(s.data);
    if (s.alloc_len > 0) {
        gpa.free(s.nums.ptr[0..s.alloc_len]);
        gpa.free(s.offs.ptr[0..s.alloc_len]);
    }
    gpa.destroy(s);
}

fn decodeObjStm(gpa: Allocator, doc: *Doc, s: *const Stream) !*ObjStm {
    return decodeObjStmWith(gpa, gpa, doc, s, true);
}

/// Decodifica un object stream. Seguro entre hilos con `resolve_refs = false` (N y First directos).
fn decodeObjStmWith(gpa: Allocator, data_alloc: Allocator, doc: *Doc, s: *const Stream, resolve_refs: bool) !*ObjStm {
    const n_raw_o = s.dict.get("N") orelse return Error.Damaged;
    const f_raw_o = s.dict.get("First") orelse return Error.Damaged;
    const n_o = if (resolve_refs) doc.resolve(n_raw_o) else n_raw_o;
    const f_o = if (resolve_refs) doc.resolve(f_raw_o) else f_raw_o;
    const n_raw: usize = @intCast(std.math.clamp(n_o.asInt() orelse 0, 0, 10_000_000));
    const first: usize = @intCast(std.math.clamp(f_o.asInt() orelse 0, 0, 64 << 20));
    const data = try doc.decodeStreamRaw(s, data_alloc, 64 << 20);
    errdefer data_alloc.free(data);
    const hdr = data[0..@min(first, data.len)];
    // Cada par "num off" ocupa al menos 2 bytes en la cabecera: acotar por hdr.len evita
    // reservas de 80 MB por un /N falsificado en streams pequeños.
    const n = @min(n_raw, (hdr.len + 1) / 2);
    const nums: []u32 = if (n > 0) try gpa.alloc(u32, n) else &.{};
    errdefer if (n > 0) gpa.free(nums);
    const offs: []u32 = if (n > 0) try gpa.alloc(u32, n) else &.{};
    errdefer if (n > 0) gpa.free(offs);
    var k = headerFast(hdr, nums, offs);
    if (k == std.math.maxInt(usize)) {
        // algo distinto de dígitos y espacios: el analizador léxico
        var lx = syn.Lexer.init(hdr);
        k = 0;
        while (k < n) : (k += 1) {
            const a = lx.next();
            const b = lx.next();
            if (a != .int or b != .int) break;
            nums[k] = @intCast(std.math.clamp(a.int, 0, std.math.maxInt(u32)));
            offs[k] = @intCast(std.math.clamp(b.int, 0, std.math.maxInt(u32)));
        }
    }
    var sorted = k > 1;
    if (sorted) {
        for (1..k) |idx| {
            if (nums[idx] <= nums[idx - 1]) {
                sorted = false;
                break;
            }
        }
    }
    const os = try gpa.create(ObjStm);
    os.* = .{ .data = data, .first = first, .nums = nums[0..k], .offs = offs[0..k], .alloc_len = n, .sorted = sorted };
    return os;
}

/// Cabecera "num off num off ..." con solo dígitos y espacios (lo normal). Devuelve los pares
/// leídos (hasta nums.len), o maxInt si aparece cualquier otra cosa.
fn headerFast(h: []const u8, nums: []u32, offs: []u32) usize {
    var i: usize = 0;
    var k: usize = 0;
    var half = false;
    while (k < nums.len) {
        while (i < h.len and NodeIndex.isWs(h[i])) i += 1;
        if (i >= h.len) break;
        var v: u64 = 0;
        const s0 = i;
        while (i < h.len and h[i] >= '0' and h[i] <= '9') : (i += 1) {
            if (i - s0 >= 10) return std.math.maxInt(usize);
            v = v * 10 + (h[i] - '0');
        }
        // otro carácter, número enorme o pegado a algo que no es espacio
        if (i == s0 or i - s0 > 10 or (i < h.len and !NodeIndex.isWs(h[i]))) return std.math.maxInt(usize);
        const x: u32 = @intCast(@min(v, std.math.maxInt(u32)));
        if (half) {
            offs[k] = x;
            k += 1;
        } else nums[k] = x;
        half = !half;
    }
    return k;
}

fn readBE(b: []const u8) u64 {
    var v: u64 = 0;
    for (b) |c| v = (v << 8) | c;
    return v;
}

inline fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Abre un PDF hecho con estos objetos (sin xref: se reconstruye).
fn testDoc(comptime objs: []const []const u8, comptime trailer: []const u8) !*Doc {
    comptime var s: []const u8 = "%PDF-1.7\n";
    inline for (objs, 1..) |o, i| s = s ++ std.fmt.comptimePrint("{d} 0 obj\n{s}\nendobj\n", .{ i, o });
    return Doc.openMemory(std.testing.allocator, s ++ "trailer\n<</Root 1 0 R" ++ trailer ++ ">>\n%%EOF\n");
}

test "/Pages apunta a una página suelta" {
    const d = try testDoc(&.{
        "<</Type/Catalog/Pages 3 0 R>>",
        "<</Type/Pages/Kids[3 0 R]/Count 1/MediaBox[0 0 50 70]>>",
        "<</Type/Page/Parent 2 0 R>>",
    }, "");
    defer d.close();
    try std.testing.expectEqual(@as(usize, 1), d.page_count);
    const p = try d.getPage(0);
    try std.testing.expectEqual([4]f64{ 0, 0, 50, 70 }, p.media);
}

test "cifrado que solo afecta a los adjuntos: sin contraseña se ve la página, y solo entonces" {
    const enc = struct {
        fn f(comptime stmf: []const u8) []const u8 {
            // (ninguna contraseña da estos /O y /U)
            return "<</Filter/Standard/V 5/R 6/Length 256/P -4/O<" ++ "11" ** 48 ++ ">/U<" ++ "22" ** 48 ++ ">/OE<" ++ "33" ** 32 ++ ">/UE<" ++ "44" ** 32 ++
                ">/CF<</StdCF<</CFM/AESV3/Length 32>>>>/StmF/" ++ stmf ++ "/StrF/Identity/EFF/StdCF>>";
        }
    }.f;
    const cat = "<</Type/Catalog/Pages 2 0 R>>";
    const pages = "<</Type/Pages/Kids[3 0 R 5 0 R]/Count 2>>";
    const page = "<</Type/Page/Parent 2 0 R/Contents 4 0 R>>";
    const plain = "<</Length 3>>stream\nq Q\nendstream";
    const page2 = "<</Type/Page/Parent 2 0 R/Contents 6 0 R>>";
    const own = "<</Length 3/Filter/Crypt/DecodeParms<</Name/StdCF>>>>stream\nq Q\nendstream";
    const file = "<</Type/EmbeddedFile/Length 3>>stream\nq Q\nendstream";
    const d = try testDoc(&.{ cat, pages, page, plain, page2, own, file, enc("Identity") }, "/Encrypt 8 0 R");
    defer d.close();
    const p = try d.getPage(0);
    const c = try d.decodeStreamRaw(d.getDictKey(p.dict, "Contents").stream, std.testing.allocator, 100);
    defer std.testing.allocator.free(c);
    try std.testing.expectEqualStrings("q Q", c);
    // el contenido con el filtro cerrado, y el adjunto, no
    try std.testing.expectError(Error.Encrypted, d.getPage(1));
    try std.testing.expectError(Error.Encrypted, d.decodeStreamRaw(d.getObj(.{ .num = 7 }).stream, std.testing.allocator, 100));
    // si los streams van cifrados, no se abre
    try std.testing.expectError(Error.Encrypted, testDoc(&.{ cat, pages, page, plain, page2, own, file, enc("StdCF") }, "/Encrypt 8 0 R"));
}

test "reconstrucción: miles de trailer rotos no se leen todos, y vale el último bueno" {
    const gpa = std.testing.allocator;
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(gpa);
    try f.appendSlice(gpa, "%PDF-1.7\n1 0 obj\n<</Type/Catalog/Pages 2 0 R>>\nendobj\n2 0 obj\n<</Type/Pages/Kids[3 0 R]/Count 1>>\nendobj\n" ++
        "3 0 obj\n<</Type/Page/Parent 2 0 R/MediaBox[0 0 9 9]>>\nendobj\ntrailer\n<</Root 7 0 R>>\ntrailer\n<</Root 1 0 R>>\ntrailer\n<</Size 4>>\n");
    {
        const d = try Doc.openMemory(gpa, f.items);
        defer d.close();
        try std.testing.expectEqual(@as(usize, 1), d.page_count);
    }
    for (0..200000) |_| try f.appendSlice(gpa, "trailer(");
    var t = try std.time.Timer.start();
    const d = try Doc.openMemory(gpa, f.items);
    defer d.close();
    try std.testing.expectEqual(@as(usize, 1), d.page_count);
    try std.testing.expect(t.read() < 20 * std.time.ns_per_s);
}

test "streams sin endstream: la búsqueda recordada da lo mismo que buscar cada vez" {
    const d = try testDoc(&.{ "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[]/Count 0>>", "<<>>stream\nuno\nendstream", "<<>>stream\ndos\nendstream" }, "");
    defer d.close();
    // hacia delante, hacia atrás, repetidos y hasta donde ya no hay
    const n = d.data.len;
    for ([_]usize{ 1, 5, n / 2, 9, n - 1, n / 2, n - 3, n, 1, n - 20, n / 3 }) |from| {
        try std.testing.expectEqual(std.mem.indexOfPos(u8, d.data, from, "endstream"), d.findEndstream(from));
    }
}

test "headerFast: número de más de 10 dígitos no desborda u64 en ReleaseSafe" {
    var nums: [4]u32 = undefined;
    var offs: [4]u32 = undefined;
    try std.testing.expectEqual(std.math.maxInt(usize), headerFast("9999999999999999999999999 0", &nums, &offs));
    try std.testing.expectEqual(@as(usize, 1), headerFast("4294967295 123", &nums, &offs));
    try std.testing.expectEqual(@as(u32, 4294967295), nums[0]);
    try std.testing.expectEqual(@as(u32, 123), offs[0]);
}

test "walkIndex no pre-reserva 400 MiB ante /Count falsificado" {
    const d = try testDoc(&.{
        "<</Type/Catalog/Pages 2 0 R>>",
        "<</Type/Pages/Kids[3 0 R]/Count 99999999>>",
        "<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>",
    }, "");
    defer d.close();
    try d.buildPageIndex();
    try std.testing.expectEqual(@as(usize, 1), d.page_count);
}

test "ObjStm con /N y /First indirectos se resuelve correctamente" {
    const d = try testDoc(&.{
        "<</Type/Catalog/Pages 2 0 R>>",
        "<</Type/Pages/Kids[3 0 R]/Count 1>>",
        "<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>",
        "1",
        "4",
        "<</Type/ObjStm/N 4 0 R/First 5 0 R/Length 16>>stream\n7 0 <</Foo 42>>\nendstream",
    }, "");
    defer d.close();
    const os = try d.getObjStm(6);
    try std.testing.expectEqual(@as(usize, 1), os.nums.len);
    try std.testing.expectEqual(@as(u32, 7), os.nums[0]);
}
