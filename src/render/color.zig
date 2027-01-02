//! Espacios de color y conversión a RGB.
const std = @import("std");
const syn = @import("../syntax.zig");
const Doc = @import("../doc.zig").Doc;
const function = @import("function.zig");
const Function = function.Function;
const Obj = syn.Obj;

pub const MAX_COMPS = 32;

pub const CS = union(enum) {
    gray,
    rgb,
    /// `false` = DeviceCMYK (inicial 0 0 0 1, §8.6.4.4); `true` = ICCBased /N 4 (inicial 0 0 0 0, §8.6.5.5).
    cmyk: bool,
    /// (`rgb`: de XYZ, relativo al blanco del espacio, a sRGB lineal)
    lab: struct { wp: [3]f64, range: [4]f64, rgb: [9]f64 },
    /// CalGray: solo cuenta la gamma, porque el blanco del espacio pasa a ser el de la pantalla.
    calgray: f64,
    calrgb: CalRGB,
    indexed: struct { base: *const CS, hival: u32, lut: []const u8 },
    /// Separation y DeviceN: n componentes de tinta, transformadas con `func` al alternativo.
    sep: struct { n: u32, alt: *const CS, func: ?*const Function, none: bool },
    /// Pattern: `under` es el espacio de los patrones sin color propio.
    pattern: ?*const CS,

    pub fn ncomps(cs: *const CS) usize {
        return switch (cs.*) {
            .gray, .calgray => 1,
            .rgb, .calrgb => 3,
            .cmyk => 4,
            .lab => 3,
            .indexed => 1,
            .sep => |s| s.n,
            .pattern => |u| if (u) |b| b.ncomps() else 0,
        };
    }

    /// Color inicial al seleccionar el espacio (cs/CS).
    pub fn initial(cs: *const CS, out: []f64) void {
        @memset(out, 0);
        switch (cs.*) {
            .cmyk => |zero_init| if (!zero_init) {
                out[3] = 1;
            },
            .sep => |s| for (out[0..s.n]) |*v| {
                v.* = 1;
            },
            .lab => |l| {
                out[1] = @max(l.range[0], @min(0, l.range[1]));
                out[2] = @max(l.range[2], @min(0, l.range[3]));
            },
            else => {},
        }
    }

    pub fn toCMYK(cs: *const CS, c: []const f64) [4]f32 {
        return switch (cs.*) {
            .cmyk => .{ @floatCast(clamp01(c[0])), @floatCast(clamp01(c[1])), @floatCast(clamp01(c[2])), @floatCast(clamp01(c[3])) },
            .gray => .{ 0, 0, 0, @floatCast(1.0 - clamp01(c[0])) },
            else => blk: {
                const rgb = cs.toRGB(c);
                // ISO 32000-1 §10.3.5: conversión RGB -> CMYK sin generación de negro extra (K=0)
                break :blk .{ 1.0 - rgb[0], 1.0 - rgb[1], 1.0 - rgb[2], 0.0 };
            },
        };
    }

    pub fn toRGB(cs: *const CS, c: []const f64) [3]f32 {
        return switch (cs.*) {
            .gray => g: {
                const v: f32 = @floatCast(clamp01(c[0]));
                break :g .{ v, v, v };
            },
            .rgb => .{ @floatCast(clamp01(c[0])), @floatCast(clamp01(c[1])), @floatCast(clamp01(c[2])) },
            .cmyk => cmykToRGB(c[0], c[1], c[2], c[3]),
            .lab => |*l| labToRGB(l.wp, &l.rgb, c[0], c[1], c[2]),
            .calgray => |g| v: {
                const v = gamma(powg(clamp01(c[0]), g));
                break :v .{ v, v, v };
            },
            .calrgb => |*k| k.toRGB(c[0..3].*),
            .indexed => |ix| blk: {
                const i: usize = @intFromFloat(std.math.clamp(@round(if (c[0] != c[0]) 0 else c[0]), 0, @as(f64, @floatFromInt(ix.hival))));
                const n = ix.base.ncomps();
                var b: [MAX_COMPS]f64 = undefined;
                for (0..n) |k| {
                    const off = i * n + k;
                    b[k] = if (off < ix.lut.len) @as(f64, @floatFromInt(ix.lut[off])) / 255.0 else 0;
                }
                if (ix.base.* == .lab) {
                    // los índices de Lab se escalan a sus rangos
                    const l = ix.base.lab;
                    b[0] *= 100;
                    b[1] = l.range[0] + b[1] * (l.range[1] - l.range[0]);
                    b[2] = l.range[2] + b[2] * (l.range[3] - l.range[2]);
                }
                break :blk ix.base.toRGB(b[0..n]);
            },
            .sep => |s| blk: {
                if (s.none) break :blk .{ 1, 1, 1 };
                const f = s.func orelse {
                    // sin función: gris por la tinta media
                    var t: f64 = 0;
                    for (c[0..s.n]) |v| t += v;
                    const g: f32 = @floatCast(1 - clamp01(t / @as(f64, @floatFromInt(s.n))));
                    break :blk .{ g, g, g };
                };
                var out: [MAX_COMPS]f64 = undefined;
                const na = s.alt.ncomps();
                @memset(out[0..na], 0);
                f.eval(c[0..s.n], out[0..na]);
                break :blk s.alt.toRGB(out[0..na]);
            },
            .pattern => |u| if (u) |b| b.toRGB(c) else .{ 0, 0, 0 },
        };
    }

    /// Valores por defecto de Decode para imágenes con `bpc` bits.
    pub fn defaultDecode(cs: *const CS, bpc: u32, out: []f64) void {
        const n = cs.ncomps();
        for (0..n) |k| {
            out[2 * k] = 0;
            out[2 * k + 1] = 1;
        }
        switch (cs.*) {
            .indexed => out[1] = @floatFromInt((@as(u64, 1) << @intCast(bpc)) - 1),
            .lab => |l| {
                out[1] = 100;
                out[2] = l.range[0];
                out[3] = l.range[1];
                out[4] = l.range[2];
                out[5] = l.range[3];
            },
            else => {},
        }
    }
};

