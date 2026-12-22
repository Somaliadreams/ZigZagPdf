//! Traductor a código máquina x86-64 (AVX) de los núcleos del compilador de PostScript.
//!
//! Cada instrucción del núcleo opera sobre registros de 8 carriles f64 en memoria (64 bytes
//! cada uno, en `regs`). Se traduce a cargas, la operación AVX de 256 bits sobre cada mitad y
//! una escritura; las constantes de uso general viven en ymm3..ymm5 (volátiles en Windows x64).
//! Las operaciones sin equivalente directo (sin, exp, ...) dejan el núcleo en el intérprete.
//!
//! Resultado bit a bit igual al intérprete: mismas operaciones IEEE en el mismo orden.
//!
//! En AArch64 (macOS y Linux) el mismo contrato lo cumple jit_a64.zig (NEON).
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const ps = @import("ps.zig");
pub const trig = @import("trig.zig");

const is_x86 = builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx);
pub const a64 = @import("jit_a64.zig");
pub const enabled = is_x86 or a64.exec_ok;

/// regs: registros del núcleo; k: tabla de constantes (KTAB).
pub const Fn = *const fn (regs: [*]align(64) u8, k: [*]const f64) callconv(.c) void;

/// Tabla de constantes (cada entrada ×4 para cargas de 256 bits):
/// 0: 1.0 (+0), 1: -0.0 (+32), 2: 0.5 (+64), 3: INV180 (+96), 4: 180.0 (+128), 5: INV90 (+160),
/// 6: 90.0 (+192), 7: 2.0 (+224), 8..15: S0..S7 (+256..480).
pub const KTAB = [16 * 4]f64{
    1,           1,           1,           1,
    -0.0,        -0.0,        -0.0,        -0.0,
    0.5,         0.5,         0.5,         0.5,
    trig.INV180, trig.INV180, trig.INV180, trig.INV180,
    180.0,       180.0,       180.0,       180.0,
    trig.INV90,  trig.INV90,  trig.INV90,  trig.INV90,
    90.0,        90.0,        90.0,        90.0,
    2.0,         2.0,         2.0,         2.0,
    trig.S0,     trig.S0,     trig.S0,     trig.S0,
    trig.S1,     trig.S1,     trig.S1,     trig.S1,
    trig.S2,     trig.S2,     trig.S2,     trig.S2,
    trig.S3,     trig.S3,     trig.S3,     trig.S3,
    trig.S4,     trig.S4,     trig.S4,     trig.S4,
    trig.S5,     trig.S5,     trig.S5,     trig.S5,
    trig.S6,     trig.S6,     trig.S6,     trig.S6,
    trig.S7,     trig.S7,     trig.S7,     trig.S7,
};

pub const Ins = struct { kind: enum { copy, un, bin, sel }, op: ps.Op, d: u32, a: u32, b: u32, c: u32 };

/// Bucle: ejecuta el núcleo `n` veces (n >= 1), pasando las salidas a las entradas entre vueltas.
pub const LoopFn = *const fn (regs: [*]align(64) u8, k: [*]const f64, n: u64) callconv(.c) void;

/// Recurrencia modular i16 (ver psc.ModChain): xy contiene vx[0..NV] seguido de vy[0..NV],
/// keys son las claves centradas (múltiplo de 8), consts contiene vectores splat [d, k/half].
pub const ModFn = *const fn (xy: [*]align(32) i16, keys: [*]const i16, nrounds: u64, consts: [*]const i16) callconv(.c) void;

pub const ModCode = struct {
    mem: []u8,
    f: ModFn,
    pub fn deinit(c: *ModCode) void {
        if (a64.exec_ok) a64.codeFree(c.mem) else platform.codeFree(c.mem);
    }
};

pub const Code = struct {
    mem: []u8,
    f: Fn,
    pub fn deinit(c: *Code) void {
        if (a64.exec_ok) a64.codeFree(c.mem) else platform.codeFree(c.mem);
    }
};

const Asm = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    fn byte(a: *Asm, b: u8) !void {
        try a.buf.append(a.gpa, b);
    }
    fn bytes(a: *Asm, bs: []const u8) !void {
        try a.buf.appendSlice(a.gpa, bs);
    }
    fn d32(a: *Asm, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try a.bytes(&b);
    }

    /// Operando r/m: registro ymm (0..15) o memoria [base + disp32] (base: 1 = rcx, 2 = rdx).
    const Rm = union(enum) { reg: u4, mem: struct { base: u3, disp: u32 } };

    /// VEX de 3 bytes, L = 256, pp = 66. map: 1 = 0F, 3 = 0F3A. Registros ymm0..ymm15.
    fn vex(a: *Asm, map: u5, op: u8, reg: u4, vvvv: u4, rm: Rm, imm: ?u8) !void {
        const rbar: u8 = if (reg >= 8) 0 else 0x80;
        const bbar: u8 = switch (rm) {
            .reg => |r| if (r >= 8) 0 else 0x20,
            .mem => 0x20,
        };
        try a.byte(0xC4);
        try a.byte(rbar | 0x40 | bbar | @as(u8, map)); // R̄ X̄ B̄ mmmmm
        try a.byte((@as(u8, ~vvvv) << 3) | 0x04 | 0x01); // W=0, vvvv invertido, L=1, pp=01
        try a.byte(op);
        const r3: u8 = reg & 7;
        switch (rm) {
            .reg => |r| try a.byte(0xC0 | (r3 << 3) | (r & 7)),
            .mem => |m| {
                try a.byte(0x80 | (r3 << 3) | m.base);
                try a.d32(m.disp);
            },
        }
        if (imm) |i| try a.byte(i);
    }

    /// vmovups [rsp + disp32], xmmN (store) o al revés (load): para guardar xmm6..15.
    fn xmmStack(a: *Asm, store: bool, n: u4, disp: u32) !void {
        try a.byte(0xC4);
        try a.byte((if (n >= 8) @as(u8, 0) else 0x80) | 0x40 | 0x20 | 0x01);
        try a.byte(0x78); // W=0, vvvv=1111, L=0, pp=00
        try a.byte(if (store) 0x11 else 0x10);
        try a.byte(0x80 | (@as(u8, n & 7) << 3) | 0x04); // [SIB + disp32]
        try a.byte(0x24); // base rsp, sin índice
        try a.d32(disp);
    }
};

fn R(i: u32, half: u32) Asm.Rm {
    return .{ .mem = .{ .base = 1, .disp = i * 64 + half * 32 } };
}

// opcodes (mapa 0F, prefijo 66)
const MOVUPD_LOAD = 0x10;
const MOVUPD_STORE = 0x11;
const ANDPD = 0x54;
const ANDNPD = 0x55;
const XORPD = 0x57;
const ADDPD = 0x58;
const MULPD = 0x59;
const SUBPD = 0x5C;
const MINPD = 0x5D;
const DIVPD = 0x5E;
const MAXPD = 0x5F;
const SQRTPD = 0x51;
const CMPPD = 0xC2;
// mapa 0F38
const PCMPEQQ = 0x29;
// mapa 0F3A
const ROUNDPD = 0x09;
const BLENDVPD = 0x4B;

// registros fijos: ymm3 = signo (-0.0), ymm4 = 0, ymm5 = 1.0
const YSIGN: u3 = 3;
const YZERO: u3 = 4;
const YONE: u3 = 5;

fn supported(i: Ins) bool {
    return switch (i.kind) {
        .copy, .sel => true,
        .un => switch (i.op) {
            .abs, .neg, .floor, .ceiling, .cvi, .truncate, .round, .sqrt, .sin, .cos => true,
            else => false,
        },
        .bin => switch (i.op) {
            .add, .sub, .mul, .div, .lt, .le, .eq, .ne => true,
            else => false,
        },
    };
}

fn hasTrig(code: []const Ins) bool {
    for (code) |i| {
        if (i.kind == .un and (i.op == .sin or i.op == .cos)) return true;
    }
    return false;
}

