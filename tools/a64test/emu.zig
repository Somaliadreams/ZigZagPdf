//! Emulador del subconjunto de AArch64 que genera jit_a64.zig, y desensamblador a la sintaxis
//! de LLVM (para contrastar la codificación con `zig cc` en run_host.sh).
//!
//! Sirve para probar la generación de código en una máquina sin ARM. La semántica de coma
//! flotante es la de AArch64 con FPCR = 0 (sin FZ ni DN): NaN por defecto 0x7FF8..., propagación
//! del primer NaN señalizante y luego del primero silencioso, FMAXNM con NaN silencioso da el
//! número, -0 < +0 en FMAXNM. La referencia (x86) usa otro NaN por defecto: con el emulador
//! los NaN se comparan como "ambos NaN". La verdad bit a bit la da QEMU (bare.zig).
const std = @import("std");

pub const Cpu = struct {
    x: [32]u64 = [_]u64{0} ** 32, // x31 hace de sp
    v: [32][2]u64 = [_][2]u64{.{ 0, 0 }} ** 32,
    z: bool = false,
    executed: u64 = 0,
};

const QNAN_BIT: u64 = 1 << 51;
const DNAN: u64 = 0x7FF8000000000000;

fn isNan(x: u64) bool {
    return (x & 0x7FF0000000000000) == 0x7FF0000000000000 and (x & 0xFFFFFFFFFFFFF) != 0;
}
fn isSNan(x: u64) bool {
    return isNan(x) and (x & QNAN_BIT) == 0;
}
fn f(x: u64) f64 {
    return @bitCast(x);
}
fn u(x: f64) u64 {
    return @bitCast(x);
}
fn nan2(a: u64, b: u64) ?u64 {
    if (isSNan(a)) return a | QNAN_BIT;
    if (isSNan(b)) return b | QNAN_BIT;
    if (isNan(a)) return a;
    if (isNan(b)) return b;
    return null;
}
fn arith(comptime op: u8, a: u64, b: u64) u64 {
    if (nan2(a, b)) |n| return n;
    const r: f64 = switch (op) {
        '+' => f(a) + f(b),
        '-' => f(a) - f(b),
        '*' => f(a) * f(b),
        '/' => f(a) / f(b),
        else => unreachable,
    };
    return if (isNan(u(r))) DNAN else u(r);
}
fn maxnm(a: u64, b: u64) u64 {
    const qa = isNan(a) and !isSNan(a);
    const qb = isNan(b) and !isSNan(b);
    if (qa and !isNan(b)) return b;
    if (qb and !isNan(a)) return a;
    if (nan2(a, b)) |n| return n;
    if (f(a) == 0 and f(b) == 0) return a & b; // +0 si alguno es +0
    return if (f(a) > f(b)) a else b;
}
fn sqrt1(a: u64) u64 {
    if (isNan(a)) return a | QNAN_BIT;
    if (f(a) < 0) return DNAN;
    return u(@sqrt(f(a)));
}
fn rint(comptime m: u8, a: u64) u64 {
    if (isNan(a)) return a | QNAN_BIT;
    return u(switch (m) {
        'm' => @floor(f(a)),
        'p' => @ceil(f(a)),
        'z' => @trunc(f(a)),
        else => unreachable,
    });
}
fn mask(b: bool) u64 {
    return if (b) std.math.maxInt(u64) else 0;
}
fn cmp(comptime c: u8, a: u64, b: u64) u64 {
    if (isNan(a) or isNan(b)) return 0;
    return mask(switch (c) {
        '=' => f(a) == f(b),
        'g' => f(a) >= f(b),
        '>' => f(a) > f(b),
        else => unreachable,
    });
}

pub const EmuError = error{ BadInstruction, Runaway };

fn ld(addr: u64) [2]u64 {
    const p: *align(1) const [2]u64 = @ptrFromInt(addr);
    return p.*;
}
fn st(addr: u64, x: [2]u64) void {
    const p: *align(1) [2]u64 = @ptrFromInt(addr);
    p.* = x;
}
fn ldd(addr: u64) u64 {
    const p: *align(1) const u64 = @ptrFromInt(addr);
    return p.*;
}
fn std_(addr: u64, x: u64) void {
    const p: *align(1) u64 = @ptrFromInt(addr);
    p.* = x;
}

