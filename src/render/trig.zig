//! sin y cos en grados (los operadores de PostScript), en vector y en escalar con el mismo
//! código. Reducción exacta en grados para |a| < 2^45 y polinomios minimax de grado 11/10 sobre
//! [-pi/4, pi/4]: < 0.6 ULP y bit a bit idénticos entre vtrig, deg y los núcleos JIT (AVX y NEON).
const std = @import("std");

pub const DEG: f64 = std.math.pi / 180.0;
pub const INV90: f64 = 1.0 / 90.0;
pub const LIM: f64 = 35184372088832.0; // 2^45

pub const S1: f64 = -1.66666666666666324348e-01;
pub const S2: f64 = 8.33333333332248946124e-03;
pub const S3: f64 = -1.98412698298579493134e-04;
pub const S4: f64 = 2.75573137070700676789e-06;
pub const S5: f64 = -2.50507602534068634195e-08;
pub const S6: f64 = 1.58969099521155010221e-10;

pub const C1: f64 = 4.16666666666666019037e-02;
pub const C2: f64 = -1.38888888888741095749e-03;
pub const C3: f64 = 2.48015872894767294178e-05;
pub const C4: f64 = -2.75573143513906633035e-07;
pub const C5: f64 = 2.08757232129817482790e-09;
pub const C6: f64 = -1.13596475577881948265e-11;

/// sin o cos (en grados, como ps.op1) de los L carriles, bit a bit igual que `deg` y los JIT.
pub fn vtrig(comptime L: usize, a: @Vector(L, f64), is_cos: bool) @Vector(L, f64) {
    const VL = @Vector(L, f64);
    const zero: VL = @splat(0.0);
    const one: VL = @splat(1.0);
    const half: VL = @splat(0.5);
    const two: VL = @splat(2.0);
    const ok = @abs(a) < @as(VL, @splat(LIM));
    const aa = @select(f64, ok, a, zero);
    const qf = @floor(aa * @as(VL, @splat(INV90)) + half);
    const r = (aa - qf * @as(VL, @splat(90.0))) * @as(VL, @splat(DEG));
    const qf_eff = if (is_cos) qf + one else qf;
    const q4 = qf_eff - @floor(qf_eff * @as(VL, @splat(0.25))) * @as(VL, @splat(4.0));
    const z = r * r;
    const ps = ((((@as(VL, @splat(S6)) * z + @as(VL, @splat(S5))) * z + @as(VL, @splat(S4))) * z + @as(VL, @splat(S3))) * z + @as(VL, @splat(S2))) * z + @as(VL, @splat(S1));
    const ks = r + (ps * z) * r;
    const pc = ((((@as(VL, @splat(C6)) * z + @as(VL, @splat(C5))) * z + @as(VL, @splat(C4))) * z + @as(VL, @splat(C3))) * z + @as(VL, @splat(C2))) * z + @as(VL, @splat(C1));
    const kc = (one - z * half) + (pc * z) * z;
    const qm = q4 - @floor(q4 * half) * two;
    const base = @select(f64, qm != zero, kc, ks);
    var res = @select(f64, q4 < two, base, -base);
    if (!@reduce(.And, ok)) {
        inline for (0..L) |l| {
            if (!ok[l]) res[l] = if (is_cos) @cos(a[l] * DEG) else @sin(a[l] * DEG);
        }
    }
    return res;
}

/// sin o cos (en grados) de un valor: el carril único de vtrig.
pub fn deg(a: f64, is_cos: bool) f64 {
    return vtrig(1, @splat(a), is_cos)[0];
}
