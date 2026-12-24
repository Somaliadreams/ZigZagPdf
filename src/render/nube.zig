//! Nubes de agujas: un path cuyos subtrayectos son casi todos triángulos (o tiras) finísimos y
//! largos que se cortan entre sí. Con miles de piezas por debajo del píxel, sumar áreas y recortar
//! a 1 (raster.fill) cuenta dos veces lo que se solapa. Aquí la cobertura es la de la unión, por
//! muestreo: SUB líneas por fila de píxeles y hasta 64 muestras por línea y píxel, un bit cada una.
//! Cada pieza convexa enciende las muestras que caen dentro. Si todas giran en el mismo sentido,
//! con la regla no nula una muestra está dentro si lo está de alguna pieza, así que el resultado es
//! el índice de giro de verdad en cada muestra, sin suponer nada de cómo se reparten las piezas.
const std = @import("std");
const geom = @import("geom.zig");
const parallel = @import("../parallel.zig");
const Path = geom.Path;
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const Allocator = std.mem.Allocator;

/// Líneas de muestras por fila. (Una aguja mucho más fina que la separación entre muestras solo
/// enciende algunas, al azar: con 8 líneas eso se veía como ruido.)
pub const SUB = 32;
/// Vértices como mucho de una pieza.
const MAXV = 16;
/// Área de la región a partir de la cual no compensa.
pub const MAX_AREA: usize = 4 << 20;

/// Área (px²) que pueden sumar en total las piezas que giran al revés que las demás. Al redondear sus
/// coordenadas, un triángulo casi degenerado puede darse la vuelta; por debajo de esto ni juntándose
/// todas en un píxel cambiarían su color.
const MAX_BACK: f64 = 1.0 / 1024.0;

/// Muestras por línea y píxel según el tamaño de la región (la memoria se queda en unos 300 MB).
pub fn wordBits(area: usize) u8 {
    return if (area <= (5 << 18)) 64 else if (area <= (5 << 19)) 32 else 16;
}

/// Parte de una pieza entre dos rectas: líneas de muestras [t0, t1) de la región y, en la línea
/// t0 + k, el tramo [x + g·k, x + g·k + w + gw·k) en píxeles.
pub const Span = struct { t0: i32, t1: i32, x: f32, g: f32, w: f32, gw: f32 };

