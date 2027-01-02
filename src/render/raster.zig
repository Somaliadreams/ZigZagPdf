//! Rasterizador de cobertura por área exacta.
//!
//! Cada arista suma su área con signo en un acumulador por píxel; la suma prefija de cada fila da
//! la cobertura con signo (winding medio). La regla de relleno se aplica sobre ese valor, como
//! FreeType: exacto en el interior y en bordes que no se solapan dentro de un píxel.
//!
//! Para paths con miles de subpaths más finos que un píxel (agujas, rejillas de líneas finísimas),
//! el modo "solape" mide con muestras de la geometría cuánta área está repetida (solape.zig).
const std = @import("std");
const geom = @import("geom.zig");
const parallel = @import("../parallel.zig");
const solape = @import("solape.zig");
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const Path = geom.Path;

pub const Line = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub const FillRule = enum { nonzero, evenodd };

pub const Coverage = enum { none, full, partial };

/// Si ninguna arista entra en el rectángulo `reg`, el relleno lo cubre entero o nada (según el
/// número de vueltas en su centro). Solo para pocas aristas; si no, .partial.
pub fn regionCoverage(e: *const Edges, rule: FillRule, reg: IRect) Coverage {
    const L = e.lines.items;
    if (L.len == 0 or L.len > 64 or reg.isEmpty()) return .partial;
    const x0: f32 = @floatFromInt(reg.x0);
    const y0: f32 = @floatFromInt(reg.y0);
    const x1: f32 = @floatFromInt(reg.x1);
    const y1: f32 = @floatFromInt(reg.y1);
    for (L) |l| {
        if (segHitsRect(l, x0, y0, x1, y1)) return .partial;
        // las aristas horizontales no se guardan: un extremo dentro de la franja vertical de la
        // zona puede ser el de un borde horizontal que la cruza
        if ((l.y0 > y0 + 1e-3 and l.y0 < y1 - 1e-3) or (l.y1 > y0 + 1e-3 and l.y1 < y1 - 1e-3)) return .partial;
    }
    const cx = (x0 + x1) * 0.5;
    const cy = (y0 + y1) * 0.5;
    var wind: i32 = 0;
    for (L) |l| {
        if (l.y0 == l.y1) continue;
        const up = l.y1 > l.y0;
        const ya = if (up) l.y0 else l.y1;
        const yb = if (up) l.y1 else l.y0;
        if (cy < ya or cy >= yb) continue;
        const x = l.x0 + (cy - l.y0) * (l.x1 - l.x0) / (l.y1 - l.y0);
        if (x > cx) wind += if (up) 1 else -1;
    }
    const inside = switch (rule) {
        .nonzero => wind != 0,
        .evenodd => @mod(wind, 2) != 0,
    };
    return if (inside) .full else .none;
}

/// ¿El segmento entra en el interior del rectángulo? (Lo que queda fuera, o sobre el borde,
/// no cambia la cobertura de ningún píxel de dentro.) Recorte de Liang-Barsky.
fn segHitsRect(l: Line, rx0: f32, ry0: f32, rx1: f32, ry1: f32) bool {
    const m: f32 = 1e-3;
    const xa = rx0 + m;
    const ya = ry0 + m;
    const xb = rx1 - m;
    const yb = ry1 - m;
    if (!(xb > xa and yb > ya)) return true;
    var t0: f32 = 0;
    var t1: f32 = 1;
    const dx = l.x1 - l.x0;
    const dy = l.y1 - l.y0;
    const ps = [4]f32{ -dx, dx, -dy, dy };
    const qs = [4]f32{ l.x0 - xa, xb - l.x0, l.y0 - ya, yb - l.y0 };
    for (ps, qs) |p, q| {
        if (p == 0) {
            if (q < 0) return false;
            continue;
        }
        const t = q / p;
        if (p < 0) {
            if (t > t1) return false;
            if (t > t0) t0 = t;
        } else {
            if (t < t0) return false;
            if (t < t1) t1 = t;
        }
    }
    return true;
}

pub const Edges = struct {
    lines: std.ArrayList(Line) = .empty,
    minx: f32 = std.math.inf(f32),
    miny: f32 = std.math.inf(f32),
    maxx: f32 = -std.math.inf(f32),
    maxy: f32 = -std.math.inf(f32),
    subpaths: u32 = 0,
    abs_area: f64 = 0, // suma de |área| de cada subpath (px²)
    pos_area: f64 = 0, // suma de áreas de subpaths con signo > 0 (px²)
    neg_area: f64 = 0, // suma de |áreas| de subpaths con signo < 0 (px²)
    perim: f64 = 0, // suma de perímetros (px)

    pub fn reset(e: *Edges) void {
        e.lines.clearRetainingCapacity();
        e.minx = std.math.inf(f32);
        e.miny = std.math.inf(f32);
        e.maxx = -std.math.inf(f32);
        e.maxy = -std.math.inf(f32);
        e.subpaths = 0;
        e.abs_area = 0;
        e.pos_area = 0;
        e.neg_area = 0;
        e.perim = 0;
    }
    pub fn deinit(e: *Edges, gpa: std.mem.Allocator) void {
        e.lines.deinit(gpa);
    }
    pub fn bbox(e: *const Edges) IRect {
        if (!(e.maxx >= e.minx) or !(e.maxy >= e.miny)) return .{};
        return IRect.fromRect(.{ .x0 = e.minx, .y0 = e.miny, .x1 = e.maxx, .y1 = e.maxy });
    }
    /// ¿Conviene el modo solape? Sumar áreas solo se equivoca donde dos bordes que se pisan caen en el
    /// mismo píxel, así que lo que cuenta es cuántos hay: muchas piezas de menos de medio píxel de
    /// grosor, o bordes de sobra para que haya uno en casi cada píxel de su caja.
    pub fn isThinCloud(e: *const Edges) bool {
        if (e.perim <= 0) return false;
        const mean_w = 2.0 * e.abs_area / e.perim;
        const box = @as(f64, e.maxx - e.minx) * @as(f64, e.maxy - e.miny);
        // Piezas adyacentes con orientaciones opuestas en un solo path (p. ej. teselado/ajedrez):
        // sumar áreas con signo cancelaría la cobertura en las juntas; solape evalúa el winding exacto.
        // Exigir >= 64 subpaths, equilibrio >= 25% y densidad >= 35% de la caja evita disparar en texto contorneado normal.
        if (e.subpaths >= 64 and @min(e.pos_area, e.neg_area) > 0.25 * e.abs_area and box > 0 and e.abs_area > 0.35 * box and e.perim > 0.15 * box and e.perim < 1e8) return true;
        if (e.subpaths >= 1000 or e.lines.items.len >= 4000) {
            if (mean_w < 0.5) return true;
            return e.perim > 0.7 * box and e.perim < 1e8;
        }
        // Tramas o cruces densos más finos que medio píxel con menos de 1000 piezas.
        return e.subpaths >= 64 and mean_w < 0.5 and box > 0 and e.abs_area > 0.4 * box;
    }

    /// Detecta en O(min(N, 256)) si un trazado repasa el mismo segmento (ida y vuelta o repetido,
    /// en cualquier ángulo): en ese caso el trazo fino debe evaluarse como unión exacta, no sumando.
    pub fn pathHasRetrace(path: *const Path, m: Matrix) bool {
        const Seg = struct { x0: i32, y0: i32, x1: i32, y1: i32 };
        var seen: [256]Seg = undefined;
        var nseen: usize = 0;
        const pts = path.pts.items;
        var pi: usize = 0;
        var cur: [2]f64 = .{ 0, 0 };
        var start: [2]f64 = .{ 0, 0 };
        var has_sub = false;
        const quant = struct {
            fn q(v: f64) i32 {
                if (!std.math.isFinite(v)) return 0;
                return @intFromFloat(std.math.clamp(@round(v * 4.0), -1e8, 1e8));
            }
            fn make(a: [2]f64, b: [2]f64) ?Seg {
                const ax = q(a[0]);
                const ay = q(a[1]);
                const bx = q(b[0]);
                const by = q(b[1]);
                if (ax == bx and ay == by) return null;
                return if (ax < bx or (ax == bx and ay < by))
                    .{ .x0 = ax, .y0 = ay, .x1 = bx, .y1 = by }
                else
                    .{ .x0 = bx, .y0 = by, .x1 = ax, .y1 = ay };
            }
        };
        for (path.verbs.items) |v| {
            var next_seg: ?Seg = null;
            switch (v) {
                .move => {
                    cur = m.apply(pts[pi][0], pts[pi][1]);
                    start = cur;
                    has_sub = true;
                    pi += 1;
                },
                .line => {
                    const p = m.apply(pts[pi][0], pts[pi][1]);
                    pi += 1;
                    if (has_sub) next_seg = quant.make(cur, p);
                    cur = p;
                },
                .curve => {
                    const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                    pi += 3;
                    if (has_sub) next_seg = quant.make(cur, p3);
                    cur = p3;
                },
                .close => {
                    if (has_sub) next_seg = quant.make(cur, start);
                    cur = start;
                },
            }
            if (next_seg) |s| {
                for (seen[0..nseen]) |prev| {
                    if (prev.x0 == s.x0 and prev.y0 == s.y0 and prev.x1 == s.x1 and prev.y1 == s.y1) return true;
                }
                if (nseen >= seen.len) break;
                seen[nseen] = s;
                nseen += 1;
            }
        }
        return false;
    }
};

/// Descompone el relleno (con su regla) en trapecios disjuntos y con la misma orientación. La
/// cobertura por área acumulada de esas aristas es la exacta también donde piezas de sentido
/// contrario se tocan dentro de un píxel, o piezas del mismo sentido se solapan (trazos), que
/// el acumulador por sí solo confunde. Para pocas aristas; false: no se hace.
pub fn toTrapezoids(gpa: std.mem.Allocator, src: *const Edges, rule: FillRule, out: *Edges) !bool {
    const MAXE = 128;
    const L = src.lines.items;
    if (L.len > MAXE) return false;
    const E = struct {
        xa: f64,
        ya: f64,
        xb: f64,
        yb: f64,
        d: i32,
        inline fn xAt(e: @This(), y: f64) f64 {
            return e.xa + (y - e.ya) * ((e.xb - e.xa) / (e.yb - e.ya));
        }
    };
    var es: [MAXE]E = undefined;
    var n: usize = 0;
    for (L) |l| {
        if (l.y0 == l.y1) continue;
        const up = l.y0 < l.y1;
        es[n] = if (up)
            .{ .xa = l.x0, .ya = l.y0, .xb = l.x1, .yb = l.y1, .d = 1 }
        else
            .{ .xa = l.x1, .ya = l.y1, .xb = l.x0, .yb = l.y0, .d = -1 };
        n += 1;
    }
    out.reset();
    if (n == 0) return true;
    // alturas de corte: extremos y cruces entre aristas
    var ys: std.ArrayList(f64) = .empty;
    defer ys.deinit(gpa);
    try ys.ensureTotalCapacity(gpa, 2 * n);
    for (es[0..n]) |e| {
        ys.appendAssumeCapacity(e.ya);
        ys.appendAssumeCapacity(e.yb);
    }
    for (0..n) |i| {
        for (i + 1..n) |j| {
            const a = es[i];
            const b = es[j];
            const lo = @max(a.ya, b.ya);
            const hi = @min(a.yb, b.yb);
            if (!(hi > lo)) continue;
            const f0 = a.xAt(lo) - b.xAt(lo);
            const f1 = a.xAt(hi) - b.xAt(hi);
            if ((f0 < 0 and f1 > 0) or (f0 > 0 and f1 < 0)) {
                const y = lo + (hi - lo) * (f0 / (f0 - f1));
                if (y > lo and y < hi) try ys.append(gpa, y);
            }
        }
    }
    std.mem.sort(f64, ys.items, {}, std.sort.asc(f64));
    const A = struct { x0: f64, x1: f64, xm: f64, d: i32 };
    var act: [MAXE]A = undefined;
    var k: usize = 0;
    while (k + 1 < ys.items.len) : (k += 1) {
        const y0 = ys.items[k];
        const y1 = ys.items[k + 1];
        if (!(y1 > y0)) continue;
        var na: usize = 0;
        for (es[0..n]) |e| {
            if (e.ya > y0 or e.yb < y1) continue;
            const x0 = e.xAt(y0);
            const x1 = e.xAt(y1);
            const v = A{ .x0 = x0, .x1 = x1, .xm = (x0 + x1) * 0.5, .d = e.d };
            var z = na;
            while (z > 0 and act[z - 1].xm > v.xm) : (z -= 1) act[z] = act[z - 1];
            act[z] = v;
            na += 1;
        }
        var wind: i32 = 0;
        var start: usize = 0;
        for (act[0..na], 0..) |a, q| {
            const was = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
            wind += a.d;
            const now = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
            if (!was and now) start = q;
            if (was and !now) {
                const l = act[start];
                const fy0: f32 = @floatCast(y0);
                const fy1: f32 = @floatCast(y1);
                try out.lines.append(gpa, .{ .x0 = @floatCast(l.x0), .y0 = fy0, .x1 = @floatCast(l.x1), .y1 = fy1 });
                try out.lines.append(gpa, .{ .x0 = @floatCast(a.x1), .y0 = fy1, .x1 = @floatCast(a.x0), .y1 = fy0 });
                out.minx = @min(out.minx, @as(f32, @floatCast(@min(l.x0, l.x1))));
                out.maxx = @max(out.maxx, @as(f32, @floatCast(@max(a.x0, a.x1))));
                out.miny = @min(out.miny, fy0);
                out.maxy = @max(out.maxy, fy1);
                out.subpaths += 1;
                const ta = ((a.x0 - l.x0) + (a.x1 - l.x1)) * 0.5 * (y1 - y0);
                out.abs_area += ta;
                out.pos_area += ta;
            }
        }
    }
    out.perim = src.perim;
    return true;
}

/// Constructor de aristas en espacio de dispositivo, con área y perímetro por subpath.
pub const EdgeBuilder = struct {
    e: *Edges,
    gpa: std.mem.Allocator,
    sx: f64 = 0,
    sy: f64 = 0,
    cx: f64 = 0,
    cy: f64 = 0,
    area: f64 = 0,
    open: bool = false,
    has_cur: bool = false,

    pub fn moveTo(b: *EdgeBuilder, x: f64, y: f64) !void {
        try b.closeSub();
        b.sx = x;
        b.sy = y;
        b.cx = x;
        b.cy = y;
        b.area = 0;
        b.open = true;
        b.has_cur = true;
    }
    pub fn lineTo(b: *EdgeBuilder, x: f64, y: f64) !void {
        if (!b.has_cur) return b.moveTo(x, y);
        if (!b.open) {
            // ISO 32000-1 §8.5.2.1: tras `h`, un segmento nuevo abre un subtrazado desde el punto actual.
            b.sx = b.cx;
            b.sy = b.cy;
            b.area = 0;
            b.open = true;
        }
        try b.addLine(b.cx, b.cy, x, y);
        b.cx = x;
        b.cy = y;
    }
    fn addLine(b: *EdgeBuilder, x0: f64, y0: f64, x1: f64, y1: f64) !void {
        b.area += x0 * y1 - x1 * y0;
        b.e.perim += @sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
        if (!(std.math.isFinite(x0) and std.math.isFinite(y0) and std.math.isFinite(x1) and std.math.isFinite(y1))) return;
        // Coordenadas enormes: se recorta a la caja [-L, L]² sin alterar el winding dentro de
        // ella (en y se corta; en x, lo de fuera se proyecta en el borde como tramo vertical).
        const L: f64 = 1e7;
        if (@abs(x0) <= L and @abs(y0) <= L and @abs(x1) <= L and @abs(y1) <= L) {
            return b.push(x0, y0, x1, y1);
        }
        if ((y0 < -L and y1 < -L) or (y0 > L and y1 > L) or y0 == y1) {
            // fuera de la banda (u horizontal): no aporta, pero cuenta para la caja en x
            if (y0 == y1 and @abs(y0) <= L) {
                b.e.minx = @min(b.e.minx, @as(f32, @floatCast(std.math.clamp(@min(x0, x1), -L, L))));
                b.e.maxx = @max(b.e.maxx, @as(f32, @floatCast(std.math.clamp(@max(x0, x1), -L, L))));
            }
            return;
        }
        // recorte en y
        var ta: f64 = 0;
        var tb: f64 = 1;
        const dy = y1 - y0;
        const dx = x1 - x0;
        {
            const t_lo = (-L - y0) / dy;
            const t_hi = (L - y0) / dy;
            ta = @max(ta, @min(t_lo, t_hi));
            tb = @min(tb, @max(t_lo, t_hi));
            if (!(tb > ta)) return;
        }
        // cortes en x = -L y x = L dentro de [ta, tb]
        var ts: [4]f64 = .{ ta, 0, 0, tb };
        var nt: usize = 1;
        if (dx != 0) {
            var c1 = (-L - x0) / dx;
            var c2 = (L - x0) / dx;
            if (c1 > c2) std.mem.swap(f64, &c1, &c2);
            if (c1 > ta and c1 < tb) {
                ts[nt] = c1;
                nt += 1;
            }
            if (c2 > ta and c2 < tb) {
                ts[nt] = c2;
                nt += 1;
            }
        }
        ts[nt] = tb;
        var k: usize = 0;
        while (k < nt) : (k += 1) {
            const t0 = ts[k];
            const t1 = ts[k + 1];
            const px0 = std.math.clamp(x0 + dx * t0, -L, L);
            const py0 = std.math.clamp(y0 + dy * t0, -L, L);
            const px1 = std.math.clamp(x0 + dx * t1, -L, L);
            const py1 = std.math.clamp(y0 + dy * t1, -L, L);
            try b.push(px0, py0, px1, py1);
        }
    }
    fn push(b: *EdgeBuilder, x0: f64, y0: f64, x1: f64, y1: f64) !void {
        const fx0: f32 = @floatCast(x0);
        const fy0: f32 = @floatCast(y0);
        const fx1: f32 = @floatCast(x1);
        const fy1: f32 = @floatCast(y1);
        b.e.minx = @min(b.e.minx, @min(fx0, fx1));
        b.e.maxx = @max(b.e.maxx, @max(fx0, fx1));
        if (fy0 == fy1) return; // horizontales: no aportan
        b.e.miny = @min(b.e.miny, @min(fy0, fy1));
        b.e.maxy = @max(b.e.maxy, @max(fy0, fy1));
        try b.e.lines.append(b.gpa, .{ .x0 = fx0, .y0 = fy0, .x1 = fx1, .y1 = fy1 });
    }
    pub fn closeSub(b: *EdgeBuilder) !void {
        if (!b.open) return;
        if (b.cx != b.sx or b.cy != b.sy) try b.addLine(b.cx, b.cy, b.sx, b.sy);
        const a_sub = b.area * 0.5;
        if (a_sub > 0) b.e.pos_area += a_sub else b.e.neg_area -= a_sub;
        b.e.abs_area += @abs(a_sub);
        b.e.subpaths += 1;
        b.cx = b.sx;
        b.cy = b.sy;
        b.open = false;
    }
    pub fn finish(b: *EdgeBuilder) !void {
        try b.closeSub();
    }

    pub fn cubicTo(b: *EdgeBuilder, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64, tol: f64) !void {
        if (!b.has_cur) try b.moveTo(x1, y1);
        if (!b.open) {
            b.sx = b.cx;
            b.sy = b.cy;
            b.area = 0;
            b.open = true;
        }
        const x0 = b.cx;
        const y0 = b.cy;
        const n = cubicSegments(x0, y0, x1, y1, x2, y2, x3, y3, tol);
        if (n <= 1) return b.lineTo(x3, y3);
        const L: f64 = 1e7;
        const fast_ok = b.open and std.math.isFinite(x0 + y0 + x1 + y1 + x2 + y2 + x3 + y3) and
            @abs(x0) <= L and @abs(y0) <= L and @abs(x1) <= L and @abs(y1) <= L and
            @abs(x2) <= L and @abs(y2) <= L and @abs(x3) <= L and @abs(y3) <= L;
        const inv = 1.0 / @as(f64, @floatFromInt(n));
        const inv2 = inv * inv;
        const inv3 = inv2 * inv;
        const ax = -x0 + 3.0 * (x1 - x2) + x3;
        const bx = 3.0 * (x0 - 2.0 * x1 + x2);
        const cx = 3.0 * (x1 - x0);
        const ay = -y0 + 3.0 * (y1 - y2) + y3;
        const by = 3.0 * (y0 - 2.0 * y1 + y2);
        const cy = 3.0 * (y1 - y0);
        var px = x0;
        var py = y0;
        var dx1 = ax * inv3 + bx * inv2 + cx * inv;
        var dx2 = 6.0 * ax * inv3 + 2.0 * bx * inv2;
        const dx3 = 6.0 * ax * inv3;
        var dy1 = ay * inv3 + by * inv2 + cy * inv;
        var dy2 = 6.0 * ay * inv3 + 2.0 * by * inv2;
        const dy3 = 6.0 * ay * inv3;
        if (fast_ok) {
            try b.e.lines.ensureUnusedCapacity(b.gpa, n);
            var minx = b.e.minx;
            var maxx = b.e.maxx;
            var miny = b.e.miny;
            var maxy = b.e.maxy;
            var area = b.area;
            var perim = b.e.perim;
            var i: usize = 1;
            while (i <= n) : (i += 1) {
                const nx = if (i < n) px + dx1 else x3;
                const ny = if (i < n) py + dy1 else y3;
                dx1 += dx2;
                dx2 += dx3;
                dy1 += dy2;
                dy2 += dy3;
                area += px * ny - nx * py;
                const sx = nx - px;
                const sy = ny - py;
                perim += @sqrt(sx * sx + sy * sy);
                const fx0: f32 = @floatCast(px);
                const fy0: f32 = @floatCast(py);
                const fx1: f32 = @floatCast(nx);
                const fy1: f32 = @floatCast(ny);
                minx = @min(minx, @min(fx0, fx1));
                maxx = @max(maxx, @max(fx0, fx1));
                if (fy0 != fy1) {
                    miny = @min(miny, @min(fy0, fy1));
                    maxy = @max(maxy, @max(fy0, fy1));
                    b.e.lines.appendAssumeCapacity(.{ .x0 = fx0, .y0 = fy0, .x1 = fx1, .y1 = fy1 });
                }
                px = nx;
                py = ny;
            }
            b.e.minx = minx;
            b.e.maxx = maxx;
            b.e.miny = miny;
            b.e.maxy = maxy;
            b.area = area;
            b.e.perim = perim;
            b.cx = x3;
            b.cy = y3;
            return;
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            px += dx1;
            dx1 += dx2;
            dx2 += dx3;
            py += dy1;
            dy1 += dy2;
            dy2 += dy3;
            try b.lineTo(px, py);
        }
        try b.lineTo(x3, y3);
    }
};

