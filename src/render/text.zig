//! Fuentes PDF y dibujo de texto.
//!
//! - Simples (Type1, TrueType, MMType1) con codificación base y /Differences.
//! - Compuestas (Type0) con CMap Identity o incrustado, /W, /DW, /W2, /DW2 y CIDToGIDMap.
//! - Type3: cada glifo es un contenido que se ejecuta.
//! Contornos: TrueType incrustado (FontFile2) o, si no hay nada utilizable, una fuente del
//! sistema equivalente (Arial para Helvetica, Times New Roman, Courier New...), estrechada a los
//! anchos de la PDF si no cabe en ellos. ZapfDingbats va con dibujos propios (dingbats.zig).
//! Los glifos que miden pocos píxeles se "salpican": su tinta exacta (área del contorno) se
//! reparte en los píxeles vecinos, sin rasterizar el contorno.
const std = @import("std");
const syn = @import("../syntax.zig");
const platform = @import("../platform.zig");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const canvas = @import("canvas.zig");
const knockout = @import("knockout.zig");
const interp = @import("interp.zig");
const ttf = @import("ttf.zig");
const ttvm = @import("ttvm.zig");
const type1 = @import("type1.zig");
const cff = @import("cff.zig");
const enc = @import("encodings.zig");
const cjk_cmap = @import("cjk_cmap.zig");
const predefined_cmap = @import("predefined_cmap.zig");
const vmetrics = @import("vmetrics.zig");
const dingbats = @import("dingbats.zig");
const tounicode = @import("../textx/fonts.zig");

const Obj = syn.Obj;
const Dict = syn.Dict;
const Matrix = geom.Matrix;
const Rect = geom.Rect;
const Path = geom.Path;
const Allocator = std.mem.Allocator;

pub const GlyphInfo = struct {
    path: Path = .{},
    bbox: Rect = Rect.empty,
    ink: f64 = 0, // área de tinta en (1/1000 em)²
    cx: f64 = 0, // centroide de la tinta
    cy: f64 = 0,
    measured: bool = false,
};

/// Caché de máscaras alpha (u8) de glifos ya rasterizados (contornos y Type 3 con d1).
/// Acotada en memoria (16 MiB) y reutilizada entre páginas y repeticiones dentro de la página.
pub const GlyphCache = struct {
    pub const MAX_DIM: usize = 256;
    pub const MAX_BYTES: usize = 16 << 20;
    pub const MAX_ENTRIES: usize = 131_072;

    pub const Key = struct {
        font: usize,
        gid: u32,
        a: i32,
        b: i32,
        c: i32,
        d: i32,
        /// 0: relleno normal; != 0: trazo (grosor/cap/join/miter)
        stroke: u32 = 0,
        qxy: u8,
        t3: bool,
    };

    pub const Entry = struct {
        ox: i32,
        oy: i32,
        w: u16,
        h: u16,
        data: []u8,
    };

    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    slabs: std.ArrayListUnmanaged([]u8) = .empty,
    cur: []u8 = &.{},
    pos: usize = 0,
    slab_bytes: usize = 0,
    bytes: usize = 0,
    pin_depth: u32 = 0,
    edges: raster.Edges = .{},

    pub fn clear(gc: *GlyphCache, gpa: Allocator) void {
        for (gc.slabs.items) |s| gpa.free(s);
        gc.slabs.clearRetainingCapacity();
        gc.cur = &.{};
        gc.pos = 0;
        gc.slab_bytes = 0;
        gc.map.clearRetainingCapacity();
        gc.bytes = 0;
    }

    pub fn deinit(gc: *GlyphCache, gpa: Allocator) void {
        gc.clear(gpa);
        gc.slabs.deinit(gpa);
        gc.map.deinit(gpa);
        gc.edges.deinit(gpa);
    }

    fn allocData(gc: *GlyphCache, gpa: Allocator, n: usize) ?[]u8 {
        if (n > MAX_BYTES) return null;
        if (gc.map.count() >= MAX_ENTRIES) {
            if (gc.pin_depth > 0) return null;
            gc.clear(gpa);
        }
        if (gc.cur.len - gc.pos < n) {
            const sz = @max(@as(usize, 64 << 10), n);
            if (gc.slab_bytes +| sz > MAX_BYTES) {
                if (gc.pin_depth > 0) return null;
                gc.clear(gpa);
            }
            const slab = gpa.alloc(u8, sz) catch return null;
            gc.slabs.append(gpa, slab) catch {
                gpa.free(slab);
                return null;
            };
            gc.cur = slab;
            gc.pos = 0;
            gc.slab_bytes += sz;
        }
        const slice = gc.cur[gc.pos..][0..n];
        gc.pos += n;
        return slice;
    }

    fn put(gc: *GlyphCache, gpa: Allocator, key: Key, entry: Entry) ?*const Entry {
        if (entry.data.len > MAX_BYTES) return null;
        if (gc.map.count() >= MAX_ENTRIES and !gc.map.contains(key)) {
            if (gc.pin_depth > 0 or entry.data.len > 0) return null;
            gc.clear(gpa);
        }
        const res = gc.map.getOrPut(gpa, key) catch return null;
        if (res.found_existing and gc.pin_depth > 0) return null;
        res.value_ptr.* = entry;
        gc.bytes += entry.data.len;
        return res.value_ptr;
    }
};

const T3Info = struct {
    content: []const u8,
    is_d1: bool = false,
    cache_ok: bool = false,
    empty_d1: bool = false,
    multi_paint: bool = false,
    d0_clip_ss: bool = false,
    d1_box: ?Rect = null,
    has_d: bool = false,
    wx: f64 = 0,
    wy: f64 = 0,
    path: ?Path = null,
    path_rule: raster.FillRule = .nonzero,
};

const Kind = enum { simple, type0, type3 };

const CodeRange = struct { lo: u32, hi: u32, len: u8 };
/// `len`: bytes de los códigos (0: cualquiera)
const CidRange = struct { lo: u32, hi: u32, cid: u32, len: u8 = 0 };

