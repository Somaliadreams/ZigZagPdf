//! JPEG 2000: transformada ondícula inversa (T.800 anexo F), 5/3 reversible en enteros y 9/7
//! irreversible en coma flotante, ambas por "lifting" con extensión simétrica.
//!
//! Los coeficientes llegan en disposición de Mallat dentro de un búfer con paso `stride`: en el
//! nivel r, la resolución r-1 (LL) ocupa la esquina superior izquierda y HL, LH y HH los otros
//! tres cuadrantes. Cada nivel se reconstruye en su sitio: primero las filas, después las
//! columnas (en bloques de 16 columnas con vectores: una línea de caché), repartiendo el trabajo entre núcleos.
const std = @import("std");
const parallel = @import("../../parallel.zig");

pub const Rect = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

// Coeficientes de la 9/7 (tabla F.4)
const ALPHA: f32 = -1.586134342059924;
const BETA: f32 = -0.052980118572961;
const GAMMA: f32 = 0.882911075530934;
const DELTA: f32 = 0.443506852043971;
const K: f32 = 1.230174104914001;
const INV_K: f32 = 1.0 / 1.230174104914001;

const V = 16;

/// Desplazamiento aritmético a la derecha para escalares y vectores.
inline fn shr(comptime T: type, v: T, comptime k: u5) T {
    if (@typeInfo(T) == .vector) {
        const S = std.math.Log2Int(@typeInfo(T).vector.child);
        return v >> @as(@Vector(V, S), @splat(k));
    }
    return v >> k;
}

/// Síntesis 1D sobre `t[0..n]` ya entrelazado. `p` = paridad de la primera muestra (1 si el
/// índice absoluto es impar: entonces empieza por un coeficiente de paso alto). Sirve para
/// escalares y para vectores de V columnas.
inline fn synth(comptime T: type, comptime rev: bool, t: []T, n: usize, p: usize) void {
    const E = if (@typeInfo(T) == .vector) @typeInfo(T).vector.child else T;
    const isv = @typeInfo(T) == .vector;
    const sp = struct {
        inline fn s(v: E) T {
            return if (isv) @splat(v) else v;
        }
    }.s;
    if (n == 1) {
        if (p == 1) {
            if (rev) {
                t[0] = @divTrunc(t[0], sp(2));
            } else t[0] = t[0] * sp(0.5);
        }
        return;
    }
    if (n == 0) return;
    if (rev) {
        // pares: x -= floor((izq + der + 2) / 4)
        var i: usize = p;
        while (i < n) : (i += 2) {
            const l = if (i > 0) t[i - 1] else t[i + 1];
            const r = if (i + 1 < n) t[i + 1] else t[i - 1];
            t[i] -= shr(T, l + r + sp(2), 2);
        }
        // impares: x += floor((izq + der) / 2)
        i = 1 - p;
        while (i < n) : (i += 2) {
            const l = if (i > 0) t[i - 1] else t[i + 1];
            const r = if (i + 1 < n) t[i + 1] else t[i - 1];
            t[i] += shr(T, l + r, 1);
        }
    } else {
        var i: usize = p;
        while (i < n) : (i += 2) t[i] *= sp(K);
        i = 1 - p;
        while (i < n) : (i += 2) t[i] *= sp(INV_K);
        inline for (.{ DELTA, GAMMA, BETA, ALPHA }, 0..) |c, step| {
            const par: usize = if (step % 2 == 0) p else 1 - p;
            const cv = sp(c);
            i = par;
            while (i < n) : (i += 2) {
                const l = if (i > 0) t[i - 1] else t[i + 1];
                const r = if (i + 1 < n) t[i + 1] else t[i - 1];
                t[i] -= cv * (l + r);
            }
        }
    }
}

