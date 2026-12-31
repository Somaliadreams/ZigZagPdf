//! Nubes de agujas: un path cuyos subtrayectos son casi todos triángulos (o tiras) finísimos y
//! largos que se cortan entre sí. Con miles de piezas por debajo del píxel, sumar áreas y recortar
//! a 1 (raster.fill) cuenta dos veces lo que se solapa. Aquí la cobertura es la de la unión, por
//! muestreo: SUB líneas por fila de píxeles y hasta 64 muestras por línea y píxel, un bit cada una.
//! Cada pieza convexa enciende las muestras que caen dentro. Si todas giran en el mismo sentido,
//! con la regla no nula una muestra está dentro si lo está de alguna pieza, así que el resultado es
//! el índice de giro de verdad en cada muestra, sin suponer nada de cómo se reparten las piezas.
//!
//! Entre las agujas puede haber lo que sea (polígonos, curvas, contornos con agujeros): son ciclos
//! cerrados como los demás, y su índice de giro, el de todos juntos, se calcula en cada línea de
//! muestras con sus cruces (Builder.rest). El total es la suma de los dos, y el de las agujas nunca
//! es negativo; mientras el otro tampoco lo sea, una muestra está dentro si lo está de alguno.
const std = @import("std");
const geom = @import("geom.zig");
const parallel = @import("../parallel.zig");
const raster = @import("raster.zig");
const Path = geom.Path;
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const Allocator = std.mem.Allocator;

/// Líneas de muestras por fila. (128 líneas × 64 muestras = 8192 muestras/px con van der Corput,
/// ~32× más fino que 8 bits y en caché L2/L3 con palabras nativas `u64`.)
pub const SUB = 128;
pub const Word = u64;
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
/// t0 + k, el tramo [x + g·k, x + g·k + w + gw·k) en píxeles (f64 para evitar pérdida de precisión
/// al multiplicar por BITS en x >= 512 o k grandes).
pub const Span = struct { t0: i32, t1: i32, x: f64, g: f64, w: f64, gw: f64 };

/// Arista de lo que no son agujas, en píxeles de la región y de arriba abajo. d: lo que cambia el
/// índice de giro al cruzarla de izquierda a derecha.
const Edge = struct { x: f64, y0: f64, y1: f64, g: f64, d: i32 };
/// Aristas de ese tipo como mucho (con más, no es una nube con cuatro cosas sueltas).
const MAX_REST: usize = 1 << 18;
/// Suma máxima de alturas (en filas de píxeles) de las aristas en `rest` (acota `lightRest` O(span × SUB)).
const MAX_REST_SPAN: f64 = 400_000.0;
/// Memoria máxima para los búferes de banda de `fillSpans`.
pub const MAX_BAND_BYTES: usize = 128 << 20;
const MAX_SPAN_REFS: usize = 128 << 20;