/// Descompone un path en piezas convexas. Los puentes de ida y vuelta entre piezas se anulan y cada
/// ciclo que se cierra es una pieza: la suma de los índices de giro no cambia.
pub const Builder = struct {
    m: Matrix,
    region: IRect,
    stk: std.ArrayList([2]f64) = .empty,
    /// área (px²) de las piezas que giran en cada sentido
    turn: [2]f64 = .{ 0, 0 },
    pieces: usize = 0,
    needles: usize = 0,

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.stk.deinit(gpa);
    }

    /// ¿Son agujas casi todas las piezas vistas?
    pub fn isCloud(b: *const Builder) bool {
        return b.needles > 0 and b.needles * 10 >= b.pieces * 9;
    }

    /// false: no es una nube (hay curvas, piezas cóncavas o giros opuestos).
    pub fn feed(b: *Builder, gpa: Allocator, path: *const Path, out: *std.ArrayList(Span)) !bool {
        const pts = path.pts.items;
        const stk = &b.stk;
        var pi: usize = 0;
        for (path.verbs.items) |v| switch (v) {
            .curve => return false,
            .move => {
                if (!try b.finish(gpa, out)) return false;
                stk.clearRetainingCapacity();
                try stk.append(gpa, pts[pi]);
                pi += 1;
            },
            .line => {
                const p = pts[pi];
                pi += 1;
                const n = stk.items.len;
                // ¿cierra un ciclo corto?
                var k: usize = 1;
                const lim = @min(n, MAXV);
                while (k <= lim) : (k += 1) {
                    const q = stk.items[n - k];
                    if (q[0] == p[0] and q[1] == p[1]) break;
                }
                if (k <= lim) {
                    if (k >= 3 and !try b.piece(gpa, stk.items[n - k ..], out)) return false;
                    stk.items.len = n - k + 1;
                } else {
                    if (n >= 65536) return false;
                    try stk.append(gpa, p);
                }
            },
            .close => if (!try b.finish(gpa, out)) return false,
        };
        return b.isCloud() or b.pieces == 0;
    }

    /// Cierra el subtrayecto en curso.
    pub fn finish(b: *Builder, gpa: Allocator, out: *std.ArrayList(Span)) !bool {
        const n = b.stk.items.len;
        if (n < 2) return true;
        if (n > MAXV) return false;
        if (n >= 3 and !try b.piece(gpa, b.stk.items, out)) return false;
        b.stk.items.len = 1;
        return true;
    }

    fn piece(b: *Builder, gpa: Allocator, src: []const [2]f64, out: *std.ArrayList(Span)) !bool {
        const n = src.len;
        var p: [MAXV][2]f64 = undefined;
        const ox: f64 = @floatFromInt(b.region.x0);
        const oy: f64 = @floatFromInt(b.region.y0);
        for (src, p[0..n]) |s, *q| {
            const d = b.m.apply(s[0], s[1]);
            q.* = .{ d[0] - ox, d[1] - oy };
            if (!(@abs(q[0]) < 1e7) or !(@abs(q[1]) < 1e7)) return false;
        }
        var area2: f64 = 0;
        var long2: f64 = 0;
        for (0..n) |i| {
            const a = p[i];
            const c = p[if (i + 1 == n) 0 else i + 1];
            if (i > 0) area2 += (a[0] - p[0][0]) * (c[1] - p[0][1]) - (c[0] - p[0][0]) * (a[1] - p[0][1]);
            const dx = c[0] - a[0];
            const dy = c[1] - a[1];
            long2 = @max(long2, dx * dx + dy * dy);
        }
        if (area2 == 0) return true;
        const sg: i8 = if (area2 > 0) 1 else -1;
        b.turn[@intFromBool(sg > 0)] += @abs(area2) / 2;
        if (@min(b.turn[0], b.turn[1]) > MAX_BACK) return false;
        if (n > 3 and !convex(p[0..n], sg)) return false;
        b.pieces += 1;
        const width = @abs(area2) / @sqrt(long2) / (if (n == 3) @as(f64, 1) else 2);
        // fina y alargada; los triángulos de menos de un píxel también (la punta de una aguja vista
        // de lejos), pero una nube de cuadritos sueltos no se solapa: esa, por áreas
        if (width < 0.5 and (long2 > 16 * width * width) and (n == 3 or long2 >= 16)) b.needles += 1 else if (n == 3 and long2 < 1) b.needles += 1;
        try b.spans(gpa, p[0..n], out);
        return true;
    }

    fn convex(p: []const [2]f64, sg: i8) bool {
        const n = p.len;
        const s: f64 = @floatFromInt(sg);
        var flips: usize = 0;
        var last: f64 = 0;
        for (0..n + 1) |i| {
            const a = p[i % n];
            const c = p[(i + 1) % n];
            const d = p[(i + 2) % n];
            if (((c[0] - a[0]) * (d[1] - c[1]) - (c[1] - a[1]) * (d[0] - c[0])) * s < 0) return false;
            const dy = c[1] - a[1];
            if (dy != 0) {
                if (last * dy < 0) flips += 1;
                last = dy;
            }
        }
        return flips <= 2;
    }

    /// Primera línea de muestras en y o por debajo.
    inline fn line(y: f64) f64 {
        return @ceil(y * SUB - 0.5);
    }

    fn spans(b: *Builder, gpa: Allocator, p: []const [2]f64, out: *std.ArrayList(Span)) !void {
        const n = p.len;
        var ys: [MAXV]f64 = undefined;
        for (p, 0..) |q, i| {
            var j = i;
            while (j > 0 and ys[j - 1] > q[1]) : (j -= 1) ys[j] = ys[j - 1];
            ys[j] = q[1];
        }
        const tmax: f64 = @floatFromInt(b.region.h() * SUB);
        for (0..n - 1) |i| {
            const ta = @max(line(ys[i]), 0);
            const tb = @min(line(ys[i + 1]), tmax);
            if (!(ta < tb)) continue;
            // los dos lados que cruzan esta franja
            const ym = (ys[i] + ys[i + 1]) / 2;
            const y0 = (ta + 0.5) / SUB;
            var x: [2]f64 = undefined;
            var g: [2]f64 = undefined;
            var xm: [2]f64 = undefined;
            var k: usize = 0;
            for (0..n) |e| {
                const a = p[e];
                const c = p[if (e + 1 == n) 0 else e + 1];
                if ((a[1] <= ym) == (c[1] <= ym) or k == 2) continue;
                // siempre desde el extremo de arriba: un lado común a dos piezas da lo mismo
                const u = if (a[1] < c[1]) a else c;
                const v = if (a[1] < c[1]) c else a;
                g[k] = (v[0] - u[0]) / (v[1] - u[1]);
                x[k] = u[0] + g[k] * (y0 - u[1]);
                xm[k] = u[0] + g[k] * (ym - u[1]);
                k += 1;
            }
            if (k != 2) continue;
            const l: usize = if (xm[0] <= xm[1]) 0 else 1;
            try out.append(gpa, .{
                .t0 = @intFromFloat(ta),
                .t1 = @intFromFloat(tb),
                .x = @floatCast(x[l]),
                .g = @floatCast(g[l] / SUB),
                .w = @floatCast(x[1 - l] - x[l]),
                .gw = @floatCast((g[1 - l] - g[l]) / SUB),
            });
        }
    }
};