inline fn clamp01(v: f64) f64 {
    return if (v > 1) 1 else if (v > 0) v else 0;
}

/// CMYK -> RGB: polinomio propio de grado 4 (mínimos cuadrados sobre una rejilla 9×9×9×9
/// medida en PDFium, blanco exacto), que imita la conversión que hacen los visores con un
/// perfil de imprenta por defecto; la fórmula ingenua 1 - min(1, c + k) deja negros puros donde
/// va un gris oscuro.
const CMYK_EXP = [_][4]u2{
    .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 1 }, .{ 0, 0, 0, 2 }, .{ 0, 0, 0, 3 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 1, 1 }, .{ 0, 0, 1, 2 }, .{ 0, 0, 1, 3 }, .{ 0, 0, 2, 0 }, .{ 0, 0, 2, 1 }, .{ 0, 0, 2, 2 }, .{ 0, 0, 3, 0 }, .{ 0, 0, 3, 1 }, .{ 0, 1, 0, 0 }, .{ 0, 1, 0, 1 }, .{ 0, 1, 0, 2 }, .{ 0, 1, 0, 3 }, .{ 0, 1, 1, 0 }, .{ 0, 1, 1, 1 }, .{ 0, 1, 1, 2 }, .{ 0, 1, 2, 0 }, .{ 0, 1, 2, 1 }, .{ 0, 1, 3, 0 }, .{ 0, 2, 0, 0 }, .{ 0, 2, 0, 1 }, .{ 0, 2, 0, 2 }, .{ 0, 2, 1, 0 }, .{ 0, 2, 1, 1 }, .{ 0, 2, 2, 0 }, .{ 0, 3, 0, 0 }, .{ 0, 3, 0, 1 }, .{ 0, 3, 1, 0 }, .{ 1, 0, 0, 0 }, .{ 1, 0, 0, 1 }, .{ 1, 0, 0, 2 }, .{ 1, 0, 0, 3 }, .{ 1, 0, 1, 0 }, .{ 1, 0, 1, 1 }, .{ 1, 0, 1, 2 }, .{ 1, 0, 2, 0 }, .{ 1, 0, 2, 1 }, .{ 1, 0, 3, 0 }, .{ 1, 1, 0, 0 }, .{ 1, 1, 0, 1 }, .{ 1, 1, 0, 2 }, .{ 1, 1, 1, 0 }, .{ 1, 1, 1, 1 }, .{ 1, 1, 2, 0 }, .{ 1, 2, 0, 0 }, .{ 1, 2, 0, 1 }, .{ 1, 2, 1, 0 }, .{ 1, 3, 0, 0 }, .{ 2, 0, 0, 0 }, .{ 2, 0, 0, 1 }, .{ 2, 0, 0, 2 }, .{ 2, 0, 1, 0 }, .{ 2, 0, 1, 1 }, .{ 2, 0, 2, 0 }, .{ 2, 1, 0, 0 }, .{ 2, 1, 0, 1 }, .{ 2, 1, 1, 0 }, .{ 2, 2, 0, 0 }, .{ 3, 0, 0, 0 }, .{ 3, 0, 0, 1 }, .{ 3, 0, 1, 0 }, .{ 3, 1, 0, 0 },
};
const CMYK_COEF = [_]@Vector(4, f32){
    .{ 0.9999999, 1.0, 1.0, 0 },
    .{ -1.133102, -1.089621, -1.052062, 0 },
    .{ 0.9090594, 0.9177361, 0.8696152, 0 },
    .{ -0.6394168, -0.7122955, -0.7018231, 0 },
    .{ 0.06488302, -0.04467432, -0.7915506, 0 },
    .{ -0.0524302, -0.0292935, 1.220939, 0 },
    .{ -0.03728629, 0.101993, -1.625031, 0 },
    .{ -0.01440575, -0.03608945, 0.9669249, 0 },
    .{ -0.08843345, -0.01430996, 0.08983343, 0 },
    .{ 0.08043303, -0.007234017, -0.3465938, 0 },
    .{ 0.001325759, 0.007654974, 0.4103549, 0 },
    .{ 0.04347778, 0.02113112, -0.2389461, 0 },
    .{ -0.03570245, -0.008588747, 0.172145, 0 },
    .{ -0.0803683, -0.9374769, -0.5049142, 0 },
    .{ 0.05071115, 1.513467, 0.6304361, 0 },
    .{ 0.1448034, -1.94887, -0.619859, 0 },
    .{ -0.1586919, 1.011995, 0.317519, 0 },
    .{ -0.0691616, 0.01714321, 0.4573311, 0 },
    .{ 0.02145408, 0.1052776, -0.5662527, 0 },
    .{ 0.04255056, -0.08838785, 0.2910503, 0 },
    .{ 0.01623001, 0.002553953, 0.04621239, 0 },
    .{ -0.01710742, 0.04024996, -0.1249438, 0 },
    .{ 0.003293738, -0.02734264, 0.1179782, 0 },
    .{ -0.02288115, 0.614799, 0.04739408, 0 },
    .{ 0.05959895, -0.999985, -0.1008229, 0 },
    .{ -0.05741292, 0.7452168, 0.1129747, 0 },
    .{ 0.03292144, 0.05582483, -0.08427577, 0 },
    .{ 0.02666895, -0.1555789, 0.04514393, 0 },
    .{ 0.01520405, 0.005060764, -0.005809912, 0 },
    .{ 0.0304656, -0.6268588, 0.0004476778, 0 },
    .{ -0.007083359, 0.5145199, -0.0007769406, 0 },
    .{ -0.008349198, 0.04895546, 0.003385027, 0 },
    .{ -0.8454048, -0.4050933, -0.06725708, 0 },
    .{ 1.604595, 0.4514322, -0.02834609, 0 },
    .{ -1.869687, -0.2714807, 0.226638, 0 },
    .{ 0.9827387, 0.152387, -0.100308, 0 },
    .{ 0.2513352, 0.03093967, 0.1290423, 0 },
    .{ -0.2618725, 0.04348014, -0.03976105, 0 },
    .{ 0.1011381, -0.04936631, -0.1747235, 0 },
    .{ -0.05258456, -0.0151162, 0.260768, 0 },
    .{ -0.004213803, -0.01162496, -0.2706946, 0 },
    .{ -0.01081967, 0.004250476, 0.1158054, 0 },
    .{ 0.5727943, 0.3618812, 0.04506444, 0 },
    .{ -0.3408103, -0.3387892, -0.001370814, 0 },
    .{ 0.09194451, 0.1694866, -0.04522135, 0 },
    .{ -0.2284469, 0.0002017719, -0.1713975, 0 },
    .{ -0.006225481, 0.06144638, 0.2420181, 0 },
    .{ -0.02982343, -0.006279399, -0.2062609, 0 },
    .{ -0.5201085, -0.04903391, 0.04624642, 0 },
    .{ -0.05264252, -0.3609871, -0.0422296, 0 },
    .{ -0.08734705, -0.04944518, 0.02474894, 0 },
    .{ -0.04004803, 0.2931956, -0.0002400023, 0 },
    .{ -1.124138, 0.08422274, -0.000758742, 0 },
    .{ -0.3040474, -0.08474092, 0.01064564, 0 },
    .{ 0.5316121, -0.01622667, -0.01169165, 0 },
    .{ 0.08547926, -0.007554491, -0.1378794, 0 },
    .{ 0.1323455, -0.006183358, 0.1829292, 0 },
    .{ 0.08340536, 0.01284339, -0.08834174, 0 },
    .{ 0.8720136, -0.08467155, 0.04765538, 0 },
    .{ -0.1053888, 0.1825599, -0.03933764, 0 },
    .{ 0.3445318, -0.006086244, 0.09009854, 0 },
    .{ 0.7324302, -0.06759453, -0.01376117, 0 },
    .{ 0.874719, 0.01347627, 0.01993186, 0 },
    .{ 0.1046221, -0.008332798, -0.02665291, 0 },
    .{ -0.3270429, -0.005417195, 0.02168822, 0 },
    .{ -1.283338, -0.007448101, -0.02899263, 0 },
};

