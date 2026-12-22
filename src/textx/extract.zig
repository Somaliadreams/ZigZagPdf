//! Extracción de texto de una página: recorre el contenido (y los Form XObject anidados),
//! sigue el estado de texto y la CTM, y emite un carácter por glifo con su caja en el espacio de
//! usuario de la página. Después agrupa los caracteres en líneas y palabras.
const std = @import("std");
const docm = @import("../doc.zig");
const syn = @import("../syntax.zig");
const geom = @import("../render/geom.zig");
const fonts = @import("fonts.zig");
const order_m = @import("order.zig");

const Doc = docm.Doc;
const Obj = syn.Obj;
const Dict = syn.Dict;
const Matrix = geom.Matrix;
const Allocator = std.mem.Allocator;

pub const Rect = struct {
    x0: f64 = 0,
    y0: f64 = 0,
    x1: f64 = 0,
    y1: f64 = 0,

    pub const empty = Rect{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };

    pub fn unite(a: Rect, b: Rect) Rect {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    pub fn isEmpty(a: Rect) bool {
        return !(a.x1 >= a.x0 and a.y1 >= a.y0);
    }
};

/// Un carácter (glifo) ya colocado.
pub const Char = struct {
    /// Code points en PageText.cps[cp_off..][0..cp_len] (más de uno en ligaduras).
    cp_off: u32,
    cp_len: u16,
    /// Línea a la que pertenece (índice en PageText.lines).
    line: u32,
    /// Caja en el espacio de usuario de la página.
    rect: Rect,
    /// Tamaño de letra efectivo en puntos y ángulo de la línea base en grados (0: izquierda a
    /// derecha, 90: de abajo arriba, 270: de arriba abajo).
    size: f32,
    angle: f32,
    /// Byte de PageText.text donde empieza su texto.
    text_off: u32,
};

pub const Word = struct { first: u32, count: u32, rect: Rect };
pub const Line = struct { first_word: u32, word_count: u32, first_char: u32, char_count: u32, rect: Rect, angle: f32 };

pub const PageText = struct {
    arena: std.heap.ArenaAllocator,
    chars: []Char = &.{},
    cps: []u21 = &.{},
    words: []Word = &.{},
    lines: []Line = &.{},
    /// Texto UTF-8 en orden de lectura: palabras separadas por ' ', líneas por '\n'.
    text: []u8 = &.{},
    /// Índice de búsqueda (lo crea search.zig la primera vez).
    fold: ?[]u21 = null,
    fold_char: ?[]u32 = null,
    fold_ci: bool = true,

    pub fn deinit(self: *PageText) void {
        self.arena.deinit();
    }

    pub fn charCps(self: *const PageText, i: usize) []const u21 {
        const c = self.chars[i];
        return self.cps[c.cp_off..][0..c.cp_len];
    }

    /// Carácter bajo el punto (x, y) del espacio de usuario; si no hay ninguno debajo, el más
    /// cercano a menos de `tol` puntos. Útil para empezar o acabar una selección con el ratón.
    pub fn charAt(self: *const PageText, x: f64, y: f64, tol: f64) ?usize {
        var best: ?usize = null;
        var best_d: f64 = tol * tol;
        for (self.chars, 0..) |c, i| {
            const r = c.rect;
            const dx = if (x < r.x0) r.x0 - x else if (x > r.x1) x - r.x1 else 0;
            const dy = if (y < r.y0) r.y0 - y else if (y > r.y1) y - r.y1 else 0;
            const d = dx * dx + dy * dy;
            if (d == 0) return i;
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        return best;
    }

    /// Rectángulos (uno por línea) que cubren los caracteres [first, last] en orden de lectura,
    /// para pintar una selección o un resultado. Liberar con gpa.free.
    pub fn rangeRects(self: *const PageText, gpa: Allocator, first: usize, last: usize) ![]Rect {
        var rects: std.ArrayList(Rect) = .empty;
        errdefer rects.deinit(gpa);
        if (self.chars.len == 0 or first > last or last >= self.chars.len) return rects.toOwnedSlice(gpa);
        var cur = Rect.empty;
        var cur_line: u32 = self.chars[first].line;
        var k = first;
        while (k <= last) : (k += 1) {
            const ch = self.chars[k];
            if (ch.line != cur_line) {
                if (!cur.isEmpty()) try rects.append(gpa, cur);
                cur = Rect.empty;
                cur_line = ch.line;
            }
            cur = cur.unite(ch.rect);
        }
        if (!cur.isEmpty()) try rects.append(gpa, cur);
        return rects.toOwnedSlice(gpa);
    }

    /// Texto (UTF-8) de los caracteres [first, last], con los separadores que haya entre medias.
    pub fn textRange(self: *const PageText, first: usize, last: usize) []const u8 {
        if (self.chars.len == 0 or first > last or last >= self.chars.len) return "";
        const a = self.chars[first].text_off;
        const b = if (last + 1 < self.chars.len) self.chars[last + 1].text_off else @as(u32, @intCast(self.text.len));
        var e: usize = b;
        while (e > a and (self.text[e - 1] == ' ' or self.text[e - 1] == '\n')) e -= 1;
        return self.text[a..e];
    }
};

// ---------------------------------------------------------------- cachés compartidas

/// Fuentes ya cargadas y contenidos de formularios ya decodificados, para reutilizar entre
/// páginas. No es seguro entre hilos (como Doc). No mover tras el primer uso.
pub const Cache = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    fonts: std.AutoHashMapUnmanaged(u64, ?*fonts.Font) = .empty,
    forms: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    form_bytes: usize = 0,

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Cache) void {
        self.fonts.deinit(self.gpa);
        var it = self.forms.valueIterator();
        while (it.next()) |v| self.gpa.free(v.*);
        self.forms.deinit(self.gpa);
        self.arena.deinit();
    }

    fn getFont(self: *Cache, doc: *Doc, o: Obj) ?*fonts.Font {
        const key: u64 = switch (o) {
            .ref => |r| r.num,
            .dict => |d| (@as(u64, 1) << 63) | @intFromPtr(d.entries.ptr),
            else => return null,
        };
        if (self.fonts.get(key)) |v| return v;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const f = fonts.load(self.arena.allocator(), scratch.allocator(), doc, o) catch null;
        self.fonts.put(self.gpa, key, f) catch {};
        return f;
    }

    /// Contenido decodificado de un formulario. `owned` indica si el llamante debe liberarlo.
    fn formContent(self: *Cache, doc: *Doc, s: *const syn.Stream) struct { data: []const u8, owned: bool } {
        if (s.ref.num != 0) {
            if (self.forms.get(s.ref.num)) |c| return .{ .data = c, .owned = false };
        }
        const data = doc.decodeStreamRaw(s, self.gpa, 256 << 20) catch return .{ .data = "", .owned = false };
        if (s.ref.num != 0 and data.len < (4 << 20) and self.form_bytes + data.len < (64 << 20)) {
            self.forms.put(self.gpa, s.ref.num, data) catch return .{ .data = data, .owned = true };
            self.form_bytes += data.len;
            return .{ .data = data, .owned = false };
        }
        return .{ .data = data, .owned = true };
    }
};