pub const FLAT_TOL: f64 = 0.04;

/// Tramos rectos en que cubicTo aplana una curva (de dispositivo) con tolerancia `tol`.
pub inline fn cubicSegments(x0: f64, y0: f64, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64, tol: f64) usize {
    const ddx = @max(@abs(x0 - 2 * x1 + x2), @abs(x1 - 2 * x2 + x3));
    const ddy = @max(@abs(y0 - 2 * y1 + y2), @abs(y1 - 2 * y2 + y3));
    const dd = @sqrt(ddx * ddx + ddy * ddy);
    if (!std.math.isFinite(dd) or !(dd > 0) or !(tol > 0)) return 1;
    const est = @ceil(@sqrt(0.75 * dd / tol));
    if (!std.math.isFinite(est)) return 500;
    const n: usize = @intFromFloat(std.math.clamp(est, 1.0, 500.0));
    return n;
}

/// Transforma un path de usuario a aristas de dispositivo (aplanando curvas con tolerancia `tol`).
pub fn flattenPathTol(gpa: std.mem.Allocator, path: *const Path, m: Matrix, out: *Edges, tol: f64) !void {
    var b = EdgeBuilder{ .e = out, .gpa = gpa };
    const pts = path.pts.items;
    var pi: usize = 0;
    try out.lines.ensureUnusedCapacity(gpa, pts.len + 8);
    for (path.verbs.items) |v| {
        switch (v) {
            .move => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try b.moveTo(p[0], p[1]);
            },
            .line => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try b.lineTo(p[0], p[1]);
            },
            .curve => {
                const p1 = m.apply(pts[pi][0], pts[pi][1]);
                const p2 = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                try b.cubicTo(p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], tol);
            },
            .close => try b.closeSub(),
        }
    }
    try b.finish();
}

/// Transforma un path de usuario a aristas de dispositivo (aplanando curvas).
pub fn flattenPath(gpa: std.mem.Allocator, path: *const Path, m: Matrix, out: *Edges) !void {
    return flattenPathTol(gpa, path, m, out, FLAT_TOL);
}

// ------------------------------------------------------------------ acumulación

/// Suma el área de una arista en el acumulador de una región de `w` columnas y `h` filas
/// (coordenadas relativas a la región). `acc` tiene filas de `stride` = w + 2.
pub inline fn accLine(acc: []f32, stride: usize, w: usize, h: usize, rmin: []u32, rmax: []u32, lx0: f32, ly0: f32, lx1: f32, ly1: f32) void {
    accLineT(void, {}, acc, stride, w, h, rmin, rmax, lx0, ly0, lx1, ly1);
}

/// accLine que además avisa de las celdas que toca: `tr.touch(k, c0, c1)` con [c0, c1), y solo
/// guarda las filas [tr.start, tr.end) (en `acc`, `rmin` y `rmax` como fila k = fila - start), para
/// repartir por bandas (recorte.zig). Las celdas de un trozo que empieza en la columna
/// `tr.skip(k, c0)` o más allá no se guardan (no cuentan para nada a su izquierda); rmin y rmax,
/// sí. Las cuentas son las mismas, en el mismo orden.
pub inline fn accLineT(comptime Tr: type, tr: Tr, acc: []f32, stride: usize, w: usize, h: usize, rmin: []u32, rmax: []u32, lx0: f32, ly0: f32, lx1: f32, ly1: f32) void {
    accLineGen(f32, Tr, tr, acc, stride, w, h, rmin, rmax, lx0, ly0, lx1, ly1);
}

inline fn accLineGen(comptime Acc: type, comptime Tr: type, tr: Tr, acc: []Acc, stride: usize, w: usize, h: usize, rmin: []u32, rmax: []u32, lx0: Acc, ly0: Acc, lx1: Acc, ly1: Acc) void {
    if (!(std.math.isFinite(lx0) and std.math.isFinite(ly0) and std.math.isFinite(lx1) and std.math.isFinite(ly1))) return;
    var xa = lx0;
    var ya = ly0;
    var xb = lx1;
    var yb = ly1;
    var dir: Acc = 1;
    if (ya > yb) {
        std.mem.swap(Acc, &xa, &xb);
        std.mem.swap(Acc, &ya, &yb);
        dir = -1;
    }
    const hf: Acc = @floatFromInt(h);
    if (yb <= 0 or ya >= hf or ya == yb) return;
    const dxdy = (xb - xa) / (yb - ya);
    if (ya < 0) {
        xa += dxdy * (0 - ya);
        ya = 0;
    }
    if (yb > hf) {
        xb -= dxdy * (yb - hf);
        yb = hf;
    }
    const wf: Acc = @floatFromInt(w);
    var row: usize = @intFromFloat(ya);
    var y = ya;
    var x = xa;
    while (y < yb and row < h) {
        const rowend: Acc = @floatFromInt(row + 1);
        const yn = @min(rowend, yb);
        const dy = yn - y;
        const xn = if (yn == yb) xb else x + dxdy * dy;
        if (Tr == void) {
            const base = row * stride;
            accPiece(Acc, Tr, tr, row, acc[base .. base + stride], wf, w, &rmin[row], &rmax[row], x, xn, dir * dy);
        } else {
            if (row >= tr.end) break;
            if (row >= tr.start) {
                const k = row - tr.start;
                const base = k * stride;
                accPiece(Acc, Tr, tr, k, acc[base .. base + stride], wf, w, &rmin[k], &rmax[k], x, xn, dir * dy);
            }
        }
        y = yn;
        x = xn;
        row += 1;
    }
}

inline fn accPiece(comptime Acc: type, comptime Tr: type, tr: Tr, row: usize, r: []Acc, wf: Acc, w: usize, mn: *u32, mx: *u32, xs_in: Acc, xe_in: Acc, hgt: Acc) void {
    if (mn.* == std.math.maxInt(u32)) mn.* = @intCast(w);
    var xs = xs_in;
    var xe = xe_in;
    if (xs > xe) std.mem.swap(Acc, &xs, &xe);
    if (xe <= 0) {
        if (Tr == void) {
            r[0] += hgt;
        } else if (!tr.skip(row, 0)) {
            r[0] += hgt;
            tr.touch(row, 0, 1);
        }
        mn.* = 0;
        if (mx.* < 1) mx.* = 1;
        return;
    }
    if (xs >= wf) {
        // a la derecha de la región: no aporta, pero la fila sigue cubierta hasta el final
        mx.* = @intCast(w);
        return;
    }
    if (xs < 0) {
        // la parte a la izquierda cae entera en la columna 0
        const frac = (0 - xs) / (xe - xs);
        if (Tr == void) {
            r[0] += hgt * frac;
        } else if (!tr.skip(row, 0)) {
            r[0] += hgt * frac;
            tr.touch(row, 0, 1);
        }
        xs = 0;
        return accPiece2(Acc, Tr, tr, row, r, wf, w, mn, mx, xs, xe, hgt * (1 - frac));
    }
    accPiece2(Acc, Tr, tr, row, r, wf, w, mn, mx, xs, xe, hgt);
}

inline fn accPiece2(comptime Acc: type, comptime Tr: type, tr: Tr, row: usize, r: []Acc, wf: Acc, w: usize, mn: *u32, mx: *u32, xs: Acc, xe_in: Acc, hgt: Acc) void {
    _ = w;
    var xe = xe_in;
    var hh = hgt;
    if (xe > wf) {
        // lo que queda a la derecha no se ve
        const frac = (wf - xs) / (xe - xs);
        hh *= frac;
        xe = wf;
    }
    const c0f = @floor(xs);
    const c0: usize = @intFromFloat(c0f);
    const c1: usize = @min(@as(usize, @intFromFloat(@floor(xe))), @as(usize, @intFromFloat(wf)) - 1);
    if (c0 < mn.*) mn.* = @intCast(c0);
    if (c1 + 1 > mx.*) mx.* = @intCast(c1 + 1);
    if (Tr != void) {
        if (tr.skip(row, c0)) return;
        tr.touch(row, c0, @max(c0, c1) + 2);
    }
    if (c0 >= c1) {
        const xm = (xs + xe) * 0.5 - c0f;
        r[c0] += hh * (1 - xm);
        r[c0 + 1] += hh * xm;
        return;
    }
    const slope = hh / (xe - xs);
    // primera columna
    var cx = xs;
    var c = c0;
    while (c <= c1) : (c += 1) {
        const cf: Acc = @floatFromInt(c);
        const nx = @min(xe, cf + 1);
        const hc = slope * (nx - cx);
        const xm = (cx + nx) * 0.5 - cf;
        r[c] += hc * (1 - xm);
        r[c + 1] += hc * xm;
        cx = nx;
    }
}

/// normal: cobertura de área exacta; solape: unión medida, para nubes de subpaths finísimos;
/// center: 1 si el centro del píxel está dentro (sin suavizado de bordes).
pub const CovMode = enum { normal, solape, center };

pub inline fn applyRule(a: f32, rule: FillRule) f32 {
    switch (rule) {
        .nonzero => return @min(1.0, @abs(a)),
        .evenodd => {
            const v = @abs(a);
            const m = v - 2 * @floor(v * 0.5);
            return if (m > 1) 2 - m else m;
        },
    }
}