/// c, m, y, k en [0, 1] -> r, g, b (cuarto carril sin uso), en [0, 1].
pub inline fn cmykPoly(c: f32, m: f32, y: f32, k: f32) @Vector(4, f32) {
    const P = [4][4]f32{
        .{ 1, c, c * c, c * c * c },
        .{ 1, m, m * m, m * m * m },
        .{ 1, y, y * y, y * y * y },
        .{ 1, k, k * k, k * k * k },
    };
    var acc: @Vector(4, f32) = @splat(0);
    inline for (CMYK_EXP, CMYK_COEF) |e, cf| {
        const mono = P[0][e[0]] * P[1][e[1]] * P[2][e[2]] * P[3][e[3]];
        acc += @as(@Vector(4, f32), @splat(mono)) * cf;
    }
    return @min(@max(acc, @as(@Vector(4, f32), @splat(0))), @as(@Vector(4, f32), @splat(1)));
}

/// Tabla 4D 16×16×16×16 (nodos exactos en múltiplos de 17: 0, 17, ..., 255 -> 0..1) construida
/// una sola vez con `cmykPoly`, con interpolación simplicial 4D (5 lecturas frente a 66 monomios).
const CMYK_N: usize = 16;
var cmyk_lut_once = std.once(initCmykLut);
var cmyk_lut: [CMYK_N * CMYK_N * CMYK_N * CMYK_N][4]u8 = undefined;

