//! Fuentes vistas desde la extracción de texto: qué Unicode tiene cada código, cuánto avanza y
//! qué altura ocupa. No se cargan contornos (eso es cosa del render); solo métricas y mapas.
//!
//! Orden de preferencia para el Unicode de un código:
//!   1. /ToUnicode (bfchar, bfrange con arrays, UTF-16 con sustitutos, /UseCMap).
//!   2. Codificación (base + /Differences) pasada por nombres de glifo.
//!   3. Type0: CMaps predefinidos Uni*-UCS2/UTF16/UTF32 (el código ya es Unicode).
//!   4. TrueType incrustado: cmap inverso (gid -> Unicode) cuando no hay nada más.
const std = @import("std");
const docm = @import("../doc.zig");
const syn = @import("../syntax.zig");
const enc = @import("../render/encodings.zig");
const ttf = @import("../render/ttf.zig");
const vmetrics = @import("../render/vmetrics.zig");
const names = @import("names.zig");

const Doc = docm.Doc;
const Obj = syn.Obj;
const Dict = syn.Dict;
const Allocator = std.mem.Allocator;

pub const Kind = enum { simple, type0, type3 };

/// Trozo de code points dentro de `UniMap.store`.
pub const Uni = struct { off: u32 = 0, len: u16 = 0 };

const URange = struct { lo: u32, hi: u32, off: u32, len: u16 };
const CodeRange = struct { lo: u32, hi: u32, len: u8 };
const CidRange = struct { lo: u32, hi: u32, cid: u32 };
const WRange = struct { lo: u32, hi: u32, w: f32 };

/// Mapa código -> secuencia Unicode (lo que da un CMap /ToUnicode).
pub const UniMap = struct {
    map: std.AutoHashMapUnmanaged(u32, Uni) = .empty,
    ranges: []URange = &.{},
    store: std.ArrayList(u21) = .empty,

    pub fn get(m: *const UniMap, code: u32, out: *[8]u21) ?[]const u21 {
        if (m.map.get(code)) |u| return m.store.items[u.off..][0..u.len];
        // búsqueda binaria del último rango con lo <= code
        var lo: usize = 0;
        var hi: usize = m.ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (m.ranges[mid].lo <= code) lo = mid + 1 else hi = mid;
        }
        var k = lo;
        // los rangos pueden solaparse: mirar unos pocos hacia atrás
        var tries: usize = 0;
        while (k > 0 and tries < 4) : (tries += 1) {
            k -= 1;
            const r = m.ranges[k];
            if (code >= r.lo and code <= r.hi) {
                const src = m.store.items[r.off..][0..r.len];
                const n = @min(src.len, out.len);
                @memcpy(out[0..n], src[0..n]);
                if (n > 0) {
                    const last: u32 = @as(u32, out[n - 1]) +% (code - r.lo);
                    out[n - 1] = if (last <= 0x10FFFF) @intCast(last) else 0xFFFD;
                }
                return out[0..n];
            }
        }
        return null;
    }

    fn put(m: *UniMap, alloc: Allocator, code: u32, cps: []const u21) !void {
        const off: u32 = @intCast(m.store.items.len);
        try m.store.appendSlice(alloc, cps);
        try m.map.put(alloc, code, .{ .off = off, .len = @intCast(cps.len) });
    }

    pub fn isEmpty(m: *const UniMap) bool {
        return m.map.count() == 0 and m.ranges.len == 0;
    }
};

