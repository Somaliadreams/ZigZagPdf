//! Lienzo RGBA (premultiplicado, 8 bits), máscaras y composición con los modos de fusión de PDF.
const std = @import("std");
const geom = @import("geom.zig");
const heap = @import("../heap.zig");
const parallel = @import("../parallel.zig");
const IRect = geom.IRect;

pub const Pixmap = struct {
    /// Rectángulo de dispositivo que cubre.
    r: IRect,
    data: []u8, // RGBA premultiplicado, filas de r.w()*4 bytes
    /// Copia en coma flotante (premultiplicada, en 0..255) que llevan al día los rellenos de
    /// FillSink en modo Normal, para medias sin el redondeo a 8 bits (Ctx.tileAverage).
    fdata: ?[]f32 = null,
    /// `true` si `Pixmap.deinit` debe liberar `fdata` (falso cuando se presta un búfer externo).
    fdata_owned: bool = false,
    /// algún relleno de FillSink no pudo llevar al día `fdata`
    fbad: bool = false,
    /// `true` cuando el consumidor solo lee `fdata` mientras `!fbad` (omite escribir `data` en `compositePremulFOnly`).
    fonly: bool = false,
    /// Grupo aislado en espacio sustractivo `/CS /DeviceCMYK` (ISO 32000-1 §11.3.5.1): 5 floats/px
    /// `(C, M, Y, K, alpha)` no premultiplicados, convertidos a `data` al terminar el grupo.
    cmyk_data: ?[]f32 = null,
    /// Lienzo de muestras 4x4 por píxel (mosaicos por muestras): los rellenos lisos cuantizan
    /// cada muestra con un umbral ordenado según su sitio dentro del píxel, y no redondeando; así
    /// la media de las 16 no arrastra el redondeo de cada una.
    dither: bool = false,
    /// Marca por fila (1 byte/fila) en lienzos de grupo reutilizados: cualquier escritura vía
    /// `row(y)` enciende su fila para componer y limpiar solo las filas tocadas.
    dirty: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator, r: IRect) !Pixmap {
        const n = r.area() * 4;
        const d = try gpa.alloc(u8, n);
        if (!heap.freshZero(gpa, n)) @memset(d, 0);
        return .{ .r = r, .data = d };
    }
    /// Sin borrar: para quien escribe después todos los bytes.
    pub fn initUndef(gpa: std.mem.Allocator, r: IRect) !Pixmap {
        return .{ .r = r, .data = try gpa.alloc(u8, r.area() * 4) };
    }
    pub fn attachFloat(p: *Pixmap, gpa: std.mem.Allocator) void {
        if (p.fdata != null) return;
        const n = p.r.area() * 4;
        const fb = gpa.alloc(f32, n) catch return;
        @memset(fb, 0);
        p.fdata = fb;
        p.fdata_owned = true;
    }
    /// Marca `fdata` como desincronizado. Si `fonly` estaba activo (no se escribió `data`),
    /// vuelca primero `fdata` a `data` para no perder los pintados previos.
    pub fn markFBad(p: *Pixmap) void {
        if (p.fonly and !p.fbad) {
            if (p.fdata) |fd| {
                const n = @min(p.data.len, fd.len);
                for (fd[0..n], p.data[0..n]) |v, *o| {
                    o.* = @intFromFloat(@max(@as(f32, 0), @min(v + 0.5, @as(f32, 255))));
                }
            }
            if (p.dirty) |drt| @memset(drt, 1);
            p.fonly = false;
        }
        p.fbad = true;
    }
    pub fn attachFloatUndef(p: *Pixmap, gpa: std.mem.Allocator) void {
        if (p.fdata != null) return;
        const fb = gpa.alloc(f32, p.r.area() * 4) catch return;
        p.fdata = fb;
        p.fdata_owned = true;
    }
    pub fn deinit(p: *Pixmap, gpa: std.mem.Allocator) void {
        gpa.free(p.data);
        if (p.fdata_owned) if (p.fdata) |fd| gpa.free(fd);
        p.* = undefined;
    }
    pub fn fill(p: *Pixmap, rgba: [4]u8) void {
        if (p.fdata) |fd| {
            const fv = [4]f32{ @floatFromInt(rgba[0]), @floatFromInt(rgba[1]), @floatFromInt(rgba[2]), @floatFromInt(rgba[3]) };
            var fi: usize = 0;
            while (fi + 4 <= fd.len) : (fi += 4) fd[fi..][0..4].* = fv;
        }
        if (p.dirty) |d| @memset(d, 1);
        // un solo valor (el blanco de cada página): memset, que va a lo ancho de la memoria
        if (rgba[0] == rgba[1] and rgba[1] == rgba[2] and rgba[2] == rgba[3]) {
            if (p.data.len >= (1 << 18) and parallel.threadCount() > 1) {
                const CH: usize = 1 << 18;
                const Job = struct {
                    buf: []u8,
                    v: u8,
                    fn run(j: *const @This(), ci: usize) void {
                        const a = ci * CH;
                        const b = @min(j.buf.len, a + CH);
                        @memset(j.buf[a..b], j.v);
                    }
                };
                const job = Job{ .buf = p.data, .v = rgba[0] };
                parallel.forEach((p.data.len + CH - 1) / CH, &job, Job.run);
            } else @memset(p.data, rgba[0]);
            return;
        }
        if (p.data.len < 4) return;
        const w4: u32 = @bitCast(rgba);
        const words: []align(1) u32 = std.mem.bytesAsSlice(u32, p.data);
        if (p.data.len >= (1 << 18) and parallel.threadCount() > 1) {
            const CH: usize = 1 << 16;
            const Job = struct {
                buf: []align(1) u32,
                v: u32,
                fn run(j: *const @This(), ci: usize) void {
                    const a = ci * CH;
                    const b = @min(j.buf.len, a + CH);
                    @memset(j.buf[a..b], j.v);
                }
            };
            const job = Job{ .buf = words, .v = w4 };
            parallel.forEach((words.len + CH - 1) / CH, &job, Job.run);
        } else @memset(words, w4);
    }
    pub inline fn row(p: *const Pixmap, y: i32) []u8 {
        const yi: usize = @intCast(y - p.r.y0);
        if (p.dirty) |d| {
            if (@atomicLoad(u8, &d[yi], .monotonic) == 0) @atomicStore(u8, &d[yi], 1, .monotonic);
        }
        const w = p.r.w();
        const off = yi * w * 4;
        return p.data[off .. off + w * 4];
    }
};

/// Máscara de 8 bits en un rectángulo; fuera vale `outside`.
pub const Mask = struct {
    r: IRect,
    data: []u8,
    outside: u8 = 0,

    pub fn init(gpa: std.mem.Allocator, r: IRect, outside: u8) !*Mask {
        const m = try gpa.create(Mask);
        errdefer gpa.destroy(m);
        const d = try gpa.alloc(u8, r.area());
        if (outside != 0 or !heap.freshZero(gpa, d.len)) {
            if (d.len >= (1 << 18) and parallel.threadCount() > 1) {
                const CH: usize = 1 << 18;
                const Job = struct {
                    buf: []u8,
                    val: u8,
                    fn run(j: *const @This(), ci: usize) void {
                        const a = ci * CH;
                        const b = @min(j.buf.len, a + CH);
                        @memset(j.buf[a..b], j.val);
                    }
                };
                const job = Job{ .buf = d, .val = outside };
                parallel.forEach((d.len + CH - 1) / CH, &job, Job.run);
            } else @memset(d, outside);
        }
        m.* = .{ .r = r, .data = d, .outside = outside };
        return m;
    }
    pub fn deinit(m: *Mask, gpa: std.mem.Allocator) void {
        gpa.free(m.data);
        gpa.destroy(m);
    }
    /// Multiplica `alpha[i]` (fila y, desde x0) por la máscara.
    pub fn apply(m: *const Mask, y: i32, x0: i32, alpha: []f32) void {
        const o: f32 = @as(f32, @floatFromInt(m.outside)) * (1.0 / 255.0);
        if (y < m.r.y0 or y >= m.r.y1) {
            if (m.outside != 255) for (alpha) |*a| {
                a.* *= o;
            };
            return;
        }
        const w = m.r.w();
        const rowd = m.data[@as(usize, @intCast(y - m.r.y0)) * w ..][0..w];
        if (x0 >= m.r.x0 and x0 + @as(i32, @intCast(alpha.len)) <= m.r.x1) {
            // tramo entero dentro: sin comprobaciones (se vectoriza)
            const src = rowd[@intCast(x0 - m.r.x0)..][0..alpha.len];
            for (alpha, src) |*a, v| a.* *= @as(f32, @floatFromInt(v)) * (1.0 / 255.0);
            return;
        }
        for (alpha, 0..) |*a, i| {
            const x = x0 + @as(i32, @intCast(i));
            if (x < m.r.x0 or x >= m.r.x1) {
                a.* *= o;
            } else {
                a.* *= @as(f32, @floatFromInt(rowd[@intCast(x - m.r.x0)])) * (1.0 / 255.0);
            }
        }
    }
    pub inline fn at(m: *const Mask, x: i32, y: i32) u8 {
        if (x < m.r.x0 or x >= m.r.x1 or y < m.r.y0 or y >= m.r.y1) return m.outside;
        return m.data[@as(usize, @intCast(y - m.r.y0)) * m.r.w() + @as(usize, @intCast(x - m.r.x0))];
    }
};