/// sin/cos en grados (bit a bit igual que trig.vtrig para |a| < 2^45). d, t0, t1, t2 distintos
/// (ra puede ser igual a d).
fn emitTrig(a: *Asm, d: u4, ra: u4, is_cos: bool, t0: u4, t1: u4, t2: u4) !void {
    const src: u4 = if (is_cos) blk: {
        try a.vex(1, ADDPD, d, ra, K.at(6 * 32), null); // ae = a + 90.0
        break :blk d;
    } else ra;
    try a.vex(1, MULPD, t0, src, K.at(3 * 32), null); // ae * INV180
    try a.vex(1, ADDPD, t0, t0, K.at(2 * 32), null); // + 0.5
    try a.vex(3, ROUNDPD, t0, 0, .{ .reg = t0 }, 0x09); // q = floor(...)
    try a.vex(1, MULPD, t1, t0, K.at(4 * 32), null); // q * 180.0
    try a.vex(1, SUBPD, d, src, .{ .reg = t1 }, null); // ae - q * 180.0
    try a.vex(1, MULPD, d, d, K.at(5 * 32), null); // u = ... * INV90
    try a.vex(1, MULPD, t1, d, .{ .reg = d }, null); // z = u * u
    try a.vex(1, MOVUPD_LOAD, t2, 0, K.at(15 * 32), null); // S7
    inline for (0..7) |k| {
        try a.vex(1, MULPD, t2, t2, .{ .reg = t1 }, null);
        try a.vex(1, ADDPD, t2, t2, K.at(@intCast((14 - k) * 32)), null);
    }
    try a.vex(1, MULPD, d, d, .{ .reg = t2 }, null); // val = u * p
    try a.vex(1, MULPD, t1, t0, K.at(2 * 32), null); // q * 0.5
    try a.vex(3, ROUNDPD, t1, 0, .{ .reg = t1 }, 0x09); // floor
    try a.vex(1, MULPD, t1, t1, K.at(7 * 32), null); // * 2.0
    try a.vex(1, SUBPD, t0, t0, .{ .reg = t1 }, null); // qm
    try a.vex(1, CMPPD, t0, t0, .{ .reg = YZERO }, 0); // EQ_OQ: all-1s iff qm == 0
    try a.vex(1, XORPD, t2, d, .{ .reg = YSIGN }, null); // -val
    try a.vex(3, BLENDVPD, d, t2, .{ .reg = d }, @as(u8, t0) << 4); // qm == 0 ? val : -val
}

pub fn compile(gpa: std.mem.Allocator, code: []const Ins) ?Code {
    if (!enabled) return null;
    if (a64.exec_ok) return a64Code(gpa, a64.genCompile(gpa, code));
    for (code) |i| if (!supported(i)) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emit(&a, code) catch return null;
    return finish(&a);
}

/// Como compile, pero el código es un bucle de r8 vueltas (LoopFn): tras cada vuelta, el
/// registro outs[k] pasa al registro de entrada k (k < outs.len). Los registros nregs..nregs+
/// outs.len sirven de temporales para las fuentes que son entradas que se van a pisar.
pub fn compileLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, nregs: u32) ?Code {
    if (!enabled) return null;
    if (a64.exec_ok) return a64Code(gpa, a64.genLoop(gpa, code, outs, nregs));
    for (code) |i| if (!supported(i)) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emitLoop(&a, code, outs, nregs) catch return null;
    return finish(&a);
}

/// Bucle con los registros del núcleo en ymm (cada mitad de 4 carriles por separado, todas
/// sus vueltas sin tocar memoria). `is_const[k]`: el registro k es una constante (se usa como
/// operando de memoria). null si no caben en los registros libres.
///
/// Con `core` (uno por entrada: si es del núcleo), la última vuelta deja además, a partir del
/// registro aux = is_const.len: en aux + k el estado k de antes de esa vuelta, en aux + D una
/// máscara (todo unos por carril) de "ningún bit del estado cambió" y en aux + D + 1 la de
/// "ningún bit del núcleo cambió". Hace falta AVX2 (comparación entera de 64 bits).
/// En AArch64 las constantes deben valer lo mismo en los 8 carriles (psc las carga con @splat).
pub fn compileRegLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, is_const: []const bool, core: ?[]const bool) ?Code {
    if (!enabled) return null;
    if (a64.exec_ok) return a64Code(gpa, a64.genRegLoop(gpa, code, outs, is_const, core));
    if (core != null and !has_avx2) return null;
    for (code) |i| if (!supported(i)) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emitRegLoop(&a, code, outs, is_const, core) catch return null;
    return finish(&a);
}

pub const has_avx2 = is_x86 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);

/// Recurrencia modular (x, y) -> (y, (x + y^2 + k_i) mod d) en i16 centrado:
/// 64 píxeles/llamada en x86-64 AVX2 (4×16 carriles) y AArch64 NEON (8×8 carriles).
pub const mod_qr_pix: usize = if (a64.exec_ok or has_avx2) 64 else 0;

/// Paso del motor por lotes con registros asignados (LoopFn: regs=R, k=KTAB, n=nch).
/// `ins[k]` son los registros de entrada; solo se escriben las salidas que cambian (a `outs[k]`),
/// sin pisar las entradas.
pub fn compileBatchStep(gpa: std.mem.Allocator, code: []const Ins, ins: []const u32, outs: []const u32, is_const: []const bool, stride: u32) ?Code {
    if (!enabled) return null;
    if (a64.exec_ok) return a64Code(gpa, a64.genBatchStep(gpa, code, ins, outs, is_const, stride));
    for (code) |i| if (!supported(i)) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emitBatchStep(&a, code, ins, outs, is_const, stride) catch return null;
    return finish(&a);
}

pub fn compileModQR(gpa: std.mem.Allocator, pow2: bool, shift_s: u5, shift_r: u5) ?ModCode {
    if (!enabled) return null;
    if (a64.exec_ok) {
        var gen = a64.genModQR(gpa, pow2, shift_s, shift_r) catch return null;
        defer gen.deinit(gpa);
        const mem = a64.finish(gen.words) orelse return null;
        return .{ .mem = mem, .f = @ptrCast(@alignCast(mem.ptr)) };
    }
    if (!has_avx2) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emitModQR(&a, pow2, shift_s, shift_r) catch return null;
    const mem = platform.codeAlloc(a.buf.items.len) orelse return null;
    @memcpy(mem[0..a.buf.items.len], a.buf.items);
    if (!platform.codeSeal(mem)) {
        platform.codeFree(mem);
        return null;
    }
    return .{ .mem = mem, .f = @ptrCast(mem.ptr) };
}

/// Recurrencia (x, y) -> (y, x + k_i + y·(a_i·y + c_i)) módulo un d impar en forma de Montgomery
/// (ver psc.ModChain.montRounds): misma firma que compileModQR, con cuatro i16 por ronda en las
/// claves (k, máscara de y, c, nada), las constantes d, d^-1 mod 2^16 y round(2^15 / d), y un
/// número de rondas múltiplo de 4 (mayor que 0).
pub fn compileModMont(gpa: std.mem.Allocator) ?ModCode {
    if (!enabled) return null;
    if (a64.exec_ok) {
        var gen = a64.genModMont(gpa) catch return null;
        defer gen.deinit(gpa);
        const mem = a64.finish(gen.words) orelse return null;
        return .{ .mem = mem, .f = @ptrCast(@alignCast(mem.ptr)) };
    }
    if (!has_avx2) return null;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    emitModMont(&a) catch return null;
    const mem = platform.codeAlloc(a.buf.items.len) orelse return null;
    @memcpy(mem[0..a.buf.items.len], a.buf.items);
    if (!platform.codeSeal(mem)) {
        platform.codeFree(mem);
        return null;
    }
    return .{ .mem = mem, .f = @ptrCast(mem.ptr) };
}

fn emitModMont(a: *Asm) !void {
    // rcx = xy (4*16 x, 4*16 y), rdx = claves (4 i16 por ronda), r8 = rondas, r9 = constantes
    const VPADDW = 0xFD;
    const VPSUBW = 0xF9;
    const VPMULLW = 0xD5;
    const VPMULHW = 0xE5;
    const VPAND = 0xDB;
    const VPMULHRSW = 0x0B; // map 2
    const VPBROADCASTW = 0x79; // map 2
    const vd: u4 = 8;
    const vq: u4 = 9;
    const vk: u4 = 10;
    const vm: u4 = 11;
    const vc: u4 = 12;
    const t0: u4 = 13;
    const t1: u4 = 14;
    const vr: u4 = 15;

    try a.bytes(&.{ 0x48, 0x81, 0xEC }); // sub rsp, 168
    try a.d32(168);
    for (0..10) |idx| try a.xmmStack(true, @intCast(6 + idx), @intCast(idx * 16));
    for (0..8) |v| try a.vex(1, MOVUPD_LOAD, @intCast(v), 0, .{ .mem = .{ .base = 1, .disp = @intCast(v * 32) } }, null);
    try a.bytes(&.{ 0xC4, 0x41, 0x7E, 0x6F, 0x01 }); // vmovdqu ymm8, [r9]
    try a.bytes(&.{ 0xC4, 0x41, 0x7E, 0x6F, 0x49, 0x20 }); // vmovdqu ymm9, [r9 + 32]
    try a.bytes(&.{ 0xC4, 0x41, 0x7E, 0x6F, 0x79, 0x40 }); // vmovdqu ymm15, [r9 + 64]
    try a.bytes(&.{ 0x49, 0xC1, 0xE8, 0x02 }); // shr r8, 2
    const top = a.buf.items.len;
    for (0..4) |q| {
        const X: u4 = if (q % 2 == 0) 0 else 4;
        const Y: u4 = 4 - X;
        for ([3]u4{ vk, vm, vc }, 0..) |rg, i| try a.vex(2, VPBROADCASTW, rg, 0, .{ .mem = .{ .base = 2, .disp = @intCast(q * 8 + i * 2) } }, null);
        for (0..4) |vi| {
            const x = X + @as(u4, @intCast(vi));
            const y = Y + @as(u4, @intCast(vi));
            try a.vex(1, VPAND, t0, vm, .{ .reg = y }, null);
            try a.vex(1, VPADDW, t0, t0, .{ .reg = vc }, null); // a·Y + C
            try a.vex(1, VPMULLW, t1, t0, .{ .reg = y }, null);
            try a.vex(1, VPMULHW, t0, t0, .{ .reg = y }, null);
            try a.vex(1, VPMULLW, t1, t1, .{ .reg = vq }, null);
            try a.vex(1, VPADDW, x, x, .{ .reg = vk }, null);
            try a.vex(1, VPMULHW, t1, t1, .{ .reg = vd }, null);
            try a.vex(1, VPADDW, x, x, .{ .reg = t0 }, null);
            try a.vex(1, VPSUBW, x, x, .{ .reg = t1 }, null);
            if (q >= 2) {
                try a.vex(2, VPMULHRSW, t0, x, .{ .reg = vr }, null);
                try a.vex(1, VPMULLW, t0, t0, .{ .reg = vd }, null);
                try a.vex(1, VPSUBW, x, x, .{ .reg = t0 }, null);
            }
        }
    }
    try a.bytes(&.{ 0x48, 0x83, 0xC2, 0x20 }); // add rdx, 32
    try a.bytes(&.{ 0x49, 0xFF, 0xC8 }); // dec r8
    try a.bytes(&.{ 0x0F, 0x85 }); // jnz top
    const after: i64 = @intCast(a.buf.items.len + 4);
    try a.d32(@bitCast(@as(i32, @intCast(@as(i64, @intCast(top)) - after))));
    for (0..8) |v| try a.vex(1, MOVUPD_STORE, @intCast(v), 0, .{ .mem = .{ .base = 1, .disp = @intCast(v * 32) } }, null);
    for (0..10) |idx| try a.xmmStack(false, @intCast(6 + idx), @intCast(idx * 16));
    try a.bytes(&.{ 0x48, 0x81, 0xC4 }); // add rsp, 168
    try a.d32(168);
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3); // ret
}