fn initCmykLut() void {
    const inv15: f32 = 1.0 / 15.0;
    var idx: usize = 0;
    for (0..CMYK_N) |ci| {
        const c = @as(f32, @floatFromInt(ci)) * inv15;
        for (0..CMYK_N) |mi| {
            const m = @as(f32, @floatFromInt(mi)) * inv15;
            for (0..CMYK_N) |yi| {
                const y = @as(f32, @floatFromInt(yi)) * inv15;
                for (0..CMYK_N) |ki| {
                    const k = @as(f32, @floatFromInt(ki)) * inv15;
                    const v = cmykPoly(c, m, y, k);
                    const o: @Vector(4, u8) = @intFromFloat(v * @as(@Vector(4, f32), @splat(255.0)) + @as(@Vector(4, f32), @splat(0.5)));
                    cmyk_lut[idx] = .{ o[0], o[1], o[2], 255 };
                    idx += 1;
                }
            }
        }
    }
}

pub fn ensureCmykLut() void {
    cmyk_lut_once.call();
}

/// Conversión rápida CMYK u8 -> RGBA u8 mediante la LUT 4D (llamar antes a `ensureCmykLut`).
pub inline fn cmykU8ToRGBA(c: u8, m: u8, y: u8, k: u8) [4]u8 {
    // 15 * 17 == 255: qi = x / 17 en 0..15, ri = x - qi * 17 en 0..16
    const qc: usize = @intCast(c / 17);
    const qm: usize = @intCast(m / 17);
    const qy: usize = @intCast(y / 17);
    const qk: usize = @intCast(k / 17);
    const rc: u8 = c - @as(u8, @intCast(qc * 17));
    const rm: u8 = m - @as(u8, @intCast(qm * 17));
    const ry: u8 = y - @as(u8, @intCast(qy * 17));
    const rk: u8 = k - @as(u8, @intCast(qk * 17));
    const base: usize = (((qc << 4) | qm) << 8) | ((qy << 4) | qk);
    if ((rc | rm | ry | rk) == 0) return cmyk_lut[base];
    // Interpolación en el pentácoro (simplex 4D): ordenamos los 4 restos (red de 5 comparaciones)
    // y acumulamos solo 5 vértices en lugar de 16.
    var r = [4]u8{ rc, rm, ry, rk };
    var st = [4]usize{ 4096, 256, 16, 1 };
    const cmpSwap = struct {
        inline fn f(ra: *[4]u8, sa: *[4]usize, comptime i: usize, comptime j: usize) void {
            if (ra[i] < ra[j]) {
                const tr = ra[i];
                ra[i] = ra[j];
                ra[j] = tr;
                const ts = sa[i];
                sa[i] = sa[j];
                sa[j] = ts;
            }
        }
    };
    cmpSwap.f(&r, &st, 0, 1);
    cmpSwap.f(&r, &st, 2, 3);
    cmpSwap.f(&r, &st, 0, 2);
    cmpSwap.f(&r, &st, 1, 3);
    cmpSwap.f(&r, &st, 1, 2);
    const V = @Vector(4, u32);
    const w0: u32 = 17 - @as(u32, r[0]);
    const w1: u32 = @as(u32, r[0]) - @as(u32, r[1]);
    const w2: u32 = @as(u32, r[1]) - @as(u32, r[2]);
    const w3: u32 = @as(u32, r[2]) - @as(u32, r[3]);
    const w4: u32 = @as(u32, r[3]);
    var idx = base;
    var acc: V = @as(V, cmyk_lut[idx]) * @as(V, @splat(w0));
    if (w1 != 0 or r[0] != 0) {
        idx += st[0];
        if (w1 != 0) acc += @as(V, cmyk_lut[idx]) * @as(V, @splat(w1));
    }
    if (w2 != 0 or r[1] != 0) {
        idx += st[1];
        if (w2 != 0) acc += @as(V, cmyk_lut[idx]) * @as(V, @splat(w2));
    }
    if (w3 != 0 or r[2] != 0) {
        idx += st[2];
        if (w3 != 0) acc += @as(V, cmyk_lut[idx]) * @as(V, @splat(w3));
    }
    if (w4 != 0) {
        idx += st[3];
        acc += @as(V, cmyk_lut[idx]) * @as(V, @splat(w4));
    }
    const res = (acc + @as(V, @splat(8))) / @as(V, @splat(17));
    return .{ @intCast(res[0]), @intCast(res[1]), @intCast(res[2]), 255 };
}

pub fn cmykToRGB(c: f64, m: f64, y: f64, k: f64) [3]f32 {
    const v = cmykPoly(@floatCast(clamp01(c)), @floatCast(clamp01(m)), @floatCast(clamp01(y)), @floatCast(clamp01(k)));
    return .{ v[0], v[1], v[2] };
}