pub const Font = struct {
    gpa: Allocator,
    kind: Kind,
    vertical: bool = false,
    vm: vmetrics.VMetrics = .{},
    // métricas (en milésimas de em; en Type3 ya convertidas)
    widths: [256]f64 = [_]f64{0} ** 256,
    has_width: [256]bool = [_]bool{false} ** 256,
    missing_width: f64 = 0,
    // compuestas
    dw: f64 = 1000,
    has_dw: bool = false,
    wmap: std.AutoHashMapUnmanaged(u32, f64) = .empty,
    code_ranges: []CodeRange = &.{},
    cid_ranges: []CidRange = &.{},
    notdef_ranges: []CidRange = &.{},
    code_sorted: bool = false,
    cid_sorted: bool = false,
    notdef_sorted: bool = false,
    identity: bool = true,
    /// `/UseCMap /Identity-H` o `/Identity-V` combinado con sobreescrituras parciales.
    identity_fallback: bool = false,
    /// CMap predefinido (ISO 32000-1 Tabla 118) usado directamente en /Encoding o heredado vía /UseCMap.
    predefined: ?*const predefined_cmap.CMap = null,
    cid_to_gid: ?[]const u8 = null,
    // contornos
    tt: ?ttf.Font = null,
    tt_prog: ?ttvm.Program = null,
    tt_prog_tried: bool = false,
    t1: ?type1.Font = null, // Type 1 incrustada (FontFile)
    cf: ?cff.Font = null, // CFF incrustada (FontFile3: Type1C, CIDFontType0C u OpenType con CFF)
    /// La CFF venía en un FontFile2 (CIDFontType2): el CID pasa por CIDToGIDMap, no por el charset.
    cf_gid: bool = false,
    substitute: bool = false,
    /// ZapfDingbats sin incrustar: el glifo es el código en su codificación (dingbats.zig)
    ding: bool = false,
    /// compuesta sin incrustar: código -> Unicode, de /ToUnicode
    uni: ?*tounicode.UniMap = null,
    /// /Encoding es un CMap predefinido Unicode (UniJIS-UTF16-H, UniGB-UCS2-H, etc.): el código
    /// ya es el punto de código Unicode (UTF-16BE).
    uni_direct: bool = false,
    /// CMap CJK predefinido (EUC-H/V, 90ms-RKSJ-H/V, GBK-EUC-H/V, o Identity + Japan1).
    cjk_enc: cjk_cmap.Enc = .none,
    /// CIDFontType2 sin incrustar con /Encoding Identity y fuente exacta del sistema:
    /// si no hay /ToUnicode, CID > 97 se interpreta directamente como GID de la fuente.
    direct_gid: bool = false,
    code_gid: [256]u32 = [_]u32{0} ** 256,
    glyphs: std.AutoHashMapUnmanaged(u32, *GlyphInfo) = .empty,
    glyph_pts: usize = 0,
    // Type3
    t3_procs: Dict = .{},
    t3_matrix: Matrix = .{ .a = 0.001, .d = 0.001 },
    t3_bbox: ?Rect = null,
    t3_res: ?Dict = null,
    /// Caché: si un CharProc Type 3 contiene `gs` o `Do` (relevante cuando `t3_res == null` y
    /// los recursos heredados de la página definen un ExtGState translúcido).
    t3_proc_has_gs: ?bool = null,
    t3_names: [256]?[]const u8 = [_]?[]const u8{null} ** 256,
    t3_cache: std.AutoHashMapUnmanaged(u32, T3Info) = .empty,
    /// fuentes simples: por código, {avance, tinta, cx, cy} (texto diminuto)
    tiny: ?*[256][4]f64 = null,

    pub fn deinit(f: *Font) void {
        if (f.tt_prog) |*p| p.deinit(f.gpa);
        if (f.tiny) |t| f.gpa.destroy(t);
        var it = f.glyphs.valueIterator();
        while (it.next()) |g| {
            g.*.path.deinit(f.gpa);
            f.gpa.destroy(g.*);
        }
        f.glyphs.deinit(f.gpa);
        f.wmap.deinit(f.gpa);
        f.t3_cache.deinit(f.gpa);
    }

    pub fn load(r: *interp.Renderer, o: Obj) !*Font {
        const doc = r.doc;
        const d = o.getDict() orelse return error.Bad;
        const st = doc.getDictKey(d, "Subtype").getName() orelse "Type1";
        const f = try r.arena().create(Font);
        f.* = .{ .gpa = r.gpa, .kind = .simple };
        if (std.mem.eql(u8, st, "Type0")) {
            f.kind = .type0;
            try f.loadType0(r, d);
        } else if (std.mem.eql(u8, st, "Type3")) {
            f.kind = .type3;
            try f.loadType3(r, d);
        } else {
            try f.loadSimple(r, d, st);
        }
        return f;
    }

    fn loadWidths(f: *Font, r: *interp.Renderer, d: Dict, scale: f64) void {
        const doc = r.doc;
        const first = doc.getInt(d, "FirstChar", 0);
        if (doc.getDictKey(d, "Widths").getArray()) |a| {
            for (a, 0..) |w, i| {
                const code = first +| @as(i64, @intCast(i));
                if (code < 0 or code > 255) continue;
                f.widths[@intCast(code)] = (doc.resolve(w).asNum() orelse 0) * scale;
                f.has_width[@intCast(code)] = true;
            }
        }
        if (doc.getDictKey(d, "FontDescriptor").getDict()) |fd| {
            f.missing_width = doc.getNum(fd, "MissingWidth", 0) * scale;
            // con /Widths, los códigos de fuera miden MissingWidth, no lo que diga la fuente
            if (f.missing_width > 0 and doc.getDictKey(d, "Widths").getArray() != null) {
                for (&f.widths, &f.has_width) |*w, *has| if (!has.*) {
                    w.* = f.missing_width;
                    has.* = true;
                };
            }
        }
    }

    /// Nombres de glifo por código: codificación base + /Differences.
    fn encodingNames(r: *interp.Renderer, d: Dict, default: *const [256]?[]const u8) [256]?[]const u8 {
        const doc = r.doc;
        var names = default.*;
        const e = doc.getDictKey(d, "Encoding");
        var base: ?[]const u8 = e.getName();
        var diffs: ?[]const Obj = null;
        if (e.getDict()) |ed| {
            base = doc.getDictKey(ed, "BaseEncoding").getName();
            diffs = doc.getDictKey(ed, "Differences").getArray();
        }
        if (base) |b| {
            if (enc.byName(b)) |t| names = t.*;
        }
        if (diffs) |a| {
            var code: i64 = 0;
            for (a) |x| {
                const v = doc.resolve(x);
                switch (v) {
                    .int => |i| code = i,
                    .real => code = v.asInt() orelse 0,
                    .name => |n| {
                        if (code >= 0 and code < 256) names[@intCast(code)] = n;
                        code +|= 1;
                    },
                    else => {},
                }
            }
        }
        return names;
    }

    const MAX_FONT_FILE_TOTAL: usize = 256 << 20;

    fn decodeFontFile(r: *interp.Renderer, s: *const syn.Stream) ?[]u8 {
        const rem = MAX_FONT_FILE_TOTAL -| r.font_file_bytes;
        const lim = @min(@as(usize, 64 << 20), rem);
        if (lim == 0) return null;
        // Decodificar en gpa temporal: si falla o supera `lim` (error.TooBig), no fuga memoria en `r.arena()`.
        const tmp = r.doc.decodeStreamRaw(s, r.gpa, lim) catch return null;
        defer r.gpa.free(tmp);
        const data = r.arena().dupe(u8, tmp) catch return null;
        r.font_file_bytes +|= data.len;
        return data;
    }

    fn loadSimple(f: *Font, r: *interp.Renderer, d: Dict, subtype: []const u8) !void {
        const doc = r.doc;
        f.loadWidths(r, d, 1);
        const fd = doc.getDictKey(d, "FontDescriptor").getDict();
        var flags: i64 = 0;
        if (fd) |x| flags = doc.getInt(x, "Flags", 0);
        const symbolic = flags & 4 != 0;
        const base_name = doc.getDictKey(d, "BaseFont").getName() orelse "";
        // contornos incrustados
        if (fd) |x| {
            if (doc.getDictKey(x, "FontFile2") == .stream) {
                const s = doc.getDictKey(x, "FontFile2").stream;
                if (decodeFontFile(r, s)) |data| {
                    f.loadFontFile2(r, data);
                }
            } else if (doc.getDictKey(x, "FontFile3") == .stream) {
                const s = doc.getDictKey(x, "FontFile3").stream;
                if (decodeFontFile(r, s)) |data| {
                    if (doc.getDictKey(s.dict, "Subtype").isName("OpenType")) {
                        const t = ttf.Font.parse(data) catch null;
                        if (t) |tt| {
                            if (tt.glyf.len > 0) f.tt = tt;
                        }
                    }
                    // Type1C, u OpenType con contornos CFF
                    if (f.tt == null) f.cf = cff.Font.parse(r.arena(), data) catch null;
                }
            } else if (doc.getDictKey(x, "FontFile") == .stream) {
                if (decodeFontFile(r, doc.getDictKey(x, "FontFile").stream)) |data| {
                    f.loadNamed(r, data);
                }
            }
        }
        if (f.t1) |*t| return f.mapByNames(r, d, t);
        if (f.cf) |*t| return f.mapByNames(r, d, t);
        if (f.tt == null and std.mem.indexOf(u8, base_name, "Dingbats") != null) return f.mapDingbats(r, d);
        const is_tt = std.mem.eql(u8, subtype, "TrueType");
        const is_std_symbol = f.tt == null and std.mem.indexOf(u8, base_name, "Symbol") != null;
        const default_names: *const [256]?[]const u8 = if (is_std_symbol) &enc.symbol else if (is_tt and !symbolic) &enc.standard else &enc.standard;
        const names = encodingNames(r, d, default_names);
        const has_enc = d.get("Encoding") != null;
        if (f.tt == null) {
            f.tt = systemFont(base_name, flags);
            f.substitute = f.tt != null;
        }
        const std14_courier = f.substitute and (std.mem.eql(u8, base_name, "Courier") or
            std.mem.eql(u8, base_name, "Courier-Bold") or
            std.mem.eql(u8, base_name, "Courier-Oblique") or
            std.mem.eql(u8, base_name, "Courier-BoldOblique"));
        const tt = if (f.tt) |*t| t else return;
        for (0..256) |code| {
            var gid: u32 = 0;
            const name = names[code];
            const explicit_notdef = name != null and std.mem.eql(u8, name.?, ".notdef");
            if (!explicit_notdef and !f.substitute and (symbolic or (tt.cmap_31 == null and tt.cmap_310 == null)) and !(has_enc and !symbolic)) {
                const cc: u32 = @intCast(code);
                gid = tt.lookup(tt.cmap_30, cc);
                if (gid == 0) gid = tt.lookup(tt.cmap_30, 0xF000 + cc);
                if (gid == 0) gid = tt.lookup(tt.cmap_30, 0xF100 + cc);
                if (gid == 0) gid = tt.lookup(tt.cmap_30, 0xF200 + cc);
                if (gid == 0) gid = tt.lookup(tt.cmap_10, cc);
                if (gid == 0 and tt.cmap_30 == null and tt.cmap_10 == null and tt.cmap_31 == null) gid = cc;
            }
            // Symbol estándar sin incrustar: funciona igual en Windows (cmap 3,0 PUA),
            // macOS (Symbol.ttf con cmap 0,x / 3,1 Unicode o 1,0 MacSymbol) y Linux (Serif Unicode).
            if (f.substitute and is_std_symbol) {
                const sym_code: ?u32 = if (name) |n| (if (enc.symbolCode(n)) |sc| @as(u32, sc) else null) else if (!has_enc) @as(u32, @intCast(code)) else null;
                if (sym_code) |sc| {
                    if (tt.cmap_30 != null and tt.cmap_31 == null) gid = tt.lookup(tt.cmap_30, 0xF000 + sc);
                }
                if (gid == 0) {
                    if (name) |n| {
                        const u = enc.nameToUnicode(n);
                        if (u != 0) gid = glyphForUnicodeAlias(tt, u);
                        if (gid == 0) gid = tt.glyphByName(n);
                    }
                }
                if (gid == 0) {
                    if (sym_code) |sc| {
                        gid = tt.lookup(tt.cmap_30, 0xF000 + sc);
                        if (gid == 0) gid = tt.lookup(tt.cmap_10, sc);
                    }
                }
            } else if (f.substitute and tt.cmap_30 != null and tt.cmap_31 == null) {
                // otras sustitutas con cmap de símbolos (p. ej. Wingdings): su codificación propia
                gid = tt.lookup(tt.cmap_30, 0xF000 + @as(u32, @intCast(code)));
            }
            if (gid == 0 and !explicit_notdef) {
                if (name) |n| {
                    const u = enc.nameToUnicode(n);
                    if (u != 0) gid = glyphForUnicodeAlias(tt, u);
                    if (gid == 0 and !f.substitute) gid = tt.glyphByName(n);
                    if (gid == 0 and !f.substitute) {
                        if (enc.macCode(n)) |mc| gid = tt.lookup(tt.cmap_10, mc);
                    }
                    if (gid == 0 and !f.substitute) gid = indexName(n, tt.num_glyphs);
                } else if (f.substitute) {
                    gid = tt.glyphForUnicode(@intCast(code));
                }
            }
            if (gid == 0 and !explicit_notdef and !f.substitute) {
                const cc: u32 = @intCast(code);
                gid = tt.lookup(tt.cmap_30, 0xF000 + cc);
                if (gid == 0) gid = tt.lookup(tt.cmap_10, cc);
                // simbólica que solo trae (3,1): los códigos van tal cual o en 0xF000
                if (gid == 0 and symbolic) gid = tt.lookup(tt.cmap_31, cc);
                if (gid == 0 and symbolic) gid = tt.lookup(tt.cmap_31, 0xF000 + cc);
            }
            if (!f.has_width[code] and is_std_symbol) {
                // ISO 32000-1 / AFM estándar de Symbol: avances exactos independientemente de la fuente del sistema.
                f.widths[code] = @floatFromInt(enc.symbolWidth(name, code));
                f.has_width[code] = true;
            } else if (!f.has_width[code] and gid != 0) {
                // ISO 32000-1: las 4 fuentes estándar Courier tienen ancho exacto 600 (las
                // sustitutas TrueType como Courier New / Liberation Mono tienen 1229/2048 = 600.098).
                f.widths[code] = if (std14_courier) 600.0 else tt.advance(gid);
                f.has_width[code] = true;
            } else if (!f.has_width[code] and f.substitute and name != null and std.mem.eql(u8, name.?, ".notdef")) {
                // en las 14 estándar .notdef avanza lo que el espacio
                f.widths[code] = if (std14_courier) 600.0 else tt.advance(tt.glyphForUnicode(' '));
                f.has_width[code] = true;
            }
            f.code_gid[code] = if (f.substitute) narrowed(tt, gid, f.widths[code]) else gid;
        }
    }

    /// Busca `u` en `cmap` Unicode con alias canónicos AGL/Symbol (mu, Delta, Omega, variantes griegas).
    fn glyphForUnicodeAlias(tt: *const ttf.Font, u: u32) u32 {
        const g = tt.glyphForUnicode(u);
        if (g != 0) return g;
        const alt: u32 = switch (u) {
            0x00B5 => 0x03BC, // mu (MICRO SIGN -> GREEK SMALL LETTER MU)
            0x03BC => 0x00B5,
            0x0394 => 0x2206, // Delta (GREEK -> INCREMENT)
            0x2206 => 0x0394,
            0x03A9 => 0x2126, // Omega (GREEK -> OHM SIGN)
            0x2126 => 0x03A9,
            0x03C6 => 0x03D5, // phi <-> phi1
            0x03D5 => 0x03C6,
            0x03D1 => 0x03B8, // theta1 -> theta
            0x03D6 => 0x03C9, // omega1 -> omega
            0x03D2 => 0x03A5, // Upsilon1 -> Upsilon
            0x2212 => 0x002D, // minus -> hyphen-minus
            else => 0,
        };
        return if (alt != 0) tt.glyphForUnicode(alt) else 0;
    }

    /// Fuente de sustitución más ancha que lo que dice la PDF: el glifo se estrecha para que las
    /// letras no se monten. El factor va con el glifo (bits 16 a 31, en 1/65536; 0: sin tocar).
    fn narrowed(tt: *const ttf.Font, gid: u32, w: f64) u32 {
        const adv = tt.advance(gid);
        if (gid == 0 or gid > 0xFFFF or !(w > 0) or !(w < adv * 0.99)) return gid;
        const k: u32 = @intFromFloat(w / adv * 65536);
        return gid | @max(1, k) << 16;
    }

    /// Programa de FontFile: Type 1 o, mal etiquetado, CFF.
    fn loadNamed(f: *Font, r: *interp.Renderer, data: []const u8) void {
        if (data.len > 4 and (data[0] == 1 or std.mem.eql(u8, data[0..4], "OTTO"))) {
            f.cf = cff.Font.parse(r.arena(), data) catch null;
            if (f.cf != null) return;
        }
        f.t1 = type1.Font.parse(r.arena(), data) catch null;
    }

    /// ZapfDingbats sin incrustar: su codificación propia y los nombres de /Differences. (Una
    /// codificación base de texto, frecuente en formularios, no le afecta.)
    fn mapDingbats(f: *Font, r: *interp.Renderer, d: Dict) void {
        const none = [_]?[]const u8{null} ** 256;
        const named = encodingNames(r, d, &none);
        f.ding = true;
        const sys = loadSys("ZapfDingbats.ttf", 0);
        f.tt = sys;
        for (0..256) |code| {
            var g: u32 = @intCast(code);
            if (named[code]) |n| {
                if (dingbats.codeOf(n)) |x| g = x;
            }
            f.code_gid[code] = g;
            // el dibujo de la del sistema, si lo tiene; si no, el propio
            if (sys) |*t| {
                const sg = t.glyphForUnicode(dingbats.unicodeOf(g));
                if (sg != 0) f.code_gid[code] = DING_SYS + sg;
            }
            if (!f.has_width[code]) {
                f.widths[code] = dingbats.advance(g);
                f.has_width[code] = true;
            }
        }
    }

    /// FontFile2: TrueType, o un OpenType con contornos CFF que no debería ir ahí pero se ve.
    fn loadFontFile2(f: *Font, r: *interp.Renderer, data: []const u8) void {
        f.tt = ttf.Font.parse(data) catch null;
        if (f.tt) |tt| if (tt.glyf.len > 0) return;
        if (cff.findCffTable(data) == null) return;
        f.cf = cff.Font.parse(r.arena(), data) catch return;
        f.cf_gid = true;
        f.tt = null;
    }

    /// Nombres «g123», «gid123» o «glyph123» que no están en ninguna tabla: por convenio de
    /// muchos generadores, el número es el índice del glifo.
    fn indexName(n: []const u8, num_glyphs: u32) u32 {
        const digits = for ([_][]const u8{ "glyph", "gid", "g" }) |p| {
            if (std.mem.startsWith(u8, n, p)) break n[p.len..];
        } else return 0;
        if (digits.len == 0) return 0;
        for (digits) |ch| if (ch < '0' or ch > '9') return 0;
        const g = std.fmt.parseInt(u16, digits, 10) catch return 0;
        return if (g < num_glyphs) g else 0;
    }

    /// Fuentes con nombres de glifo (Type 1, CFF): nombres solo donde la PDF los da (base o
    /// /Differences); el resto, la codificación propia de la fuente.
    fn mapByNames(f: *Font, r: *interp.Renderer, d: Dict, t: anytype) void {
        const none = [_]?[]const u8{null} ** 256;
        const named = encodingNames(r, d, &none);
        for (0..256) |code| {
            var gid: u32 = 0;
            const explicit_notdef = named[code] != null and std.mem.eql(u8, named[code].?, ".notdef");
            if (!explicit_notdef) {
                if (named[code]) |n| gid = t.glyphByName(n);
                if (gid == 0) gid = t.encodingGid(@intCast(code));
                if (gid == 0) {
                    if (enc.standard[code]) |n| gid = t.glyphByName(n);
                }
            }
            f.code_gid[code] = gid;
            if (!f.has_width[code] and gid != 0) {
                f.widths[code] = t.advance(gid);
                f.has_width[code] = true;
            }
        }
    }

    fn isUnicodeCMap(n: []const u8) bool {
        if (!std.mem.startsWith(u8, n, "Uni")) return false;
        return std.mem.indexOf(u8, n, "UTF16") != null or std.mem.indexOf(u8, n, "UCS2") != null;
    }

    fn loadType0(f: *Font, r: *interp.Renderer, d: Dict) !void {
        const doc = r.doc;
        const e = doc.getDictKey(d, "Encoding");
        var enc_name: []const u8 = "";
        if (e.getName()) |n| {
            enc_name = n;
            f.vertical = vmetrics.verticalName(n);
            f.uni_direct = isUnicodeCMap(n);
            if (r.getPredefinedCMap(n)) |pcm| {
                f.predefined = pcm;
                f.vertical = pcm.vertical;
                f.identity = false;
            } else {
                f.identity = true;
            }
        } else if (e == .stream) {
            try f.parseCMap(r, e.stream);
        }
        const desc = doc.getDictKey(d, "DescendantFonts").getArray() orelse return;
        if (desc.len == 0) return;
        const cd = doc.resolve(desc[0]).getDict() orelse return;
        const ord = if (doc.getDictKey(cd, "CIDSystemInfo").getDict()) |csi| doc.getDictKey(csi, "Ordering").getString() orelse "" else "";
        f.cjk_enc = cjk_cmap.detect(enc_name, ord, (f.identity or f.predefined != null) and !f.uni_direct and enc_name.len > 0);
        const dw_obj = doc.getDictKey(cd, "DW");
        f.has_dw = dw_obj.asNum() != null;
        f.dw = dw_obj.asNum() orelse 1000;
        if (f.vertical) f.vm = vmetrics.VMetrics.load(r.arena(), doc, cd);
        if (doc.getDictKey(cd, "W").getArray()) |w| {
            var i: usize = 0;
            var left: usize = 1 << 22;
            while (i < w.len) {
                const c0 = doc.resolve(w[i]).asInt() orelse break;
                if (i + 1 >= w.len) break;
                const nx = doc.resolve(w[i + 1]);
                if (nx.getArray()) |ws| {
                    for (ws, 0..) |x, k| try f.wmap.put(f.gpa, vmetrics.cidArg(c0 +| @as(i64, @intCast(k))), doc.resolve(x).asNum() orelse f.dw);
                    i += 2;
                } else {
                    if (i + 2 >= w.len) break;
                    const c1 = nx.asInt() orelse break;
                    const wv = doc.resolve(w[i + 2]).asNum() orelse f.dw;
                    // (no hay CID mayores de 65535; y muchos rangos enteros no caben en `left`)
                    const lo = std.math.clamp(c0, 0, 65536);
                    const hi = std.math.clamp(c1 +| 1, lo, 65536);
                    const n: usize = @intCast(hi - lo);
                    if (n > left) break;
                    left -= n;
                    for (0..n) |k| try f.wmap.put(f.gpa, @intCast(lo + @as(i64, @intCast(k))), wv);
                    i += 3;
                }
            }
        }
        if (doc.getDictKey(cd, "CIDToGIDMap") == .stream) {
            f.cid_to_gid = doc.decodeStreamRaw(doc.getDictKey(cd, "CIDToGIDMap").stream, r.arena(), 1 << 20) catch null;
        }
        if (doc.getDictKey(cd, "FontDescriptor").getDict()) |fd| {
            if (doc.getDictKey(fd, "FontFile2") == .stream) {
                if (decodeFontFile(r, doc.getDictKey(fd, "FontFile2").stream)) |data| {
                    f.loadFontFile2(r, data);
                }
            } else if (doc.getDictKey(fd, "FontFile3") == .stream) {
                const s = doc.getDictKey(fd, "FontFile3").stream;
                if (decodeFontFile(r, s)) |data| {
                    const t = ttf.Font.parse(data) catch null;
                    if (t) |tt| {
                        if (tt.glyf.len > 0) f.tt = tt;
                    }
                    // CIDFontType0C, u OpenType con CFF
                    if (f.tt == null) f.cf = cff.Font.parse(r.arena(), data) catch null;
                }
            } else if (doc.getDictKey(fd, "FontFile") == .stream) {
                if (decodeFontFile(r, doc.getDictKey(fd, "FontFile").stream)) |data| {
                    f.loadNamed(r, data);
                }
            }
        }
        if (f.tt == null and f.cf == null and f.t1 == null) try f.substituteType0(r, d, cd);
    }

    /// Compuesta sin programa utilizable: fuente del sistema, con los caracteres que da /ToUnicode
    /// o directamente el código Unicode si /Encoding es Uni*-UTF16/UCS2.
    fn substituteType0(f: *Font, r: *interp.Renderer, d: Dict, cd: Dict) !void {
        const doc = r.doc;
        const tu = doc.getDictKey(d, "ToUnicode");
        const m = try r.arena().create(tounicode.UniMap);
        m.* = .{};
        if (tu == .stream) {
            var tmp = std.heap.ArenaAllocator.init(r.gpa);
            defer tmp.deinit();
            tounicode.parseToUnicode(m, r.arena(), tmp.allocator(), doc, tu.stream, 0) catch {};
        }
        // sin /ToUnicode ni CMap Unicode/CJK, solo queda el orden de glifos habitual de TrueType (gidOf)
        const is_cid_tt = doc.getDictKey(cd, "Subtype").isName("CIDFontType2");
        if (m.isEmpty() and !f.uni_direct and f.cjk_enc == .none and !(f.identity and is_cid_tt)) return;
        const base = doc.getDictKey(cd, "BaseFont").getName() orelse doc.getDictKey(d, "BaseFont").getName() orelse "";
        var flags: i64 = 0;
        if (doc.getDictKey(cd, "FontDescriptor").getDict()) |fd| flags = doc.getInt(fd, "Flags", 0);
        const ord = if (doc.getDictKey(cd, "CIDSystemInfo").getDict()) |csi| doc.getDictKey(csi, "Ordering").getString() orelse "" else "";
        const enc_name = doc.getDictKey(d, "Encoding").getName() orelse "";
        if (cjkSystemFont(ord, enc_name, base, flags)) |cjk| {
            f.tt = cjk;
        } else {
            f.tt = systemFont(base, flags);
            if (m.isEmpty() and !f.uni_direct and f.cjk_enc == .none and f.identity and is_cid_tt and isExactSysFont(base)) {
                f.direct_gid = true;
            }
        }
        f.substitute = f.tt != null;
        f.uni = m;
    }

    fn isExactSysFont(base: []const u8) bool {
        const name = if (base.len > 7 and base[6] == '+') base[7..] else base;
        const families = [_][]const u8{
            "Arial",      "TimesNewRoman", "Times New Roman", "CourierNew",
            "Courier New", "Verdana",       "Tahoma",          "Georgia",
            "Trebuchet",  "Calibri",       "Consolas",        "ComicSans",
            "Impact",     "Wingdings",
        };
        for (families) |fam| {
            if (std.mem.startsWith(u8, name, fam)) return true;
        }
        return false;
    }

    inline fn decodeUtf16Code(code: u32) u32 {
        if (code >= 0xD8000000) {
            const hi = (code >> 16) & 0xFFFF;
            const lo = code & 0xFFFF;
            if (hi >= 0xD800 and hi <= 0xDBFF and lo >= 0xDC00 and lo <= 0xDFFF) {
                return 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
            }
            return 0;
        }
        return code;
    }

    fn substituteGid(f: *const Font, code: u32, cid: u32) u32 {
        const tt = &(f.tt orelse return 0);
        var u: u32 = 0;
        if (f.uni) |m| {
            if (!m.isEmpty()) {
                var buf: [8]u21 = undefined;
                if (m.get(code, &buf)) |s| {
                    if (s.len == 1) u = s[0];
                }
            }
        }
        if (u == 0) {
            if (f.uni_direct) {
                u = decodeUtf16Code(code);
            } else if (f.cjk_enc != .none) {
                u = cjk_cmap.toUnicode(f.cjk_enc, if (f.cjk_enc == .aj1_cid) cid else code);
            } else if (f.uni == null or f.uni.?.isEmpty()) {
                // orden estándar de Macintosh (tabla post 1.0 de OpenType): 3 es el espacio
                if (cid >= 3 and cid <= 97) {
                    u = cid + 29;
                } else if (f.direct_gid and cid > 97 and cid <= 0xFFFF and cid < tt.num_glyphs) {
                    return if (f.vertical) cid else narrowed(tt, cid, f.width(code, cid));
                }
            }
        }
        if (u <= ' ' or u == 0x3000) return 0;
        const gid = tt.glyphForUnicode(u);
        return if (f.vertical) gid else narrowed(tt, gid, f.width(code, cid));
    }

    /// CMap incrustado: rangos de códigos y cidrange/cidchar (con soporte de herencia /UseCMap).
    fn parseCMap(f: *Font, r: *interp.Renderer, s: *const syn.Stream) !void {
        const MAX_CODE_RANGES: usize = 65_536;
        const MAX_CID_RANGES: usize = 262_144;
        const OrdCid = struct { cr: CidRange, ord: u32 };
        const gpa = r.gpa;
        var codes: std.ArrayList(CodeRange) = .empty;
        defer codes.deinit(gpa);
        var cids: std.ArrayList(OrdCid) = .empty;
        defer cids.deinit(gpa);
        var notdefs: std.ArrayList(OrdCid) = .empty;
        defer notdefs.deinit(gpa);
        const alloc = r.arena();

        // Recoger cadena de herencia /UseCMap (padre -> hijo) para que el hijo prevalezca sobre el padre.
        var chain: [64]*const syn.Stream = undefined;
        var nchain: usize = 0;
        var cur_s: ?*const syn.Stream = s;
        while (cur_s) |cs| {
            if (nchain >= chain.len) break;
            var dup = false;
            for (chain[0..nchain]) |prev| {
                if (prev == cs or (prev.ref.num != 0 and prev.ref.num == cs.ref.num)) {
                    dup = true;
                    break;
                }
            }
            if (dup) break;
            chain[nchain] = cs;
            nchain += 1;
            const uo = cs.dict.get("UseCMap") orelse break;
            const ur = r.doc.resolve(uo);
            if (ur == .stream) {
                cur_s = ur.stream;
            } else {
                if (ur.getName()) |unm| {
                    if (std.mem.eql(u8, unm, "Identity-H") or std.mem.eql(u8, unm, "Identity-V")) {
                        f.identity = true;
                        f.identity_fallback = true;
                        f.vertical = std.mem.endsWith(u8, unm, "-V");
                    } else {
                        if (vmetrics.verticalName(unm)) f.vertical = true;
                        if (r.getPredefinedCMap(unm)) |pcm| {
                            f.predefined = pcm;
                        }
                    }
                }
                break;
            }
        }

        // Parsear del ancestro más lejano al hijo (los últimos ganan por `ord` mayor).
        var ci: usize = nchain;
        while (ci > 0) {
            ci -= 1;
            const cs = chain[ci];
            const data = r.doc.decodeStreamRaw(cs, r.gpa, 8 << 20) catch continue;
            defer r.gpa.free(data);
            if (vmetrics.explicitWMode(r.doc, cs.dict, data)) |wm| f.vertical = wm;
            var lex = syn.Lexer.init(data);
            var mode: u8 = 0; // 1 codespace, 2 cidrange, 3 cidchar, 4 notdefrange, 5 notdefchar
            var vals: [3]syn.Tok = undefined;
            var nv: usize = 0;
            while (true) {
                const t = lex.next();
                switch (t) {
                    .eof => break,
                    .keyword => |kw| {
                        if (std.mem.eql(u8, kw, "begincodespacerange"))
                            mode = 1
                        else if (std.mem.eql(u8, kw, "begincidrange"))
                            mode = 2
                        else if (std.mem.eql(u8, kw, "begincidchar"))
                            mode = 3
                        else if (std.mem.eql(u8, kw, "beginnotdefrange"))
                            mode = 4
                        else if (std.mem.eql(u8, kw, "beginnotdefchar"))
                            mode = 5
                        else if (std.mem.startsWith(u8, kw, "end"))
                            mode = 0;
                        nv = 0;
                    },
                    .hex_string, .int => {
                        if (mode == 0) continue;
                        vals[nv] = t;
                        nv += 1;
                        const need: usize = if (mode == 1 or mode == 3 or mode == 5) 2 else 3;
                        if (nv == need) {
                            nv = 0;
                            switch (mode) {
                                1 => {
                                    if (codes.items.len < MAX_CODE_RANGES) {
                                        const a = hexVal(vals[0]);
                                        const b = hexVal(vals[1]);
                                        if (a[0] <= b[0]) try codes.append(gpa, .{ .lo = a[0], .hi = b[0], .len = @intCast(@min(a[1], 4)) });
                                    }
                                },
                                2 => {
                                    if (cids.items.len < MAX_CID_RANGES) {
                                        const lo = hexVal(vals[0])[0];
                                        const hi = hexVal(vals[1])[0];
                                        if (lo <= hi) try cids.append(gpa, .{
                                            .cr = .{ .lo = lo, .hi = hi, .cid = intVal(vals[2]), .len = @min(codeLen(vals[0]), 4) },
                                            .ord = @intCast(cids.items.len),
                                        });
                                    }
                                },
                                3 => {
                                    if (cids.items.len < MAX_CID_RANGES) {
                                        const a = hexVal(vals[0])[0];
                                        try cids.append(gpa, .{
                                            .cr = .{ .lo = a, .hi = a, .cid = intVal(vals[1]), .len = @min(codeLen(vals[0]), 4) },
                                            .ord = @intCast(cids.items.len),
                                        });
                                    }
                                },
                                4 => {
                                    if (notdefs.items.len < MAX_CID_RANGES) {
                                        const lo = hexVal(vals[0])[0];
                                        const hi = hexVal(vals[1])[0];
                                        if (lo <= hi) try notdefs.append(gpa, .{
                                            .cr = .{ .lo = lo, .hi = hi, .cid = intVal(vals[2]), .len = @min(codeLen(vals[0]), 4) },
                                            .ord = @intCast(notdefs.items.len),
                                        });
                                    }
                                },
                                5 => {
                                    if (notdefs.items.len < MAX_CID_RANGES) {
                                        const a = hexVal(vals[0])[0];
                                        try notdefs.append(gpa, .{
                                            .cr = .{ .lo = a, .hi = a, .cid = intVal(vals[1]), .len = @min(codeLen(vals[0]), 4) },
                                            .ord = @intCast(notdefs.items.len),
                                        });
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        }
        // Si hay muchos rangos, ordenar de forma estable y volverlos disjuntos para búsqueda binaria O(log N)
        // (evita ataques O(N×M) por carácter y preserva prioridad del primer rango declarado).
        if (codes.items.len > 32) {
            std.mem.sort(CodeRange, codes.items, {}, struct {
                fn lt(_: void, a: CodeRange, b: CodeRange) bool {
                    if (a.len != b.len) return a.len < b.len;
                    return a.lo < b.lo;
                }
            }.lt);
            var out_n: usize = 0;
            for (codes.items) |cr| {
                if (out_n > 0 and codes.items[out_n - 1].len == cr.len and cr.lo <= codes.items[out_n - 1].hi) {
                    if (cr.hi > codes.items[out_n - 1].hi) codes.items[out_n - 1].hi = cr.hi;
                } else {
                    codes.items[out_n] = cr;
                    out_n += 1;
                }
            }
            codes.items.len = out_n;
            f.code_sorted = true;
        }
        if (cids.items.len > 64) {
            std.mem.sort(OrdCid, cids.items, {}, struct {
                fn lt(_: void, a: OrdCid, b: OrdCid) bool {
                    if (a.cr.len != b.cr.len) return a.cr.len < b.cr.len;
                    if (a.cr.lo != b.cr.lo) return a.cr.lo < b.cr.lo;
                    return a.ord < b.ord;
                }
            }.lt);
            var out_n: usize = 0;
            for (cids.items) |oc| {
                var cr = oc.cr;
                if (out_n > 0 and cids.items[out_n - 1].cr.len == cr.len and cr.lo <= cids.items[out_n - 1].cr.hi) {
                    const prev_hi = cids.items[out_n - 1].cr.hi;
                    if (cr.hi <= prev_hi) continue;
                    const adv = (prev_hi + 1) - cr.lo;
                    cr.lo = prev_hi + 1;
                    cr.cid +|= adv;
                }
                cids.items[out_n] = .{ .cr = cr, .ord = oc.ord };
                out_n += 1;
            }
            cids.items.len = out_n;
            f.cid_sorted = true;
        }
        f.code_ranges = if (codes.items.len > 0) try alloc.dupe(CodeRange, codes.items) else &.{};
        if (cids.items.len > 0) {
            const dst = try alloc.alloc(CidRange, cids.items.len);
            for (cids.items, dst) |oc, *d| d.* = oc.cr;
            f.cid_ranges = dst;
        } else {
            f.cid_ranges = &.{};
        }
        if (notdefs.items.len > 64) {
            std.mem.sort(OrdCid, notdefs.items, {}, struct {
                fn lt(_: void, a: OrdCid, b: OrdCid) bool {
                    if (a.cr.len != b.cr.len) return a.cr.len < b.cr.len;
                    if (a.cr.lo != b.cr.lo) return a.cr.lo < b.cr.lo;
                    return a.ord > b.ord; // el hijo (ord mayor) prevalece sobre el padre
                }
            }.lt);
            var out_n: usize = 0;
            for (notdefs.items) |oc| {
                var cr = oc.cr;
                if (out_n > 0 and notdefs.items[out_n - 1].cr.len == cr.len and cr.lo <= notdefs.items[out_n - 1].cr.hi) {
                    const prev_hi = notdefs.items[out_n - 1].cr.hi;
                    if (cr.hi <= prev_hi) continue;
                    cr.lo = prev_hi + 1;
                }
                notdefs.items[out_n] = .{ .cr = cr, .ord = oc.ord };
                out_n += 1;
            }
            notdefs.items.len = out_n;
            f.notdef_sorted = true;
        }
        if (notdefs.items.len > 0) {
            const ndst = try alloc.alloc(CidRange, notdefs.items.len);
            for (notdefs.items, ndst) |oc, *d| d.* = oc.cr;
            f.notdef_ranges = ndst;
        } else {
            f.notdef_ranges = &.{};
        }
        f.identity = f.cid_ranges.len == 0 and f.notdef_ranges.len == 0 and f.predefined == null;
    }

    fn hexVal(t: syn.Tok) [2]u32 {
        switch (t) {
            .hex_string => |raw| {
                var v: u32 = 0;
                var n: u32 = 0;
                for (raw) |ch| {
                    const d: u32 = switch (ch) {
                        '0'...'9' => ch - '0',
                        'a'...'f' => ch - 'a' + 10,
                        'A'...'F' => ch - 'A' + 10,
                        else => continue,
                    };
                    v = (v << 4) | d;
                    n +|= 1;
                }
                return .{ v, @max(1, n / 2 + n % 2) };
            },
            .int => |i| return .{ vmetrics.cidArg(i), 1 },
            else => return .{ 0, 1 },
        }
    }
    fn codeLen(t: syn.Tok) u8 {
        return if (t == .hex_string) @intCast(@min(hexVal(t)[1], 255)) else 0;
    }
    fn intVal(t: syn.Tok) u32 {
        return switch (t) {
            .int => |i| vmetrics.cidArg(i),
            .hex_string => hexVal(t)[0],
            else => 0,
        };
    }

    fn loadType3(f: *Font, r: *interp.Renderer, d: Dict) !void {
        const doc = r.doc;
        var m: [6]f64 = .{ 0.001, 0, 0, 0.001, 0, 0 };
        if (doc.getDictKey(d, "FontMatrix").getArray()) |a| {
            if (a.len == 6) for (a, 0..) |x, i| {
                m[i] = doc.resolve(x).asNum() orelse m[i];
            };
        }
        f.t3_matrix = Matrix.fromArray(m);
        if (doc.getDictKey(d, "FontBBox").getArray()) |ba| {
            if (ba.len == 4) {
                const x0 = doc.resolve(ba[0]).asNum() orelse 0;
                const y0 = doc.resolve(ba[1]).asNum() orelse 0;
                const x1 = doc.resolve(ba[2]).asNum() orelse 0;
                const y1 = doc.resolve(ba[3]).asNum() orelse 0;
                const bx0 = @min(x0, x1);
                const by0 = @min(y0, y1);
                const bx1 = @max(x0, x1);
                const by1 = @max(y0, y1);
                if (bx1 > bx0 and by1 > by0) f.t3_bbox = .{ .x0 = bx0, .y0 = by0, .x1 = bx1, .y1 = by1 };
            }
        }
        // En Type 3 las anchuras de /Widths están en espacio de glifo; las transforma FontMatrix completa.
        f.loadWidths(r, d, 1.0);
        f.t3_procs = doc.getDictKey(d, "CharProcs").getDict() orelse .{};
        f.t3_res = doc.getDictKey(d, "Resources").getDict();
        const empty = [_]?[]const u8{null} ** 256;
        f.t3_names = encodingNames(r, d, &empty);
    }

    /// ¿Puede algún CharProc de esta fuente Type 3 invocar un ExtGState translúcido (`gs` o `Do`)?
    pub fn t3MayTranspGs(f: *Font, r: *interp.Renderer, parent_has_tr: bool) bool {
        if (f.t3_res) |tr| return interp.Ctx.resHasTranspGs(r.doc, tr);
        if (!parent_has_tr) return false;
        if (f.t3_proc_has_gs) |cached| return cached;
        var has_gs = false;
        if (f.t3_procs.entries.len > 512) {
            has_gs = true;
        } else {
            for (f.t3_procs.entries) |ent| {
                const so = r.doc.resolve(ent.val);
                if (so != .stream) continue;
                const st = so.stream;
                if (st.raw.len > (64 << 10)) {
                    has_gs = true;
                    break;
                }
                const data = r.getContent(st);
                var lex = syn.Lexer.init(data);
                var steps: usize = 0;
                while (steps < 16384) : (steps += 1) {
                    const tok = lex.next();
                    switch (tok) {
                        .eof => break,
                        .keyword => |kw| {
                            if (std.mem.eql(u8, kw, "gs") or std.mem.eql(u8, kw, "Do")) {
                                has_gs = true;
                                break;
                            }
                        },
                        else => {},
                    }
                }
                if (steps >= 16384) has_gs = true;
                if (has_gs) break;
            }
        }
        f.t3_proc_has_gs = has_gs;
        return has_gs;
    }

    fn matchCodeRange(ranges: []const CodeRange, len: u8, v: u32) bool {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = ranges[mid];
            if (r.len < len or (r.len == len and r.lo <= v)) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) {
            const r = ranges[lo - 1];
            if (r.len == len and v >= r.lo and v <= r.hi) return true;
        }
        return false;
    }

    fn matchCidRange(ranges: []const CidRange, len: u8, code: u32) ?u32 {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = ranges[mid];
            if (r.len < len or (r.len == len and r.lo <= code)) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) {
            const r = ranges[lo - 1];
            if (r.len == len and code >= r.lo and code <= r.hi) return r.cid +| (code - r.lo);
        }
        return null;
    }

    fn matchNotdefRange(ranges: []const CidRange, len: u8, code: u32) ?u32 {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = ranges[mid];
            if (r.len < len or (r.len == len and r.lo <= code)) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) {
            const r = ranges[lo - 1];
            if (r.len == len and code >= r.lo and code <= r.hi) return r.cid;
        }
        return null;
    }

    /// Siguiente código de la cadena: {código, longitud en bytes}.
    pub fn nextCode(f: *const Font, s: []const u8, i: usize) [2]u32 {
        if (f.kind != .type0) return .{ s[i], 1 };
        if (f.code_ranges.len > 0) {
            var len: usize = 1;
            while (len <= 4 and i + len <= s.len) : (len += 1) {
                var v: u32 = 0;
                for (s[i .. i + len]) |b| v = (v << 8) | b;
                if (f.code_sorted) {
                    if (matchCodeRange(f.code_ranges, @intCast(len), v)) return .{ v, @intCast(len) };
                } else {
                    for (f.code_ranges) |cr| {
                        if (cr.len == len and v >= cr.lo and v <= cr.hi) return .{ v, @intCast(len) };
                    }
                }
            }
        }
        if (f.predefined) |pcm| {
            if (pcm.nextCode(s, i)) |nc| return nc;
        }
        if (f.cjk_enc != .none and f.cjk_enc != .aj1_cid) {
            return cjk_cmap.nextCode(f.cjk_enc, s, i);
        }
        if (i + 2 <= s.len) {
            const hi: u32 = (@as(u32, s[i]) << 8) | s[i + 1];
            if (f.uni_direct and hi >= 0xD800 and hi <= 0xDBFF and i + 4 <= s.len) {
                const lo: u32 = (@as(u32, s[i + 2]) << 8) | s[i + 3];
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    return .{ 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00), 4 };
                }
            }
            return .{ hi, 2 };
        }
        return .{ s[i], 1 };
    }

    pub fn cidOf(f: *const Font, code: u32, len: u32) u32 {
        if (f.identity) return code;
        // 1. Coincidencia exacta por longitud (o longitud 0) en el CMap embebido.
        if (f.cid_ranges.len > 0) {
            if (f.cid_sorted) {
                const l8: u8 = @intCast(@min(len, 255));
                if (matchCidRange(f.cid_ranges, l8, code)) |cid| return cid;
                if (l8 != 0) {
                    if (matchCidRange(f.cid_ranges, 0, code)) |cid| return cid;
                }
            } else {
                // <20> y <0020> son códigos distintos
                for (f.cid_ranges) |cr| {
                    if (code >= cr.lo and code <= cr.hi and (cr.len == len or cr.len == 0)) return cr.cid +| (code - cr.lo);
                }
            }
        }
        // 2. CMap predefinido heredado vía /UseCMap (o directo).
        if (f.predefined) |pcm| {
            if (pcm.lookupCid(code, len)) |cid| return cid;
        }
        // 3. Fallback tolerante de otras longitudes en el CMap embebido.
        if (f.cid_ranges.len > 0) {
            if (f.cid_sorted) {
                const l8: u8 = @intCast(@min(len, 255));
                for ([_]u8{ 1, 2, 3, 4 }) |fl| {
                    if (fl == l8) continue;
                    if (matchCidRange(f.cid_ranges, fl, code)) |cid| return cid;
                }
            } else {
                for (f.cid_ranges) |cr| {
                    if (code >= cr.lo and code <= cr.hi) return cr.cid +| (code - cr.lo);
                }
            }
        }
        // 4. Rangos notdef del CMap (ISO 32000-1 §9.7.6.2): mapean a un CID fijo (sin incrementar).
        if (f.notdef_ranges.len > 0) {
            if (f.notdef_sorted) {
                const l8: u8 = @intCast(@min(len, 255));
                if (matchNotdefRange(f.notdef_ranges, l8, code)) |cid| return cid;
                if (l8 != 0) {
                    if (matchNotdefRange(f.notdef_ranges, 0, code)) |cid| return cid;
                }
                for ([_]u8{ 1, 2, 3, 4 }) |fl| {
                    if (fl == l8) continue;
                    if (matchNotdefRange(f.notdef_ranges, fl, code)) |cid| return cid;
                }
            } else {
                var ni: usize = f.notdef_ranges.len;
                while (ni > 0) {
                    ni -= 1;
                    const nr = f.notdef_ranges[ni];
                    if (code >= nr.lo and code <= nr.hi and (nr.len == len or nr.len == 0)) return nr.cid;
                }
                ni = f.notdef_ranges.len;
                while (ni > 0) {
                    ni -= 1;
                    const nr = f.notdef_ranges[ni];
                    if (code >= nr.lo and code <= nr.hi) return nr.cid;
                }
            }
        }
        // 5. Fallback Identity si el CMap embebido heredó de /Identity-H o /Identity-V.
        if (f.identity_fallback) return code;
        return 0;
    }

    /// Avance en milésimas de em.
    pub fn width(f: *const Font, code: u32, cid: u32) f64 {
        if (f.kind == .type0) {
            if (f.predefined != null) {
                if (f.wmap.get(cid)) |w| return w;
                // ISO 32000-1 §9.7.4.3: en CIDFont incrustada o que declara explícitamente /W o /DW,
                // los CIDs fuera de /W usan /DW (nunca el avance de una fuente sustituta del sistema).
                if (!f.substitute or f.wmap.count() > 0 or f.has_dw) return f.dw;
            }
            if (f.uni_direct) {
                const u = decodeUtf16Code(code);
                // En CMap Unicode predefinido (UniJIS/GB/CNS/KS-UTF16/UCS2), /W está indexado por
                // CID de Adobe: ASCII 0x20..0x7E corresponde a CID 1..95.
                if (u >= 0x20 and u <= 0x7E) {
                    if (f.wmap.get(u - 31)) |w| return w;
                }
                if (u >= 0xFF61 and u <= 0xFF9F) return 500;
                if (f.tt) |*tt| {
                    const g = if (u > 0) tt.glyphForUnicode(u) else 0;
                    if (g != 0) {
                        const adv = tt.advance(g);
                        if (adv > 0) return adv;
                    }
                }
                return if (u > 0 and u < 0x80) 500 else f.dw;
            }
            if (f.cjk_enc == .euc_jp or f.cjk_enc == .sjis) {
                if (code >= 0x20 and code <= 0x7E) {
                    if (f.wmap.get(231 + (code - 0x20))) |w| return w;
                    if (f.wmap.get(code - 31)) |w| return w;
                    return 500;
                }
                if ((code >= 0xA1 and code <= 0xDF) or (f.cjk_enc == .euc_jp and (code >> 8) == 0x8E)) return 500;
                return f.dw;
            }
            if (f.cjk_enc == .gbk) {
                if (code >= 0x20 and code <= 0x7E) {
                    if (f.wmap.get(code - 31)) |w| return w;
                    if (f.wmap.get(code + 782)) |w| return w;
                    return 500;
                }
                return f.dw;
            }
            return f.wmap.get(cid) orelse f.dw;
        }
        if (f.kind == .type3) {
            const raw_w = if (code < 256 and f.has_width[code]) f.widths[code] else f.missing_width;
            return raw_w * f.t3_matrix.a * 1000.0;
        }
        if (code < 256 and f.has_width[code]) return f.widths[code];
        return f.missing_width;
    }

    pub fn gidOf(f: *const Font, code: u32, cid: u32) u32 {
        if (f.kind == .type0) {
            if (f.substitute) return f.substituteGid(code, cid);
            // CFF CID: el charset de la fuente lleva de CID a glifo
            if (f.cf) |*c| if (!f.cf_gid and (c.isCid() or f.cid_to_gid == null)) return c.cidToGid(cid);
            if (f.cid_to_gid) |m| {
                const o = @as(usize, cid) * 2;
                if (o + 2 <= m.len) return (@as(u32, m[o]) << 8) | m[o + 1];
                return 0;
            }
            return cid;
        }
        return if (code < 256) f.code_gid[code] else 0;
    }

    pub fn glyph(f: *Font, gid: u32) ?*GlyphInfo {
        if (f.glyphs.get(gid)) |g| return g;
        if (f.tt == null and f.t1 == null and f.cf == null and !f.ding) return null;
        // a la sustituta le falta el carácter: mejor nada que el cuadro de su .notdef
        if (f.substitute and gid == 0) return null;
        if (f.glyph_pts >= (8 << 20)) return null;
        const g = f.gpa.create(GlyphInfo) catch return null;
        g.* = .{};
        const ident = [6]f64{ 1, 0, 0, 1, 0, 0 };
        if (f.cf) |*t| {
            t.outline(f.gpa, gid, &g.path, ident) catch {};
        } else if (f.t1) |*t| {
            t.outline(f.gpa, gid, &g.path, ident) catch {};
        } else if (f.ding and gid >= DING_SYS) {
            f.tt.?.outline(f.gpa, gid - DING_SYS, &g.path, ident, 0) catch {};
        } else if (f.ding) {
            dingbats.outline(f.gpa, gid, &g.path) catch {};
        } else if (f.tt) |*tt| {
            const k = if (f.substitute) gid >> 16 else 0;
            const m = if (k == 0) ident else [6]f64{ @as(f64, @floatFromInt(k)) / 65536, 0, 0, 1, 0, 0 };
            const raw_gid = if (f.substitute) gid & 0xFFFF else gid;
            if (tt.tricky) {
                if (!f.tt_prog_tried) {
                    f.tt_prog_tried = true;
                    f.tt_prog = ttvm.Program.init(f.gpa, tt.units_raw, tt.fpgm, tt.prep, tt.cvt, tt.max_fdefs, tt.max_storage) catch null;
                }
                if (f.tt_prog) |*prog| {
                    tt.outlineHinted(f.gpa, raw_gid, &g.path, m, prog) catch {};
                } else {
                    tt.outline(f.gpa, raw_gid, &g.path, m, 0) catch {};
                }
            } else {
                tt.outline(f.gpa, raw_gid, &g.path, m, 0) catch {};
            }
        }
        f.glyphs.put(f.gpa, gid, g) catch {
            g.path.deinit(f.gpa);
            f.gpa.destroy(g);
            return null;
        };
        f.glyph_pts +|= g.path.pts.items.len;
        return g;
    }
};

inline fn ensureMeasured(g: *GlyphInfo) void {
    if (!g.measured) {
        g.measured = true;
        measure(undefined, g);
    }
}

/// Caja, área de tinta (con signo sumado: los huecos restan) y centroide del contorno.
fn measure(gpa: Allocator, g: *GlyphInfo) void {
    _ = gpa;
    var a: f64 = 0;
    var cx: f64 = 0;
    var cy: f64 = 0;
    var bb = Rect.empty;
    const pts = g.path.pts.items;
    var pi: usize = 0;
    var cur = [2]f64{ 0, 0 };
    var start = [2]f64{ 0, 0 };
    const S = struct {
        fn seg(p0: [2]f64, p1: [2]f64, aa: *f64, xx: *f64, yy: *f64, b: *Rect) void {
            const cr = p0[0] * p1[1] - p1[0] * p0[1];
            aa.* += cr;
            xx.* += (p0[0] + p1[0]) * cr;
            yy.* += (p0[1] + p1[1]) * cr;
            b.include(p1[0], p1[1]);
        }
    };
    for (g.path.verbs.items) |v| {
        switch (v) {
            .move => {
                if (cur[0] != start[0] or cur[1] != start[1]) S.seg(cur, start, &a, &cx, &cy, &bb);
                cur = pts[pi];
                start = cur;
                bb.include(cur[0], cur[1]);
                pi += 1;
            },
            .line => {
                S.seg(cur, pts[pi], &a, &cx, &cy, &bb);
                cur = pts[pi];
                pi += 1;
            },
            .curve => {
                const p1 = pts[pi];
                const p2 = pts[pi + 1];
                const p3 = pts[pi + 2];
                pi += 3;
                var prev = cur;
                const N = 12;
                for (1..N + 1) |k| {
                    const t = @as(f64, @floatFromInt(k)) / N;
                    const mt = 1 - t;
                    const q = [2]f64{
                        mt * mt * mt * cur[0] + 3 * mt * mt * t * p1[0] + 3 * mt * t * t * p2[0] + t * t * t * p3[0],
                        mt * mt * mt * cur[1] + 3 * mt * mt * t * p1[1] + 3 * mt * t * t * p2[1] + t * t * t * p3[1],
                    };
                    S.seg(prev, q, &a, &cx, &cy, &bb);
                    prev = q;
                }
                cur = p3;
            },
            .close => {
                S.seg(cur, start, &a, &cx, &cy, &bb);
                cur = start;
            },
        }
    }
    if (cur[0] != start[0] or cur[1] != start[1]) S.seg(cur, start, &a, &cx, &cy, &bb);
    a *= 0.5;
    g.bbox = bb;
    g.ink = @abs(a);
    if (a != 0) {
        g.cx = cx / (6 * a);
        g.cy = cy / (6 * a);
    } else {
        g.cx = (bb.x0 + bb.x1) / 2;
        g.cy = (bb.y0 + bb.y1) / 2;
    }
}

// ------------------------------------------------------------------ fuentes del sistema

/// Glifos de la ZapfDingbats del sistema: van detrás de los 256 códigos de los dibujos propios.
const DING_SYS = 256;

const SysFont = struct { name: []const u8, style: u2, font: ?ttf.Font };
var sys_mutex: std.Thread.Mutex = .{};
var sys_cache: [64]SysFont = undefined;
var sys_n: usize = 0;

fn systemFont(base: []const u8, flags: i64) ?ttf.Font {
    var bold = std.mem.indexOf(u8, base, "Bold") != null or std.mem.indexOf(u8, base, "Black") != null or std.mem.indexOf(u8, base, "Heavy") != null;
    const italic = std.mem.indexOf(u8, base, "Italic") != null or std.mem.indexOf(u8, base, "Oblique") != null or (flags & 64 != 0);
    if (flags & (1 << 18) != 0) bold = true;
    const serif = std.mem.indexOf(u8, base, "Times") != null or (flags & 2 != 0 and std.mem.indexOf(u8, base, "Arial") == null and std.mem.indexOf(u8, base, "Helvetica") == null);
    const mono = std.mem.indexOf(u8, base, "Courier") != null or (flags & 1 != 0);
    const symbol = std.mem.indexOf(u8, base, "Symbol") != null;
    const file: []const u8 = if (symbol) "symbol.ttf" else if (mono) (if (bold and italic) "courbi.ttf" else if (bold) "courbd.ttf" else if (italic) "couri.ttf" else "cour.ttf") else if (serif) (if (bold and italic) "timesbi.ttf" else if (bold) "timesbd.ttf" else if (italic) "timesi.ttf" else "times.ttf") else (if (bold and italic) "arialbi.ttf" else if (bold) "arialbd.ttf" else if (italic) "ariali.ttf" else "arial.ttf");
    if (!symbol) if (familyFile(base, bold, italic)) |name| {
        if (loadSys(name, 0)) |t| return t;
    };
    // las estándar con su propio nombre (macOS las trae), antes que su equivalente
    if (!symbol) if (standardFile(base)) |name| {
        const style = @as(u2, @intFromBool(bold)) | @as(u2, @intFromBool(italic)) << 1;
        if (loadSys(name, style)) |t| return t;
    };
    if (symbol) return loadSys(file, 0) orelse loadSys("times.ttf", 0) orelse loadSys("arial.ttf", 0);
    return loadSys(file, 0) orelse loadSys("arial.ttf", 0);
}

/// Colección de una de las 14 fuentes estándar, si es la que pide la PDF (no TimesNewRoman ni Arial).
fn standardFile(base: []const u8) ?[]const u8 {
    const tab = [_][2][]const u8{ .{ "Times", "Times.ttc" }, .{ "Helvetica", "Helvetica.ttc" }, .{ "Courier", "Courier.ttc" } };
    for (tab) |t| {
        if (!std.mem.startsWith(u8, base, t[0])) continue;
        const rest = base[t[0].len..];
        if (rest.len == 0 or rest[0] == '-' or rest[0] == ',') return t[1];
    }
    return null;
}

/// Familias corrientes que suelen estar instaladas: si está la que pide la PDF, esa misma.
/// Ficheros de la normal, negrita, cursiva y negrita cursiva.
fn familyFile(base: []const u8, bold: bool, italic: bool) ?[]const u8 {
    const T = struct { []const u8, [4][]const u8 };
    const tab = [_]T{
        .{ "Impact", .{ "impact.ttf", "impact.ttf", "impact.ttf", "impact.ttf" } },
        .{ "Verdana", .{ "verdana.ttf", "verdanab.ttf", "verdanai.ttf", "verdanaz.ttf" } },
        .{ "Tahoma", .{ "tahoma.ttf", "tahomabd.ttf", "tahoma.ttf", "tahomabd.ttf" } },
        .{ "Georgia", .{ "georgia.ttf", "georgiab.ttf", "georgiai.ttf", "georgiaz.ttf" } },
        .{ "Trebuchet", .{ "trebuc.ttf", "trebucbd.ttf", "trebucit.ttf", "trebucbi.ttf" } },
        .{ "Calibri", .{ "calibri.ttf", "calibrib.ttf", "calibrii.ttf", "calibriz.ttf" } },
        .{ "Consolas", .{ "consola.ttf", "consolab.ttf", "consolai.ttf", "consolaz.ttf" } },
        .{ "ComicSans", .{ "comic.ttf", "comicbd.ttf", "comici.ttf", "comicz.ttf" } },
        .{ "Arial-Black", .{ "ariblk.ttf", "ariblk.ttf", "ariblk.ttf", "ariblk.ttf" } },
        .{ "ArialBlack", .{ "ariblk.ttf", "ariblk.ttf", "ariblk.ttf", "ariblk.ttf" } },
        .{ "Wingdings", .{ "wingding.ttf", "wingding.ttf", "wingding.ttf", "wingding.ttf" } },
        .{ "ArialNarrow", .{ "arialn.ttf", "arialnb.ttf", "arialni.ttf", "arialnbi.ttf" } },
    };
    // sin el prefijo de subconjunto (ABCDEF+)
    const name = if (base.len > 7 and base[6] == '+') base[7..] else base;
    const k = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
    for (tab) |t| if (std.mem.startsWith(u8, name, t[0])) return t[1][k];
    return null;
}

/// Nombres de macOS y de Liberation (mismas métricas) de los ficheros de Windows.
fn sysAltNames(file: []const u8) [2][]const u8 {
    const T = struct { []const u8, []const u8, []const u8 };
    const tab = [_]T{
        .{ "arial.ttf", "Arial.ttf", "LiberationSans-Regular.ttf" },
        .{ "arialbd.ttf", "Arial Bold.ttf", "LiberationSans-Bold.ttf" },
        .{ "ariali.ttf", "Arial Italic.ttf", "LiberationSans-Italic.ttf" },
        .{ "arialbi.ttf", "Arial Bold Italic.ttf", "LiberationSans-BoldItalic.ttf" },
        .{ "times.ttf", "Times New Roman.ttf", "LiberationSerif-Regular.ttf" },
        .{ "timesbd.ttf", "Times New Roman Bold.ttf", "LiberationSerif-Bold.ttf" },
        .{ "timesi.ttf", "Times New Roman Italic.ttf", "LiberationSerif-Italic.ttf" },
        .{ "timesbi.ttf", "Times New Roman Bold Italic.ttf", "LiberationSerif-BoldItalic.ttf" },
        .{ "cour.ttf", "Courier New.ttf", "LiberationMono-Regular.ttf" },
        .{ "courbd.ttf", "Courier New Bold.ttf", "LiberationMono-Bold.ttf" },
        .{ "couri.ttf", "Courier New Italic.ttf", "LiberationMono-Italic.ttf" },
        .{ "courbi.ttf", "Courier New Bold Italic.ttf", "LiberationMono-BoldItalic.ttf" },
        .{ "symbol.ttf", "Symbol.ttf", "LiberationSerif-Regular.ttf" },
        .{ "arialn.ttf", "Arial Narrow.ttf", "LiberationSansNarrow-Regular.ttf" },
        .{ "arialnb.ttf", "Arial Narrow Bold.ttf", "LiberationSansNarrow-Bold.ttf" },
        .{ "arialni.ttf", "Arial Narrow Italic.ttf", "LiberationSansNarrow-Italic.ttf" },
        .{ "arialnbi.ttf", "Arial Narrow Bold Italic.ttf", "LiberationSansNarrow-BoldItalic.ttf" },
        .{ "impact.ttf", "Impact.ttf", "" },
        .{ "verdana.ttf", "Verdana.ttf", "" },
        .{ "verdanab.ttf", "Verdana Bold.ttf", "" },
        .{ "verdanai.ttf", "Verdana Italic.ttf", "" },
        .{ "verdanaz.ttf", "Verdana Bold Italic.ttf", "" },
        .{ "tahoma.ttf", "Tahoma.ttf", "" },
        .{ "tahomabd.ttf", "Tahoma Bold.ttf", "" },
        .{ "georgia.ttf", "Georgia.ttf", "" },
        .{ "georgiab.ttf", "Georgia Bold.ttf", "" },
        .{ "georgiai.ttf", "Georgia Italic.ttf", "" },
        .{ "georgiaz.ttf", "Georgia Bold Italic.ttf", "" },
        .{ "trebuc.ttf", "Trebuchet MS.ttf", "" },
        .{ "trebucbd.ttf", "Trebuchet MS Bold.ttf", "" },
        .{ "trebucit.ttf", "Trebuchet MS Italic.ttf", "" },
        .{ "trebucbi.ttf", "Trebuchet MS Bold Italic.ttf", "" },
        .{ "comic.ttf", "Comic Sans MS.ttf", "" },
        .{ "comicbd.ttf", "Comic Sans MS Bold.ttf", "" },
        .{ "ariblk.ttf", "Arial Black.ttf", "" },
        .{ "wingding.ttf", "Wingdings.ttf", "" },
    };
    for (tab) |t| if (std.mem.eql(u8, t[0], file)) return .{ t[1], t[2] };
    return .{ "", "" };
}

/// Fuente TrueType CJK del sistema cuando el diccionario pide una colección CJK (o un nombre
/// CJK conocido). Solo acepta ficheros con contornos TrueType (`glyf.len > 0`).
fn cjkSystemFont(ordering: []const u8, enc_name: []const u8, base: []const u8, flags: i64) ?ttf.Font {
    const is_jp = std.mem.eql(u8, ordering, "Japan1") or std.mem.startsWith(u8, enc_name, "UniJIS") or
        std.mem.eql(u8, enc_name, "EUC-H") or std.mem.eql(u8, enc_name, "EUC-V") or
        std.mem.indexOf(u8, enc_name, "RKSJ-") != null or
        std.mem.indexOf(u8, base, "Mincho") != null or std.mem.indexOf(u8, base, "MSGothic") != null or
        std.mem.indexOf(u8, base, "MS-Gothic") != null or std.mem.indexOf(u8, base, "MS-PGothic") != null or
        std.mem.indexOf(u8, base, "MSPGothic") != null or std.mem.indexOf(u8, base, "MS-UIGothic") != null or
        std.mem.indexOf(u8, base, "YuGothic") != null or std.mem.indexOf(u8, base, "YuGo") != null or
        std.mem.indexOf(u8, base, "GothicBBB") != null or std.mem.indexOf(u8, base, "IPAGothic") != null or
        std.mem.indexOf(u8, base, "IPAPGothic") != null or std.mem.indexOf(u8, base, "NotoSansJP") != null or
        std.mem.indexOf(u8, base, "NotoSerifJP") != null or std.mem.indexOf(u8, base, "NotoSansCJK") != null or
        std.mem.indexOf(u8, base, "Meiryo") != null or std.mem.indexOf(u8, base, "Hiragino") != null or
        std.mem.indexOf(u8, base, "KozMin") != null or std.mem.indexOf(u8, base, "KozGo") != null or
        std.mem.indexOf(u8, base, "Ryumin") != null or std.mem.indexOf(u8, base, "Heisei") != null;
    const is_sc = std.mem.eql(u8, ordering, "GB1") or std.mem.startsWith(u8, enc_name, "UniGB") or
        std.mem.startsWith(u8, enc_name, "GBK") or std.mem.startsWith(u8, enc_name, "GB-") or
        std.mem.startsWith(u8, enc_name, "GBpc") or
        std.mem.indexOf(u8, base, "SimSun") != null or std.mem.indexOf(u8, base, "SimHei") != null or
        std.mem.indexOf(u8, base, "STSong") != null or std.mem.indexOf(u8, base, "STHeiti") != null or
        std.mem.indexOf(u8, base, "Songti") != null or std.mem.indexOf(u8, base, "PingFang") != null or
        std.mem.indexOf(u8, base, "YaHei") != null or std.mem.indexOf(u8, base, "FangSong") != null or
        std.mem.indexOf(u8, base, "KaiTi") != null or std.mem.indexOf(u8, base, "STKaiti") != null or
        std.mem.indexOf(u8, base, "NotoSansSC") != null or std.mem.indexOf(u8, base, "NotoSerifSC") != null;
    const is_tc = std.mem.eql(u8, ordering, "CNS1") or std.mem.startsWith(u8, enc_name, "UniCNS") or
        std.mem.indexOf(u8, base, "MingLiU") != null or std.mem.indexOf(u8, base, "PMingLiU") != null or
        std.mem.indexOf(u8, base, "DFKai") != null or std.mem.indexOf(u8, base, "BiauKai") != null or
        std.mem.indexOf(u8, base, "JhengHei") != null or std.mem.indexOf(u8, base, "NotoSansTC") != null or
        std.mem.indexOf(u8, base, "NotoSerifTC") != null;
    const is_kr = std.mem.eql(u8, ordering, "Korea1") or std.mem.startsWith(u8, enc_name, "UniKS") or
        std.mem.indexOf(u8, base, "Batang") != null or std.mem.indexOf(u8, base, "Dotum") != null or
        std.mem.indexOf(u8, base, "Gulim") != null or std.mem.indexOf(u8, base, "Malgun") != null or
        std.mem.indexOf(u8, base, "AppleSDGothic") != null or std.mem.indexOf(u8, base, "AppleGothic") != null or
        std.mem.indexOf(u8, base, "NanumGothic") != null or std.mem.indexOf(u8, base, "NotoSansKR") != null or
        std.mem.indexOf(u8, base, "NotoSerifKR") != null;
    if (!is_jp and !is_sc and !is_tc and !is_kr) return null;
    const explicit_sans = std.mem.indexOf(u8, base, "Gothic") != null or std.mem.indexOf(u8, base, "Hei") != null or
        std.mem.indexOf(u8, base, "Sans") != null or std.mem.indexOf(u8, base, "PingFang") != null or
        std.mem.indexOf(u8, base, "YaHei") != null or std.mem.indexOf(u8, base, "Meiryo") != null or
        std.mem.indexOf(u8, base, "YuGo") != null or std.mem.indexOf(u8, base, "KozGo") != null or
        std.mem.indexOf(u8, base, "Dotum") != null or std.mem.indexOf(u8, base, "Gulim") != null or
        std.mem.indexOf(u8, base, "Malgun") != null or std.mem.indexOf(u8, base, "JhengHei") != null or
        std.mem.indexOf(u8, base, "\xba\xda\xcc\xe5") != null or std.mem.indexOf(u8, base, "黑体") != null;
    const serif = !explicit_sans and ((flags & 2 != 0) or std.mem.indexOf(u8, base, "Mincho") != null or
        std.mem.indexOf(u8, base, "Min") != null or std.mem.indexOf(u8, base, "Song") != null or
        std.mem.indexOf(u8, base, "Ming") != null or std.mem.indexOf(u8, base, "Ryumin") != null or
        std.mem.indexOf(u8, base, "Batang") != null or std.mem.indexOf(u8, base, "Serif") != null);
    const bold = std.mem.indexOf(u8, base, "Bold") != null or std.mem.indexOf(u8, base, "Heavy") != null or
        std.mem.indexOf(u8, base, "W6") != null or (flags & (1 << 18) != 0);
    const style: u2 = @intFromBool(bold);
    const list: []const []const u8 = switch (@import("builtin").os.tag) {
        .windows => if (is_kr)
            (if (serif) &.{ "batang.ttc", "malgun.ttf", "gulim.ttc" } else &.{ "malgun.ttf", "gulim.ttc", "batang.ttc" })
        else if (is_tc)
            (if (serif) &.{ "mingliub.ttc", "msjh.ttc", "msmincho.ttc" } else &.{ "msjh.ttc", "mingliub.ttc", "msgothic.ttc" })
        else if (is_sc)
            (if (serif) &.{ "simsun.ttc", "msyh.ttc", "msmincho.ttc" } else &.{ "msyh.ttc", "simhei.ttf", "simsun.ttc" })
        else
            (if (serif) &.{ "msmincho.ttc", "yumin.ttf", "YuGothR.ttc", "msgothic.ttc" } else &.{ "msgothic.ttc", "YuGothR.ttc", "meiryo.ttc", "msmincho.ttc" }),
        .macos => if (is_kr)
            &.{ "AppleSDGothicNeo.ttc", "Arial Unicode.ttf", "PingFang.ttc" }
        else if (serif)
            &.{ "Songti.ttc", "Arial Unicode.ttf", "PingFang.ttc", "STHeiti Light.ttc", "AppleSDGothicNeo.ttc" }
        else
            &.{ "PingFang.ttc", "Arial Unicode.ttf", "STHeiti Light.ttc", "STHeiti Medium.ttc", "Songti.ttc", "AppleSDGothicNeo.ttc" },
        else => if (serif)
            &.{ "NotoSerifCJK-Regular.ttc", "ipam.ttf", "NotoSansCJK-Regular.ttc", "ipag.ttf", "wqy-zenhei.ttc", "DroidSansFallbackFull.ttf" }
        else
            &.{ "NotoSansCJK-Regular.ttc", "ipag.ttf", "wqy-zenhei.ttc", "NotoSerifCJK-Regular.ttc", "DroidSansFallbackFull.ttf" },
    };
    for (list) |name| {
        if (loadSys(name, style)) |t| return t;
    }
    return null;
}

fn loadSys(file: []const u8, style: u2) ?ttf.Font {
    sys_mutex.lock();
    defer sys_mutex.unlock();
    for (sys_cache[0..sys_n]) |e| {
        if (e.style == style and std.mem.eql(u8, e.name, file)) return e.font;
    }
    var font: ?ttf.Font = null;
    // el mismo tipo de letra con el nombre de cada sistema (macOS) y su equivalente métrico libre (Linux)
    const alt = sysAltNames(file);
    const names = [_][]const u8{ file, alt[0], alt[1] };
    const dirs: []const []const u8 = switch (@import("builtin").os.tag) {
        .windows => &.{"C:\\Windows\\Fonts\\"},
        .macos => &.{ "/System/Library/Fonts/Supplemental/", "/Library/Fonts/", "/System/Library/Fonts/" },
        else => &.{ "/usr/share/fonts/truetype/msttcorefonts/", "/usr/share/fonts/truetype/liberation/", "/usr/share/fonts/truetype/liberation2/", "/usr/share/fonts/liberation-sans/", "/usr/share/fonts/liberation-serif/", "/usr/share/fonts/liberation-mono/", "/usr/share/fonts/opentype/noto/", "/usr/share/fonts/truetype/noto/", "/usr/share/fonts/truetype/ipafont/", "/usr/share/fonts/truetype/wqy/", "/usr/share/fonts/TTF/" },
    };
    search: for (names) |name| {
        if (name.len == 0) continue;
        for (dirs) |dir| {
            var buf: [512]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ dir, name }) catch continue;
            const mf = platform.MappedFile.open(@import("../heap.zig").page, path) catch continue;
            if (ttf.Font.parseStyle(mf.data, style)) |parsed| {
                if (parsed.glyf.len > 0) {
                    font = parsed;
                    break :search;
                }
            } else |_| {}
        }
    }
    if (sys_n < sys_cache.len) {
        sys_cache[sys_n] = .{ .name = file, .style = style, .font = font };
        sys_n += 1;
    }
    return font;
}