fn emitModQR(a: *Asm, pow2: bool, shift_s: u5, shift_r: u5) !void {
    // rcx = xy (4*16 vx, 4*16 vy), rdx = keys (i16[]), r8 = nrounds, r9 = consts ([16]i16 d, [16]i16 k/half)
    const VPADDW = 0xFD;
    const VPSUBW = 0xF9;
    const VPMULLW = 0xD5;
    const VPMULHRSW = 0x0B; // map 2 (0F38)
    const VPBROADCASTW = 0x79; // map 2 (0F38)
    const VPSHIFTW = 0x71; // map 1 (0F), reg=6 vpsllw, reg=4 vpsraw

    const vx = [4]u4{ 0, 1, 2, 3 };
    const vy = [4]u4{ 4, 5, 6, 7 };
    const vd: u4 = 8;
    const vk2: u4 = 9; // K (si !pow2) o 1<<(shift_r-1) (si pow2)
    const vkey: u4 = 10;
    const t1 = [4]u4{ 11, 12, 13, 14 };
    const t2: u4 = 15;

    // Guardar xmm6..xmm15 (ABI Windows x64)
    try a.bytes(&.{ 0x48, 0x81, 0xEC }); // sub rsp, 168
    try a.d32(168);
    for (0..10) |idx| try a.xmmStack(true, @intCast(6 + idx), @intCast(idx * 16));

    // Cargar xy (vx0..3, vy0..3) desde [rcx] y constantes desde [r9]
    for (0..4) |v| try a.vex(1, MOVUPD_LOAD, vx[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(v * 32) } }, null);
    for (0..4) |v| try a.vex(1, MOVUPD_LOAD, vy[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(128 + v * 32) } }, null);
    // vmovdqu ymm8, [r9]; vmovdqu ymm9, [r9 + 32]
    try a.bytes(&.{ 0xC4, 0x41, 0x7E, 0x6F, 0x01 }); // vmovdqu ymm8, [r9]
    try a.bytes(&.{ 0xC4, 0x41, 0x7E, 0x6F, 0x49, 0x20 }); // vmovdqu ymm9, [r9 + 32]

    // r10 = r8 & 1 (impar), r8 >>= 1 (pares de rondas)
    try a.bytes(&.{ 0x4D, 0x89, 0xC2 }); // mov r10, r8
    try a.bytes(&.{ 0x49, 0x83, 0xE2, 0x01 }); // and r10, 1
    try a.bytes(&.{ 0x49, 0xD1, 0xE8 }); // shr r8, 1
    try a.bytes(&.{ 0x4D, 0x85, 0xC0 }); // test r8, r8
    try a.bytes(&.{ 0x0F, 0x84 }); // jz tail
    const jz_tail_pos = a.buf.items.len;
    try a.d32(0);

    const emitRound = struct {
        fn go(aa: *Asm, cx: [4]u4, cy: [4]u4, disp: u32, p2: bool, ss: u5, sr: u5, dreg: u4, kreg: u4, keyreg: u4, tv: [4]u4, tt2: u4) !void {
            // vpbroadcastw ymm10, word ptr [rdx + disp]
            try aa.vex(2, VPBROADCASTW, keyreg, 0, .{ .mem = .{ .base = 2, .disp = disp } }, null);
            inline for (0..4) |v| try aa.vex(1, VPADDW, cx[v], cx[v], .{ .reg = keyreg }, null);
            if (p2) {
                inline for (0..4) |v| try aa.vex(1, VPSHIFTW, 6, tv[v], .{ .reg = cy[v] }, ss);
            } else {
                inline for (0..4) |v| try aa.vex(1, VPMULLW, tv[v], cy[v], .{ .reg = kreg }, null);
            }
            inline for (0..4) |v| try aa.vex(2, VPMULHRSW, tv[v], tv[v], .{ .reg = cy[v] }, null);
            inline for (0..4) |v| {
                try aa.vex(1, VPMULLW, tt2, cy[v], .{ .reg = cy[v] }, null);
                try aa.vex(1, VPADDW, cx[v], cx[v], .{ .reg = tt2 }, null);
            }
            inline for (0..4) |v| {
                try aa.vex(1, VPMULLW, tv[v], tv[v], .{ .reg = dreg }, null);
                try aa.vex(1, VPSUBW, cx[v], cx[v], .{ .reg = tv[v] }, null);
            }
            if (p2) {
                inline for (0..4) |v| {
                    try aa.vex(1, VPADDW, tv[v], cx[v], .{ .reg = kreg }, null);
                    try aa.vex(1, VPSHIFTW, 4, tv[v], .{ .reg = tv[v] }, sr);
                }
            } else {
                inline for (0..4) |v| try aa.vex(2, VPMULHRSW, tv[v], cx[v], .{ .reg = kreg }, null);
            }
            inline for (0..4) |v| {
                try aa.vex(1, VPMULLW, tv[v], tv[v], .{ .reg = dreg }, null);
                try aa.vex(1, VPSUBW, cx[v], cx[v], .{ .reg = tv[v] }, null);
            }
        }
    }.go;

    const top = a.buf.items.len;
    try emitRound(a, vx, vy, 0, pow2, shift_s, shift_r, vd, vk2, vkey, t1, t2);
    try emitRound(a, vy, vx, 2, pow2, shift_s, shift_r, vd, vk2, vkey, t1, t2);
    try a.bytes(&.{ 0x48, 0x83, 0xC2, 0x04 }); // add rdx, 4
    try a.bytes(&.{ 0x49, 0xFF, 0xC8 }); // dec r8
    try a.bytes(&.{ 0x0F, 0x85 }); // jnz top
    const after_jnz: i64 = @intCast(a.buf.items.len + 4);
    try a.d32(@bitCast(@as(i32, @intCast(@as(i64, @intCast(top)) - after_jnz))));

    const tail_at = a.buf.items.len;
    std.mem.writeInt(i32, a.buf.items[jz_tail_pos..][0..4], @intCast(@as(i64, @intCast(tail_at)) - @as(i64, @intCast(jz_tail_pos + 4))), .little);

    // Cola impar opcional: intercambia salida (vx <- vy, vy <- vx_new)
    try a.bytes(&.{ 0x4D, 0x85, 0xD2 }); // test r10, r10
    try a.bytes(&.{ 0x0F, 0x84 }); // jz store_even
    const jz_even_pos = a.buf.items.len;
    try a.d32(0);
    try emitRound(a, vx, vy, 0, pow2, shift_s, shift_r, vd, vk2, vkey, t1, t2);
    for (0..4) |v| try a.vex(1, MOVUPD_STORE, vy[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(v * 32) } }, null);
    for (0..4) |v| try a.vex(1, MOVUPD_STORE, vx[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(128 + v * 32) } }, null);
    try a.bytes(&.{ 0xE9 }); // jmp done
    const jmp_done_pos = a.buf.items.len;
    try a.d32(0);

    const even_at = a.buf.items.len;
    std.mem.writeInt(i32, a.buf.items[jz_even_pos..][0..4], @intCast(@as(i64, @intCast(even_at)) - @as(i64, @intCast(jz_even_pos + 4))), .little);
    for (0..4) |v| try a.vex(1, MOVUPD_STORE, vx[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(v * 32) } }, null);
    for (0..4) |v| try a.vex(1, MOVUPD_STORE, vy[v], 0, .{ .mem = .{ .base = 1, .disp = @intCast(128 + v * 32) } }, null);

    const done_at = a.buf.items.len;
    std.mem.writeInt(i32, a.buf.items[jmp_done_pos..][0..4], @intCast(@as(i64, @intCast(done_at)) - @as(i64, @intCast(jmp_done_pos + 4))), .little);

    for (0..10) |idx| try a.xmmStack(false, @intCast(6 + idx), @intCast(idx * 16));
    try a.bytes(&.{ 0x48, 0x81, 0xC4 }); // add rsp, 168
    try a.d32(168);
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3); // ret
}