pub const Blend = enum(u8) {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    pub fn separable(m: Blend) bool {
        return switch (m) {
            .hue, .saturation, .color, .luminosity => false,
            else => true,
        };
    }

    pub fn fromName(n: []const u8) Blend {
        return known(n) orelse .normal;
    }

    /// null: no es ninguno de la norma
    pub fn known(n: []const u8) ?Blend {
        const map = .{
            .{ "Normal", .normal },         .{ "Compatible", .normal },   .{ "Multiply", .multiply },
            .{ "Screen", .screen },         .{ "Overlay", .overlay },     .{ "Darken", .darken },
            .{ "Lighten", .lighten },       .{ "ColorDodge", .color_dodge }, .{ "ColorBurn", .color_burn },
            .{ "HardLight", .hard_light },  .{ "SoftLight", .soft_light }, .{ "Difference", .difference },
            .{ "Exclusion", .exclusion },   .{ "Hue", .hue },             .{ "Saturation", .saturation },
            .{ "Color", .color },           .{ "Luminosity", .luminosity },
        };
        inline for (map) |e| {
            if (std.mem.eql(u8, n, e[0])) return e[1];
        }
        return null;
    }
};

inline fn sepBlend(comptime m: Blend, cb: f32, cs: f32) f32 {
    return switch (m) {
        .normal => cs,
        .multiply => cb * cs,
        .screen => cb + cs - cb * cs,
        .overlay => hardLight(cs, cb),
        .darken => @min(cb, cs),
        .lighten => @max(cb, cs),
        .color_dodge => if (cb == 0) 0 else if (cs >= 1) 1 else @min(1, cb / (1 - cs)),
        .color_burn => if (cb >= 1) 1 else if (cs <= 0) 0 else 1 - @min(1, (1 - cb) / cs),
        .hard_light => hardLight(cb, cs),
        .soft_light => softLight(cb, cs),
        .difference => @abs(cb - cs),
        .exclusion => cb + cs - 2 * cb * cs,
        else => cs,
    };
}
inline fn hardLight(cb: f32, cs: f32) f32 {
    return if (cs <= 0.5) cb * 2 * cs else {
        const s = 2 * cs - 1;
        return cb + s - cb * s;
    };
}
inline fn softLight(cb: f32, cs: f32) f32 {
    if (cs <= 0.5) return cb - (1 - 2 * cs) * cb * (1 - cb);
    const d = if (cb <= 0.25) ((16 * cb - 12) * cb + 4) * cb else @sqrt(cb);
    return cb + (2 * cs - 1) * (d - cb);
}

inline fn lum(c: [3]f32) f32 {
    return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
}
fn clipColor(c: [3]f32) [3]f32 {
    const l = lum(c);
    const n = @min(c[0], @min(c[1], c[2]));
    const x = @max(c[0], @max(c[1], c[2]));
    var o = c;
    if (n < 0) {
        for (&o) |*v| v.* = l + (v.* - l) * l / (l - n);
    }
    if (x > 1) {
        for (&o) |*v| v.* = l + (v.* - l) * (1 - l) / (x - l);
    }
    return o;
}
fn setLum(c: [3]f32, l: f32) [3]f32 {
    const d = l - lum(c);
    return clipColor(.{ c[0] + d, c[1] + d, c[2] + d });
}
fn sat(c: [3]f32) f32 {
    return @max(c[0], @max(c[1], c[2])) - @min(c[0], @min(c[1], c[2]));
}
fn setSat(c: [3]f32, s: f32) [3]f32 {
    const mx = @max(c[0], @max(c[1], c[2]));
    const mn = @min(c[0], @min(c[1], c[2]));
    if (mx <= mn) return .{ 0, 0, 0 };
    var o: [3]f32 = undefined;
    for (0..3) |i| o[i] = (c[i] - mn) * s / (mx - mn);
    return o;
}

fn nonSep(m: Blend, cb: [3]f32, cs: [3]f32) [3]f32 {
    return switch (m) {
        .hue => setLum(setSat(cs, sat(cb)), lum(cb)),
        .saturation => setLum(setSat(cb, sat(cs)), lum(cb)),
        .color => setLum(cs, lum(cb)),
        .luminosity => setLum(cb, lum(cs)),
        else => cs,
    };
}

/// B(cb, cs) de la norma (11.3.5), con colores sin premultiplicar.
pub fn blendColor(mode: Blend, cb: [3]f32, cs: [3]f32) [3]f32 {
    switch (mode) {
        .hue, .saturation, .color, .luminosity => return nonSep(mode, cb, cs),
        inline else => |m| {
            var o: [3]f32 = undefined;
            for (0..3) |i| o[i] = sepBlend(m, cb[i], cs[i]);
            return o;
        },
    }
}

/// Compone una fila: `src[i]` = color sin premultiplicar (r,g,b) y alfa efectivo en [3].
pub fn compositeRow(dst: []u8, src: []const [4]f32, mode: Blend) void {
    switch (mode) {
        inline else => |m| compositeRowT(m, dst, src),
    }
}

const V4 = @Vector(4, f32);

/// ¿Tiene el modo versión vectorial (cuatro canales a la vez, mismas operaciones por canal)?
fn sepVec(comptime m: Blend) bool {
    return switch (m) {
        .normal, .multiply, .screen, .darken, .lighten, .difference, .exclusion => true,
        else => false,
    };
}

inline fn sepBlendV(comptime m: Blend, cb: V4, cs: V4) V4 {
    return switch (m) {
        .normal => cs,
        .multiply => cb * cs,
        .screen => cb + cs - cb * cs,
        .darken => @min(cb, cs),
        .lighten => @max(cb, cs),
        .difference => @abs(cb - cs),
        .exclusion => cb + cs - @as(V4, @splat(2)) * cb * cs,
        else => unreachable,
    };
}

/// compositeRowT con los canales en un vector: cada canal hace exactamente las mismas
/// operaciones que en la versión escalar (mismo resultado, bit a bit).
fn compositeRowV(comptime m: Blend, dst: []u8, src: []const [4]f32) void {
    const k255: V4 = @splat(255);
    const inv255: V4 = @splat(1.0 / 255.0);
    for (src, 0..) |s, i| {
        const as = s[3];
        if (!(as > 0)) continue;
        const d = dst[i * 4 ..][0..4];
        const dv: V4 = @floatFromInt(@as(@Vector(4, u8), d.*));
        const ab: f32 = dv[3] * (1.0 / 255.0);
        var out: V4 = undefined;
        if (m == .normal or ab == 0) {
            const k = 1 - as;
            // canal 3: (1*as)*255 = as*255
            const sv = V4{ s[0], s[1], s[2], 1 };
            out = sv * @as(V4, @splat(as)) * k255 + dv * @as(V4, @splat(k));
        } else {
            const inv_ab = 1.0 / ab;
            const cb = dv * inv255 * @as(V4, @splat(inv_ab));
            const sv = V4{ s[0], s[1], s[2], 0 };
            const bl = sepBlendV(m, @min(@as(V4, @splat(1)), cb), sv);
            const co = @as(V4, @splat((1 - ab) * as)) * sv + @as(V4, @splat(1 - as)) * (dv * inv255) + @as(V4, @splat(as * ab)) * bl;
            out = co * k255;
            out[3] = (as + ab - as * ab) * 255;
        }
        const cl = @max(@as(V4, @splat(0)), @min(out + @as(V4, @splat(0.5)), k255));
        d.* = @as(@Vector(4, u8), @intFromFloat(cl));
    }
}