// ------------------------------------------------------------------ dibujo

pub fn show(c: *interp.Ctx, f: *Font, s: []const u8) !void {
    const prof = interp.prof_on;
    const tp = if (prof) std.time.nanoTimestamp() else 0;
    defer if (prof) {
        interp.profAdd(3, std.time.nanoTimestamp() - tp);
    };
    if (showTiny(c, f, s)) return;
    const gs = &c.gs;
    const fmat = Matrix{ .a = gs.fsize * gs.th, .d = gs.fsize, .f = gs.rise };
    const fill_rgb: ?[3]f32 = if (gs.fill.cs.* != .pattern) gs.fill.cs.toRGB(gs.fill.c[0..]) else null;
    const stroke_rgb: ?[3]f32 = if (gs.stroke.cs.* != .pattern and (gs.tr == 1 or gs.tr == 2 or gs.tr == 5 or gs.tr == 6)) gs.stroke.cs.toRGB(gs.stroke.c[0..]) else null;
    const dedup_opaque = f.kind != .type3 and gs.tr == 0 and gs.ca >= 1.0 and gs.blend == .normal and !c.hasSmask() and c.ko == null and fill_rgb != null;
    var zero_code: u32 = 0;
    var zero_len: usize = 0;
    var zero_rep: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const cl = f.nextCode(s, i);
        const code = cl[0];
        i += cl[1];
        const cid = if (f.kind == .type0) f.cidOf(code, cl[1]) else code;
        const w = f.width(code, cid);
        // en vertical el origen del contorno se aparta del punto de texto el vector de posición
        const vg: ?vmetrics.Glyph = if (f.vertical) f.vm.get(cid, w) else null;
        const tm0 = c.t.tm;
        errdefer c.t.tm = tm0;
        if (vg) |g| c.t.tm = Matrix.translate(-g.vx / 1000 * gs.fsize * gs.th, -g.vy / 1000 * gs.fsize).mul(tm0);
        if (f.kind == .type3) {
            // ISO 32000-1 §9.3.6: solo el modo invisible (`3 Tr`) afecta a fuentes Type 3.
            if (!c.ocHidden() and gs.tr != 3) {
                const trm = fmat.mul(c.t.tm).mul(gs.ctm);
                c.flushSplats();
                if (c.ko != null) {
                    try knockout.type3Glyph(c, f, code, trm);
                } else {
                    try drawType3(c, f, code, trm);
                }
            }
        } else if (gs.tr != 3) {
            const trm = fmat.mul(c.t.tm).mul(gs.ctm);
            const gid = f.gidOf(code, cid);
            if (gs.tr >= 4) try clipGlyph(c, f, gid, trm);
            if (gs.tr != 7) try drawGlyphRgb(c, f, gid, trm, fill_rgb, stroke_rgb);
        }
        // avance
        const single_space = cl[1] == 1 and code == 32;
        if (f.kind == .type3) {
            // ISO 32000-1 §9.6.5: en Type 3 el desplazamiento viene de /Widths (o de d0/d1 si no hay /Widths)
            // en espacio de glifo y se transforma por la FontMatrix completa (a, b, c, d).
            var gx: f64 = f.missing_width;
            var gy: f64 = 0;
            if (code < 256 and f.has_width[code]) {
                gx = f.widths[code];
                // drawType3 ya pobló `t3_cache` si el glifo es visible; evitar descomprimir CharProcs ocultos.
                if (f.t3_cache.get(code)) |inf| if (inf.has_d) {
                    gy = inf.wy;
                };
            } else if (type3Info(f, c.r, code)) |inf| {
                if (inf.has_d) {
                    gx = inf.wx;
                    gy = inf.wy;
                }
            }
            const adv = f.t3_matrix.applyVec(gx, gy);
            const tx = (adv[0] * gs.fsize + gs.tc + (if (single_space) gs.tw else 0)) * gs.th;
            const ty = adv[1] * gs.fsize;
            if (std.math.isFinite(tx) and std.math.isFinite(ty)) {
                c.t.tm.e += tx * c.t.tm.a + ty * c.t.tm.c;
                c.t.tm.f += tx * c.t.tm.b + ty * c.t.tm.d;
            }
        } else if (vg) |g| {
            c.t.tm = tm0;
            const ty = g.w1 / 1000 * gs.fsize + gs.tc + (if (single_space) gs.tw else 0);
            c.t.tm.e += ty * c.t.tm.c;
            c.t.tm.f += ty * c.t.tm.d;
        } else {
            const tx = (w / 1000 * gs.fsize + gs.tc + (if (single_space) gs.tw else 0)) * gs.th;
            c.t.tm.e += tx * c.t.tm.a;
            c.t.tm.f += tx * c.t.tm.b;
        }
        // Si el glifo opaco prácticamente no avanza en píxeles de dispositivo (p. ej. -30 Tc
        // anulando 600/1000*50 con residuo ~3.5e-15 en f64), tras saturar los bordes suavizados
        // (32 pasadas) repetir el mismo código en el mismo punto es un no-op: saltamos la racha.
        if (dedup_opaque) {
            const step_e = c.t.tm.e - tm0.e;
            const step_f = c.t.tm.f - tm0.f;
            const dv = gs.ctm.applyVec(step_e, step_f);
            const step_px = @max(@abs(dv[0]), @abs(dv[1]));
            if (step_px < 1e-6) {
                if (zero_rep > 0 and zero_code == code and zero_len == cl[1]) {
                    zero_rep += 1;
                } else {
                    zero_code = code;
                    zero_len = cl[1];
                    zero_rep = 1;
                }
                if (zero_rep >= 32) {
                    const max_skip: usize = if (step_px == 0.0)
                        s.len
                    else
                        @intFromFloat(@min(@as(f64, @floatFromInt(s.len)), @floor(1e-3 / step_px)));
                    var skipped: usize = 0;
                    if (cl[1] == 1 and code <= 0xFF) {
                        const b: u8 = @intCast(code);
                        const lim = @min(s.len, i +| max_skip);
                        const start_i = i;
                        while (i < lim and s[i] == b) i += 1;
                        skipped = i - start_i;
                    } else if (cl[1] == 2 and code <= 0xFFFF) {
                        const b0: u8 = @intCast((code >> 8) & 0xFF);
                        const b1: u8 = @intCast(code & 0xFF);
                        while (skipped < max_skip and i + 1 < s.len and s[i] == b0 and s[i + 1] == b1) {
                            i += 2;
                            skipped += 1;
                        }
                    }
                    if (skipped > 0) {
                        const sf: f64 = @floatFromInt(skipped);
                        c.t.tm.e += step_e * sf;
                        c.t.tm.f += step_f * sf;
                    }
                }
            } else {
                zero_rep = 0;
            }
        }
    }
}