/// Bucle interior sin comprobaciones de borde para la parte central (la más larga).
inline fn synthFast(comptime T: type, comptime rev: bool, t: []T, n: usize, p: usize) void {
    if (n < 4) return synth(T, rev, t, n, p);
    const E = if (@typeInfo(T) == .vector) @typeInfo(T).vector.child else T;
    const isv = @typeInfo(T) == .vector;
    const sp = struct {
        inline fn s(v: E) T {
            return if (isv) @splat(v) else v;
        }
    }.s;
    const S = struct {
        inline fn lift(tt: []T, nn: usize, par: usize, comptime kind: u8, cv: T) void {
            // borde izquierdo
            var i: usize = par;
            if (i == 0) {
                apply(tt, 0, tt[1], tt[1], kind, cv);
                i = 2;
            }
            // centro
            while (i + 1 < nn) : (i += 2) apply(tt, i, tt[i - 1], tt[i + 1], kind, cv);
            // borde derecho
            if (i < nn) apply(tt, i, tt[i - 1], tt[i - 1], kind, cv);
        }
        inline fn apply(tt: []T, i: usize, l: T, r: T, comptime kind: u8, cv: T) void {
            switch (kind) {
                0 => tt[i] -= shr(T, l + r + cv, 2),
                1 => tt[i] += shr(T, l + r, 1),
                else => tt[i] -= cv * (l + r),
            }
        }
    };
    if (rev) {
        S.lift(t, n, p, 0, sp(2));
        S.lift(t, n, 1 - p, 1, sp(0));
    } else {
        var i: usize = p;
        while (i < n) : (i += 2) t[i] *= sp(K);
        i = 1 - p;
        while (i < n) : (i += 2) t[i] *= sp(INV_K);
        S.lift(t, n, p, 2, sp(DELTA));
        S.lift(t, n, 1 - p, 2, sp(GAMMA));
        S.lift(t, n, p, 2, sp(BETA));
        S.lift(t, n, 1 - p, 2, sp(ALPHA));
    }
}