fn compositeRowT(comptime m: Blend, dst: []u8, src: []const [4]f32) void {
    if (comptime sepVec(m)) return compositeRowV(m, dst, src);
    for (src, 0..) |s, i| {
        const as = s[3];
        if (!(as > 0)) continue;
        const d = dst[i * 4 ..][0..4];
        const ab: f32 = @as(f32, @floatFromInt(d[3])) * (1.0 / 255.0);
        var out: [4]f32 = undefined;
        if (m == .normal or ab == 0) {
            const k = 1 - as;
            out[0] = s[0] * as * 255 + @as(f32, @floatFromInt(d[0])) * k;
            out[1] = s[1] * as * 255 + @as(f32, @floatFromInt(d[1])) * k;
            out[2] = s[2] * as * 255 + @as(f32, @floatFromInt(d[2])) * k;
            out[3] = as * 255 + @as(f32, @floatFromInt(d[3])) * k;
        } else {
            const inv_ab = 1.0 / ab;
            const cb = [3]f32{
                @as(f32, @floatFromInt(d[0])) * (1.0 / 255.0) * inv_ab,
                @as(f32, @floatFromInt(d[1])) * (1.0 / 255.0) * inv_ab,
                @as(f32, @floatFromInt(d[2])) * (1.0 / 255.0) * inv_ab,
            };
            var bl: [3]f32 = undefined;
            if (m == .hue or m == .saturation or m == .color or m == .luminosity) {
                bl = nonSep(m, cb, .{ s[0], s[1], s[2] });
            } else {
                inline for (0..3) |c| bl[c] = sepBlend(m, @min(1, cb[c]), s[c]);
            }
            inline for (0..3) |c| {
                const co = (1 - ab) * as * s[c] + (1 - as) * (@as(f32, @floatFromInt(d[c])) * (1.0 / 255.0)) + as * ab * bl[c];
                out[c] = co * 255;
            }
            out[3] = (as + ab - as * ab) * 255;
        }
        inline for (0..4) |c| d[c] = @intFromFloat(std.math.clamp(out[c] + 0.5, 0, 255));
    }
}

/// Composición con color sólido y alfa por píxel (camino rápido para el modo Normal y SIMD 8x en mezclas).
pub fn compositeSolid(dst: []u8, rgb: [3]f32, alpha: []const f32, mode: Blend) void {
    if (mode == .normal) {
        const zero: V4 = @splat(0);
        const k255: V4 = @splat(255);
        const raw_sv = V4{ rgb[0] * 255, rgb[1] * 255, rgb[2] * 255, 255 };
        const sv = @max(zero, @min(raw_sv, k255));
        const half: V4 = @splat(0.5);
        const solid: [4]u8 = @as(@Vector(4, u8), @intFromFloat(@max(zero, @min(sv + half, k255))));
        for (alpha, 0..) |a, i| {
            if (!(a > 0)) continue;
            const d = dst[i * 4 ..][0..4];
            if (a >= 1) {
                d.* = solid;
                continue;
            }
            const dv: V4 = @floatFromInt(@as(@Vector(4, u8), d.*));
            const out = @max(zero, @min(sv * @as(V4, @splat(a)) + dv * @as(V4, @splat(1 - a)) + half, k255));
            d.* = @as(@Vector(4, u8), @intFromFloat(out));
        }
        return;
    }
    const CH = 256;
    const sr: [CH]f32 = @splat(rgb[0]);
    const sg: [CH]f32 = @splat(rgb[1]);
    const sb: [CH]f32 = @splat(rgb[2]);
    const sa: [CH]f32 = @splat(1.0);
    var i: usize = 0;
    while (i < alpha.len) {
        const n: usize = @min(CH, alpha.len - i);
        compositePremul(dst[i * 4 .. (i + n) * 4], sr[0..n], sg[0..n], sb[0..n], sa[0..n], alpha[i..][0..n], mode);
        i += n;
    }
}

/// Composición de una fila con la fuente premultiplicada en planos (sr, sg, sb, sa en 0..1) y
/// una cobertura por píxel (`cov`: alfa constante, recorte y máscara suave). Ocho píxeles a la
/// vez; las fórmulas son las de compositeRowT (11.3.5, 11.3.6) reescritas en premultiplicado.
pub fn compositePremul(dst: []u8, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32, mode: Blend) void {
    switch (mode) {
        inline else => |m| compositePremulT(m, dst, sr, sg, sb, sa, cov),
    }
}

/// dst = k·src + (1−k)·dst, en premultiplicado, con un peso `k` por píxel.
pub fn lerpPremul(dst: []u8, src: []const u8, k: []const f32) void {
    for (k, 0..) |a, i| {
        if (!(a > 0)) continue;
        const d = dst[i * 4 ..][0..4];
        const s = src[i * 4 ..][0..4];
        if (a >= 1) {
            d.* = s.*;
            continue;
        }
        const dv: V4 = @floatFromInt(@as(@Vector(4, u8), d.*));
        const sv: V4 = @floatFromInt(@as(@Vector(4, u8), s.*));
        d.* = @as(@Vector(4, u8), @intFromFloat(dv + (sv - dv) * @as(V4, @splat(a)) + @as(V4, @splat(0.5))));
    }
}

/// Color de un grupo no aislado sin la contribución de su fondo (ISO 32000-1, 11.4.8):
/// C = Cn + (Cn − C0)·(α0/αg − α0). `own` trae el alfa propio del grupo (αg) y se lleva el color
/// premultiplicado por él; `acc` es lo acumulado sobre el fondo (Cn, αn) y `back` el fondo (C0, α0).
pub fn removeBackdrop(own: []u8, acc: []const u8, back: []const u8) void {
    var i: usize = 0;
    while (i < own.len) : (i += 4) {
        const ag: f32 = @as(f32, @floatFromInt(own[i + 3])) * (1.0 / 255.0);
        if (!(ag > 0)) continue;
        const an: f32 = @floatFromInt(acc[i + 3]);
        const b0: f32 = @floatFromInt(back[i + 3]);
        const w = b0 * (1.0 / 255.0) * (1 / ag - 1);
        for (0..3) |q| {
            const cn = if (an > 0) @as(f32, @floatFromInt(acc[i + q])) / an else 0;
            const c0 = if (b0 > 0) @as(f32, @floatFromInt(back[i + q])) / b0 else 0;
            const v = std.math.clamp(cn + (cn - c0) * w, 0, 1);
            own[i + q] = @intFromFloat(v * ag * 255 + 0.5);
        }
    }
}

const V8 = @Vector(8, f32);
const B8 = @Vector(8, bool);

fn compositePremulT(comptime m: Blend, dst: []u8, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32) void {
    const n = sa.len;
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        premul8(m, dst[i * 4 ..][0..32], sr[i..][0..8].*, sg[i..][0..8].*, sb[i..][0..8].*, sa[i..][0..8].*, cov[i..][0..8].*);
    }
    if (i < n) {
        // cola: por un búfer de ocho con cobertura nula en lo que sobra
        const k = n - i;
        var d: [32]u8 = @splat(0);
        var a: [5][8]f32 = .{ @splat(0), @splat(0), @splat(0), @splat(0), @splat(0) };
        @memcpy(d[0 .. k * 4], dst[i * 4 .. n * 4]);
        @memcpy(a[0][0..k], sr[i..n]);
        @memcpy(a[1][0..k], sg[i..n]);
        @memcpy(a[2][0..k], sb[i..n]);
        @memcpy(a[3][0..k], sa[i..n]);
        @memcpy(a[4][0..k], cov[i..n]);
        premul8(m, &d, a[0], a[1], a[2], a[3], a[4]);
        @memcpy(dst[i * 4 .. n * 4], d[0 .. k * 4]);
    }
}

inline fn lum8(r: V8, g: V8, b: V8) V8 {
    return @as(V8, @splat(0.3)) * r + @as(V8, @splat(0.59)) * g + @as(V8, @splat(0.11)) * b;
}

