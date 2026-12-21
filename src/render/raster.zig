//! Rasterizador de cobertura por área exacta.
//!
//! Cada arista suma su área con signo en un acumulador por píxel; la suma prefija de cada fila da
//! la cobertura con signo (winding medio). La regla de relleno se aplica sobre ese valor, como
//! FreeType: exacto en el interior y en bordes que no se solapan dentro de un píxel.
//!
//! Para paths con miles de subpaths más finos que un píxel (agujas, rejillas de líneas finísimas),
//! el modo "densidad" estima la unión de piezas que se solapan al azar: 1 - exp(-área).
const std = @import("std");
const geom = @import("geom.zig");
const parallel = @import("../parallel.zig");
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
    perim: f64 = 0, // suma de perímetros (px)

    pub fn reset(e: *Edges) void {
        e.lines.clearRetainingCapacity();
        e.minx = std.math.inf(f32);
        e.miny = std.math.inf(f32);
        e.maxx = -std.math.inf(f32);
        e.maxy = -std.math.inf(f32);
        e.subpaths = 0;
        e.abs_area = 0;
        e.perim = 0;
    }
    pub fn deinit(e: *Edges, gpa: std.mem.Allocator) void {
        e.lines.deinit(gpa);
    }
    pub fn bbox(e: *const Edges) IRect {
        if (!(e.maxx >= e.minx) or !(e.maxy >= e.miny)) return .{};
        return IRect.fromRect(.{ .x0 = e.minx, .y0 = e.miny, .x1 = e.maxx, .y1 = e.maxy });
    }
    /// ¿Conviene el modo densidad? Muchos subpaths y grosor medio por debajo de medio píxel.
    pub fn isThinCloud(e: *const Edges) bool {
        if (e.subpaths < 1000 or e.perim <= 0) return false;
        const mean_w = 2.0 * e.abs_area / e.perim;
        return mean_w < 0.5;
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
                out.abs_area += ((a.x0 - l.x0) + (a.x1 - l.x1)) * 0.5 * (y1 - y0);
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

    pub fn moveTo(b: *EdgeBuilder, x: f64, y: f64) !void {
        try b.closeSub();
        b.sx = x;
        b.sy = y;
        b.cx = x;
        b.cy = y;
        b.area = 0;
        b.open = true;
    }
    pub fn lineTo(b: *EdgeBuilder, x: f64, y: f64) !void {
        if (!b.open) return b.moveTo(x, y);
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
        b.e.abs_area += @abs(b.area) * 0.5;
        b.e.subpaths += 1;
        b.cx = b.sx;
        b.cy = b.sy;
        b.open = false;
    }
    pub fn finish(b: *EdgeBuilder) !void {
        try b.closeSub();
    }

    pub fn cubicTo(b: *EdgeBuilder, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64, tol: f64) !void {
        const x0 = b.cx;
        const y0 = b.cy;
        const n = cubicSegments(x0, y0, x1, y1, x2, y2, x3, y3, tol);
        const inv = 1.0 / @as(f64, @floatFromInt(n));
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const t = @as(f64, @floatFromInt(i)) * inv;
            const mt = 1 - t;
            const a = mt * mt * mt;
            const bb = 3 * mt * mt * t;
            const c = 3 * mt * t * t;
            const d = t * t * t;
            try b.lineTo(a * x0 + bb * x1 + c * x2 + d * x3, a * y0 + bb * y1 + c * y2 + d * y3);
        }
        try b.lineTo(x3, y3);
    }
};

pub const FLAT_TOL: f64 = 0.2;

/// Tramos rectos en que cubicTo aplana una curva (de dispositivo) con tolerancia `tol`.
pub inline fn cubicSegments(x0: f64, y0: f64, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64, tol: f64) usize {
    const ddx = @max(@abs(x0 - 2 * x1 + x2), @abs(x1 - 2 * x2 + x3));
    const ddy = @max(@abs(y0 - 2 * y1 + y2), @abs(y1 - 2 * y2 + y3));
    const dd = @sqrt(ddx * ddx + ddy * ddy);
    var n: usize = @intFromFloat(@min(@ceil(@sqrt(0.75 * dd / tol)), 500));
    if (n < 1 or !std.math.isFinite(dd)) n = 1;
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
    var xa = lx0;
    var ya = ly0;
    var xb = lx1;
    var yb = ly1;
    var dir: f32 = 1;
    if (ya > yb) {
        std.mem.swap(f32, &xa, &xb);
        std.mem.swap(f32, &ya, &yb);
        dir = -1;
    }
    const hf: f32 = @floatFromInt(h);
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
    const wf: f32 = @floatFromInt(w);
    var row: usize = @intFromFloat(ya);
    var y = ya;
    var x = xa;
    while (y < yb and row < h) {
        const rowend: f32 = @floatFromInt(row + 1);
        const yn = @min(rowend, yb);
        const dy = yn - y;
        const xn = if (yn == yb) xb else x + dxdy * dy;
        if (Tr == void) {
            const base = row * stride;
            accPiece(Tr, tr, row, acc[base .. base + stride], wf, w, &rmin[row], &rmax[row], x, xn, dir * dy);
        } else {
            if (row >= tr.end) break;
            if (row >= tr.start) {
                const k = row - tr.start;
                const base = k * stride;
                accPiece(Tr, tr, k, acc[base .. base + stride], wf, w, &rmin[k], &rmax[k], x, xn, dir * dy);
            }
        }
        y = yn;
        x = xn;
        row += 1;
    }
}