/// Destino de la cobertura: `span(y, x0, cov)` recibe la cobertura de una fila a partir de x0.
/// Debe ser seguro entre hilos si se rasteriza en paralelo (cada fila la escribe un solo hilo).
pub fn fill(gpa: std.mem.Allocator, edges: *const Edges, rule: FillRule, mode: CovMode, clip: IRect, sink: anytype) !void {
    const region = edges.bbox().intersect(clip);
    if (region.isEmpty() or edges.lines.items.len == 0) return;
    if (mode == .center) return fillCenter(gpa, edges, rule, region, sink);
    if (mode == .solape) return solape.fill(edges, rule, region, sink);
    const w = region.w();
    const h = region.h();
    const big = (edges.lines.items.len > 20_000 or region.area() >= (1 << 18)) and h >= 64 and parallel.threadCount() > 1;
    if (!big) {
        // Evitar reservas enormes de `acc` (p. ej. 50 MB a 4000 px): se trocea en franjas que caben
        // en tl_scratch y en caché L2, manteniendo exactamente las mismas cuentas por fila (fillRows).
        const stride = w + 2;
        const need = stride * h + h * 2 + w + 1;
        if (need > TL_MAX and h > 64) {
            const sh: i32 = @intCast(@max(@as(usize, 16), @min(h, (TL_MAX / 2) / @max(stride + 2, 1))));
            var y = region.y0;
            while (y < region.y1) : (y += sh) {
                try fillRows(gpa, edges, rule, .normal, region, y, @min(region.y1, y + sh), sink);
            }
            return;
        }
        try fillBand(gpa, edges, rule, region, region.y0, region.y1, sink);
        return;
    }
    // Bandas en paralelo: con muchas aristas se construyen cubetas por banda (en orden ascendente
    // exacto de índice de arista: bit a bit idéntico a recorrer todas las aristas).
    const band_h: usize = 32;
    const nb = (h + band_h - 1) / band_h;
    const hg = @import("../heap.zig").gpa;
    var buckets: ?BandBuckets = if (edges.lines.items.len *| nb >= 65536)
        BandBuckets.init(hg, edges, region, band_h) catch null
    else
        null;
    defer if (buckets) |*bk| bk.deinit(hg);
    const Ctx = struct {
        gpa: std.mem.Allocator,
        edges: *const Edges,
        buckets: ?*const BandBuckets,
        rule: FillRule,
        region: IRect,
        band_h: usize,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn run(c: *@This(), i: usize) void {
            const y0 = c.region.y0 + @as(i32, @intCast(i * c.band_h));
            const y1 = @min(c.region.y1, y0 + @as(i32, @intCast(c.band_h)));
            const idxs = if (c.buckets) |bk| bk.band(i) else null;
            fillRowsIndexed(c.gpa, c.edges, idxs, c.rule, .normal, c.region, y0, y1, c.sink) catch c.failed.store(true, .monotonic);
        }
    };
    var ctx = Ctx{ .gpa = hg, .edges = edges, .buckets = if (buckets) |*bk| bk else null, .rule = rule, .region = region, .band_h = band_h, .sink = sink };
    parallel.forEach(nb, &ctx, Ctx.run);
    if (ctx.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Cubetas de índices de arista por banda vertical (en orden estrictamente ascendente dentro de
/// cada banda, para que la suma de coma flotante sea bit a bit idéntica al barrido completo).
pub const BandBuckets = struct {
    off: []u32,
    idx: []u32,

    pub fn init(gpa: std.mem.Allocator, edges: *const Edges, region: IRect, band_h: usize) !?BandBuckets {
        const h = region.h();
        if (h == 0 or band_h == 0) return null;
        const nb = (h + band_h - 1) / band_h;
        if (nb <= 1) return null;
        const off = try gpa.alloc(u32, nb + 1);
        errdefer gpa.free(off);
        @memset(off, 0);
        const oy: f32 = @floatFromInt(region.y0);
        const hf: f32 = @floatFromInt(h);
        const inv_bh: f32 = 1.0 / @as(f32, @floatFromInt(band_h));
        const nb_last: usize = nb - 1;
        var total: usize = 0;
        for (edges.lines.items) |l| {
            const ly0 = l.y0 - oy;
            const ly1 = l.y1 - oy;
            if (!std.math.isFinite(ly0) or !std.math.isFinite(ly1)) continue;
            if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
            const ymin = @max(@as(f32, 0), @min(ly0, ly1));
            const ymax = @min(hf, @max(ly0, ly1));
            const b0 = @min(nb_last, @as(usize, @intFromFloat(std.math.clamp(@floor(ymin * inv_bh), 0, @as(f32, @floatFromInt(nb_last))))));
            const b1 = @min(nb_last, @as(usize, @intFromFloat(std.math.clamp(@floor(ymax * inv_bh), 0, @as(f32, @floatFromInt(nb_last))))));
            for (b0..b1 + 1) |b| off[b + 1] += 1;
            total += b1 + 1 - b0;
        }
        // Si casi todas las aristas cruzan casi todas las bandas (o excede tope), no compensa
        if (total == 0 or total > (16 << 20)) {
            gpa.free(off);
            return null;
        }
        var sum: u32 = 0;
        for (0..nb) |b| {
            const c = off[b + 1];
            off[b] = sum;
            sum += c;
        }
        off[nb] = sum;
        const idx = try gpa.alloc(u32, sum);
        errdefer gpa.free(idx);
        // Llenado en orden ascendente de índice de arista; se restaura off[] al final
        for (edges.lines.items, 0..) |l, ei| {
            const ly0 = l.y0 - oy;
            const ly1 = l.y1 - oy;
            if (!std.math.isFinite(ly0) or !std.math.isFinite(ly1)) continue;
            if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
            const ymin = @max(@as(f32, 0), @min(ly0, ly1));
            const ymax = @min(hf, @max(ly0, ly1));
            const b0 = @min(nb_last, @as(usize, @intFromFloat(std.math.clamp(@floor(ymin * inv_bh), 0, @as(f32, @floatFromInt(nb_last))))));
            const b1 = @min(nb_last, @as(usize, @intFromFloat(std.math.clamp(@floor(ymax * inv_bh), 0, @as(f32, @floatFromInt(nb_last))))));
            for (b0..b1 + 1) |b| {
                idx[off[b]] = @intCast(ei);
                off[b] += 1;
            }
        }
        var b = nb;
        while (b > 0) : (b -= 1) off[b] = off[b - 1];
        off[0] = 0;
        return .{ .off = off, .idx = idx };
    }

    pub inline fn band(self: *const BandBuckets, bi: usize) []const u32 {
        return self.idx[self.off[bi]..self.off[bi + 1]];
    }

    pub fn deinit(self: *BandBuckets, gpa: std.mem.Allocator) void {
        gpa.free(self.idx);
        gpa.free(self.off);
    }
};

/// Como fill, pero solo las filas [by0, by1) del relleno: cada arista se recorre entera con las
/// mismas cuentas y en el mismo orden que en fill (accLineT con las filas de la banda), así que
/// varias llamadas que se repartan las filas dejan exactamente los mismos píxeles que una sola.
pub fn fillRows(gpa: std.mem.Allocator, edges: *const Edges, rule: FillRule, mode: CovMode, clip: IRect, by0_in: i32, by1_in: i32, sink: anytype) !void {
    return fillRowsIndexed(gpa, edges, null, rule, mode, clip, by0_in, by1_in, sink);
}

pub fn fillRowsIndexed(gpa: std.mem.Allocator, edges: *const Edges, indices: ?[]const u32, rule: FillRule, mode: CovMode, clip: IRect, by0_in: i32, by1_in: i32, sink: anytype) !void {
    std.debug.assert(mode == .normal);
    // el sumidero puede pedir el área con signo, sin la regla
    const raw = @hasDecl(@typeInfo(@TypeOf(sink)).pointer.child, "raw");
    const region = edges.bbox().intersect(clip);
    if (region.isEmpty() or edges.lines.items.len == 0) return;
    if (indices) |ix| {
        if (ix.len == 0) return;
    }
    const by0 = @max(by0_in, region.y0);
    const by1 = @min(by1_in, region.y1);
    if (by1 <= by0) return;
    const w = region.w();
    const hfull = region.h();
    const h: usize = @intCast(by1 - by0);
    const stride = w + 2;
    // Con miles de aristas solapadas, la suma prefija en f32 pierde precisión y deja franjas
    // fantasma en zonas vacías; acumular en f64 elimina la deriva (53 bits de mantisa).
    // La decisión usa `edges.lines.items.len` (no `ix.len`) para que fillBand y fillRowsIndexed
    // con cubetas sean bit a bit idénticos.
    const use_f64 = edges.lines.items.len >= 2048;
    if (use_f64) {
        const acc = try gpa.alloc(f64, stride * h);
        defer gpa.free(acc);
        @memset(acc, 0);
        const rmin = try gpa.alloc(u32, h * 2);
        defer gpa.free(rmin);
        const rmax = rmin[h..];
        @memset(rmin[0..h], std.math.maxInt(u32));
        @memset(rmax, 0);
        const ox: f64 = @floatFromInt(region.x0);
        const oy: f64 = @floatFromInt(region.y0);
        const hf: f64 = @floatFromInt(hfull);
        const ra: f64 = @floatFromInt(by0 - region.y0);
        const rb: f64 = @floatFromInt(by1 - region.y0);
        const Tr = struct {
            start: usize,
            end: usize,
            inline fn skip(_: @This(), _: usize, _: usize) bool {
                return false;
            }
            inline fn touch(_: @This(), _: usize, _: usize, _: usize) void {}
        };
        const tr = Tr{ .start = @intCast(by0 - region.y0), .end = @intCast(by1 - region.y0) };
        if (indices) |ix| {
            const lines = edges.lines.items;
            for (ix) |ei| {
                const l = lines[ei];
                const ly0 = @as(f64, l.y0) - oy;
                const ly1 = @as(f64, l.y1) - oy;
                if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
                if ((ly0 <= ra and ly1 <= ra) or (ly0 >= rb and ly1 >= rb)) continue;
                accLineGen(f64, Tr, tr, acc, stride, w, hfull, rmin[0..h], rmax, @as(f64, l.x0) - ox, ly0, @as(f64, l.x1) - ox, ly1);
            }
        } else {
            for (edges.lines.items) |l| {
                const ly0 = @as(f64, l.y0) - oy;
                const ly1 = @as(f64, l.y1) - oy;
                if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
                if ((ly0 <= ra and ly1 <= ra) or (ly0 >= rb and ly1 >= rb)) continue;
                accLineGen(f64, Tr, tr, acc, stride, w, hfull, rmin[0..h], rmax, @as(f64, l.x0) - ox, ly0, @as(f64, l.x1) - ox, ly1);
            }
        }
        const cov = try gpa.alloc(f32, w + 1);
        defer gpa.free(cov);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const mn = rmin[y];
            if (mn == std.math.maxInt(u32)) continue;
            const mx = @min(rmax[y], @as(u32, @intCast(w)));
            const row = acc[y * stride .. (y + 1) * stride];
            var sum: f64 = 0;
            var x: usize = mn;
            var any = false;
            while (x < mx) : (x += 1) {
                sum += row[x];
                const sf: f32 = @floatCast(sum);
                const c = if (comptime raw) sf else applyRule(sf, rule);
                cov[x - mn] = c;
                if (c != 0) any = true;
            }
            if (any) emitRow(sink, @as(i32, @intCast(y)) + by0, region.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
        }
        return;
    }
    const need = stride * h + h * 2 + w + 1;
    var owned: []f32 = &.{};
    defer if (owned.len > 0) gpa.free(owned);
    const scratch: []f32 = blk: {
        if (need <= TL_MAX) {
            if (tl_scratch.len < need) {
                const hg = @import("../heap.zig").gpa;
                if (tl_scratch.len > 0) hg.free(tl_scratch);
                tl_scratch = &.{};
                tl_scratch = try hg.alloc(f32, @max(need, 1 << 16));
            }
            break :blk tl_scratch[0..need];
        }
        owned = try gpa.alloc(f32, need);
        break :blk owned;
    };
    const acc = scratch[0 .. stride * h];
    @memset(acc, 0);
    const rmin: []u32 = @as([*]u32, @ptrCast(scratch[stride * h ..].ptr))[0 .. h * 2];
    const rmax = rmin[h..];
    @memset(rmin[0..h], std.math.maxInt(u32));
    @memset(rmax, 0);
    const ox: f32 = @floatFromInt(region.x0);
    const oy: f32 = @floatFromInt(region.y0);
    const hf: f32 = @floatFromInt(hfull);
    const ra: f32 = @floatFromInt(by0 - region.y0);
    const rb: f32 = @floatFromInt(by1 - region.y0);
    const Tr = struct {
        start: usize,
        end: usize,
        inline fn skip(_: @This(), _: usize, _: usize) bool {
            return false;
        }
        inline fn touch(_: @This(), _: usize, _: usize, _: usize) void {}
    };
    const tr = Tr{ .start = @intCast(by0 - region.y0), .end = @intCast(by1 - region.y0) };
    if (indices) |ix| {
        const lines = edges.lines.items;
        for (ix) |ei| {
            const l = lines[ei];
            const ly0 = l.y0 - oy;
            const ly1 = l.y1 - oy;
            if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
            if ((ly0 <= ra and ly1 <= ra) or (ly0 >= rb and ly1 >= rb)) continue;
            accLineT(Tr, tr, acc, stride, w, hfull, rmin[0..h], rmax, l.x0 - ox, ly0, l.x1 - ox, ly1);
        }
    } else {
        for (edges.lines.items) |l| {
            const ly0 = l.y0 - oy;
            const ly1 = l.y1 - oy;
            if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
            // (las que no tocan las filas de la banda no dejan nada en ella)
            if ((ly0 <= ra and ly1 <= ra) or (ly0 >= rb and ly1 >= rb)) continue;
            accLineT(Tr, tr, acc, stride, w, hfull, rmin[0..h], rmax, l.x0 - ox, ly0, l.x1 - ox, ly1);
        }
    }
    const cov = scratch[stride * h + h * 2 ..][0 .. w + 1];
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const mn = rmin[y];
        if (mn == std.math.maxInt(u32)) continue;
        const mx = @min(rmax[y], @as(u32, @intCast(w)));
        const row = acc[y * stride .. (y + 1) * stride];
        var sum: f32 = 0;
        var x: usize = mn;
        var any = false;
        while (x < mx) : (x += 1) {
            sum += row[x];
            const c = if (comptime raw) sum else applyRule(sum, rule);
            cov[x - mn] = c;
            if (c != 0) any = true;
        }
        if (any) emitRow(sink, @as(i32, @intCast(y)) + by0, region.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
    }
}

/// Memoria de trabajo de fillBand por hilo (hasta TL_MAX valores; más grande, se pide aparte).
threadlocal var tl_scratch: []f32 = &.{};
const TL_MAX = 4 << 20;

fn fillBand(gpa: std.mem.Allocator, edges: *const Edges, rule: FillRule, region: IRect, by0: i32, by1: i32, sink: anytype) !void {
    if (edges.lines.items.len >= 2048) {
        return fillRowsIndexed(gpa, edges, null, rule, .normal, region, by0, by1, sink);
    }
    const w = region.w();
    const h: usize = @intCast(by1 - by0);
    const stride = w + 2;
    // memoria de trabajo del hilo, reutilizada entre bandas y rellenos: pedir cada vez un búfer
    // nuevo costaba sus fallos de página (un fondo de página a 4000 px: ~45 MB en 125 bandas)
    const need = stride * h + h * 2 + w + 1;
    var owned: []f32 = &.{};
    defer if (owned.len > 0) gpa.free(owned);
    const scratch: []f32 = blk: {
        if (need <= TL_MAX) {
            if (tl_scratch.len < need) {
                const hg = @import("../heap.zig").gpa;
                if (tl_scratch.len > 0) hg.free(tl_scratch);
                tl_scratch = &.{};
                tl_scratch = try hg.alloc(f32, @max(need, 1 << 16));
            }
            break :blk tl_scratch[0..need];
        }
        owned = try gpa.alloc(f32, need);
        break :blk owned;
    };
    const acc = scratch[0 .. stride * h];
    @memset(acc, 0);
    const rmin: []u32 = @as([*]u32, @ptrCast(scratch[stride * h ..].ptr))[0 .. h * 2];
    const rmax = rmin[h..];
    @memset(rmin[0..h], std.math.maxInt(u32));
    @memset(rmax, 0);
    const ox: f32 = @floatFromInt(region.x0);
    const oy: f32 = @floatFromInt(by0);
    const hf: f32 = @floatFromInt(h);
    for (edges.lines.items) |l| {
        const ly0 = l.y0 - oy;
        const ly1 = l.y1 - oy;
        if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
        accLine(acc, stride, w, h, rmin[0..h], rmax, l.x0 - ox, ly0, l.x1 - ox, ly1);
    }
    const cov = scratch[stride * h + h * 2 ..][0 .. w + 1];
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const mn = rmin[y];
        if (mn == std.math.maxInt(u32)) continue;
        const mx = @min(rmax[y], @as(u32, @intCast(w)));
        const row = acc[y * stride .. (y + 1) * stride];
        var s: f32 = 0;
        var x: usize = mn;
        var any = false;
        // hasta el último píxel con arista: después la suma es 0 (paths cerrados)
        while (x < mx) : (x += 1) {
            s += row[x];
            const c = applyRule(s, rule);
            cov[x - mn] = c;
            if (c > 0) any = true;
        }
        // tramo final: la suma acumulada puede seguir siendo distinta de 0 por redondeo
        if (any) emitRow(sink, @as(i32, @intCast(y)) + by0, region.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
    }
}

/// sink.span de una fila de coberturas, pero los tramos largos de cobertura total, con spanFull
/// (si el sumidero lo admite): un relleno opaco liso con cobertura 1 deja exactamente el color
/// (lo mismo que compositeSolid con alfa >= 1), sin componer píxel a píxel.
inline fn emitRow(sink: anytype, y: i32, x0: i32, cov: []const f32) void {
    const S = @TypeOf(sink.*);
    if (comptime @hasDecl(S, "spanFull") and @hasDecl(S, "canFull") and @hasField(S, "dst")) {
        if (cov.len >= 32 and sink.canFull() and !sink.dst.dither) {
            const MINRUN = 16;
            var i: usize = 0;
            var start: usize = 0; // inicio del tramo parcial pendiente
            while (i < cov.len) {
                if (cov[i] >= 1) {
                    var j = i + 1;
                    while (j < cov.len and cov[j] >= 1) : (j += 1) {}
                    if (j - i >= MINRUN) {
                        if (i > start) sink.span(y, x0 + @as(i32, @intCast(start)), cov[start..i]);
                        _ = sink.spanFull(y, x0 + @as(i32, @intCast(i)), j - i);
                        start = j;
                    }
                    i = j;
                } else i += 1;
            }
            if (cov.len > start) sink.span(y, x0 + @as(i32, @intCast(start)), cov[start..]);
            return;
        }
    }
    sink.span(y, x0, cov);
}

pub var stat_on = false;
pub var stat_fills = std.atomic.Value(usize).init(0);
pub var stat_px = std.atomic.Value(usize).init(0);
pub var stat_rows = std.atomic.Value(usize).init(0);
/// Relleno por muestreo del centro de cada píxel: lista de aristas activas por fila.
/// Para regiones grandes (>= 128K px y >= 64 filas), reparte por bandas de 64 filas en paralelo
/// (cada fila se evalúa igual con cy = y + 0.5: bit a bit idéntico a un solo hilo).
fn fillCenter(gpa_in: std.mem.Allocator, edges: *const Edges, rule: FillRule, region: IRect, sink: anytype) !void {
    const h = region.h();
    if (region.area() >= (1 << 17) and h >= 64 and parallel.threadCount() > 1) {
        const BH: usize = 64;
        const nb = (h + BH - 1) / BH;
        const hg = @import("../heap.zig").gpa;
        var buckets: ?BandBuckets = if (edges.lines.items.len > SMALL_EDGES and edges.lines.items.len *| nb >= 65536)
            BandBuckets.init(hg, edges, region, BH) catch null
        else
            null;
        defer if (buckets) |*bk| bk.deinit(hg);
        const Ctx = struct {
            gpa: std.mem.Allocator,
            edges: *const Edges,
            buckets: ?*const BandBuckets,
            rule: FillRule,
            region: IRect,
            sink: @TypeOf(sink),
            failed: std.atomic.Value(bool) = .init(false),
            fn run(c: *@This(), i: usize) void {
                const y0 = c.region.y0 + @as(i32, @intCast(i * BH));
                const y1 = @min(c.region.y1, y0 + @as(i32, @intCast(BH)));
                const sub = IRect{ .x0 = c.region.x0, .y0 = y0, .x1 = c.region.x1, .y1 = y1 };
                const idxs = if (c.buckets) |bk| bk.band(i) else null;
                fillCenterSerial(c.gpa, c.edges, idxs, c.rule, sub, c.sink) catch c.failed.store(true, .monotonic);
            }
        };
        var ctx = Ctx{ .gpa = hg, .edges = edges, .buckets = if (buckets) |*bk| bk else null, .rule = rule, .region = region, .sink = sink };
        parallel.forEach(nb, &ctx, Ctx.run);
        if (ctx.failed.load(.monotonic)) return error.OutOfMemory;
        return;
    }
    return fillCenterSerial(gpa_in, edges, null, rule, region, sink);
}

fn fillCenterSerial(gpa_in: std.mem.Allocator, edges: *const Edges, indices: ?[]const u32, rule: FillRule, region: IRect, sink: anytype) !void {
    // (contadores solo con ZPDF_PROF: compartidos entre hilos, cuestan más que un relleno pequeño)
    var npx: usize = 0;
    defer if (stat_on) {
        _ = stat_fills.fetchAdd(1, .monotonic);
        _ = stat_rows.fetchAdd(@intCast(region.h()), .monotonic);
        _ = stat_px.fetchAdd(npx, .monotonic);
    };
    if (indices == null and edges.lines.items.len <= SMALL_EDGES) {
        npx = fillCenterSmall(edges, rule, region, sink);
        return;
    }
    if (indices) |ix| {
        if (ix.len == 0) return;
    }
    // rellenos pequeños (lo normal): memoria de la pila
    // (construido en su sitio, sin copiar el búfer)
    var sfa: std.heap.StackFallbackAllocator(16384) = undefined;
    sfa.fallback_allocator = gpa_in;
    if (std.debug.runtime_safety) sfa.get_called = false;
    const gpa = sfa.get();
    const L = edges.lines.items;
    const fy0: f32 = @as(f32, @floatFromInt(region.y0)) + 0.5;
    const fy1: f32 = @as(f32, @floatFromInt(region.y1)) - 0.5;
    // aristas no horizontales ordenadas por su y mínima (filtradas a la banda)
    const Ed = struct { ymin: f32, ymax: f32, x0: f32, dxdy: f32, dir: i32 };
    var es: std.ArrayList(Ed) = .empty;
    defer es.deinit(gpa);
    const n_in = if (indices) |ix| ix.len else L.len;
    try es.ensureTotalCapacity(gpa, n_in);
    if (indices) |ix| {
        for (ix) |ei| {
            const l = L[ei];
            if (l.y0 == l.y1) continue;
            const up = l.y0 < l.y1;
            const ya = if (up) l.y0 else l.y1;
            const yb = if (up) l.y1 else l.y0;
            if (yb <= fy0 or ya > fy1) continue;
            const xa = if (up) l.x0 else l.x1;
            const xb = if (up) l.x1 else l.x0;
            es.appendAssumeCapacity(.{ .ymin = ya, .ymax = yb, .x0 = xa, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 });
        }
    } else {
        for (L) |l| {
            if (l.y0 == l.y1) continue;
            const up = l.y0 < l.y1;
            const ya = if (up) l.y0 else l.y1;
            const yb = if (up) l.y1 else l.y0;
            if (yb <= fy0 or ya > fy1) continue;
            const xa = if (up) l.x0 else l.x1;
            const xb = if (up) l.x1 else l.x0;
            es.appendAssumeCapacity(.{ .ymin = ya, .ymax = yb, .x0 = xa, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 });
        }
    }
    if (es.items.len < 2) return;
    std.mem.sort(Ed, es.items, {}, struct {
        fn lt(_: void, a: Ed, b: Ed) bool {
            return a.ymin < b.ymin;
        }
    }.lt);
    var active: std.ArrayList(u32) = .empty;
    defer active.deinit(gpa);
    const X = struct { x: f32, d: i32 };
    var xs: std.ArrayList(X) = .empty;
    defer xs.deinit(gpa);
    const w = region.w();
    const cov = try gpa.alloc(f32, w);
    defer gpa.free(cov);
    const SinkT = @typeInfo(@TypeOf(sink)).pointer.child;
    // camino rápido: cada tramo interior directamente al destino
    const fast = if (comptime @hasDecl(SinkT, "spanFull")) sink.canFull() else false;
    var next: usize = 0;
    var y = region.y0;
    while (y < region.y1) : (y += 1) {
        const cy = @as(f32, @floatFromInt(y)) + 0.5;
        while (next < es.items.len and es.items[next].ymin <= cy) : (next += 1) try active.append(gpa, @intCast(next));
        xs.clearRetainingCapacity();
        var k: usize = 0;
        while (k < active.items.len) {
            const e = es.items[active.items[k]];
            if (e.ymax <= cy) {
                _ = active.swapRemove(k);
                continue;
            }
            if (e.ymin <= cy) try xs.append(gpa, .{ .x = e.x0 + (cy - e.ymin) * e.dxdy, .d = e.dir });
            k += 1;
        }
        if (xs.items.len < 2) continue;
        if (xs.items.len <= 24) {
            // pocas: inserción
            const it = xs.items;
            var q: usize = 1;
            while (q < it.len) : (q += 1) {
                const v = it[q];
                var z = q;
                while (z > 0 and it[z - 1].x > v.x) : (z -= 1) it[z] = it[z - 1];
                it[z] = v;
            }
        } else std.mem.sort(X, xs.items, {}, struct {
            fn lt(_: void, a: X, b: X) bool {
                return a.x < b.x;
            }
        }.lt);
        if (fast) {
            var wind: i32 = 0;
            for (xs.items, 0..) |c, i| {
                wind += c.d;
                const inside = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
                if (!inside or i + 1 >= xs.items.len) continue;
                const xa = @ceil(c.x - 0.5) - @as(f32, @floatFromInt(region.x0));
                const xb = @ceil(xs.items[i + 1].x - 0.5) - @as(f32, @floatFromInt(region.x0));
                const ia: usize = @intFromFloat(std.math.clamp(xa, 0, @as(f32, @floatFromInt(w))));
                const ib: usize = @intFromFloat(std.math.clamp(xb, 0, @as(f32, @floatFromInt(w))));
                if (ib <= ia) continue;
                npx += ib - ia;
                _ = sink.spanFull(y, region.x0 + @as(i32, @intCast(ia)), ib - ia);
            }
            continue;
        }
        // dos pasadas: límites de la fila y luego tramos interiores
        var lo: usize = w;
        var hi: usize = 0;
        for (0..2) |pass| {
            if (pass == 1) {
                if (hi <= lo) break;
                @memset(cov[lo..hi], 0);
            }
            var wind: i32 = 0;
            for (xs.items, 0..) |c, i| {
                wind += c.d;
                const inside = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
                if (!inside or i + 1 >= xs.items.len) continue;
                // centros x+0.5 dentro de [c.x, siguiente)
                const xa = @ceil(c.x - 0.5) - @as(f32, @floatFromInt(region.x0));
                const xb = @ceil(xs.items[i + 1].x - 0.5) - @as(f32, @floatFromInt(region.x0));
                const ia: usize = @intFromFloat(std.math.clamp(xa, 0, @as(f32, @floatFromInt(w))));
                const ib: usize = @intFromFloat(std.math.clamp(xb, 0, @as(f32, @floatFromInt(w))));
                if (ib <= ia) continue;
                if (pass == 0) {
                    lo = @min(lo, ia);
                    hi = @max(hi, ib);
                } else @memset(cov[ia..ib], 1);
            }
        }
        if (hi > lo) {
            npx += hi - lo;
            sink.span(y, region.x0 + @as(i32, @intCast(lo)), cov[lo..hi]);
        }
    }
}

pub const SMALL_EDGES = 64;

/// Cobertura 1 para los tramos de fillCenterSmall (global: no se copia a la pila en cada llamada).
const ONES = [_]f32{1} ** 1024;

/// fillCenter para pocas aristas (lo normal en los rellenos de las celdas de un mosaico): todo
/// en la pila y sin listas que crecen; cada fila solo mira las aristas activas, que avanzan su x
/// sumando la pendiente. Devuelve los píxeles pintados.
fn fillCenterSmall(edges: *const Edges, rule: FillRule, region: IRect, sink: anytype) usize {
    const Ed = struct { ymin: f32, ymax: f32, x0: f32, dxdy: f32, dir: i32 };
    var es: [SMALL_EDGES]Ed = undefined;
    var n: usize = 0;
    for (edges.lines.items) |l| {
        if (l.y0 == l.y1) continue;
        const up = l.y0 < l.y1;
        const ya = if (up) l.y0 else l.y1;
        const yb = if (up) l.y1 else l.y0;
        const xa = if (up) l.x0 else l.x1;
        const xb = if (up) l.x1 else l.x0;
        const e = Ed{ .ymin = ya, .ymax = yb, .x0 = xa, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 };
        // inserción por y mínima (estable, como el orden de antes)
        var z = n;
        while (z > 0 and es[z - 1].ymin > e.ymin) : (z -= 1) es[z] = es[z - 1];
        es[z] = e;
        n += 1;
    }
    if (n < 2) return 0;
    const X = struct { x: f32, d: i32 };
    var act: [SMALL_EDGES]u8 = undefined;
    var na: usize = 0;
    var xs: [SMALL_EDGES]X = undefined;
    const ones = &ONES;
    const SinkT = @typeInfo(@TypeOf(sink)).pointer.child;
    const fast = if (comptime @hasDecl(SinkT, "spanFull")) sink.canFull() else false;
    const w = region.w();
    const fw: f32 = @floatFromInt(w);
    const rx0: f32 = @floatFromInt(region.x0);
    var npx: usize = 0;
    var next: usize = 0;
    var y = region.y0;
    while (y < region.y1) : (y += 1) {
        const cy = @as(f32, @floatFromInt(y)) + 0.5;
        while (next < n and es[next].ymin <= cy) : (next += 1) {
            act[na] = @intCast(next);
            na += 1;
        }
        var nx: usize = 0;
        var k: usize = 0;
        while (k < na) {
            const e = es[act[k]];
            if (e.ymax <= cy) {
                na -= 1;
                act[k] = act[na];
                continue;
            }
            const v = X{ .x = e.x0 + (cy - e.ymin) * e.dxdy, .d = e.dir };
            var z = nx;
            while (z > 0 and xs[z - 1].x > v.x) : (z -= 1) xs[z] = xs[z - 1];
            xs[z] = v;
            nx += 1;
            k += 1;
        }
        if (nx < 2) {
            if (na == 0 and next >= n) break;
            continue;
        }
        var wind: i32 = 0;
        for (xs[0 .. nx - 1], 0..) |c, i| {
            wind += c.d;
            const inside = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
            if (!inside) continue;
            // centros x+0.5 dentro de [c.x, siguiente)
            const ia: usize = @intFromFloat(std.math.clamp(@ceil(c.x - 0.5) - rx0, 0, fw));
            const ib: usize = @intFromFloat(std.math.clamp(@ceil(xs[i + 1].x - 0.5) - rx0, 0, fw));
            if (ib <= ia) continue;
            if (fast) {
                npx += ib - ia;
                _ = sink.spanFull(y, region.x0 + @as(i32, @intCast(ia)), ib - ia);
                continue;
            }
            // cada tramo por separado (no se solapan: es lo mismo que la fila entera con ceros)
            var a = ia;
            while (a < ib) {
                const m = @min(ib - a, ones.len);
                npx += m;
                sink.span(y, region.x0 + @as(i32, @intCast(a)), ones[0..m]);
                a += m;
            }
        }
    }
    return npx;
}

// ------------------------------------------------------------------ trazos

pub const Cap = enum(u8) { butt = 0, round = 1, square = 2 };
pub const Join = enum(u8) { miter = 0, round = 1, bevel = 2 };

pub const StrokeStyle = struct {
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 10,
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
    /// lo que se ve, en dispositivo: los guiones que caen fuera se saltan (null: todos)
    view: ?IRect = null,
    /// tolerancia de aplanado de curvas en píxeles de dispositivo
    flat_tol: f64 = FLAT_TOL,
};

/// Convierte el trazo de un path en polígonos cerrados (en dispositivo), todos con la misma
/// orientación, para rellenar con la regla nonzero. Devuelve el factor de tinta (1, o la fracción
/// de guion si el patrón de guiones es menor que un píxel y se promedia).
pub fn strokePath(gpa: std.mem.Allocator, path: *const Path, m: Matrix, style: StrokeStyle, out: *Edges) !f64 {
    const sc = m.maxScale();
    if (!(sc > 0) or !std.math.isFinite(sc)) return 1;
    var hw = style.width * 0.5;
    // Ancho 0: la línea más fina que se pueda dibujar (1 píxel).
    if (style.width <= 0) hw = 0.5 / sc;
    // Trazos finos (< 0,5 px): tolerancia más estricta para conservar la longitud real de curvas
    // cerradas muy reducidas (p. ej. rosetas en texturas de grupo).
    const flat_dev: f64 = if (hw * sc < 0.25) @min(0.03, style.flat_tol) else style.flat_tol;
    const tol = flat_dev / sc;
    var ink: f64 = 1;
    var dash = style.dash;
    if (dash.len > 0) {
        var period: f64 = 0;
        var on: f64 = 0;
        var neg = false;
        for (dash, 0..) |d, i| {
            if (d < 0) neg = true;
            period += d;
            if (i % 2 == 0) on += d;
        }
        if (dash.len % 2 == 1) {
            period *= 2;
            on = period / 2;
        }
        if (neg or period <= 0 or !std.math.isFinite(period)) {
            dash = &.{};
        } else if (period * m.scale() < 1.0) {
            // Guiones más pequeños que un píxel: en subtrayectos largos se ve su tono medio;
            // pero si muchos subtrayectos son cortos (< 8 periodos), cada subtrayecto reinicia
            // la fase del guion (ISO 32000-1 §8.4.3.6) y promediar on/periodo aclara de más
            // (p. ej. tramos más cortos que el primer guion se pintan enteros, no al 50 %).
            const avg_ok = blk: {
                // Primer tramo inicial del patrón según dash_phase: los subpaths más cortos que
                // `remain0` no producen ninguna transición de guion (0 cortes en Stroker.dashed).
                const n_steps: usize = if (dash.len % 2 == 1) dash.len * 2 else dash.len;
                const raw_phase = if (std.math.isFinite(style.dash_phase)) style.dash_phase else 0;
                var phase = @mod(raw_phase, period);
                if (!std.math.isFinite(phase) or phase < 0 or phase >= period) phase = 0;
                var d_idx: usize = 0;
                var d_on = true;
                var init_it: usize = 0;
                while (init_it < n_steps) : (init_it += 1) {
                    const seg = dash[d_idx % dash.len];
                    if (phase < seg or (d_on and phase == 0)) break;
                    phase -= seg;
                    d_idx += 1;
                    d_on = !d_on;
                }
                const remain0 = @max(0.0, dash[d_idx % dash.len] - phase);
                const eps = 1e-9 * period;
                const n_steps_f: f64 = @floatFromInt(n_steps);

                const pts = path.pts.items;
                var pi: usize = 0;
                var cur: [2]f64 = .{ 0, 0 };
                var start: [2]f64 = .{ 0, 0 };
                var sub_len: f64 = 0;
                var total_len: f64 = 0;
                var short_len: f64 = 0;
                var est_transitions: f64 = 0;
                var has_sub = false;
                const thresh = 8.0 * period;
                for (path.verbs.items) |v| switch (v) {
                    .move => {
                        if (has_sub) {
                            total_len += sub_len;
                            if (sub_len < thresh) short_len += sub_len;
                            if (sub_len > remain0 + eps) {
                                est_transitions += @ceil((sub_len - remain0) / period) * n_steps_f;
                            }
                        }
                        cur = pts[pi];
                        start = cur;
                        sub_len = 0;
                        has_sub = true;
                        pi += 1;
                    },
                    .line => {
                        const q = pts[pi];
                        pi += 1;
                        sub_len += dist(cur, q);
                        cur = q;
                        has_sub = true;
                    },
                    .curve => {
                        const p1 = pts[pi];
                        const p2 = pts[pi + 1];
                        const p3 = pts[pi + 2];
                        pi += 3;
                        sub_len += dist(cur, p1) + dist(p1, p2) + dist(p2, p3);
                        cur = p3;
                        has_sub = true;
                    },
                    .close => {
                        if (has_sub) {
                            sub_len += dist(cur, start);
                            total_len += sub_len;
                            if (sub_len < thresh) short_len += sub_len;
                            if (sub_len > remain0 + eps) {
                                est_transitions += @ceil((sub_len - remain0) / period) * n_steps_f;
                            }
                            sub_len = 0;
                            has_sub = false;
                        }
                        cur = start;
                    },
                };
                if (has_sub) {
                    total_len += sub_len;
                    if (sub_len < thresh) short_len += sub_len;
                    if (sub_len > remain0 + eps) {
                        est_transitions += @ceil((sub_len - remain0) / period) * n_steps_f;
                    }
                }
                if (!(total_len > 0) or !std.math.isFinite(total_len)) break :blk true;
                if (short_len > 0.05 * total_len and est_transitions <= 1_500_000.0) break :blk false;
                break :blk true;
            };
            if (avg_ok) {
                if (style.cap == .butt) {
                    ink = on / period;
                } else {
                    const reps: usize = if (dash.len % 2 == 1) 2 else 1;
                    var bare: f64 = 0;
                    for (0..dash.len * reps) |i| {
                        if (i % 2 == 1) bare += @max(0, dash[i % dash.len] - 2 * hw);
                    }
                    ink = 1 - bare / period;
                }
                dash = &.{};
            }
        }
    }
    const thin = hw * sc < 0.1 and !(dash.len > 0 and style.cap == .round);
    const nverbs = path.verbs.items.len;
    if (nverbs >= 8192 and parallel.threadCount() > 1) {
        const MAX_CHUNKS = 32;
        const nwant: usize = @min(MAX_CHUNKS, parallel.threadCount() * 2);
        const target = @max(@as(usize, 2048), nverbs / nwant);
        const Slice = struct { v0: usize, v1: usize, p0: usize };
        var slices: [MAX_CHUNKS]Slice = undefined;
        var ns: usize = 0;
        var v0: usize = 0;
        var p0: usize = 0;
        var pi: usize = 0;
        for (path.verbs.items, 0..) |v, vi| {
            if (v == .move and vi > v0 and vi - v0 >= target and ns + 1 < nwant) {
                slices[ns] = .{ .v0 = v0, .v1 = vi, .p0 = p0 };
                ns += 1;
                v0 = vi;
                p0 = pi;
            }
            pi += switch (v) {
                .move, .line => 1,
                .curve => 3,
                .close => 0,
            };
        }
        slices[ns] = .{ .v0 = v0, .v1 = nverbs, .p0 = p0 };
        ns += 1;
        if (ns >= 2) {
            const hg = @import("../heap.zig").gpa;
            var outs: [MAX_CHUNKS]Edges = [_]Edges{.{}} ** MAX_CHUNKS;
            defer for (outs[0..ns]) |*e| e.deinit(hg);
            const Job = struct {
                path: *const Path,
                slices: []const Slice,
                outs: []Edges,
                m: Matrix,
                hw: f64,
                style: StrokeStyle,
                tol: f64,
                dash: []const f64,
                thin: bool,
                dash_budget: std.atomic.Value(usize) = .init(2_000_000),
                failed: std.atomic.Value(bool) = .init(false),
                fn run(j: *@This(), idx: usize) void {
                    const sl = j.slices[idx];
                    const hga = @import("../heap.zig").gpa;
                    var st = Stroker{
                        .gpa = hga,
                        .m = j.m,
                        .hw = j.hw,
                        .style = j.style,
                        .out = &j.outs[idx],
                        .tol = j.tol,
                        .dash = j.dash,
                        .thin = j.thin,
                        .dash_left = 0,
                        .dash_budget = &j.dash_budget,
                    };
                    st.runRange(j.path, sl.v0, sl.v1, sl.p0) catch {
                        j.failed.store(true, .monotonic);
                    };
                }
            };
            var job = Job{
                .path = path,
                .slices = slices[0..ns],
                .outs = outs[0..ns],
                .m = m,
                .hw = hw,
                .style = style,
                .tol = tol,
                .dash = dash,
                .thin = thin,
            };
            parallel.forEach(ns, &job, Job.run);
            if (job.failed.load(.monotonic)) return error.OutOfMemory;
            var total_lines: usize = 0;
            for (outs[0..ns]) |*e| total_lines += e.lines.items.len;
            try out.lines.ensureUnusedCapacity(gpa, total_lines);
            for (outs[0..ns]) |*e| {
                if (e.lines.items.len > 0) {
                    out.lines.appendSliceAssumeCapacity(e.lines.items);
                    out.minx = @min(out.minx, e.minx);
                    out.miny = @min(out.miny, e.miny);
                    out.maxx = @max(out.maxx, e.maxx);
                    out.maxy = @max(out.maxy, e.maxy);
                }
                out.subpaths +|= e.subpaths;
                out.abs_area += e.abs_area;
                out.pos_area += e.pos_area;
                out.neg_area += e.neg_area;
                out.perim += e.perim;
            }
            return ink;
        }
    }
    var st = Stroker{ .gpa = gpa, .m = m, .hw = hw, .style = style, .out = out, .tol = tol, .dash = dash, .thin = thin };
    try st.run(path);
    return ink;
}

const Stroker = struct {
    gpa: std.mem.Allocator,
    m: Matrix,
    hw: f64,
    style: StrokeStyle,
    out: *Edges,
    tol: f64,
    dash: []const f64,
    poly: std.ArrayList([2]f64) = .empty,
    buf: std.ArrayList([2]f64) = .empty,
    cur: std.ArrayList([2]f64) = .empty,
    sign: f64 = 1,
    /// trazo mucho más fino que un píxel: uniones y extremos no se ven (área ~ ancho²)
    thin: bool = false,
    /// presupuesto global de guiones en todo el path (evita N subpaths × 2M guiones)
    dash_left: usize = 2_000_000,
    dash_budget: ?*std.atomic.Value(usize) = null,
    /// deduplicación global de tramos/uniones en trazos grandes con subtrayectos repetidos
    dedup_path: bool = false,
    seen_seg: std.AutoHashMapUnmanaged([4]u64, void) = .empty,
    seen_join: std.AutoHashMapUnmanaged([6]u64, void) = .empty,

    fn takeDashBudget(s: *Stroker) bool {
        if (s.dash_left > 0) return true;
        const b = s.dash_budget orelse return false;
        var cur_b = b.load(.monotonic);
        while (cur_b > 0) {
            const take = @min(cur_b, @as(usize, 1024));
            if (b.cmpxchgWeak(cur_b, cur_b - take, .monotonic, .monotonic)) |actual| {
                cur_b = actual;
            } else {
                s.dash_left = take;
                return true;
            }
        }
        return false;
    }

    fn run(s: *Stroker, path: *const Path) !void {
        return s.runRange(path, 0, path.verbs.items.len, 0);
    }

    fn runRange(s: *Stroker, path: *const Path, v0: usize, v1: usize, p0_in: usize) !void {
        defer s.poly.deinit(s.gpa);
        defer s.buf.deinit(s.gpa);
        defer s.cur.deinit(s.gpa);
        defer s.seen_seg.deinit(s.gpa);
        defer s.seen_join.deinit(s.gpa);
        s.dedup_path = (v1 - v0) >= 512;
        s.sign = if (s.m.det() < 0) -1 else 1;
        var pts: std.ArrayList([2]f64) = .empty;
        defer pts.deinit(s.gpa);
        const p = path.pts.items;
        var pi: usize = p0_in;
        var closed = false;
        for (path.verbs.items[v0..v1]) |v| {
            switch (v) {
                .move => {
                    try s.subpath(pts.items, closed);
                    pts.clearRetainingCapacity();
                    closed = false;
                    try pts.append(s.gpa, p[pi]);
                    pi += 1;
                },
                .line => {
                    try pts.append(s.gpa, p[pi]);
                    pi += 1;
                },
                .curve => {
                    const p0 = if (pts.items.len > 0) pts.items[pts.items.len - 1] else p[pi];
                    try flattenCubicUser(s.gpa, &pts, p0, p[pi], p[pi + 1], p[pi + 2], s.tol);
                    pi += 3;
                },
                .close => {
                    closed = true;
                    try s.subpath(pts.items, closed);
                    const start = if (pts.items.len > 0) pts.items[0] else .{ 0, 0 };
                    pts.clearRetainingCapacity();
                    try pts.append(s.gpa, start);
                    closed = false;
                },
            }
        }
        try s.subpath(pts.items, closed);
    }

    fn subpath(s: *Stroker, raw: []const [2]f64, closed: bool) !void {
        if (raw.len == 0) return;
        // quitar puntos repetidos (reutilizando `s.buf` sin reservar por subpath)
        s.buf.clearRetainingCapacity();
        for (raw) |q| {
            if (s.buf.items.len == 0 or !samePt(s.buf.items[s.buf.items.len - 1], q)) try s.buf.append(s.gpa, q);
        }
        var pts = s.buf.items;
        if (closed and pts.len > 1 and samePt(pts[0], pts[pts.len - 1])) pts = pts[0 .. pts.len - 1];
        if (pts.len == 1) {
            // Punto aislado: con extremo redondo o cuadrado se dibuja.
            if (raw.len >= 2 or closed) try s.dotCap(pts[0]);
            return;
        }
        if (pts.len < 2) return;
        if (s.dash.len > 0) return s.dashed(pts, closed);
        try s.polyline(pts, closed);
    }

    fn dashed(s: *Stroker, pts: []const [2]f64, closed: bool) !void {
        if (!s.takeDashBudget()) return;
        const d = s.dash;
        var total: f64 = 0;
        for (d) |x| total += x;
        if (d.len % 2 == 1) total *= 2;
        if (!(total > 0) or !std.math.isFinite(total)) return;
        var idx: usize = 0;
        const raw_phase = if (std.math.isFinite(s.style.dash_phase)) s.style.dash_phase else 0;
        var phase = @mod(raw_phase, total);
        if (!std.math.isFinite(phase) or phase < 0 or phase >= total) phase = 0;
        var on = true;
        // posición inicial dentro del patrón (acotada: la precisión float puede hacer phase - seg == phase)
        const max_init = d.len * 2;
        var init_iters: usize = 0;
        while (init_iters < max_init) : (init_iters += 1) {
            const seg = d[idx % d.len];
            // (un guion de longitud 0 justo al empezar también se pinta: es un punto)
            if (phase < seg or (on and phase == 0)) break;
            phase -= seg;
            idx += 1;
            on = !on;
        }
        var remain = @max(0.0, d[idx % d.len] - phase);
        s.cur.clearRetainingCapacity();
        const cur = &s.cur;
        const n = if (closed) pts.len + 1 else pts.len;
        if (on) try cur.append(s.gpa, pts[0]);
        // zona donde un guion, con sus remates y uniones, puede dejar tinta
        const view: ?geom.Rect = if (s.style.view) |v| blk: {
            const ml = if (std.math.isFinite(s.style.miter_limit)) std.math.clamp(s.style.miter_limit, 2.0, 1000.0) else 10.0;
            const g_raw = s.hw * s.m.maxScale() * ml + 1;
            const g = if (std.math.isFinite(g_raw)) @min(g_raw, 1e6) else 1e6;
            const r = v.toRect();
            break :blk .{ .x0 = r.x0 - g, .y0 = r.y0 - g, .x1 = r.x1 + g, .y1 = r.y1 + g };
        } else null;
        const eps_tail = 1e-12 * total;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            var a = pts[i - 1];
            const b = pts[i % pts.len];
            var len = dist(a, b);
            if (!std.math.isFinite(len)) continue;
            while (len > remain + (if (remain > 0) eps_tail else 0.0)) {
                if (!on and len > 4 * total) if (view) |v| {
                    const skip = @floor(s.hidden(a, b, v) * len / total - 2) * total;
                    if (skip > 0 and std.math.isFinite(skip)) {
                        const t = skip / len;
                        a = .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                        len -= skip;
                        continue;
                    }
                };
                const t = remain / len;
                const q = [2]f64{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                if (on) {
                    try cur.append(s.gpa, q);
                    if (s.style.cap == .square and cur.items.len == 2 and samePt(cur.items[0], q)) {
                        // guion de longitud 0: el cuadrado sigue la dirección de la línea
                        const u = unit(pts[i - 1], b);
                        const e0 = [2]f64{ q[0] - u[0] * s.hw, q[1] - u[1] * s.hw };
                        const e1 = [2]f64{ q[0] + u[0] * s.hw, q[1] + u[1] * s.hw };
                        try s.segQuad(e0, e1, e0, e1);
                    } else try s.polyline(cur.items, false);
                    cur.clearRetainingCapacity();
                } else {
                    try cur.append(s.gpa, q);
                }
                on = !on;
                len -= remain;
                a = q;
                idx += 1;
                remain = d[idx % d.len];
                s.dash_left -= 1;
                if (s.dash_left == 0 and !s.takeDashBudget()) return; // patrón degenerado
            }
            remain = @max(0.0, remain - len);
            if (on) try cur.append(s.gpa, b);
        }
        if (on and cur.items.len >= 2) try s.polyline(cur.items, false);
    }

    /// Qué parte del segmento, desde `a`, queda fuera de `v` antes de entrar (1: no entra).
    fn hidden(s: *const Stroker, a: [2]f64, b: [2]f64, v: geom.Rect) f64 {
        const p = s.m.apply(a[0], a[1]);
        const q = s.m.apply(b[0], b[1]);
        var t0: f64 = 0;
        var t1: f64 = 1;
        inline for (.{ .{ p[0], q[0], v.x0, v.x1 }, .{ p[1], q[1], v.y0, v.y1 } }) |e| {
            const dd = e[1] - e[0];
            if (dd == 0) {
                if (e[0] < e[2] or e[0] > e[3]) return 1;
            } else {
                const u = (e[2] - e[0]) / dd;
                const w = (e[3] - e[0]) / dd;
                t0 = @max(t0, @min(u, w));
                t1 = @min(t1, @max(u, w));
            }
        }
        if (!std.math.isFinite(t0) or !std.math.isFinite(t1)) return 0;
        return if (t0 > t1) 1 else t0;
    }

    inline fn f64Key(v: f64) u64 {
        return if (v == 0.0) 0 else @bitCast(v);
    }

    inline fn segKey(a: [2]f64, b: [2]f64) [4]u64 {
        const ax = f64Key(a[0]);
        const ay = f64Key(a[1]);
        const bx = f64Key(b[0]);
        const by = f64Key(b[1]);
        return if (ax < bx or (ax == bx and ay <= by)) .{ ax, ay, bx, by } else .{ bx, by, ax, ay };
    }

    inline fn joinKey(prev: [2]f64, p: [2]f64, next: [2]f64) [6]u64 {
        const px = f64Key(p[0]);
        const py = f64Key(p[1]);
        const ax = f64Key(prev[0]);
        const ay = f64Key(prev[1]);
        const bx = f64Key(next[0]);
        const by = f64Key(next[1]);
        return if (ax < bx or (ax == bx and ay <= by)) .{ px, py, ax, ay, bx, by } else .{ px, py, bx, by, ax, ay };
    }

    fn polyline(s: *Stroker, pts: []const [2]f64, closed: bool) !void {
        const n = pts.len;
        if (n < 2) {
            if (n == 1) try s.dotCap(pts[0]);
            return;
        }
        // (una línea cerrada de dos puntos vuelve por donde fue: un solo rectángulo, y en las puntas, uniones)
        const nseg = if (closed and n > 2) n else n - 1;
        // En trazos largos con idas y vueltas o subtrayectos repetidos, deduplicar tramos y uniones
        // idénticas evita multiplicar aristas y deriva numérica sin alterar la unión geométrica del trazo.
        const dedup = s.dedup_path or nseg >= 256;
        var any_seg_drawn = false;
        var k: usize = 0;
        while (k < nseg) : (k += 1) {
            const a = pts[k];
            const b = pts[(k + 1) % n];
            var a2 = a;
            var b2 = b;
            if (!closed and s.style.cap == .square) {
                const dir = unit(a, b);
                if (k == 0) a2 = .{ a[0] - dir[0] * s.hw, a[1] - dir[1] * s.hw };
                if (k == nseg - 1) b2 = .{ b[0] + dir[0] * s.hw, b[1] + dir[1] * s.hw };
            }
            if (dedup) {
                const kseg = segKey(a2, b2);
                if (s.seen_seg.count() < 65536) {
                    const gop = s.seen_seg.getOrPut(s.gpa, kseg) catch null;
                    if (gop != null and gop.?.found_existing) continue;
                } else if (s.seen_seg.contains(kseg)) {
                    continue;
                }
            }
            any_seg_drawn = true;
            try s.segQuad(a2, b2, a, b);
        }
        if (s.thin) return;
        // uniones
        const first_join: usize = if (closed) 0 else 1;
        const last_join: usize = if (closed) n else n - 1;
        var j = first_join;
        while (j < last_join) : (j += 1) {
            const p = pts[j];
            const prev = pts[(j + n - 1) % n];
            const next = pts[(j + 1) % n];
            if (dedup) {
                const kjoin = joinKey(prev, p, next);
                if (s.seen_join.count() < 65536) {
                    const gop = s.seen_join.getOrPut(s.gpa, kjoin) catch null;
                    if (gop != null and gop.?.found_existing) continue;
                } else if (s.seen_join.contains(kjoin)) {
                    continue;
                }
            }
            try s.join(prev, p, next);
        }
        if (!closed and s.style.cap == .round and (!dedup or any_seg_drawn)) {
            try s.circle(pts[0]);
            try s.circle(pts[n - 1]);
        }
    }

    fn segQuad(s: *Stroker, a: [2]f64, b: [2]f64, oa: [2]f64, ob: [2]f64) !void {
        _ = oa;
        _ = ob;
        const u = unit(a, b);
        const nx = -u[1] * s.hw;
        const ny = u[0] * s.hw;
        try s.emitPoly(&.{ .{ a[0] + nx, a[1] + ny }, .{ b[0] + nx, b[1] + ny }, .{ b[0] - nx, b[1] - ny }, .{ a[0] - nx, a[1] - ny } });
    }

    fn join(s: *Stroker, prev: [2]f64, p: [2]f64, next: [2]f64) !void {
        const ua = unit(prev, p);
        const ub = unit(p, next);
        const cross = ua[0] * ub[1] - ua[1] * ub[0];
        const dot = ua[0] * ub[0] + ua[1] * ub[1];
        if (@abs(cross) < 1e-12 and dot > 0) return; // colineales
        // lado exterior (ISO 32000-1 Tabla 55: también en round join, solo el arco exterior
        // entre los bordes de ambos tramos, sin sobresalir por detrás de un remate a tope)
        const sgn: f64 = if (cross > 0) -1 else 1;
        const n0 = [2]f64{ -ua[1] * s.hw * sgn, ua[0] * s.hw * sgn };
        const n1 = [2]f64{ -ub[1] * s.hw * sgn, ub[0] * s.hw * sgn };
        const a = [2]f64{ p[0] + n0[0], p[1] + n0[1] };
        const b = [2]f64{ p[0] + n1[0], p[1] + n1[1] };
        if (s.style.join == .round) {
            const sweep_abs = std.math.atan2(@abs(cross), dot);
            const a0 = std.math.atan2(n0[1], n0[0]);
            if (!std.math.isFinite(sweep_abs) or !(sweep_abs > 0) or !std.math.isFinite(a0)) return;
            const sweep = -sgn * sweep_abs;
            const rdev = s.hw * s.m.maxScale();
            const step = std.math.acos(std.math.clamp(1.0 - s.style.flat_tol / @max(rdev, 1e-9), -1.0, 1.0));
            const est = @ceil(sweep_abs / @max(2.0 * step, 1e-6));
            const nseg: usize = if (rdev < 0.5 or !std.math.isFinite(est)) 2 else @intFromFloat(std.math.clamp(est, 2.0, 64.0));
            s.poly.clearRetainingCapacity();
            try s.poly.append(s.gpa, p);
            try s.poly.append(s.gpa, a);
            for (1..nseg) |i| {
                const t = a0 + sweep * (@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(nseg)));
                try s.poly.append(s.gpa, .{ p[0] + @cos(t) * s.hw, p[1] + @sin(t) * s.hw });
            }
            try s.poly.append(s.gpa, b);
            const tmp = try s.gpa.dupe([2]f64, s.poly.items);
            defer s.gpa.free(tmp);
            return s.emitPoly(tmp);
        }
        if (s.style.join == .miter) {
            // ángulo: 1/sin(theta/2) <= miter_limit
            const cos_t = -dot; // ángulo entre segmentos
            const sin_half = @sqrt(@max(0, (1 - cos_t) * 0.5));
            if (sin_half > 0 and 1.0 / sin_half <= s.style.miter_limit) {
                // punto de inglete: intersección de las rectas exteriores
                const bis = [2]f64{ n0[0] + n1[0], n0[1] + n1[1] };
                const bl = @sqrt(bis[0] * bis[0] + bis[1] * bis[1]);
                if (bl > 1e-12) {
                    const ml = s.hw / sin_half;
                    const mp = [2]f64{ p[0] + bis[0] / bl * ml, p[1] + bis[1] / bl * ml };
                    return s.emitPoly(&.{ p, a, mp, b });
                }
            }
        }
        try s.emitPoly(&.{ p, a, b });
    }

    fn dotCap(s: *Stroker, p: [2]f64) !void {
        switch (s.style.cap) {
            .round => try s.circle(p),
            .square, .butt => {},
        }
    }

    fn circle(s: *Stroker, p: [2]f64) !void {
        const rdev = s.hw * s.m.maxScale();
        var n: usize = @intFromFloat(std.math.clamp(@ceil(std.math.pi / std.math.acos(std.math.clamp(1 - s.style.flat_tol / @max(rdev, 1e-9), -1, 1))), 4, 128));
        if (rdev < 0.5) n = 4;
        s.poly.clearRetainingCapacity();
        for (0..n) |i| {
            const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            try s.poly.append(s.gpa, .{ p[0] + @cos(t) * s.hw, p[1] + @sin(t) * s.hw });
        }
        const tmp = try s.gpa.dupe([2]f64, s.poly.items);
        defer s.gpa.free(tmp);
        try s.emitPoly(tmp);
    }

    /// Emite un polígono cerrado transformado, con orientación positiva en dispositivo.
    fn emitPoly(s: *Stroker, poly: []const [2]f64) !void {
        var area: f64 = 0;
        for (poly, 0..) |a, i| {
            const b = poly[(i + 1) % poly.len];
            area += a[0] * b[1] - b[0] * a[1];
        }
        const rev = (area * s.sign) < 0;
        var b = EdgeBuilder{ .e = s.out, .gpa = s.gpa };
        const n = poly.len;
        for (0..n) |k| {
            const q = poly[if (rev) n - 1 - k else k];
            const d = s.m.apply(q[0], q[1]);
            if (k == 0) try b.moveTo(d[0], d[1]) else try b.lineTo(d[0], d[1]);
        }
        try b.finish();
    }
};

inline fn samePt(a: [2]f64, b: [2]f64) bool {
    return a[0] == b[0] and a[1] == b[1];
}
inline fn dist(a: [2]f64, b: [2]f64) f64 {
    return @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
}
inline fn unit(a: [2]f64, b: [2]f64) [2]f64 {
    const l = dist(a, b);
    if (l == 0) return .{ 1, 0 };
    return .{ (b[0] - a[0]) / l, (b[1] - a[1]) / l };
}

pub fn flattenCubicUser(gpa: std.mem.Allocator, out: *std.ArrayList([2]f64), q0: [2]f64, q1: [2]f64, q2: [2]f64, q3: [2]f64, tol: f64) !void {
    // Copias explícitas: los parámetros pueden llegar por referencia y apuntar dentro de `out`,
    // que se realoja al crecer.
    const x0 = q0[0];
    const y0 = q0[1];
    const x1 = q1[0];
    const y1 = q1[1];
    const x2 = q2[0];
    const y2 = q2[1];
    const x3 = q3[0];
    const y3 = q3[1];
    const ddx = @max(@abs(x0 - 2 * x1 + x2), @abs(x1 - 2 * x2 + x3));
    const ddy = @max(@abs(y0 - 2 * y1 + y2), @abs(y1 - 2 * y2 + y3));
    const dd = @sqrt(ddx * ddx + ddy * ddy);
    const n: usize = if (!std.math.isFinite(dd) or !(dd > 0) or !(tol > 0)) 1 else @max(1, @as(usize, @intFromFloat(@min(@ceil(@sqrt(0.75 * dd / tol)), 500))));
    try out.ensureUnusedCapacity(gpa, n);
    const inv = 1.0 / @as(f64, @floatFromInt(n));
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) * inv;
        const mt = 1 - t;
        const a = mt * mt * mt;
        const b = 3 * mt * mt * t;
        const c = 3 * mt * t * t;
        const d = t * t * t;
        out.appendAssumeCapacity(.{ a * x0 + b * x1 + c * x2 + d * x3, a * y0 + b * y1 + c * y2 + d * y3 });
    }
}