// ---------------------------------------------------------------- intérprete

const Raw = struct {
    cp_off: u32,
    cp_len: u16,
    space: bool,
    rect: Rect,
    // línea base: dirección unitaria, origen y fin del avance proyectados
    dx: f32,
    dy: f32,
    u0: f64,
    u1: f64,
    v: f64,
    size: f32,
    gap: f32, // hueco a partir del cual hay separación de palabras
};

const GState = struct {
    ctm: Matrix = .{},
    font: ?*fonts.Font = null,
    fs: f64 = 0,
    tc: f64 = 0,
    tw: f64 = 0,
    th: f64 = 1,
    tl: f64 = 0,
    rise: f64 = 0,
};

const MAXARGS = 32;

const Arg = union(enum) {
    num: f64,
    name: []const u8,
    lit: []const u8,
    hex: []const u8,
    arr: []const Obj,
    other,
};

const Interp = struct {
    doc: *Doc,
    cache: *Cache,
    gpa: Allocator,
    scratch: std.heap.ArenaAllocator,
    raws: std.ArrayList(Raw) = .empty,
    cps: std.ArrayList(u21) = .empty,
    gs: GState = .{},
    stack: std.ArrayList(GState) = .empty,
    tm: Matrix = .{},
    tlm: Matrix = .{},
    args: [MAXARGS]Arg = undefined,
    nargs: usize = 0,
    depth: u32 = 0,
    /// Forms que se pueden leer aún: si cada uno llama dos veces al siguiente, crecen como 2^n
    forms_left: usize = 1 << 20,
    active: [16]u32 = undefined,
    crop: Rect,

    fn deinit(it: *Interp) void {
        it.raws.deinit(it.gpa);
        it.cps.deinit(it.gpa);
        it.stack.deinit(it.gpa);
        it.scratch.deinit();
    }

    fn push(it: *Interp, a: Arg) void {
        if (it.nargs < MAXARGS) {
            it.args[it.nargs] = a;
            it.nargs += 1;
        } else {
            std.mem.copyForwards(Arg, it.args[0 .. MAXARGS - 1], it.args[1..MAXARGS]);
            it.args[MAXARGS - 1] = a;
        }
    }

    /// k-ésimo número de los últimos `of` argumentos.
    fn num(it: *Interp, k: usize, of: usize) f64 {
        if (it.nargs < of) return 0;
        return switch (it.args[it.nargs - of + k]) {
            .num => |v| if (std.math.isFinite(v)) v else 0,
            else => 0,
        };
    }

    fn str(it: *Interp, a: Arg) []const u8 {
        const al = it.scratch.allocator();
        switch (a) {
            .lit => |raw| {
                const buf = al.alloc(u8, raw.len) catch return "";
                return buf[0..syn.decodeLiteral(buf, raw)];
            },
            .hex => |raw| {
                const buf = al.alloc(u8, raw.len / 2 + 1) catch return "";
                return buf[0..syn.decodeHex(buf, raw)];
            },
            else => return "",
        }
    }

    fn resource(it: *Interp, res: Dict, cat: []const u8, raw: []const u8) ?Obj {
        const name = syn.decodeName(it.scratch.allocator(), raw) catch raw;
        const d = it.doc.resolve(res.get(cat) orelse return null).getDict() orelse return null;
        return d.get(name);
    }

    fn K(comptime s: []const u8) u32 {
        var k: u32 = s.len;
        for (s, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
        return k;
    }

    fn run(it: *Interp, data: []const u8, res: Dict) void {
        var lex = syn.Lexer.init(data);
        while (true) {
            const t = lex.next();
            switch (t) {
                .eof => break,
                .int => |i| it.push(.{ .num = @floatFromInt(i) }),
                .real => |v| it.push(.{ .num = v }),
                .name => |n| it.push(.{ .name = n }),
                .lit_string => |s| it.push(.{ .lit = s }),
                .hex_string => |s| it.push(.{ .hex = s }),
                .array_open, .dict_open => {
                    var p = syn.Parser.init(data, it.scratch.allocator());
                    p.lex.pos = lex.pos;
                    const o = p.parseFrom(t) catch {
                        lex.pos = @max(p.lex.pos, lex.pos + 1);
                        it.nargs = 0;
                        continue;
                    };
                    lex.pos = p.lex.pos;
                    it.push(if (o == .array) .{ .arr = o.array } else .other);
                },
                .array_close, .dict_close, .brace_open, .brace_close => {},
                .keyword => |kw| {
                    if (kw.len == 2 and kw[0] == 'B' and kw[1] == 'I') {
                        skipInlineImage(data, &lex);
                    } else if (kw.len <= 3) {
                        it.op(kw, res);
                    }
                    it.nargs = 0;
                    if (it.scratch.queryCapacity() > (1 << 20)) {
                        _ = it.scratch.reset(.retain_capacity);
                    }
                },
            }
        }
    }

    fn op(it: *Interp, kw: []const u8, res: Dict) void {
        var k: u32 = @intCast(kw.len);
        for (kw, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
        const n = it.nargs;
        const gs = &it.gs;
        switch (k) {
            K("q") => {
                if (it.stack.items.len < 4096) it.stack.append(it.gpa, it.gs) catch {};
            },
            K("Q") => {
                if (it.stack.pop()) |g| it.gs = g;
            },
            K("cm") => {
                if (n < 6) return;
                const m = Matrix{ .a = it.num(0, 6), .b = it.num(1, 6), .c = it.num(2, 6), .d = it.num(3, 6), .e = it.num(4, 6), .f = it.num(5, 6) };
                gs.ctm = m.mul(gs.ctm);
            },
            K("BT") => {
                it.tm = .{};
                it.tlm = .{};
            },
            K("Tc") => gs.tc = it.num(0, 1),
            K("Tw") => gs.tw = it.num(0, 1),
            K("Tz") => gs.th = it.num(0, 1) / 100,
            K("TL") => gs.tl = it.num(0, 1),
            K("Ts") => gs.rise = it.num(0, 1),
            K("Tf") => {
                if (n < 2) return;
                gs.fs = it.num(1, 2);
                if (it.args[n - 2] == .name) {
                    if (it.resource(res, "Font", it.args[n - 2].name)) |fo| {
                        gs.font = it.cache.getFont(it.doc, fo);
                    } else gs.font = null;
                }
            },
            K("Td") => it.textMove(it.num(0, 2), it.num(1, 2)),
            K("TD") => {
                gs.tl = -it.num(1, 2);
                it.textMove(it.num(0, 2), it.num(1, 2));
            },
            K("Tm") => {
                if (n < 6) return;
                it.tlm = .{ .a = it.num(0, 6), .b = it.num(1, 6), .c = it.num(2, 6), .d = it.num(3, 6), .e = it.num(4, 6), .f = it.num(5, 6) };
                it.tm = it.tlm;
            },
            K("T*") => it.textMove(0, -gs.tl),
            K("Tj") => {
                if (n < 1) return;
                it.show(it.str(it.args[n - 1]));
            },
            K("'") => {
                it.textMove(0, -gs.tl);
                if (n < 1) return;
                it.show(it.str(it.args[n - 1]));
            },
            K("\"") => {
                if (n < 3) return;
                gs.tw = it.num(0, 3);
                gs.tc = it.num(1, 3);
                it.textMove(0, -gs.tl);
                it.show(it.str(it.args[n - 1]));
            },
            K("TJ") => {
                if (n < 1 or it.args[n - 1] != .arr) return;
                for (it.args[n - 1].arr) |item| {
                    switch (item) {
                        .string => |s| it.show(s),
                        .int, .real => {
                            const v = item.asNum().?;
                            if (!std.math.isFinite(v)) continue;
                            const vertical = if (gs.font) |f| f.vertical else false;
                            if (vertical) {
                                const ty = -v / 1000 * gs.fs;
                                it.tm.e += ty * it.tm.c;
                                it.tm.f += ty * it.tm.d;
                            } else {
                                const tx = -v / 1000 * gs.fs * gs.th;
                                it.tm.e += tx * it.tm.a;
                                it.tm.f += tx * it.tm.b;
                            }
                        },
                        else => {},
                    }
                }
            },
            K("Do") => {
                if (n < 1 or it.args[n - 1] != .name) return;
                const o = it.resource(res, "XObject", it.args[n - 1].name) orelse return;
                it.doForm(o, res);
            },
            else => {},
        }
    }

    fn textMove(it: *Interp, tx: f64, ty: f64) void {
        it.tlm = Matrix.translate(tx, ty).mul(it.tlm);
        it.tm = it.tlm;
    }

    fn doForm(it: *Interp, o: Obj, parent_res: Dict) void {
        if (it.depth >= it.active.len or it.forms_left == 0) return;
        it.forms_left -= 1;
        const num_ref: u32 = if (o == .ref) o.ref.num else 0;
        if (num_ref != 0) {
            for (it.active[0..it.depth]) |a| if (a == num_ref) return;
        }
        const so = it.doc.resolve(o);
        if (so != .stream) return;
        const s = so.stream;
        if (!it.doc.getDictKey(s.dict, "Subtype").isName("Form")) return;
        var m = Matrix{};
        if (it.doc.getDictKey(s.dict, "Matrix").getArray()) |a| {
            if (a.len == 6) {
                var v: [6]f64 = undefined;
                for (a, 0..) |x, i| v[i] = it.doc.resolve(x).asNum() orelse (if (i == 0 or i == 3) @as(f64, 1) else 0);
                m = Matrix.fromArray(v);
            }
        }
        const res = it.doc.getDictKey(s.dict, "Resources").getDict() orelse parent_res;
        const fc = it.cache.formContent(it.doc, s);
        defer if (fc.owned) it.gpa.free(fc.data);
        const saved_gs = it.gs;
        const saved_tm = it.tm;
        const saved_tlm = it.tlm;
        const saved_stack = it.stack.items.len;
        it.gs.ctm = m.mul(it.gs.ctm);
        it.active[it.depth] = num_ref;
        it.depth += 1;
        it.nargs = 0;
        it.run(fc.data, res);
        it.depth -= 1;
        it.gs = saved_gs;
        it.tm = saved_tm;
        it.tlm = saved_tlm;
        it.stack.shrinkRetainingCapacity(@min(saved_stack, it.stack.items.len));
    }

    fn show(it: *Interp, s: []const u8) void {
        const gs = &it.gs;
        const f = gs.font orelse return;
        var i: usize = 0;
        while (i < s.len) {
            const cl = f.nextCode(s, i);
            const code = cl[0];
            i += cl[1];
            const cid = f.cidOf(code);
            if (f.kind == .type3) fonts.type3Width(f, it.doc, it.scratch.allocator(), code);
            const w = f.width(code, cid);
            const trm = (Matrix{ .a = gs.fs * gs.th, .d = gs.fs, .f = gs.rise }).mul(it.tm).mul(gs.ctm);
            const single_space = cl[1] == 1 and code == 32;
            if (f.vertical) {
                const ty = f.vm.get(cid, w).w1 / 1000 * gs.fs + gs.tc + (if (single_space) gs.tw else 0);
                it.emit(f, code, cid, w, if (gs.fs != 0) ty / gs.fs else -1, trm, single_space);
                it.tm.e += ty * it.tm.c;
                it.tm.f += ty * it.tm.d;
            } else {
                const tx = (w / 1000 * gs.fs + gs.tc + (if (single_space) gs.tw else 0)) * gs.th;
                it.emit(f, code, cid, w, if (gs.fs * gs.th != 0) tx / (gs.fs * gs.th) else w / 1000, trm, single_space);
                it.tm.e += tx * it.tm.a;
                it.tm.f += tx * it.tm.b;
            }
        }
    }

    /// `adv`: avance real hasta el siguiente glifo (con Tc/Tw) en unidades de glifo; sirve
    /// para medir huecos sin confundir el espaciado entre letras con espacios entre palabras.
    fn emit(it: *Interp, f: *const fonts.Font, code: u32, cid: u32, w: f64, adv: f64, trm: Matrix, single_space: bool) void {
        var buf: [8]u21 = undefined;
        const u = f.unicode(code, cid, &buf);
        var is_space = false;
        if (u.len == 0) {
            if (!single_space) return; // sin Unicode: no aporta texto
            is_space = true;
        } else if (u.len == 1) {
            const c = u[0];
            is_space = c == ' ' or c == 0xA0 or c == '\t' or c == 0x3000 or c == '\r' or c == '\n' or (c >= 0x2000 and c <= 0x200B);
        }
        const asc = f.ascent / 1000;
        const desc = f.descent / 1000;
        var dx: f64 = undefined;
        var dy: f64 = undefined;
        var size: f64 = undefined;
        var p0: [2]f64 = undefined;
        var p1: [2]f64 = undefined;
        var c: [4][2]f64 = undefined;
        if (!f.vertical) {
            const wl = w / 1000;
            p0 = trm.apply(0, 0);
            p1 = trm.apply(adv, 0);
            c = .{ trm.apply(0, desc), trm.apply(wl, desc), trm.apply(wl, asc), trm.apply(0, asc) };
            const l = @sqrt(trm.a * trm.a + trm.b * trm.b);
            if (!(l > 1e-9)) return;
            dx = trm.a / l;
            dy = trm.b / l;
            size = @sqrt(trm.c * trm.c + trm.d * trm.d);
        } else {
            const g = f.vm.get(cid, w);
            const x0 = -g.vx / 1000;
            const x1 = x0 + w / 1000;
            const y0 = -g.vy / 1000;
            const y1 = y0 + 1;
            p0 = trm.apply(0, 0);
            p1 = trm.apply(0, adv);
            c = .{ trm.apply(x0, y0), trm.apply(x1, y0), trm.apply(x1, y1), trm.apply(x0, y1) };
            const l = @sqrt(trm.c * trm.c + trm.d * trm.d);
            if (!(l > 1e-9)) return;
            dx = -trm.c / l;
            dy = -trm.d / l;
            size = @sqrt(trm.a * trm.a + trm.b * trm.b);
        }
        if (!(size > 0.05) or !std.math.isFinite(size) or !std.math.isFinite(p0[0]) or !std.math.isFinite(p0[1])) return;
        var r = Rect.empty;
        for (c) |q| r = r.unite(.{ .x0 = q[0], .y0 = q[1], .x1 = q[0], .y1 = q[1] });
        // fuera del recorte de la página: no se ve, no cuenta
        const cx = (r.x0 + r.x1) / 2;
        const cy = (r.y0 + r.y1) / 2;
        if (cx < it.crop.x0 - 2 or cx > it.crop.x1 + 2 or cy < it.crop.y0 - 2 or cy > it.crop.y1 + 2) return;
        const off: u32 = @intCast(it.cps.items.len);
        if (!is_space) it.cps.appendSlice(it.gpa, u) catch return;
        const sw = std.math.clamp(f.space_w / 1000 * 0.5, 0.08, 0.15);
        it.raws.append(it.gpa, .{
            .cp_off = off,
            .cp_len = if (is_space) 0 else @intCast(u.len),
            .space = is_space,
            .rect = r,
            .dx = @floatCast(dx),
            .dy = @floatCast(dy),
            .u0 = p0[0] * dx + p0[1] * dy,
            .u1 = p1[0] * dx + p1[1] * dy,
            .v = -p0[0] * dy + p0[1] * dx,
            .size = @floatCast(size),
            .gap = @floatCast(sw * size),
        }) catch {};
    }
};

/// Salta una imagen en línea: de BI hasta después de EI.
fn skipInlineImage(data: []const u8, lex: *syn.Lexer) void {
    // diccionario hasta ID
    while (true) {
        const t = lex.next();
        switch (t) {
            .eof => return,
            .keyword => |kw| if (std.mem.eql(u8, kw, "ID")) break,
            else => {},
        }
    }
    var i = lex.pos + 1;
    while (i + 2 <= data.len) : (i += 1) {
        if (data[i] == 'E' and data[i + 1] == 'I' and syn.isWs(data[i - 1]) and (i + 2 == data.len or syn.isWs(data[i + 2]) or syn.isDelim(data[i + 2]))) {
            lex.pos = i + 2;
            return;
        }
    }
    lex.pos = data.len;
}

// ---------------------------------------------------------------- composición

/// Trozo de línea en `order`. `cont`: sigue a la anterior en la misma línea base tras un hueco
/// grande (posible cambio de columna); se vuelve a unir si no hay que reordenar.
const LineB = struct { start: u32, end: u32, cont: bool = false };

fn sameDir(a: *const Raw, dx: f32, dy: f32) bool {
    return a.dx * dx + a.dy * dy > 0.995;
}

/// Agrupa los caracteres en líneas (orden del contenido) y decide dónde empiezan palabras.
fn buildLines(gpa: Allocator, raws: []const Raw, cps: []const u21, order: *std.ArrayList(u32), brk: *std.ArrayList(bool), lines: *std.ArrayList(LineB)) !void {
    var have = false;
    var l_dx: f32 = 1;
    var l_dy: f32 = 0;
    var l_v: f64 = 0;
    var l_end: f64 = 0;
    var l_size: f64 = 0;
    var pending = false;
    var cur_start: u32 = 0;
    var cur_cont = false;
    for (raws, 0..) |*r, i| {
        const rs: f64 = r.size;
        const same = have and sameDir(r, l_dx, l_dy) and @abs(r.v - l_v) < 0.5 * @max(l_size, rs);
        if (r.space) {
            // un espacio sin anchura (marca de corte en URLs) no separa palabras
            if (same and r.u1 - r.u0 > 0.08 * rs) {
                pending = true;
                l_end = @max(l_end, r.u1);
            }
            continue;
        }
        if (same and order.items.len > cur_start) {
            // negrita falsa: el mismo glifo dibujado dos veces casi en el mismo sitio
            const last = &raws[order.items[order.items.len - 1]];
            if (last.cp_len == r.cp_len and @abs(r.u0 - last.u0) < 0.2 * rs and @abs(r.v - last.v) < 0.2 * rs and
                std.mem.eql(u21, cps[last.cp_off..][0..last.cp_len], cps[r.cp_off..][0..r.cp_len]))
            {
                continue;
            }
        }
        if (same and r.u0 > l_end + 2.5 * @max(l_size, rs)) {
            // hueco enorme en la misma línea base: trozo aparte (columnas, celdas)
            try lines.append(gpa, .{ .start = cur_start, .end = @intCast(order.items.len), .cont = cur_cont });
            cur_start = @intCast(order.items.len);
            cur_cont = true;
            try order.append(gpa, @intCast(i));
            try brk.append(gpa, true);
            l_end = r.u1;
        } else if (same and r.u0 > l_end - 0.6 * @max(l_size, rs)) {
            const gap = r.u0 - l_end;
            const b = pending or gap > r.gap;
            try order.append(gpa, @intCast(i));
            try brk.append(gpa, b);
            l_end = @max(l_end, r.u1);
            if (rs > l_size * 1.2) {
                l_v = r.v;
                l_size = rs;
            }
        } else {
            if (have) try lines.append(gpa, .{ .start = cur_start, .end = @intCast(order.items.len), .cont = cur_cont });
            cur_start = @intCast(order.items.len);
            cur_cont = false;
            try order.append(gpa, @intCast(i));
            try brk.append(gpa, false);
            have = true;
            l_dx = r.dx;
            l_dy = r.dy;
            l_v = r.v;
            l_end = r.u1;
            l_size = rs;
        }
        pending = false;
    }
    if (have and order.items.len > cur_start) try lines.append(gpa, .{ .start = cur_start, .end = @intCast(order.items.len), .cont = cur_cont });
}

/// ¿La línea b repite a la línea a (mismo texto casi en el mismo sitio)?
fn duplicateLine(raws: []const Raw, cps: []const u21, order: []const u32, a: LineB, b: LineB) bool {
    if (a.end - a.start != b.end - b.start) return false;
    var k: u32 = 0;
    while (k < a.end - a.start) : (k += 1) {
        const x = &raws[order[a.start + k]];
        const y = &raws[order[b.start + k]];
        if (!std.mem.eql(u21, cps[x.cp_off..][0..x.cp_len], cps[y.cp_off..][0..y.cp_len])) return false;
        const tol = 0.25 * @as(f64, x.size);
        if (@abs(x.rect.x0 - y.rect.x0) > tol or @abs(x.rect.y0 - y.rect.y0) > tol) return false;
    }
    return true;
}

fn appendUtf8(gpa: Allocator, out: *std.ArrayList(u8), c: u21) !void {
    var b: [4]u8 = undefined;
    const cc: u21 = if (c < 0x20 or (c >= 0xD800 and c < 0xE000)) ' ' else c;
    const n = std.unicode.utf8Encode(cc, &b) catch return;
    try out.appendSlice(gpa, b[0..n]);
}

pub fn extractWith(gpa: Allocator, doc: *Doc, cache: *Cache, page_index: usize) !PageText {
    const page = try doc.getPage(page_index);
    var it = Interp{
        .doc = doc,
        .cache = cache,
        .gpa = gpa,
        .scratch = std.heap.ArenaAllocator.init(gpa),
        .crop = .{
            .x0 = @min(page.crop[0], page.crop[2]),
            .y0 = @min(page.crop[1], page.crop[3]),
            .x1 = @max(page.crop[0], page.crop[2]),
            .y1 = @max(page.crop[1], page.crop[3]),
        },
    };
    defer it.deinit();
    const c = doc.resolve(page.dict.get("Contents") orelse Obj.null);
    switch (c) {
        .stream => |s| {
            if (doc.decodeStreamRaw(s, gpa, 1 << 32)) |data| {
                defer gpa.free(data);
                it.run(data, page.resources);
            } else |_| {}
        },
        .array => |a| {
            var all: std.ArrayList(u8) = .empty;
            defer all.deinit(gpa);
            for (a) |item| {
                const so = doc.resolve(item);
                if (so != .stream) continue;
                const d = doc.decodeStreamRaw(so.stream, gpa, 1 << 32) catch continue;
                defer gpa.free(d);
                try all.appendSlice(gpa, d);
                try all.append(gpa, '\n');
            }
            it.run(all.items, page.resources);
        },
        else => {},
    }
    return compose(gpa, it.raws.items, it.cps.items);
}

fn compose(gpa: Allocator, raws: []const Raw, cps_in: []const u21) !PageText {
    var pt = PageText{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer pt.arena.deinit();
    const al = pt.arena.allocator();
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    var brk: std.ArrayList(bool) = .empty;
    defer brk.deinit(gpa);
    var lb: std.ArrayList(LineB) = .empty;
    defer lb.deinit(gpa);
    try buildLines(gpa, raws, cps_in, &order, &brk, &lb);
    var chars: std.ArrayList(Char) = .empty;
    var cps: std.ArrayList(u21) = .empty;
    var words: std.ArrayList(Word) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var text: std.ArrayList(u8) = .empty;
    try chars.ensureTotalCapacity(al, order.items.len);
    try cps.ensureTotalCapacity(al, cps_in.len);
    // orden de lectura de las líneas
    const infos = try gpa.alloc(order_m.LineInfo, lb.items.len);
    defer gpa.free(infos);
    for (lb.items, infos) |l, *inf| {
        var rr = Rect.empty;
        var sz: f64 = 0;
        for (order.items[l.start..l.end]) |ri| {
            rr = rr.unite(raws[ri].rect);
            sz = @max(sz, raws[ri].size);
        }
        const r0 = &raws[order.items[l.start]];
        inf.* = .{ .rect = rr, .horizontal = r0.dx > 0.98, .size = sz, .cont = l.cont };
    }
    const reordered = try order_m.readingOrder(gpa, infos);
    defer if (reordered) |p| gpa.free(p);
    var line: Line = undefined;
    var line_open = false;
    var line_idx: u32 = 0;
    var prev_kept: ?usize = null;
    var pi: usize = 0;
    while (pi < lb.items.len) : (pi += 1) {
        const lidx: usize = if (reordered) |p| p[pi] else pi;
        const l = lb.items[lidx];
        // repetición de una línea reciente (sombra o negrita falsa por líneas enteras)
        var dup = false;
        var back: usize = 1;
        while (back <= 4 and back <= pi) : (back += 1) {
            const other: usize = if (reordered) |p| p[pi - back] else pi - back;
            if (duplicateLine(raws, cps_in, order.items, lb.items[other], l)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        // sin reordenar, los trozos separados por huecos grandes vuelven a su línea
        const join = reordered == null and l.cont and line_open and prev_kept != null and prev_kept.? + 1 == lidx;
        prev_kept = lidx;
        if (!join) {
            if (line_open) try lines.append(al, line);
            if (lines.items.len > 0) try text.append(al, '\n');
            line_idx = @intCast(lines.items.len);
            line = Line{ .first_word = @intCast(words.items.len), .word_count = 0, .first_char = @intCast(chars.items.len), .char_count = 0, .rect = Rect.empty, .angle = 0 };
            const r0 = &raws[order.items[l.start]];
            var ang = std.math.radiansToDegrees(std.math.atan2(@as(f64, r0.dy), @as(f64, r0.dx)));
            if (ang < 0) ang += 360;
            line.angle = @floatCast(ang);
            line_open = true;
        }
        var k = l.start;
        while (k < l.end) : (k += 1) {
            const r = &raws[order.items[k]];
            const first_in_line = !join and k == l.start;
            if (first_in_line or brk.items[k] or k == l.start) {
                if (!first_in_line) try text.append(al, ' ');
                try words.append(al, .{ .first = @intCast(chars.items.len), .count = 0, .rect = Rect.empty });
                line.word_count += 1;
            }
            const w = &words.items[words.items.len - 1];
            const off: u32 = @intCast(cps.items.len);
            const src = cps_in[r.cp_off..][0..r.cp_len];
            try cps.appendSlice(al, src);
            try chars.append(al, .{
                .cp_off = off,
                .cp_len = r.cp_len,
                .line = line_idx,
                .rect = r.rect,
                .size = r.size,
                .angle = line.angle,
                .text_off = @intCast(text.items.len),
            });
            for (src) |cp| try appendUtf8(al, &text, cp);
            w.count += 1;
            w.rect = w.rect.unite(r.rect);
            line.rect = line.rect.unite(r.rect);
            line.char_count += 1;
        }
    }
    if (line_open) try lines.append(al, line);
    pt.chars = chars.items;
    pt.cps = cps.items;
    pt.words = words.items;
    pt.lines = lines.items;
    pt.text = text.items;
    return pt;
}