/// CalRGB (8.6.5.3): cada componente con su gamma y una matriz a XYZ, aquí ya compuesta con la
/// adaptación del blanco y el paso a sRGB lineal.
pub const IccPara = struct {
    ft: u16 = 0,
    p: [7]f64 = .{ 1, 1, 0, 0, 0, 0, 0 }, // g, a, b, c, d, e, f

    pub fn eval(self: *const IccPara, x_in: f64) f64 {
        const x = clamp01(x_in);
        const g = self.p[0];
        const a = self.p[1];
        const b = self.p[2];
        const c = self.p[3];
        const d = self.p[4];
        const e = self.p[5];
        const f = self.p[6];
        const y = switch (self.ft) {
            0 => powg(x, g),
            1 => if (x >= -b / a) powg(@max(0.0, a * x + b), g) else 0.0,
            2 => if (x >= -b / a) powg(@max(0.0, a * x + b), g) + c else c,
            3 => if (x >= d) powg(@max(0.0, a * x + b), g) else c * x,
            4 => if (x >= d) powg(@max(0.0, a * x + b), g) + e else c * x + f,
            else => x,
        };
        return clamp01(y);
    }
};

pub const CalRGB = struct {
    g: [3]f64,
    m: [9]f64,
    para: ?[3]IccPara = null,

    pub fn linearize(k: *const CalRGB, ch: usize, x: f64) f64 {
        if (k.para) |*ps| return ps[ch].eval(x);
        return powg(clamp01(x), k.g[ch]);
    }

    fn toRGB(k: *const CalRGB, c: [3]f64) [3]f32 {
        var v: [3]f64 = undefined;
        for (&v, c, 0..) |*o, x, i| o.* = k.linearize(i, x);
        const l = mulVec(&k.m, v);
        return .{ gamma(l[0]), gamma(l[1]), gamma(l[2]) };
    }
};

inline fn powg(v: f64, g: f64) f64 {
    return if (g == 1) v else std.math.pow(f64, v, g);
}

inline fn mulVec(m: *const [9]f64, v: [3]f64) [3]f64 {
    return .{
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
    };
}

fn mulMat(a: *const [9]f64, b: *const [9]f64) [9]f64 {
    var o: [9]f64 = undefined;
    for (0..3) |i| for (0..3) |j| {
        o[3 * i + j] = a[3 * i] * b[j] + a[3 * i + 1] * b[3 + j] + a[3 * i + 2] * b[6 + j];
    };
    return o;
}

/// De XYZ con el blanco `wp` a sRGB lineal: adaptación de Bradford al blanco D65 y la matriz de sRGB.
fn xyzToRGB(wp: [3]f64) [9]f64 {
    const srgb = [9]f64{ 3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415, 0.0557, -0.2040, 1.0570 };
    const brad = [9]f64{ 0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296 };
    const inv = [9]f64{ 0.9869929, -0.1470543, 0.1599627, 0.4323053, 0.5183603, 0.0492912, -0.0085287, 0.0400428, 0.9684867 };
    const d65 = mulVec(&brad, .{ 0.9505, 1, 1.089 });
    const w = mulVec(&brad, wp);
    var s = brad;
    for (0..3) |i| {
        // (un blanco imposible se deja sin adaptar)
        const k = if (w[i] > 1e-3) d65[i] / w[i] else 1;
        for (0..3) |j| s[3 * i + j] *= k;
    }
    return mulMat(&srgb, &mulMat(&inv, &s));
}

/// WhitePoint de un espacio CIE; sin uno válido, D65.
fn whitePoint(doc: *Doc, d: syn.Dict) [3]f64 {
    var w: [3]f64 = undefined;
    const a = doc.getDictKey(d, "WhitePoint").getArray() orelse return .{ 0.9505, 1, 1.089 };
    if (a.len < 3) return .{ 0.9505, 1, 1.089 };
    for (&w, a[0..3]) |*o, x| {
        o.* = doc.resolve(x).asNum() orelse 0;
        if (!(o.* > 0 and o.* < 100)) return .{ 0.9505, 1, 1.089 };
    }
    return w;
}

fn validGamma(g: f64) f64 {
    return if (g > 0 and g < 100) g else 1;
}

fn labToRGB(wp: [3]f64, m: *const [9]f64, l: f64, a: f64, b: f64) [3]f32 {
    const fy = (l + 16) / 116;
    const fx = fy + a / 500;
    const fz = fy - b / 200;
    const g = struct {
        fn f(t: f64) f64 {
            return if (t >= 6.0 / 29.0) t * t * t else 108.0 / 841.0 * (t - 4.0 / 29.0);
        }
    };
    const v = mulVec(m, .{ wp[0] * g.f(fx), wp[1] * g.f(fy), wp[2] * g.f(fz) });
    return .{ gamma(v[0]), gamma(v[1]), gamma(v[2]) };
}

/// Codificación de sRGB de un valor lineal.
pub fn gamma(v: f64) f32 {
    const c = clamp01(v);
    return @floatCast(if (c <= 0.0031308) 12.92 * c else 1.055 * std.math.pow(f64, c, 1.0 / 2.4) - 0.055);
}

pub const gray_cs = CS{ .gray = {} };
pub const rgb_cs = CS{ .rgb = {} };
pub const cmyk_cs = CS{ .cmyk = false };
pub const icc_cmyk_cs = CS{ .cmyk = true };
pub const pattern_cs = CS{ .pattern = null };

