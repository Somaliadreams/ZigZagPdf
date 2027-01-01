//! Métricas de escritura vertical de las fuentes compuestas: /DW2 y /W2 (ISO 32000, 9.7.4.3).
//! Todo en milésimas de em. La usan el dibujo (text.zig) y la extracción (textx).
const std = @import("std");
const syn = @import("../syntax.zig");
const Doc = @import("../doc.zig").Doc;
const Obj = syn.Obj;

/// Métricas de un glifo: avance vertical (negativo: hacia abajo) y vector de posición, del
/// origen horizontal (el del contorno) al vertical (el punto de texto).
pub const Glyph = struct { w1: f64, vx: f64, vy: f64 };

const Range = struct { lo: u32, hi: u32, g: Glyph };

pub const VMetrics = struct {
    /// /DW2: componente y del vector de posición y avance por defecto
    vy: f64 = 880,
    w1: f64 = -1000,
    /// /W2, ordenados por `lo` si `!has_overlap`, o en orden de declaración si hay rangos solapados
    ranges: []const Range = &.{},
    has_overlap: bool = false,

    /// Lee /DW2 y /W2 del diccionario `cd` de la CIDFont.
    pub fn load(alloc: std.mem.Allocator, doc: *Doc, cd: syn.Dict) VMetrics {
        var m = VMetrics{};
        if (doc.getDictKey(cd, "DW2").getArray()) |a| {
            if (a.len >= 2) {
                m.vy = num(doc, a[0]) orelse m.vy;
                m.w1 = num(doc, a[1]) orelse m.w1;
            }
        }
        if (doc.getDictKey(cd, "W2").getArray()) |a| {
            if (parseW2(alloc, doc, a)) |res| {
                m.ranges = res.ranges;
                m.has_overlap = res.has_overlap;
            } else |_| {}
        }
        return m;
    }

    /// Métricas del CID, con `w0` su ancho horizontal (vector por defecto: la mitad, y DW2).
    pub fn get(m: *const VMetrics, cid: u32, w0: f64) Glyph {
        if (m.has_overlap) {
            var i: usize = m.ranges.len;
            while (i > 0) {
                i -= 1;
                const r = m.ranges[i];
                if (cid >= r.lo and cid <= r.hi) return r.g;
            }
            return .{ .w1 = m.w1, .vx = w0 / 2, .vy = m.vy };
        }
        var a: usize = 0;
        var b = m.ranges.len;
        while (a < b) {
            const k = a + (b - a) / 2;
            if (m.ranges[k].lo <= cid) a = k + 1 else b = k;
        }
        if (a > 0 and cid <= m.ranges[a - 1].hi) return m.ranges[a - 1].g;
        return .{ .w1 = m.w1, .vx = w0 / 2, .vy = m.vy };
    }
};

fn num(doc: *Doc, o: Obj) ?f64 {
    const v = doc.resolve(o).asNum() orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

/// Un número del fichero como CID o código.
pub fn cidArg(v: i64) u32 {
    return @intCast(std.math.clamp(v, 0, std.math.maxInt(u32)));
}

fn triple(doc: *Doc, a: []const Obj) ?Glyph {
    return .{ .w1 = num(doc, a[0]) orelse return null, .vx = num(doc, a[1]) orelse return null, .vy = num(doc, a[2]) orelse return null };
}

/// `c [w1y vx vy ...]` (CIDs seguidos desde c) y `c1 c2 w1y vx vy` (todos los del rango).
fn parseW2(alloc: std.mem.Allocator, doc: *Doc, w: []const Obj) !struct { ranges: []const Range, has_overlap: bool } {
    var list: std.ArrayList(Range) = .empty;
    var i: usize = 0;
    while (i + 1 < w.len) {
        const c0 = doc.resolve(w[i]).asInt() orelse break;
        const nx = doc.resolve(w[i + 1]);
        if (nx.getArray()) |a| {
            var k: usize = 0;
            while (k + 3 <= a.len) : (k += 3) {
                const c = cidArg(c0 +| @as(i64, @intCast(k / 3)));
                if (triple(doc, a[k..][0..3])) |g| try list.append(alloc, .{ .lo = c, .hi = c, .g = g });
            }
            i += 2;
        } else {
            if (i + 5 > w.len) break;
            const c1 = nx.asInt() orelse break;
            if (c1 >= c0) {
                if (triple(doc, w[i + 2 ..][0..3])) |g| try list.append(alloc, .{ .lo = cidArg(c0), .hi = cidArg(c1), .g = g });
            }
            i += 5;
        }
    }
    const orig: []const Range = if (list.items.len > 1 and list.items.len <= 256) try alloc.dupe(Range, list.items) else &.{};
    std.mem.sort(Range, list.items, {}, struct {
        fn lt(_: void, a: Range, b: Range) bool {
            return a.lo < b.lo;
        }
    }.lt);
    var has_overlap = false;
    if (orig.len > 0) {
        for (1..list.items.len) |k| {
            if (list.items[k].lo <= list.items[k - 1].hi) {
                has_overlap = true;
                break;
            }
        }
    }
    return .{ .ranges = if (has_overlap) orig else list.items, .has_overlap = has_overlap };
}

/// ¿Es vertical el CMap predefinido `n`? (Identity-V, UniJIS-UTF16-V..., y el llamado solo V)
pub fn verticalName(n: []const u8) bool {
    return std.mem.endsWith(u8, n, "-V") or std.mem.eql(u8, n, "V");
}

/// Devuelve el `/WMode` explícito de un CMap (`true` = vertical, `false` = horizontal),
/// o `null` si ni el diccionario ni el flujo declaran `/WMode`.
pub fn explicitWMode(doc: *Doc, dict: syn.Dict, data: []const u8) ?bool {
    if (doc.getDictKey(dict, "WMode").asInt()) |v| return v == 1;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, data, i, "/WMode")) |k| {
        i = k + "/WMode".len;
        var j = i;
        while (j < data.len and syn.isWs(data[j])) j += 1;
        if (j > i and j < data.len and (data[j] == '0' or data[j] == '1') and (j + 1 == data.len or syn.isWs(data[j + 1]))) return data[j] == '1';
    }
    return null;
}

/// Modo de escritura de un CMap incrustado: el de su diccionario o, si no lo da, el de
/// `/WMode n def` en el propio programa (`data`, ya descomprimido) o el del CMap base
/// (siguiendo la cadena `/UseCMap` si es otro stream).
pub fn wmodeOf(doc: *Doc, dict: syn.Dict, data: []const u8) bool {
    if (explicitWMode(doc, dict, data)) |v| return v;
    var cur = dict;
    var seen: [64]u32 = undefined;
    var nseen: usize = 0;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        const uo = doc.getDictKey(cur, "UseCMap");
        if (uo.getName()) |n| return verticalName(n);
        if (uo == .stream) {
            const st = uo.stream;
            if (st.ref.num != 0) {
                for (seen[0..nseen]) |prev| if (prev == st.ref.num) return false;
                if (nseen < seen.len) {
                    seen[nseen] = st.ref.num;
                    nseen += 1;
                }
            }
            if (doc.getDictKey(st.dict, "WMode").asInt()) |v| return v == 1;
            cur = st.dict;
            continue;
        }
        break;
    }
    return false;
}