/// Texto entero por debajo del píxel: toda su tinta en su centroide (lo mismo que repartir la
/// de cada glifo, que caerían en los mismos píxeles). false: no aplica, nada cambiado.
fn showTiny(c: *interp.Ctx, f: *Font, s: []const u8) bool {
    const gs = &c.gs;
    switch (tinyText(f, gs, c.t.tm, s, true)) {
        .ok => |t| {
            if (t.ink > 0 and !(gs.fill.cs.* == .sep and gs.fill.cs.sep.none)) {
                splat(c, t.px, t.py, t.area, gs.fill.cs.toRGB(gs.fill.c[0..]), gs.ca);
            }
            c.t.tm = Matrix.translate(t.x, 0).mul(c.t.tm);
            return true;
        },
        else => return false,
    }
}

/// Lo que calcula showTiny, sin tocar nada fuera de la fuente.
pub const TinyText = struct {
    ink: f64,
    px: f64 = 0,
    py: f64 = 0,
    area: f64 = 0,
    x: f64,
};
/// .no: no aplica; .main: haría falta preparar la fuente (solo con `may_init`, en el hilo principal).
pub const Tiny = union(enum) { no, main, ok: TinyText };

pub fn tinyText(f: *Font, gs: *const interp.GState, tm: Matrix, s: []const u8, may_init: bool) Tiny {
    if (f.vertical or f.kind == .type3 or gs.tr != 0 or gs.fill.cs.* == .pattern) return .no;
    const tmc = tm.mul(gs.ctm);
    const trm0 = (Matrix{ .a = gs.fsize * gs.th, .d = gs.fsize, .f = gs.rise }).mul(tmc);
    const em = @sqrt(@abs(trm0.det()));
    if (!(em < 0.5)) return .no;
    var x: f64 = 0;
    var ink: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    const kx = 0.001 * gs.fsize * gs.th;
    const ky = 0.001 * gs.fsize;
    var i: usize = 0;
    if (f.kind == .simple) {
        const tab = f.tiny orelse blk: {
            if (!may_init) return .main;
            const t = f.gpa.create([256][4]f64) catch break :blk null;
            for (0..256) |k| {
                const code: u32 = @intCast(k);
                const w = f.width(code, code);
                // el ancho ya dividido entre 1000 (la misma cuenta que abajo, hecha una vez)
                t[k] = .{ w / 1000, 0, 0, 0 };
                if (f.glyph(f.gidOf(code, code))) |g| {
                    ensureMeasured(g);
                    if (g.ink > 0) t[k] = .{ w / 1000, g.ink, g.cx, g.cy };
                }
            }
            f.tiny = t;
            break :blk t;
        };
        if (tab) |t| {
            for (s) |ch| {
                const e = t[ch];
                if (e[1] > 0) {
                    ink += e[1];
                    sx += e[1] * (x + e[2] * kx);
                    sy += e[1] * (e[3] * ky + gs.rise);
                }
                x += (e[0] * gs.fsize + gs.tc + (if (ch == 32) gs.tw else 0)) * gs.th;
            }
            i = s.len;
        }
    }
    if (i < s.len and !may_init) return .main;
    while (i < s.len) {
        const cl = f.nextCode(s, i);
        const code = cl[0];
        i += cl[1];
        const cid = if (f.kind == .type0) f.cidOf(code, cl[1]) else code;
        const w = f.width(code, cid);
        if (f.glyph(f.gidOf(code, cid))) |g| {
            ensureMeasured(g);
            if (g.ink > 0) {
                ink += g.ink;
                sx += g.ink * (x + g.cx * kx);
                sy += g.ink * (g.cy * ky + gs.rise);
            }
        }
        const single_space = cl[1] == 1 and code == 32;
        x += (w / 1000 * gs.fsize + gs.tc + (if (single_space) gs.tw else 0)) * gs.th;
    }
    const v = tmc.applyVec(x, 0);
    if (!(@sqrt(v[0] * v[0] + v[1] * v[1]) <= 1.0)) return .no;
    var res = TinyText{ .ink = ink, .x = x };
    if (ink > 0) {
        const p = tmc.apply(sx / ink, sy / ink);
        res.px = p[0];
        res.py = p[1];
        res.area = ink * @abs(trm0.det()) * 1e-6;
    }
    return .{ .ok = res };
}