test "fill rect simple" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    try p.rect(gpa, 20, 20, 160, 160);
    var e = Edges{};
    defer e.deinit(gpa);
    try flattenPath(gpa, &p, .{ .a = 0.5, .d = -0.5, .f = 100 }, &e);
    const Sink = struct {
        n: *usize,
        sum: *f64,
        pub fn span(s: *const @This(), y: i32, x0: i32, cov: []const f32) void {
            _ = y;
            _ = x0;
            s.n.* += 1;
            for (cov) |c| s.sum.* += c;
        }
    };
    var n: usize = 0;
    var sum: f64 = 0;
    const sink = Sink{ .n = &n, .sum = &sum };
    try fill(gpa, &e, .nonzero, .normal, .{ .x1 = 100, .y1 = 100 }, &sink);
    try std.testing.expect(sum > 6000);
}

/// Trazo mucho más fino que un píxel: cada tramo deja en los píxeles que cruza tinta igual a
/// ancho × longitud (en trozos de medio píxel), sin construir polígonos. La cobertura se entrega por
/// filas al `sink`: la tinta, que es el área exacta mientras el trazado no se pise; en los trazados
/// enormes, donde los tramos se cruzan en casi cada píxel, la estimada con thinFinish.
/// Trazados enormes: por bandas de filas en paralelo. Cada banda recorre los tramos en el mismo
/// orden y solo suma lo que cae en sus filas, así que cada píxel acumula exactamente lo mismo.
/// Estadísticas de orientación de segmentos (armónico 2θ, sin trigonometría): distingue
/// tramas paralelas (una sola orientación, que no se cruzan entre sí y deben sumar su tinta
/// hasta 1) de cuadrículas cruzadas o marañas donde los tramos se pisan en cada píxel.
pub const DirStats = struct {
    len: f64 = 0,
    c2: f64 = 0,
    s2: f64 = 0,
    cur: [2]f64 = .{ 0, 0 },
    start: [2]f64 = .{ 0, 0 },

    pub inline fn addSeg(d: *DirStats, dx: f64, dy: f64) void {
        const l2 = dx * dx + dy * dy;
        if (!(l2 > 0) or !std.math.isFinite(l2)) return;
        const l = @sqrt(l2);
        const inv = 1.0 / l2;
        const cos2 = (dx * dx - dy * dy) * inv;
        const sin2 = (2.0 * dx * dy) * inv;
        d.len += l;
        d.c2 += l * cos2;
        d.s2 += l * sin2;
    }

    pub fn addPath(d: *DirStats, path: *const Path, m: Matrix) void {
        const pts = path.pts.items;
        var pi: usize = 0;
        for (path.verbs.items) |v| switch (v) {
            .move => {
                d.cur = m.apply(pts[pi][0], pts[pi][1]);
                d.start = d.cur;
                pi += 1;
            },
            .line => {
                const q = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                d.addSeg(q[0] - d.cur[0], q[1] - d.cur[1]);
                d.cur = q;
            },
            .curve => {
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                d.addSeg(p3[0] - d.cur[0], p3[1] - d.cur[1]);
                d.cur = p3;
            },
            .close => {
                d.addSeg(d.start[0] - d.cur[0], d.start[1] - d.cur[1]);
                d.cur = d.start;
            },
        };
    }

    pub fn isHatch(d: DirStats) bool {
        if (!(d.len > 0)) return false;
        const r2 = std.math.hypot(d.c2, d.s2) / d.len;
        return r2 >= 0.85;
    }
};