fn clipColor8(c: *[3]V8) void {
    const l = lum8(c[0], c[1], c[2]);
    const n = @min(c[0], @min(c[1], c[2]));
    const x = @max(c[0], @max(c[1], c[2]));
    const z: V8 = @splat(0);
    const one: V8 = @splat(1);
    const lo = n < z;
    const hi = x > one;
    const kl = l / (l - n);
    const kh = (one - l) / (x - l);
    inline for (0..3) |i| {
        var v = c[i];
        v = @select(f32, lo, l + (v - l) * kl, v);
        v = @select(f32, hi, l + (v - l) * kh, v);
        c[i] = v;
    }
}

fn setLum8(c: [3]V8, l: V8) [3]V8 {
    const d = l - lum8(c[0], c[1], c[2]);
    var o = [3]V8{ c[0] + d, c[1] + d, c[2] + d };
    clipColor8(&o);
    return o;
}

fn setSat8(c: [3]V8, s: V8) [3]V8 {
    const mx = @max(c[0], @max(c[1], c[2]));
    const mn = @min(c[0], @min(c[1], c[2]));
    const ok = mx > mn;
    const k = s / (mx - mn);
    var o: [3]V8 = undefined;
    inline for (0..3) |i| o[i] = @select(f32, ok, (c[i] - mn) * k, @as(V8, @splat(0)));
    return o;
}

inline fn sepBlend8(comptime m: Blend, cb: V8, cs: V8) V8 {
    const one: V8 = @splat(1);
    const z: V8 = @splat(0);
    const half: V8 = @splat(0.5);
    const two: V8 = @splat(2);
    return switch (m) {
        .overlay, .hard_light => blk: {
            // overlay = hard_light con los papeles cambiados
            const b = if (m == .overlay) cs else cb;
            const t = if (m == .overlay) cb else cs;
            const s2 = two * t - one;
            break :blk @select(f32, t <= half, b * two * t, b + s2 - b * s2);
        },
        .color_dodge => blk: {
            const q = @min(one, cb / (one - cs));
            const r = @select(f32, cs >= one, one, q);
            break :blk @select(f32, cb == z, z, r);
        },
        .color_burn => blk: {
            const q = one - @min(one, (one - cb) / cs);
            const r = @select(f32, cs <= z, z, q);
            break :blk @select(f32, cb >= one, one, r);
        },
        .soft_light => blk: {
            const lo = cb - (one - two * cs) * cb * (one - cb);
            const d = @select(f32, cb <= @as(V8, @splat(0.25)), ((@as(V8, @splat(16)) * cb - @as(V8, @splat(12))) * cb + @as(V8, @splat(4))) * cb, @sqrt(cb));
            break :blk @select(f32, cs <= half, lo, cb + (two * cs - one) * (d - cb));
        },
        else => cs,
    };
}

/// Composición en espacio sustractivo CMYK (ISO 32000-1 §11.3.5.1): los modos separables se
/// evalúan sobre los complementos `(1 - c)` de cada tinta, devolviendo `1 - B(1 - cb, 1 - cs)`.
pub fn compositeSolidCmyk(dst: []f32, src: [4]f32, cov: []const f32, mode: Blend) void {
    switch (mode) {
        inline else => |m| compositeSolidCmykT(m, dst, src, cov),
    }
}

fn compositeSolidCmykT(comptime m: Blend, dst: []f32, src: [4]f32, cov: []const f32) void {
    for (cov, 0..) |as_raw, k| {
        const as = std.math.clamp(as_raw, @as(f32, 0), @as(f32, 1));
        if (!(as > 0)) continue;
        const p = dst[k * 5 ..][0..5];
        const ab = p[4];
        const ar = ab + as - ab * as;
        if (!(ar > 0)) continue;
        const inv_ar = 1.0 / ar;
        const w_b = (1.0 - as) * ab;
        const w_s = (1.0 - ab) * as;
        const w_m = ab * as;
        inline for (0..4) |ch| {
            const cb = p[ch];
            const cs = src[ch];
            const b = if (m == .normal)
                cs
            else if (comptime m.separable())
                1.0 - sepBlend(m, 1.0 - cb, 1.0 - cs)
            else
                cs;
            p[ch] = std.math.clamp((w_b * cb + w_s * cs + w_m * b) * inv_ar, @as(f32, 0), @as(f32, 1));
        }
        p[4] = std.math.clamp(ar, @as(f32, 0), @as(f32, 1));
    }
}

/// Compone una fila premultiplicada en coma flotante (0..255 en `dst_f`) y actualiza también `dst_u8`.
pub fn compositePremulF(dst_u8: []u8, dst_f: []f32, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32, mode: Blend) void {
    switch (mode) {
        inline else => |m| compositePremulFT(m, dst_u8, dst_f, sr, sg, sb, sa, cov),
    }
}

pub fn compositePremulFOnly(dst_f: []f32, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32, mode: Blend) void {
    switch (mode) {
        inline else => |m| compositePremulFOnlyT(m, dst_f, sr, sg, sb, sa, cov),
    }
}

fn compositePremulFOnlyT(comptime m: Blend, dst_f: []f32, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32) void {
    const n = cov.len;
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        premul8FOnly(m, dst_f[i * 4 ..][0..32], sr[i..][0..8].*, sg[i..][0..8].*, sb[i..][0..8].*, sa[i..][0..8].*, cov[i..][0..8].*);
    }
    if (i < n) {
        const k = n - i;
        var df = [_]f32{0} ** 32;
        var a = [5][8]f32{ .{0} ** 8, .{0} ** 8, .{0} ** 8, .{0} ** 8, .{0} ** 8 };
        @memcpy(df[0 .. k * 4], dst_f[i * 4 .. n * 4]);
        @memcpy(a[0][0..k], sr[i..n]);
        @memcpy(a[1][0..k], sg[i..n]);
        @memcpy(a[2][0..k], sb[i..n]);
        @memcpy(a[3][0..k], sa[i..n]);
        @memcpy(a[4][0..k], cov[i..n]);
        premul8FOnly(m, &df, a[0], a[1], a[2], a[3], a[4]);
        @memcpy(dst_f[i * 4 .. n * 4], df[0 .. k * 4]);
    }
}

fn compositePremulFT(comptime m: Blend, dst_u8: []u8, dst_f: []f32, sr: []const f32, sg: []const f32, sb: []const f32, sa: []const f32, cov: []const f32) void {
    const n = cov.len;
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        premul8F(m, dst_u8[i * 4 ..][0..32], dst_f[i * 4 ..][0..32], sr[i..][0..8].*, sg[i..][0..8].*, sb[i..][0..8].*, sa[i..][0..8].*, cov[i..][0..8].*);
    }
    if (i < n) {
        const k = n - i;
        var d8 = [_]u8{0} ** 32;
        var df = [_]f32{0} ** 32;
        var a = [5][8]f32{ .{0} ** 8, .{0} ** 8, .{0} ** 8, .{0} ** 8, .{0} ** 8 };
        @memcpy(d8[0 .. k * 4], dst_u8[i * 4 .. n * 4]);
        @memcpy(df[0 .. k * 4], dst_f[i * 4 .. n * 4]);
        @memcpy(a[0][0..k], sr[i..n]);
        @memcpy(a[1][0..k], sg[i..n]);
        @memcpy(a[2][0..k], sb[i..n]);
        @memcpy(a[3][0..k], sa[i..n]);
        @memcpy(a[4][0..k], cov[i..n]);
        premul8F(m, &d8, &df, a[0], a[1], a[2], a[3], a[4]);
        @memcpy(dst_u8[i * 4 .. n * 4], d8[0 .. k * 4]);
        @memcpy(dst_f[i * 4 .. n * 4], df[0 .. k * 4]);
    }
}

