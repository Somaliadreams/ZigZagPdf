//! Cobertura de paths con miles de subtrayectos más finos que un píxel, que se solapan entre sí.
//!
//! El área con signo de cada píxel (raster.fill) es la integral exacta del índice de giro, pero no
//! dice cuánto de ella está repetido. Aquí se mide sobre la geometría: SUB líneas de muestras por
//! fila de píxeles, y en cada una el índice de giro de verdad de todos sus puntos. De cada píxel
//! salen la parte cubierta según la regla (U) y la media de |giro| (P). P − U es lo que el área
//! cuenta de más, y la cobertura es área − (P − U): exacta si no hay solapes, aunque las piezas
//! sean tan finas que casi ninguna línea de muestras las toque. Donde el solape es la norma
//! (P > 1) o hay giros de los dos signos, la cobertura es U.
const std = @import("std");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const parallel = @import("../parallel.zig");
const heap = @import("../heap.zig");
const IRect = geom.IRect;
const Edges = raster.Edges;
const FillRule = raster.FillRule;

/// Líneas de muestras por fila de píxeles.
const SUB = 16;
/// Casillas por píxel de una línea con muchos cruces.
const BINS = 16;
/// Filas por banda (fijas: el resultado no depende del número de hilos).
const BH = 16;
/// Tope de entradas arista×banda (~128 MiB) y aristas activas por fila para evitar OOM/timeout hostil.
const MAX_BAND_EDGES: usize = 8_000_000;
const MAX_ROW_EDGES: usize = 32_768;

const Ed = struct { ya: f64, yb: f64, xa: f64, g: f64, d: i32 };
const Cross = struct { x: f32, d: i32 };

/// Área con signo de las filas de una banda (raster.fillRows sin aplicar la regla).
const AreaSink = struct {
    pub const raw = true;
    a: []f32,
    w: usize,
    x0: i32,
    y0: i32,
    pub fn span(s: *const AreaSink, y: i32, x: i32, v: []const f32) void {
        const o = @as(usize, @intCast(y - s.y0)) * s.w + @as(usize, @intCast(x - s.x0));
        @memcpy(s.a[o..][0..v.len], v);
    }
};