/// Prepara (hilo principal) lo que tinyText necesita de la fuente sin `may_init`.
pub fn prepTiny(f: *Font) bool {
    if (f.kind != .simple) return false;
    if (f.tiny == null) {
        const t = f.gpa.create([256][4]f64) catch return false;
        for (0..256) |k| {
            const code: u32 = @intCast(k);
            const w = f.width(code, code);
            t[k] = .{ w / 1000, 0, 0, 0 };
            if (f.glyph(f.gidOf(code, code))) |g| {
                ensureMeasured(g);
                if (g.ink > 0) t[k] = .{ w / 1000, g.ink, g.cx, g.cy };
            }
        }
        f.tiny = t;
    }
    return true;
}

/// Añade el contorno del glifo al recorte del objeto de texto (modos 4 a 7), que ET aplica.
/// Cada glifo entra con área positiva: así la regla nonzero da la unión aunque se solapen
/// glifos de sentidos contrarios (fuentes distintas, matrices con reflejo).
fn clipGlyph(c: *interp.Ctx, f: *Font, gid: u32, trm: Matrix) !void {
    const g = f.glyph(gid) orelse return;
    if (g.path.isEmpty()) return;
    const m = (Matrix{ .a = 0.001, .d = 0.001 }).mul(trm);
    if (!m.isFinite()) return;
    const gpa = c.r.gpa;
    if (c.text_clip == null) c.text_clip = .{};
    const e = &c.text_clip.?;
    if (e.lines.items.len >= 2_000_000) return;
    // fuera del lienzo no recorta nada, pero cuenta como glifo con contorno
    if (geom.IRect.fromRect(m.transformRect(g.path.bounds())).outset(1).intersect(c.dst.r).isEmpty()) return;
    const n0 = e.lines.items.len;
    try raster.flattenPathTol(gpa, &g.path, m, e, 0.03);
    const added = e.lines.items[n0..];
    var area: f64 = 0;
    if (added.len > 0) {
        // (respecto a un punto cercano, para no perder precisión)
        const ox: f64 = added[0].x0;
        for (added) |l| area += (@as(f64, l.x0) - ox + @as(f64, l.x1) - ox) * (@as(f64, l.y1) - @as(f64, l.y0));
    }
    if (area < 0) for (added) |*l| {
        std.mem.swap(f32, &l.x0, &l.x1);
        std.mem.swap(f32, &l.y0, &l.y1);
    };
}

pub fn drawGlyph(c: *interp.Ctx, f: *Font, gid: u32, trm: Matrix) anyerror!void {
    return drawGlyphRgb(c, f, gid, trm, null, null);
}

fn drawGlyphRgb(c: *interp.Ctx, f: *Font, gid: u32, trm: Matrix, fill_rgb_opt: ?[3]f32, stroke_rgb_opt: ?[3]f32) anyerror!void {
    const g = f.glyph(gid) orelse return;
    if (g.path.isEmpty()) return;
    const m = (Matrix{ .a = 0.001, .d = 0.001 }).mul(trm);
    const det = @abs(m.det());
    if (!(det > 0) or !std.math.isFinite(det)) return;
    const em = @sqrt(@abs(trm.det()));
    // glifo diminuto: se reparte su tinta
    const fill_none = c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none;
    const stroke_none = c.gs.stroke.cs.* == .sep and c.gs.stroke.cs.sep.none;
    const fill_mode = (c.gs.tr == 0 or c.gs.tr == 2 or c.gs.tr == 4 or c.gs.tr == 6) and !fill_none;
    const stroke_mode = (c.gs.tr == 1 or c.gs.tr == 2 or c.gs.tr == 5 or c.gs.tr == 6) and !stroke_none;
    if (!fill_mode and !stroke_mode) return;
    const max_axis = @max(std.math.hypot(trm.a, trm.b), std.math.hypot(trm.c, trm.d));
    const splat_ok = em < 1.25 and max_axis < 1.25 and
        (em < 0.75 or (c.gs.blend == .normal and c.ko == null and c.gs.ca >= 1.0 and !c.hasSmask()));
    if (splat_ok and fill_mode and !stroke_mode and c.gs.fill.cs.* != .pattern) {
        ensureMeasured(g);
        const p = m.apply(g.cx, g.cy);
        const area = g.ink * det;
        splat(c, p[0], p[1], area, fill_rgb_opt orelse c.gs.fill.cs.toRGB(c.gs.fill.c[0..]), c.gs.ca);
        return;
    }
    // relleno y trazo con transparencia: un solo objeto
    if (fill_mode and stroke_mode and knockout.oneObject(c)) return knockout.glyph(c, f, gid, &g.path, m, trm);
    if (c.r.splatPending()) c.flushSplats();
    const r = c.r;
    if (r.inNestedFanout()) {
        if (r.nested_px_budget == 0) return;
        const est_px: usize = @intFromFloat(@min(@as(f64, 1e9), @max(1.0, em * em)));
        r.nested_px_budget -|= est_px;
    }
    if (fill_mode) {
        const can_cache = em <= 224.0 and c.gs.fill.cs.* != .pattern and r.ss == 1 and !r.avg_all and
            !c.center_mode and r.rec == null and r.defer_dst != c.dst and !c.dst.dither and
            c.dst.fdata == null and c.gs.cvx == null;
        if (can_cache and try drawGlyphCached(c, f, gid, g, m, trm, fill_rgb_opt orelse c.gs.fill.cs.toRGB(c.gs.fill.c[0..]))) {
            // ya compuesto desde la caché de glifos rasterizados
        } else {
            // Tomar prestado el búfer de aristas en local para ser seguro frente a reentrancia
            // (p. ej. texto relleno con un patrón o /SMask que contiene texto).
            var edges = r.glyph_cache.edges;
            r.glyph_cache.edges = .{};
            defer {
                if (r.glyph_cache.edges.lines.capacity == 0) {
                    r.glyph_cache.edges = edges;
                } else {
                    edges.deinit(r.gpa);
                }
            }
            edges.reset();
            try raster.flattenPathTol(r.gpa, &g.path, m, &edges, 0.03);
            try c.fillEdges(&edges, .nonzero, &c.gs.fill, c.gs.ca);
        }
    }
    if (stroke_mode) {
        const can_cache_s = em <= 224.0 and c.gs.dash.len == 0 and c.gs.stroke.cs.* != .pattern and r.ss == 1 and !r.avg_all and
            !c.center_mode and r.rec == null and r.defer_dst != c.dst and !c.dst.dither and
            c.dst.fdata == null and c.gs.cvx == null;
        if (can_cache_s and try drawGlyphStrokeCached(c, f, gid, g, m, trm, stroke_rgb_opt orelse c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]))) {
            // ya compuesto desde la caché de glifos trazados
        } else {
            var e = raster.Edges{};
            defer e.deinit(r.gpa);
            const pad_px = @max(2.0, c.gs.lw * c.gs.ctm.maxScale() * @max(1.0, c.gs.miter));
            if (std.math.isFinite(pad_px) and pad_px < 1e7) {
                const gb = geom.IRect.fromRect(m.transformRect(g.path.bounds())).outset(@intFromFloat(@ceil(pad_px)));
                if (gb.intersect(c.gs.clip_box.intersect(c.dst.r)).isEmpty()) return;
            }
            // el grosor de línea está en espacio de usuario: contorno en espacio de usuario
            const to_user = (Matrix{ .a = 0.001, .d = 0.001 }).mul((Matrix{ .a = c.gs.fsize * c.gs.th, .d = c.gs.fsize, .f = c.gs.rise }).mul(c.t.tm));
            var up = Path{};
            defer up.deinit(r.gpa);
            try transformPath(r.gpa, &g.path, to_user, &up);
            const style = raster.StrokeStyle{ .width = c.strokeWidth(), .cap = c.gs.cap, .join = c.gs.join, .miter_limit = c.gs.miter, .dash = c.gs.dash, .dash_phase = c.gs.dash_phase, .flat_tol = 0.03 };
            const ink = try raster.strokePath(r.gpa, &up, c.gs.ctm, style, &e);
            try c.fillEdges(&e, .nonzero, &c.gs.stroke, c.gs.CA * ink);
        }
    }
}