inline fn accPiece(comptime Tr: type, tr: Tr, row: usize, r: []f32, wf: f32, w: usize, mn: *u32, mx: *u32, xs_in: f32, xe_in: f32, hgt: f32) void {
    if (mn.* == std.math.maxInt(u32)) mn.* = @intCast(w);
    var xs = xs_in;
    var xe = xe_in;
    if (xs > xe) std.mem.swap(f32, &xs, &xe);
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
        return accPiece2(Tr, tr, row, r, wf, w, mn, mx, xs, xe, hgt * (1 - frac));
    }
    accPiece2(Tr, tr, row, r, wf, w, mn, mx, xs, xe, hgt);
}

inline fn accPiece2(comptime Tr: type, tr: Tr, row: usize, r: []f32, wf: f32, w: usize, mn: *u32, mx: *u32, xs: f32, xe_in: f32, hgt: f32) void {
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
        const cf: f32 = @floatFromInt(c);
        const nx = @min(xe, cf + 1);
        const hc = slope * (nx - cx);
        const xm = (cx + nx) * 0.5 - cf;
        r[c] += hc * (1 - xm);
        r[c + 1] += hc * xm;
        cx = nx;
    }
}

/// normal: cobertura de área exacta; density: 1-exp(-área) para nubes de subpaths finísimos;
/// center: 1 si el centro del píxel está dentro (sin suavizado de bordes).
pub const CovMode = enum { normal, density, center };