const F = @Vector(SUB, f32);
/// Sitio de la primera muestra de cada línea dentro de su casilla (van der Corput: que las líneas
/// de una fila no miren todas en las mismas columnas).
const JIT: F = blk: {
    var j: [SUB]f32 = undefined;
    for (&j, 0..) |*v, i| v.* = (@as(f32, @floatFromInt(@bitReverse(@as(LineIdx, i)))) + 0.5) / SUB;
    break :blk j;
};
const LineIdx = std.math.Log2Int(std.meta.Int(.unsigned, SUB));
const LINES: F = blk: {
    var j: [SUB]f32 = undefined;
    for (&j, 0..) |*v, i| v.* = i;
    break :blk j;
};

/// Enciende en `buf` (filas de w píxeles, SUB palabras por píxel, desde la fila `base`) las muestras
/// de `s` que caen en las filas [r0, r1).
pub fn add(comptime W: type, buf: []W, w: usize, base: usize, s: Span, r0: usize, r1: usize) void {
    const BITS = @bitSizeOf(W);
    const ra = @max(r0, @as(usize, @intCast(s.t0)) / SUB);
    const rb = @min(r1, (@as(usize, @intCast(s.t1)) + SUB - 1) / SUB);
    if (ra >= rb) return;
    const bitsf: F = @splat(BITS);
    const x: F = @as(F, @splat(s.x)) * bitsf;
    const g: F = @as(F, @splat(s.g)) * bitsf;
    const ww: F = @as(F, @splat(s.w)) * bitsf;
    const gw: F = @as(F, @splat(s.gw)) * bitsf;
    const len: F = @splat(@floatFromInt(s.t1 - s.t0));
    const top: F = @splat(@floatFromInt(w * BITS));
    const zero: F = @splat(0);
    var k: F = @as(F, @splat(@floatFromInt(@as(i32, @intCast(ra * SUB)) - s.t0))) + LINES;
    for (ra..rb) |r| {
        defer k += @splat(SUB);
        const a = x + g * k - JIT;
        const e = a + ww + gw * k;
        const ca = @max(@ceil(a), zero);
        const ce = @min(@ceil(e), top);
        const ok = (ca < ce) & (k >= zero) & (k < len);
        var hit: std.meta.Int(.unsigned, SUB) = @bitCast(ok);
        if (hit == 0) continue;
        const ia: [SUB]i32 = @as(@Vector(SUB, i32), @intFromFloat(@min(ca, top)));
        const ie: [SUB]i32 = @as(@Vector(SUB, i32), @intFromFloat(@max(ce, zero)));
        const row = buf[(r - base) * w * SUB ..][0 .. w * SUB];
        while (hit != 0) : (hit &= hit - 1) {
            const l = @ctz(hit);
            const u: usize = @intCast(ia[l]);
            const v: usize = @as(usize, @intCast(ie[l])) - 1;
            const pu = u / BITS;
            const pv = v / BITS;
            const full = ~@as(W, 0);
            const mu = full << @intCast(u % BITS);
            const mv = full >> @intCast(BITS - 1 - v % BITS);
            if (pu == pv) {
                row[pu * SUB + l] |= mu & mv;
            } else {
                row[pu * SUB + l] |= mu;
                for (pu + 1..pv) |q| row[q * SUB + l] = full;
                row[pv * SUB + l] |= mv;
            }
        }
    }
}