inline fn premul8Core(comptime m: Blend, D: [4]V8, sr: V8, sg: V8, sb: V8, sa: V8, cv: V8) [4]V8 {
    const z: V8 = @splat(0);
    const one: V8 = @splat(1);
    const as = sa * cv;
    const ab = D[3];
    const S = [3]V8{ sr * cv, sg * cv, sb * cv };
    var co: [3]V8 = undefined;
    const kd = one - as;
    const ks = one - ab;
    switch (m) {
        .normal => {
            inline for (0..3) |c| co[c] = S[c] + D[c] * kd;
        },
        .multiply, .screen, .difference, .exclusion, .darken, .lighten => {
            inline for (0..3) |c| {
                const dc = @min(D[c], ab);
                const sab = S[c] * ab;
                const das = dc * as;
                const bp = switch (m) {
                    .multiply => S[c] * dc,
                    .screen => sab + das - S[c] * dc,
                    .difference => @abs(sab - das),
                    .exclusion => sab + das - @as(V8, @splat(2)) * S[c] * dc,
                    .darken => @min(sab, das),
                    .lighten => @max(sab, das),
                    else => unreachable,
                };
                co[c] = S[c] * ks + D[c] * kd + bp;
            }
        },
        else => {
            const ias = @select(f32, as > z, one / as, z);
            const iab = @select(f32, ab > z, one / ab, z);
            const cs = [3]V8{ S[0] * ias, S[1] * ias, S[2] * ias };
            const cb = [3]V8{ @min(one, D[0] * iab), @min(one, D[1] * iab), @min(one, D[2] * iab) };
            var bl: [3]V8 = undefined;
            switch (m) {
                .hue => bl = setLum8(setSat8(cs, @max(cb[0], @max(cb[1], cb[2])) - @min(cb[0], @min(cb[1], cb[2]))), lum8(cb[0], cb[1], cb[2])),
                .saturation => bl = setLum8(setSat8(cb, @max(cs[0], @max(cs[1], cs[2])) - @min(cs[0], @min(cs[1], cs[2]))), lum8(cb[0], cb[1], cb[2])),
                .color => bl = setLum8(cs, lum8(cb[0], cb[1], cb[2])),
                .luminosity => bl = setLum8(cb, lum8(cs[0], cs[1], cs[2])),
                else => inline for (0..3) |c| {
                    bl[c] = sepBlend8(m, cb[c], cs[c]);
                },
            }
            const w = as * ab;
            inline for (0..3) |c| co[c] = S[c] * ks + D[c] * kd + w * bl[c];
        },
    }
    const ao = as + ab - as * ab;
    const keep = !(as > z);
    return .{
        @select(f32, keep, D[0], co[0]),
        @select(f32, keep, D[1], co[1]),
        @select(f32, keep, D[2], co[2]),
        @select(f32, keep, D[3], ao),
    };
}

inline fn premul8FOnly(comptime m: Blend, df: *[32]f32, sr: V8, sg: V8, sb: V8, sa: V8, cv: V8) void {
    const z: V8 = @splat(0);
    const as = sa * cv;
    if (!@reduce(.Or, as > z)) return;
    const dv: @Vector(32, f32) = df.*;
    const k = @as(V8, @splat(1.0 / 255.0));
    const D = [4]V8{
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 0, 4, 8, 12, 16, 20, 24, 28 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 1, 5, 9, 13, 17, 21, 25, 29 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 2, 6, 10, 14, 18, 22, 26, 30 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 3, 7, 11, 15, 19, 23, 27, 31 }) * k,
    };
    const res = premul8Core(m, D, sr, sg, sb, sa, cv);
    const k255: V8 = @splat(255);
    var f255: [4]V8 = undefined;
    inline for (0..4) |c| {
        f255[c] = @max(z, @min(res[c] * k255, k255));
    }
    inline for (0..8) |lane| {
        df[lane * 4 + 0] = f255[0][lane];
        df[lane * 4 + 1] = f255[1][lane];
        df[lane * 4 + 2] = f255[2][lane];
        df[lane * 4 + 3] = f255[3][lane];
    }
}