/// Ejecuta hasta RET. x0..x2 y sp ya puestos.
pub fn run(c: *Cpu, code: []const u32, limit: u64) EmuError!void {
    var pc: usize = 0;
    while (true) {
        if (pc >= code.len) return error.BadInstruction;
        const w = code[pc];
        c.executed += 1;
        if (c.executed > limit) return error.Runaway;
        pc += 1;
        const rd: u5 = @truncate(w);
        const rn: u5 = @truncate(w >> 5);
        const rm: u5 = @truncate(w >> 16);
        const rt2: u5 = @truncate(w >> 10);
        if (w == 0xD65F03C0) return; // ret
        // .8H enteras (recursiones modulares)
        switch (w & 0xFFE0FC00) {
            0x4E608400, 0x4E609C00, 0x4E609400, 0x6E609400, 0x6E60B400, 0x4E60B400, 0x4E602400 => {
                const op = w & 0xFFE0FC00;
                inline for (0..2) |q| {
                    const a8: [8]i16 = @bitCast(c.v[rn]);
                    const b8: [8]i16 = @bitCast(c.v[rm]);
                    var d8: [8]i16 = @bitCast(c.v[rd]);
                    _ = q;
                    for (0..8) |l| {
                        d8[l] = switch (op) {
                            0x4E608400 => a8[l] +% b8[l], // add.8h
                            0x4E609C00 => a8[l] *% b8[l], // mul.8h
                            0x4E609400 => d8[l] +% (a8[l] *% b8[l]), // mla.8h
                            0x6E609400 => d8[l] -% (a8[l] *% b8[l]), // mls.8h
                            0x4E602400 => @intCast((@as(i32, a8[l]) - b8[l]) >> 1), // shsub.8h
                            0x4E60B400 => @intCast(std.math.clamp((2 * @as(i64, a8[l]) * b8[l]) >> 16, -32768, 32767)), // sqdmulh.8h
                            0x6E60B400 => blk: { // sqrdmulh.8h
                                const p: i32 = 2 * @as(i32, a8[l]) * @as(i32, b8[l]) + 0x8000;
                                break :blk @intCast(std.math.clamp(p >> 16, -32768, 32767));
                            },
                            else => unreachable,
                        };
                    }
                    c.v[rd] = @bitCast(d8);
                    break;
                }
                continue;
            },
            else => {},
        }
        // shl.8h / srshr.8h (immh = 001x -> 16..31)
        if ((w & 0xFFF0FC00) == 0x4F105400 or (w & 0xFFF0FC00) == 0x4F102400) {
            const immhb: u5 = @truncate(w >> 16);
            const a8: [8]i16 = @bitCast(c.v[rn]);
            var d8: [8]i16 = undefined;
            if ((w & 0xFFF0FC00) == 0x4F105400) {
                const sh: u4 = @truncate(immhb - 16);
                for (0..8) |l| d8[l] = a8[l] << sh;
            } else {
                const sh: u5 = @intCast(32 - @as(u6, immhb));
                const bias: i32 = @as(i32, 1) << (sh - 1);
                for (0..8) |l| d8[l] = @intCast((@as(i32, a8[l]) + bias) >> sh);
            }
            c.v[rd] = @bitCast(d8);
            continue;
        }
        // dup vd.8h, vn.h[idx]
        if ((w & 0xFFE3FC00) == 0x4E020400) {
            const idx: usize = (w >> 18) & 7;
            const a8: [8]i16 = @bitCast(c.v[rn]);
            const d8: [8]i16 = @splat(a8[idx]);
            c.v[rd] = @bitCast(d8);
            continue;
        }
        // ldr qt, [xn], #16
        if ((w & 0xFFFFFC00) == 0x3CC10400) {
            c.v[rd] = ld(c.x[rn]);
            c.x[rn] +%= 16;
            continue;
        }
        // lsr xd, xn, #3 (UBFM) / and xd, xn, #7 / cbz / b
        if ((w & 0xFFFFFC00) == 0xD342FC00) {
            c.x[rd] = c.x[rn] >> 2;
            continue;
        }
        if ((w & 0xFFFFFC00) == 0xD343FC00) {
            c.x[rd] = c.x[rn] >> 3;
            continue;
        }
        if ((w & 0xFFFFFC00) == 0x92400800) {
            c.x[rd] = c.x[rn] & 7;
            continue;
        }
        if ((w & 0xFF000000) == 0xB4000000) {
            const off: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            if (c.x[rd] == 0) pc = @intCast(@as(i64, @intCast(pc - 1)) + off);
            continue;
        }
        if ((w & 0xFC000000) == 0x14000000) {
            const off: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
            pc = @intCast(@as(i64, @intCast(pc - 1)) + off);
            continue;
        }
        switch (w & 0xFFE0FC00) {
            0x4E60D400, 0x4EE0D400, 0x6E60DC00, 0x6E60FC00, 0x4E60C400, 0x4E60E400, 0x6E60E400, 0x6EE0E400, 0x6EE08C00, 0x4E201C00, 0x4E601C00, 0x4EA01C00, 0x6E601C00, 0x6EA01C00, 0x6EE01C00 => {
                const a = c.v[rn];
                const b = c.v[rm];
                const d = c.v[rd];
                var r: [2]u64 = undefined;
                for (0..2) |l| r[l] = switch (w & 0xFFE0FC00) {
                    0x4E60D400 => arith('+', a[l], b[l]),
                    0x4EE0D400 => arith('-', a[l], b[l]),
                    0x6E60DC00 => arith('*', a[l], b[l]),
                    0x6E60FC00 => arith('/', a[l], b[l]),
                    0x4E60C400 => maxnm(a[l], b[l]),
                    0x4E60E400 => cmp('=', a[l], b[l]),
                    0x6E60E400 => cmp('g', a[l], b[l]),
                    0x6EE0E400 => cmp('>', a[l], b[l]),
                    0x6EE08C00 => mask(a[l] == b[l]),
                    0x4E201C00 => a[l] & b[l],
                    0x4E601C00 => a[l] & ~b[l],
                    0x4EA01C00 => a[l] | b[l],
                    0x6E601C00 => (d[l] & a[l]) | (~d[l] & b[l]), // bsl
                    0x6EA01C00 => (a[l] & b[l]) | (d[l] & ~b[l]), // bit
                    0x6EE01C00 => (d[l] & b[l]) | (a[l] & ~b[l]), // bif
                    else => unreachable,
                };
                c.v[rd] = r;
                continue;
            },
            else => {},
        }
        switch (w & 0xFFFFFC00) {
            0x4EE0F800, 0x6EE0F800, 0x6EE1F800, 0x4E619800, 0x4EE18800, 0x4EE19800, 0x4EE0D800 => {
                const a = c.v[rn];
                var r: [2]u64 = undefined;
                for (0..2) |l| r[l] = switch (w & 0xFFFFFC00) {
                    0x4EE0F800 => a[l] & ~(@as(u64, 1) << 63),
                    0x6EE0F800 => a[l] ^ (@as(u64, 1) << 63),
                    0x6EE1F800 => sqrt1(a[l]),
                    0x4E619800 => rint('m', a[l]),
                    0x4EE18800 => rint('p', a[l]),
                    0x4EE19800 => rint('z', a[l]),
                    0x4EE0D800 => cmp('=', a[l], 0),
                    else => unreachable,
                };
                c.v[rd] = r;
                continue;
            },
            else => {},
        }
        switch (w & 0xFFFFFFE0) {
            0x6F00E400 => c.v[rd] = .{ 0, 0 },
            0x6F07E7E0 => c.v[rd] = .{ std.math.maxInt(u64), std.math.maxInt(u64) },
            0x6F03F600 => c.v[rd] = .{ u(1.0), u(1.0) },
            0x6F03F400 => c.v[rd] = .{ u(0.5), u(0.5) },
            else => {},
        }
        switch (w & 0xFFFFFFE0) {
            0x6F00E400, 0x6F07E7E0, 0x6F03F600, 0x6F03F400 => continue,
            else => {},
        }
        const imm12: u64 = (w >> 10) & 0xFFF;
        const imm7: i64 = @as(i7, @bitCast(@as(u7, @truncate(w >> 15))));
        switch (w & 0xFFC00000) {
            0x3DC00000 => {
                c.v[rd] = ld(c.x[rn] + imm12 * 16);
                continue;
            },
            0x3D800000 => {
                st(c.x[rn] + imm12 * 16, c.v[rd]);
                continue;
            },
            0xAD400000, 0xAD000000 => {
                const addr: u64 = @bitCast(@as(i64, @bitCast(c.x[rn])) + imm7 * 16);
                if (w & 0xFFC00000 == 0xAD400000) {
                    c.v[rd] = ld(addr);
                    c.v[rt2] = ld(addr + 16);
                } else {
                    st(addr, c.v[rd]);
                    st(addr + 16, c.v[rt2]);
                }
                continue;
            },
            0x6D400000, 0x6D000000 => {
                const addr: u64 = @bitCast(@as(i64, @bitCast(c.x[rn])) + imm7 * 8);
                if (w & 0xFFC00000 == 0x6D400000) {
                    c.v[rd] = .{ ldd(addr), 0 }; // ldr d pone a cero la mitad alta
                    c.v[rt2] = .{ ldd(addr + 8), 0 };
                } else {
                    std_(addr, c.v[rd][0]);
                    std_(addr + 8, c.v[rt2][0]);
                }
                continue;
            },
            else => {},
        }
        switch (w & 0xFF800000) {
            0xF1000000 => { // subs xd, xn, #imm (sin desplazar)
                const r = c.x[rn] -% imm12;
                c.x[rd] = r;
                c.z = r == 0;
                continue;
            },
            0xD1000000 => { // sub (sp)
                c.x[rd] = c.x[rn] -% imm12;
                continue;
            },
            0x91000000 => {
                c.x[rd] = c.x[rn] +% imm12;
                continue;
            },
            0xD2800000 => { // movz
                const hw: u6 = @intCast((w >> 21) & 3);
                c.x[rd] = @as(u64, (w >> 5) & 0xFFFF) << (hw * 16);
                continue;
            },
            0xF2800000 => { // movk
                const hw: u6 = @intCast((w >> 21) & 3);
                const sh = hw * 16;
                c.x[rd] = (c.x[rd] & ~(@as(u64, 0xFFFF) << sh)) | (@as(u64, (w >> 5) & 0xFFFF) << sh);
                continue;
            },
            else => {},
        }
        switch (w & 0xFFE0FC00) {
            0x8B000000 => { // add xd, xn, xm
                c.x[rd] = c.x[rn] +% c.x[rm];
                continue;
            },
            0xAA000000 => { // orr xd, xn|xzr, xm
                c.x[rd] = (if (rn == 31) 0 else c.x[rn]) | c.x[rm];
                continue;
            },
            else => {},
        }
        if ((w & 0xFF000010) == 0x54000000) {
            const cond = w & 0xF;
            const off: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            const take = switch (cond) {
                0 => c.z,
                1 => !c.z,
                else => return error.BadInstruction,
            };
            if (take) pc = @intCast(@as(i64, @intCast(pc - 1)) + off);
            continue;
        }
        return error.BadInstruction;
    }
}