/// Código AArch64 generado a memoria ejecutable (null: se queda el intérprete).
fn a64Code(gpa: std.mem.Allocator, g: a64.Error!a64.Gen) ?Code {
    var gen = g catch return null;
    defer gen.deinit(gpa);
    const mem = a64.finish(gen.words) orelse return null;
    return .{ .mem = mem, .f = @ptrCast(@alignCast(mem.ptr)) };
}

fn finish(a: *Asm) ?Code {
    const mem = platform.codeAlloc(a.buf.items.len) orelse return null;
    @memcpy(mem[0..a.buf.items.len], a.buf.items);
    if (!platform.codeSeal(mem)) {
        platform.codeFree(mem);
        return null;
    }
    return .{ .mem = mem, .f = @ptrCast(mem.ptr) };
}

const K = struct {
    fn at(off: u32) Asm.Rm {
        return .{ .mem = .{ .base = 2, .disp = off } };
    }
};

fn emitConsts(a: *Asm) !void {
    try a.vex(1, MOVUPD_LOAD, YONE, 0, K.at(0), null);
    try a.vex(1, MOVUPD_LOAD, YSIGN, 0, K.at(32), null);
    try a.vex(1, XORPD, YZERO, YZERO, .{ .reg = YZERO }, null);
}

fn emit(a: *Asm, code: []const Ins) !void {
    const save6 = hasTrig(code);
    if (save6) {
        try a.bytes(&.{ 0x48, 0x83, 0xEC, 24 }); // sub rsp, 24
        try a.xmmStack(true, 6, 0);
    }
    try emitConsts(a);
    try emitBody(a, code);
    if (save6) {
        try a.xmmStack(false, 6, 0);
        try a.bytes(&.{ 0x48, 0x83, 0xC4, 24 }); // add rsp, 24
    }
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3); // ret
}

fn copyReg(a: *Asm, dst: u32, src: u32) !void {
    for (0..2) |hh| {
        const h: u32 = @intCast(hh);
        try a.vex(1, MOVUPD_LOAD, 0, 0, R(src, h), null);
        try a.vex(1, MOVUPD_STORE, 0, 0, R(dst, h), null);
    }
}

fn emitLoop(a: *Asm, code: []const Ins, outs: []const u32, nregs: u32) !void {
    const save6 = hasTrig(code);
    if (save6) {
        try a.bytes(&.{ 0x48, 0x83, 0xEC, 24 }); // sub rsp, 24
        try a.xmmStack(true, 6, 0);
    }
    const D: u32 = @intCast(outs.len);
    try emitConsts(a);
    const top = a.buf.items.len;
    try emitBody(a, code);
    // movimiento paralelo salidas -> entradas: primero se guardan las fuentes que son entradas
    for (outs, 0..) |o, k| {
        if (o < D and o != k) try copyReg(a, nregs + @as(u32, @intCast(k)), o);
    }
    for (outs, 0..) |o, k| {
        const kk: u32 = @intCast(k);
        if (o == kk) continue;
        try copyReg(a, kk, if (o < D) nregs + kk else o);
    }
    try a.bytes(&.{ 0x49, 0xFF, 0xC8 }); // dec r8
    // jnz top (rel32)
    try a.bytes(&.{ 0x0F, 0x85 });
    const after: i64 = @intCast(a.buf.items.len + 4);
    try a.d32(@bitCast(@as(i32, @intCast(@as(i64, @intCast(top)) - after))));
    if (save6) {
        try a.xmmStack(false, 6, 0);
        try a.bytes(&.{ 0x48, 0x83, 0xC4, 24 }); // add rsp, 24
    }
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3); // ret
}

/// Registros fijos que usa el código (ymm3 signo, ymm4 cero, ymm5 uno); los demás ymm quedan
/// libres para el núcleo.
const Fixed = struct { sign: bool = false, zero: bool = false, one: bool = false };

const RegMap = struct {
    phys: []const u4, // registro del núcleo -> ymm (solo los que no van en memoria)
    mem: []const bool, // constantes y entradas invariantes: operando de memoria
    t: [3]u4, // temporales
    nt: usize, // temporales disponibles
    h: u32,

    fn opnd(m: *const RegMap, k: u32) Asm.Rm {
        return if (m.mem[k]) R(k, m.h) else .{ .reg = m.phys[k] };
    }
    fn tmp(m: *const RegMap, i: usize) !u4 {
        if (i >= m.nt) return error.Unsupported;
        return m.t[i];
    }
    /// el registro k en un ymm (uno de memoria se carga en el temporal `ti`)
    fn inReg(m: *const RegMap, a: *Asm, k: u32, ti: usize) !u4 {
        if (!m.mem[k]) return m.phys[k];
        const t = try m.tmp(ti);
        try a.vex(1, MOVUPD_LOAD, t, 0, R(k, m.h), null);
        return t;
    }
};

/// Análisis previo del bucle de registros.
const LoopInfo = struct {
    /// comparación cuyo único uso es como condición de selecciones: se deja la máscara de
    /// vcmppd (todo unos / todo ceros) y la selección la usa tal cual en vblendvpd
    fused: []bool,
    /// selección cuya condición es una máscara así
    masked: []bool,
    fixed: Fixed,
};

fn analyzeLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, mem: []const bool) !LoopInfo {
    const fused = try gpa.alloc(bool, code.len);
    errdefer gpa.free(fused);
    const masked = try gpa.alloc(bool, code.len);
    errdefer gpa.free(masked);
    @memset(fused, false);
    @memset(masked, false);
    const D = outs.len;
    for (code, 0..) |ins, idx| {
        if (ins.kind != .bin) continue;
        switch (ins.op) {
            .lt, .le, .eq, .ne => {},
            else => continue,
        }
        const d = ins.d;
        if (d < D or mem[d]) continue;
        var live_out = false;
        for (outs) |o| {
            if (o == d) live_out = true;
        }
        if (live_out) continue;
        var ok = true;
        for (code[idx + 1 ..]) |j| {
            const reads = switch (j.kind) {
                .copy, .un => j.a == d,
                .bin => j.a == d or j.b == d,
                .sel => j.a == d or j.b == d or j.c == d,
            };
            if (reads and !(j.kind == .sel and j.a == d and j.b != d and j.c != d)) {
                ok = false;
                break;
            }
            if (j.d == d) break; // el valor muere aquí
        }
        fused[idx] = ok;
    }
    // qué selecciones leen una máscara: se sigue qué registro la tiene en cada momento
    var info = LoopInfo{ .fused = fused, .masked = masked, .fixed = .{} };
    var maskreg = [_]bool{false} ** 256;
    for (code, 0..) |ins, idx| {
        if (ins.kind == .sel and ins.a < maskreg.len and maskreg[ins.a]) masked[idx] = true;
        switch (ins.kind) {
            .sel => if (!masked[idx]) {
                info.fixed.zero = true;
            },
            .un => switch (ins.op) {
                .abs, .neg => info.fixed.sign = true,
                .sqrt => info.fixed.zero = true,
                .sin, .cos => {
                    info.fixed.sign = true;
                    info.fixed.zero = true;
                },
                else => {},
            },
            .bin => switch (ins.op) {
                .div => info.fixed.zero = true,
                .lt, .le, .eq, .ne => if (!fused[idx]) {
                    info.fixed.one = true;
                },
                else => {},
            },
            .copy => {},
        }
        if (ins.d < maskreg.len) maskreg[ins.d] = fused[idx];
    }
    return info;
}

fn emitFixed(a: *Asm, f: Fixed) !void {
    if (f.one) try a.vex(1, MOVUPD_LOAD, YONE, 0, K.at(0), null);
    if (f.sign) try a.vex(1, MOVUPD_LOAD, YSIGN, 0, K.at(32), null);
    if (f.zero) try a.vex(1, XORPD, YZERO, YZERO, .{ .reg = YZERO }, null);
}