inline fn premul8F(comptime m: Blend, d: *[32]u8, df: *[32]f32, sr: V8, sg: V8, sb: V8, sa: V8, cv: V8) void {
    const z: V8 = @splat(0);
    const as = sa * cv;
    if (!@reduce(.Or, as > z)) return;
    const dv: @Vector(32, f32) = df.*;
    const k = @as(V8, @splat(1.0 / 255.0));
    const D = [4]V8{
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 0, 4, 8, 12, 16, 20, 24, 28 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 1, 5, 9, 13, 17, 21, 25, 29 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 2, 6, 10, 14, 18, 22, 26, 30 }) * k,
        @shuffle(f32, dv, undefined, @Vector(8, i32){ 3, 7, 11, 15, 19, 23, 27, 31 }) * k,
    };
    const res = premul8Core(m, D, sr, sg, sb, sa, cv);
    const k255: V8 = @splat(255);
    const h: V8 = @splat(0.5);
    var o: [4]@Vector(8, u8) = undefined;
    var f255: [4]V8 = undefined;
    inline for (0..4) |c| {
        const clamped = @max(z, @min(res[c] * k255, k255));
        f255[c] = clamped;
        o[c] = @intFromFloat(@max(z, @min(clamped + h, k255)));
    }
    inline for (0..8) |lane| {
        df[lane * 4 + 0] = f255[0][lane];
        df[lane * 4 + 1] = f255[1][lane];
        df[lane * 4 + 2] = f255[2][lane];
        df[lane * 4 + 3] = f255[3][lane];
    }
    const lo = @shuffle(u8, o[0], o[1], @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    const hi = @shuffle(u8, o[2], o[3], @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    const out = @shuffle(u16, @as(@Vector(8, u16), @bitCast(lo)), @as(@Vector(8, u16), @bitCast(hi)), @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    d.* = @bitCast(out);
}

inline fn premul8(comptime m: Blend, d: *[32]u8, sr: V8, sg: V8, sb: V8, sa: V8, cv: V8) void {
    const z: V8 = @splat(0);
    const as = sa * cv;
    if (!@reduce(.Or, as > z)) return;
    const dv: @Vector(32, u8) = d.*;
    const k = @as(V8, @splat(1.0 / 255.0));
    const D = [4]V8{
        @as(V8, @floatFromInt(@shuffle(u8, dv, undefined, @Vector(8, i32){ 0, 4, 8, 12, 16, 20, 24, 28 }))) * k,
        @as(V8, @floatFromInt(@shuffle(u8, dv, undefined, @Vector(8, i32){ 1, 5, 9, 13, 17, 21, 25, 29 }))) * k,
        @as(V8, @floatFromInt(@shuffle(u8, dv, undefined, @Vector(8, i32){ 2, 6, 10, 14, 18, 22, 26, 30 }))) * k,
        @as(V8, @floatFromInt(@shuffle(u8, dv, undefined, @Vector(8, i32){ 3, 7, 11, 15, 19, 23, 27, 31 }))) * k,
    };
    const res = premul8Core(m, D, sr, sg, sb, sa, cv);
    const k255: V8 = @splat(255);
    const h: V8 = @splat(0.5);
    var o: [4]@Vector(8, u8) = undefined;
    inline for (0..4) |c| {
        const q = @max(z, @min(res[c] * k255 + h, k255));
        o[c] = @intFromFloat(q);
    }
    const lo = @shuffle(u8, o[0], o[1], @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    const hi = @shuffle(u8, o[2], o[3], @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    const out = @shuffle(u16, @as(@Vector(8, u16), @bitCast(lo)), @as(@Vector(8, u16), @bitCast(hi)), @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    d.* = @bitCast(out);
}

/// Fuente de color por píxel (sombreados, imágenes, patrones). `row` rellena `out` con el color
/// sin premultiplicar y su alfa, para los centros de píxel (x0+i+0.5, y+0.5). Debe ser pura.
pub const Shader = struct {
    ctx: *const anyopaque,
    rowFn: *const fn (ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void,
    pub inline fn row(s: Shader, y: i32, x0: i32, out: [][4]f32) void {
        s.rowFn(s.ctx, y, x0, out);
    }
};

pub const Paint = union(enum) {
    solid: [3]f32,
    shader: Shader,
};

/// Cobertura exacta de un rectángulo alineado con los ejes `cr` sobre un píxel `(x, y)`.
pub inline fn rectCovAt(cr: geom.Rect, center: bool, x: i32, y: i32) f32 {
    if (center) {
        const cx = @as(f64, @floatFromInt(x)) + 0.5;
        const cy = @as(f64, @floatFromInt(y)) + 0.5;
        return if (cx >= cr.x0 and cx < cr.x1 and cy >= cr.y0 and cy < cr.y1) 1.0 else 0.0;
    }
    const fx: f64 = @floatFromInt(x);
    const fy: f64 = @floatFromInt(y);
    const cx = std.math.clamp(@min(fx + 1.0, cr.x1) - @max(fx, cr.x0), 0.0, 1.0);
    const cy = std.math.clamp(@min(fy + 1.0, cr.y1) - @max(fy, cr.y0), 0.0, 1.0);
    return @floatCast(cx * cy);
}

/// Multiplica `alpha[0..n]` (fila `y`, columnas `x0..x0+n`) por la cobertura exacta de `cr`.
pub fn applyRectClip(cr: geom.Rect, center: bool, y: i32, x0: i32, alpha: []f32) void {
    const n: i32 = @intCast(alpha.len);
    const x1 = x0 + n;
    if (center) {
        const cy = @as(f64, @floatFromInt(y)) + 0.5;
        if (!(cy >= cr.y0 and cy < cr.y1)) {
            @memset(alpha, 0);
            return;
        }
        const lx: i32 = @intFromFloat(@ceil(cr.x0 - 0.5));
        const rx: i32 = @intFromFloat(@ceil(cr.x1 - 0.5));
        if (lx >= x1 or rx <= x0) {
            @memset(alpha, 0);
            return;
        }
        if (lx > x0) @memset(alpha[0..@intCast(lx - x0)], 0);
        if (rx < x1) @memset(alpha[@intCast(rx - x0)..], 0);
        return;
    }
    const fy: f64 = @floatFromInt(y);
    const cy_f = std.math.clamp(@min(fy + 1.0, cr.y1) - @max(fy, cr.y0), 0.0, 1.0);
    if (!(cy_f > 0.0)) {
        @memset(alpha, 0);
        return;
    }
    const cy: f32 = @floatCast(cy_f);
    if (cy < 1.0) {
        for (alpha) |*a| a.* *= cy;
    }
    const xa_f = @floor(cr.x0);
    const xb_f = @ceil(cr.x1);
    if (@as(f64, @floatFromInt(x0)) >= cr.x0 and @as(f64, @floatFromInt(x1)) <= cr.x1) return;
    if (!(xb_f > xa_f)) {
        @memset(alpha, 0);
        return;
    }
    const xa: i32 = if (xa_f <= @as(f64, @floatFromInt(x0))) x0 else if (xa_f >= @as(f64, @floatFromInt(x1))) x1 else @intFromFloat(xa_f);
    const xb: i32 = if (xb_f <= @as(f64, @floatFromInt(x0))) x0 else if (xb_f >= @as(f64, @floatFromInt(x1))) x1 else @intFromFloat(xb_f);
    if (xa > x0) @memset(alpha[0..@intCast(xa - x0)], 0);
    if (xb < x1) @memset(alpha[@intCast(xb - x0)..], 0);
    if (xa_f >= @as(f64, @floatFromInt(x0)) and xa_f < @as(f64, @floatFromInt(x1))) {
        const px: i32 = @intFromFloat(xa_f);
        const fx: f64 = @floatFromInt(px);
        const cx: f32 = @floatCast(std.math.clamp(@min(fx + 1.0, cr.x1) - @max(fx, cr.x0), 0.0, 1.0));
        alpha[@intCast(px - x0)] *= cx;
    }
    const rx_f = xb_f - 1.0;
    if (rx_f != xa_f and rx_f >= @as(f64, @floatFromInt(x0)) and rx_f < @as(f64, @floatFromInt(x1))) {
        const px: i32 = @intFromFloat(rx_f);
        const fx: f64 = @floatFromInt(px);
        const cx: f32 = @floatCast(std.math.clamp(@min(fx + 1.0, cr.x1) - @max(fx, cr.x0), 0.0, 1.0));
        alpha[@intCast(px - x0)] *= cx;
    }
}

/// Destino de cobertura del rasterizador: compone en el pixmap con recorte, máscara suave,
/// alfa constante y modo de fusión.
pub const FillSink = struct {
    dst: *Pixmap,
    paint: Paint,
    alpha: f32 = 1,
    clip: ?*const Mask = null,
    clip_rect: ?geom.Rect = null,
    clip_rect_center: bool = false,
    smask: ?*const Mask = null,
    blend: Blend = .normal,
    /// Color CMYK de origen para grupos aislados `/CS /DeviceCMYK` (cuando `dst.cmyk_data != null`).
    cmyk_src: ?[4]f32 = null,
    /// colores ya umbralizados de `paint.solid` por posición (y & 3, x & 3) en un lienzo de
    /// muestras (dither); si no está, se calculan en cada tramo
    dith: ?*const [4][4]u32 = null,

    /// Tabla de `dith` para el color liso `c`.
    pub fn ditherTable(c: [3]f32) [4][4]u32 {
        var tb: [4][4]u32 = undefined;
        for (0..4) |yy| {
            for (0..4) |xx| {
                const t = ditherT(@intCast(xx), @intCast(yy));
                const px = [4]u8{ @intFromFloat(@min(255, c[0] * 255 + t)), @intFromFloat(@min(255, c[1] * 255 + t)), @intFromFloat(@min(255, c[2] * 255 + t)), 255 };
                tb[yy][xx] = @bitCast(px);
            }
        }
        return tb;
    }

    /// Tramo de cobertura 1. Devuelve false si no hay camino rápido (usar span).
    pub fn canFull(self: *const FillSink) bool {
        return self.paint == .solid and self.alpha >= 1 and self.clip == null and self.smask == null and self.blend == .normal and self.dst.fdata == null and self.dst.cmyk_data == null and (self.clip_rect == null or !self.dst.dither);
    }
    pub fn spanFull(self: *const FillSink, y: i32, x0_in: i32, n_in: usize) bool {
        if (!self.canFull()) return false;
        if (y < self.dst.r.y0 or y >= self.dst.r.y1) return true;
        var xa = @max(x0_in, self.dst.r.x0);
        var xb = @min(x0_in + @as(i32, @intCast(n_in)), self.dst.r.x1);
        if (xb <= xa) return true;
        const c = self.paint.solid;
        if (self.clip_rect) |cr| {
            const fy: f64 = @floatFromInt(y);
            if (self.clip_rect_center) {
                const cy = fy + 0.5;
                if (!(cy >= cr.y0 and cy < cr.y1)) return true;
                const xaf: f64 = @floatFromInt(xa);
                const xbf: f64 = @floatFromInt(xb);
                const lx: i32 = @intFromFloat(std.math.clamp(@ceil(cr.x0 - 0.5), xaf, xbf));
                const rx: i32 = @intFromFloat(std.math.clamp(@ceil(cr.x1 - 0.5), xaf, xbf));
                xa = lx;
                xb = rx;
                if (xb <= xa) return true;
            } else {
                const cy_f = std.math.clamp(@min(fy + 1.0, cr.y1) - @max(fy, cr.y0), 0.0, 1.0);
                if (!(cy_f > 0.0)) return true;
                if (cy_f < 1.0) {
                    // Solo las 2 filas de borde vertical del recorte rectangular: delegar a span.
                    const ones = [_]f32{1.0} ** 512;
                    var cur = xa;
                    while (cur < xb) {
                        const m: usize = @min(ones.len, @as(usize, @intCast(xb - cur)));
                        self.span(y, cur, ones[0..m]);
                        cur += @intCast(m);
                    }
                    return true;
                }
                const xaf: f64 = @floatFromInt(xa);
                const xbf: f64 = @floatFromInt(xb);
                if (!(cr.x1 > xaf and cr.x0 < xbf)) return true;
                const ix0: i32 = @intFromFloat(std.math.clamp(@ceil(cr.x0), xaf, xbf));
                const ix1: i32 = @intFromFloat(std.math.clamp(@floor(cr.x1), xaf, xbf));
                const row_all = self.dst.row(y);
                // Borde izquierdo parcial (máximo 1 píxel)
                const lx_f = @floor(cr.x0);
                var painted_l: ?i32 = null;
                if (lx_f >= xaf and lx_f < xbf) {
                    const px_l: i32 = @intFromFloat(lx_f);
                    if (px_l < ix0) {
                        var a1 = [1]f32{rectCovAt(cr, false, px_l, y)};
                        if (a1[0] > 0) {
                            const off_l: usize = @intCast((px_l - self.dst.r.x0) * 4);
                            compositeSolid(row_all[off_l .. off_l + 4], c, &a1, .normal);
                        }
                        painted_l = px_l;
                    }
                }
                // Borde derecho parcial (máximo 1 píxel)
                const rx_f = @floor(cr.x1);
                if (rx_f >= xaf and rx_f < xbf) {
                    const px_r: i32 = @intFromFloat(rx_f);
                    if (px_r >= ix1 and (painted_l == null or painted_l.? != px_r)) {
                        var a1 = [1]f32{rectCovAt(cr, false, px_r, y)};
                        if (a1[0] > 0) {
                            const off_r: usize = @intCast((px_r - self.dst.r.x0) * 4);
                            compositeSolid(row_all[off_r .. off_r + 4], c, &a1, .normal);
                        }
                    }
                }
                if (ix1 <= ix0) return true;
                xa = ix0;
                xb = ix1;
            }
        }
        const off: usize = @intCast((xa - self.dst.r.x0) * 4);
        const n: usize = @intCast(xb - xa);
        const bytes = self.dst.row(y)[off .. off + n * 4];
        const words: []align(1) u32 = std.mem.bytesAsSlice(u32, bytes);
        if (self.dst.dither) {
            // cuatro valores que se repiten a lo largo de la fila
            var vs: [4]u32 = undefined;
            if (self.dith) |tb| {
                const tr = &tb[@as(usize, @intCast(y & 3))];
                for (0..4) |q| vs[q] = tr[@as(usize, @intCast((xa + @as(i32, @intCast(q))) & 3))];
            } else for (0..4) |q| {
                const t = ditherT(xa + @as(i32, @intCast(q)), y);
                const px = [4]u8{ @intFromFloat(@min(255, c[0] * 255 + t)), @intFromFloat(@min(255, c[1] * 255 + t)), @intFromFloat(@min(255, c[2] * 255 + t)), 255 };
                vs[q] = @bitCast(px);
            }
            const pat: [4]u32 = vs;
            var i: usize = 0;
            while (i + 4 <= words.len) : (i += 4) words[i..][0..4].* = pat;
            while (i < words.len) : (i += 1) words[i] = vs[i & 3];
            return true;
        }
        const px = [4]u8{ @intFromFloat(c[0] * 255 + 0.5), @intFromFloat(c[1] * 255 + 0.5), @intFromFloat(c[2] * 255 + 0.5), 255 };
        const v: u32 = @bitCast(px);
        @memset(words, v);
        return true;
    }

    pub fn span(self: *const FillSink, y: i32, x0_in: i32, cov_in: []const f32) void {
        if (y < self.dst.r.y0 or y >= self.dst.r.y1) return;
        var x0 = x0_in;
        var cov = cov_in;
        if (x0 < self.dst.r.x0) {
            const d: usize = @intCast(self.dst.r.x0 - x0);
            if (d >= cov.len) return;
            cov = cov[d..];
            x0 = self.dst.r.x0;
        }
        const maxw: usize = @intCast(self.dst.r.x1 - x0);
        if (cov.len > maxw) cov = cov[0..maxw];
        if (cov.len == 0) return;
        var i: usize = 0;
        while (i < cov.len) {
            const n: usize = @min(512, cov.len - i);
            var a: [512]f32 = undefined;
            const xs = x0 + @as(i32, @intCast(i));
            for (0..n) |k| a[k] = cov[i + k] * self.alpha;
            if (self.clip) |m| m.apply(y, xs, a[0..n]);
            if (self.clip_rect) |cr| applyRectClip(cr, self.clip_rect_center, y, xs, a[0..n]);
            if (self.smask) |m| m.apply(y, xs, a[0..n]);
            const off: usize = @intCast((xs - self.dst.r.x0) * 4);
            const drow = self.dst.row(y)[off .. off + n * 4];
            if (self.dst.cmyk_data) |cd| {
                const coff = (@as(usize, @intCast(y - self.dst.r.y0)) * self.dst.r.w() + @as(usize, @intCast(xs - self.dst.r.x0))) * 5;
                const crow = cd[coff .. coff + n * 5];
                switch (self.paint) {
                    .solid => |c| {
                        const cs_cmyk = self.cmyk_src orelse [4]f32{ 1.0 - c[0], 1.0 - c[1], 1.0 - c[2], 0.0 };
                        compositeSolidCmyk(crow, cs_cmyk, a[0..n], self.blend);
                    },
                    .shader => |sh| {
                        var cbuf: [512][4]f32 = undefined;
                        sh.row(y, xs, cbuf[0..n]);
                        for (0..n) |k| {
                            const ak = cbuf[k][3] * a[k];
                            if (!(ak > 0)) continue;
                            const sc = [4]f32{ 1.0 - cbuf[k][0], 1.0 - cbuf[k][1], 1.0 - cbuf[k][2], 0.0 };
                            compositeSolidCmyk(crow[k * 5 ..][0..5], sc, &.{ak}, self.blend);
                        }
                    },
                }
                i += n;
                continue;
            }
            const foff = @as(usize, @intCast(y - self.dst.r.y0)) * self.dst.r.w() * 4 + off;
            const frow: ?[]f32 = if (self.dst.fdata) |fd| fd[foff .. foff + n * 4] else null;
            switch (self.paint) {
                .solid => |c| {
                    if (frow) |fr| {
                        if (self.blend == .normal) {
                            if (self.dst.dither) {
                                compositeSolidDither(drow, c, a[0..n], xs, y);
                            } else compositeSolid(drow, c, a[0..n], .normal);
                            for (0..n) |k| fOver(fr[k * 4 ..][0..4], .{ c[0], c[1], c[2], a[k] });
                        } else {
                            var sr: [512]f32 = undefined;
                            var sg: [512]f32 = undefined;
                            var sb: [512]f32 = undefined;
                            var sa: [512]f32 = undefined;
                            @memset(sr[0..n], c[0]);
                            @memset(sg[0..n], c[1]);
                            @memset(sb[0..n], c[2]);
                            @memset(sa[0..n], 1.0);
                            compositePremulF(drow, fr, sr[0..n], sg[0..n], sb[0..n], sa[0..n], a[0..n], self.blend);
                        }
                    } else if (self.dst.dither and self.blend == .normal) {
                        compositeSolidDither(drow, c, a[0..n], xs, y);
                    } else compositeSolid(drow, c, a[0..n], self.blend);
                },
                .shader => |sh| {
                    var cbuf: [512][4]f32 = undefined;
                    sh.row(y, xs, cbuf[0..n]);
                    for (0..n) |k| cbuf[k][3] *= a[k];
                    if (frow) |fr| {
                        if (self.blend == .normal) {
                            compositeRow(drow, cbuf[0..n], .normal);
                            for (0..n) |k| fOver(fr[k * 4 ..][0..4], cbuf[k]);
                        } else {
                            var sr: [512]f32 = undefined;
                            var sg: [512]f32 = undefined;
                            var sb: [512]f32 = undefined;
                            var sa: [512]f32 = undefined;
                            var cv: [512]f32 = undefined;
                            for (0..n) |k| {
                                const ak = cbuf[k][3];
                                sr[k] = cbuf[k][0] * ak;
                                sg[k] = cbuf[k][1] * ak;
                                sb[k] = cbuf[k][2] * ak;
                                sa[k] = ak;
                                cv[k] = 1.0;
                            }
                            compositePremulF(drow, fr, sr[0..n], sg[0..n], sb[0..n], sa[0..n], cv[0..n], self.blend);
                        }
                    } else compositeRow(drow, cbuf[0..n], self.blend);
                },
            }
            i += n;
        }
    }
};

/// Destino de cobertura sobre una banda en coma flotante (RGBA premultiplicado, escala 0..255):
/// varias capas lisas seguidas se componen sin redondear entre ellas, y se redondea una sola
/// vez al volcar la banda al lienzo. Solo color liso, modo Normal, sin recorte ni máscara.
pub const FloatSink = struct {
    r: IRect,
    data: []f32,
    rgb: [3]f32, // ya multiplicado por 255
    alpha: f32,

    pub fn canFull(_: *const FloatSink) bool {
        return true;
    }
    inline fn blendRun(self: *const FloatSink, y: i32, x0_in: i32, n_in: usize, cov: ?[]const f32) void {
        if (y < self.r.y0 or y >= self.r.y1) return;
        const xa = @max(x0_in, self.r.x0);
        const xb = @min(x0_in + @as(i32, @intCast(n_in)), self.r.x1);
        if (xb <= xa) return;
        const w = self.r.w();
        const base = (@as(usize, @intCast(y - self.r.y0)) * w + @as(usize, @intCast(xa - self.r.x0))) * 4;
        const skip: usize = @intCast(xa - x0_in);
        const n: usize = @intCast(xb - xa);
        const src = @Vector(4, f32){ self.rgb[0], self.rgb[1], self.rgb[2], 255 };
        if (cov == null) {
            // tramo lleno: la misma cuenta para todos, de cuatro en cuatro píxeles
            const a = self.alpha;
            if (!(a > 0)) return;
            const s4 = src * @as(@Vector(4, f32), @splat(a));
            const s16: @Vector(16, f32) = std.simd.join(std.simd.join(s4, s4), std.simd.join(s4, s4));
            const k16: @Vector(16, f32) = @splat(1 - a);
            const d = self.data[base..][0 .. n * 4];
            var i: usize = 0;
            while (i + 16 <= d.len) : (i += 16) {
                const p: *[16]f32 = d[i..][0..16];
                const dv: @Vector(16, f32) = p.*;
                p.* = dv * k16 + s16;
            }
            while (i < d.len) : (i += 4) {
                const p: *[4]f32 = d[i..][0..4];
                const dv: @Vector(4, f32) = p.*;
                p.* = dv * @as(@Vector(4, f32), @splat(1 - a)) + s4;
            }
            return;
        }
        for (0..n) |i| {
            const a = if (cov) |cv| cv[skip + i] * self.alpha else self.alpha;
            if (!(a > 0)) continue;
            const d: *[4]f32 = @ptrCast(self.data[base + i * 4 ..][0..4]);
            const dv: @Vector(4, f32) = d.*;
            d.* = dv * @as(@Vector(4, f32), @splat(1 - a)) + src * @as(@Vector(4, f32), @splat(a));
        }
    }
    pub fn spanFull(self: *const FloatSink, y: i32, x0: i32, n: usize) bool {
        self.blendRun(y, x0, n, null);
        return true;
    }
    pub fn span(self: *const FloatSink, y: i32, x0: i32, cov: []const f32) void {
        self.blendRun(y, x0, cov.len, cov);
    }
};

pub const BAYER4 = [4][4]u8{ .{ 0, 8, 2, 10 }, .{ 12, 4, 14, 6 }, .{ 3, 11, 1, 9 }, .{ 15, 7, 13, 5 } };

/// Umbral de cuantización de la muestra (x, y) de un lienzo con `dither` (en 0..1).
inline fn ditherT(x: i32, y: i32) f32 {
    return (@as(f32, @floatFromInt(BAYER4[@as(usize, @intCast(y & 3))][@as(usize, @intCast(x & 3))])) + 0.5) * (1.0 / 16.0);
}

/// compositeSolid (Normal) con el umbral ordenado de las muestras en lugar de redondear.
fn compositeSolidDither(dst: []u8, rgb: [3]f32, alpha: []const f32, x0: i32, y: i32) void {
    const r = rgb[0] * 255;
    const g = rgb[1] * 255;
    const b = rgb[2] * 255;
    for (alpha, 0..) |a, i| {
        if (!(a > 0)) continue;
        const t = ditherT(x0 + @as(i32, @intCast(i)), y);
        const d = dst[i * 4 ..][0..4];
        if (a >= 1) {
            d.* = .{ @intFromFloat(@min(255, r + t)), @intFromFloat(@min(255, g + t)), @intFromFloat(@min(255, b + t)), 255 };
            continue;
        }
        const k = 1 - a;
        d[0] = @intFromFloat(@min(255, r * a + @as(f32, @floatFromInt(d[0])) * k + t));
        d[1] = @intFromFloat(@min(255, g * a + @as(f32, @floatFromInt(d[1])) * k + t));
        d[2] = @intFromFloat(@min(255, b * a + @as(f32, @floatFromInt(d[2])) * k + t));
        d[3] = @intFromFloat(@min(255, a * 255 + @as(f32, @floatFromInt(d[3])) * k + t));
    }
}

/// Composición Normal en la copia en coma flotante (color sin premultiplicar y alfa).
inline fn fOver(d: *[4]f32, s: [4]f32) void {
    const as = s[3];
    if (!(as > 0)) return;
    const k = 1 - as;
    inline for (0..3) |c| d[c] = s[c] * as * 255 + d[c] * k;
    d[3] = as * 255 + d[3] * k;
}

/// Destino de cobertura que escribe en una máscara (para recortes): mask = mask_prev * cov.
pub const MaskSink = struct {
    m: *Mask,
    pub fn span(self: *const MaskSink, y: i32, x0: i32, cov: []const f32) void {
        const m = self.m;
        if (y < m.r.y0 or y >= m.r.y1) return;
        const w = m.r.w();
        const rowd = m.data[@as(usize, @intCast(y - m.r.y0)) * w ..][0..w];
        for (cov, 0..) |c, i| {
            const x = x0 + @as(i32, @intCast(i));
            if (x < m.r.x0 or x >= m.r.x1) continue;
            rowd[@intCast(x - m.r.x0)] = @intFromFloat(std.math.clamp(c * 255 + 0.5, 0, 255));
        }
    }
};

test "Pixmap.fill admite búfer vacío y desalineado" {
    var empty = Pixmap{ .r = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, .data = &.{} };
    empty.fill(.{ 1, 2, 3, 255 });
    var raw: [17]u8 = [_]u8{0} ** 17;
    var unaligned = Pixmap{ .r = .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2 }, .data = raw[1..17] };
    unaligned.fill(.{ 10, 20, 30, 255 });
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, unaligned.data[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, unaligned.data[12..16]);
}

test "FillSink.spanFull con clip_rect coincide byte a byte con span" {
    const gpa = std.testing.allocator;
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 24, .y1 = 12 };
    const cases = [_]struct { cr: geom.Rect, center: bool }{
        .{ .cr = .{ .x0 = 2.3, .y0 = 1.4, .x1 = 19.7, .y1 = 9.6 }, .center = false },
        .{ .cr = .{ .x0 = 5.2, .y0 = 3.1, .x1 = 5.8, .y1 = 3.9 }, .center = false },
        .{ .cr = .{ .x0 = -1e12, .y0 = -1e12, .x1 = 1e12, .y1 = 1e12 }, .center = false },
        .{ .cr = .{ .x0 = 2.3, .y0 = 1.4, .x1 = 19.7, .y1 = 9.6 }, .center = true },
    };
    const ones = [_]f32{1.0} ** 24;
    for (cases) |cs| {
        var pa = try Pixmap.init(gpa, rect);
        defer pa.deinit(gpa);
        var pb = try Pixmap.init(gpa, rect);
        defer pb.deinit(gpa);
        pa.fill(.{ 200, 150, 100, 255 });
        pb.fill(.{ 200, 150, 100, 255 });
        const sa = FillSink{ .dst = &pa, .paint = .{ .solid = .{ 0.2, 0.5, 0.8 } }, .alpha = 1.0, .clip_rect = cs.cr, .clip_rect_center = cs.center };
        const sb = FillSink{ .dst = &pb, .paint = .{ .solid = .{ 0.2, 0.5, 0.8 } }, .alpha = 1.0, .clip_rect = cs.cr, .clip_rect_center = cs.center };
        try std.testing.expect(sa.canFull());
        for (0..12) |yi| {
            const y: i32 = @intCast(yi);
            try std.testing.expect(sa.spanFull(y, 0, 24));
            sb.span(y, 0, &ones);
        }
        try std.testing.expectEqualSlices(u8, pb.data, pa.data);
    }
}

test "Mask.init rellena data con outside cuando outside != 0" {
    const gpa = std.testing.allocator;
    const m = try Mask.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 8 }, 192);
    defer m.deinit(gpa);
    for (m.data) |v| try std.testing.expectEqual(@as(u8, 192), v);
    try std.testing.expectEqual(@as(u8, 192), m.at(3, 3));
    try std.testing.expectEqual(@as(u8, 192), m.at(-1, -1));
}

test "Mask.init no fuga memoria si falla la reserva del búfer de datos" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, Mask.init(fa.allocator(), .{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 8 }, 0));
}