fn glyphCacheKey(font_ptr: usize, gid: u32, mat2x2: [4]f64, e_x: f64, e_y: f64, stroke: u32, t3: bool, big_canvas: bool) ?struct { key: GlyphCache.Key, ix: i32, iy: i32, sx: f64, sy: f64 } {
    const a_f = @round(mat2x2[0] * 64.0);
    const b_f = @round(mat2x2[1] * 64.0);
    const c_f = @round(mat2x2[2] * 64.0);
    const d_f = @round(mat2x2[3] * 64.0);
    if (!std.math.isFinite(a_f) or !std.math.isFinite(b_f) or !std.math.isFinite(c_f) or !std.math.isFinite(d_f)) return null;
    if (@abs(a_f) > 1e8 or @abs(b_f) > 1e8 or @abs(c_f) > 1e8 or @abs(d_f) > 1e8) return null;
    // Fases subpíxel adaptativas solo en lienzos muy ampliados (> 2400 px, p. ej. 4000 px):
    // - em >= 28 px en zoom: 2×2, em >= 14 px: 4×4, resto: 8×8
    // - lienzos normales y alta resolución (<= 2400 px): 8×8 (precisión subpíxel completa)
    const em = @sqrt(@abs(mat2x2[0] * mat2x2[3] - mat2x2[1] * mat2x2[2]));
    const nx: i64 = if (big_canvas and em >= 28.0) 2 else if (big_canvas and em >= 14.0) 4 else 8;
    const ny: i64 = if (big_canvas and em >= 28.0) 2 else if (big_canvas and em >= 14.0) 4 else 8;
    const nxf: f64 = @floatFromInt(nx);
    const nyf: f64 = @floatFromInt(ny);
    const rx = @floor(e_x * nxf + 0.5);
    const ry = @floor(e_y * nyf + 0.5);
    if (!std.math.isFinite(rx) or !std.math.isFinite(ry) or @abs(rx) > 1e9 or @abs(ry) > 1e9) return null;
    const ixi: i64 = @intFromFloat(rx);
    const iyi: i64 = @intFromFloat(ry);
    const ix: i32 = @intCast(@divFloor(ixi, nx));
    const iy: i32 = @intCast(@divFloor(iyi, ny));
    const qx: u8 = @intCast(@mod(ixi, nx));
    const qy: u8 = @intCast(@mod(iyi, ny));
    // Normalizar a rejilla común (qx en 1/8, qy en 1/8) para que el bitfield no colisione
    const qx8: u8 = if (nx == 1) 0 else if (nx == 2) qx * 4 else if (nx == 4) qx * 2 else qx;
    const qy8: u8 = if (ny == 1) 0 else if (ny == 2) qy * 4 else if (ny == 4) qy * 2 else qy;
    return .{
        .key = .{
            .font = font_ptr,
            .gid = gid,
            .a = @intFromFloat(a_f),
            .b = @intFromFloat(b_f),
            .c = @intFromFloat(c_f),
            .d = @intFromFloat(d_f),
            .stroke = stroke,
            .qxy = (qy8 << 3) | qx8,
            .t3 = t3,
        },
        .ix = ix,
        .iy = iy,
        .sx = @as(f64, @floatFromInt(qx)) / nxf,
        .sy = @as(f64, @floatFromInt(qy)) / nyf,
    };
}

fn drawGlyphStrokeCached(c: *interp.Ctx, f: *const Font, gid: u32, g: *const GlyphInfo, m: Matrix, trm: Matrix, rgb: [3]f32) !bool {
    // Clave de estilo: grosor en espacio de dispositivo (o usuario si ctm es uniforme)
    const lw_dev = c.gs.lw * c.gs.ctm.maxScale();
    if (!std.math.isFinite(lw_dev) or lw_dev <= 0 or lw_dev > 64.0) return false;
    // Solo cuando el grosor efectivo no se atenúa (ink == 1) y el ctm es casi uniforme
    const sx = std.math.hypot(c.gs.ctm.a, c.gs.ctm.b);
    const sy = std.math.hypot(c.gs.ctm.c, c.gs.ctm.d);
    if (!std.math.isFinite(sx) or !std.math.isFinite(sy) or !(sx > 0 and sy > 0) or @abs(sx - sy) > 0.02 * @max(sx, sy)) return false;
    const lw_q: u32 = @intFromFloat(std.math.clamp(@round(lw_dev * 64.0), 1.0, 65535.0));
    const mit = if (std.math.isFinite(c.gs.miter)) c.gs.miter else 10.0;
    const mit_q: u32 = @intFromFloat(std.math.clamp(@round(mit * 4.0), 0.0, 255.0));
    const skey: u32 = (lw_q << 12) | (@as(u32, @intFromEnum(c.gs.cap)) << 10) | (@as(u32, @intFromEnum(c.gs.join)) << 8) | mit_q;
    const big_canvas = c.dst.r.w() > 2400 or c.dst.r.h() > 2400;
    const kinfo = glyphCacheKey(@intFromPtr(f), gid, .{ trm.a, trm.b, trm.c, trm.d }, m.e, m.f, skey, false, big_canvas) orelse return false;
    const r = c.r;
    const gc = &r.glyph_cache;
    const entry: GlyphCache.Entry = if (gc.map.get(kinfo.key)) |e| e else blk: {
        // Mismo cálculo de contorno en espacio de usuario trasladado exactamente a la fase (sx, sy)
        const to_user = (Matrix{ .a = 0.001, .d = 0.001 }).mul((Matrix{ .a = c.gs.fsize * c.gs.th, .d = c.gs.fsize, .f = c.gs.rise }).mul(c.t.tm));
        var up = Path{};
        defer up.deinit(r.gpa);
        try transformPath(r.gpa, &g.path, to_user, &up);
        const shift = Matrix.translate(kinfo.sx - m.e, kinfo.sy - m.f);
        const ctm_q = c.gs.ctm.mul(shift);
        const style = raster.StrokeStyle{ .width = c.gs.lw, .cap = c.gs.cap, .join = c.gs.join, .miter_limit = c.gs.miter, .dash = &.{}, .dash_phase = 0, .flat_tol = if (big_canvas) 0.2 else 0.03 };
        gc.edges.reset();
        const ink = try raster.strokePath(r.gpa, &up, ctm_q, style, &gc.edges);
        if (ink < 0.999) return false;
        const bb = gc.edges.bbox();
        if (bb.isEmpty() or gc.edges.lines.items.len == 0) {
            const empty = GlyphCache.Entry{ .ox = 0, .oy = 0, .w = 0, .h = 0, .data = &.{} };
            _ = gc.put(r.gpa, kinfo.key, empty);
            return true;
        }
        const bw = bb.w();
        const bh = bb.h();
        if (bw > GlyphCache.MAX_DIM or bh > GlyphCache.MAX_DIM or @abs(bb.x0) > 100_000_000 or @abs(bb.y0) > 100_000_000) return false;
        const data = gc.allocData(r.gpa, bw * bh) orelse return false;
        @memset(data, 0);
        var mask = canvas.Mask{ .r = bb, .data = data, .outside = 0 };
        const msink = canvas.MaskSink{ .m = &mask };
        var sfa = std.heap.stackFallback(8192, r.gpa);
        try raster.fill(sfa.get(), &gc.edges, .nonzero, .normal, bb, &msink);
        const ent = GlyphCache.Entry{
            .ox = bb.x0,
            .oy = bb.y0,
            .w = @intCast(bw),
            .h = @intCast(bh),
            .data = data,
        };
        if (gc.put(r.gpa, kinfo.key, ent) == null) return false;
        break :blk ent;
    };
    if (entry.w == 0 or entry.h == 0) return true;
    try blitGlyphAlpha(c, entry, kinfo.ix, kinfo.iy, rgb, c.gs.CA);
    return true;
}

fn drawGlyphCached(c: *interp.Ctx, f: *const Font, gid: u32, g: *const GlyphInfo, m: Matrix, trm: Matrix, rgb: [3]f32) !bool {
    const big_canvas = c.dst.r.w() > 2400 or c.dst.r.h() > 2400;
    const kinfo = glyphCacheKey(@intFromPtr(f), gid, .{ trm.a, trm.b, trm.c, trm.d }, m.e, m.f, 0, false, big_canvas) orelse return false;
    const r = c.r;
    const gc = &r.glyph_cache;
    const entry: GlyphCache.Entry = if (gc.map.get(kinfo.key)) |e| e else blk: {
        const qm = Matrix{ .a = m.a, .b = m.b, .c = m.c, .d = m.d, .e = kinfo.sx, .f = kinfo.sy };
        const flat_tol: f64 = if (big_canvas) 0.10 else 0.03;
        gc.edges.reset();
        try raster.flattenPathTol(r.gpa, &g.path, qm, &gc.edges, flat_tol);
        const bb = gc.edges.bbox();
        if (bb.isEmpty() or gc.edges.lines.items.len == 0) {
            const empty = GlyphCache.Entry{ .ox = 0, .oy = 0, .w = 0, .h = 0, .data = &.{} };
            _ = gc.put(r.gpa, kinfo.key, empty);
            return true;
        }
        const bw = bb.w();
        const bh = bb.h();
        if (bw > GlyphCache.MAX_DIM or bh > GlyphCache.MAX_DIM or @abs(bb.x0) > 100_000_000 or @abs(bb.y0) > 100_000_000) return false;
        const data = gc.allocData(r.gpa, bw * bh) orelse return false;
        @memset(data, 0);
        var mask = canvas.Mask{ .r = bb, .data = data, .outside = 0 };
        const msink = canvas.MaskSink{ .m = &mask };
        var sfa = std.heap.stackFallback(8192, r.gpa);
        try raster.fill(sfa.get(), &gc.edges, .nonzero, .normal, bb, &msink);
        const ent = GlyphCache.Entry{
            .ox = bb.x0,
            .oy = bb.y0,
            .w = @intCast(bw),
            .h = @intCast(bh),
            .data = data,
        };
        if (gc.put(r.gpa, kinfo.key, ent) == null) return false;
        break :blk ent;
    };
    if (entry.w == 0 or entry.h == 0) return true;
    try blitGlyphAlpha(c, entry, kinfo.ix, kinfo.iy, rgb, c.gs.ca);
    return true;
}

fn blitGlyphAlpha(c: *interp.Ctx, entry: GlyphCache.Entry, ix: i32, iy: i32, rgb: [3]f32, alpha: f64) !void {
    const reg = c.gs.clip_box.intersect(c.dst.r);
    if (reg.isEmpty()) return;
    const gx0 = std.math.add(i32, ix, entry.ox) catch return;
    const gy0 = std.math.add(i32, iy, entry.oy) catch return;
    const gx1 = std.math.add(i32, gx0, @as(i32, entry.w)) catch return;
    const gy1 = std.math.add(i32, gy0, @as(i32, entry.h)) catch return;
    const grect = geom.IRect{ .x0 = gx0, .y0 = gy0, .x1 = gx1, .y1 = gy1 };
    const vis = grect.intersect(reg);
    if (vis.isEmpty()) return;
    c.r.glyph_cache.pin_depth += 1;
    defer c.r.glyph_cache.pin_depth -= 1;
    c.r.canvasReady(c.dst);
    const cl_mask: ?*const canvas.Mask = if (c.gs.clip == null and c.gs.clip_pend == null) null else switch (try c.clipMaskFor(vis)) {
        .none => return,
        .full => null,
        .mask => |mk| mk,
    };
    const sm = if (!c.hasSmask()) null else c.smaskFor(vis);
    const cr = if (c.gs.clip_rect == null or c.clipRectCovers(vis)) null else c.gs.clip_rect;
    const vw = vis.w();
    const sx0: usize = @intCast(vis.x0 - gx0);
    const ew: usize = entry.w;
    if (cl_mask == null and cr == null and sm == null and c.gs.blend == .normal) {
        const sr: u32 = @intFromFloat(std.math.clamp(rgb[0] * 255.0 + 0.5, 0.0, 255.0));
        const sg: u32 = @intFromFloat(std.math.clamp(rgb[1] * 255.0 + 0.5, 0.0, 255.0));
        const sb: u32 = @intFromFloat(std.math.clamp(rgb[2] * 255.0 + 0.5, 0.0, 255.0));
        const au: u32 = @intFromFloat(std.math.clamp(alpha * 255.0 + 0.5, 0.0, 255.0));
        if (au == 0) return;
        const dx_off: usize = @intCast(vis.x0 - c.dst.r.x0);
        const dst_stride: usize = c.dst.r.w() * 4;
        if (c.dst.dirty) |drt| {
            const y0i: usize = @intCast(vis.y0 - c.dst.r.y0);
            @memset(drt[y0i .. y0i + vis.h()], 1);
        }
        const solid_px = [4]u8{ @intCast(sr), @intCast(sg), @intCast(sb), 255 };
        const solid_u32: u32 = @bitCast(solid_px);
        const V16u16 = @Vector(16, u16);
        const V16u8 = @Vector(16, u8);
        const src4: V16u16 = .{
            @intCast(sr), @intCast(sg), @intCast(sb), 255,
            @intCast(sr), @intCast(sg), @intCast(sb), 255,
            @intCast(sr), @intCast(sg), @intCast(sb), 255,
            @intCast(sr), @intCast(sg), @intCast(sb), 255,
        };
        const v255: V16u16 = @splat(255);
        const v128: V16u16 = @splat(128);
        const v8: @Vector(16, u4) = @splat(8);
        const au16: @Vector(4, u16) = @splat(@intCast(au));
        const a128_4: @Vector(4, u16) = @splat(128);
        const a8_4: @Vector(4, u4) = @splat(8);
        var y = vis.y0;
        while (y < vis.y1) : (y += 1) {
            const sy: usize = @intCast(y - gy0);
            const srow = entry.data[sy * ew + sx0 ..][0..vw];
            const drow = c.dst.data[@as(usize, @intCast(y - c.dst.r.y0)) * dst_stride + dx_off * 4 ..][0 .. vw * 4];
            if (au == 255) {
                var i: usize = 0;
                while (i + 16 <= vw) : (i += 16) {
                    const c16: V16u8 = srow[i..][0..16].*;
                    if (@reduce(.Or, c16) == 0) continue;
                    if (@reduce(.And, c16) == 255) {
                        drow[i * 4 ..][0..64].* = @bitCast(@as(@Vector(16, u32), @splat(solid_u32)));
                        continue;
                    }
                    inline for (0..4) |g| {
                        const gi = i + g * 4;
                        const c4 = srow[gi..][0..4].*;
                        const c4u: u32 = @bitCast(c4);
                        if (c4u != 0) {
                            if (c4u == 0xFFFFFFFF) {
                                drow[gi * 4 ..][0..16].* = @bitCast(@as(@Vector(4, u32), @splat(solid_u32)));
                            } else {
                                const av: V16u16 = .{
                                    c4[0], c4[0], c4[0], c4[0],
                                    c4[1], c4[1], c4[1], c4[1],
                                    c4[2], c4[2], c4[2], c4[2],
                                    c4[3], c4[3], c4[3], c4[3],
                                };
                                const inv = v255 - av;
                                const dst_b: V16u8 = drow[gi * 4 ..][0..16].*;
                                const dv: V16u16 = dst_b;
                                const t = src4 * av + dv * inv + v128;
                                const res: V16u8 = @intCast((t + (t >> v8)) >> v8);
                                drow[gi * 4 ..][0..16].* = res;
                            }
                        }
                    }
                }
                while (i + 4 <= vw) : (i += 4) {
                    const c4 = srow[i..][0..4].*;
                    const c4u: u32 = @bitCast(c4);
                    if (c4u == 0) continue;
                    if (c4u == 0xFFFFFFFF) {
                        drow[i * 4 ..][0..16].* = @bitCast(@as(@Vector(4, u32), @splat(solid_u32)));
                    } else {
                        const av: V16u16 = .{
                            c4[0], c4[0], c4[0], c4[0],
                            c4[1], c4[1], c4[1], c4[1],
                            c4[2], c4[2], c4[2], c4[2],
                            c4[3], c4[3], c4[3], c4[3],
                        };
                        const inv = v255 - av;
                        const dst_b: V16u8 = drow[i * 4 ..][0..16].*;
                        const dv: V16u16 = dst_b;
                        const t = src4 * av + dv * inv + v128;
                        const res: V16u8 = @intCast((t + (t >> v8)) >> v8);
                        drow[i * 4 ..][0..16].* = res;
                    }
                }
                while (i < vw) : (i += 1) {
                    const cov_b = srow[i];
                    if (cov_b == 0) continue;
                    const dp = drow[i * 4 ..][0..4];
                    if (cov_b == 255) {
                        dp.* = solid_px;
                    } else {
                        const a: u32 = cov_b;
                        const inv: u32 = 255 - a;
                        const r0 = sr * a + @as(u32, dp[0]) * inv + 128;
                        const g0 = sg * a + @as(u32, dp[1]) * inv + 128;
                        const b0 = sb * a + @as(u32, dp[2]) * inv + 128;
                        const a0 = 255 * a + @as(u32, dp[3]) * inv + 128;
                        dp[0] = @intCast((r0 + (r0 >> 8)) >> 8);
                        dp[1] = @intCast((g0 + (g0 >> 8)) >> 8);
                        dp[2] = @intCast((b0 + (b0 >> 8)) >> 8);
                        dp[3] = @intCast((a0 + (a0 >> 8)) >> 8);
                    }
                }
            } else {
                var i: usize = 0;
                while (i + 4 <= vw) : (i += 4) {
                    const c4 = srow[i..][0..4].*;
                    if (@as(u32, @bitCast(c4)) == 0) continue;
                    const c4v: @Vector(4, u16) = c4;
                    const ta = c4v * au16 + a128_4;
                    const a4 = (ta + (ta >> a8_4)) >> a8_4;
                    const av: V16u16 = .{
                        a4[0], a4[0], a4[0], a4[0],
                        a4[1], a4[1], a4[1], a4[1],
                        a4[2], a4[2], a4[2], a4[2],
                        a4[3], a4[3], a4[3], a4[3],
                    };
                    const inv = v255 - av;
                    const dst_b: V16u8 = drow[i * 4 ..][0..16].*;
                    const dv: V16u16 = dst_b;
                    const t = src4 * av + dv * inv + v128;
                    const res: V16u8 = @intCast((t + (t >> v8)) >> v8);
                    drow[i * 4 ..][0..16].* = res;
                }
                while (i < vw) : (i += 1) {
                    const cov_b = srow[i];
                    if (cov_b == 0) continue;
                    const t = @as(u32, cov_b) * au + 128;
                    const a: u32 = (t + (t >> 8)) >> 8;
                    if (a == 0) continue;
                    const dp = drow[i * 4 ..][0..4];
                    const inv: u32 = 255 - a;
                    const r0 = sr * a + @as(u32, dp[0]) * inv + 128;
                    const g0 = sg * a + @as(u32, dp[1]) * inv + 128;
                    const b0 = sb * a + @as(u32, dp[2]) * inv + 128;
                    const a0 = 255 * a + @as(u32, dp[3]) * inv + 128;
                    dp[0] = @intCast((r0 + (r0 >> 8)) >> 8);
                    dp[1] = @intCast((g0 + (g0 >> 8)) >> 8);
                    dp[2] = @intCast((b0 + (b0 >> 8)) >> 8);
                    dp[3] = @intCast((a0 + (a0 >> 8)) >> 8);
                }
            }
        }
        return;
    }
    const sink = canvas.FillSink{
        .dst = c.dst,
        .paint = .{ .solid = rgb },
        .alpha = @floatCast(alpha),
        .clip = cl_mask,
        .clip_rect = cr,
        .clip_rect_center = c.gs.clip_rect_center,
        .smask = sm,
        .blend = c.gs.blend,
    };
    var cov_buf: [GlyphCache.MAX_DIM]f32 = undefined;
    var y = vis.y0;
    while (y < vis.y1) : (y += 1) {
        const sy: usize = @intCast(y - gy0);
        const srow = entry.data[sy * ew + sx0 ..][0..vw];
        for (srow, 0..) |v, i| cov_buf[i] = @as(f32, @floatFromInt(v)) * (1.0 / 255.0);
        sink.span(y, vis.x0, cov_buf[0..vw]);
    }
}