fn emitRegLoop(a: *Asm, code: []const Ins, outs: []const u32, is_const: []const bool, core: ?[]const bool) !void {
    const nk = is_const.len;
    if (nk > 256) return error.Unsupported;
    const D = outs.len;
    for (outs, 0..) |_, k| if (is_const[k]) return error.Unsupported; // las entradas no son constantes
    // entradas invariantes (salen tal cual y nadie las escribe): van como operando de memoria
    var mem_buf: [256]bool = undefined;
    const mem = mem_buf[0..nk];
    @memcpy(mem, is_const);
    for (outs, 0..) |o, k| {
        if (o != k) continue;
        var written = false;
        for (code) |i| {
            if (i.d == k) written = true;
        }
        if (!written) mem[k] = true;
    }
    var fb: [2 * 4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const info = analyzeLoop(fba.allocator(), code, outs, mem) catch return error.Unsupported;
    // ymm libres: todos menos los fijos que se usan
    var pool_buf: [16]u4 = undefined;
    var np: usize = 0;
    for (0..16) |x| {
        const r: u4 = @intCast(x);
        if ((r == YSIGN and info.fixed.sign) or (r == YZERO and info.fixed.zero) or (r == YONE and info.fixed.one)) continue;
        pool_buf[np] = r;
        np += 1;
    }
    var nreg: usize = 0;
    for (0..nk) |k| {
        if (!mem[k]) nreg += 1;
    }
    // primero las dos mitades entrelazadas (dos cadenas de dependencias independientes en el
    // mismo bucle); si no caben o faltan temporales, cada mitad en su bucle
    const start = a.buf.items.len;
    var nh: usize = 2;
    while (nh >= 1) : (nh -= 1) {
        a.buf.shrinkRetainingCapacity(start);
        if (emitRegLoopN(a, code, outs, mem, info, pool_buf[0..np], nreg, nh, core)) {
            return;
        } else |e| switch (e) {
            error.OutOfMemory => return e,
            else => {},
        }
    }
    _ = D;
    return error.Unsupported;
}

fn emitRegLoopN(a: *Asm, code: []const Ins, outs: []const u32, mem: []const bool, info: LoopInfo, pool: []const u4, nreg: usize, nh: usize, core: ?[]const bool) !void {
    const nk = mem.len;
    if (nreg * nh > pool.len) return error.Unsupported;
    var phys_buf: [2][256]u4 = undefined;
    var used: usize = 0;
    for (0..nh) |h| {
        for (0..nk) |k| {
            if (mem[k]) continue;
            phys_buf[h][k] = pool[used];
            used += 1;
        }
    }
    var t: [3]u4 = undefined;
    var nt: usize = 0;
    while (nt < 3 and used < pool.len) : (nt += 1) {
        t[nt] = pool[used];
        used += 1;
    }
    var maps: [2]RegMap = undefined;
    for (0..2) |h| maps[h] = .{ .phys = phys_buf[if (h < nh) h else 0][0..nk], .mem = mem, .t = t, .nt = nt, .h = @intCast(h) };
    // prólogo: xmm6..15 son de quien llama (Windows x64)
    const SAVE: u32 = 10 * 16 + 8;
    try a.bytes(&.{ 0x48, 0x81, 0xEC });
    try a.d32(SAVE); // sub rsp, SAVE
    for (6..16) |x| try a.xmmStack(true, @intCast(x), @intCast((x - 6) * 16));
    try emitFixed(a, info.fixed);
    const D: u32 = @intCast(outs.len);
    // nh = 2: un solo bucle con las dos mitades; nh = 1: un bucle por mitad
    const passes: usize = if (nh == 2) 1 else 2;
    for (0..passes) |p| {
        const hs: []const usize = if (nh == 2) &.{ 0, 1 } else if (p == 0) &.{0} else &.{1};
        for (hs) |h| {
            maps[h].h = @intCast(h);
            if (nh == 1) maps[h].phys = phys_buf[0][0..nk];
            for (0..D) |k| if (!mem[k]) try a.vex(1, MOVUPD_LOAD, maps[h].phys[k], 0, R(@intCast(k), @intCast(h)), null);
        }
        try a.bytes(&.{ 0x4D, 0x89, 0xC2 }); // mov r10, r8
        // con máscaras, el bucle da n - 1 vueltas y la última va aparte
        var jz_at: usize = 0;
        if (core != null) {
            try a.bytes(&.{ 0x49, 0xFF, 0xCA }); // dec r10
            try a.bytes(&.{ 0x0F, 0x84 }); // jz last
            jz_at = a.buf.items.len;
            try a.d32(0);
        }
        const top = a.buf.items.len;
        for (code, 0..) |i, idx| {
            for (hs) |h| try emitRegIns(a, &maps[h], i, info.fused[idx], info.masked[idx]);
        }
        for (hs) |h| try emitMoves(a, &maps[h], outs);
        try a.bytes(&.{ 0x49, 0xFF, 0xCA }); // dec r10
        try a.bytes(&.{ 0x0F, 0x85 }); // jnz top
        const after: i64 = @intCast(a.buf.items.len + 4);
        try a.d32(@bitCast(@as(i32, @intCast(@as(i64, @intCast(top)) - after))));
        if (core) |cf| {
            // last: estado anterior a aux + k, una vuelta más y las máscaras
            const last = a.buf.items.len;
            std.mem.writeInt(u32, a.buf.items[jz_at..][0..4], @intCast(last - (jz_at + 4)), .little);
            const aux: u32 = @intCast(nk);
            // registros libres al final: los que no guardan estado de ninguna mitad
            var free: [3]u4 = undefined;
            var nf: usize = 0;
            for (pool) |r| {
                if (nf == 3) break;
                var busy = false;
                for (hs) |h| {
                    for (0..D) |k| {
                        if (!mem[k] and maps[h].phys[k] == r) busy = true;
                    }
                }
                if (!busy) {
                    free[nf] = r;
                    nf += 1;
                }
            }
            if (nf < 3) return error.Unsupported;
            for (hs) |h| {
                const hh: u32 = @intCast(h);
                for (0..D) |k| {
                    const kk: u32 = @intCast(k);
                    if (mem[k]) {
                        try a.vex(1, MOVUPD_LOAD, free[0], 0, R(kk, hh), null);
                        try a.vex(1, MOVUPD_STORE, free[0], 0, R(aux + kk, hh), null);
                    } else try a.vex(1, MOVUPD_STORE, maps[h].phys[k], 0, R(aux + kk, hh), null);
                }
            }
            for (code, 0..) |i, idx| {
                for (hs) |h| try emitRegIns(a, &maps[h], i, info.fused[idx], info.masked[idx]);
            }
            for (hs) |h| try emitMoves(a, &maps[h], outs);
            for (hs) |h| {
                const hh: u32 = @intCast(h);
                const tf = free[0];
                const tc = free[1];
                const tt = free[2];
                try a.vex(2, PCMPEQQ, tf, tf, .{ .reg = tf }, null); // todo unos
                try a.vex(2, PCMPEQQ, tc, tc, .{ .reg = tc }, null);
                for (0..D) |k| {
                    if (mem[k]) continue; // invariante: no cambia
                    const kk: u32 = @intCast(k);
                    try a.vex(2, PCMPEQQ, tt, maps[h].phys[k], R(aux + kk, hh), null);
                    try a.vex(1, ANDPD, tf, tf, .{ .reg = tt }, null);
                    if (cf[k]) try a.vex(1, ANDPD, tc, tc, .{ .reg = tt }, null);
                }
                try a.vex(1, MOVUPD_STORE, tf, 0, R(aux + D, hh), null);
                try a.vex(1, MOVUPD_STORE, tc, 0, R(aux + D + 1, hh), null);
            }
        }
        for (hs) |h| {
            for (0..D) |k| if (!mem[k]) try a.vex(1, MOVUPD_STORE, maps[h].phys[k], 0, R(@intCast(k), @intCast(h)), null);
        }
    }
    for (6..16) |x| try a.xmmStack(false, @intCast(x), @intCast((x - 6) * 16));
    try a.bytes(&.{ 0x48, 0x81, 0xC4 });
    try a.d32(SAVE); // add rsp, SAVE
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3); // ret
}