/// Sustituye un espacio de dispositivo por /DefaultGray, /DefaultRGB o /DefaultCMYK si está
/// definido en `res_cs` (ISO 32000-1 §8.6.5.6): aplica a colores directos, base de /Indexed,
/// alternativo de /Separation y /DeviceN, y espacio subyacente de /Pattern.
fn substituteDefault(doc: *Doc, alloc: std.mem.Allocator, res_cs: syn.Dict, def_name: []const u8, fallback: *const CS, depth: u32) *const CS {
    const def_obj = res_cs.get(def_name) orelse return fallback;
    const loaded = loadEx(doc, alloc, def_obj, res_cs, depth + 1, false) catch return fallback;
    if (loaded.* == .pattern or loaded.* == .indexed or loaded.ncomps() != fallback.ncomps()) return fallback;
    return loaded;
}

/// Analiza un espacio de color. `res_cs` es el diccionario /ColorSpace de los recursos (para
/// nombres). `alloc` es la memoria de vida larga (caché del renderizador).
pub fn load(doc: *Doc, alloc: std.mem.Allocator, o_in: Obj, res_cs: ?syn.Dict, depth: u32) error{ Bad, OutOfMemory }!*const CS {
    return loadEx(doc, alloc, o_in, res_cs, depth, true);
}