pub const Font = struct {
    kind: Kind,
    vertical: bool = false,
    vm: vmetrics.VMetrics = .{},
    // --- métricas en milésimas de em (Type3 ya convertidas)
    widths: [256]f32 = [_]f32{0} ** 256,
    has_w: [256]bool = [_]bool{false} ** 256,
    missing_width: f32 = 0,
    dw: f32 = 1000,
    wranges: []WRange = &.{},
    ascent: f64 = 800,
    descent: f64 = -200,
    /// Ancho medio de un espacio (para decidir huecos entre palabras).
    space_w: f64 = 250,
    // --- códigos de las compuestas
    code_ranges: []CodeRange = &.{},
    byte_scheme: ByteScheme = .two,
    cid_ranges: []CidRange = &.{},
    cid_identity: bool = true,
    cid_to_gid: ?[]const u8 = null,
    // --- Unicode
    simple_uni: [256]Uni = [_]Uni{.{}} ** 256,
    simple_store: std.ArrayList(u21) = .empty,
    to_unicode: UniMap = .{},
    has_to_unicode: bool = false,
    code_is_unicode: bool = false,
    /// CMaps CJK sin tabla: los códigos de un byte < 0x80 son ASCII.
    ascii_low: bool = false,
    gid_uni: std.AutoHashMapUnmanaged(u32, u21) = .empty,
    // --- Type3
    t3_matrix: [6]f64 = .{ 0.001, 0, 0, 0.001, 0, 0 },
    t3_procs: Dict = .{},
    t3_names: [256]?[]const u8 = [_]?[]const u8{null} ** 256,
    t3_w_done: [256]bool = [_]bool{false} ** 256,

    const ByteScheme = enum { one, two, four, utf16, ranges, sjis, euc, gbk, big5 };

    /// Siguiente código de la cadena: {código, bytes}.
    pub fn nextCode(f: *const Font, s: []const u8, i: usize) [2]u32 {
        if (f.kind != .type0) return .{ s[i], 1 };
        const b0: u32 = s[i];
        const rest = s.len - i;
        switch (f.byte_scheme) {
            .one => return .{ b0, 1 },
            .two => {
                if (rest >= 2) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .four => {
                if (rest >= 4) return .{ (b0 << 24) | (@as(u32, s[i + 1]) << 16) | (@as(u32, s[i + 2]) << 8) | s[i + 3], 4 };
                return .{ b0, 1 };
            },
            .utf16 => {
                if (rest >= 4 and b0 >= 0xD8 and b0 <= 0xDB) return .{ (b0 << 24) | (@as(u32, s[i + 1]) << 16) | (@as(u32, s[i + 2]) << 8) | s[i + 3], 4 };
                if (rest >= 2) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .sjis => {
                if (rest >= 2 and ((b0 >= 0x81 and b0 <= 0x9F) or (b0 >= 0xE0 and b0 <= 0xFC))) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .euc => {
                if (rest >= 2 and (b0 == 0x8E or (b0 >= 0xA1 and b0 <= 0xFE))) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .gbk => {
                if (rest >= 2 and b0 >= 0x81 and b0 <= 0xFE) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .big5 => {
                if (rest >= 2 and b0 >= 0xA1 and b0 <= 0xFE) return .{ (b0 << 8) | s[i + 1], 2 };
                return .{ b0, 1 };
            },
            .ranges => {
                var len: usize = 1;
                while (len <= 4 and len <= rest) : (len += 1) {
                    var v: u32 = 0;
                    for (s[i .. i + len]) |b| v = (v << 8) | b;
                    for (f.code_ranges) |cr| {
                        if (cr.len == len and v >= cr.lo and v <= cr.hi) return .{ v, @intCast(len) };
                    }
                }
                // fuera de todo rango: usar la longitud más corta que tenga algún rango
                var minl: usize = 4;
                for (f.code_ranges) |cr| minl = @min(minl, @as(usize, cr.len));
                const l = @max(1, @min(minl, rest));
                var v: u32 = 0;
                for (s[i .. i + l]) |b| v = (v << 8) | b;
                return .{ v, @intCast(l) };
            },
        }
    }

    pub fn cidOf(f: *const Font, code: u32) u32 {
        if (f.kind != .type0 or f.cid_identity) return code;
        var lo: usize = 0;
        var hi: usize = f.cid_ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (f.cid_ranges[mid].lo <= code) lo = mid + 1 else hi = mid;
        }
        var k = lo;
        var tries: usize = 0;
        while (k > 0 and tries < 4) : (tries += 1) {
            k -= 1;
            const r = f.cid_ranges[k];
            if (code >= r.lo and code <= r.hi) return r.cid + (code - r.lo);
        }
        return 0;
    }

    /// Avance en milésimas de em (espacio de texto).
    pub fn width(f: *const Font, code: u32, cid: u32) f64 {
        if (f.kind == .type0) {
            var lo: usize = 0;
            var hi: usize = f.wranges.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (f.wranges[mid].lo <= cid) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) {
                const r = f.wranges[lo - 1];
                if (cid <= r.hi) return r.w;
            }
            return f.dw;
        }
        if (code < 256 and f.has_w[code]) return f.widths[code];
        return f.missing_width;
    }

    /// Unicode del código; vacío si no se sabe nada.
    pub fn unicode(f: *const Font, code: u32, cid: u32, out: *[8]u21) []const u21 {
        if (f.kind != .type0) {
            if (code < 256) {
                const u = f.simple_uni[code];
                return f.simple_store.items[u.off..][0..u.len];
            }
            return out[0..0];
        }
        if (f.has_to_unicode) {
            if (f.to_unicode.get(code, out)) |u| return u;
        }
        if (f.code_is_unicode) {
            var cp: u32 = code;
            if (code > 0xFFFF) {
                // par de sustitutos UTF-16 empaquetado en 4 bytes
                const hs = code >> 16;
                const ls = code & 0xFFFF;
                if (hs >= 0xD800 and hs <= 0xDBFF and ls >= 0xDC00 and ls <= 0xDFFF) cp = 0x10000 + ((hs - 0xD800) << 10) + (ls - 0xDC00);
            }
            if (cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) {
                out[0] = @intCast(cp);
                return out[0..1];
            }
        }
        if (f.ascii_low and code < 0x80 and code >= 0x20) {
            out[0] = @intCast(code);
            return out[0..1];
        }
        if (f.gid_uni.count() > 0) {
            var gid = cid;
            if (f.cid_to_gid) |m| {
                gid = if (cid * 2 + 2 <= m.len) (@as(u32, m[cid * 2]) << 8) | m[cid * 2 + 1] else 0;
            }
            if (f.gid_uni.get(gid)) |u| {
                out[0] = u;
                return out[0..1];
            }
        }
        return out[0..0];
    }
};

// ---------------------------------------------------------------- carga

pub fn load(alloc: Allocator, scratch: Allocator, doc: *Doc, o: Obj) !*Font {
    const d = doc.resolve(o).getDict() orelse return error.Bad;
    const st = doc.getDictKey(d, "Subtype").getName() orelse "Type1";
    const f = try alloc.create(Font);
    f.* = .{ .kind = .simple };
    if (std.mem.eql(u8, st, "Type0")) {
        f.kind = .type0;
        try loadType0(f, alloc, scratch, doc, d);
    } else if (std.mem.eql(u8, st, "Type3")) {
        f.kind = .type3;
        try loadType3(f, alloc, scratch, doc, d);
    } else {
        try loadSimple(f, alloc, scratch, doc, d, st);
    }
    return f;
}

fn descriptorMetrics(f: *Font, doc: *Doc, fd: Dict) void {
    const a = doc.getNum(fd, "Ascent", 0);
    const de = doc.getNum(fd, "Descent", 0);
    if (a > 300 and a < 1500) f.ascent = a;
    if (de < 0 and de > -600) f.descent = de;
    // Algunas fuentes ponen Ascent incluyendo acentos altos; acotar el cuadro total a ~1.2 em.
    if (f.ascent - f.descent > 1250) f.ascent = 1250 + f.descent;
}

fn encodingNames(doc: *Doc, d: Dict, base_default: ?*const [256]?[]const u8, builtin: ?*const [256]?[]const u8) struct { names: [256]?[]const u8, explicit_base: bool } {
    var out = [_]?[]const u8{null} ** 256;
    const e = doc.getDictKey(d, "Encoding");
    var base: ?[]const u8 = e.getName();
    var diffs: ?[]const Obj = null;
    if (e.getDict()) |ed| {
        base = doc.getDictKey(ed, "BaseEncoding").getName();
        diffs = doc.getDictKey(ed, "Differences").getArray();
    }
    var explicit = false;
    if (base) |b| {
        if (enc.byName(b)) |t| {
            out = t.*;
            explicit = true;
        }
    }
    if (!explicit) {
        if (builtin) |t| out = t.* else if (base_default) |t| out = t.*;
    }
    if (diffs) |a| {
        var code: i64 = 0;
        for (a) |x| {
            const v = doc.resolve(x);
            switch (v) {
                .int => |i| code = i,
                .real => code = v.asInt() orelse 0,
                .name => |n| {
                    if (code >= 0 and code < 256) out[@intCast(code)] = n;
                    code +|= 1;
                },
                else => {},
            }
        }
    }
    return .{ .names = out, .explicit_base = explicit };
}

fn loadWidths(f: *Font, doc: *Doc, d: Dict, scale: f64) void {
    const first = doc.getInt(d, "FirstChar", 0);
    if (doc.getDictKey(d, "Widths").getArray()) |a| {
        for (a, 0..) |w, i| {
            const code = first +| @as(i64, @intCast(i));
            if (code < 0 or code > 255) continue;
            const wv = (doc.resolve(w).asNum() orelse 0) * scale;
            f.widths[@intCast(code)] = @floatCast(wv);
            f.has_w[@intCast(code)] = true;
        }
    }
    if (doc.getDictKey(d, "FontDescriptor").getDict()) |fd| f.missing_width = @floatCast(doc.getNum(fd, "MissingWidth", 0) * scale);
}

fn loadSimple(f: *Font, alloc: Allocator, scratch: Allocator, doc: *Doc, d: Dict, subtype: []const u8) !void {
    loadWidths(f, doc, d, 1);
    const fd = doc.getDictKey(d, "FontDescriptor").getDict();
    var flags: i64 = 0;
    if (fd) |x| {
        flags = doc.getInt(x, "Flags", 0);
        descriptorMetrics(f, doc, x);
    }
    const symbolic = flags & 4 != 0 and flags & 32 == 0;
    const base_font = doc.getDictKey(d, "BaseFont").getName() orelse "";
    const std14 = names.standardFont(base_font);
    // codificación incorporada de un Type1 incrustado
    var builtin_tab: [256]?[]const u8 = [_]?[]const u8{null} ** 256;
    var has_builtin = false;
    var tt: ?ttf.Font = null;
    if (fd) |x| {
        const ff = doc.getDictKey(x, "FontFile");
        if (ff == .stream) {
            if (doc.decodeStream(ff.stream, scratch, 8 << 20)) |dec| {
                const l1: usize = @intCast(std.math.clamp(doc.getInt(ff.stream.dict, "Length1", @intCast(dec.data.len)), 0, @as(i64, @intCast(dec.data.len))));
                has_builtin = names.type1Encoding(alloc, dec.data[0..l1], &builtin_tab);
            } else |_| {}
        }
        const ff2 = doc.getDictKey(x, "FontFile2");
        if (ff2 == .stream) {
            if (doc.decodeStream(ff2.stream, scratch, 32 << 20)) |dec| {
                tt = ttf.Font.parse(dec.data) catch null;
            } else |_| {}
        }
    }
    const is_tt = std.mem.eql(u8, subtype, "TrueType");
    const default_tab: ?*const [256]?[]const u8 = if (symbolic) null else &enc.standard;
    const en = encodingNames(doc, d, default_tab, if (has_builtin) &builtin_tab else null);
    const tu = doc.getDictKey(d, "ToUnicode");
    var umap: UniMap = .{};
    if (tu == .stream) {
        parseToUnicode(&umap, alloc, scratch, doc, tu.stream, 0) catch {};
        f.has_to_unicode = !umap.isEmpty();
    }
    var buf: [8]u21 = undefined;
    for (0..256) |code| {
        const c32: u32 = @intCast(code);
        var cps: []const u21 = &.{};
        if (f.has_to_unicode) {
            if (umap.get(c32, &buf)) |u| cps = u;
        }
        var one: [4]u21 = undefined;
        if (cps.len == 0) {
            var nm = en.names[code];
            if (nm == null and !en.explicit_base and !symbolic) nm = enc.winansi[code];
            if (nm) |n| cps = names.glyphUnicode(n, &one);
        }
        if (cps.len == 0 and tt != null and is_tt) {
            // TrueType simbólico: código -> gid por (3,0)/(1,0) y gid -> Unicode por el cmap
            // Unicode de la propia fuente si lo tiene (raro, pero barato)
            cps = &.{};
        }
        if (cps.len == 0 and (symbolic or en.names[code] == null) and code >= 32 and code != 127) {
            // sin nada mejor: el propio código (lo que hacen otros lectores)
            if (code < 128 or !symbolic) {
                one[0] = @intCast(if (code >= 0xF000) code - 0xF000 else code);
                cps = one[0..1];
            }
        }
        // anchos que faltan: métricas estándar
        if (!f.has_w[code]) {
            if (std14) |sf| {
                const nm = en.names[code] orelse enc.standard[code];
                if (nm) |n| {
                    f.widths[code] = @floatCast(names.std14Width(sf, n));
                    f.has_w[code] = true;
                }
            } else if (tt) |*t| {
                if (!symbolic) {
                    const u = if (cps.len > 0) cps[0] else 0;
                    const gid = if (u != 0) t.glyphForUnicode(u) else 0;
                    if (gid != 0) {
                        f.widths[code] = @floatCast(t.advance(gid));
                        f.has_w[code] = true;
                    }
                }
            }
        }
        const off: u32 = @intCast(f.simple_store.items.len);
        try f.simple_store.appendSlice(alloc, cps);
        f.simple_uni[code] = .{ .off = off, .len = @intCast(cps.len) };
    }
    if (f.missing_width == 0 and std14 == null) {
        // sin /Widths ni métricas: un ancho medio razonable
        var any = false;
        for (f.has_w) |h| any = any or h;
        if (!any) f.missing_width = 500;
    }
    f.space_w = if (f.has_w[32] and f.widths[32] > 50) f.widths[32] else averageWidth(f) * 0.45;
}

fn averageWidth(f: *const Font) f64 {
    var s: f64 = 0;
    var n: f64 = 0;
    for (0..256) |i| {
        if (f.has_w[i] and f.widths[i] > 0) {
            s += f.widths[i];
            n += 1;
        }
    }
    return if (n > 0) s / n else 500;
}

fn loadType3(f: *Font, alloc: Allocator, scratch: Allocator, doc: *Doc, d: Dict) !void {
    var m: [6]f64 = .{ 0.001, 0, 0, 0.001, 0, 0 };
    if (doc.getDictKey(d, "FontMatrix").getArray()) |a| {
        if (a.len == 6) for (a, 0..) |x, i| {
            m[i] = doc.resolve(x).asNum() orelse m[i];
        };
    }
    f.t3_matrix = m;
    loadWidths(f, doc, d, m[0] * 1000);
    f.t3_procs = doc.getDictKey(d, "CharProcs").getDict() orelse .{};
    const en = encodingNames(doc, d, null, null);
    f.t3_names = en.names;
    // altura: FontBBox pasado por la matriz
    if (doc.getDictKey(d, "FontBBox").getArray()) |bb| {
        if (bb.len == 4) {
            const y0 = (doc.resolve(bb[1]).asNum() orelse 0) * m[3] * 1000;
            const y1 = (doc.resolve(bb[3]).asNum() orelse 0) * m[3] * 1000;
            const lo = @min(y0, y1);
            const hi = @max(y0, y1);
            if (hi - lo > 100 and hi - lo < 3000) {
                f.ascent = hi;
                f.descent = lo;
            }
        }
    }
    const tu = doc.getDictKey(d, "ToUnicode");
    var umap: UniMap = .{};
    if (tu == .stream) {
        parseToUnicode(&umap, alloc, scratch, doc, tu.stream, 0) catch {};
    }
    var buf: [8]u21 = undefined;
    for (0..256) |code| {
        var cps: []const u21 = &.{};
        if (!umap.isEmpty()) {
            if (umap.get(@intCast(code), &buf)) |u| cps = u;
        }
        var one: [4]u21 = undefined;
        if (cps.len == 0) {
            if (en.names[code]) |n| cps = names.glyphUnicode(n, &one);
        }
        if (cps.len == 0 and en.names[code] != null and code >= 32 and code < 127) {
            one[0] = @intCast(code);
            cps = one[0..1];
        }
        const off: u32 = @intCast(f.simple_store.items.len);
        try f.simple_store.appendSlice(alloc, cps);
        f.simple_uni[code] = .{ .off = off, .len = @intCast(cps.len) };
    }
    f.space_w = if (f.has_w[32] and f.widths[32] > 50) f.widths[32] else averageWidth(f) * 0.45;
}

/// Type3 sin /Widths para un código: el ancho sale de d0/d1 del procedimiento del glifo.
pub fn type3Width(f: *Font, doc: *Doc, scratch: Allocator, code: u32) void {
    if (code >= 256 or f.t3_w_done[code]) return;
    f.t3_w_done[code] = true;
    if (f.has_w[code]) return;
    const nm = f.t3_names[code] orelse return;
    const po = doc.resolve(f.t3_procs.get(nm) orelse return);
    if (po != .stream) return;
    const data = doc.decodeStreamRaw(po.stream, scratch, 1 << 20) catch return;
    var lex = syn.Lexer.init(data);
    var nums: [6]f64 = undefined;
    var n: usize = 0;
    var steps: usize = 0;
    while (steps < 16) : (steps += 1) {
        const t = lex.next();
        switch (t) {
            .int => |i| if (n < 6) {
                nums[n] = @floatFromInt(i);
                n += 1;
            },
            .real => |r| if (n < 6) {
                nums[n] = r;
                n += 1;
            },
            .keyword => |kw| {
                if ((std.mem.eql(u8, kw, "d0") or std.mem.eql(u8, kw, "d1")) and n >= 2) {
                    f.widths[code] = @floatCast(nums[0] * f.t3_matrix[0] * 1000);
                    f.has_w[code] = true;
                }
                return;
            },
            else => return,
        }
    }
}

fn loadType0(f: *Font, alloc: Allocator, scratch: Allocator, doc: *Doc, d: Dict) !void {
    const e = doc.getDictKey(d, "Encoding");
    if (e.getName()) |n| {
        predefinedCMap(f, n);
    } else if (e == .stream) {
        try parseEncodingCMap(f, alloc, scratch, doc, e.stream, 0);
        if (doc.getInt(e.stream.dict, "WMode", 0) == 1) f.vertical = true;
    }
    const desc = doc.getDictKey(d, "DescendantFonts").getArray();
    var cd: ?Dict = null;
    if (desc) |a| {
        if (a.len > 0) cd = doc.resolve(a[0]).getDict();
    }
    if (cd) |c| {
        f.dw = @floatCast(doc.getNum(c, "DW", 1000));
        if (f.vertical) f.vm = vmetrics.VMetrics.load(alloc, doc, c);
        if (doc.getDictKey(c, "W").getArray()) |w| try parseW(f, alloc, doc, w);
        if (doc.getDictKey(c, "FontDescriptor").getDict()) |fd| descriptorMetrics(f, doc, fd);
    }
    const tu = doc.getDictKey(d, "ToUnicode");
    if (tu == .stream) {
        parseToUnicode(&f.to_unicode, alloc, scratch, doc, tu.stream, 0) catch {};
        f.has_to_unicode = !f.to_unicode.isEmpty();
    } else if (tu.getName()) |n| {
        // /ToUnicode /Identity-H (incorrecto pero visto): el código es Unicode
        if (std.mem.startsWith(u8, n, "Identity")) f.code_is_unicode = true;
    }
    // Sin ToUnicode y con TrueType incrustado: cmap inverso.
    if (!f.has_to_unicode and !f.code_is_unicode) {
        if (cd) |c| {
            if (doc.getDictKey(c, "CIDToGIDMap") == .stream) {
                f.cid_to_gid = doc.decodeStreamRaw(doc.getDictKey(c, "CIDToGIDMap").stream, alloc, 1 << 20) catch null;
            }
            if (doc.getDictKey(c, "FontDescriptor").getDict()) |fd| {
                const ff2 = doc.getDictKey(fd, "FontFile2");
                if (ff2 == .stream) {
                    if (doc.decodeStream(ff2.stream, scratch, 32 << 20)) |dec| {
                        if (ttf.Font.parse(dec.data)) |t| reverseCmap(f, alloc, &t) else |_| {}
                    } else |_| {}
                }
            }
        }
    }
    f.space_w = @as(f64, f.dw) * 0.3;
}

fn reverseCmap(f: *Font, alloc: Allocator, t: *const ttf.Font) void {
    if (t.cmap_31 == null and t.cmap_310 == null) return;
    var u: u32 = 0x20;
    while (u < 0x10000) : (u += 1) {
        if (u >= 0xD800 and u < 0xE000) continue;
        const g = t.lookup(t.cmap_31, u);
        if (g == 0) continue;
        const gop = f.gid_uni.getOrPut(alloc, g) catch return;
        if (!gop.found_existing) gop.value_ptr.* = @intCast(u);
    }
}

fn parseW(f: *Font, alloc: Allocator, doc: *Doc, w: []const Obj) !void {
    var list: std.ArrayList(WRange) = .empty;
    var i: usize = 0;
    while (i < w.len) {
        const c0 = doc.resolve(w[i]).asInt() orelse break;
        if (i + 1 >= w.len or c0 < 0) break;
        const nx = doc.resolve(w[i + 1]);
        if (nx.getArray()) |ws| {
            for (ws, 0..) |x, k| {
                const c: u32 = @intCast(@min(c0 +| @as(i64, @intCast(k)), std.math.maxInt(u32)));
                try list.append(alloc, .{ .lo = c, .hi = c, .w = @floatCast(doc.resolve(x).asNum() orelse f.dw) });
            }
            i += 2;
        } else {
            if (i + 2 >= w.len) break;
            const c1 = nx.asInt() orelse break;
            const wv = doc.resolve(w[i + 2]).asNum() orelse f.dw;
            if (c1 >= c0) try list.append(alloc, .{ .lo = @intCast(@min(c0, std.math.maxInt(u32))), .hi = @intCast(@min(c1, std.math.maxInt(u32))), .w = @floatCast(wv) });
            i += 3;
        }
    }
    std.mem.sort(WRange, list.items, {}, struct {
        fn lt(_: void, a: WRange, b: WRange) bool {
            return a.lo < b.lo;
        }
    }.lt);
    f.wranges = list.items;
}

/// CMaps predefinidos: esquema de bytes y si el código ya es Unicode.
fn predefinedCMap(f: *Font, n: []const u8) void {
    f.vertical = vmetrics.verticalName(n);
    f.cid_identity = true;
    if (std.mem.startsWith(u8, n, "Identity")) {
        f.byte_scheme = .two;
        return;
    }
    if (std.mem.indexOf(u8, n, "UCS2") != null) {
        f.byte_scheme = .two;
        f.code_is_unicode = true;
    } else if (std.mem.indexOf(u8, n, "UTF16") != null) {
        f.byte_scheme = .utf16;
        f.code_is_unicode = true;
    } else if (std.mem.indexOf(u8, n, "UTF32") != null) {
        f.byte_scheme = .four;
        f.code_is_unicode = true;
    } else if (std.mem.indexOf(u8, n, "RKSJ") != null) {
        f.byte_scheme = .sjis;
        f.ascii_low = true;
    } else if (std.mem.indexOf(u8, n, "EUC") != null) {
        f.byte_scheme = .euc;
        f.ascii_low = true;
    } else if (std.mem.indexOf(u8, n, "GBK") != null or std.mem.indexOf(u8, n, "GB-") != null or std.mem.indexOf(u8, n, "UHC") != null) {
        f.byte_scheme = .gbk;
        f.ascii_low = true;
    } else if (std.mem.indexOf(u8, n, "B5") != null or std.mem.indexOf(u8, n, "ETen") != null or std.mem.indexOf(u8, n, "HKscs") != null) {
        f.byte_scheme = .big5;
        f.ascii_low = true;
    } else {
        f.byte_scheme = .two;
    }
    // El CID de estos CMaps no es el código, pero sin tablas no se puede saber: se usa DW.
    f.cid_identity = std.mem.startsWith(u8, n, "Identity");
}

// ---------------------------------------------------------------- CMaps incrustados

fn hexBytes(raw: []const u8, out: []u8) usize {
    return syn.decodeHex(out, raw);
}

fn bytesVal(b: []const u8) u32 {
    var v: u32 = 0;
    for (b[0..@min(b.len, 4)]) |x| v = (v << 8) | x;
    return v;
}

/// UTF-16BE -> code points (con sustitutos). Devuelve cuántos escribe.
fn utf16ToCps(b: []const u8, out: []u21) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < b.len and n < out.len) {
        const u: u32 = (@as(u32, b[i]) << 8) | b[i + 1];
        i += 2;
        if (u >= 0xD800 and u <= 0xDBFF and i + 1 < b.len) {
            const l: u32 = (@as(u32, b[i]) << 8) | b[i + 1];
            if (l >= 0xDC00 and l <= 0xDFFF) {
                i += 2;
                out[n] = @intCast(0x10000 + ((u - 0xD800) << 10) + (l - 0xDC00));
                n += 1;
                continue;
            }
        }
        out[n] = if (u >= 0xD800 and u <= 0xDFFF) 0xFFFD else @intCast(u);
        n += 1;
    }
    if (i < b.len and n < out.len and b.len == 1) {
        // un solo byte (mal formado): tomarlo tal cual
        out[n] = b[0];
        n += 1;
    }
    return n;
}

pub fn parseToUnicode(m: *UniMap, alloc: Allocator, scratch: Allocator, doc: *Doc, s: *const syn.Stream, depth: u32) !void {
    var seen: [64]*const syn.Stream = undefined;
    return parseToUnicodeChain(m, alloc, scratch, doc, s, depth, &seen, 0);
}

fn parseToUnicodeChain(m: *UniMap, alloc: Allocator, scratch: Allocator, doc: *Doc, s: *const syn.Stream, depth: u32, seen: *[64]*const syn.Stream, nseen: usize) !void {
    if (depth >= 64 or nseen >= seen.len) return;
    for (seen[0..nseen]) |prev| {
        if (prev == s or (prev.ref.num != 0 and prev.ref.num == s.ref.num)) return;
    }
    seen[nseen] = s;
    // /UseCMap como stream: primero el padre
    const use = doc.getDictKey(s.dict, "UseCMap");
    if (use == .stream) parseToUnicodeChain(m, alloc, scratch, doc, use.stream, depth + 1, seen, nseen + 1) catch {};
    const data = try doc.decodeStreamRaw(s, scratch, 16 << 20);
    var ranges: std.ArrayList(URange) = .empty;
    for (m.ranges) |r| try ranges.append(alloc, r);
    var lex = syn.Lexer.init(data);
    var mode: u8 = 0; // 1 bfchar, 2 bfrange
    var vals: [3]syn.Tok = undefined;
    var nv: usize = 0;
    var b0: [64]u8 = undefined;
    var b1: [64]u8 = undefined;
    var b2: [512]u8 = undefined;
    var cps: [128]u21 = undefined;
    while (true) {
        const t = lex.next();
        switch (t) {
            .eof => break,
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "beginbfchar")) {
                    mode = 1;
                } else if (std.mem.eql(u8, kw, "beginbfrange")) {
                    mode = 2;
                } else if (std.mem.startsWith(u8, kw, "end")) {
                    mode = 0;
                }
                nv = 0;
            },
            .array_open => {
                // bfrange con array de destinos: <lo> <hi> [<d0> <d1> ...]
                if (mode == 2 and nv == 2 and vals[0] == .hex_string and vals[1] == .hex_string) {
                    const lo = bytesVal(b0[0..hexBytes(vals[0].hex_string[0..@min(vals[0].hex_string.len, 128)], &b0)]);
                    const hi = bytesVal(b1[0..hexBytes(vals[1].hex_string[0..@min(vals[1].hex_string.len, 128)], &b1)]);
                    var code = lo;
                    while (true) {
                        const it = lex.next();
                        switch (it) {
                            .array_close, .eof => break,
                            .hex_string => |raw| {
                                const nb = hexBytes(raw[0..@min(raw.len, 1024)], &b2);
                                const nc = utf16ToCps(b2[0..nb], &cps);
                                if (code <= hi) try m.put(alloc, code, cps[0..nc]);
                                code +%= 1;
                            },
                            .name => |nm| {
                                var one: [4]u21 = undefined;
                                const u = names.glyphUnicode(nm, &one);
                                if (code <= hi and u.len > 0) try m.put(alloc, code, u);
                                code +%= 1;
                            },
                            else => {},
                        }
                    }
                }
                nv = 0;
            },
            .hex_string, .int, .name => {
                if (mode == 0) continue;
                if (nv < 3) vals[nv] = t;
                nv += 1;
                const need: usize = if (mode == 1) 2 else 3;
                if (nv == need) {
                    nv = 0;
                    if (vals[0] != .hex_string) continue;
                    const src_n = hexBytes(vals[0].hex_string[0..@min(vals[0].hex_string.len, 128)], &b0);
                    const lo = bytesVal(b0[0..src_n]);
                    if (mode == 1) {
                        switch (vals[1]) {
                            .hex_string => |raw| {
                                const nb = hexBytes(raw[0..@min(raw.len, 1024)], &b2);
                                const nc = utf16ToCps(b2[0..nb], &cps);
                                try m.put(alloc, lo, cps[0..nc]);
                            },
                            .name => |nm| {
                                var one: [4]u21 = undefined;
                                const u = names.glyphUnicode(nm, &one);
                                if (u.len > 0) try m.put(alloc, lo, u);
                            },
                            else => {},
                        }
                    } else {
                        if (vals[1] != .hex_string) continue;
                        const hi = bytesVal(b1[0..hexBytes(vals[1].hex_string[0..@min(vals[1].hex_string.len, 128)], &b1)]);
                        if (hi < lo) continue;
                        switch (vals[2]) {
                            .hex_string => |raw| {
                                const nb = hexBytes(raw[0..@min(raw.len, 1024)], &b2);
                                const nc = utf16ToCps(b2[0..nb], &cps);
                                if (nc == 0) continue;
                                const off: u32 = @intCast(m.store.items.len);
                                try m.store.appendSlice(alloc, cps[0..nc]);
                                try ranges.append(alloc, .{ .lo = lo, .hi = hi, .off = off, .len = @intCast(nc) });
                            },
                            .int => |iv| {
                                // visto en ficheros rotos: destino como entero
                                if (iv < 0 or iv > 0x10FFFF) continue;
                                const off: u32 = @intCast(m.store.items.len);
                                try m.store.append(alloc, @intCast(iv));
                                try ranges.append(alloc, .{ .lo = lo, .hi = hi, .off = off, .len = 1 });
                            },
                            else => {},
                        }
                    }
                }
            },
            else => {},
        }
    }
    std.mem.sort(URange, ranges.items, {}, struct {
        fn lt(_: void, a: URange, b: URange) bool {
            return a.lo < b.lo;
        }
    }.lt);
    m.ranges = ranges.items;
}