fn emitBatchStep(a: *Asm, code: []const Ins, ins: []const u32, outs: []const u32, is_const: []const bool, stride: u32) !void {
    const nk = is_const.len;
    if (nk > 256 or ins.len != outs.len or ins.len == 0 or ins.len > 64) return error.Unsupported;
    const D = ins.len;
    var mem_buf: [256]bool = undefined;
    const mem = mem_buf[0..nk];
    @memcpy(mem, is_const);
    var store_r: [64]u32 = undefined;
    const NOSLOT: u32 = std.math.maxInt(u32);
    for (0..D) |k| {
        const ir = ins[k];
        if (ir >= nk or outs[k] >= nk) return error.Unsupported;
        var written = false;
        for (code) |ci| {
            if (ci.d == ir) written = true;
        }
        const inv = outs[k] == ir and !written;
        if (inv) mem[ir] = true;
        store_r[k] = if (inv) NOSLOT else outs[k];
    }
    // Check if stride * nk would overflow u32 disp
    if (@as(u64, nk) * @as(u64, stride) + 64 > std.math.maxInt(i32)) return error.Unsupported;

    // Liveness slot allocation (virtual registers -> physical YMM slots)
    const NV = nk + code.len;
    var fb: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const al = fba.allocator();
    const cur = try al.alloc(u32, nk);
    @memset(cur, NOSLOT);
    const v_kind = try al.alloc(enum(u8) { input, mem, temp }, NV);
    const v_reg = try al.alloc(u32, NV); // original reg index for input/mem
    const v_last = try al.alloc(u32, NV);
    const v_uses = try al.alloc(u32, NV);
    const v_slot = try al.alloc(u32, NV);
    const v_fused = try al.alloc(bool, NV);
    @memset(v_last, 0);
    @memset(v_uses, 0);
    @memset(v_slot, NOSLOT);
    @memset(v_fused, false);

    var nv: u32 = 0;
    for (0..D) |k| {
        const ir = ins[k];
        v_kind[nv] = if (mem[ir]) .mem else .input;
        v_reg[nv] = ir;
        cur[ir] = nv;
        nv += 1;
    }
    for (0..nk) |r| {
        if (!is_const[r]) continue;
        v_kind[nv] = .mem;
        v_reg[nv] = @intCast(r);
        cur[r] = nv;
        nv += 1;
    }
    const VOp = struct { kind: @FieldType(Ins, "kind"), op: ps.Op, d: u32, a: u32, b: u32, c: u32 };
    const ops = try al.alloc(VOp, code.len);
    var no: usize = 0;
    for (code) |ci| {
        if (ci.d >= nk or ci.a >= nk or cur[ci.a] == NOSLOT) return error.Unsupported;
        const va = cur[ci.a];
        if (ci.kind == .copy) {
            cur[ci.d] = va;
            continue;
        }
        var vb: u32 = 0;
        var vc: u32 = 0;
        if (ci.kind == .bin or ci.kind == .sel) {
            if (ci.b >= nk or cur[ci.b] == NOSLOT) return error.Unsupported;
            vb = cur[ci.b];
        }
        if (ci.kind == .sel) {
            if (ci.c >= nk or cur[ci.c] == NOSLOT) return error.Unsupported;
            vc = cur[ci.c];
        }
        v_kind[nv] = .temp;
        v_reg[nv] = ci.d;
        ops[no] = .{ .kind = ci.kind, .op = ci.op, .d = nv, .a = va, .b = vb, .c = vc };
        cur[ci.d] = nv;
        nv += 1;
        no += 1;
    }
    var out_v: [64]u32 = undefined;
    for (0..D) |k| {
        if (cur[outs[k]] == NOSLOT) return error.Unsupported;
        out_v[k] = cur[outs[k]];
    }
    const END: u32 = @intCast(no);
    for (ops[0..no], 0..) |op, idx| {
        const n: usize = switch (op.kind) {
            .un => 1,
            .bin => 2,
            else => 3,
        };
        const srcs = [3]u32{ op.a, op.b, op.c };
        for (srcs[0..n]) |s| {
            v_last[s] = @intCast(idx);
            v_uses[s] += 1;
        }
    }
    for (0..D) |k| {
        if (store_r[k] != NOSLOT) {
            v_last[out_v[k]] = END;
            v_uses[out_v[k]] += 1;
        }
    }
    // Fixed registers & fused cmp+sel
    var fixed = Fixed{};
    var need_t: usize = 0;
    for (ops[0..no]) |op| {
        if (op.kind != .bin) continue;
        switch (op.op) {
            .lt, .le, .eq, .ne => {},
            else => continue,
        }
        const v = op.d;
        var ok = v_last[v] != END and v_uses[v] > 0;
        for (ops[0..no]) |j| {
            const n: usize = switch (j.kind) {
                .un => 1,
                .bin => 2,
                else => 3,
            };
            const srcs = [3]u32{ j.a, j.b, j.c };
            for (srcs[0..n], 0..) |s, si| {
                if (s == v and !(j.kind == .sel and si == 0)) ok = false;
            }
        }
        v_fused[v] = ok;
    }
    for (ops[0..no]) |op| {
        switch (op.kind) {
            .sel => if (!v_fused[op.a]) {
                fixed.zero = true;
                need_t = @max(need_t, 2);
            } else {
                need_t = @max(need_t, 1);
            },
            .un => switch (op.op) {
                .abs, .neg => fixed.sign = true,
                .sqrt => {
                    fixed.zero = true;
                    need_t = @max(need_t, 1);
                },
                .sin, .cos => {
                    fixed.sign = true;
                    fixed.zero = true;
                    need_t = @max(need_t, 3);
                },
                else => {},
            },
            .bin => switch (op.op) {
                .div => {
                    fixed.zero = true;
                    need_t = @max(need_t, 3);
                },
                .lt, .le, .eq, .ne => if (!v_fused[op.d]) {
                    fixed.one = true;
                    need_t = @max(need_t, 1);
                } else {
                    need_t = @max(need_t, 1);
                },
                else => need_t = @max(need_t, 1),
            },
            .copy => {},
        }
    }
    var pool_buf: [16]u4 = undefined;
    var np: usize = 0;
    for (0..16) |x| {
        const r: u4 = @intCast(x);
        if ((r == YSIGN and fixed.sign) or (r == YZERO and fixed.zero) or (r == YONE and fixed.one)) continue;
        pool_buf[np] = r;
        np += 1;
    }
    if (np <= need_t) return error.Unsupported;
    const avail = np - need_t;
    const pool = pool_buf[0..avail];
    var tmps = [3]u4{ 0, 0, 0 };
    for (0..need_t) |ti| tmps[ti] = pool_buf[avail + ti];

    // Assign slots with last-use freeing
    var busy = [_]bool{false} ** 16;
    for (0..nv) |v| {
        if (v_kind[v] != .input) continue;
        var found: ?usize = null;
        for (0..avail) |s| {
            if (!busy[s]) {
                found = s;
                break;
            }
        }
        const s = found orelse return error.Unsupported;
        v_slot[v] = @intCast(s);
        busy[s] = true;
    }
    for (ops[0..no], 0..) |op, idx| {
        const n: usize = switch (op.kind) {
            .un => 1,
            .bin => 2,
            else => 3,
        };
        const srcs = [3]u32{ op.a, op.b, op.c };
        for (srcs[0..n]) |s| {
            if (v_kind[s] == .mem or v_last[s] != idx) continue;
            if (v_slot[s] != NOSLOT) busy[v_slot[s]] = false;
        }
        var found: ?usize = null;
        for (0..avail) |s| {
            if (!busy[s]) {
                found = s;
                break;
            }
        }
        const s = found orelse return error.Unsupported;
        v_slot[op.d] = @intCast(s);
        if (v_uses[op.d] > 0) busy[s] = true;
    }

    const Rs = struct {
        fn at(reg: u32, h: u32, st: u32) Asm.Rm {
            return .{ .mem = .{ .base = 1, .disp = reg * st + h * 32 } };
        }
    }.at;
    const opndOf = struct {
        fn f(kind: @TypeOf(v_kind), reg: []const u32, slot: []const u32, pl: []const u4, v: u32, h: u32, st: u32) Asm.Rm {
            return if (kind[v] == .mem) Rs(reg[v], h, st) else .{ .reg = pl[slot[v]] };
        }
    }.f;
    const loadTo = struct {
        fn f(aa: *Asm, kind: @TypeOf(v_kind), reg: []const u32, slot: []const u32, pl: []const u4, v: u32, h: u32, st: u32, tmp: u4) !u4 {
            if (kind[v] != .mem) return pl[slot[v]];
            try aa.vex(1, MOVUPD_LOAD, tmp, 0, Rs(reg[v], h, st), null);
            return tmp;
        }
    }.f;

    // Prologue
    const SAVE: u32 = 10 * 16 + 8;
    try a.bytes(&.{ 0x48, 0x81, 0xEC });
    try a.d32(SAVE);
    for (6..16) |x| try a.xmmStack(true, @intCast(x), @intCast((x - 6) * 16));
    try a.bytes(&.{ 0x4D, 0x85, 0xC0 }); // test r8, r8
    try a.bytes(&.{ 0x0F, 0x84 }); // jz done
    const jz_done = a.buf.items.len;
    try a.d32(0);
    try emitFixed(a, fixed);

    const top = a.buf.items.len;
    for (0..2) |hh| {
        const h: u32 = @intCast(hh);
        for (0..nv) |v| {
            if (v_kind[v] == .input) {
                try a.vex(1, MOVUPD_LOAD, pool[v_slot[v]], 0, Rs(v_reg[v], h, stride), null);
            }
        }
        for (ops[0..no]) |op| {
            const d = pool[v_slot[op.d]];
            switch (op.kind) {
                .copy => unreachable,
                .sel => {
                    const rc = try loadTo(a, v_kind, v_reg, v_slot, pool, op.c, h, stride, tmps[0]);
                    if (v_fused[op.a]) {
                        try a.vex(3, BLENDVPD, d, rc, opndOf(v_kind, v_reg, v_slot, pool, op.b, h, stride), @as(u8, pool[v_slot[op.a]]) << 4);
                    } else {
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, op.a, h, stride, tmps[1]);
                        try a.vex(1, CMPPD, tmps[1], ra, .{ .reg = YZERO }, 4);
                        try a.vex(3, BLENDVPD, d, rc, opndOf(v_kind, v_reg, v_slot, pool, op.b, h, stride), @as(u8, tmps[1]) << 4);
                    }
                },
                .un => switch (op.op) {
                    .abs => try a.vex(1, ANDNPD, d, YSIGN, opndOf(v_kind, v_reg, v_slot, pool, op.a, h, stride), null),
                    .neg => try a.vex(1, XORPD, d, YSIGN, opndOf(v_kind, v_reg, v_slot, pool, op.a, h, stride), null),
                    .floor => try a.vex(3, ROUNDPD, d, 0, opndOf(v_kind, v_reg, v_slot, pool, op.a, h, stride), 0x09),
                    .ceiling => try a.vex(3, ROUNDPD, d, 0, opndOf(v_kind, v_reg, v_slot, pool, op.a, h, stride), 0x0A),
                    .cvi, .truncate => try a.vex(3, ROUNDPD, d, 0, opndOf(v_kind, v_reg, v_slot, pool, op.a, h, stride), 0x0B),
                    .round => {
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, op.a, h, stride, tmps[0]);
                        try a.vex(1, ADDPD, d, ra, K.at(64), null);
                        try a.vex(3, ROUNDPD, d, 0, .{ .reg = d }, 0x09);
                    },
                    .sqrt => {
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, op.a, h, stride, tmps[0]);
                        try a.vex(1, MAXPD, d, ra, .{ .reg = YZERO }, null);
                        try a.vex(1, SQRTPD, d, 0, .{ .reg = d }, null);
                    },
                    .sin, .cos => {
                        const ra = if (v_kind[op.a] == .mem) blk: {
                            try a.vex(1, MOVUPD_LOAD, d, 0, Rs(v_reg[op.a], h, stride), null);
                            break :blk d;
                        } else pool[v_slot[op.a]];
                        try emitTrig(a, d, ra, op.op == .cos, tmps[0], tmps[1], tmps[2]);
                    },
                    else => return error.Unsupported,
                },
                .bin => switch (op.op) {
                    .add, .sub, .mul => {
                        var va = op.a;
                        var vb = op.b;
                        if (op.op != .sub and v_kind[va] == .mem and v_kind[vb] != .mem) std.mem.swap(u32, &va, &vb);
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, va, h, stride, tmps[0]);
                        const opc: u8 = switch (op.op) {
                            .add => ADDPD,
                            .sub => SUBPD,
                            else => MULPD,
                        };
                        try a.vex(1, opc, d, ra, opndOf(v_kind, v_reg, v_slot, pool, vb, h, stride), null);
                    },
                    .div => {
                        const rb = try loadTo(a, v_kind, v_reg, v_slot, pool, op.b, h, stride, tmps[0]);
                        try a.vex(1, CMPPD, tmps[1], rb, .{ .reg = YZERO }, 4);
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, op.a, h, stride, tmps[2]);
                        try a.vex(1, DIVPD, d, ra, .{ .reg = rb }, null);
                        try a.vex(1, ANDPD, d, d, .{ .reg = tmps[1] }, null);
                    },
                    .lt, .le, .eq, .ne => {
                        const pred: u8 = switch (op.op) {
                            .lt => 1,
                            .le => 2,
                            .eq => 0,
                            else => 4,
                        };
                        const ra = try loadTo(a, v_kind, v_reg, v_slot, pool, op.a, h, stride, tmps[0]);
                        try a.vex(1, CMPPD, d, ra, opndOf(v_kind, v_reg, v_slot, pool, op.b, h, stride), pred);
                        if (!v_fused[op.d]) try a.vex(1, ANDPD, d, d, .{ .reg = YONE }, null);
                    },
                    else => return error.Unsupported,
                },
            }
        }
        for (0..D) |k| {
            if (store_r[k] == NOSLOT) continue;
            const ov = out_v[k];
            if (v_kind[ov] == .mem) {
                try a.vex(1, MOVUPD_LOAD, tmps[0], 0, Rs(v_reg[ov], h, stride), null);
                try a.vex(1, MOVUPD_STORE, tmps[0], 0, Rs(store_r[k], h, stride), null);
            } else {
                try a.vex(1, MOVUPD_STORE, pool[v_slot[ov]], 0, Rs(store_r[k], h, stride), null);
            }
        }
    }
    try a.bytes(&.{ 0x48, 0x83, 0xC1, 0x40 }); // add rcx, 64
    try a.bytes(&.{ 0x49, 0xFF, 0xC8 }); // dec r8
    try a.bytes(&.{ 0x0F, 0x85 }); // jnz top
    const after: i64 = @intCast(a.buf.items.len + 4);
    try a.d32(@bitCast(@as(i32, @intCast(@as(i64, @intCast(top)) - after))));

    const done_at = a.buf.items.len;
    std.mem.writeInt(u32, a.buf.items[jz_done..][0..4], @intCast(done_at - (jz_done + 4)), .little);
    for (6..16) |x| try a.xmmStack(false, @intCast(x), @intCast((x - 6) * 16));
    try a.bytes(&.{ 0x48, 0x81, 0xC4 });
    try a.d32(SAVE);
    try a.bytes(&.{ 0xC5, 0xF8, 0x77 }); // vzeroupper
    try a.byte(0xC3);
}