pub inline fn applyRule(a: f32, rule: FillRule, mode: CovMode) f32 {
    if (mode == .density) {
        return 1 - @exp(-@abs(a));
    }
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
    const w = region.w();
    const h = region.h();
    const big = edges.lines.items.len > 20_000 and h >= 64 and parallel.threadCount() > 1;
    if (!big) {
        try fillBand(gpa, edges, rule, mode, region, region.y0, region.y1, sink);
        return;
    }
    // Bandas en paralelo: cada hilo recorre todas las aristas y se queda con las de su banda.
    const band_h: usize = 32;
    const nb = (h + band_h - 1) / band_h;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        edges: *const Edges,
        rule: FillRule,
        mode: CovMode,
        region: IRect,
        band_h: usize,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn run(c: *@This(), i: usize) void {
            const y0 = c.region.y0 + @as(i32, @intCast(i * c.band_h));
            const y1 = @min(c.region.y1, y0 + @as(i32, @intCast(c.band_h)));
            fillBand(c.gpa, c.edges, c.rule, c.mode, c.region, y0, y1, c.sink) catch c.failed.store(true, .monotonic);
        }
    };
    _ = w;
    var ctx = Ctx{ .gpa = @import("../heap.zig").gpa, .edges = edges, .rule = rule, .mode = mode, .region = region, .band_h = band_h, .sink = sink };
    parallel.forEach(nb, &ctx, Ctx.run);
    if (ctx.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Como fill, pero solo las filas [by0, by1) del relleno: cada arista se recorre entera con las
/// mismas cuentas y en el mismo orden que en fill (accLineT con las filas de la banda), así que
/// varias llamadas que se repartan las filas dejan exactamente los mismos píxeles que una sola.
pub fn fillRows(gpa: std.mem.Allocator, edges: *const Edges, rule: FillRule, mode: CovMode, clip: IRect, by0_in: i32, by1_in: i32, sink: anytype) !void {
    std.debug.assert(mode != .center);
    const region = edges.bbox().intersect(clip);
    if (region.isEmpty() or edges.lines.items.len == 0) return;
    const by0 = @max(by0_in, region.y0);
    const by1 = @min(by1_in, region.y1);
    if (by1 <= by0) return;
    const w = region.w();
    const hfull = region.h();
    const h: usize = @intCast(by1 - by0);
    const stride = w + 2;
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
    for (edges.lines.items) |l| {
        const ly0 = l.y0 - oy;
        const ly1 = l.y1 - oy;
        if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
        // (las que no tocan las filas de la banda no dejan nada en ella)
        if ((ly0 <= ra and ly1 <= ra) or (ly0 >= rb and ly1 >= rb)) continue;
        accLineT(Tr, tr, acc, stride, w, hfull, rmin[0..h], rmax, l.x0 - ox, ly0, l.x1 - ox, ly1);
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
            const c = applyRule(sum, rule, mode);
            cov[x - mn] = c;
            if (c > 0) any = true;
        }
        if (any) emitRow(sink, @as(i32, @intCast(y)) + by0, region.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
    }
}

/// Memoria de trabajo de fillBand por hilo (hasta TL_MAX valores; más grande, se pide aparte).
threadlocal var tl_scratch: []f32 = &.{};
const TL_MAX = 4 << 20;

fn fillBand(gpa: std.mem.Allocator, edges: *const Edges, rule: FillRule, mode: CovMode, region: IRect, by0: i32, by1: i32, sink: anytype) !void {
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
            const c = applyRule(s, rule, mode);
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
fn fillCenter(gpa_in: std.mem.Allocator, edges: *const Edges, rule: FillRule, region: IRect, sink: anytype) !void {
    // (contadores solo con ZPDF_PROF: compartidos entre hilos, cuestan más que un relleno pequeño)
    var npx: usize = 0;
    defer if (stat_on) {
        _ = stat_fills.fetchAdd(1, .monotonic);
        _ = stat_rows.fetchAdd(@intCast(region.h()), .monotonic);
        _ = stat_px.fetchAdd(npx, .monotonic);
    };
    if (edges.lines.items.len <= SMALL_EDGES) {
        npx = fillCenterSmall(edges, rule, region, sink);
        return;
    }
    // rellenos pequeños (lo normal): memoria de la pila
    // (construido en su sitio, sin copiar el búfer)
    var sfa: std.heap.StackFallbackAllocator(16384) = undefined;
    sfa.fallback_allocator = gpa_in;
    if (std.debug.runtime_safety) sfa.get_called = false;
    const gpa = sfa.get();
    const L = edges.lines.items;
    // aristas no horizontales ordenadas por su y mínima
    const Ed = struct { ymin: f32, ymax: f32, x0: f32, dxdy: f32, dir: i32 };
    var es: std.ArrayList(Ed) = .empty;
    defer es.deinit(gpa);
    try es.ensureTotalCapacity(gpa, L.len);
    for (L) |l| {
        if (l.y0 == l.y1) continue;
        const up = l.y0 < l.y1;
        const ya = if (up) l.y0 else l.y1;
        const yb = if (up) l.y1 else l.y0;
        const xa = if (up) l.x0 else l.x1;
        const xb = if (up) l.x1 else l.x0;
        es.appendAssumeCapacity(.{ .ymin = ya, .ymax = yb, .x0 = xa, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 });
    }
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
    const tol = FLAT_TOL / sc;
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
            // Guiones más pequeños que un píxel: se ve su tono medio.
            ink = on / period;
            dash = &.{};
        }
    }
    var st = Stroker{ .gpa = gpa, .m = m, .hw = hw, .style = style, .out = out, .tol = tol, .dash = dash, .thin = hw * sc < 0.1 };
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
    sign: f64 = 1,
    /// trazo mucho más fino que un píxel: uniones y extremos no se ven (área ~ ancho²)
    thin: bool = false,

    fn run(s: *Stroker, path: *const Path) !void {
        defer s.poly.deinit(s.gpa);
        s.sign = if (s.m.det() < 0) -1 else 1;
        var pts: std.ArrayList([2]f64) = .empty;
        defer pts.deinit(s.gpa);
        const p = path.pts.items;
        var pi: usize = 0;
        var closed = false;
        for (path.verbs.items) |v| {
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
        // quitar puntos repetidos
        var buf: std.ArrayList([2]f64) = .empty;
        defer buf.deinit(s.gpa);
        for (raw) |q| {
            if (buf.items.len == 0 or !samePt(buf.items[buf.items.len - 1], q)) try buf.append(s.gpa, q);
        }
        var pts = buf.items;
        var is_closed = closed;
        if (is_closed and pts.len > 1 and samePt(pts[0], pts[pts.len - 1])) pts = pts[0 .. pts.len - 1];
        if (pts.len == 1) {
            // Punto aislado: con extremo redondo o cuadrado se dibuja.
            if (raw.len >= 2 or closed) try s.dotCap(pts[0]);
            return;
        }
        if (pts.len < 2) return;
        if (is_closed and pts.len < 3) is_closed = false;
        if (s.dash.len > 0) return s.dashed(pts, is_closed);
        try s.polyline(pts, is_closed);
    }

    fn dashed(s: *Stroker, pts: []const [2]f64, closed: bool) !void {
        const d = s.dash;
        var total: f64 = 0;
        for (d) |x| total += x;
        if (d.len % 2 == 1) total *= 2;
        var idx: usize = 0;
        var phase = @mod(s.style.dash_phase, total);
        var on = true;
        // posición inicial dentro del patrón
        while (true) {
            const seg = d[idx % d.len];
            if (phase < seg) break;
            phase -= seg;
            idx += 1;
            on = !on;
        }
        var remain = d[idx % d.len] - phase;
        var cur: std.ArrayList([2]f64) = .empty;
        defer cur.deinit(s.gpa);
        const n = if (closed) pts.len + 1 else pts.len;
        if (on) try cur.append(s.gpa, pts[0]);
        var count: usize = 0;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            var a = pts[i - 1];
            const b = pts[i % pts.len];
            var len = dist(a, b);
            while (len > remain) {
                const t = remain / len;
                const q = [2]f64{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                if (on) {
                    try cur.append(s.gpa, q);
                    try s.polyline(cur.items, false);
                    cur.clearRetainingCapacity();
                } else {
                    try cur.append(s.gpa, q);
                }
                on = !on;
                len -= remain;
                a = q;
                idx += 1;
                remain = d[idx % d.len];
                count += 1;
                if (count > 2_000_000) return; // patrón degenerado
            }
            remain -= len;
            if (on) try cur.append(s.gpa, b);
        }
        if (on and cur.items.len >= 2) try s.polyline(cur.items, false);
    }

    fn polyline(s: *Stroker, pts: []const [2]f64, closed: bool) !void {
        const n = pts.len;
        if (n < 2) {
            if (n == 1) try s.dotCap(pts[0]);
            return;
        }
        const nseg = if (closed) n else n - 1;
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
            try s.join(prev, p, next);
        }
        if (!closed and s.style.cap == .round) {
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
        if (s.style.join == .round) return s.circle(p);
        // lado exterior
        const sgn: f64 = if (cross > 0) -1 else 1;
        const n0 = [2]f64{ -ua[1] * s.hw * sgn, ua[0] * s.hw * sgn };
        const n1 = [2]f64{ -ub[1] * s.hw * sgn, ub[0] * s.hw * sgn };
        const a = [2]f64{ p[0] + n0[0], p[1] + n0[1] };
        const b = [2]f64{ p[0] + n1[0], p[1] + n1[1] };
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
        var n: usize = @intFromFloat(std.math.clamp(@ceil(std.math.pi / std.math.acos(std.math.clamp(1 - FLAT_TOL / @max(rdev, 1e-9), -1, 1))), 4, 128));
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

fn flattenCubicUser(gpa: std.mem.Allocator, out: *std.ArrayList([2]f64), q0: [2]f64, q1: [2]f64, q2: [2]f64, q3: [2]f64, tol: f64) !void {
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
    var n: usize = @intFromFloat(@min(@ceil(@sqrt(0.75 * dd / tol)), 500));
    if (n < 1 or !std.math.isFinite(dd)) n = 1;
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
/// ancho × longitud (en trozos de medio píxel), sin construir polígonos. La cobertura se satura a
/// 1 y se entrega por filas al `sink`.
/// Trazados enormes: por bandas de filas en paralelo. Cada banda recorre los tramos en el mismo
/// orden y solo suma lo que cae en sus filas, así que cada píxel acumula exactamente lo mismo.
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
    const acc = try gpa.alloc(f32, w * h);
    defer gpa.free(acc);
    @memset(acc, 0);
    const rows = try gpa.alloc(u8, h);
    defer gpa.free(rows);
    @memset(rows, 0);
    const base = ThinAcc{ .acc = acc, .rows = rows, .w = w, .h = h, .x0 = @floatFromInt(region.x0), .y0 = @floatFromInt(region.y0), .wd = w_dev, .cap = cap, .band_lo = 0, .band_hi = @floatFromInt(h) };
    const nverbs = path.verbs.items.len;
    if (nverbs < THIN_PAR_MIN or parallel.threadCount() < 2 or h < 2 * THIN_BH) {
        var t = base;
        const st_end = thinWalk(&t, path, m, .{}, nverbs, null);
        if (st_end.saw_zero and !st_end.has_seg) t.dot(st_end.cur[0], st_end.cur[1]);
        thinFinish(gpa, &t, region, sink, 0, h) catch |e| return e;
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
        failed: std.atomic.Value(bool) = .init(false),
        fn run(j: *@This(), bi: usize) void {
            const lo = bi * THIN_BH;
            thinFinish(j.gpa, j.t, j.region, j.sink, lo, @min(j.t.h, lo + THIN_BH)) catch j.failed.store(true, .monotonic);
        }
    };
    var fin = Fin{ .gpa = @import("../heap.zig").gpa, .t = &base, .region = region, .sink = sink };
    parallel.forEach(nb, &fin, Fin.run);
    if (fin.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Verbos como mínimo para repartir thinStroke en bandas; tamaño de trozo y de banda.
const THIN_PAR_MIN = 16384;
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
                t.rows[iy] = 1;
            }
        }
    }
    fn seg(t: *ThinAcc, ax: f64, ay: f64, bx: f64, by: f64) void {
        // fuera de las filas de este recorrido (con margen): nada
        const ly = @min(ay, by) - t.y0;
        const hy = @max(ay, by) - t.y0;
        if (hy < t.band_lo - t.seg_mg or ly >= t.band_hi + t.seg_mg) return;
        const dx = bx - ax;
        const dy = by - ay;
        const len = @sqrt(dx * dx + dy * dy);
        if (!(len > 0) or !std.math.isFinite(len)) return;
        // fuera de la zona: nada
        const wf: f64 = @floatFromInt(t.w);
        const hf: f64 = @floatFromInt(t.h);
        const lx = @min(ax, bx) - t.x0;
        const hx = @max(ax, bx) - t.x0;
        if (hx < 0 or hy < 0 or lx >= wf or ly >= hf) return;
        const n: usize = @intFromFloat(@min(@ceil(len * 2), 1e6));
        const nn = @max(n, 1);
        const ink: f32 = @floatCast(t.wd * len / @as(f64, @floatFromInt(nn)));
        const inv = 1.0 / @as(f64, @floatFromInt(nn));
        var k: usize = 0;
        while (k < nn) : (k += 1) {
            const tt = (@as(f64, @floatFromInt(k)) + 0.5) * inv;
            const px = ax + dx * tt - t.x0;
            const py = ay + dy * tt - t.y0;
            if (px < 0 or py < 0 or px >= wf or py >= hf) continue;
            const ix: usize = @intFromFloat(px);
            const iy: usize = @intFromFloat(py);
            const fy: f64 = @floatFromInt(iy);
            if (fy < t.band_lo or fy >= t.band_hi) continue;
            t.acc[iy * t.w + ix] += ink;
            t.rows[iy] = 1;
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

/// Filas [y_lo, y_hi) (locales): cobertura 1 - exp(-tinta) y composición.
pub fn thinFinish(gpa: std.mem.Allocator, t: *const ThinAcc, region: IRect, sink: anytype, y_lo: usize, y_hi: usize) !void {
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
        for (row[x0..x1], 0..) |v, i| cov[i] = 1 - @exp(-v);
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
    dst.perim = src.perim;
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

/// Nube de agujas: un path cuyos subtrayectos son todos triángulos finísimos (base < 0.5 px).
/// Cada uno se reparte como tinta a lo largo de su eje (de la base al vértice opuesto, con
/// grosor que baja linealmente a 0), en paralelo, y la cobertura es 1 - exp(-tinta). false: el
/// path no es así (no se ha pintado nada).
var needle_ns = std.atomic.Value(u64).init(0);


pub fn fillNeedles(gpa: std.mem.Allocator, path: *const Path, m: Matrix, region: IRect, sink: anytype) !bool {
    const verbs = path.verbs.items;
    const pts = path.pts.items;
    if (verbs.len < 4000 or region.isEmpty() or region.area() > (4 << 20)) return false;
    const t_start = std.time.nanoTimestamp();
    // forma: (move line line [close])*
    const Needle = struct {
        // en coordenadas de la región; punto: pa,pb = posición, ka = tinta
        point: bool,
        steep: bool, // eje mayor = y
        ylo: f32,
        yhi: f32,
        pa: f32, // eje mayor en s = 0
        pb: f32, // eje menor en s = 0
        g: f32, // d(menor)/d(mayor)
        ig: f32, // 1/g (0 si g = 0)
        inv: f32, // ds/d(mayor)
        ka: f32, // tinta por unidad de eje mayor en s = 0
        invg: f32, // 1/|g|
        lo: f32, // tramo en el eje mayor
        hi: f32,
    };
    const ox: f64 = @floatFromInt(region.x0);
    const oy: f64 = @floatFromInt(region.y0);
    const Prep = struct {
        /// Un triángulo (ya en píxeles). null: no es una aguja ni un punto.
        fn one(p: [3][2]f64, ox_: f64, oy_: f64) ?Needle {
            // base: el lado más corto
            var best: usize = 0;
            var bl: f64 = std.math.inf(f64);
            for (0..3) |k| {
                const q0 = p[k];
                const q1 = p[(k + 1) % 3];
                const l = std.math.hypot(q1[0] - q0[0], q1[1] - q0[1]);
                if (l < bl) {
                    bl = l;
                    best = k;
                }
            }
            const q0 = p[best];
            const q1 = p[(best + 1) % 3];
            const apex = p[(best + 2) % 3];
            const mx = (q0[0] + q1[0]) / 2;
            const my = (q0[1] + q1[1]) / 2;
            const len = std.math.hypot(apex[0] - mx, apex[1] - my);
            if (!(bl < 0.5) or !std.math.isFinite(len)) return null;
            if (!(len > 4 * bl)) {
                // triángulo diminuto (no aguja): si es menor que un píxel, su área en el centroide
                if (!(len < 1)) return null;
                const cx = (p[0][0] + p[1][0] + p[2][0]) / 3;
                const cy = (p[0][1] + p[1][1] + p[2][1]) / 3;
                const area = @abs((p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[2][0] - p[0][0]) * (p[1][1] - p[0][1])) / 2;
                const ly: f32 = @floatCast(cy - oy_);
                return .{ .point = true, .steep = false, .ylo = ly, .yhi = ly, .pa = @floatCast(cx - ox_), .pb = ly, .g = 0, .ig = 0, .inv = 0, .ka = @floatCast(area), .invg = 0, .lo = 0, .hi = 0 };
            }
            const ax = mx - ox_;
            const ay = my - oy_;
            const dx = apex[0] - mx;
            const dy = apex[1] - my;
            const steep = @abs(dy) >= @abs(dx);
            const pa = if (steep) ay else ax;
            const da = if (steep) dy else dx;
            const pb = if (steep) ax else ay;
            const db = if (steep) dx else dy;
            const inv = 1 / da;
            const g = db * inv;
            const k = bl * len; // tinta total = k / 2
            return .{
                .point = false,
                .steep = steep,
                .ylo = @floatCast(@min(ay, ay + dy)),
                .yhi = @floatCast(@max(ay, ay + dy)),
                .pa = @floatCast(pa),
                .pb = @floatCast(pb),
                .g = @floatCast(g),
                .ig = if (@abs(g) > 1e-12) @floatCast(1 / g) else 0,
                .inv = @floatCast(inv),
                .ka = @floatCast(k * @abs(inv)),
                .invg = if (@abs(g) > 1e-12) @floatCast(1 / @abs(g)) else 0,
                .lo = @floatCast(@min(pa, pa + da)),
                .hi = @floatCast(@max(pa, pa + da)),
            };
        }
    };
    var list: std.ArrayList(Needle) = .empty;
    defer list.deinit(gpa);
    // forma: (move line line [close])*; cada triángulo, 3 puntos seguidos
    var ntri: usize = 0;
    {
        var vi: usize = 0;
        while (vi < verbs.len) {
            if (vi + 2 >= verbs.len or verbs[vi] != .move or verbs[vi + 1] != .line or verbs[vi + 2] != .line) return false;
            vi += 3;
            if (vi < verbs.len and verbs[vi] == .close) vi += 1;
            ntri += 1;
        }
    }
    if (pts.len != ntri * 3) return false;
    try list.resize(gpa, ntri);
    {
        const PJob = struct {
            pts: []const [2]f64,
            m: Matrix,
            out: []Needle,
            ox: f64,
            oy: f64,
            bad: std.atomic.Value(bool) = .init(false),
            fn run(pj: *@This(), ci: usize) void {
                const a0 = ci * 16384;
                const a1 = @min(a0 + 16384, pj.out.len);
                for (a0..a1) |k| {
                    const q = pj.pts[k * 3 ..][0..3];
                    const p = [3][2]f64{ pj.m.apply(q[0][0], q[0][1]), pj.m.apply(q[1][0], q[1][1]), pj.m.apply(q[2][0], q[2][1]) };
                    pj.out[k] = Prep.one(p, pj.ox, pj.oy) orelse {
                        pj.bad.store(true, .monotonic);
                        return;
                    };
                }
            }
        };
        var pj = PJob{ .pts = pts, .m = m, .out = list.items, .ox = ox, .oy = oy };
        parallel.forEach((ntri + 16383) / 16384, &pj, PJob.run);
        if (pj.bad.load(.monotonic)) return false;
    }
    const needles = list.items;
    if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("agujas: {d}, preparadas en {d} ms\n", .{ needles.len, @divTrunc(std.time.nanoTimestamp() - t_start, 1000000) });
    const w = region.w();
    const h = region.h();
    // por bandas de filas: cada banda (en caché) recorre todas las agujas, solo su tramo
    const BH: usize = 32;
    const nb = (h + BH - 1) / BH;
    const Job = struct {
        needles: []const Needle,
        w: usize,
        h: usize,
        region: IRect,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn run(j: *@This(), bi: usize) void {
            const tq = std.time.nanoTimestamp();
            defer _ = needle_ns.fetchAdd(@intCast(std.time.nanoTimestamp() - tq), .monotonic);
            const y0 = bi * BH;
            const y1 = @min(y0 + BH, j.h);
            var mem: [BH * 4096 + 1]f32 = undefined;
            const big = j.w > 4096;
            // + 1: celda de descarte
            const buf = if (big) (@import("../heap.zig").gpa.alloc(f32, (y1 - y0) * j.w + 1) catch {
                j.failed.store(true, .monotonic);
                return;
            }) else mem[0 .. (y1 - y0) * j.w + 1];
            defer if (big) @import("../heap.zig").gpa.free(buf);
            @memset(buf, 0);
            const fy0: f32 = @floatFromInt(y0);
            const fy1: f32 = @floatFromInt(y1);
            for (j.needles) |nd| j.one(buf, nd, fy0, fy1);
            var cov: [4096]f32 = undefined;
            for (y0..y1) |y| {
                const row = buf[(y - y0) * j.w ..][0..j.w];
                var x: usize = 0;
                while (x < j.w) {
                    const n = @min(4096, j.w - x);
                    var any = false;
                    for (row[x..][0..n], cov[0..n]) |v, *cv| {
                        cv.* = 1 - @exp(-v);
                        if (v > 0) any = true;
                    }
                    if (any) j.sink.span(j.region.y0 + @as(i32, @intCast(y)), j.region.x0 + @as(i32, @intCast(x)), cov[0..n]);
                    x += n;
                }
            }
        }
        inline fn deposit(j: *const @This(), buf: []f32, fy0: f32, fy1: f32, x: f32, y: f32, ink: f32) void {
            if (!(x >= 0 and y >= fy0 and y < fy1)) return;
            const ix: usize = @intFromFloat(x);
            if (ix >= j.w) return;
            const iy: usize = @intFromFloat(y - fy0);
            buf[iy * j.w + ix] += ink;
        }
        fn one(j: *const @This(), buf: []f32, nd: Needle, fy0: f32, fy1: f32) void {
            if (nd.yhi < fy0 or nd.ylo >= fy1) return;
            if (nd.point) return j.deposit(buf, fy0, fy1, nd.pa, nd.pb, nd.ka);
            const pa = nd.pa;
            const pb = nd.pb;
            const g = nd.g;
            const inv = nd.inv;
            const ka = nd.ka;
            const invg = nd.invg;
            // tramo del eje mayor dentro de la banda
            var lo = nd.lo;
            var hi = nd.hi;
            if (nd.steep) {
                lo = @max(lo, fy0);
                hi = @min(hi, fy1);
            } else if (nd.ig != 0) {
                const t0 = pa + (fy0 - pb) * nd.ig;
                const t1 = pa + (fy1 - pb) * nd.ig;
                lo = @max(lo, @min(t0, t1));
                hi = @min(hi, @max(t0, t1));
            }
            if (!(hi > lo)) return;
            const steep = nd.steep;
            const first = @floor(lo);
            const last = @ceil(hi) - 1; // última fila (o columna) tocada
            j.step(buf, nd, fy0, fy1, first, lo, hi);
            if (last > first) j.step(buf, nd, fy0, fy1, last, lo, hi);
            if (last - first < 2) return;
            // filas interiores enteras, de 8 en 8: cálculo en vector, suma a los píxeles una a una
            const V = @Vector(8, f32);
            const VI = @Vector(8, i32);
            const lane: V = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const ci0: i32 = @as(i32, @intFromFloat(first)) + 1;
            const ci1: i32 = @intFromFloat(last);
            const by0: i32 = @intFromFloat(fy0);
            const by1: i32 = @intFromFloat(fy1);
            const wi: i32 = @intCast(j.w);
            const big: V = @splat(1e6);
            const lane_i: VI = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const dummy_idx: i32 = @intCast(buf.len - 1);
            var c = ci0;
            while (c < ci1) : (c += 8) {
                const n: usize = @intCast(@min(8, ci1 - c));
                const cv: V = @as(V, @splat(@floatFromInt(c))) + lane;
                const rel = cv - @as(V, @splat(pa));
                const b0v = @as(V, @splat(pb)) + @as(V, @splat(g)) * rel;
                const b1v = b0v + @as(V, @splat(g));
                const inkv = @as(V, @splat(ka)) * (@as(V, @splat(1)) - (rel + @as(V, @splat(0.5))) * @as(V, @splat(inv)));
                const f0v = @floor(b0v);
                const f1v = @floor(b1v);
                const fracv = @min(@abs(@max(f0v, f1v) - b0v) * @as(V, @splat(invg)), @as(V, @splat(1)));
                const v0v = @select(f32, f0v == f1v, inkv, inkv * fracv);
                const v1v = inkv - v0v;
                const ixa: VI = @intFromFloat(@max(@min(f0v, big), -big));
                const ixb: VI = @intFromFloat(@max(@min(f1v, big), -big));
                // índices en vector; lo que cae fuera (o el segundo píxel si no hay corte) va a
                // una celda de descarte al final del búfer
                const ccv: VI = @as(VI, @splat(c)) + lane_i;
                const dummy: VI = @splat(dummy_idx);
                const wv: VI = @splat(wi);
                var id0: VI = undefined;
                var id1: VI = undefined;
                if (steep) {
                    const rowb = (ccv - @as(VI, @splat(by0))) * wv;
                    const in0 = (ixa >= @as(VI, @splat(0))) & (ixa < wv);
                    const in1 = (ixb >= @as(VI, @splat(0))) & (ixb < wv) & (f0v != f1v);
                    id0 = @select(i32, in0, rowb + ixa, dummy);
                    id1 = @select(i32, in1, rowb + ixb, dummy);
                } else {
                    const colok = (ccv >= @as(VI, @splat(0))) & (ccv < wv);
                    const in0 = colok & (ixa >= @as(VI, @splat(by0))) & (ixa < @as(VI, @splat(by1)));
                    const in1 = colok & (ixb >= @as(VI, @splat(by0))) & (ixb < @as(VI, @splat(by1))) & (f0v != f1v);
                    id0 = @select(i32, in0, (ixa - @as(VI, @splat(by0))) * wv + ccv, dummy);
                    id1 = @select(i32, in1, (ixb - @as(VI, @splat(by0))) * wv + ccv, dummy);
                }
                for (0..n) |l| {
                    buf[@intCast(id0[l])] += v0v[l];
                    buf[@intCast(id1[l])] += v1v[l];
                }
            }
        }
        /// Una fila (o columna) c0 del eje mayor, recortada a [lo, hi].
        fn step(j: *const @This(), buf: []f32, nd: Needle, fy0: f32, fy1: f32, c0: f32, lo: f32, hi: f32) void {
            const pa = nd.pa;
            const pb = nd.pb;
            const g = nd.g;
            const steep = nd.steep;
            const ua = @max(c0, lo);
            const ub = @min(c0 + 1, hi);
            if (!(ub > ua)) return;
            const um = (ua + ub) * 0.5;
            const ink = nd.ka * (ub - ua) * (1 - (um - pa) * nd.inv);
            const b0 = pb + g * (ua - pa);
            const b1 = pb + g * (ub - pa);
            const f0 = @floor(b0);
            const f1 = @floor(b1);
            const cm = c0 + 0.5;
            if (f0 == f1) {
                if (steep) j.deposit(buf, fy0, fy1, b0, cm, ink) else j.deposit(buf, fy0, fy1, cm, b0, ink);
                return;
            }
            // el tramo cruza al píxel vecino del eje menor: se reparte por la parte de cada uno
            const cut = @max(f0, f1);
            const frac = @min(@abs(cut - b0) * nd.invg / (ub - ua), 1);
            if (steep) {
                j.deposit(buf, fy0, fy1, b0, cm, ink * frac);
                j.deposit(buf, fy0, fy1, b1, cm, ink * (1 - frac));
            } else {
                j.deposit(buf, fy0, fy1, cm, b0, ink * frac);
                j.deposit(buf, fy0, fy1, cm, b1, ink * (1 - frac));
            }
        }
    };
    var job = Job{ .needles = needles, .w = w, .h = h, .region = region, .sink = sink };
    needle_ns.store(0, .monotonic);

    const tp = std.time.nanoTimestamp();
    parallel.forEach(nb, &job, Job.run);
    if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("agujas: paralelo {d} ms, suma {d} ms\n", .{ @divTrunc(std.time.nanoTimestamp() - tp, 1000000), @divTrunc(needle_ns.load(.monotonic), 1000000) });
    if (job.failed.load(.monotonic)) return error.OutOfMemory;
    return true;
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