pub fn loadEx(doc: *Doc, alloc: std.mem.Allocator, o_in: Obj, res_cs: ?syn.Dict, depth: u32, allow_default: bool) error{ Bad, OutOfMemory }!*const CS {
    if (depth > 8) return error.Bad;
    const o = doc.resolve(o_in);
    switch (o) {
        .name => |n| {
            if (std.mem.eql(u8, n, "DeviceGray")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultGray", &gray_cs, depth);
                return &gray_cs;
            }
            if (std.mem.eql(u8, n, "DeviceRGB")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultRGB", &rgb_cs, depth);
                return &rgb_cs;
            }
            if (std.mem.eql(u8, n, "DeviceCMYK")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultCMYK", &cmyk_cs, depth);
                return &cmyk_cs;
            }
            if (std.mem.eql(u8, n, "Pattern")) return &pattern_cs;
            // cualquier otro nombre puede ser de los recursos, también el de una familia (/Indexed)
            if (res_cs) |rd| {
                if (rd.get(n)) |v| {
                    const is_def_name = std.mem.eql(u8, n, "DefaultGray") or std.mem.eql(u8, n, "DefaultRGB") or std.mem.eql(u8, n, "DefaultCMYK");
                    return loadEx(doc, alloc, v, res_cs, depth + 1, allow_default and !is_def_name);
                }
            }
            if (std.mem.eql(u8, n, "G")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultGray", &gray_cs, depth);
                return &gray_cs;
            }
            if (std.mem.eql(u8, n, "RGB")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultRGB", &rgb_cs, depth);
                return &rgb_cs;
            }
            if (std.mem.eql(u8, n, "CMYK")) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultCMYK", &cmyk_cs, depth);
                return &cmyk_cs;
            }
            if (std.mem.eql(u8, n, "CalGray")) return &gray_cs;
            if (std.mem.eql(u8, n, "CalRGB")) return &rgb_cs;
            return error.Bad;
        },
        .array => |a| {
            if (a.len == 0) return error.Bad;
            const fam = doc.resolve(a[0]).getName() orelse return error.Bad;
            if (a.len == 1) return loadEx(doc, alloc, a[0], res_cs, depth + 1, allow_default);
            if (eqlAny(fam, &.{ "DeviceGray", "G" })) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultGray", &gray_cs, depth);
                return &gray_cs;
            }
            if (eqlAny(fam, &.{ "DeviceRGB", "RGB" })) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultRGB", &rgb_cs, depth);
                return &rgb_cs;
            }
            if (std.mem.eql(u8, fam, "CalGray")) {
                const d = doc.resolve(a[1]).getDict() orelse return &gray_cs;
                const cs = try alloc.create(CS);
                cs.* = .{ .calgray = validGamma(doc.getNum(d, "Gamma", 1)) };
                return cs;
            }
            if (std.mem.eql(u8, fam, "CalRGB")) {
                const d = doc.resolve(a[1]).getDict() orelse return &rgb_cs;
                var g = [3]f64{ 1, 1, 1 };
                if (doc.getDictKey(d, "Gamma").getArray()) |v| {
                    for (0..@min(3, v.len)) |i| g[i] = validGamma(doc.resolve(v[i]).asNum() orelse 1);
                }
                // /Matrix va por columnas: XYZ de A, de B y de C
                var m = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
                if (doc.getDictKey(d, "Matrix").getArray()) |v| if (v.len >= 9) {
                    for (v[0..9], 0..) |x, i| {
                        const e = doc.resolve(x).asNum() orelse 0;
                        if (!(@abs(e) < 100)) return &rgb_cs;
                        m[i % 3 * 3 + i / 3] = e;
                    }
                };
                const cs = try alloc.create(CS);
                cs.* = .{ .calrgb = .{ .g = g, .m = mulMat(&xyzToRGB(whitePoint(doc, d)), &m) } };
                return cs;
            }
            if (eqlAny(fam, &.{ "DeviceCMYK", "CMYK" })) {
                if (allow_default) if (res_cs) |rd| return substituteDefault(doc, alloc, rd, "DefaultCMYK", &cmyk_cs, depth);
                return &cmyk_cs;
            }
            if (std.mem.eql(u8, fam, "CalCMYK")) return &cmyk_cs;
            if (std.mem.eql(u8, fam, "Lab")) {
                var wp = [3]f64{ 0.9505, 1, 1.089 };
                var range = [4]f64{ -100, 100, -100, 100 };
                if (doc.resolve(a[1]).getDict()) |d| {
                    wp = whitePoint(doc, d);
                    if (doc.getDictKey(d, "Range").getArray()) |r| {
                        for (0..@min(4, r.len)) |i| {
                            const val = doc.resolve(r[i]).asNum() orelse range[i];
                            if (std.math.isFinite(val)) range[i] = val;
                        }
                    }
                }
                if (range[0] > range[1]) std.mem.swap(f64, &range[0], &range[1]);
                if (range[2] > range[3]) std.mem.swap(f64, &range[2], &range[3]);
                const cs = try alloc.create(CS);
                cs.* = .{ .lab = .{ .wp = wp, .range = range, .rgb = xyzToRGB(wp) } };
                return cs;
            }
            if (std.mem.eql(u8, fam, "ICCBased")) {
                const s = doc.resolve(a[1]);
                const d = s.getDict() orelse return &rgb_cs;
                const n = doc.getInt(d, "N", 3);
                if (n == 3 and s == .stream) {
                    if (loadIccRgb(doc, alloc, s.stream)) |cs| return cs;
                }
                // ISO 32000-1 §8.6.5.5: el color inicial de ICCBased es 0 en todas las componentes
                // (en N=4 es 0 0 0 0 = papel, distinto de DeviceCMYK 0 0 0 1).
                if (n == 4) {
                    if (d.get("Alternate")) |alt| {
                        if (loadEx(doc, alloc, alt, res_cs, depth + 1, false)) |cs| {
                            if (cs.* == .cmyk) return &icc_cmyk_cs;
                            return cs;
                        } else |_| {}
                    }
                    return &icc_cmyk_cs;
                }
                if (d.get("Alternate")) |alt| {
                    if (loadEx(doc, alloc, alt, res_cs, depth + 1, false)) |cs| return cs else |_| {}
                }
                return switch (n) {
                    1 => &gray_cs,
                    else => &rgb_cs,
                };
            }
            if (eqlAny(fam, &.{ "Indexed", "I" })) {
                if (a.len < 4) return error.Bad;
                const base = try loadEx(doc, alloc, a[1], res_cs, depth + 1, allow_default);
                const hival: u32 = @intCast(std.math.clamp(doc.resolve(a[2]).asInt() orelse 0, 0, 255));
                const need: usize = (@as(usize, hival) + 1) *| @max(base.ncomps(), 1);
                const lo = doc.resolve(a[3]);
                const lut: []const u8 = switch (lo) {
                    .string => |s| s[0..@min(s.len, need)],
                    .stream => |s| blk: {
                        // Decodificar en gpa temporal (<= 64 KiB) y duplicar solo `need` (<= 8 KiB) en la arena.
                        const tmp = doc.decodeStreamRaw(s, doc.gpa, @max(need, 65536)) catch break :blk &.{};
                        defer doc.gpa.free(tmp);
                        break :blk alloc.dupe(u8, tmp[0..@min(tmp.len, need)]) catch &.{};
                    },
                    else => &.{},
                };
                const cs = try alloc.create(CS);
                cs.* = .{ .indexed = .{ .base = base, .hival = hival, .lut = lut } };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Separation") or std.mem.eql(u8, fam, "DeviceN")) {
                if (a.len < 4) return error.Bad;
                const is_sep = std.mem.eql(u8, fam, "Separation");
                var n: u32 = 1;
                var none = false;
                const names = doc.resolve(a[1]);
                if (is_sep) {
                    if (names.getName()) |nm| none = std.mem.eql(u8, nm, "None");
                } else if (names.getArray()) |na| {
                    n = @intCast(@min(na.len, MAX_COMPS));
                    none = true;
                    for (na) |x| {
                        if (!std.mem.eql(u8, doc.resolve(x).getName() orelse "", "None")) none = false;
                    }
                }
                if (n == 0) n = 1;
                const alt = loadEx(doc, alloc, a[2], res_cs, depth + 1, allow_default) catch &gray_cs;
                const func = function.load(doc, alloc, a[3]) catch null;
                const cs = try alloc.create(CS);
                cs.* = .{ .sep = .{ .n = n, .alt = alt, .func = func, .none = none } };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Pattern")) {
                const under = loadEx(doc, alloc, a[1], res_cs, depth + 1, allow_default) catch null;
                const cs = try alloc.create(CS);
                cs.* = .{ .pattern = under };
                return cs;
            }
            return error.Bad;
        },
        else => return error.Bad,
    }
}

fn be32(b: []const u8, off: usize) u32 {
    return (@as(u32, b[off]) << 24) | (@as(u32, b[off + 1]) << 16) | (@as(u32, b[off + 2]) << 8) | b[off + 3];
}

fn s15f16(b: []const u8, off: usize) f64 {
    const v: i32 = @bitCast(be32(b, off));
    return @as(f64, @floatFromInt(v)) / 65536.0;
}