/// Cobertura de `cov.len` píxeles a partir de sus muestras. false: ninguna encendida.
pub fn coverage(comptime W: type, px: []const W, cov: []f32) bool {
    const inv: f32 = 1.0 / @as(comptime_float, @bitSizeOf(W) * SUB);
    var any = false;
    for (cov, 0..) |*c, i| {
        var n: u32 = 0;
        const q: @Vector(SUB, W) = px[i * SUB ..][0..SUB].*;
        if (@reduce(.Or, q) != 0) {
            n = @reduce(.Add, @as(@Vector(SUB, u32), @popCount(q)));
            any = true;
        }
        c.* = @as(f32, @floatFromInt(n)) * inv;
    }
    return any;
}

/// Pinta las filas [y0, y1) de la región a partir de `buf` (que empieza en la fila y0).
pub fn emitRows(comptime W: type, buf: []const W, w: usize, region: IRect, y0: usize, y1: usize, sink: anytype) void {
    var cov: [1024]f32 = undefined;
    for (y0..y1) |y| {
        var x: usize = 0;
        while (x < w) : (x += cov.len) {
            const n: usize = @min(cov.len, w - x); // (con tipo: @min lo estrecharía a u11 y n * SUB no cabe)
            if (coverage(W, buf[((y - y0) * w + x) * SUB ..][0 .. n * SUB], cov[0..n]))
                sink.span(region.y0 + @as(i32, @intCast(y)), region.x0 + @as(i32, @intCast(x)), cov[0..n]);
        }
    }
}

/// Rellena `path` (regla no nula) si es una nube de agujas. false: no lo es y no se ha pintado nada.
pub fn fill(gpa: Allocator, path: *const Path, m: Matrix, region: IRect, sink: anytype) !bool {
    if (path.verbs.items.len < 4000 or region.isEmpty() or region.area() > MAX_AREA) return false;
    var b = Builder{ .m = m, .region = region };
    defer b.deinit(gpa);
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(gpa);
    if (!try b.feed(gpa, path, &list) or !try b.finish(gpa, &list) or !b.isCloud()) return false;
    const BH = 16;
    const Job = struct {
        spans: []const Span,
        region: IRect,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn run(j: *@This(), bi: usize) void {
            const w = j.region.w();
            const y0 = bi * BH;
            const y1 = @min(j.region.h(), y0 + BH);
            const hgpa = @import("../heap.zig").gpa;
            const buf = hgpa.alloc(u64, (y1 - y0) * w * SUB) catch return j.failed.store(true, .monotonic);
            defer hgpa.free(buf);
            @memset(buf, 0);
            for (j.spans) |s| add(u64, buf, w, y0, s, y0, y1);
            emitRows(u64, buf, w, j.region, y0, y1, j.sink);
        }
    };
    var job = Job{ .spans = list.items, .region = region, .sink = sink };
    parallel.forEach((region.h() + BH - 1) / BH, &job, Job.run);
    if (job.failed.load(.monotonic)) return error.OutOfMemory;
    return true;
}