// ------------------------------------------------------------------ desensamblador

fn vreg(buf: []u8, r: u5, comptime arr: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "v{d}." ++ arr, .{r}) catch unreachable;
}

/// Una línea en sintaxis de LLVM. `pc` y `label` para los saltos (etiquetas L<prefijo>_<pc>).
pub fn dis(w: u32, pc: usize, prefix: []const u8, out: []u8) []const u8 {
    const rd: u5 = @truncate(w);
    const rn: u5 = @truncate(w >> 5);
    const rm: u5 = @truncate(w >> 16);
    const rt2: u5 = @truncate(w >> 10);
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    if (w == 0xD65F03C0) return "ret";
    const i3n: ?[]const u8 = switch (w & 0xFFE0FC00) {
        0x4E608400 => "add",
        0x4E609C00 => "mul",
        0x4E609400 => "mla",
        0x6E609400 => "mls",
        0x6E60B400 => "sqrdmulh",
        0x4E60B400 => "sqdmulh",
        0x4E602400 => "shsub",
        else => null,
    };
    if (i3n) |n| return std.fmt.bufPrint(out, "{s} {s}, {s}, {s}", .{ n, vreg(&b1, rd, "8h"), vreg(&b2, rn, "8h"), vreg(&b3, rm, "8h") }) catch unreachable;
    if ((w & 0xFFF0FC00) == 0x4F105400) {
        const sh = ((w >> 16) & 0x1F) - 16;
        return std.fmt.bufPrint(out, "shl {s}, {s}, #{d}", .{ vreg(&b1, rd, "8h"), vreg(&b2, rn, "8h"), sh }) catch unreachable;
    }
    if ((w & 0xFFF0FC00) == 0x4F102400) {
        const sh = 32 - ((w >> 16) & 0x1F);
        return std.fmt.bufPrint(out, "srshr {s}, {s}, #{d}", .{ vreg(&b1, rd, "8h"), vreg(&b2, rn, "8h"), sh }) catch unreachable;
    }
    if ((w & 0xFFE3FC00) == 0x4E020400) {
        const idx = (w >> 18) & 7;
        return std.fmt.bufPrint(out, "dup {s}, v{d}.h[{d}]", .{ vreg(&b1, rd, "8h"), rn, idx }) catch unreachable;
    }
    if ((w & 0xFFFFFC00) == 0x3CC10400) return std.fmt.bufPrint(out, "ldr q{d}, [x{d}], #16", .{ rd, rn }) catch unreachable;
    if ((w & 0xFFFFFC00) == 0xD342FC00) return std.fmt.bufPrint(out, "lsr x{d}, x{d}, #2", .{ rd, rn }) catch unreachable;
    if ((w & 0xFFFFFC00) == 0xD343FC00) return std.fmt.bufPrint(out, "lsr x{d}, x{d}, #3", .{ rd, rn }) catch unreachable;
    if ((w & 0xFFFFFC00) == 0x92400800) return std.fmt.bufPrint(out, "and x{d}, x{d}, #7", .{ rd, rn }) catch unreachable;
    if ((w & 0xFF000000) == 0xB4000000) {
        const off: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
        return std.fmt.bufPrint(out, "cbz x{d}, L{s}_{d}", .{ rd, prefix, @as(i64, @intCast(pc)) + off }) catch unreachable;
    }
    if ((w & 0xFC000000) == 0x14000000) {
        const off: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
        return std.fmt.bufPrint(out, "b L{s}_{d}", .{ prefix, @as(i64, @intCast(pc)) + off }) catch unreachable;
    }
    const v3n: ?[]const u8 = switch (w & 0xFFE0FC00) {
        0x4E60D400 => "fadd",
        0x4EE0D400 => "fsub",
        0x6E60DC00 => "fmul",
        0x6E60FC00 => "fdiv",
        0x4E60C400 => "fmaxnm",
        0x4E60E400 => "fcmeq",
        0x6E60E400 => "fcmge",
        0x6EE0E400 => "fcmgt",
        0x6EE08C00 => "cmeq",
        else => null,
    };
    if (v3n) |n| return std.fmt.bufPrint(out, "{s} {s}, {s}, {s}", .{ n, vreg(&b1, rd, "2d"), vreg(&b2, rn, "2d"), vreg(&b3, rm, "2d") }) catch unreachable;
    const l3n: ?[]const u8 = switch (w & 0xFFE0FC00) {
        0x4E201C00 => "and",
        0x4E601C00 => "bic",
        0x4EA01C00 => "orr",
        0x6E601C00 => "bsl",
        0x6EA01C00 => "bit",
        0x6EE01C00 => "bif",
        else => null,
    };
    if (l3n) |n| return std.fmt.bufPrint(out, "{s} {s}, {s}, {s}", .{ n, vreg(&b1, rd, "16b"), vreg(&b2, rn, "16b"), vreg(&b3, rm, "16b") }) catch unreachable;
    const v2n: ?[]const u8 = switch (w & 0xFFFFFC00) {
        0x4EE0F800 => "fabs",
        0x6EE0F800 => "fneg",
        0x6EE1F800 => "fsqrt",
        0x4E619800 => "frintm",
        0x4EE18800 => "frintp",
        0x4EE19800 => "frintz",
        else => null,
    };
    if (v2n) |n| return std.fmt.bufPrint(out, "{s} {s}, {s}", .{ n, vreg(&b1, rd, "2d"), vreg(&b2, rn, "2d") }) catch unreachable;
    if (w & 0xFFFFFC00 == 0x4EE0D800) return std.fmt.bufPrint(out, "fcmeq {s}, {s}, #0.0", .{ vreg(&b1, rd, "2d"), vreg(&b2, rn, "2d") }) catch unreachable;
    switch (w & 0xFFFFFFE0) {
        0x6F00E400 => return std.fmt.bufPrint(out, "movi {s}, #0", .{vreg(&b1, rd, "2d")}) catch unreachable,
        0x6F07E7E0 => return std.fmt.bufPrint(out, "movi {s}, #0xffffffffffffffff", .{vreg(&b1, rd, "2d")}) catch unreachable,
        0x6F03F600 => return std.fmt.bufPrint(out, "fmov {s}, #1.0", .{vreg(&b1, rd, "2d")}) catch unreachable,
        0x6F03F400 => return std.fmt.bufPrint(out, "fmov {s}, #0.5", .{vreg(&b1, rd, "2d")}) catch unreachable,
        else => {},
    }
    const imm12: u64 = (w >> 10) & 0xFFF;
    const imm7: i64 = @as(i7, @bitCast(@as(u7, @truncate(w >> 15))));
    const xn = struct {
        fn f(buf: []u8, r: u5) []const u8 {
            return if (r == 31) "sp" else std.fmt.bufPrint(buf, "x{d}", .{r}) catch unreachable;
        }
    }.f;
    switch (w & 0xFFC00000) {
        0x3DC00000 => return std.fmt.bufPrint(out, "ldr q{d}, [{s}, #{d}]", .{ rd, xn(&b1, rn), imm12 * 16 }) catch unreachable,
        0x3D800000 => return std.fmt.bufPrint(out, "str q{d}, [{s}, #{d}]", .{ rd, xn(&b1, rn), imm12 * 16 }) catch unreachable,
        0xAD400000 => return std.fmt.bufPrint(out, "ldp q{d}, q{d}, [{s}, #{d}]", .{ rd, rt2, xn(&b1, rn), imm7 * 16 }) catch unreachable,
        0xAD000000 => return std.fmt.bufPrint(out, "stp q{d}, q{d}, [{s}, #{d}]", .{ rd, rt2, xn(&b1, rn), imm7 * 16 }) catch unreachable,
        0x6D400000 => return std.fmt.bufPrint(out, "ldp d{d}, d{d}, [{s}, #{d}]", .{ rd, rt2, xn(&b1, rn), imm7 * 8 }) catch unreachable,
        0x6D000000 => return std.fmt.bufPrint(out, "stp d{d}, d{d}, [{s}, #{d}]", .{ rd, rt2, xn(&b1, rn), imm7 * 8 }) catch unreachable,
        else => {},
    }
    switch (w & 0xFF800000) {
        0xF1000000 => return std.fmt.bufPrint(out, "subs x{d}, x{d}, #{d}", .{ rd, rn, imm12 }) catch unreachable,
        0xD1000000 => return std.fmt.bufPrint(out, "sub {s}, {s}, #{d}", .{ xn(&b1, rd), xn(&b2, rn), imm12 }) catch unreachable,
        0x91000000 => return std.fmt.bufPrint(out, "add {s}, {s}, #{d}", .{ xn(&b1, rd), xn(&b2, rn), imm12 }) catch unreachable,
        0xD2800000 => return std.fmt.bufPrint(out, "movz x{d}, #{d}, lsl #{d}", .{ rd, (w >> 5) & 0xFFFF, ((w >> 21) & 3) * 16 }) catch unreachable,
        0xF2800000 => return std.fmt.bufPrint(out, "movk x{d}, #{d}, lsl #{d}", .{ rd, (w >> 5) & 0xFFFF, ((w >> 21) & 3) * 16 }) catch unreachable,
        else => {},
    }
    switch (w & 0xFFE0FC00) {
        0x8B000000 => return std.fmt.bufPrint(out, "add x{d}, x{d}, x{d}", .{ rd, rn, rm }) catch unreachable,
        0xAA000000 => return std.fmt.bufPrint(out, "orr x{d}, {s}, x{d}", .{ rd, if (rn == 31) "xzr" else xn(&b1, rn), rm }) catch unreachable,
        else => {},
    }
    if ((w & 0xFF000010) == 0x54000000) {
        const off: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
        const tgt: i64 = @as(i64, @intCast(pc)) + off;
        const cc: []const u8 = if ((w & 0xF) == 0) "eq" else "ne";
        return std.fmt.bufPrint(out, "b.{s} L{s}_{d}", .{ cc, prefix, tgt }) catch unreachable;
    }
    return std.fmt.bufPrint(out, ".inst 0x{x:0>8} // ???", .{w}) catch unreachable;
}