/// Perfil ICC RGB matriz+TRC (p. ej. Generic HDR gamma 1.0, Adobe RGB 1998): lo convierte a CalRGB.
/// Perfiles sRGB con curva tabulada o perfiles enormes (>256 KiB, CLUTs/hostiles) devuelven null
/// para usar el camino rápido `&rgb_cs` o `/Alternate`.
fn loadIccRgb(doc: *Doc, alloc: std.mem.Allocator, s: *const syn.Stream) ?*const CS {
    if (s.raw.len > (2 << 20)) return null;
    const icc = doc.decodeStreamRaw(s, doc.gpa, 256 << 10) catch return null;
    defer doc.gpa.free(icc);
    if (icc.len < 132) return null;
    if (!std.mem.eql(u8, icc[16..20], "RGB ") or !std.mem.eql(u8, icc[20..24], "XYZ ")) return null;
    const ntags = @min(be32(icc, 128), 64);
    var xyz_off = [3]usize{ 0, 0, 0 };
    var trc_off = [3]usize{ 0, 0, 0 };
    var trc_len = [3]usize{ 0, 0, 0 };
    for (0..ntags) |i| {
        const rec = 132 + i * 12;
        if (rec + 12 > icc.len) break;
        const tag = icc[rec .. rec + 4];
        const off: usize = be32(icc, rec + 4);
        const ln: usize = be32(icc, rec + 8);
        if (off > icc.len or ln > icc.len - off) continue;
        if (std.mem.eql(u8, tag, "rXYZ") and ln >= 20) xyz_off[0] = off;
        if (std.mem.eql(u8, tag, "gXYZ") and ln >= 20) xyz_off[1] = off;
        if (std.mem.eql(u8, tag, "bXYZ") and ln >= 20) xyz_off[2] = off;
        if (std.mem.eql(u8, tag, "rTRC") and ln >= 12) {
            trc_off[0] = off;
            trc_len[0] = ln;
        }
        if (std.mem.eql(u8, tag, "gTRC") and ln >= 12) {
            trc_off[1] = off;
            trc_len[1] = ln;
        }
        if (std.mem.eql(u8, tag, "bTRC") and ln >= 12) {
            trc_off[2] = off;
            trc_len[2] = ln;
        }
    }
    if (xyz_off[0] == 0 or xyz_off[1] == 0 or xyz_off[2] == 0) return null;
    if (trc_off[0] == 0 or trc_off[1] == 0 or trc_off[2] == 0) return null;
    var g = [3]f64{ 1, 1, 1 };
    var paras: [3]IccPara = .{ .{}, .{}, .{} };
    var use_para = false;
    for (0..3) |c| {
        const o = trc_off[c];
        if (std.mem.eql(u8, icc[o .. o + 4], "curv")) {
            const cnt = be32(icc, o + 8);
            if (cnt == 0) {
                g[c] = 1.0;
                paras[c] = .{ .ft = 0, .p = .{ 1.0, 1, 0, 0, 0, 0, 0 } };
            } else if (cnt == 1 and trc_len[c] >= 14) {
                const u8f8: u16 = (@as(u16, icc[o + 12]) << 8) | icc[o + 13];
                const gv = validGamma(@as(f64, @floatFromInt(u8f8)) / 256.0);
                g[c] = gv;
                paras[c] = .{ .ft = 0, .p = .{ gv, 1, 0, 0, 0, 0, 0 } };
            } else {
                return null;
            }
        } else if (std.mem.eql(u8, icc[o .. o + 4], "para") and trc_len[c] >= 16) {
            // ICC.1:2010 §10.15 parametricCurveType (Display P3, sRGB v4, etc.)
            const ft: u16 = (@as(u16, icc[o + 8]) << 8) | icc[o + 9];
            const nparams: usize = switch (ft) {
                0 => 1,
                1 => 3,
                2 => 4,
                3 => 5,
                4 => 7,
                else => return null,
            };
            if (trc_len[c] < 12 + nparams * 4) return null;
            var pr = IccPara{ .ft = ft };
            for (0..nparams) |pi| {
                const pv = s15f16(icc, o + 12 + pi * 4);
                if (!std.math.isFinite(pv) or @abs(pv) > 100.0) return null;
                pr.p[pi] = pv;
            }
            if ((ft == 1 or ft == 2) and pr.p[1] == 0.0) return null;
            if (!(pr.p[0] > 0.0)) return null;
            paras[c] = pr;
            use_para = true;
        } else {
            return null;
        }
    }
    var m: [9]f64 = undefined;
    for (0..3) |col| {
        const o = xyz_off[col];
        if (!std.mem.eql(u8, icc[o .. o + 4], "XYZ ")) return null;
        const x = s15f16(icc, o + 8);
        const y = s15f16(icc, o + 12);
        const z = s15f16(icc, o + 16);
        if (!(@abs(x) < 10 and @abs(y) < 10 and @abs(z) < 10)) return null;
        m[0 * 3 + col] = x;
        m[1 * 3 + col] = y;
        m[2 * 3 + col] = z;
    }
    // PCS de ICC es D50 (0.9642, 1.0, 0.8249)
    const cs = alloc.create(CS) catch return null;
    cs.* = .{ .calrgb = .{ .g = g, .m = mulMat(&xyzToRGB(.{ 0.9642, 1.0, 0.8249 }), &m), .para = if (use_para) paras else null } };
    return cs;
}

fn eqlAny(n: []const u8, list: []const []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, n, x)) return true;
    }
    return false;
}