fn parseEncodingCMap(f: *Font, alloc: Allocator, scratch: Allocator, doc: *Doc, s: *const syn.Stream, depth: u32) !void {
    var seen: [64]*const syn.Stream = undefined;
    return parseEncodingCMapChain(f, alloc, scratch, doc, s, depth, &seen, 0);
}

fn parseEncodingCMapChain(f: *Font, alloc: Allocator, scratch: Allocator, doc: *Doc, s: *const syn.Stream, depth: u32, seen: *[64]*const syn.Stream, nseen: usize) !void {
    if (depth >= 64 or nseen >= seen.len) return;
    for (seen[0..nseen]) |prev| {
        if (prev == s or (prev.ref.num != 0 and prev.ref.num == s.ref.num)) return;
    }
    seen[nseen] = s;
    const use = doc.getDictKey(s.dict, "UseCMap");
    if (use == .stream) {
        parseEncodingCMapChain(f, alloc, scratch, doc, use.stream, depth + 1, seen, nseen + 1) catch {};
    } else if (use.getName()) |n| {
        predefinedCMap(f, n);
        if (vmetrics.verticalName(n)) f.vertical = true;
    }
    const data = doc.decodeStreamRaw(s, scratch, 16 << 20) catch return;
    if (vmetrics.explicitWMode(doc, s.dict, data)) |wm| f.vertical = wm;
    var codes: std.ArrayList(CodeRange) = .empty;
    var cids: std.ArrayList(CidRange) = .empty;
    for (f.code_ranges) |c| try codes.append(alloc, c);
    for (f.cid_ranges) |c| try cids.append(alloc, c);
    var lex = syn.Lexer.init(data);
    var mode: u8 = 0; // 1 codespace, 2 cidrange, 3 cidchar
    var vals: [3]syn.Tok = undefined;
    var nv: usize = 0;
    var bb: [16]u8 = undefined;
    var prev_name: ?[]const u8 = null;
    while (true) {
        const t = lex.next();
        switch (t) {
            .eof => break,
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "begincodespacerange")) {
                    mode = 1;
                } else if (std.mem.eql(u8, kw, "begincidrange")) {
                    mode = 2;
                } else if (std.mem.eql(u8, kw, "begincidchar")) {
                    mode = 3;
                } else if (std.mem.eql(u8, kw, "usecmap")) {
                    if (prev_name) |pn| predefinedCMap(f, pn);
                } else if (std.mem.startsWith(u8, kw, "end")) mode = 0;
                nv = 0;
            },
            .name => |n| prev_name = n,
            .hex_string, .int => {
                if (mode == 0) continue;
                vals[nv] = t;
                nv += 1;
                const need: usize = if (mode == 1 or mode == 3) 2 else 3;
                if (nv == need) {
                    nv = 0;
                    switch (mode) {
                        1 => {
                            if (vals[0] != .hex_string or vals[1] != .hex_string) continue;
                            const n0 = hexBytes(vals[0].hex_string[0..@min(vals[0].hex_string.len, 16)], &bb);
                            const a = bytesVal(bb[0..n0]);
                            const n1 = hexBytes(vals[1].hex_string[0..@min(vals[1].hex_string.len, 16)], &bb);
                            const b = bytesVal(bb[0..n1]);
                            try codes.append(alloc, .{ .lo = a, .hi = b, .len = @intCast(@max(1, @min(n0, 4))) });
                        },
                        2 => {
                            if (vals[0] != .hex_string or vals[1] != .hex_string) continue;
                            const a = bytesVal(bb[0..hexBytes(vals[0].hex_string[0..@min(vals[0].hex_string.len, 16)], &bb)]);
                            const b = bytesVal(bb[0..hexBytes(vals[1].hex_string[0..@min(vals[1].hex_string.len, 16)], &bb)]);
                            const c: u32 = if (vals[2] == .int) @intCast(@max(0, @min(vals[2].int, std.math.maxInt(u32)))) else 0;
                            try cids.append(alloc, .{ .lo = a, .hi = b, .cid = c });
                        },
                        3 => {
                            if (vals[0] != .hex_string) continue;
                            const a = bytesVal(bb[0..hexBytes(vals[0].hex_string[0..@min(vals[0].hex_string.len, 16)], &bb)]);
                            const c: u32 = if (vals[1] == .int) @intCast(@max(0, @min(vals[1].int, std.math.maxInt(u32)))) else 0;
                            try cids.append(alloc, .{ .lo = a, .hi = a, .cid = c });
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    std.mem.sort(CidRange, cids.items, {}, struct {
        fn lt(_: void, a: CidRange, b: CidRange) bool {
            return a.lo < b.lo;
        }
    }.lt);
    f.code_ranges = codes.items;
    if (codes.items.len > 0) f.byte_scheme = .ranges;
    f.cid_ranges = cids.items;
    if (cids.items.len > 0) f.cid_identity = false;
}