fn emitRegIns(a: *Asm, m: *const RegMap, i: Ins, fused: bool, masked: bool) !void {
    if (m.mem[i.d]) return error.Unsupported;
    const d = m.phys[i.d];
    switch (i.kind) {
        .copy => try a.vex(1, MOVUPD_LOAD, d, 0, m.opnd(i.a), null),
        .sel => {
            const rc = try m.inReg(a, i.c, 1);
            if (masked) {
                // la condición ya es una máscara de vcmppd
                try a.vex(3, BLENDVPD, d, rc, m.opnd(i.b), @as(u8, m.phys[i.a]) << 4);
            } else {
                // t0 = (a != 0); d = t0 ? b : c
                const ra = try m.inReg(a, i.a, 2);
                const t0 = try m.tmp(0);
                try a.vex(1, CMPPD, t0, ra, .{ .reg = YZERO }, 4); // NEQ_UQ
                try a.vex(3, BLENDVPD, d, rc, m.opnd(i.b), @as(u8, t0) << 4);
            }
        },
        .un => switch (i.op) {
            .abs => try a.vex(1, ANDNPD, d, YSIGN, m.opnd(i.a), null), // ~signo & a
            .neg => try a.vex(1, XORPD, d, YSIGN, m.opnd(i.a), null),
            .floor => try a.vex(3, ROUNDPD, d, 0, m.opnd(i.a), 0x09),
            .ceiling => try a.vex(3, ROUNDPD, d, 0, m.opnd(i.a), 0x0A),
            .cvi, .truncate => try a.vex(3, ROUNDPD, d, 0, m.opnd(i.a), 0x0B),
            .round => {
                const ra = try m.inReg(a, i.a, 2);
                try a.vex(1, ADDPD, d, ra, K.at(64), null);
                try a.vex(3, ROUNDPD, d, 0, .{ .reg = d }, 0x09);
            },
            .sqrt => {
                // max(a, 0): con NaN da 0 (el segundo operando)
                const ra = try m.inReg(a, i.a, 2);
                try a.vex(1, MAXPD, d, ra, .{ .reg = YZERO }, null);
                try a.vex(1, SQRTPD, d, 0, .{ .reg = d }, null);
            },
            .sin, .cos => {
                const t0 = try m.tmp(0);
                const t1 = try m.tmp(1);
                const t2 = try m.tmp(2);
                const ra = if (m.mem[i.a]) blk: {
                    try a.vex(1, MOVUPD_LOAD, d, 0, m.opnd(i.a), null);
                    break :blk d;
                } else m.phys[i.a];
                try emitTrig(a, d, ra, i.op == .cos, t0, t1, t2);
            },
            else => return error.Unsupported,
        },
        .bin => switch (i.op) {
            .add, .sub, .mul => {
                var x = i.a;
                var y = i.b;
                // conmutativas: el operando de memoria a la derecha (sin carga aparte)
                if (i.op != .sub and m.mem[x] and !m.mem[y]) std.mem.swap(u32, &x, &y);
                const ra = try m.inReg(a, x, 2);
                const op: u8 = switch (i.op) {
                    .add => ADDPD,
                    .sub => SUBPD,
                    else => MULPD,
                };
                try a.vex(1, op, d, ra, m.opnd(y), null);
            },
            .div => {
                // b != 0 ? a / b : 0 (la máscara antes, por si d es b)
                const rb = try m.inReg(a, i.b, 1);
                const t0 = try m.tmp(0);
                try a.vex(1, CMPPD, t0, rb, .{ .reg = YZERO }, 4);
                const ra = try m.inReg(a, i.a, 2);
                try a.vex(1, DIVPD, d, ra, .{ .reg = rb }, null);
                try a.vex(1, ANDPD, d, d, .{ .reg = t0 }, null);
            },
            .lt, .le, .eq, .ne => {
                const pred: u8 = switch (i.op) {
                    .lt => 1,
                    .le => 2,
                    .eq => 0,
                    else => 4,
                };
                const ra = try m.inReg(a, i.a, 2);
                try a.vex(1, CMPPD, d, ra, m.opnd(i.b), pred);
                if (!fused) try a.vex(1, ANDPD, d, d, .{ .reg = YONE }, null);
            },
            else => return error.Unsupported,
        },
    }
}

