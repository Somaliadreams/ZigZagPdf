//! sin y cos en grados (los operadores de PostScript), en vector y en escalar con el mismo
//! código. Reducción exacta en grados a [-90, 90] para |a| < 2^45 y un único polinomio minimax
//! impar de grado 15 sobre [-pi/2, pi/2]: < 1.7e-15 y bit a bit idénticos entre vtrig, deg y los
//! núcleos JIT (AVX y NEON).
const std = @import("std");

pub const DEG: f64 = std.math.pi / 180.0;
pub const INV90: f64 = 1.0 / 90.0;
pub const INV180: f64 = 1.0 / 180.0;
pub const LIM: f64 = 35184372088832.0; // 2^45

pub const S0: f64 = 1.57079632679489478e+00;
pub const S1: f64 = -6.45964097506237733e-01;
pub const S2: f64 = 7.96926262458521606e-02;
pub const S3: f64 = -4.68175413208549943e-03;
pub const S4: f64 = 1.60441170444952061e-04;
pub const S5: f64 = -3.59881078392357763e-06;
pub const S6: f64 = 5.68824644413896646e-08;
pub const S7: f64 = -6.44549221999089109e-10;

/// sin o cos (en grados, como ps.op1) de los L carriles, bit a bit igual que `deg` y los JIT.
pub fn vtrig(comptime L: usize, a: @Vector(L, f64), is_cos: bool) @Vector(L, f64) {
    const VL = @Vector(L, f64);
    const zero: VL = @splat(0.0);
    const half: VL = @splat(0.5);
    const two: VL = @splat(2.0);
    const ok = @abs(a) < @as(VL, @splat(LIM));
    const aa = @select(f64, ok, a, zero);
    const ae = if (is_cos) aa + @as(VL, @splat(90.0)) else aa;
    const q = @floor(ae * @as(VL, @splat(INV180)) + half);
    const u = (ae - q * @as(VL, @splat(180.0))) * @as(VL, @splat(INV90));
    const z = u * u;
    const p = ((((((@as(VL, @splat(S7)) * z + @as(VL, @splat(S6))) * z + @as(VL, @splat(S5))) * z + @as(VL, @splat(S4))) * z + @as(VL, @splat(S3))) * z + @as(VL, @splat(S2))) * z + @as(VL, @splat(S1))) * z + @as(VL, @splat(S0));
    const val = u * p;
    const qm = q - @floor(q * half) * two;
    var res = @select(f64, qm == zero, val, -val);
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

test "trig: múltiplos de 90 exactos y precisión minimax" {
    try std.testing.expectEqual(@as(f64, 0.0), deg(0.0, false));
    try std.testing.expectEqual(@as(f64, 1.0), deg(90.0, false));
    try std.testing.expectEqual(@as(f64, -1.0), deg(-90.0, false));
    try std.testing.expectEqual(@as(f64, 1.0), deg(0.0, true));
    try std.testing.expectEqual(@as(f64, -1.0), deg(180.0, true));
    try std.testing.expectEqual(@as(f64, -1.0), deg(270.0, false));
    var ang: f64 = -720.0;
    while (ang <= 720.0) : (ang += 1.25) {
        try std.testing.expect(@abs(deg(ang, false) - @sin(ang * DEG)) < 1e-14);
        try std.testing.expect(@abs(deg(ang, true) - @cos(ang * DEG)) < 1e-14);
    }
}