pub fn thinStroke(gpa: std.mem.Allocator, path: *const Path, m: Matrix, w_dev: f64, cap: Cap, region_in: IRect, sink: anytype) !void {
    if (path.pts.items.len == 0) return;
    // solo la caja del trazado (con margen): los tramos no salen de ella, y así no se borra ni se
    // recorre el lienzo entero por un trazo pequeño
    // (margen en coma flotante: una recta horizontal o vertical tiene caja de grosor nulo)
    const db = m.transformRect(path.bounds());
    const region = region_in.intersect(IRect.fromRect(.{ .x0 = db.x0 - 2, .y0 = db.y0 - 2, .x1 = db.x1 + 2, .y1 = db.y1 + 2 }));
    if (region.isEmpty()) return;
    const w = region.w();
    const h = region.h();
    const nverbs = path.verbs.items.len;
    // Trazos finos dispersos en lienzos grandes (p. ej. líneas diagonales a 4000×4000 px):
    // acumular muestras en una lista compacta (~100 KB) evita reservar y poner a cero 64 MB.
    if (nverbs < THIN_PAR_MIN and w * h > 65536) {
        if (try thinStrokeSparse(gpa, path, m, w_dev, cap, region, sink)) return;
    }
    const acc = try gpa.alloc(f32, w * h);
    defer gpa.free(acc);
    if (w * h >= (1 << 18) and parallel.threadCount() > 1) {
        const CH: usize = 1 << 16;
        const ZJob = struct {
            buf: []f32,
            fn run(j: *const @This(), ci: usize) void {
                const a = ci * CH;
                const b = @min(j.buf.len, a + CH);
                @memset(j.buf[a..b], 0);
            }
        };
        const zjob = ZJob{ .buf = acc };
        parallel.forEach((acc.len + CH - 1) / CH, &zjob, ZJob.run);
    } else @memset(acc, 0);
    const rows = try gpa.alloc(u8, h);
    defer gpa.free(rows);
    @memset(rows, 0);
    const base = ThinAcc{ .acc = acc, .rows = rows, .w = w, .h = h, .x0 = @floatFromInt(region.x0), .y0 = @floatFromInt(region.y0), .wd = w_dev, .cap = cap, .band_lo = 0, .band_hi = @floatFromInt(h) };
    const crowded = blk: {
        if (nverbs < THIN_PAR_MIN) break :blk false;
        var ds = DirStats{};
        ds.addPath(path, m);
        break :blk !ds.isHatch();
    };
    if (nverbs < THIN_PAR_MIN or parallel.threadCount() < 2 or h < 2 * THIN_BH) {
        var t = base;
        const st_end = thinWalk(&t, path, m, .{}, nverbs, null);
        if (st_end.saw_zero and !st_end.has_seg) t.dot(st_end.cur[0], st_end.cur[1]);
        thinFinish(gpa, &t, region, sink, 0, h, crowded) catch |e| return e;
        return;
    }
    // trozos del trazado con su estado inicial y su extensión vertical (dispositivo, local)
    const nch = (nverbs + THIN_CHUNK - 1) / THIN_CHUNK;
    const chunks = try gpa.alloc(ThinChunk, nch);
    defer gpa.free(chunks);
    {
        var st = ThinChunk{};
        for (0..nch) |k| {
            st.v0 = k * THIN_CHUNK;
            chunks[k] = st;
            var t = base;
            const end = @min(nverbs, st.v0 + THIN_CHUNK);
            st = thinWalk(&t, path, m, st, end, &chunks[k]);
        }
    }
    const nb = (h + THIN_BH - 1) / THIN_BH;
    const Job = struct {
        base: ThinAcc,
        path: *const Path,
        m: Matrix,
        chunks: []const ThinChunk,
        nverbs: usize,
        fn run(j: *const @This(), bi: usize) void {
            var t = j.base;
            const lo = bi * THIN_BH;
            const hi = @min(t.h, lo + THIN_BH);
            t.band_lo = @floatFromInt(lo);
            t.band_hi = @floatFromInt(hi);
            for (j.chunks, 0..) |ch, ci| {
                // fuera de la banda (con margen de un píxel): nada
                if (ch.yhi - t.y0 < t.band_lo - 1 or ch.ylo - t.y0 >= t.band_hi + 1) continue;
                const st_end = thinWalk(&t, j.path, j.m, ch, @min(j.nverbs, ch.v0 + THIN_CHUNK), null);
                if (ci + 1 == j.chunks.len and st_end.saw_zero and !st_end.has_seg) t.dot(st_end.cur[0], st_end.cur[1]);
            }
        }
    };
    const job = Job{ .base = base, .path = path, .m = m, .chunks = chunks, .nverbs = nverbs };
    parallel.forEach(nb, &job, Job.run);
    // cobertura y composición, también por bandas (cada fila es independiente)
    const Fin = struct {
        gpa: std.mem.Allocator,
        t: *const ThinAcc,
        region: IRect,
        sink: @TypeOf(sink),
        crowded: bool,
        failed: std.atomic.Value(bool) = .init(false),
        fn run(j: *@This(), bi: usize) void {
            const lo = bi * THIN_BH;
            thinFinish(j.gpa, j.t, j.region, j.sink, lo, @min(j.t.h, lo + THIN_BH), j.crowded) catch j.failed.store(true, .monotonic);
        }
    };
    var fin = Fin{ .gpa = @import("../heap.zig").gpa, .t = &base, .region = region, .sink = sink, .crowded = crowded };
    parallel.forEach(nb, &fin, Fin.run);
    if (fin.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Verbos como mínimo para repartir thinStroke en bandas; tamaño de trozo y de banda.
pub const THIN_PAR_MIN = 16384;

/// Acumulación dispersa para `thinStroke` cuando el lienzo es grande y hay pocos verbos.
/// Agrupa las muestras por fila en O(N + h) preservando el orden original de suma (idéntico bit a bit
/// a la matriz densa) y evita reservar/poner a cero decenas de megabytes. Devuelve `false` si la
/// cantidad de muestras supera el límite y conviene pasar al camino denso.
fn thinStrokeSparse(gpa: std.mem.Allocator, path: *const Path, m: Matrix, w_dev: f64, cap: Cap, region: IRect, sink: anytype) !bool {
    const w = region.w();
    const h = region.h();
    const max_samples: usize = @min(w * h / 4, 524288);
    const Sample = struct { x: u32, y: u32, ink: f32 };
    const Entry = struct { x: u32, ink: f32 };

    const Acc = struct {
        gpa: std.mem.Allocator,
        samples: std.ArrayList(Sample),
        max_samples: usize,
        overflow: bool = false,
        oom: bool = false,
        w: usize,
        h: usize,
        x0: f64,
        y0: f64,
        wd: f64,
        cap: Cap,

        inline fn push(a: *@This(), ix: usize, iy: usize, ink: f32) void {
            if (!(ink > 0) or a.overflow or a.oom) return;
            const ux: u32 = @intCast(ix);
            const uy: u32 = @intCast(iy);
            const items = a.samples.items;
            if (items.len > 0) {
                const last = &items[items.len - 1];
                if (last.x == ux and last.y == uy) {
                    last.ink += ink;
                    return;
                }
            }
            if (items.len >= a.max_samples) {
                a.overflow = true;
                return;
            }
            a.samples.append(a.gpa, .{ .x = ux, .y = uy, .ink = ink }) catch {
                a.oom = true;
            };
        }

        fn dot(a: *@This(), cx: f64, cy: f64) void {
            if (a.cap != .round or !(a.wd > 0) or !std.math.isFinite(a.wd) or !std.math.isFinite(cx) or !std.math.isFinite(cy)) return;
            const rad = a.wd * 0.5;
            const lx = cx - a.x0;
            const ly = cy - a.y0;
            const x_min = lx - rad;
            const x_max = lx + rad;
            const y_min = ly - rad;
            const y_max = ly + rad;
            const wf: f64 = @floatFromInt(a.w);
            const hf: f64 = @floatFromInt(a.h);
            if (x_max <= 0 or y_max <= 0 or x_min >= wf or y_min >= hf) return;
            const ix0: usize = @intFromFloat(@max(0.0, @floor(x_min)));
            const ix1: usize = @intFromFloat(@min(wf - 1.0, @floor(x_max)));
            const iy0: usize = @intFromFloat(@max(0.0, @floor(y_min)));
            const iy1: usize = @intFromFloat(@min(hf - 1.0, @floor(y_max)));
            const area = std.math.pi * rad * rad;
            const inv_d = 1.0 / a.wd;
            var iy = iy0;
            while (iy <= iy1) : (iy += 1) {
                const fy: f64 = @floatFromInt(iy);
                const oy = (@min(fy + 1.0, y_max) - @max(fy, y_min)) * inv_d;
                if (!(oy > 0)) continue;
                var ix = ix0;
                while (ix <= ix1) : (ix += 1) {
                    const fx: f64 = @floatFromInt(ix);
                    const ox = (@min(fx + 1.0, x_max) - @max(fx, x_min)) * inv_d;
                    if (!(ox > 0)) continue;
                    a.push(ix, iy, @floatCast(area * ox * oy));
                    if (a.overflow or a.oom) return;
                }
            }
        }

        fn seg(a: *@This(), ax: f64, ay: f64, bx: f64, by: f64) void {
            if (a.overflow or a.oom) return;
            if (!std.math.isFinite(ax) or !std.math.isFinite(ay) or !std.math.isFinite(bx) or !std.math.isFinite(by)) return;
            const wf: f64 = @floatFromInt(a.w);
            const hf: f64 = @floatFromInt(a.h);
            const ts = clipSegT(ax, ay, bx, by, a.x0, a.y0, a.x0 + wf, a.y0 + hf) orelse return;
            const dx0 = bx - ax;
            const dy0 = by - ay;
            const len0 = @sqrt(dx0 * dx0 + dy0 * dy0);
            if (!(len0 > 0) or !std.math.isFinite(len0)) return;
            if (len0 <= 500_000.0) {
                const nf = @max(@ceil(len0 * 2), 1.0);
                const nn: usize = @intFromFloat(nf);
                const ink: f32 = @floatCast(a.wd * len0 / nf);
                if (!(ink > 0)) return;
                const inv = 1.0 / nf;
                const k0: usize = @intFromFloat(@max(0.0, @floor(ts[0] * nf - 1.0)));
                const k1: usize = @min(nn, @as(usize, @intFromFloat(@ceil(ts[1] * nf + 1.0))));
                var k = k0;
                while (k < k1) : (k += 1) {
                    const tt = (@as(f64, @floatFromInt(k)) + 0.5) * inv;
                    const px = ax + dx0 * tt - a.x0;
                    const py = ay + dy0 * tt - a.y0;
                    if (!(px >= 0 and px < wf and py >= 0 and py < hf)) continue;
                    const ix: usize = @intFromFloat(px);
                    const iy: usize = @intFromFloat(py);
                    a.push(ix, iy, ink);
                    if (a.overflow or a.oom) return;
                }
            } else {
                const cax = ax + dx0 * ts[0];
                const cay = ay + dy0 * ts[0];
                const dx = dx0 * (ts[1] - ts[0]);
                const dy = dy0 * (ts[1] - ts[0]);
                const len = @sqrt(dx * dx + dy * dy);
                if (!(len > 0) or !std.math.isFinite(len)) return;
                const nn: usize = @max(@as(usize, @intFromFloat(@min(@ceil(len * 2), 1e6))), 1);
                const ink: f32 = @floatCast(a.wd * len / @as(f64, @floatFromInt(nn)));
                if (!(ink > 0)) return;
                const inv = 1.0 / @as(f64, @floatFromInt(nn));
                var k: usize = 0;
                while (k < nn) : (k += 1) {
                    const tt = (@as(f64, @floatFromInt(k)) + 0.5) * inv;
                    const px = cax + dx * tt - a.x0;
                    const py = cay + dy * tt - a.y0;
                    if (!(px >= 0 and px < wf and py >= 0 and py < hf)) continue;
                    const ix: usize = @intFromFloat(px);
                    const iy: usize = @intFromFloat(py);
                    a.push(ix, iy, ink);
                    if (a.overflow or a.oom) return;
                }
            }
        }
    };

    var a = Acc{
        .gpa = gpa,
        .samples = .empty,
        .max_samples = max_samples,
        .w = w,
        .h = h,
        .x0 = @floatFromInt(region.x0),
        .y0 = @floatFromInt(region.y0),
        .wd = w_dev,
        .cap = cap,
    };
    defer a.samples.deinit(gpa);

    const pts = path.pts.items;
    var pi: usize = 0;
    var cur: [2]f64 = .{ 0, 0 };
    var start: [2]f64 = .{ 0, 0 };
    var has_seg = false;
    var saw_zero = false;
    for (path.verbs.items) |v| {
        if (a.overflow or a.oom) break;
        switch (v) {
            .move => {
                if (saw_zero and !has_seg) a.dot(cur[0], cur[1]);
                cur = m.apply(pts[pi][0], pts[pi][1]);
                start = cur;
                pi += 1;
                has_seg = false;
                saw_zero = false;
            },
            .line => {
                const q = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                if (q[0] == cur[0] and q[1] == cur[1]) {
                    saw_zero = true;
                } else {
                    has_seg = true;
                    a.seg(cur[0], cur[1], q[0], q[1]);
                }
                cur = q;
            },
            .curve => {
                const p1 = m.apply(pts[pi][0], pts[pi][1]);
                const p2 = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                has_seg = true;
                const est = @sqrt((p1[0] - cur[0]) * (p1[0] - cur[0]) + (p1[1] - cur[1]) * (p1[1] - cur[1])) +
                    @sqrt((p2[0] - p1[0]) * (p2[0] - p1[0]) + (p2[1] - p1[1]) * (p2[1] - p1[1])) +
                    @sqrt((p3[0] - p2[0]) * (p3[0] - p2[0]) + (p3[1] - p2[1]) * (p3[1] - p2[1]));
                const ns: usize = @intFromFloat(std.math.clamp(@ceil(est / 2), 1, 256));
                var prev = cur;
                for (1..ns + 1) |k| {
                    const u = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(ns));
                    const mu = 1 - u;
                    const ca = mu * mu * mu;
                    const cb = 3 * mu * mu * u;
                    const cc = 3 * mu * u * u;
                    const cd = u * u * u;
                    const q = [2]f64{ ca * cur[0] + cb * p1[0] + cc * p2[0] + cd * p3[0], ca * cur[1] + cb * p1[1] + cc * p2[1] + cd * p3[1] };
                    a.seg(prev[0], prev[1], q[0], q[1]);
                    if (a.overflow or a.oom) break;
                    prev = q;
                }
                cur = p3;
            },
            .close => {
                if (cur[0] == start[0] and cur[1] == start[1] and !has_seg) {
                    saw_zero = true;
                } else {
                    has_seg = true;
                    a.seg(cur[0], cur[1], start[0], start[1]);
                }
                cur = start;
            },
        }
    }
    if (!a.overflow and !a.oom and saw_zero and !has_seg) a.dot(cur[0], cur[1]);
    if (a.oom) return error.OutOfMemory;
    if (a.overflow) return false;
    if (a.samples.items.len == 0) return true;

    const counts = try gpa.alloc(u32, h + 1);
    defer gpa.free(counts);
    @memset(counts, 0);
    for (a.samples.items) |s| counts[s.y + 1] += 1;
    for (1..h + 1) |i| counts[i] += counts[i - 1];

    const bucketed = try gpa.alloc(Entry, a.samples.items.len);
    defer gpa.free(bucketed);
    const cur_pos = try gpa.alloc(u32, h);
    defer gpa.free(cur_pos);
    @memcpy(cur_pos, counts[0..h]);
    for (a.samples.items) |s| {
        const idx = cur_pos[s.y];
        bucketed[idx] = .{ .x = s.x, .ink = s.ink };
        cur_pos[s.y] = idx + 1;
    }

    const row_acc = try gpa.alloc(f32, w);
    defer gpa.free(row_acc);
    for (0..h) |y| {
        const lo = counts[y];
        const hi = counts[y + 1];
        if (lo == hi) continue;
        const slice = bucketed[lo..hi];
        var x0: usize = slice[0].x;
        var x1: usize = slice[0].x;
        for (slice[1..]) |e| {
            if (e.x < x0) x0 = e.x;
            if (e.x > x1) x1 = e.x;
        }
        const len = x1 - x0 + 1;
        const buf = row_acc[0..len];
        @memset(buf, 0);
        for (slice) |e| buf[e.x - x0] += e.ink;
        for (buf) |*v| v.* = @min(1.0, v.*);
        sink.span(region.y0 + @as(i32, @intCast(y)), region.x0 + @as(i32, @intCast(x0)), buf);
    }
    return true;
}
/// Recorta el parámetro t ∈ [0, 1] de un segmento (ax,ay)-(bx,by) al rectángulo [x0,x1]×[y0,y1]
/// (Liang-Barsky). Devuelve null si no entra en la caja; si entra, devuelve [t0, t1].
pub inline fn clipSegT(ax: f64, ay: f64, bx: f64, by: f64, x0: f64, y0: f64, x1: f64, y1: f64) ?[2]f64 {
    const dx = bx - ax;
    const dy = by - ay;
    if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return null;
    var t0: f64 = 0.0;
    var t1: f64 = 1.0;
    const checks = [4][2]f64{
        .{ -dx, ax - x0 },
        .{ dx, x1 - ax },
        .{ -dy, ay - y0 },
        .{ dy, y1 - ay },
    };
    inline for (checks) |ch| {
        const p = ch[0];
        const q = ch[1];
        if (!std.math.isFinite(q)) return null;
        if (p == 0.0) {
            if (q < 0.0) return null;
        } else {
            const r = q / p;
            if (!std.math.isFinite(r)) return null;
            if (p < 0.0) {
                if (r > t1) return null;
                if (r > t0) t0 = r;
            } else {
                if (r < t0) return null;
                if (r < t1) t1 = r;
            }
        }
    }
    if (!std.math.isFinite(t0) or !std.math.isFinite(t1) or t1 < t0) return null;
    return .{ std.math.clamp(t0, 0.0, 1.0), std.math.clamp(t1, 0.0, 1.0) };
}

/// Recorta un segmento (ax,ay)-(bx,by) al rectángulo [x0,x1]×[y0,y1] (Liang-Barsky).
/// Devuelve null si no entra en la caja; si entra, devuelve los extremos recortados.
pub inline fn clipSegBox(ax: f64, ay: f64, bx: f64, by: f64, x0: f64, y0: f64, x1: f64, y1: f64) ?[4]f64 {
    const ts = clipSegT(ax, ay, bx, by, x0, y0, x1, y1) orelse return null;
    const dx = bx - ax;
    const dy = by - ay;
    return .{ ax + dx * ts[0], ay + dy * ts[0], ax + dx * ts[1], ay + dy * ts[1] };
}

pub const THIN_CHUNK = 512;
const THIN_BH = 16;

/// Estado del recorrido al empezar un trozo (y, tras recorrerlo, su extensión vertical).
pub const ThinChunk = struct {
    v0: usize = 0,
    pi: usize = 0,
    cur: [2]f64 = .{ 0, 0 },
    start: [2]f64 = .{ 0, 0 },
    has_seg: bool = false,
    saw_zero: bool = false,
    ylo: f64 = std.math.inf(f64),
    yhi: f64 = -std.math.inf(f64),
};

pub const ThinAcc = struct {
    acc: []f32,
    rows: []u8,
    w: usize,
    h: usize,
    x0: f64,
    y0: f64,
    wd: f64,
    cap: Cap = .butt,
    /// filas (locales) que suma este recorrido: [band_lo, band_hi)
    band_lo: f64,
    band_hi: f64,
    /// margen (px) con el que un segmento se da por fuera de esas filas sin mirar sus muestras:
    /// de sobra para el redondeo de las cuentas (quien sabe que las coordenadas son moderadas
    /// puede bajarlo; cada muestra se comprueba luego con su fila exacta)
    seg_mg: f64 = 1,
    /// Punto de longitud cero con terminación redonda (ISO 32000-1 §8.4.3.3).
    pub fn dot(t: *ThinAcc, cx: f64, cy: f64) void {
        t.dotIn(true, cx, cy);
    }
    /// `mark`: anotar las filas tocadas.
    pub fn dotIn(t: *ThinAcc, comptime mark: bool, cx: f64, cy: f64) void {
        if (t.cap != .round or !(t.wd > 0) or !std.math.isFinite(cx) or !std.math.isFinite(cy)) return;
        const rad = t.wd * 0.5;
        const lx = cx - t.x0;
        const ly = cy - t.y0;
        const x_min = lx - rad;
        const x_max = lx + rad;
        const y_min = ly - rad;
        const y_max = ly + rad;
        const wf: f64 = @floatFromInt(t.w);
        const hf: f64 = @floatFromInt(t.h);
        if (x_max <= 0 or y_max <= 0 or x_min >= wf or y_min >= hf) return;
        if (y_max <= t.band_lo or y_min >= t.band_hi) return;
        const ix0: usize = @intFromFloat(@max(0.0, @floor(x_min)));
        const ix1: usize = @intFromFloat(@min(wf - 1.0, @floor(x_max)));
        const iy0: usize = @intFromFloat(@max(t.band_lo, @max(0.0, @floor(y_min))));
        const iy1: usize = @intFromFloat(@min(t.band_hi - 1.0, @min(hf - 1.0, @floor(y_max))));
        const area = std.math.pi * rad * rad;
        const inv_d = 1.0 / t.wd;
        var iy = iy0;
        while (iy <= iy1) : (iy += 1) {
            const fy: f64 = @floatFromInt(iy);
            const oy = (@min(fy + 1.0, y_max) - @max(fy, y_min)) * inv_d;
            if (!(oy > 0)) continue;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const fx: f64 = @floatFromInt(ix);
                const ox = (@min(fx + 1.0, x_max) - @max(fx, x_min)) * inv_d;
                if (!(ox > 0)) continue;
                t.acc[iy * t.w + ix] += @floatCast(area * ox * oy);
                if (mark) t.rows[iy] = 1;
            }
        }
    }
    fn seg(t: *ThinAcc, ax: f64, ay: f64, bx: f64, by: f64) void {
        if (!std.math.isFinite(ax) or !std.math.isFinite(ay) or !std.math.isFinite(bx) or !std.math.isFinite(by)) return;
        // fuera de las filas de este recorrido (con margen): nada
        const ly = @min(ay, by) - t.y0;
        const hy = @max(ay, by) - t.y0;
        if (hy < t.band_lo - t.seg_mg or ly >= t.band_hi + t.seg_mg) return;
        const wf: f64 = @floatFromInt(t.w);
        const hf: f64 = @floatFromInt(t.h);
        const ylo = @max(0.0, t.band_lo);
        const yhi = @min(hf, t.band_hi);
        if (!(yhi > ylo)) return;
        const ts = clipSegT(ax, ay, bx, by, t.x0, t.y0 + ylo, t.x0 + wf, t.y0 + yhi) orelse return;
        const dx0 = bx - ax;
        const dy0 = by - ay;
        const len0 = @sqrt(dx0 * dx0 + dy0 * dy0);
        if (!(len0 > 0) or !std.math.isFinite(len0)) return;
        if (len0 <= 500_000.0) {
            const nf = @max(@ceil(len0 * 2), 1.0);
            const nn: usize = @intFromFloat(nf);
            const ink: f32 = @floatCast(t.wd * len0 / nf);
            const inv = 1.0 / nf;
            const k0: usize = @intFromFloat(@max(0.0, @floor(ts[0] * nf - 1.0)));
            const k1: usize = @min(nn, @as(usize, @intFromFloat(@ceil(ts[1] * nf + 1.0))));
            var k = k0;
            while (k < k1) : (k += 1) {
                const tt = (@as(f64, @floatFromInt(k)) + 0.5) * inv;
                const px = ax + dx0 * tt - t.x0;
                const py = ay + dy0 * tt - t.y0;
                if (px < 0 or py < 0 or px >= wf or py >= hf) continue;
                const ix: usize = @intFromFloat(px);
                const iy: usize = @intFromFloat(py);
                const fy: f64 = @floatFromInt(iy);
                if (fy < t.band_lo or fy >= t.band_hi) continue;
                t.acc[iy * t.w + ix] += ink;
                t.rows[iy] = 1;
            }
        } else {
            const cax = ax + dx0 * ts[0];
            const cay = ay + dy0 * ts[0];
            const dx = dx0 * (ts[1] - ts[0]);
            const dy = dy0 * (ts[1] - ts[0]);
            const len = @sqrt(dx * dx + dy * dy);
            if (!(len > 0) or !std.math.isFinite(len)) return;
            const nn: usize = @max(@as(usize, @intFromFloat(@min(@ceil(len * 2), 1e6))), 1);
            const ink: f32 = @floatCast(t.wd * len / @as(f64, @floatFromInt(nn)));
            const inv = 1.0 / @as(f64, @floatFromInt(nn));
            var k: usize = 0;
            while (k < nn) : (k += 1) {
                const tt = (@as(f64, @floatFromInt(k)) + 0.5) * inv;
                const px = cax + dx * tt - t.x0;
                const py = cay + dy * tt - t.y0;
                if (px < 0 or py < 0 or px >= wf or py >= hf) continue;
                const ix: usize = @intFromFloat(px);
                const iy: usize = @intFromFloat(py);
                const fy: f64 = @floatFromInt(iy);
                if (fy < t.band_lo or fy >= t.band_hi) continue;
                t.acc[iy * t.w + ix] += ink;
                t.rows[iy] = 1;
            }
        }
    }
};