/// Movimiento paralelo salidas -> entradas en registros (los ciclos se rompen con temporales).
fn emitMoves(a: *Asm, m: *const RegMap, outs: []const u32) !void {
    const Mv = struct { d: u4, src_const: ?u32, s: u4 };
    var mv: [64]Mv = undefined;
    var n: usize = 0;
    for (outs, 0..) |o, k| {
        if (m.mem[k]) continue; // entrada invariante: no se mueve
        const dk = m.phys[k];
        if (m.mem[o]) {
            mv[n] = .{ .d = dk, .src_const = o, .s = 0 };
            n += 1;
        } else if (m.phys[o] != dk) {
            mv[n] = .{ .d = dk, .src_const = null, .s = m.phys[o] };
            n += 1;
        }
    }
    var ntmp: usize = 0;
    while (n > 0) {
        var pick: ?usize = null;
        for (0..n) |i| {
            var blocked = false;
            for (0..n) |j| {
                if (j != i and mv[j].src_const == null and mv[j].s == mv[i].d) blocked = true;
            }
            if (!blocked) {
                pick = i;
                break;
            }
        }
        if (pick) |i| {
            if (mv[i].src_const) |kc| {
                try a.vex(1, MOVUPD_LOAD, mv[i].d, 0, R(kc, m.h), null);
            } else {
                try a.vex(1, MOVUPD_LOAD, mv[i].d, 0, .{ .reg = mv[i].s }, null);
            }
            mv[i] = mv[n - 1];
            n -= 1;
        } else {
            // ciclo: se guarda el destino del primero en un temporal
            const t = try m.tmp(ntmp);
            ntmp += 1;
            const d0 = mv[0].d;
            try a.vex(1, MOVUPD_LOAD, t, 0, .{ .reg = d0 }, null);
            for (mv[0..n]) |*x| {
                if (x.src_const == null and x.s == d0) x.s = t;
            }
        }
    }
}
fn emitBody(a: *Asm, code: []const Ins) !void {
    for (code) |i| {
        for (0..2) |hh| {
            const h: u32 = @intCast(hh);
            switch (i.kind) {
                .copy => {
                    try a.vex(1, MOVUPD_LOAD, 0, 0, R(i.a, h), null);
                },
                .sel => {
                    // d = (a != 0) ? b : c
                    try a.vex(1, MOVUPD_LOAD, 0, 0, R(i.a, h), null);
                    try a.vex(1, CMPPD, 0, 0, .{ .reg = YZERO }, 4); // NEQ_UQ
                    try a.vex(1, MOVUPD_LOAD, 1, 0, R(i.c, h), null);
                    // ymm1 = mask ? [b] : ymm1   (is4 = ymm0)
                    try a.vex(3, BLENDVPD, 1, 1, R(i.b, h), 0 << 4);
                    try a.vex(1, MOVUPD_STORE, 1, 0, R(i.d, h), null);
                    continue;
                },
                .un => {
                    try a.vex(1, MOVUPD_LOAD, 0, 0, R(i.a, h), null);
                    switch (i.op) {
                        .abs => try a.vex(1, ANDNPD, 0, YSIGN, .{ .reg = 0 }, null), // ~signo & a
                        .neg => try a.vex(1, XORPD, 0, 0, .{ .reg = YSIGN }, null),
                        .floor => try a.vex(3, ROUNDPD, 0, 0, .{ .reg = 0 }, 0x09),
                        .ceiling => try a.vex(3, ROUNDPD, 0, 0, .{ .reg = 0 }, 0x0A),
                        .cvi, .truncate => try a.vex(3, ROUNDPD, 0, 0, .{ .reg = 0 }, 0x0B),
                        .round => {
                            try a.vex(1, ADDPD, 0, 0, K.at(64), null);
                            try a.vex(3, ROUNDPD, 0, 0, .{ .reg = 0 }, 0x09);
                        },
                        .sqrt => {
                            // @max(0, a): con NaN da 0 (el segundo operando)
                            try a.vex(1, MAXPD, 0, 0, .{ .reg = YZERO }, null);
                            try a.vex(1, SQRTPD, 0, 0, .{ .reg = 0 }, null);
                        },
                        .sin, .cos => try emitTrig(a, 0, 0, i.op == .cos, 1, 2, 6),
                        else => unreachable,
                    }
                },
                .bin => {
                    try a.vex(1, MOVUPD_LOAD, 0, 0, R(i.a, h), null);
                    switch (i.op) {
                        .add => try a.vex(1, ADDPD, 0, 0, R(i.b, h), null),
                        .sub => try a.vex(1, SUBPD, 0, 0, R(i.b, h), null),
                        .mul => try a.vex(1, MULPD, 0, 0, R(i.b, h), null),
                        .div => {
                            // b != 0 ? a / b : 0
                            try a.vex(1, MOVUPD_LOAD, 1, 0, R(i.b, h), null);
                            try a.vex(1, DIVPD, 0, 0, .{ .reg = 1 }, null);
                            try a.vex(1, CMPPD, 1, 1, .{ .reg = YZERO }, 4); // NEQ_UQ
                            try a.vex(1, ANDPD, 0, 0, .{ .reg = 1 }, null);
                        },
                        .lt, .le, .eq, .ne => {
                            const pred: u8 = switch (i.op) {
                                .lt => 1, // LT_OS
                                .le => 2, // LE_OS
                                .eq => 0, // EQ_OQ
                                else => 4, // NEQ_UQ
                            };
                            try a.vex(1, CMPPD, 0, 0, R(i.b, h), pred);
                            try a.vex(1, ANDPD, 0, 0, .{ .reg = YONE }, null);
                        },
                        else => unreachable,
                    }
                },
            }
            try a.vex(1, MOVUPD_STORE, 0, 0, R(i.d, h), null);
        }
    }
}

test {
    _ = a64;
}

test "jit igual al cálculo directo" {
    if (!enabled) return;
    const gpa = std.testing.allocator;
    // r2 = r0*r1; r3 = r2 < r0; r4 = sel(r3, r0, r1); r5 = -r4; r6 = r0 / r1; r7 = round(r0)
    const code = [_]Ins{
        .{ .kind = .bin, .op = .mul, .d = 2, .a = 0, .b = 1, .c = 0 },
        .{ .kind = .bin, .op = .lt, .d = 3, .a = 2, .b = 0, .c = 0 },
        .{ .kind = .sel, .op = .push, .d = 4, .a = 3, .b = 0, .c = 1 },
        .{ .kind = .un, .op = .neg, .d = 5, .a = 4, .b = 0, .c = 0 },
        .{ .kind = .bin, .op = .div, .d = 6, .a = 0, .b = 1, .c = 0 },
        .{ .kind = .un, .op = .round, .d = 7, .a = 0, .b = 0, .c = 0 },
        .{ .kind = .un, .op = .abs, .d = 8, .a = 5, .b = 0, .c = 0 },
        .{ .kind = .un, .op = .sqrt, .d = 9, .a = 1, .b = 0, .c = 0 },
        .{ .kind = .un, .op = .sin, .d = 10, .a = 0, .b = 0, .c = 0 },
        .{ .kind = .un, .op = .cos, .d = 11, .a = 1, .b = 0, .c = 0 },
    };
    var c = compile(gpa, &code) orelse return error.NoJit;
    defer c.deinit();
    var regs: [12][8]f64 align(64) = undefined;
    const xs = [8]f64{ 0.5, -2, 3, 0, 45.0, -135.25, 16000.37, 2.5 };
    const ys = [8]f64{ 2, 0.5, 0, 4, -1, 90.0, 0.1, -9 };
    regs[0] = xs;
    regs[1] = ys;
    c.f(@ptrCast(&regs), &KTAB);
    for (0..8) |l| {
        const x = xs[l];
        const y = ys[l];
        const m = x * y;
        const t: f64 = if (m < x) 1 else 0;
        const s = if (t != 0) x else y;
        try std.testing.expectEqual(m, regs[2][l]);
        try std.testing.expectEqual(t, regs[3][l]);
        try std.testing.expectEqual(s, regs[4][l]);
        try std.testing.expectEqual(-s, regs[5][l]);
        try std.testing.expectEqual(if (y != 0) x / y else 0, regs[6][l]);
        try std.testing.expectEqual(@floor(x + 0.5), regs[7][l]);
        try std.testing.expectEqual(@abs(-s), regs[8][l]);
        try std.testing.expectEqual(@sqrt(@max(0, y)), regs[9][l]);
        try std.testing.expectEqual(@as(u64, @bitCast(trig.deg(x, false))), @as(u64, @bitCast(regs[10][l])));
        try std.testing.expectEqual(@as(u64, @bitCast(trig.deg(y, true))), @as(u64, @bitCast(regs[11][l])));
    }
}