/// Como raster.fill. `region`: zona no vacía dentro de la caja de las aristas.
pub fn fill(edges: *const Edges, rule: FillRule, region: IRect, sink: anytype) std.mem.Allocator.Error!void {
    const gpa = heap.gpa;
    const nb = (region.h() + BH - 1) / BH;
    // aristas de cada banda, en su orden
    const off = try gpa.alloc(usize, nb + 1);
    defer gpa.free(off);
    @memset(off, 0);
    for (edges.lines.items) |l| {
        const b = bandsOf(l, region, nb) orelse continue;
        for (b[0]..b[1]) |i| off[i + 1] += 1;
    }
    for (1..nb + 1) |i| off[i] += off[i - 1];
    if (off[nb] > MAX_BAND_EDGES) {
        return raster.fillRows(gpa, edges, rule, .normal, region, region.y0, region.y1, sink);
    }
    const lines = try gpa.alloc(raster.Line, off[nb]);
    defer gpa.free(lines);
    for (edges.lines.items) |l| {
        const b = bandsOf(l, region, nb) orelse continue;
        for (b[0]..b[1]) |i| {
            lines[off[i]] = l;
            off[i] += 1;
        }
    }
    // (cada principio ha avanzado hasta el siguiente)
    const Job = struct {
        lines: []raster.Line,
        off: []const usize,
        edges: *const Edges,
        rule: FillRule,
        region: IRect,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn run(j: *@This(), i: usize) void {
            const y0 = j.region.y0 + @as(i32, @intCast(i * BH));
            const a = if (i == 0) 0 else j.off[i - 1];
            if (a == j.off[i]) return;
            var e = j.edges.*;
            e.lines = .{ .items = j.lines[a..j.off[i]], .capacity = j.off[i] - a };
            band(&e, j.rule, j.region, y0, @min(j.region.y1, y0 + BH), j.sink) catch j.failed.store(true, .monotonic);
        }
    };
    var job = Job{ .lines = lines, .off = off, .edges = edges, .rule = rule, .region = region, .sink = sink };
    parallel.forEach(nb, &job, Job.run);
    if (job.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Bandas [a, b) que toca una arista (con las mismas cuentas en f32 que raster.fillRows, y una fila
/// de margen).
fn bandsOf(l: raster.Line, region: IRect, nb: usize) ?[2]usize {
    if (l.y0 == l.y1) return null;
    const oy: f32 = @floatFromInt(region.y0);
    const hf: f32 = @floatFromInt(nb * BH);
    const lo = @min(l.y0, l.y1) - oy - 1;
    const hi = @max(l.y0, l.y1) - oy + 1;
    if (!(hi > 0 and lo < hf)) return null;
    const a: usize = @intFromFloat(@max(lo, 0) / BH);
    const b: usize = @intFromFloat(@min(hi, hf) / BH);
    return .{ a, @min(b + 1, nb) };
}

/// Suma v en [a, b) (píxeles) a la fila de diferencias `r`.
inline fn addSpan(r: []f32, a: f32, b: f32, v: f32) void {
    const ia: usize = @intFromFloat(a);
    const ib: usize = @intFromFloat(b);
    const fa = a - @as(f32, @floatFromInt(ia));
    const fb = b - @as(f32, @floatFromInt(ib));
    r[ia] += v * (1 - fa);
    r[ia + 1] += v * fa;
    r[ib] -= v * (1 - fb);
    r[ib + 1] -= v * fb;
}

fn band(edges: *const Edges, rule: FillRule, region: IRect, y0: i32, y1: i32, sink: anytype) !void {
    const gpa = heap.gpa;
    const w = region.w();
    const h: usize = @intCast(y1 - y0);
    const wf: f32 = @floatFromInt(w);
    const ox: f64 = @floatFromInt(region.x0);
    const oy: f64 = @floatFromInt(y0);

    // aristas de la banda, por su y mínima
    var es: std.ArrayList(Ed) = .empty;
    defer es.deinit(gpa);
    for (edges.lines.items) |l| {
        const up = l.y0 < l.y1;
        const ya = @as(f64, if (up) l.y0 else l.y1) - oy;
        const yb = @as(f64, if (up) l.y1 else l.y0) - oy;
        if (!(yb > ya) or yb <= 0 or ya >= @as(f64, @floatFromInt(h))) continue;
        // (las que no cruzan ninguna línea de muestras solo cuentan en el área)
        if (@ceil(ya * SUB - 0.5) == @ceil(yb * SUB - 0.5)) continue;
        const xa = @as(f64, if (up) l.x0 else l.x1) - ox;
        const xb = @as(f64, if (up) l.x1 else l.x0) - ox;
        const g = (xb - xa) / (yb - ya);
        if (!std.math.isFinite(xa) or !std.math.isFinite(g)) continue;
        try es.append(gpa, .{ .ya = ya, .yb = yb, .xa = xa, .g = g, .d = if (up) 1 else -1 });
    }
    std.mem.sort(Ed, es.items, {}, struct {
        fn lt(_: void, a: Ed, b: Ed) bool {
            return a.ya < b.ya;
        }
    }.lt);

    const mem = try gpa.alloc(f32, w * h + 4 * (w + 2));
    defer gpa.free(mem);
    @memset(mem, 0);
    const area = mem[0 .. w * h];
    const asink = AreaSink{ .a = area, .w = w, .x0 = region.x0, .y0 = y0 };
    try raster.fillRows(gpa, edges, rule, .normal, region, y0, y1, &asink);
    const du = mem[w * h ..][0 .. w + 2]; // cubierto
    const dp = mem[w * h + (w + 2) ..][0 .. w + 2]; // |giro|
    const dn = mem[w * h + 2 * (w + 2) ..][0 .. w + 2]; // giro
    const cov = mem[w * h + 3 * (w + 2) ..][0..w];
    const bins = try gpa.alloc(i32, w * BINS + 1);
    defer gpa.free(bins);
    @memset(bins, 0);
    var act: std.ArrayList(u32) = .empty;
    defer act.deinit(gpa);
    var xs: std.ArrayList(Cross) = .empty;
    defer xs.deinit(gpa);
    // ordenar los cruces exactos evita la cuantización de BINS=16 en tramas muy finas;
    // solo se pasa a casillas en filas patológicas con decenas de miles de cruces
    const many = @max(16384, w * 16);

    var next: usize = 0;
    for (0..h) |y| {
        const fy: f64 = @floatFromInt(y);
        while (next < es.items.len and es.items[next].ya < fy + 1) : (next += 1) try act.append(gpa, @intCast(next));
        var k: usize = 0;
        while (k < act.items.len) {
            if (es.items[act.items[k]].yb <= fy) _ = act.swapRemove(k) else k += 1;
        }
        const use_samples = act.items.len > 0 and act.items.len <= MAX_ROW_EDGES;
        if (use_samples) {
            @memset(du, 0);
            @memset(dp, 0);
            @memset(dn, 0);
            for (0..SUB) |si| {
                const sy = fy + (@as(f64, @floatFromInt(si)) + 0.5) / SUB;
                xs.clearRetainingCapacity();
                try xs.ensureTotalCapacity(gpa, act.items.len);
                for (act.items) |ei| {
                    const e = es.items[ei];
                    if (e.ya > sy or e.yb <= sy) continue;
                    const x: f32 = @floatCast(e.xa + (sy - e.ya) * e.g);
                    if (!std.math.isFinite(x)) continue;
                    xs.appendAssumeCapacity(.{ .x = std.math.clamp(x, 0, wf), .d = e.d });
                }
                const it = xs.items;
                if (it.len < 2) continue;
                if (it.len <= many) {
                    sortCross(it);
                    var wind: i32 = 0;
                    for (it[0 .. it.len - 1], it[1..]) |c, n| {
                        wind += c.d;
                        if (wind == 0 or !(n.x > c.x)) continue;
                        const v: f32 = @floatFromInt(wind);
                        if (rule == .nonzero or wind & 1 != 0) addSpan(du, c.x, n.x, 1);
                        addSpan(dp, c.x, n.x, @abs(v));
                        addSpan(dn, c.x, n.x, v);
                    }
                } else {
                    // muestra en el centro de cada casilla
                    for (it) |c| bins[@intFromFloat(@ceil(@max(0, c.x * BINS - 0.5)))] += c.d;
                    var wind: i32 = 0;
                    for (0..w) |x| {
                        var u: i32 = 0;
                        var p: i32 = 0;
                        var n: i32 = 0;
                        for (bins[x * BINS ..][0..BINS]) |*b| {
                            wind += b.*;
                            b.* = 0;
                            const in = if (rule == .nonzero) wind != 0 else wind & 1 != 0;
                            u += @intFromBool(in);
                            p +|= @intCast(@min(@abs(wind), 1 << 24));
                            n +|= std.math.clamp(wind, -(1 << 24), 1 << 24);
                        }
                        addPixel(du, x, u);
                        addPixel(dp, x, p);
                        addPixel(dn, x, n);
                    }
                    bins[w * BINS] = 0;
                }
            }
        }
        // cobertura de la fila
        const ar = area[y * w ..][0..w];
        const have = use_samples;
        var u: f32 = 0;
        var p: f32 = 0;
        var n: f32 = 0;
        var lo: usize = w;
        var hi: usize = 0;
        for (0..w) |x| {
            if (have) {
                u += du[x];
                p += dp[x];
                n += dn[x];
            }
            const U = u / SUB;
            const P = p / SUB;
            const N = n / SUB;
            const one_sign = @abs(N) >= P - 1e-3;
            const c = if (!have) blk: {
                const a = @abs(ar[x]);
                if (rule == .evenodd) {
                    const m = @mod(a, 2.0);
                    break :blk if (m > 1.0) 2.0 - m else m;
                }
                break :blk a;
            } else if (one_sign and P <= 1) @abs(ar[x]) - (P - U) else U;
            cov[x] = std.math.clamp(c, 0, 1);
            if (cov[x] > 1e-4) {
                lo = @min(lo, x);
                hi = x + 1;
            } else cov[x] = 0;
        }
        if (hi > lo) sink.span(y0 + @as(i32, @intCast(y)), region.x0 + @as(i32, @intCast(lo)), cov[lo..hi]);
    }
}

/// Suma v/BINS al píxel x en una fila de diferencias.
inline fn addPixel(r: []f32, x: usize, v: i32) void {
    if (v == 0) return;
    const f = @as(f32, @floatFromInt(v)) / BINS;
    r[x] += f;
    r[x + 1] -= f;
}

fn sortCross(it: []Cross) void {
    if (it.len <= 24) {
        var q: usize = 1;
        while (q < it.len) : (q += 1) {
            const v = it[q];
            var z = q;
            while (z > 0 and it[z - 1].x > v.x) : (z -= 1) it[z] = it[z - 1];
            it[z] = v;
        }
    } else std.mem.sortUnstable(Cross, it, {}, struct {
        fn lt(_: void, a: Cross, b: Cross) bool {
            return a.x < b.x;
        }
    }.lt);
}

const TestSink = struct {
    v: *[4]f32,
    pub fn span(s: *const TestSink, y: i32, x: i32, c: []const f32) void {
        if (y == 0) for (c, 0..) |q, i| {
            s.v[@as(usize, @intCast(x)) + i] = q;
        };
    }
};

fn rect(e: *Edges, x0: f32, y0: f32, x1: f32, y1: f32) !void {
    const gpa = std.testing.allocator;
    var b = raster.EdgeBuilder{ .e = e, .gpa = gpa };
    try b.moveTo(x0, y0);
    try b.lineTo(x1, y0);
    try b.lineTo(x1, y1);
    try b.lineTo(x0, y1);
    try b.finish();
}

test "la cobertura es la de la unión, y sin solapes la del área exacta" {
    const gpa = std.testing.allocator;
    var e = Edges{};
    defer e.deinit(gpa);
    try rect(&e, 0, 0, 0.5, 1); // píxel 0: el mismo rectángulo dos veces
    try rect(&e, 0, 0, 0.5, 1);
    try rect(&e, 1, 0.01, 2, 0.02); // píxel 1: una línea que ninguna muestra toca
    try rect(&e, 2, 0, 2.5, 1); // píxel 2: mitades sin solape
    try rect(&e, 2.5, 0, 3, 1);
    var v = [_]f32{0} ** 4;
    try fill(&e, .nonzero, .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 1 }, &TestSink{ .v = &v });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), v[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), v[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), v[2], 1e-3);
    v = [_]f32{0} ** 4;
    try fill(&e, .evenodd, .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 1 }, &TestSink{ .v = &v });
    try std.testing.expectApproxEqAbs(@as(f32, 0), v[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), v[1], 1e-3);
}