/// Recorre los verbos [st.v0, end) desde el estado `st` y devuelve el estado final. Con
/// `ext`, anota ahí la extensión vertical de los puntos tocados (y no dibuja).
pub fn thinWalk(t: *ThinAcc, path: *const Path, m: Matrix, st: ThinChunk, end: usize, ext: ?*ThinChunk) ThinChunk {
    const pts = path.pts.items;
    var pi = st.pi;
    var cur = st.cur;
    var start = st.start;
    var has_seg = st.has_seg;
    var saw_zero = st.saw_zero;
    var ylo: f64 = cur[1];
    var yhi: f64 = cur[1];
    const draw = ext == null;
    for (path.verbs.items[st.v0..end]) |v| {
        switch (v) {
            .move => {
                if (draw and saw_zero and !has_seg) t.dot(cur[0], cur[1]);
                cur = m.apply(pts[pi][0], pts[pi][1]);
                start = cur;
                pi += 1;
                has_seg = false;
                saw_zero = false;
                ylo = @min(ylo, cur[1]);
                yhi = @max(yhi, cur[1]);
            },
            .line => {
                const q = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                if (q[0] == cur[0] and q[1] == cur[1]) {
                    saw_zero = true;
                } else {
                    has_seg = true;
                    if (draw) t.seg(cur[0], cur[1], q[0], q[1]);
                }
                ylo = @min(ylo, q[1]);
                yhi = @max(yhi, q[1]);
                cur = q;
            },
            .curve => {
                const p1 = m.apply(pts[pi][0], pts[pi][1]);
                const p2 = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                has_seg = true;
                ylo = @min(ylo, @min(p1[1], @min(p2[1], p3[1])));
                yhi = @max(yhi, @max(p1[1], @max(p2[1], p3[1])));
                if (draw) {
                    const est = @sqrt((p1[0] - cur[0]) * (p1[0] - cur[0]) + (p1[1] - cur[1]) * (p1[1] - cur[1])) +
                        @sqrt((p2[0] - p1[0]) * (p2[0] - p1[0]) + (p2[1] - p1[1]) * (p2[1] - p1[1])) +
                        @sqrt((p3[0] - p2[0]) * (p3[0] - p2[0]) + (p3[1] - p2[1]) * (p3[1] - p2[1]));
                    const ns: usize = @intFromFloat(std.math.clamp(@ceil(est / 2), 1, 256));
                    var prev = cur;
                    for (1..ns + 1) |k| {
                        const u = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(ns));
                        const mu = 1 - u;
                        const a = mu * mu * mu;
                        const b = 3 * mu * mu * u;
                        const cc = 3 * mu * u * u;
                        const d = u * u * u;
                        const q = [2]f64{ a * cur[0] + b * p1[0] + cc * p2[0] + d * p3[0], a * cur[1] + b * p1[1] + cc * p2[1] + d * p3[1] };
                        t.seg(prev[0], prev[1], q[0], q[1]);
                        prev = q;
                    }
                }
                cur = p3;
            },
            .close => {
                if (cur[0] == start[0] and cur[1] == start[1] and !has_seg) {
                    saw_zero = true;
                } else {
                    has_seg = true;
                    if (draw) t.seg(cur[0], cur[1], start[0], start[1]);
                }
                ylo = @min(ylo, start[1]);
                yhi = @max(yhi, start[1]);
                cur = start;
            },
        }
    }
    if (ext) |x| {
        // los cierres pueden volver a un inicio de un trozo anterior: se incluye
        x.ylo = @min(ylo, start[1]);
        x.yhi = @max(yhi, start[1]);
    }
    return .{ .v0 = end, .pi = pi, .cur = cur, .start = start, .has_seg = has_seg, .saw_zero = saw_zero };
}