fn transformPath(gpa: Allocator, src: *const Path, m: Matrix, dst: *Path) !void {
    var pi: usize = 0;
    const pts = src.pts.items;
    for (src.verbs.items) |v| {
        switch (v) {
            .move => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try dst.moveTo(gpa, p[0], p[1]);
            },
            .line => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try dst.lineTo(gpa, p[0], p[1]);
            },
            .curve => {
                const a = m.apply(pts[pi][0], pts[pi][1]);
                const b = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const e = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                try dst.curveTo(gpa, a[0], a[1], b[0], b[1], e[0], e[1]);
            },
            .close => try dst.close(gpa),
        }
    }
}

/// Reparte `area` píxeles² de tinta alrededor de (x, y) con pesos bilineales.
pub fn splat(c: *interp.Ctx, x: f64, y: f64, area: f64, rgb: [3]f32, alpha: f64) void {
    const g = splatGeom(x, y, area) orelse return;
    const x0 = g.x0;
    const y0 = g.y0;
    const ws = g.ws;
    const box = c.gs.clip_box.intersect(c.dst.r);
    c.recBad();
    const can_q = c.r.splat_dst == c.dst and !c.hasSmask() and c.gs.blend == .normal and c.r.rec == null and c.r.defer_dst != c.dst;
    if (can_q) {
        // a la cola: las mismas alfas que abajo, con el recorte ya aplicado (0 fuera de la zona)
        var aq = splatAlphas(g, area, alpha, box) orelse return;
        if (c.gs.clip != null or c.gs.clip_pend != null) {
            const cl_res = c.clipMaskFor(.{ .x0 = x0, .y0 = y0, .x1 = x0 + 2, .y1 = y0 + 2 }) catch return;
            if (cl_res == .none) return;
            if (cl_res == .mask) {
                const mk = cl_res.mask;
                inline for (0..4) |k| {
                    if (aq[k] > 0) aq[k] *= @as(f32, @floatFromInt(mk.at(x0 + @as(i32, @intCast(k & 1)), y0 + @as(i32, @intCast(k >> 1))))) * (1.0 / 255.0);
                }
            }
        }
        if (c.gs.clip_rect) |cr| {
            inline for (0..4) |k| {
                if (aq[k] > 0) aq[k] *= canvas.rectCovAt(cr, c.gs.clip_rect_center, x0 + @as(i32, @intCast(k & 1)), y0 + @as(i32, @intCast(k >> 1)));
            }
        }
        if (aq[0] == 0 and aq[1] == 0 and aq[2] == 0 and aq[3] == 0) return;
        if (c.r.queueSplat(x0, y0, aq, rgb)) return;
    }
    c.flushSplats();
    const cl_res = c.clipMaskFor(.{ .x0 = x0, .y0 = y0, .x1 = x0 + 2, .y1 = y0 + 2 }) catch return;
    if (cl_res == .none) return;
    const cl_mask: ?*const canvas.Mask = if (cl_res == .mask) cl_res.mask else null;
    for (0..4) |k| {
        const px = x0 + @as(i32, @intCast(k % 2));
        const py = y0 + @as(i32, @intCast(k / 2));
        if (px < box.x0 or px >= box.x1 or py < box.y0 or py >= box.y1) continue;
        var a: [1]f32 = .{@floatCast(@min(1.0, area * ws[k]) * alpha)};
        if (!(a[0] > 0)) continue;
        if (cl_mask) |mk| mk.apply(py, px, &a);
        if (c.gs.clip_rect) |cr| a[0] *= canvas.rectCovAt(cr, c.gs.clip_rect_center, px, py);
        if (!(a[0] > 0)) continue;
        if (c.smaskFor(.{ .x0 = px, .y0 = py, .x1 = px + 1, .y1 = py + 1 })) |sm| sm.apply(py, px, &a);
        const off: usize = @intCast((px - c.dst.r.x0) * 4);
        const drow = c.dst.row(py)[off .. off + 4];
        if (c.dst.fdata) |dfd| {
            if (!c.dst.fbad) {
                const foff = @as(usize, @intCast(py - c.dst.r.y0)) * c.dst.r.w() * 4 + off;
                const pr = [1]f32{rgb[0]};
                const pg = [1]f32{rgb[1]};
                const pb = [1]f32{rgb[2]};
                const pa = [1]f32{1.0};
                canvas.compositePremulF(drow, dfd[foff .. foff + 4], &pr, &pg, &pb, &pa, &a, c.gs.blend);
                continue;
            }
        }
        canvas.compositeSolid(drow, rgb, &a, c.gs.blend);
    }
}

pub const SplatGeom = struct { x0: i32, y0: i32, ws: [4]f64 };

/// Píxel de arriba a la izquierda y pesos bilineales de un splat; null: no pinta nada.
pub inline fn splatGeom(x: f64, y: f64, area: f64) ?SplatGeom {
    if (!(area > 0) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const fx = x - 0.5;
    const fy = y - 0.5;
    if (fx < -2 or fy < -2 or fx > 1e7 or fy > 1e7) return null;
    const x0f = @floor(fx);
    const y0f = @floor(fy);
    const tx = fx - x0f;
    const ty = fy - y0f;
    return .{
        .x0 = @intFromFloat(x0f),
        .y0 = @intFromFloat(y0f),
        .ws = .{ (1 - tx) * (1 - ty), tx * (1 - ty), (1 - tx) * ty, tx * ty },
    };
}

/// Alfas de la cola de tinta (0 fuera de `box`); null: ninguna.
pub inline fn splatAlphas(g: SplatGeom, area: f64, alpha: f64, box: geom.IRect) ?[4]f32 {
    var aq: [4]f32 = undefined;
    var any = false;
    for (0..4) |k| {
        const px = g.x0 + @as(i32, @intCast(k % 2));
        const py = g.y0 + @as(i32, @intCast(k / 2));
        aq[k] = 0;
        if (px < box.x0 or px >= box.x1 or py < box.y0 or py >= box.y1) continue;
        const v: f32 = @floatCast(@min(1.0, area * g.ws[k]) * alpha);
        if (v > 0) {
            aq[k] = v;
            any = true;
        }
    }
    return if (any) aq else null;
}

/// Contenido de un glifo Type 3. Tras d1 el glifo es solo una forma que toma el color del texto:
/// los operadores de color no cuentan (ISO 32000, 9.6.5) y aquí se quitan, una vez por glifo.
fn type3Content(f: *Font, a: Allocator, code: u32, data: []const u8) T3Info {
    if (f.t3_cache.get(code)) |s| return s;
    const info = dropColorsInfo(a, data) catch T3Info{ .content = data };
    f.t3_cache.put(f.gpa, code, info) catch {};
    return info;
}

fn type3Info(f: *Font, r: *interp.Renderer, code: u32) ?T3Info {
    if (code >= 256) return null;
    if (f.t3_cache.get(code)) |s| return s;
    const empty = T3Info{ .content = &.{} };
    const name = f.t3_names[code] orelse {
        f.t3_cache.put(f.gpa, code, empty) catch {};
        return empty;
    };
    const po = r.doc.resolve(f.t3_procs.get(name) orelse {
        f.t3_cache.put(f.gpa, code, empty) catch {};
        return empty;
    });
    const s = switch (po) {
        .stream => |st| st,
        else => {
            f.t3_cache.put(f.gpa, code, empty) catch {};
            return empty;
        },
    };
    return type3Content(f, r.arena(), code, r.getContent(s));
}

fn dropColors(a: Allocator, data: []const u8) ![]const u8 {
    return (try dropColorsInfo(a, data)).content;
}

fn dropColorsInfo(a: Allocator, data: []const u8) !T3Info {
    var lex = syn.Lexer.init(data);
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0; // hasta dónde está copiado (o quitado)
    var op_start: usize = 0; // fin del operador anterior
    var d1 = false;
    var cache_ok = true;
    var paint_ops: u32 = 0;
    var non_noop_ops: u32 = 0;
    var pure_path = true;
    var path_filled = false;
    var path_rule: raster.FillRule = .nonzero;
    var t3_path = Path{};
    var d1_box: ?Rect = null;
    var has_d = false;
    var d_wx: f64 = 0;
    var d_wy: f64 = 0;
    var nums: [6]f64 = .{ 0, 0, 0, 0, 0, 0 };
    var nnums: usize = 0;
    var pre_q: u32 = 0;
    while (true) {
        switch (lex.next()) {
            .eof => break,
            .int => |iv| {
                const fv: f64 = @floatFromInt(iv);
                if (nnums < 6) {
                    nums[nnums] = fv;
                    nnums += 1;
                } else {
                    for (0..5) |k| nums[k] = nums[k + 1];
                    nums[5] = fv;
                }
            },
            .real => |rv| {
                if (nnums < 6) {
                    nums[nnums] = rv;
                    nnums += 1;
                } else {
                    for (0..5) |k| nums[k] = nums[k + 1];
                    nums[5] = rv;
                }
            },
            .keyword => |kw| {
                const eq = std.mem.eql;
                if (!d1) {
                    if (eq(u8, kw, "d1")) {
                        d1 = true;
                        if (pre_q != 0) pure_path = false;
                        if (nnums == 6) {
                            has_d = true;
                            d_wx = nums[0];
                            d_wy = nums[1];
                            const bx0 = @min(nums[2], nums[4]);
                            const by0 = @min(nums[3], nums[5]);
                            const bx1 = @max(nums[2], nums[4]);
                            const by1 = @max(nums[3], nums[5]);
                            if (bx1 > bx0 and by1 > by0) {
                                d1_box = .{ .x0 = bx0, .y0 = by0, .x1 = bx1, .y1 = by1 };
                            }
                        }
                    } else if (eq(u8, kw, "d0")) {
                        // Detectar si el CharProc d0 usa recortes (W/W*) sin estados externos (gs/Do/sh)
                        // para sobremuestrearlo 4×4 y eliminar costuras entre recortes adyacentes.
                        var has_clip = false;
                        var safe_ss = true;
                        while (true) {
                            switch (lex.next()) {
                                .eof => break,
                                .keyword => |k2| {
                                    if (eq(u8, k2, "W") or eq(u8, k2, "W*")) {
                                        has_clip = true;
                                    } else if (eq(u8, k2, "gs") or eq(u8, k2, "Do") or eq(u8, k2, "sh") or eq(u8, k2, "BI")) {
                                        safe_ss = false;
                                        break;
                                    }
                                },
                                else => {},
                            }
                        }
                        if (nnums >= 2) {
                            return .{ .content = data, .d0_clip_ss = has_clip and safe_ss, .has_d = true, .wx = nums[nnums - 2], .wy = nums[nnums - 1] };
                        }
                        return .{ .content = data, .d0_clip_ss = has_clip and safe_ss };
                    } else if (eq(u8, kw, "q")) {
                        pre_q +|= 1;
                    } else return .{ .content = data };
                    nnums = 0;
                } else if (eq(u8, kw, "BI")) {
                    paint_ops +|= 1;
                    non_noop_ops +|= 1;
                    pure_path = false;
                    // Solo permitir caché con BI si es una imagen máscara (/IM true o /ImageMask true)
                    // y nada más que Q/espacios aparece tras el último EI (fuentes bitmap Type 3).
                    const hdr_end = @min(data.len, lex.pos + 256);
                    var im_ok = false;
                    var hl = syn.Lexer.init(data[lex.pos..hdr_end]);
                    var prev_im = false;
                    while (true) {
                        const ht = hl.next();
                        if (ht == .eof) break;
                        if (ht == .keyword and eq(u8, ht.keyword, "ID")) break;
                        if (ht == .name and (eq(u8, ht.name, "IM") or eq(u8, ht.name, "ImageMask"))) {
                            prev_im = true;
                        } else if (prev_im) {
                            if (ht == .keyword and eq(u8, ht.keyword, "true")) im_ok = true;
                            prev_im = false;
                        } else prev_im = false;
                    }
                    if (!im_ok) {
                        cache_ok = false;
                    } else if (std.mem.lastIndexOf(u8, data[lex.pos..], "EI")) |ei_rel| {
                        const tail = data[lex.pos + ei_rel + 2 ..];
                        for (tail) |ch| {
                            if (ch != 'Q' and !syn.isWs(ch)) {
                                cache_ok = false;
                                break;
                            }
                        }
                    } else cache_ok = false;
                    break; // datos binarios: lo que queda, tal cual
                } else {
                    if (eq(u8, kw, "f") or eq(u8, kw, "F") or eq(u8, kw, "f*") or eq(u8, kw, "S") or eq(u8, kw, "s") or eq(u8, kw, "B") or eq(u8, kw, "B*") or eq(u8, kw, "b") or eq(u8, kw, "b*") or eq(u8, kw, "Do") or eq(u8, kw, "sh")) {
                        paint_ops +|= 1;
                        non_noop_ops +|= 1;
                    }
                    if (eq(u8, kw, "S") or eq(u8, kw, "s") or eq(u8, kw, "B") or eq(u8, kw, "B*") or eq(u8, kw, "b") or eq(u8, kw, "b*") or eq(u8, kw, "Do") or eq(u8, kw, "sh") or eq(u8, kw, "gs") or eq(u8, kw, "Tf") or eq(u8, kw, "Tj") or eq(u8, kw, "TJ") or eq(u8, kw, "'") or eq(u8, kw, "\"") or eq(u8, kw, "Tr")) {
                        cache_ok = false;
                        non_noop_ops +|= 1;
                        pure_path = false;
                    }
                    var is_color = false;
                    for ([_][]const u8{ "g", "G", "rg", "RG", "k", "K", "cs", "CS", "sc", "SC", "scn", "SCN" }) |x| {
                        if (!eq(u8, kw, x)) continue;
                        is_color = true;
                        try out.appendSlice(a, data[done..op_start]);
                        try out.append(a, '\n');
                        done = lex.pos;
                        break;
                    }
                    if (pure_path and !is_color) {
                        if (path_filled or t3_path.verbs.items.len >= 4096) {
                            pure_path = false;
                        } else if (eq(u8, kw, "m") and nnums >= 2) {
                            t3_path.moveTo(a, nums[nnums - 2], nums[nnums - 1]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "l") and nnums >= 2 and t3_path.has_cur) {
                            t3_path.lineTo(a, nums[nnums - 2], nums[nnums - 1]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "c") and nnums >= 6 and t3_path.has_cur) {
                            t3_path.curveTo(a, nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "v") and nnums >= 4 and t3_path.has_cur) {
                            t3_path.curveTo(a, t3_path.cur[0], t3_path.cur[1], nums[nnums - 4], nums[nnums - 3], nums[nnums - 2], nums[nnums - 1]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "y") and nnums >= 4 and t3_path.has_cur) {
                            t3_path.curveTo(a, nums[nnums - 4], nums[nnums - 3], nums[nnums - 2], nums[nnums - 1], nums[nnums - 2], nums[nnums - 1]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "h")) {
                            t3_path.close(a) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "re") and nnums >= 4) {
                            t3_path.rect(a, nums[nnums - 4], nums[nnums - 3], nums[nnums - 2], nums[nnums - 1]) catch {
                                pure_path = false;
                            };
                        } else if (eq(u8, kw, "f") or eq(u8, kw, "F")) {
                            path_filled = true;
                            path_rule = .nonzero;
                        } else if (eq(u8, kw, "f*")) {
                            path_filled = true;
                            path_rule = .evenodd;
                        } else {
                            pure_path = false;
                        }
                    }
                    nnums = 0;
                }
                op_start = lex.pos;
            },
            else => {
                if (d1) pure_path = false;
            },
        }
    }
    const empty_d1 = d1 and paint_ops == 0 and non_noop_ops == 0;
    const opt_path: ?Path = if (d1 and pure_path and path_filled and paint_ops == 1 and t3_path.verbs.items.len > 0) t3_path else null;
    if (done == 0) return .{ .content = data, .is_d1 = d1, .cache_ok = d1 and cache_ok, .empty_d1 = empty_d1, .multi_paint = paint_ops > 1, .d1_box = d1_box, .has_d = has_d, .wx = d_wx, .wy = d_wy, .path = opt_path, .path_rule = path_rule };
    try out.appendSlice(a, data[done..]);
    return .{ .content = out.items, .is_d1 = d1, .cache_ok = d1 and cache_ok, .empty_d1 = empty_d1, .multi_paint = paint_ops > 1, .d1_box = d1_box, .has_d = has_d, .wx = d_wx, .wy = d_wy, .path = opt_path, .path_rule = path_rule };
}

test "cjkSystemFont: no confunde fuentes latinas con Gothic o Kai" {
    try std.testing.expect(cjkSystemFont("", "", "CenturyGothic", 0) == null);
    try std.testing.expect(cjkSystemFont("", "", "CenturyGothic-Bold", 0) == null);
    try std.testing.expect(cjkSystemFont("", "", "FranklinGothic-Medium", 0) == null);
    try std.testing.expect(cjkSystemFont("", "", "TradeGothicLTStd", 0) == null);
    try std.testing.expect(cjkSystemFont("", "", "Kairo-Regular", 0) == null);
}

test "Type 3: tras d1 no cuentan los colores" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const s = try dropColors(a, "9 0 1 2 3 4 d1\n0 0 0 RG\n1 g [] 0 d /P scn\n1 2 m f BI 1 g");
    try std.testing.expectEqualStrings("9 0 1 2 3 4 d1\n\n [] 0 d\n\n1 2 m f BI 1 g", s);
    const c = "9 0 d0 1 g f";
    try std.testing.expectEqual(c.ptr, (try dropColors(a, c)).ptr);
    const info0 = try dropColorsInfo(a, "500 120 d0 1 g f");
    try std.testing.expect(info0.has_d);
    try std.testing.expectEqual(@as(f64, 500), info0.wx);
    try std.testing.expectEqual(@as(f64, 120), info0.wy);
    const info1 = try dropColorsInfo(a, "600 50 0 0 600 700 d1 0 0 100 100 re f");
    try std.testing.expect(info1.has_d);
    try std.testing.expectEqual(@as(f64, 600), info1.wx);
    try std.testing.expectEqual(@as(f64, 50), info1.wy);
}