fn Job(comptime T: type, comptime rev: bool) type {
    return struct {
        buf: []T,
        stride: usize,
        w: usize, // ancho de la resolución r
        h: usize,
        wl: usize, // ancho de la resolución r-1 (número de pasos bajos por fila)
        hl: usize,
        px: usize,
        py: usize,
        tmp: []T, // por hilo: tmp_len elementos
        tmp_len: usize,
        const Self = @This();
        const ROWS = 16;
        const Vec = @Vector(V, T);

        fn rows(j: *const Self, worker: usize, chunk: usize) void {
            const t = j.tmp[worker * j.tmp_len ..][0..j.w];
            const ya = chunk * ROWS;
            const yb = @min(ya + ROWS, j.h);
            const w = j.w;
            const wl = j.wl;
            const wh = w - wl;
            const W8 = 8;
            const Vec8 = @Vector(W8, T);
            const sh1: @Vector(W8, std.math.Log2Int(if (rev) i32 else u32)) = @splat(1);
            const sh2: @Vector(W8, std.math.Log2Int(if (rev) i32 else u32)) = @splat(2);
            const liftSep = struct {
                inline fn run(dst: []T, src: []const T, dst_off: usize, comptime kind: u8, c: T) void {
                    const nd = dst.len;
                    const ns = src.len;
                    if (nd == 0 or ns == 0) return;
                    // dst[k] está en índice 2*k + dst_off; sus vecinos en src están en 2*k+dst_off-1 y +1:
                    // si dst_off == 0: vecinos src[k-1] y src[k] (en k=0, l=src[0])
                    // si dst_off == 1: vecinos src[k] y src[k+1] (en k=nd-1, r=src[ns-1])
                    if (dst_off == 0) {
                        // borde k=0: l = r = src[0]
                        const s0 = src[0];
                        switch (kind) {
                            0 => dst[0] -= (s0 + s0 + 2) >> 2,
                            1 => dst[0] += (s0 + s0) >> 1,
                            else => dst[0] -= c * (s0 + s0),
                        }
                        const mid_end = @min(nd, ns);
                        var k: usize = 1;
                        while (k + W8 <= mid_end) : (k += W8) {
                            const lv: Vec8 = src[k - 1 ..][0..W8].*;
                            const rv: Vec8 = src[k..][0..W8].*;
                            var dv: Vec8 = dst[k..][0..W8].*;
                            if (rev) {
                                switch (kind) {
                                    0 => dv -= (lv + rv + @as(Vec8, @splat(2))) >> sh2,
                                    else => dv += (lv + rv) >> sh1,
                                }
                            } else {
                                dv -= @as(Vec8, @splat(c)) * (lv + rv);
                            }
                            dst[k..][0..W8].* = dv;
                        }
                        while (k < mid_end) : (k += 1) {
                            const l = src[k - 1];
                            const r = src[k];
                            switch (kind) {
                                0 => dst[k] -= (l + r + 2) >> 2,
                                1 => dst[k] += (l + r) >> 1,
                                else => dst[k] -= c * (l + r),
                            }
                        }
                        if (nd > ns) {
                            // borde derecho: k = ns, l = r = src[ns-1]
                            const sl = src[ns - 1];
                            switch (kind) {
                                0 => dst[ns] -= (sl + sl + 2) >> 2,
                                1 => dst[ns] += (sl + sl) >> 1,
                                else => dst[ns] -= c * (sl + sl),
                            }
                        }
                    } else {
                        const mid_end = if (ns > 1) @min(nd, ns - 1) else 0;
                        var k: usize = 0;
                        while (k + W8 <= mid_end) : (k += W8) {
                            const lv: Vec8 = src[k..][0..W8].*;
                            const rv: Vec8 = src[k + 1 ..][0..W8].*;
                            var dv: Vec8 = dst[k..][0..W8].*;
                            if (rev) {
                                switch (kind) {
                                    0 => dv -= (lv + rv + @as(Vec8, @splat(2))) >> sh2,
                                    else => dv += (lv + rv) >> sh1,
                                }
                            } else {
                                dv -= @as(Vec8, @splat(c)) * (lv + rv);
                            }
                            dst[k..][0..W8].* = dv;
                        }
                        while (k < mid_end) : (k += 1) {
                            const l = src[k];
                            const r = src[k + 1];
                            switch (kind) {
                                0 => dst[k] -= (l + r + 2) >> 2,
                                1 => dst[k] += (l + r) >> 1,
                                else => dst[k] -= c * (l + r),
                            }
                        }
                        while (k < nd) : (k += 1) {
                            const l = src[@min(k, ns - 1)];
                            const r = if (k + 1 < ns) src[k + 1] else l;
                            switch (kind) {
                                0 => dst[k] -= (l + r + 2) >> 2,
                                1 => dst[k] += (l + r) >> 1,
                                else => dst[k] -= c * (l + r),
                            }
                        }
                    }
                }
            };
            for (ya..yb) |y| {
                const row = j.buf[y * j.stride ..][0..w];
                if (w < 4) {
                    const lo = row[0..wl];
                    const hi = row[wl..w];
                    if (j.px == 0) {
                        for (lo, 0..) |v, k| t[2 * k] = v;
                        for (hi, 0..) |v, k| t[2 * k + 1] = v;
                    } else {
                        for (hi, 0..) |v, k| t[2 * k] = v;
                        for (lo, 0..) |v, k| t[2 * k + 1] = v;
                    }
                    synth(T, rev, t, w, j.px);
                    @memcpy(row, t);
                    continue;
                }
                const lo = t[0..wl];
                const hi = t[wl..w];
                @memcpy(lo, row[0..wl]);
                @memcpy(hi, row[wl..w]);
                if (rev) {
                    liftSep.run(lo, hi, j.px, 0, 0);
                    liftSep.run(hi, lo, 1 - j.px, 1, 0);
                } else {
                    var k: usize = 0;
                    while (k + W8 <= wl) : (k += W8) lo[k..][0..W8].* = @as(Vec8, lo[k..][0..W8].*) * @as(Vec8, @splat(K));
                    while (k < wl) : (k += 1) lo[k] *= K;
                    k = 0;
                    while (k + W8 <= wh) : (k += W8) hi[k..][0..W8].* = @as(Vec8, hi[k..][0..W8].*) * @as(Vec8, @splat(INV_K));
                    while (k < wh) : (k += 1) hi[k] *= INV_K;
                    liftSep.run(lo, hi, j.px, 2, DELTA);
                    liftSep.run(hi, lo, 1 - j.px, 2, GAMMA);
                    liftSep.run(lo, hi, j.px, 2, BETA);
                    liftSep.run(hi, lo, 1 - j.px, 2, ALPHA);
                }
                if (j.px == 0) {
                    for (lo, 0..) |v, k| row[2 * k] = v;
                    for (hi, 0..) |v, k| row[2 * k + 1] = v;
                } else {
                    for (hi, 0..) |v, k| row[2 * k] = v;
                    for (lo, 0..) |v, k| row[2 * k + 1] = v;
                }
            }
        }

        fn cols(j: *const Self, worker: usize, chunk: usize) void {
            const tv: []Vec = @as([*]Vec, @ptrCast(@alignCast(j.tmp.ptr + worker * j.tmp_len)))[0..j.h];
            const xa = chunk * V;
            const nx = @min(V, j.w - xa);
            const h = j.h;
            // entrelazado vertical: la fila k baja va a 2k+py... (py = 0) o 2k+1 (py = 1)
            const lo_off: usize = if (j.py == 0) 0 else 1;
            const hi_off: usize = 1 - lo_off;
            if (nx == V) {
                for (0..h) |y| {
                    const src: *const [V]T = j.buf[y * j.stride + xa ..][0..V];
                    const d = if (y < j.hl) 2 * y + lo_off else 2 * (y - j.hl) + hi_off;
                    tv[d] = src.*;
                }
                synthFast(Vec, rev, tv, h, j.py);
                for (0..h) |y| {
                    const dst: *[V]T = j.buf[y * j.stride + xa ..][0..V];
                    dst.* = tv[y];
                }
            } else {
                for (0..h) |y| {
                    var v: [V]T = [_]T{0} ** V;
                    for (0..nx) |k| v[k] = j.buf[y * j.stride + xa + k];
                    const d = if (y < j.hl) 2 * y + lo_off else 2 * (y - j.hl) + hi_off;
                    tv[d] = v;
                }
                synthFast(Vec, rev, tv, h, j.py);
                for (0..h) |y| {
                    const v: [V]T = tv[y];
                    for (0..nx) |k| j.buf[y * j.stride + xa + k] = v[k];
                }
            }
        }
    };
}