/// Filas [y_lo, y_hi) (locales): cobertura y composición. `crowded`: es una estimación, 1 - exp(-tinta),
/// la de muchos tramos finos cruzados al azar; si no, la tinta tal cual (hasta 1).
pub fn thinFinish(gpa: std.mem.Allocator, t: *const ThinAcc, region: IRect, sink: anytype, y_lo: usize, y_hi: usize, crowded: bool) !void {
    const w = t.w;
    const cov = try gpa.alloc(f32, w);
    defer gpa.free(cov);
    for (y_lo..y_hi) |y| {
        if (t.rows[y] == 0) continue;
        const row = t.acc[y * w ..][0..w];
        var x0: usize = 0;
        while (x0 < w and row[x0] == 0) x0 += 1;
        var x1 = w;
        while (x1 > x0 and row[x1 - 1] == 0) x1 -= 1;
        if (x1 <= x0) continue;
        if (crowded) {
            for (row[x0..x1], 0..) |v, i| cov[i] = 1 - @exp(-v);
        } else {
            for (row[x0..x1], 0..) |v, i| cov[i] = @min(1, v);
        }
        sink.span(region.y0 + @as(i32, @intCast(y)), region.x0 + @as(i32, @intCast(x0)), cov[0 .. x1 - x0]);
    }
}

/// Recorta las aristas a la intersección de semiplanos a·x + b·y + c ≥ 0 (dispositivo) sin
/// cambiar el winding dentro: lo de fuera se lleva en horizontal sobre la recta del borde (cada
/// fila conserva sus cruces a un lado) y, si la recta es horizontal, se descarta.
pub fn clipHalfPlanes(gpa: std.mem.Allocator, src: *const Edges, planes: []const [3]f64, dst: *Edges) !void {
    dst.reset();
    dst.subpaths = src.subpaths;
    dst.abs_area = src.abs_area;
    dst.pos_area = src.pos_area;
    dst.neg_area = src.neg_area;
    dst.perim = 0;
    const Seg = [4]f64;
    var stack: [64]struct { s: Seg, k: usize } = undefined;
    for (src.lines.items) |l| {
        var sp: usize = 1;
        stack[0] = .{ .s = .{ l.x0, l.y0, l.x1, l.y1 }, .k = 0 };
        while (sp > 0) {
            sp -= 1;
            var s = stack[sp].s;
            var k = stack[sp].k;
            var keep = true;
            while (k < planes.len) : (k += 1) {
                const pl = planes[k];
                const s0 = pl[0] * s[0] + pl[1] * s[1] + pl[2];
                const s1 = pl[0] * s[2] + pl[1] * s[3] + pl[2];
                if (s0 >= 0 and s1 >= 0) continue;
                const horiz = @abs(pl[0]) <= 1e-12 * @abs(pl[1]);
                if (horiz) {
                    if (s0 < 0 and s1 < 0) {
                        keep = false;
                        break;
                    }
                    // se corta: queda la parte de dentro
                    const t = s0 / (s0 - s1);
                    const mx = s[0] + (s[2] - s[0]) * t;
                    const my = s[1] + (s[3] - s[1]) * t;
                    if (s0 < 0) {
                        s[0] = mx;
                        s[1] = my;
                    } else {
                        s[2] = mx;
                        s[3] = my;
                    }
                    continue;
                }
                const xl = struct {
                    fn at(p: [3]f64, y: f64) f64 {
                        return -(p[1] * y + p[2]) / p[0];
                    }
                };
                if (s0 < 0 and s1 < 0) {
                    s = .{ xl.at(pl, s[1]), s[1], xl.at(pl, s[3]), s[3] };
                    continue;
                }
                // cruza: la parte de fuera, llevada al borde, sigue por su cuenta
                const t = s0 / (s0 - s1);
                const mx = s[0] + (s[2] - s[0]) * t;
                const my = s[1] + (s[3] - s[1]) * t;
                var out: Seg = undefined;
                if (s0 < 0) {
                    out = .{ xl.at(pl, s[1]), s[1], mx, my };
                    s[0] = mx;
                    s[1] = my;
                } else {
                    out = .{ mx, my, xl.at(pl, s[3]), s[3] };
                    s[2] = mx;
                    s[3] = my;
                }
                if (sp < stack.len) {
                    stack[sp] = .{ .s = out, .k = k + 1 };
                    sp += 1;
                }
            }
            if (!keep) continue;
            const fx0: f32 = @floatCast(s[0]);
            const fy0: f32 = @floatCast(s[1]);
            const fx1: f32 = @floatCast(s[2]);
            const fy1: f32 = @floatCast(s[3]);
            if (fy0 == fy1 or !std.math.isFinite(fx0 + fx1 + fy0 + fy1)) continue;
            dst.minx = @min(dst.minx, @min(fx0, fx1));
            dst.maxx = @max(dst.maxx, @max(fx0, fx1));
            dst.miny = @min(dst.miny, @min(fy0, fy1));
            dst.maxy = @max(dst.maxy, @max(fy0, fy1));
            dst.perim += std.math.hypot(s[2] - s[0], s[3] - s[1]);
            try dst.lines.append(gpa, .{ .x0 = fx0, .y0 = fy0, .x1 = fx1, .y1 = fy1 });
        }
    }
}