pub fn drawType3(c: *interp.Ctx, f: *Font, code: u32, trm: Matrix) anyerror!void {
    if (code >= 256 or c.t3_depth > 4 or c.r.depth > 48) return;
    const name = f.t3_names[code] orelse return;
    const r = c.r;
    r.depth += 1;
    defer r.depth -= 1;
    const po = r.doc.resolve(f.t3_procs.get(name) orelse return);
    const s = switch (po) {
        .stream => |s| s,
        else => return,
    };
    const info = type3Content(f, r.arena(), code, r.getContent(s));
    if (info.empty_d1) return;
    const m = f.t3_matrix.mul(trm);
    // Glifo Type 3 d1 de contorno puro (un solo relleno sin cambios de estado): rasterizar directo
    // desde el Path pre-parseado en `r.glyph_cache` sin crear Ctx/Pixmap en cada fase subpíxel.
    if (info.path) |*t3p| {
        if (c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none) return;
        if (c.t3_depth == 0 and c.gs.tr == 0 and !r.shape_only and !r.alpha_only and c.gs.fill.cs.* != .pattern and
            r.ss == 1 and !r.avg_all and !c.center_mode and r.rec == null and r.defer_dst != c.dst and
            !c.dst.dither and c.dst.fdata == null and c.gs.cvx == null)
        {
            const big_canvas = c.dst.r.w() > 2400 or c.dst.r.h() > 2400;
            if (glyphCacheKey(@intFromPtr(f), code, .{ m.a * 1000.0, m.b * 1000.0, m.c * 1000.0, m.d * 1000.0 }, m.e, m.f, 0, true, big_canvas)) |kinfo| {
                const gc = &r.glyph_cache;
                const entry_opt: ?GlyphCache.Entry = if (gc.map.get(kinfo.key)) |e| e else blk: {
                    if (r.inNestedFanout()) {
                        if (r.nested_px_budget == 0) return;
                        const em_t3 = @sqrt(@abs(m.a * m.d - m.b * m.c)) * 1000.0;
                        const est_px: usize = @intFromFloat(@min(@as(f64, 1e9), @max(1.0, em_t3 * em_t3)));
                        r.nested_px_budget -|= est_px;
                    }
                    if (r.t3_left == 0) return;
                    r.t3_left -= 1;
                    const qm = Matrix{ .a = m.a, .b = m.b, .c = m.c, .d = m.d, .e = kinfo.sx, .f = kinfo.sy };
                    const flat_tol: f64 = if (big_canvas) 0.10 else 0.03;
                    gc.edges.reset();
                    try raster.flattenPathTol(r.gpa, t3p, qm, &gc.edges, flat_tol);
                    const bb = gc.edges.bbox();
                    if (bb.isEmpty() or gc.edges.lines.items.len == 0) {
                        const empty = GlyphCache.Entry{ .ox = 0, .oy = 0, .w = 0, .h = 0, .data = &.{} };
                        _ = gc.put(r.gpa, kinfo.key, empty);
                        break :blk empty;
                    }
                    const bw = bb.w();
                    const bh = bb.h();
                    if (bw > GlyphCache.MAX_DIM or bh > GlyphCache.MAX_DIM or @abs(bb.x0) > 100_000_000 or @abs(bb.y0) > 100_000_000) break :blk null;
                    const data = gc.allocData(r.gpa, bw * bh) orelse break :blk null;
                    @memset(data, 0);
                    var mask = canvas.Mask{ .r = bb, .data = data, .outside = 0 };
                    const msink = canvas.MaskSink{ .m = &mask };
                    var sfa = std.heap.stackFallback(8192, r.gpa);
                    try raster.fill(sfa.get(), &gc.edges, info.path_rule, .normal, bb, &msink);
                    const ent = GlyphCache.Entry{
                        .ox = bb.x0,
                        .oy = bb.y0,
                        .w = @intCast(bw),
                        .h = @intCast(bh),
                        .data = data,
                    };
                    if (gc.put(r.gpa, kinfo.key, ent) == null) break :blk null;
                    break :blk ent;
                };
                if (entry_opt) |entry| {
                    if (entry.w > 0 and entry.h > 0) {
                        c.flushSplats();
                        try blitGlyphAlpha(c, entry, kinfo.ix, kinfo.iy, c.gs.fill.cs.toRGB(c.gs.fill.c[0..]), c.gs.ca);
                    }
                    return;
                }
            }
        }
    }
    // Glifo Type 3 sin color propio (d1): cachear su máscara alpha (u8) por fuente/código/escala/fase
    // para evitar re-interpretar el CharProc (y sus BI..EI) en cada aparición.
    // Si tiene múltiples pintados con transparencia/mezcla externa, no aplanar en máscara única.
    const t3_box = info.d1_box orelse f.t3_bbox;
    const t3_cache_transp_ok = !info.multi_paint or (c.gs.ca >= 1.0 and c.gs.blend == .normal and !c.hasSmask());
    if (info.cache_ok and t3_cache_transp_ok and t3_box != null and c.t3_depth == 0 and c.gs.tr == 0 and !r.shape_only and c.gs.fill.cs.* != .pattern and c.gs.stroke.cs.* != .pattern and
        r.ss == 1 and !r.avg_all and !c.center_mode and r.rec == null and r.defer_dst != c.dst and
        !c.dst.dither and c.dst.fdata == null and c.gs.cvx == null)
    {
        if (glyphCacheKey(@intFromPtr(f), code, .{ m.a * 1000.0, m.b * 1000.0, m.c * 1000.0, m.d * 1000.0 }, m.e, m.f, 0, true, c.dst.r.w() > 2400 or c.dst.r.h() > 2400)) |kinfo| {
            const gc = &r.glyph_cache;
            const entry_opt: ?GlyphCache.Entry = if (gc.map.get(kinfo.key)) |e| e else blk: {
                const qm = Matrix{ .a = m.a, .b = m.b, .c = m.c, .d = m.d, .e = kinfo.sx, .f = kinfo.sy };
                const bb = geom.IRect.fromRect(qm.transformRect(t3_box.?)).outset(2);
                if (bb.isEmpty()) break :blk GlyphCache.Entry{ .ox = 0, .oy = 0, .w = 0, .h = 0, .data = &.{} };
                const bw = bb.w();
                const bh = bb.h();
                if (bw > GlyphCache.MAX_DIM or bh > GlyphCache.MAX_DIM) break :blk null;
                if (r.t3_left == 0) break :blk null;
                r.t3_left -= 1;
                var pix = try canvas.Pixmap.init(r.gpa, bb);
                defer pix.deinit(r.gpa);
                var sub = interp.Ctx.init(r, &pix, f.t3_res orelse c.res, qm);
                defer sub.finish();
                const col_m = @import("color.zig");
                var white_c = [_]f64{0} ** col_m.MAX_COMPS;
                white_c[0] = 1;
                white_c[1] = 1;
                white_c[2] = 1;
                sub.gs = .{
                    .ctm = qm,
                    .clip_box = bb,
                    .fill = .{ .cs = &col_m.rgb_cs, .c = white_c },
                    .stroke = .{ .cs = &col_m.rgb_cs, .c = white_c },
                    .ca = 1,
                    .CA = 1,
                    .lw = c.gs.lw,
                    .cap = c.gs.cap,
                    .join = c.gs.join,
                    .miter = c.gs.miter,
                };
                sub.t3_depth = 1;
                try sub.runCached(info.content);
                sub.flushSplats();
                const data = gc.allocData(r.gpa, bw * bh) orelse break :blk null;
                for (0..bw * bh) |pi| data[pi] = pix.data[pi * 4 + 3];
                const ent = GlyphCache.Entry{
                    .ox = bb.x0,
                    .oy = bb.y0,
                    .w = @intCast(bw),
                    .h = @intCast(bh),
                    .data = data,
                };
                if (gc.put(r.gpa, kinfo.key, ent) == null) break :blk null;
                break :blk ent;
            };
            if (entry_opt) |entry| {
                if (entry.w > 0 and entry.h > 0) {
                    c.flushSplats();
                    try blitGlyphAlpha(c, entry, kinfo.ix, kinfo.iy, c.gs.fill.cs.toRGB(c.gs.fill.c[0..]), c.gs.ca);
                }
                return;
            }
        }
    }
    if (r.t3_left == 0) return;
    r.t3_left -= 1;
    // Glifo Type 3 d0 con recortes (W/W*) sin estados externos: rasterizar 4×4 puntual y promediar
    // elimina las costuras de fondo entre recortes adyacentes de distinto color (p. ej. glifos partidos).
    if (info.d0_clip_ss and f.t3_bbox != null and c.t3_depth == 0 and c.gs.ca >= 1.0 and c.gs.CA >= 1.0 and c.gs.blend == .normal and
        !c.hasSmask() and c.ko == null and c.gs.fill.cs.* != .pattern and c.gs.stroke.cs.* != .pattern and
        r.ss == 1 and !r.avg_all and !c.center_mode and !r.alpha_only and
        !r.shape_only and r.rec == null and r.defer_dst != c.dst and !c.dst.dither and c.dst.fdata == null and
        !(info.has_d and @abs(info.wx) > 0 and (f.t3_bbox.?.x1 - f.t3_bbox.?.x0) < 0.5 * @abs(info.wx)))
    {
        const S: i32 = 4;
        const ms = m.mul(Matrix.scaling(@floatFromInt(S), @floatFromInt(S)));
        const tb = m.transformRect(f.t3_bbox.?);
        const bb = if (ms.isFinite() and std.math.isFinite(tb.x0 + tb.y0 + tb.x1 + tb.y1))
            geom.IRect.fromRect(tb).outset(2).intersect(c.gs.clip_box).intersect(c.dst.r)
        else
            geom.IRect{};
        if (!bb.isEmpty() and bb.w() <= 256 and bb.h() <= 256 and bb.area() * 16 <= r.group_px_budget and
            bb.x0 >= -(1 << 24) and bb.x1 <= (1 << 24) and bb.y0 >= -(1 << 24) and bb.y1 <= (1 << 24))
        {
            const hi_r = geom.IRect{ .x0 = bb.x0 * S, .y0 = bb.y0 * S, .x1 = bb.x1 * S, .y1 = bb.y1 * S };
            r.group_px_budget -|= bb.area() * 16;
            var hi = try canvas.Pixmap.init(r.gpa, hi_r);
            defer hi.deinit(r.gpa);
            {
                var sub = interp.Ctx.init(r, &hi, f.t3_res orelse c.res, ms);
                defer sub.finish();
                sub.gs = .{
                    .ctm = ms,
                    .clip_box = hi_r,
                    .fill = c.gs.fill,
                    .stroke = c.gs.stroke,
                    .ca = 1,
                    .CA = 1,
                    .lw = c.gs.lw,
                    .cap = c.gs.cap,
                    .join = c.gs.join,
                    .miter = c.gs.miter,
                    .dash = c.gs.dash,
                    .dash_phase = c.gs.dash_phase,
                };
                sub.t3_depth = 1;
                sub.center_mode = true;
                sub.clip_center = true;
                try sub.runCached(info.content);
                try sub.onionEnd();
                sub.flushSplats();
            }
            var lo = try canvas.Pixmap.init(r.gpa, bb);
            defer lo.deinit(r.gpa);
            const bw = bb.w();
            const bh = bb.h();
            const hw = hi_r.w();
            for (0..bh) |py| {
                for (0..bw) |px| {
                    var sr: u32 = 0;
                    var sg: u32 = 0;
                    var sb: u32 = 0;
                    var sa: u32 = 0;
                    for (0..4) |sy| {
                        const row_off = ((py * 4 + sy) * hw + px * 4) * 4;
                        for (0..4) |sx| {
                            const off = row_off + sx * 4;
                            sr += hi.data[off];
                            sg += hi.data[off + 1];
                            sb += hi.data[off + 2];
                            sa += hi.data[off + 3];
                        }
                    }
                    const dst_off = (py * bw + px) * 4;
                    lo.data[dst_off] = @intCast((sr + 8) >> 4);
                    lo.data[dst_off + 1] = @intCast((sg + 8) >> 4);
                    lo.data[dst_off + 2] = @intCast((sb + 8) >> 4);
                    lo.data[dst_off + 3] = @intCast((sa + 8) >> 4);
                }
            }
            c.flushSplats();
            c.compositeTexture(&lo, Matrix{}, bb, 1.0);
            return;
        }
    }
    var sub = interp.Ctx.init(r, c.dst, f.t3_res orelse c.res, m);
    defer sub.finish();
    sub.gs = c.childState();
    sub.gs.ctm = m;
    sub.t3_depth = c.t3_depth + 1;
    try sub.runCached(info.content);
}

test "GlyphCache acota entradas vacías y CMap binario resuelve rangos" {
    const gpa = std.testing.allocator;
    var gc = GlyphCache{};
    defer gc.deinit(gpa);
    const empty = GlyphCache.Entry{ .ox = 0, .oy = 0, .w = 0, .h = 0, .data = &.{} };
    for (0..GlyphCache.MAX_ENTRIES + 32) |i| {
        const key = GlyphCache.Key{ .font = 1, .gid = @intCast(i), .a = 100, .b = 0, .c = 0, .d = 100, .qxy = 0, .t3 = false };
        _ = gc.put(gpa, key, empty);
    }
    try std.testing.expect(gc.map.count() <= GlyphCache.MAX_ENTRIES);

    const crs = [_]CodeRange{
        .{ .lo = 0x20, .hi = 0x7E, .len = 1 },
        .{ .lo = 0x8140, .hi = 0x9FFC, .len = 2 },
    };
    try std.testing.expect(Font.matchCodeRange(&crs, 1, 0x41));
    try std.testing.expect(!Font.matchCodeRange(&crs, 1, 0x10));
    try std.testing.expect(Font.matchCodeRange(&crs, 2, 0x8200));

    const cids = [_]CidRange{
        .{ .lo = 0x00, .hi = 0x10, .cid = 100, .len = 1 },
        .{ .lo = 0x20, .hi = 0x30, .cid = 200, .len = 1 },
        .{ .lo = 0x0020, .hi = 0x0030, .cid = 500, .len = 2 },
    };
    try std.testing.expectEqual(@as(?u32, 105), Font.matchCidRange(&cids, 1, 0x05));
    try std.testing.expectEqual(@as(?u32, 202), Font.matchCidRange(&cids, 1, 0x22));
    try std.testing.expectEqual(@as(?u32, 502), Font.matchCidRange(&cids, 2, 0x0022));
    try std.testing.expectEqual(@as(?u32, null), Font.matchCidRange(&cids, 1, 0x15));
}

test "CMap /UseCMap hereda WMode vertical del padre si el hijo no declara /WMode" {
    const gpa = std.testing.allocator;
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] >> endobj\n" ++
        "4 0 obj << /Type /CMap /CMapName /ChildV /UseCMap /Identity-V /Length 22 >> stream\n" ++
        "begincmap\nendcmap\nend\nendstream endobj\n" ++
        "5 0 obj << /Type /CMap /CMapName /ParentV /WMode 1 /Length 22 >> stream\n" ++
        "begincmap\nendcmap\nend\nendstream endobj\n" ++
        "6 0 obj << /Type /CMap /CMapName /ChildFromStream /UseCMap 5 0 R /Length 22 >> stream\n" ++
        "begincmap\nendcmap\nend\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const Doc = @import("../doc.zig").Doc;
    const doc = try Doc.openMemory(gpa, pdf);
    defer doc.close();
    var r = interp.Renderer.init(gpa, doc);
    defer r.deinit();

    var f1 = Font{ .gpa = gpa, .kind = .type0, .identity = false };
    const s4 = doc.resolve(.{ .ref = .{ .num = 4, .gen = 0 } }).stream;
    try f1.parseCMap(&r, s4);
    try std.testing.expect(f1.vertical);
    try std.testing.expect(f1.identity);

    var f2 = Font{ .gpa = gpa, .kind = .type0, .identity = false };
    const s6 = doc.resolve(.{ .ref = .{ .num = 6, .gen = 0 } }).stream;
    try f2.parseCMap(&r, s6);
    try std.testing.expect(f2.vertical);
}

test "CMap /UseCMap respeta longitudes frente a predefinido y conserva fallback Identity" {
    const gpa = std.testing.allocator;
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] >> endobj\n" ++
        "4 0 obj << /Type /CMap /UseCMap /UniJIS-UTF16-H /Length 55 >> stream\n" ++
        "begincmap\n1 begincidchar\n<20> 999\nendcidchar\nendcmap\n\nendstream endobj\n" ++
        "5 0 obj << /Type /CMap /UseCMap /Identity-H /Length 57 >> stream\n" ++
        "begincmap\n1 begincidchar\n<0041> 999\nendcidchar\nendcmap\n\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const Doc = @import("../doc.zig").Doc;
    const doc = try Doc.openMemory(gpa, pdf);
    defer doc.close();
    var r = interp.Renderer.init(gpa, doc);
    defer r.deinit();

    var f1 = Font{ .gpa = gpa, .kind = .type0, .identity = false };
    try f1.parseCMap(&r, doc.resolve(.{ .ref = .{ .num = 4, .gen = 0 } }).stream);
    try std.testing.expectEqual(@as(u32, 999), f1.cidOf(0x20, 1));
    // 2 bytes <0020> debe caer en UniJIS-UTF16-H (CID 1), no en la sobreescritura de 1 byte <20>
    try std.testing.expectEqual(@as(u32, 1), f1.cidOf(0x20, 2));

    var f2 = Font{ .gpa = gpa, .kind = .type0, .identity = false };
    try f2.parseCMap(&r, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).stream);
    try std.testing.expectEqual(@as(u32, 999), f2.cidOf(0x41, 2));
    try std.testing.expectEqual(@as(u32, 0x42), f2.cidOf(0x42, 2));
}

test "Type 3 d1: empty_d1, contorno puro y normalización de FontBBox invertido" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Espacio vacío d1
    const empty = try dropColorsInfo(a, "250 0 0 0 0 0 d1\n");
    try std.testing.expect(empty.empty_d1);
    try std.testing.expect(empty.path == null);

    // Contorno puro d1 con caja invertida (y1 < y0)
    const pure = try dropColorsInfo(a, "500 0 0 0 500 -700 d1\n10 10 m 400 10 l 400 -600 l h f*\n");
    try std.testing.expect(!pure.empty_d1);
    try std.testing.expect(pure.path != null);
    try std.testing.expectEqual(raster.FillRule.evenodd, pure.path_rule);
    try std.testing.expect(pure.d1_box != null);
    try std.testing.expectEqual(@as(f64, -700), pure.d1_box.?.y0);
    try std.testing.expectEqual(@as(f64, 0), pure.d1_box.?.y1);

    // CharProc con trazo (S) no se marca como contorno puro de relleno
    const stroked = try dropColorsInfo(a, "500 0 0 0 500 500 d1\n10 10 m 100 100 l S\n");
    try std.testing.expect(!stroked.empty_d1);
    try std.testing.expect(stroked.path == null);

    // Presupuesto r.t3_left se respeta también en fast-path Type 3 d1 puro (anti-DoS en cache miss)
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] /Contents 4 0 R " ++
        "/Resources << /Font << /F3 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 36 >> stream\nBT /F3 10 Tf 1 0 0 1 2 2 Tm (A) Tj ET\nendstream endobj\n" ++
        "5 0 obj << /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] " ++
        "/FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /A 6 0 R >> " ++
        "/Encoding << /Type /Encoding /Differences [65 /A] >> /FirstChar 65 /LastChar 65 /Widths [1000] >> endobj\n" ++
        "6 0 obj << /Length 36 >> stream\n1000 0 0 0 1000 1000 d1 0 0 1000 1000 re f\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const Doc = @import("../doc.zig").Doc;
    const doc = try Doc.openMemory(gpa, pdf);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = interp.Renderer.init(gpa, doc);
    defer r.deinit();
    const t3_before = r.t3_left;
    var pix = try r.renderPage(page, 16, 16);
    defer pix.deinit(gpa);
    try std.testing.expectEqual(t3_before - 1, r.t3_left);
}