/// Comprueba si `spans` cabe en los topes de `fillSpans` (refs por banda y búfer de banda).
pub fn fitsSpans(spans: []const Span, region: IRect) bool {
    const w = region.w();
    const h = region.h();
    if (w == 0 or h == 0) return true;
    if (h > std.math.maxInt(i32) / SUB) return false;
    const BH: usize = if (w <= 1536) 4 else if (w <= 3072) 2 else 1;
    const band_bytes: usize = BH *| w *| SUB *| @sizeOf(Word);
    if (band_bytes == 0 or band_bytes > MAX_BAND_BYTES) return false;
    var total: usize = 0;
    for (spans) |s| {
        if (s.t1 <= s.t0 or s.t1 <= 0) continue;
        const ra: usize = @as(usize, @intCast(@max(0, s.t0))) / SUB;
        const rb: usize = @min(h, (@as(usize, @intCast(s.t1)) + SUB - 1) / SUB);
        if (ra >= rb) continue;
        const ba = ra / BH;
        const bb = (rb - 1) / BH;
        total +|= bb + 1 - ba;
        if (total > MAX_SPAN_REFS) return false;
    }
    return true;
}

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
    /// lo que no son agujas
    rest: std.ArrayList(Edge) = .empty,
    /// suma de alturas visibles (px) de las aristas en `rest`
    rest_span: f64 = 0,

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.stk.deinit(gpa);
        b.rest.deinit(gpa);
    }

    /// ¿Son agujas casi todas las piezas vistas?
    pub fn isCloud(b: *const Builder) bool {
        return b.needles > 0 and b.needles * 10 >= b.pieces * 9;
    }

    /// false: no es una nube (casi todo son otras cosas, o hay agujas de giros opuestos).
    pub fn feed(b: *Builder, gpa: Allocator, path: *const Path, out: *std.ArrayList(Span)) !bool {
        const pts = path.pts.items;
        const stk = &b.stk;
        var pi: usize = 0;
        for (path.verbs.items) |v| switch (v) {
            .curve => {
                const n = stk.items.len;
                if (n == 0) return false;
                if (n >= 65536) return false;
                const q = pts[pi..][0..3].*;
                pi += 3;
                try raster.flattenCubicUser(gpa, stk, stk.items[n - 1], q[0], q[1], q[2], 0.02 / @max(b.m.maxScale(), 1e-300));
                // (el final exacto: puede cerrar un ciclo con lo que venga)
                stk.items[stk.items.len - 1] = q[2];
            },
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
        // (lo que queda es un ciclo: puede llevar puentes, que recorridos a la ida y a la vuelta se anulan)
        if (n > MAXV) {
            b.pieces += 1;
            if (!try b.other(gpa, b.stk.items)) return false;
        } else if (n >= 3 and !try b.piece(gpa, b.stk.items, out)) return false;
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
        if (area2 == 0 and n == 3) return true;
        b.pieces += 1;
        const sg: i8 = if (area2 > 0) 1 else -1;
        if (n > 3 and (area2 == 0 or !convex(p[0..n], sg))) return b.other(gpa, src);
        const width = @abs(area2) / @sqrt(long2) / (if (n == 3) @as(f64, 1) else 2);
        // fina y alargada; los triángulos de menos de un píxel también (la punta de una aguja vista
        // de lejos), pero una nube de cuadritos sueltos no se solapa: esa, por áreas
        const needle = (width < 0.5 and long2 > 16 * width * width and (n == 3 or long2 >= 16)) or (n == 3 and long2 < 1);
        if (!needle) return b.other(gpa, src);
        b.needles += 1;
        b.turn[@intFromBool(sg > 0)] += @abs(area2) / 2;
        if (@min(b.turn[0], b.turn[1]) > MAX_BACK) return false;
        try b.spans(gpa, p[0..n], out);
        return true;
    }

    /// Un ciclo cualquiera: sus aristas, a `rest`.
    fn other(b: *Builder, gpa: Allocator, src: []const [2]f64) !bool {
        if (b.rest.items.len + src.len > MAX_REST) return false;
        const ox: f64 = @floatFromInt(b.region.x0);
        const oy: f64 = @floatFromInt(b.region.y0);
        const hf: f64 = @floatFromInt(b.region.h());
        var a = b.m.apply(src[src.len - 1][0], src[src.len - 1][1]);
        a = .{ a[0] - ox, a[1] - oy };
        for (src) |s| {
            var c = b.m.apply(s[0], s[1]);
            c = .{ c[0] - ox, c[1] - oy };
            defer a = c;
            if (!(@abs(c[0]) < 1e7) or !(@abs(c[1]) < 1e7)) return false;
            if (a[1] == c[1] or @max(a[1], c[1]) <= 0 or @min(a[1], c[1]) >= hf) continue;
            const u = if (a[1] < c[1]) a else c;
            const v = if (a[1] < c[1]) c else a;
            const g = (v[0] - u[0]) / (v[1] - u[1]);
            if (!std.math.isFinite(g)) continue;
            b.rest_span += @min(v[1], hf) - @max(u[1], 0);
            if (b.rest_span > MAX_REST_SPAN) return false;
            // (un ciclo de área positiva, como en piece, sube por su izquierda y da +1)
            try b.rest.append(gpa, .{ .x = u[0], .y0 = u[1], .y1 = v[1], .g = g, .d = if (c[1] < a[1]) 1 else -1 });
        }
        return true;
    }

    /// Enciende en `buf` (que empieza en la fila r0; null: solo cuenta) las muestras de las filas
    /// [r0, r1) que quedan dentro de `rest`. Devuelve en cuántas su índice de giro va al revés que
    /// el de las agujas: ahí la unión no es la respuesta.
    pub fn lightRest(b: *const Builder, comptime W: type, gpa: Allocator, buf: ?[]W, w: usize, r0: usize, r1: usize) !usize {
        const BITS = @bitSizeOf(W);
        const Cross = struct { x: f64, d: i32 };
        const lo: f64 = @floatFromInt(r0);
        const hi: f64 = @floatFromInt(r1);
        var near: std.ArrayList(Edge) = .empty;
        defer near.deinit(gpa);
        for (b.rest.items) |e| {
            if (e.y1 > lo and e.y0 < hi) try near.append(gpa, e);
        }
        if (near.items.len == 0) return 0;
        var cross: std.ArrayList(Cross) = .empty;
        defer cross.deinit(gpa);
        const sign: i32 = if (b.turn[1] >= b.turn[0]) 1 else -1;
        const top: f64 = @floatFromInt(w * BITS);
        var back: usize = 0;
        for (r0 * SUB..r1 * SUB) |t| {
            const y = (@as(f64, @floatFromInt(t)) + 0.5) / SUB;
            cross.clearRetainingCapacity();
            for (near.items) |e| {
                if (e.y0 <= y and y < e.y1) try cross.append(gpa, .{ .x = e.x + e.g * (y - e.y0), .d = e.d });
            }
            std.sort.pdq(Cross, cross.items, {}, struct {
                fn lt(_: void, p: Cross, q: Cross) bool {
                    return p.x < q.x;
                }
            }.lt);
            const l = t % SUB;
            var wind: i32 = 0;
            for (cross.items, 0..) |k, i| {
                wind += k.d * sign;
                if (wind == 0 or i + 1 == cross.items.len) continue;
                // (las mismas muestras que en add)
                const ua = std.math.clamp(@ceil(k.x * BITS - JIT[l]), 0, top);
                const ub = std.math.clamp(@ceil(cross.items[i + 1].x * BITS - JIT[l]), 0, top);
                if (!(ua < ub)) continue;
                const u: usize = @intFromFloat(ua);
                const v: usize = @as(usize, @intFromFloat(ub)) - 1;
                if (wind < 0) {
                    back += v + 1 - u;
                    continue;
                }
                const row = (buf orelse continue)[(t / SUB - r0) * w * SUB ..][0 .. w * SUB];
                const full = ~@as(W, 0);
                const mu = full << @intCast(u % BITS);
                const mv = full >> @intCast(BITS - 1 - v % BITS);
                const pu = u / BITS;
                const pv = v / BITS;
                if (pu == pv) {
                    row[pu * SUB + l] |= mu & mv;
                } else {
                    row[pu * SUB + l] |= mu;
                    for (pu + 1..pv) |q| row[q * SUB + l] = full;
                    row[pv * SUB + l] |= mv;
                }
            }
        }
        return back;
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
                if (!std.math.isFinite(g[k]) or !std.math.isFinite(x[k]) or !std.math.isFinite(xm[k])) return;
                k += 1;
            }
            if (k != 2) continue;
            const l: usize = if (xm[0] <= xm[1]) 0 else 1;
            try out.append(gpa, .{
                .t0 = @intFromFloat(ta),
                .t1 = @intFromFloat(tb),
                .x = x[l],
                .g = g[l] / SUB,
                .w = x[1 - l] - x[l],
                .gw = (g[1 - l] - g[l]) / SUB,
            });
        }
    }
};