test "clipHalfPlanes conserva el winding dentro" {
    const gpa = std.testing.allocator;
    var e = Edges{};
    defer e.deinit(gpa);
    var b = EdgeBuilder{ .e = &e, .gpa = gpa };
    // cuadrado 0..10
    try b.moveTo(0, 0);
    try b.lineTo(10, 0);
    try b.lineTo(10, 10);
    try b.lineTo(0, 10);
    try b.finish();
    var d = Edges{};
    defer d.deinit(gpa);
    // x + y >= 10 (triángulo superior derecho) y y >= 2
    const planes = [_][3]f64{ .{ 1, 1, -10 }, .{ 0, 1, -2 } };
    try clipHalfPlanes(gpa, &e, &planes, &d);
    // winding en varios puntos: recorrido horizontal hacia la izquierda
    const W = struct {
        fn at(ed: *const Edges, x: f64, y: f64) i32 {
            var w: i32 = 0;
            for (ed.lines.items) |l| {
                const ya: f64 = l.y0;
                const yb: f64 = l.y1;
                if ((ya <= y) == (yb <= y)) continue;
                const xi = l.x0 + (l.x1 - l.x0) * (y - ya) / (yb - ya);
                if (xi < x) w += if (yb > ya) 1 else -1;
            }
            return w;
        }
    };
    try std.testing.expect(W.at(&d, 8, 8) != 0);
    try std.testing.expect(W.at(&d, 3, 3) == 0);
    try std.testing.expect(W.at(&d, 9.5, 1) == 0);
    try std.testing.expect(W.at(&d, 9.5, 3) != 0);
    try std.testing.expect(W.at(&d, 11, 8) == 0);
}

test "raster: trazo de longitud cero ISO 8.4.3.3" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    try p.moveTo(gpa, 50, 50);
    try p.lineTo(gpa, 50, 50);
    var e = Edges{};
    defer e.deinit(gpa);
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .round }, &e);
    try std.testing.expect(e.lines.items.len > 0);
    e.reset();
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .square }, &e);
    try std.testing.expectEqual(@as(usize, 0), e.lines.items.len);
    e.reset();
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .butt }, &e);
    try std.testing.expectEqual(@as(usize, 0), e.lines.items.len);

    const Sink = struct {
        sum: *f64,
        pub fn span(s: *const @This(), _: i32, _: i32, cov: []const f32) void {
            for (cov) |c| s.sum.* += c;
        }
    };
    var sum_r: f64 = 0;
    var sum_s: f64 = 0;
    var sum_b: f64 = 0;
    try thinStroke(gpa, &p, .{}, 0.2, .round, .{ .x1 = 100, .y1 = 100 }, &Sink{ .sum = &sum_r });
    try thinStroke(gpa, &p, .{}, 0.2, .square, .{ .x1 = 100, .y1 = 100 }, &Sink{ .sum = &sum_s });
    try thinStroke(gpa, &p, .{}, 0.2, .butt, .{ .x1 = 100, .y1 = 100 }, &Sink{ .sum = &sum_b });
    try std.testing.expect(sum_r > 0);
    try std.testing.expectEqual(@as(f64, 0), sum_s);
    try std.testing.expectEqual(@as(f64, 0), sum_b);
}

test "raster: guiones de longitud cero y diminutos con remate" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    try p.moveTo(gpa, 10, 10);
    try p.lineTo(gpa, 40, 50); // 50 de largo, dirección (3/5, 4/5)
    // un hueco más largo que la línea: solo se ve el primer punto
    var e = Edges{};
    defer e.deinit(gpa);
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .round, .dash = &.{ 0, 60 } }, &e);
    try std.testing.expect(e.lines.items.len > 0);
    try std.testing.expectApproxEqAbs(@as(f64, 8), e.minx, 0.25);
    try std.testing.expectApproxEqAbs(@as(f64, 12), e.maxx, 0.25);
    // con remate cuadrado, girado con la línea: media diagonal en x = 2·(3/5 + 4/5)
    e.reset();
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .square, .dash = &.{ 0, 60 } }, &e);
    try std.testing.expectApproxEqAbs(@as(f64, 10 - 2.8), e.minx, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 10 + 2.8), e.maxx, 1e-3);
    // desfasado, el punto queda antes de la línea: nada
    e.reset();
    _ = try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .round, .dash = &.{ 0, 60 }, .dash_phase = 1 }, &e);
    try std.testing.expectEqual(@as(usize, 0), e.lines.items.len);
    // guiones de milésimas: a medias a tope, macizos si los remates tapan los huecos
    const d = [_]f64{ 0.0007, 0.0007 };
    e.reset();
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), try strokePath(gpa, &p, .{}, .{ .width = 4, .dash = &d }, &e), 1e-9);
    e.reset();
    try std.testing.expectEqual(@as(f64, 1), try strokePath(gpa, &p, .{}, .{ .width = 4, .cap = .square, .dash = &d }, &e));
    // y si no llegan a taparlos, lo que falta
    e.reset();
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), try strokePath(gpa, &p, .{}, .{ .width = 0.1, .cap = .square, .dash = &.{ 0.2, 0.2 } }, &e), 1e-9);
}

test "raster: un relleno de muchas aristas sale igual por bandas que de una vez" {
    const gpa = std.testing.allocator;
    const W = 700;
    // un contorno ondulado de 30.000 aristas
    var e = Edges{ .minx = 0, .miny = 0, .maxx = W, .maxy = W, .subpaths = 1 };
    defer e.deinit(gpa);
    const n = 30_000;
    var prev: [2]f32 = undefined;
    for (0..n + 1) |i| {
        const a = 2 * std.math.pi * @as(f64, @floatFromInt(i % n)) / n;
        const r = 250 + 70 * @sin(7 * a) + 2.3 * @sin(3001 * a);
        const p = [2]f32{ @floatCast(350.13 + r * @cos(a)), @floatCast(349.71 + r * @sin(a)) };
        if (i > 0) try e.lines.append(gpa, .{ .x0 = prev[0], .y0 = prev[1], .x1 = p[0], .y1 = p[1] });
        prev = p;
    }
    const Sink = struct {
        cov: []f32,
        pub fn span(s: *const @This(), y: i32, x0: i32, c: []const f32) void {
            @memcpy(s.cov[@as(usize, @intCast(y)) * W + @as(usize, @intCast(x0)) ..][0..c.len], c);
        }
    };
    const cov = try gpa.alloc(f32, 2 * W * W);
    defer gpa.free(cov);
    @memset(cov, 0);
    const all = parallel.limit;
    defer parallel.limit = all;
    for ([_]usize{ 1, all }, 0..) |lim, i| {
        parallel.limit = lim;
        const sink = Sink{ .cov = cov[i * W * W ..][0 .. W * W] };
        try fill(gpa, &e, .nonzero, .normal, .{ .x1 = W, .y1 = W }, &sink);
    }
    try std.testing.expect(cov[350 * W + 350] == 1);
    try std.testing.expectEqualSlices(f32, cov[0 .. W * W], cov[W * W ..]);
}

test "raster: un trazo fino suelto deja justo la tinta de su área" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    try p.moveTo(gpa, 0, 10.5);
    try p.lineTo(gpa, 40, 10.5);
    const Sink = struct {
        sum: *f64,
        pub fn span(s: *const @This(), _: i32, _: i32, c: []const f32) void {
            for (c) |v| s.sum.* += v;
        }
    };
    var sum: f64 = 0;
    try thinStroke(gpa, &p, .{}, 0.24, .butt, .{ .x1 = 40, .y1 = 20 }, &Sink{ .sum = &sum });
    try std.testing.expectApproxEqRel(@as(f64, 40 * 0.24), sum, 0.01);
}

test "raster: los guiones que no se ven se saltan y los demás quedan donde estaban" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    // cruza la zona, se va muy lejos, vuelve y la cruza otra vez
    try p.moveTo(gpa, -3000, -400);
    try p.lineTo(gpa, 40000, 6000);
    try p.lineTo(gpa, -2000, 90);
    const W = 100;
    const Sink = struct {
        c: []f32,
        pub fn span(k: *const @This(), y: i32, x0: i32, cov: []const f32) void {
            @memcpy(k.c[@as(usize, @intCast(y)) * W + @as(usize, @intCast(x0)) ..][0..cov.len], cov);
        }
    };
    var c = [_][W * W]f32{.{0} ** (W * W)} ** 2;
    var lines: [2]usize = undefined;
    for ([_]?IRect{ null, .{ .x1 = W, .y1 = W } }, 0..) |view, i| {
        var e = Edges{};
        defer e.deinit(gpa);
        _ = try strokePath(gpa, &p, .{}, .{ .width = 3, .cap = .square, .dash = &.{ 7, 4, 2 }, .dash_phase = 3, .view = view }, &e);
        lines[i] = e.lines.items.len;
        try fill(gpa, &e, .nonzero, .center, .{ .x1 = W, .y1 = W }, &Sink{ .c = &c[i] });
    }
    var sum: f64 = 0;
    var dif: f64 = 0;
    for (c[0], c[1]) |a, b| {
        sum += a;
        dif += @abs(a - b);
    }
    try std.testing.expect(sum > 200);
    try std.testing.expect(dif <= 2); // (algún centro justo en un borde)
    try std.testing.expect(lines[1] * 20 < lines[0]);
}

test "raster: DirStats distingue trama paralela de cuadrícula cruzada" {
    var par = DirStats{};
    for (0..100) |_| par.addSeg(100, 0);
    try std.testing.expect(par.isHatch());

    var grid = DirStats{};
    for (0..100) |_| {
        grid.addSeg(100, 0);
        grid.addSeg(0, 100);
    }
    try std.testing.expect(!grid.isHatch());
}

test "raster: isThinCloud detecta teselado de orientaciones opuestas con >1000 subpaths" {
    const gpa = std.testing.allocator;
    var e = Edges{};
    defer e.deinit(gpa);
    // 1600 cuadrados pegados (40x40 de 5x5 px) alternando orientacion positiva y negativa
    var p = Path{};
    defer p.deinit(gpa);
    for (0..40) |iy| {
        for (0..40) |ix| {
            const x0: f64 = @floatFromInt(ix * 5);
            const y0: f64 = @floatFromInt(iy * 5);
            if ((ix + iy) % 2 == 0) {
                try p.moveTo(gpa, x0, y0);
                try p.lineTo(gpa, x0 + 5, y0);
                try p.lineTo(gpa, x0 + 5, y0 + 5);
                try p.lineTo(gpa, x0, y0 + 5);
                try p.close(gpa);
            } else {
                try p.moveTo(gpa, x0, y0);
                try p.lineTo(gpa, x0, y0 + 5);
                try p.lineTo(gpa, x0 + 5, y0 + 5);
                try p.lineTo(gpa, x0 + 5, y0);
                try p.close(gpa);
            }
        }
    }
    try flattenPath(gpa, &p, .{}, &e);
    try std.testing.expect(e.subpaths == 1600);
    try std.testing.expect(e.pos_area > 0 and e.neg_area > 0);
    try std.testing.expect(e.isThinCloud());
}

test "raster: union redonda (1 j) solo dibuja el arco exterior sin sobresalir del remate a tope" {
    const gpa = std.testing.allocator;
    // L con giro de 90° y tramo final corto (2 px) con ancho 20 px y remate a tope (0 J):
    // un disco completo en (50,50) invadiria x > 52 en y = 50; el arco exterior solo cubre
    // el cuadrante x >= 50, y <= 50 (no llega a y > 50 en x > 52).
    var p = Path{};
    defer p.deinit(gpa);
    try p.moveTo(gpa, 50, 10);
    try p.lineTo(gpa, 50, 50);
    try p.lineTo(gpa, 52, 50);
    var e = Edges{};
    defer e.deinit(gpa);
    _ = try strokePath(gpa, &p, .{}, .{ .width = 20, .cap = .butt, .join = .round }, &e);
    const W = 100;
    var cov = [_]f32{0} ** (W * W);
    const Sink = struct {
        c: []f32,
        pub fn span(k: *const @This(), y: i32, x0: i32, cv: []const f32) void {
            @memcpy(k.c[@as(usize, @intCast(y)) * W + @as(usize, @intCast(x0)) ..][0..cv.len], cv);
        }
    };
    try fill(gpa, &e, .nonzero, .center, .{ .x1 = W, .y1 = W }, &Sink{ .c = &cov });
    // Cuadrante exterior (x=43, y=57, dist=sqrt(98)=9.9 < 10): cubierto por el arco exterior
    try std.testing.expect(cov[57 * W + 43] > 0.5);
    // Pasado el remate a tope en x=55, y=50: un disco completo lo pintaria; el arco exterior NO
    try std.testing.expectEqual(@as(f32, 0), cov[50 * W + 55]);
    try std.testing.expectEqual(@as(f32, 0), cov[55 * W + 55]);
}

test "raster: segmento tras h abre nuevo subtrazado desde el punto actual (ISO 32000 8.5.2.1)" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    // Cuadrado [10,20]x[10,20] cerrado con h, seguido inmediatamente de l sin m:
    // debe abrir triangulo (10,10) -> (40,10) -> (40,40) -> (10,10).
    try p.moveTo(gpa, 10, 10);
    try p.lineTo(gpa, 20, 10);
    try p.lineTo(gpa, 20, 20);
    try p.lineTo(gpa, 10, 20);
    try p.close(gpa);
    try p.lineTo(gpa, 40, 10);
    try p.lineTo(gpa, 40, 40);
    var e = Edges{};
    defer e.deinit(gpa);
    try flattenPath(gpa, &p, .{}, &e);
    const W = 50;
    var cov = [_]f32{0} ** (W * W);
    const Sink = struct {
        c: []f32,
        pub fn span(k: *const @This(), y: i32, x0: i32, cv: []const f32) void {
            @memcpy(k.c[@as(usize, @intCast(y)) * W + @as(usize, @intCast(x0)) ..][0..cv.len], cv);
        }
    };
    try fill(gpa, &e, .nonzero, .center, .{ .x1 = W, .y1 = W }, &Sink{ .c = &cov });
    // Interior del triangulo (x=35, y=20): cubierto
    try std.testing.expect(cov[20 * W + 35] > 0.5);
}

test "raster: clipSegBox recorta segmentos lejanos a la caja visible" {
    // Segmento horizontal de -1e7 a +1e7 cruzando [0, 100] x [0, 100] en y=50
    const cl = clipSegBox(-1e7, 50, 1e7, 50, 0, 0, 100, 100) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), cl[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), cl[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), cl[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), cl[3], 1e-6);
    // Segmento completamente fuera
    try std.testing.expect(clipSegBox(-1e7, 200, 1e7, 200, 0, 0, 100, 100) == null);
    // Coordenadas extremas que provocan dx = inf no deben devolver NaN
    try std.testing.expect(clipSegT(-1e308, 50, 1e308, 50, 0, 0, 100, 100) == null);
    try std.testing.expect(clipSegT(std.math.nan(f64), 50, 10, 50, 0, 0, 100, 100) == null);
}

test "raster: solape denso en f64 no deja franjas fantasma y Stroker deduplica ida y vuelta" {
    const gpa = std.testing.allocator;
    // 1) 1500 triángulos inclinados idénticos en [10, 20]x[10, 20] + uno en [40, 45]:
    //    la zona vacía intermedia [25, 35] debe quedar exactamente a 0.0 (sin deriva f32).
    var p = Path{};
    defer p.deinit(gpa);
    for (0..1500) |_| {
        try p.moveTo(gpa, 10.3, 10.1);
        try p.lineTo(gpa, 20.7, 15.3);
        try p.lineTo(gpa, 12.1, 19.8);
        try p.close(gpa);
    }
    try p.rect(gpa, 40, 10, 5, 10);
    var e = Edges{};
    defer e.deinit(gpa);
    try flattenPath(gpa, &p, .{}, &e);
    const W = 50;
    var cov = [_]f32{0} ** (W * W);
    const Sink = struct {
        c: []f32,
        pub fn span(k: *const @This(), y: i32, x0: i32, cv: []const f32) void {
            @memcpy(k.c[@as(usize, @intCast(y)) * W + @as(usize, @intCast(x0)) ..][0..cv.len], cv);
        }
    };
    try fill(gpa, &e, .nonzero, .normal, .{ .x1 = W, .y1 = W }, &Sink{ .c = &cov });
    for (10..20) |y| {
        for (25..36) |x| {
            try std.testing.expectApproxEqAbs(@as(f32, 0.0), cov[y * W + x], 1e-6);
        }
    }
    try std.testing.expect(cov[15 * W + 42] > 0.99);

    // 2) Stroker deduplica 600 idas y vueltas repetidas en polyline
    var sp = Path{};
    defer sp.deinit(gpa);
    try sp.moveTo(gpa, 5, 5);
    for (0..600) |_| {
        try sp.lineTo(gpa, 30, 20);
        try sp.lineTo(gpa, 5, 5);
    }
    var se = Edges{};
    defer se.deinit(gpa);
    _ = try strokePath(gpa, &sp, .{}, .{ .width = 4, .cap = .round, .join = .round }, &se);
    // Sin deduplicación serían > 20.000 aristas; deduplicado son < 200
    try std.testing.expect(se.lines.items.len > 0 and se.lines.items.len < 200);
}

test "Edges.pathHasRetrace detecta segmentos repasados en cualquier ángulo" {
    const gpa = std.testing.allocator;
    var p_ok = Path{};
    defer p_ok.deinit(gpa);
    try p_ok.moveTo(gpa, 0, 0);
    try p_ok.lineTo(gpa, 100, 0);
    try p_ok.lineTo(gpa, 100, 100);
    try std.testing.expect(!Edges.pathHasRetrace(&p_ok, .{}));

    var p_diag = Path{};
    defer p_diag.deinit(gpa);
    try p_diag.moveTo(gpa, 10, 10);
    try p_diag.lineTo(gpa, 90, 90);
    try p_diag.moveTo(gpa, 90, 90);
    try p_diag.lineTo(gpa, 10, 10);
    try std.testing.expect(Edges.pathHasRetrace(&p_diag, .{}));
}