const TestSink = struct {
    img: []f32,
    w: usize,
    pub fn span(s: *const @This(), y: i32, x0: i32, cov: []const f32) void {
        @memcpy(s.img[@as(usize, @intCast(y)) * s.w + @as(usize, @intCast(x0)) ..][0..cov.len], cov);
    }
};

test "nube: la unión no cuenta dos veces los solapes" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    // 1500 agujas idénticas de 0,25 px de base: la unión es una sola
    for (0..1500) |_| {
        try p.moveTo(gpa, 10.0, 5);
        try p.lineTo(gpa, 10.25, 5);
        try p.lineTo(gpa, 10.0, 45);
        try p.close(gpa);
    }
    // y dos tiras de un píxel, alineadas y juntas: macizas
    for (0..2) |i| {
        const x: f64 = @floatFromInt(20 + i);
        try p.moveTo(gpa, x, 5);
        try p.lineTo(gpa, x + 1, 5);
        try p.lineTo(gpa, x + 1, 45);
        try p.lineTo(gpa, x, 45);
        try p.close(gpa);
    }
    const img = try gpa.alloc(f32, 50 * 50);
    defer gpa.free(img);
    @memset(img, 0);
    const sink = TestSink{ .img = img, .w = 50 };
    try std.testing.expect(try fill(gpa, &p, .{}, .{ .x1 = 50, .y1 = 50 }, &sink));
    var sum: f32 = 0;
    for (0..50) |y| for (0..15) |x| {
        sum += img[y * 50 + x];
    };
    try std.testing.expectApproxEqAbs(@as(f32, 5), sum, 0.05);
    for (5..45) |y| {
        try std.testing.expectEqual(@as(f32, 0), img[y * 50 + 19]);
        try std.testing.expectEqual(@as(f32, 1), img[y * 50 + 20]);
        try std.testing.expectEqual(@as(f32, 1), img[y * 50 + 21]);
        try std.testing.expectEqual(@as(f32, 0), img[y * 50 + 22]);
    }
    // una pieza diminuta del revés (un triángulo que el redondeo ha dado la vuelta) no lo cambia, ni
    // al final ni al principio
    var q = Path{};
    defer q.deinit(gpa);
    try q.moveTo(gpa, 30, 5);
    try q.lineTo(gpa, 30, 5.0001);
    try q.lineTo(gpa, 30.0001, 5);
    try q.close(gpa);
    const speck = q.verbs.items.len;
    try q.verbs.appendSlice(gpa, p.verbs.items);
    try q.pts.appendSlice(gpa, p.pts.items);
    try q.verbs.appendSlice(gpa, q.verbs.items[0..speck]);
    try q.pts.appendSlice(gpa, q.pts.items[0..3]);
    const im2 = try gpa.alloc(f32, 50 * 50);
    defer gpa.free(im2);
    @memset(im2, 0);
    const sink2 = TestSink{ .img = im2, .w = 50 };
    try std.testing.expect(try fill(gpa, &q, .{}, .{ .x1 = 50, .y1 = 50 }, &sink2));
    for (img, im2) |a, c| try std.testing.expectApproxEqAbs(a, c, 1.0 / 255.0);
    // con giros opuestos la regla no nula no es la unión: no se acepta
    try p.moveTo(gpa, 30, 5);
    try p.lineTo(gpa, 30, 45);
    try p.lineTo(gpa, 30.25, 5);
    try p.close(gpa);
    try std.testing.expect(!try fill(gpa, &p, .{}, .{ .x1 = 50, .y1 = 50 }, &sink));
}