/// Muestras con el giro al revés que se toleran en toda la región (redondeos en los bordes).
pub const MAX_BACK_BITS: usize = 64;

const VEC = 8;
const F = @Vector(VEC, f32);
/// Sitio de la primera muestra de cada línea dentro de su casilla (van der Corput: que las líneas
/// de una fila no miren todas en las mismas columnas).
const JIT: [SUB]f32 = blk: {
    var j: [SUB]f32 = undefined;
    for (&j, 0..) |*v, i| v.* = (@as(f32, @floatFromInt(@bitReverse(@as(LineIdx, i)))) + 0.5) / SUB;
    break :blk j;
};
const LineIdx = std.math.Log2Int(std.meta.Int(.unsigned, SUB));
const LINES: F = blk: {
    var j: [VEC]f32 = undefined;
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
    const bits_f64: f64 = @floatFromInt(BITS);
    const g: F = @splat(@floatCast(s.g * bits_f64));
    const gw: F = @splat(@floatCast(s.gw * bits_f64));
    const full_len_i: i64 = @as(i64, s.t1) - @as(i64, s.t0);
    const len: F = @splat(@floatFromInt(full_len_i));
    const max_bit: i32 = @intCast(w * BITS);
    const zero: F = @splat(0);
    var k_base_i: i64 = @as(i64, @intCast(ra * SUB)) - @as(i64, s.t0);
    for (ra..rb) |r| {
        defer k_base_i += SUB;
        const row = buf[(r - base) * w * SUB ..][0 .. w * SUB];
        // Evaluar el origen de la fila en f64 y restar su píxel entero base: así los valores en
        // el bucle SIMD f32 son siempre pequeños (O(1) píxeles) y no pierden bits de mantisa ni
        // sufren cancelación con JIT en x >= 512.
        const kb64: f64 = @floatFromInt(k_base_i);
        const x_row = s.x + s.g * kb64;
        const w_row = s.w + s.gw * kb64;
        if (!std.math.isFinite(x_row) or !std.math.isFinite(w_row)) continue;
        const px_base_f = @floor(std.math.clamp(x_row, -1e6, 1e6));
        const px_base: i32 = @intFromFloat(px_base_f);
        const bit_base: i32 = px_base * @as(i32, BITS);
        const x_rel: F = @splat(@floatCast((x_row - px_base_f) * bits_f64));
        const w_rel: F = @splat(@floatCast(w_row * bits_f64));
        const lo_rel: F = @splat(@floatFromInt(-bit_base));
        const hi_rel: F = @splat(@floatFromInt(max_bit - bit_base));
        const k_base_f: f32 = @floatFromInt(k_base_i);
        const full_row = k_base_i >= 0 and k_base_i + SUB <= full_len_i;
        inline for (0..SUB / VEC) |blk_i| {
            const off = blk_i * VEC;
            const lvec: F = @as(F, @splat(@as(f32, @floatFromInt(off)))) + LINES;
            const jit: F = JIT[off..][0..VEC].*;
            const a = x_rel + g * lvec - jit;
            const e = a + w_rel + gw * lvec;
            const ca = @max(@ceil(a), lo_rel);
            const ce = @min(@ceil(e), hi_rel);
            const ok = if (full_row)
                (ca < ce)
            else blk_ok: {
                const k: F = @as(F, @splat(k_base_f)) + lvec;
                break :blk_ok (ca < ce) & (k >= zero) & (k < len);
            };
            var hit: std.meta.Int(.unsigned, VEC) = @bitCast(ok);
            if (hit != 0) {
                const ia: [VEC]i32 = @as(@Vector(VEC, i32), @intFromFloat(@min(@max(ca, lo_rel), hi_rel)));
                const ie: [VEC]i32 = @as(@Vector(VEC, i32), @intFromFloat(@min(@max(ce, lo_rel), hi_rel)));
                while (hit != 0) : (hit &= hit - 1) {
                    const li = @ctz(hit);
                    const l = off + li;
                    const u: usize = @intCast(bit_base + ia[li]);
                    const v: usize = @as(usize, @intCast(bit_base + ie[li])) - 1;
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
    }
}

/// Cobertura de `cov.len` píxeles a partir de sus muestras. false: ninguna encendida.
pub fn coverage(comptime W: type, px: []const W, cov: []f32) bool {
    const inv: f32 = 1.0 / @as(comptime_float, @bitSizeOf(W) * SUB);
    var any = false;
    for (cov, 0..) |*c, i| {
        const s = px[i * SUB ..][0..SUB];
        var any_w: W = 0;
        for (s) |v| any_w |= v;
        if (any_w != 0) {
            var n: u32 = 0;
            for (s) |v| n += @popCount(v);
            any = true;
            c.* = @as(f32, @floatFromInt(n)) * inv;
        } else {
            c.* = 0;
        }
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

/// Rellena las filas de `region` con `spans` y `b.rest` por bandas paralelas en `Word`
/// (`SUB × 64 = 8192` muestras/px con van der Corput, 1-4 filas por banda en caché L2/L3).
pub fn fillSpans(gpa: Allocator, spans: []const Span, b: *const Builder, region: IRect, sink: anytype) !void {
    const w = region.w();
    const h = region.h();
    if (w == 0 or h == 0) return;
    if (h > std.math.maxInt(i32) / SUB) return error.OutOfMemory;
    const BH: usize = if (w <= 1536) 4 else if (w <= 3072) 2 else 1;
    const nb = (h + BH - 1) / BH;
    const band_len: usize = BH *| w *| SUB;
    const band_bytes: usize = band_len *| @sizeOf(Word);
    if (band_bytes == 0 or band_bytes > MAX_BAND_BYTES) return error.OutOfMemory;
    // Reparto por bandas en O(spans.len) para que cada banda solo recorra las agujas que la tocan.
    const off = try gpa.alloc(usize, nb + 1);
    defer gpa.free(off);
    @memset(off, 0);
    var total: usize = 0;
    for (spans) |s| {
        if (s.t1 <= s.t0 or s.t1 <= 0) continue;
        const ra: usize = @as(usize, @intCast(@max(0, s.t0))) / SUB;
        const rb: usize = @min(h, (@as(usize, @intCast(s.t1)) + SUB - 1) / SUB);
        if (ra >= rb) continue;
        const ba = ra / BH;
        const bb = (rb - 1) / BH;
        const cnt = bb + 1 - ba;
        if (total +| cnt > MAX_SPAN_REFS) return error.OutOfMemory;
        for (ba..bb + 1) |bi| off[bi + 1] += 1;
        total += cnt;
    }
    for (0..nb) |bi| off[bi + 1] += off[bi];
    const idx = try gpa.alloc(u32, total);
    defer gpa.free(idx);
    {
        const pos = try gpa.alloc(usize, nb);
        defer gpa.free(pos);
        @memcpy(pos, off[0..nb]);
        for (spans, 0..) |s, si| {
            if (s.t1 <= s.t0 or s.t1 <= 0) continue;
            const ra: usize = @as(usize, @intCast(@max(0, s.t0))) / SUB;
            const rb: usize = @min(h, (@as(usize, @intCast(s.t1)) + SUB - 1) / SUB);
            if (ra >= rb) continue;
            const ba = ra / BH;
            const bb = (rb - 1) / BH;
            for (ba..bb + 1) |bi| {
                idx[pos[bi]] = @intCast(si);
                pos[bi] += 1;
            }
        }
    }
    // Pool reutilizable de búferes de banda estrictamente acotado a MAX_BAND_BYTES:
    // usa tantos hilos en paralelo como quepan en el presupuesto sin caer a reservas sin tope.
    const hgpa = @import("../heap.zig").gpa;
    const nt = @max(1, parallel.threadCount());
    const par_slots = @min(nt, nb);
    const slot_cap: usize = @max(@as(usize, 1), @min(par_slots, MAX_BAND_BYTES / band_bytes));
    const run_par = slot_cap > 1;
    const pool = try hgpa.alloc([]Word, slot_cap);
    defer {
        for (pool) |p| if (p.len > 0) hgpa.free(p);
        hgpa.free(pool);
    }
    @memset(pool, &.{});
    var pool_mu: std.Thread.Mutex = .{};
    var pool_cond: std.Thread.Condition = .{};
    const free_stack = try gpa.alloc(usize, slot_cap);
    defer gpa.free(free_stack);
    var free_top: usize = 0;
    var next_alloc: usize = 0;
    const Job = struct {
        spans: []const Span,
        off: []const usize,
        idx: []const u32,
        b: *const Builder,
        region: IRect,
        bh: usize,
        band_len: usize,
        pool: [][]Word,
        free_stack: []usize,
        free_top: *usize,
        next_alloc: *usize,
        pool_mu: *std.Thread.Mutex,
        pool_cond: *std.Thread.Condition,
        sink: @TypeOf(sink),
        failed: std.atomic.Value(bool) = .init(false),
        fn acquire(j: *@This()) ?usize {
            const tgpa = @import("../heap.zig").gpa;
            j.pool_mu.lock();
            while (true) {
                if (j.failed.load(.monotonic)) {
                    j.pool_mu.unlock();
                    return null;
                }
                if (j.free_top.* > 0) {
                    j.free_top.* -= 1;
                    const s = j.free_stack[j.free_top.*];
                    j.pool_mu.unlock();
                    return s;
                }
                if (j.next_alloc.* < j.pool.len) {
                    const s = j.next_alloc.*;
                    j.next_alloc.* += 1;
                    j.pool_mu.unlock();
                    j.pool[s] = tgpa.alloc(Word, j.band_len) catch {
                        j.failed.store(true, .monotonic);
                        j.pool_mu.lock();
                        j.pool_cond.broadcast();
                        j.pool_mu.unlock();
                        return null;
                    };
                    return s;
                }
                j.pool_cond.wait(j.pool_mu);
            }
        }
        fn release(j: *@This(), s: usize) void {
            j.pool_mu.lock();
            j.free_stack[j.free_top.*] = s;
            j.free_top.* += 1;
            j.pool_cond.signal();
            j.pool_mu.unlock();
        }
        fn run(j: *@This(), bi: usize) void {
            if (j.failed.load(.monotonic)) return;
            const ww = j.region.w();
            const y0 = bi * j.bh;
            const y1 = @min(j.region.h(), y0 + j.bh);
            const seg = j.idx[j.off[bi]..j.off[bi + 1]];
            if (seg.len == 0 and j.b.rest.items.len == 0) return;
            const tgpa = @import("../heap.zig").gpa;
            const slot = j.acquire() orelse return;
            defer j.release(slot);
            const need = (y1 - y0) * ww * SUB;
            const buf: []Word = j.pool[slot][0..need];
            @memset(buf, 0);
            for (seg) |si| add(Word, buf, ww, y0, j.spans[si], y0, y1);
            _ = j.b.lightRest(Word, tgpa, buf, ww, y0, y1) catch {
                j.failed.store(true, .monotonic);
                j.pool_mu.lock();
                j.pool_cond.broadcast();
                j.pool_mu.unlock();
                return;
            };
            emitRows(Word, buf, ww, j.region, y0, y1, j.sink);
        }
    };
    var job = Job{
        .spans = spans,
        .off = off,
        .idx = idx,
        .b = b,
        .region = region,
        .bh = BH,
        .band_len = band_len,
        .pool = pool,
        .free_stack = free_stack,
        .free_top = &free_top,
        .next_alloc = &next_alloc,
        .pool_mu = &pool_mu,
        .pool_cond = &pool_cond,
        .sink = sink,
    };
    if (run_par) {
        parallel.forEach(nb, &job, Job.run);
    } else {
        for (0..nb) |bi| job.run(bi);
    }
    if (job.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Rellena `path` (regla no nula) si es una nube de agujas. false: no lo es y no se ha pintado nada.
pub fn fill(gpa: Allocator, path: *const Path, m: Matrix, region: IRect, sink: anytype) !bool {
    if (path.verbs.items.len < 4000 or region.isEmpty() or region.area() > MAX_AREA or region.h() > std.math.maxInt(i32) / SUB) return false;
    var b = Builder{ .m = m, .region = region };
    defer b.deinit(gpa);
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(gpa);
    if (!try b.feed(gpa, path, &list) or !try b.finish(gpa, &list) or !b.isCloud() or list.items.len > 8_000_000) return false;
    // (antes de pintar nada)
    if (b.rest.items.len > 0 and try b.lightRest(Word, gpa, null, region.w(), 0, region.h()) > MAX_BACK_BITS * 64) return false;
    fillSpans(gpa, list.items, &b, region, sink) catch |e| switch (e) {
        error.OutOfMemory => return false,
    };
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

test "nube: figuras entre las agujas, con curvas, agujeros y puentes" {
    const gpa = std.testing.allocator;
    // las mismas figuras solas (por áreas, exactas: no se solapan) y entre miles de agujas que caen fuera
    const Fig = struct {
        fn add(p: *Path, bridge: bool) !void {
            const g = std.testing.allocator;
            // cuadrado con un agujero (al revés) y, dentro, un cuadradito
            try p.rect(g, 10, 10, 20, 20);
            try p.moveTo(g, 15, 15);
            try p.lineTo(g, 15, 25);
            try p.lineTo(g, 25, 25);
            try p.lineTo(g, 25, 15);
            try p.close(g);
            // una L y un disco, sueltos o colgados de un puente de ida y vuelta
            try p.moveTo(g, 40, 10);
            if (bridge) try p.lineTo(g, 40.5, 12);
            const at: [2]f64 = if (bridge) .{ 40.5, 12 } else .{ 40, 10 };
            for ([_][2]f64{ .{ 20, 0 }, .{ 20, 5 }, .{ 5, 5 }, .{ 5, 20 }, .{ 0, 20 }, .{ 0, 0 } }) |q| try p.lineTo(g, at[0] + q[0], at[1] + q[1]);
            if (bridge) try p.lineTo(g, 40, 10);
            try p.close(g);
            const k = 0.5522847498;
            try p.moveTo(g, 30, 50);
            try p.curveTo(g, 30, 50 + 10 * k, 20 + 10 * k, 60, 20, 60);
            try p.curveTo(g, 20 - 10 * k, 60, 10, 50 + 10 * k, 10, 50);
            try p.curveTo(g, 10, 50 - 10 * k, 20 - 10 * k, 40, 20, 40);
            try p.curveTo(g, 20 + 10 * k, 40, 30, 50 - 10 * k, 30, 50);
            if (!bridge) try p.close(g); // (sin h se cierra igual)
        }
        fn needles(p: *Path) !void {
            const g = std.testing.allocator;
            for (0..2000) |i| {
                const x = 72 + @as(f64, @floatFromInt(i)) * 0.004;
                try p.moveTo(g, x, 2);
                try p.lineTo(g, x + 0.01, 2);
                try p.lineTo(g, x, 60);
                try p.close(g);
            }
        }
    };
    const N = 90;
    var img: [2][N * N]f32 = undefined;
    for (&img, 0..) |*im, i| {
        @memset(im, 0);
        var p = Path{};
        defer p.deinit(gpa);
        const sink = TestSink{ .img = im, .w = N };
        const reg = IRect{ .x1 = N, .y1 = N };
        if (i == 1) {
            try Fig.needles(&p);
            try Fig.add(&p, true);
            try Fig.needles(&p);
            try std.testing.expect(try fill(gpa, &p, .{}, reg, &sink));
        } else {
            try Fig.add(&p, false);
            try p.rect(gpa, 40, 60, 0, 0);
            var e = raster.Edges{};
            defer e.deinit(gpa);
            try raster.flattenPath(gpa, &p, .{}, &e);
            try raster.fill(gpa, &e, .nonzero, .normal, reg, &sink);
        }
    }
    // (la L colgada del puente está corrida: se comprueba aparte)
    for (0..N) |y| for (0..70) |x| {
        if (y >= 36 or (x >= 38 and x < 64)) continue;
        try std.testing.expectApproxEqAbs(img[0][y * N + x], img[1][y * N + x], 0.01);
    };
    // el disco, contra su área exacta (raster lo aplana con más holgura)
    var disc: f64 = 0;
    for (38..64) |y| for (0..36) |x| {
        disc += img[1][y * N + x];
    };
    try std.testing.expectApproxEqAbs(std.math.pi * 100.0, disc, 0.5);
    const at = struct {
        fn f(im: []const f32, x: usize, y: usize) f32 {
            return im[y * N + x];
        }
    }.f;
    try std.testing.expectApproxEqAbs(@as(f32, 1), at(&img[1], 43, 25), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at(&img[1], 55, 25), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at(&img[1], 20, 20), 0.01); // el agujero
    try std.testing.expect(at(&img[1], 74, 10) > 0.5);
}

test "rest con exceso de aristas altas aborta la ruta de nube" {
    const gpa = std.testing.allocator;
    var p = Path{};
    defer p.deinit(gpa);
    // 10 agujas para pasar isCloud() si no se acotara rest_span
    for (0..10) |i| {
        const x: f64 = @floatFromInt(i * 2);
        try p.moveTo(gpa, x, 0);
        try p.lineTo(gpa, x + 0.01, 0);
        try p.lineTo(gpa, x, 50);
        try p.close(gpa);
    }
    // 1 polígono en zigzag con 600 aristas de altura 1000 px (rest_span = 600_000 > MAX_REST_SPAN)
    try p.moveTo(gpa, 10, 0);
    for (0..300) |i| {
        const x = 10.0 + @as(f64, @floatFromInt(i)) * 0.2;
        try p.lineTo(gpa, x, 1000);
        try p.lineTo(gpa, x + 0.1, 0);
    }
    try p.close(gpa);
    var b = Builder{ .m = .{}, .region = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 1000 } };
    defer b.deinit(gpa);
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(gpa);
    try std.testing.expect(!(try b.feed(gpa, &p, &list)));
}

test "nube: ignora agujas con pendiente infinita o span no finito sin pánico" {
    const gpa = std.testing.allocator;
    var b = Builder{ .m = .{}, .region = .{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 64 } };
    defer b.deinit(gpa);
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(gpa);
    var p = Path{};
    defer p.deinit(gpa);
    // Triángulo con arista subnormal (dy = 1e-315, dx = 50) que produce g = +Inf si no se filtra
    try p.moveTo(gpa, 1.0, 10.0);
    try p.lineTo(gpa, 51.0, 10.0 + 1e-315);
    try p.lineTo(gpa, 1.0, 30.0);
    try p.close(gpa);
    _ = try b.feed(gpa, &p, &list);
    _ = try b.finish(gpa, &list);
    for (list.items) |sp| {
        try std.testing.expect(std.math.isFinite(sp.x));
        try std.testing.expect(std.math.isFinite(sp.g));
        try std.testing.expect(std.math.isFinite(sp.w));
        try std.testing.expect(std.math.isFinite(sp.gw));
    }
    var buf = [_]Word{0} ** (64 * SUB);
    add(Word, &buf, 64, 0, .{ .t0 = 0, .t1 = SUB, .x = std.math.nan(f64), .g = 0, .w = 1, .gw = 0 }, 0, 1);
    for (buf) |w| try std.testing.expectEqual(@as(Word, 0), w);
}