/// Reconstruye en su sitio desde la resolución 0 hasta `res.len - 1`. `tmp` debe tener
/// `tmpLen(...) * nthreads` elementos alineados a 64 bytes. Si `par` es falso, todo en el hilo
/// que llama, con la memoria temporal del hilo `worker`.
pub fn inverse(comptime T: type, comptime rev: bool, buf: []T, stride: usize, res: []const Rect, tmp: []T, tmp_len: usize, par: bool, worker: usize) void {
    if (res.len < 2) return;
    for (1..res.len) |r| {
        const cur = res[r];
        const prev = res[r - 1];
        const w: usize = cur.x1 - cur.x0;
        const h: usize = cur.y1 - cur.y0;
        if (w == 0 or h == 0) continue;
        const J = Job(T, rev);
        const j = J{
            .buf = buf,
            .stride = stride,
            .w = w,
            .h = h,
            .wl = prev.x1 - prev.x0,
            .hl = prev.y1 - prev.y0,
            .px = cur.x0 & 1,
            .py = cur.y0 & 1,
            .tmp = tmp,
            .tmp_len = tmp_len,
        };
        const nrow = (h + J.ROWS - 1) / J.ROWS;
        const ncol = (w + V - 1) / V;
        if (par and w * h >= 32768) {
            parallel.forEachWorker(nrow, &j, J.rows);
            parallel.forEachWorker(ncol, &j, J.cols);
        } else {
            for (0..nrow) |c| J.rows(&j, worker, c);
            for (0..ncol) |c| J.cols(&j, worker, c);
        }
    }
}

/// Elementos de memoria temporal por hilo para una resolución máxima de w x h.
pub fn tmpLen(w: usize, h: usize) usize {
    const n = @max(w, h * V) + 2 * V;
    return (n + V - 1) / V * V;
}

// ------------------------------------------------------------------ pruebas

/// Análisis 5/3 directo (solo para las pruebas): de muestras a coeficientes entrelazados.
fn fwd53(x: []i32, p: usize) void {
    const n = x.len;
    if (n == 1) {
        if (p == 1) x[0] *= 2;
        return;
    }
    var i: usize = 1 - p;
    while (i < n) : (i += 2) {
        const l = if (i > 0) x[i - 1] else x[i + 1];
        const r = if (i + 1 < n) x[i + 1] else x[i - 1];
        x[i] -= (l + r) >> 1;
    }
    i = p;
    while (i < n) : (i += 2) {
        const l = if (i > 0) x[i - 1] else x[i + 1];
        const r = if (i + 1 < n) x[i + 1] else x[i - 1];
        x[i] += (l + r + 2) >> 2;
    }
}

test "5/3 reversible: ida y vuelta 1D" {
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (1..40) |n| {
        for (0..2) |p| {
            var a: [64]i32 = undefined;
            var b: [64]i32 = undefined;
            for (0..n) |k| a[k] = rnd.intRangeAtMost(i32, -300, 300);
            @memcpy(b[0..n], a[0..n]);
            fwd53(b[0..n], p);
            synthFast(i32, true, b[0..n], n, p);
            try std.testing.expectEqualSlices(i32, a[0..n], b[0..n]);
            // también la versión vectorial
            var bv: [64]@Vector(V, i32) = undefined;
            @memcpy(b[0..n], a[0..n]);
            fwd53(b[0..n], p);
            for (0..n) |k| bv[k] = @splat(b[k]);
            synthFast(@Vector(V, i32), true, bv[0..n], n, p);
            for (0..n) |k| try std.testing.expectEqual(a[k], bv[k][3]);
        }
    }
}

test "9/7: una constante se reconstruye" {
    // banda baja = c, alta = 0 => c en todas las muestras
    var t: [9]f32 = undefined;
    for (0..9) |k| t[k] = if (k % 2 == 0) 10.0 else 0.0;
    synthFast(f32, false, &t, 9, 0);
    for (t) |v| try std.testing.expectApproxEqAbs(@as(f32, 10.0), v, 1e-3);
}
