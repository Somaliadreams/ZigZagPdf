//! Traductor a código máquina AArch64 (NEON) de los núcleos del compilador de PostScript.
//!
//! Mismo contrato que el traductor x86 de jit.zig: cada registro del núcleo son 8 carriles f64
//! en memoria (64 bytes en `regs`); aquí cada uno son 4 cuartos de 2 carriles (un registro V
//! .2D). Convención AAPCS64: x0 = regs, x1 = KTAB (no se usa: las constantes fijas salen de
//! inmediatos), x2 = vueltas. Solo se usan x9/x10 y v0..v31 (d8..d15 se guardan si se tocan).
//!
//! Resultado bit a bit igual al intérprete (Kernel.run de psc.zig compilado para AArch64): las
//! mismas instrucciones que LLVM elige para esas expresiones vectoriales, en el mismo orden y
//! sin fusionar (nada de FMLA): FADD/FSUB/FMUL/FDIV, FMAXNM + FSQRT (@sqrt(@max(0, a))),
//! FRINTM/FRINTP/FRINTZ, FADD 0,5 + FRINTM (round), FABS/FNEG, FCMxx + AND 1,0 (comparaciones),
//! FCMEQ #0 + BIC (división protegida) y FCMEQ #0 + BSL (selección).
//!
//! Este fichero no depende de la arquitectura en la que se compila: la generación de código
//! se puede probar en cualquier máquina (tools/a64test la ejecuta en un emulador propio y la
//! contrasta con el ensamblador de LLVM). Solo `finish` y `codeFree` tocan memoria ejecutable.
const std = @import("std");
const builtin = @import("builtin");
const jit = @import("jit.zig");
const ps = @import("ps.zig");
const Ins = jit.Ins;

pub const Error = error{ Unsupported, OutOfMemory };

/// Código generado: palabras de instrucción y, en los bucles, cuántas forman el cuerpo (de la
/// etiqueta del bucle al salto atrás, incluidos) y cuántas veces se recorre por llamada (pases).
pub const Gen = struct {
    words: []u32,
    loop_words: usize = 0,
    passes: usize = 1,
    /// cuartos (2 carriles) entrelazados en el bucle de registros
    quads: usize = 4,
    pub fn deinit(g: *Gen, gpa: std.mem.Allocator) void {
        gpa.free(g.words);
    }
};

pub fn supported(i: Ins) bool {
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

fn allSupported(code: []const Ins) bool {
    for (code) |i| if (!supported(i)) return false;
    return true;
}

// ------------------------------------------------------------------ codificación

const VR = u5;

// tres registros, .2D (Q = 1, sz = 1)
const FADD: u32 = 0x4E60D400;
const FSUB: u32 = 0x4EE0D400;
const FMUL: u32 = 0x6E60DC00;
const FDIV: u32 = 0x6E60FC00;
const FMAXNM: u32 = 0x4E60C400;
const FCMEQ: u32 = 0x4E60E400;
const FCMGE: u32 = 0x6E60E400;
const FCMGT: u32 = 0x6EE0E400;
const CMEQ2D: u32 = 0x6EE08C00; // comparación entera de 64 bits (bit a bit)
// lógicas .16B
const AND: u32 = 0x4E201C00;
const BIC: u32 = 0x4E601C00;
const ORR: u32 = 0x4EA01C00;
const BSL: u32 = 0x6E601C00; // d = d ? n : m
const BIT: u32 = 0x6EA01C00; // d = m ? n : d
const BIF: u32 = 0x6EE01C00; // d = m ? d : n
// dos registros, .2D
const FABS: u32 = 0x4EE0F800;
const FNEG: u32 = 0x6EE0F800;
const FSQRT: u32 = 0x6EE1F800;
const FRINTM: u32 = 0x4E619800;
const FRINTP: u32 = 0x4EE18800;
const FRINTZ: u32 = 0x4EE19800;
const FCMEQZ: u32 = 0x4EE0D800; // FCMEQ Vd, Vn, #0.0
// tres registros, .8H (enteros 16 bits con signo)
const ADD8H: u32 = 0x4E608400;
const MUL8H: u32 = 0x4E609C00;
const MLA8H: u32 = 0x4E609400;
const MLS8H: u32 = 0x6E609400;
const SQRDMULH8H: u32 = 0x6E60B400;
// desplazamientos .8H (immh:immb = 16 + shift para SHL, 32 - shift para SRSHR)
const SHL8H: u32 = 0x4F105400;
const SRSHR8H: u32 = 0x4F002400;
// DUP Vd.8H, Vn.H[idx]
const DUP8H_LANE: u32 = 0x4E020400;
// LDR Qt, [Xn], #16
const LDRQ_POST16: u32 = 0x3CC10400;
// inmediatos
const MOVI_ZERO: u32 = 0x6F00E400; // MOVI Vd.2D, #0
const MOVI_ONES: u32 = 0x6F07E7E0; // MOVI Vd.2D, #-1 (todo unos)
const FMOV_ONE: u32 = 0x6F03F600; // FMOV Vd.2D, #1.0
const FMOV_HALF: u32 = 0x6F03F400; // FMOV Vd.2D, #0.5
// memoria
const LDRQ: u32 = 0x3DC00000; // LDR Qt, [Xn, #imm12*16]
const STRQ: u32 = 0x3D800000;
const LDPQ: u32 = 0xAD400000; // LDP Qt1, Qt2, [Xn, #imm7*16]
const STPQ: u32 = 0xAD000000;
const LDPD: u32 = 0x6D400000; // LDP Dt1, Dt2, [Xn, #imm7*8]
const STPD: u32 = 0x6D000000;
// enteras
const SUBS1_X10: u32 = 0xF100054A; // SUBS x10, x10, #1
const SUBS1_X2: u32 = 0xF1000442; // SUBS x2, x2, #1
const MOV_X10_X2: u32 = 0xAA0203EA; // ORR x10, xzr, x2
const SUB_SP_64: u32 = 0xD10103FF; // SUB sp, sp, #64
const ADD_SP_64: u32 = 0x910103FF;
const RET: u32 = 0xD65F03C0;
const COND_EQ: u32 = 0;
const COND_NE: u32 = 1;

const Asm = struct {
    buf: std.ArrayList(u32) = .empty,
    gpa: std.mem.Allocator,
    /// desplazamiento sobre x0 que tiene ahora x9 (para registros a más de 64 KB), si se sabe
    x9: ?u64 = null,

    fn w(a: *Asm, x: u32) Error!void {
        try a.buf.append(a.gpa, x);
    }
    fn pos(a: *const Asm) usize {
        return a.buf.items.len;
    }
    fn v3(a: *Asm, base: u32, d: VR, n: VR, m: VR) Error!void {
        try a.w(base | (@as(u32, m) << 16) | (@as(u32, n) << 5) | d);
    }
    fn v2(a: *Asm, base: u32, d: VR, n: VR) Error!void {
        try a.w(base | (@as(u32, n) << 5) | d);
    }
    fn mov(a: *Asm, d: VR, n: VR) Error!void {
        if (d != n) try a.v3(ORR, d, n, n);
    }
    /// destino de un salto: lo que hubiera en x9 depende del camino
    fn label(a: *Asm) usize {
        a.x9 = null;
        return a.pos();
    }
    fn bcond(a: *Asm, cond: u32, target: usize) Error!void {
        const rel: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(a.pos()));
        if (rel < -(1 << 18) or rel >= (1 << 18)) return error.Unsupported;
        const imm: u32 = @as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x7FFFF;
        try a.w(0x54000000 | (imm << 5) | cond);
    }
    /// B.cond hacia delante: devuelve la posición para `patch`
    fn bcondFwd(a: *Asm, cond: u32) Error!usize {
        const at = a.pos();
        try a.w(0x54000000 | cond);
        return at;
    }
    fn patch(a: *Asm, at: usize, target: usize) Error!void {
        const rel: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(at));
        if (rel < -(1 << 18) or rel >= (1 << 18)) return error.Unsupported;
        const imm: u32 = @as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x7FFFF;
        a.buf.items[at] |= imm << 5;
    }

    /// base y desplazamiento para [x0 + off] (x9 = x0 + parte alta, si no cabe en 64 KB)
    fn addr(a: *Asm, off: u64) Error!struct { u5, u64 } {
        if (off < 65536) return .{ 0, off };
        const hi = off & ~@as(u64, 0xFFFF);
        if (a.x9 != hi) {
            if ((hi >> 48) != 0) return error.Unsupported;
            try a.w(0xD2A00000 | (@as(u32, @intCast((hi >> 16) & 0xFFFF)) << 5) | 9); // MOVZ x9, #, LSL 16
            if ((hi >> 32) != 0) try a.w(0xF2C00000 | (@as(u32, @intCast((hi >> 32) & 0xFFFF)) << 5) | 9); // MOVK x9, #, LSL 32
            try a.w(0x8B090009); // ADD x9, x0, x9
            a.x9 = hi;
        }
        return .{ 9, off - hi };
    }
    /// LDR/STR Qt, [x0 + off]
    fn q(a: *Asm, load: bool, t: VR, off: u64) Error!void {
        const b = try a.addr(off);
        try a.w((if (load) LDRQ else STRQ) | (@as(u32, @intCast(b[1] / 16)) << 10) | (@as(u32, b[0]) << 5) | t);
    }
    /// LDR Qt, [x1 + byte_off] (tabla de constantes KTAB)
    fn kload(a: *Asm, t: VR, byte_off: u32) Error!void {
        try a.w(LDRQ | ((byte_off / 16) << 10) | (1 << 5) | t);
    }
    /// dos cuartos seguidos: LDP/STP si llega el desplazamiento
    fn q2(a: *Asm, load: bool, t1: VR, t2: VR, off: u64) Error!void {
        if (off <= 1008) {
            try a.w((if (load) LDPQ else STPQ) | (@as(u32, @intCast(off / 16)) << 15) | (@as(u32, t2) << 10) | t1);
        } else {
            try a.q(load, t1, off);
            try a.q(load, t2, off + 16);
        }
    }
    fn saveD8(a: *Asm) Error!void {
        try a.w(SUB_SP_64);
        var r: u32 = 8;
        while (r < 16) : (r += 2) try a.w(STPD | (((r - 8) / 2 * 2) << 15) | ((r + 1) << 10) | (31 << 5) | r);
    }
    fn restoreD8(a: *Asm) Error!void {
        var r: u32 = 8;
        while (r < 16) : (r += 2) try a.w(LDPD | (((r - 8) / 2 * 2) << 15) | ((r + 1) << 10) | (31 << 5) | r);
        try a.w(ADD_SP_64);
    }
};

/// desplazamiento del cuarto `qd` del registro del núcleo `k`
fn kq(k: u32, qd: usize) u64 {
    return @as(u64, k) * 64 + qd * 16;
}

/// Registros fijos (0, 1,0 y 0,5) y el temporal para máscaras.
const Fx = struct { zero: VR = 0, one: VR = 0, half: VR = 0 };

fn emitUn(a: *Asm, fx: Fx, op: ps.Op, d: VR, x: VR) Error!void {
    switch (op) {
        .abs => try a.v2(FABS, d, x),
        .neg => try a.v2(FNEG, d, x),
        .floor => try a.v2(FRINTM, d, x),
        .ceiling => try a.v2(FRINTP, d, x),
        .cvi, .truncate => try a.v2(FRINTZ, d, x),
        .round => {
            try a.v3(FADD, d, x, fx.half);
            try a.v2(FRINTM, d, d);
        },
        .sqrt => {
            // @max(0, a): FMAXNM da el número si el otro es NaN silencioso (como LLVM)
            try a.v3(FMAXNM, d, x, fx.zero);
            try a.v2(FSQRT, d, d);
        },
        else => return error.Unsupported,
    }
}

/// sin/cos en grados (bit a bit igual que trig.vtrig para |a| < 2^45).
/// d, t0, t1, t2, tk distintos (x puede ser igual a d).
fn emitTrig(a: *Asm, fx: Fx, is_cos: bool, d: VR, x: VR, t0: VR, t1: VR, t2: VR, tk: VR) Error!void {
    const src: VR = if (is_cos) blk: {
        try a.kload(tk, 6 * 32); // 90.0
        try a.v3(FADD, d, x, tk); // ae = a + 90.0
        break :blk d;
    } else x;
    try a.kload(tk, 3 * 32); // INV180
    try a.v3(FMUL, t0, src, tk);
    try a.v3(FADD, t0, t0, fx.half);
    try a.v2(FRINTM, t0, t0); // q
    try a.kload(tk, 4 * 32); // 180.0
    try a.v3(FMUL, t1, t0, tk);
    try a.v3(FSUB, d, src, t1);
    try a.kload(tk, 5 * 32); // INV90
    try a.v3(FMUL, d, d, tk); // u
    try a.v3(FMUL, t1, d, d); // z = u * u
    try a.kload(t2, 15 * 32); // S7
    inline for (0..7) |k| {
        try a.v3(FMUL, t2, t2, t1);
        try a.kload(tk, @intCast((14 - k) * 32));
        try a.v3(FADD, t2, t2, tk);
    }
    try a.v3(FMUL, d, d, t2); // val = u * p
    try a.v3(FMUL, t1, t0, fx.half);
    try a.v2(FRINTM, t1, t1);
    try a.kload(tk, 7 * 32); // 2.0
    try a.v3(FMUL, t1, t1, tk);
    try a.v3(FSUB, t0, t0, t1); // qm
    try a.v2(FCMEQZ, t0, t0); // all-1s iff qm == 0
    try a.v2(FNEG, t2, d);
    try a.v3(BSL, t0, d, t2); // qm == 0 ? val : -val
    try a.mov(d, t0);
}

/// Binaria con d posiblemente igual a x o y; `t`: temporal para la máscara de la división.
fn emitBin(a: *Asm, fx: Fx, op: ps.Op, d: VR, x: VR, y: VR, t: VR) Error!void {
    switch (op) {
        .add => try a.v3(FADD, d, x, y),
        .sub => try a.v3(FSUB, d, x, y),
        .mul => try a.v3(FMUL, d, x, y),
        .div => {
            // y != 0 ? x / y : 0 (la máscara antes, por si d es y)
            try a.v2(FCMEQZ, t, y);
            try a.v3(FDIV, d, x, y);
            try a.v3(BIC, d, d, t);
        },
        .lt, .le, .eq, .ne => {
            try emitCmpMask(a, op, d, x, y);
            if (op == .ne) try a.v3(BIC, d, fx.one, d) else try a.v3(AND, d, d, fx.one);
        },
        else => return error.Unsupported,
    }
}

/// Máscara de comparación (todo unos si se cumple); para ne, la de eq (invertida).
fn emitCmpMask(a: *Asm, op: ps.Op, d: VR, x: VR, y: VR) Error!void {
    switch (op) {
        .lt => try a.v3(FCMGT, d, y, x),
        .le => try a.v3(FCMGE, d, y, x),
        .eq, .ne => try a.v3(FCMEQ, d, x, y),
        else => return error.Unsupported,
    }
}

// ------------------------------------------------------------------ núcleo en memoria

// operandos de 4 cuartos: a en v0..v3, b en v4..v7, c en v16..v19, temporales v20..v23
const MA: VR = 0;
const MB: VR = 4;
const MC: VR = 16;
const MT: VR = 20;
const MFX = Fx{ .zero = 28, .one = 29, .half = 30 };

fn memFixed(a: *Asm) Error!void {
    try a.w(MOVI_ZERO | MFX.zero);
    try a.w(FMOV_ONE | MFX.one);
    try a.w(FMOV_HALF | MFX.half);
}

fn memLoad(a: *Asm, r: VR, k: u32) Error!void {
    try a.q2(true, r, r + 1, kq(k, 0));
    try a.q2(true, r + 2, r + 3, kq(k, 2));
}
fn memStore(a: *Asm, r: VR, k: u32) Error!void {
    try a.q2(false, r, r + 1, kq(k, 0));
    try a.q2(false, r + 2, r + 3, kq(k, 2));
}

/// Una instrucción con operandos y resultado en memoria (los 8 carriles).
fn memIns(a: *Asm, i: Ins) Error!void {
    switch (i.kind) {
        .copy => {
            try memLoad(a, MA, i.a);
            try memStore(a, MA, i.d);
        },
        .un => {
            try memLoad(a, MA, i.a);
            for (0..4) |h| {
                const x: VR = MA + @as(VR, @intCast(h));
                if (i.op == .sin or i.op == .cos) {
                    try emitTrig(a, MFX, i.op == .cos, x, x, 24, 25, 26, 27);
                } else {
                    try emitUn(a, MFX, i.op, x, x);
                }
            }
            try memStore(a, MA, i.d);
        },
        .bin => {
            try memLoad(a, MA, i.a);
            try memLoad(a, MB, i.b);
            for (0..4) |h| {
                const hh: VR = @intCast(h);
                try emitBin(a, MFX, i.op, MA + hh, MA + hh, MB + hh, MT + hh);
            }
            try memStore(a, MA, i.d);
        },
        .sel => {
            // d = (a != 0) ? b : c  ->  t = (a == 0); t = t ? c : b
            try memLoad(a, MA, i.a);
            try memLoad(a, MB, i.b);
            try memLoad(a, MC, i.c);
            for (0..4) |h| {
                const hh: VR = @intCast(h);
                try a.v2(FCMEQZ, MT + hh, MA + hh);
                try a.v3(BSL, MT + hh, MC + hh, MB + hh);
            }
            try memStore(a, MT, i.d);
        },
    }
}

fn copyMem(a: *Asm, dst: u32, src: u32) Error!void {
    try memLoad(a, MA, src);
    try memStore(a, MA, dst);
}

/// Fn: el núcleo una vez, de memoria a memoria.
pub fn genCompile(gpa: std.mem.Allocator, code: []const Ins) Error!Gen {
    if (!allSupported(code)) return error.Unsupported;
    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    try memFixed(&a);
    for (code) |i| try memIns(&a, i);
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa) };
}

/// LoopFn en memoria: como compileLoop de x86 (temporales en nregs..nregs+D).
pub fn genLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, nregs: u32) Error!Gen {
    if (!allSupported(code)) return error.Unsupported;
    const D: u32 = @intCast(outs.len);
    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    try memFixed(&a);
    const top = a.label();
    for (code) |i| try memIns(&a, i);
    // movimiento paralelo salidas -> entradas: primero se guardan las fuentes que son entradas
    for (outs, 0..) |o, k| {
        if (o < D and o != k) try copyMem(&a, nregs + @as(u32, @intCast(k)), o);
    }
    for (outs, 0..) |o, k| {
        const kk: u32 = @intCast(k);
        if (o == kk) continue;
        try copyMem(&a, kk, if (o < D) nregs + kk else o);
    }
    try a.w(SUBS1_X2);
    try a.bcond(COND_NE, top);
    const lw = a.pos() - top;
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa), .loop_words = lw };
}

// ------------------------------------------------------------------ bucle en registros
//
// El paso se pasa a valores (SSA): cada instrucción define un valor nuevo y las copias solo
// renombran. Cada valor vive en una "casilla"; las de un cuarto forman un banco y los cuartos
// que se entrelazan usan bancos iguales (mismas casillas, registros distintos). Las entradas
// del estado tienen casilla fija (P_k); la salida que les toca se intenta calcular ya en P_k
// para que al final de la vuelta no haya movimientos. Constantes (iguales en los 8 carriles:
// psc las carga con @splat) e invariantes: en registro si caben, si no se leen de memoria en
// cada uso (lecturas independientes de la cadena de dependencias).

const NOSLOT: u16 = 0xFFFF;

const VK = enum(u8) { input, inv, konst, temp };

const Val = struct {
    kind: VK,
    k: u32 = 0, // registro del núcleo (entrada, invariante o constante)
    /// entradas e invariantes: su posición en el estado (índice en Plan.pin), que no siempre es su registro
    pos: u32 = 0,
    last: u32 = 0, // última operación que lo lee (END si es salida)
    uses: u32 = 0,
    fused: bool = false, // máscara de comparación usada solo como condición de selecciones
    neg: bool = false, // máscara invertida (ne: se guarda la de eq)
    slot: u16 = NOSLOT,
    res: bool = false, // invariante o constante en registro
    creg: VR = 0, // constante residente: registro común a todos los cuartos
};

const VOp = struct { kind: @FieldType(Ins, "kind"), op: ps.Op, d: u32, a: u32, b: u32, c: u32 };

const Plan = struct {
    vbuf: []Val, // reservas completas (para liberarlas)
    obuf: []VOp,
    vals: []Val,
    ops: []VOp,
    ov: []u32, // valor que sale por cada entrada
    pin: []u16, // casilla de cada entrada del estado (NOSLOT: invariante)
    D: u32,
    END: u32,
    // configuración
    nh: usize = 4,
    B: usize = 0,
    fx: Fx = .{},
    need: struct { zero: bool = false, one: bool = false, half: bool = false } = .{},
    tmp: [4]VR = undefined,
    nt: usize = 0,
    // casillas libres al final de la vuelta (para movimientos y máscaras)
    free_end: [32]u16 = undefined,
    nfree_end: usize = 0,
};

fn buildPlan(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, is_const: []const bool) Error!Plan {
    const nk = is_const.len;
    const D: u32 = @intCast(outs.len);
    if (D > nk) return error.Unsupported;
    for (0..D) |k| if (is_const[k]) return error.Unsupported; // las entradas no son constantes
    const vals = try gpa.alloc(Val, nk + code.len);
    errdefer gpa.free(vals);
    const ops = try gpa.alloc(VOp, code.len);
    errdefer gpa.free(ops);
    const cur = try gpa.alloc(u32, nk);
    defer gpa.free(cur);
    const ov = try gpa.alloc(u32, D);
    errdefer gpa.free(ov);
    const pin = try gpa.alloc(u16, D);
    errdefer gpa.free(pin);
    @memset(cur, NOSLOT);
    var nv: u32 = 0;
    // entradas: invariante si sale tal cual y nadie la escribe (como en x86)
    for (0..D) |k| {
        var written = false;
        for (code) |i| {
            if (i.d == k) written = true;
        }
        const inv = outs[k] == k and !written;
        vals[nv] = .{ .kind = if (inv) .inv else .input, .k = @intCast(k), .pos = @intCast(k) };
        cur[k] = nv;
        nv += 1;
    }
    for (0..nk) |k| {
        if (!is_const[k]) continue;
        vals[nv] = .{ .kind = .konst, .k = @intCast(k) };
        cur[k] = nv;
        nv += 1;
    }
    var no: usize = 0;
    for (code) |i| {
        if (i.d >= nk or i.a >= nk) return error.Unsupported;
        const va = cur[i.a];
        if (va == NOSLOT) return error.Unsupported; // lectura de un registro sin valor
        if (i.kind == .copy) {
            cur[i.d] = va;
            continue;
        }
        var vb: u32 = 0;
        var vc: u32 = 0;
        if (i.kind == .bin or i.kind == .sel) {
            if (i.b >= nk or cur[i.b] == NOSLOT) return error.Unsupported;
            vb = cur[i.b];
        }
        if (i.kind == .sel) {
            if (i.c >= nk or cur[i.c] == NOSLOT) return error.Unsupported;
            vc = cur[i.c];
        }
        vals[nv] = .{ .kind = .temp };
        ops[no] = .{ .kind = i.kind, .op = i.op, .d = nv, .a = va, .b = vb, .c = vc };
        cur[i.d] = nv;
        nv += 1;
        no += 1;
    }
    for (outs, 0..) |o, k| {
        if (o >= nk or cur[o] == NOSLOT) return error.Unsupported;
        ov[k] = cur[o];
    }
    const END: u32 = @intCast(no);
    // vida y usos
    for (ops[0..no], 0..) |op, idx| {
        const n: usize = switch (op.kind) {
            .un => 1,
            .bin => 2,
            else => 3,
        };
        const srcs = [3]u32{ op.a, op.b, op.c };
        for (srcs[0..n]) |s| {
            vals[s].last = @intCast(idx);
            vals[s].uses += 1;
        }
    }
    for (ov) |v| {
        vals[v].last = END;
        vals[v].uses += 1;
    }
    // comparaciones que solo hacen de condición de selecciones: se deja la máscara
    for (ops[0..no]) |op| {
        if (op.kind != .bin) continue;
        switch (op.op) {
            .lt, .le, .eq, .ne => {},
            else => continue,
        }
        const v = op.d;
        var ok = vals[v].last != END and vals[v].uses > 0;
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
        vals[v].fused = ok;
        vals[v].neg = ok and op.op == .ne;
    }
    return .{ .vbuf = vals, .obuf = ops, .vals = vals[0..nv], .ops = ops[0..no], .ov = ov, .pin = pin, .D = D, .END = END };
}

fn freePlan(gpa: std.mem.Allocator, p: *Plan) void {
    gpa.free(p.vbuf);
    gpa.free(p.obuf);
    gpa.free(p.ov);
    gpa.free(p.pin);
}

fn isMem(v: Val) bool {
    return v.kind == .inv or v.kind == .konst;
}

/// Temporales que necesita una operación: operandos en memoria (no residentes, distintos)
/// más la máscara de la división o de la selección sin máscara previa.
fn opTemps(p: *const Plan, op: VOp) usize {
    if (op.kind == .un and (op.op == .sin or op.op == .cos)) return 4;
    const n: usize = switch (op.kind) {
        .un => 1,
        .bin => 2,
        else => 3,
    };
    const srcs = [3]u32{ op.a, op.b, op.c };
    var cnt: usize = 0;
    for (srcs[0..n], 0..) |s, si| {
        const v = p.vals[s];
        if (!isMem(v) or v.res) continue;
        var dup = false;
        for (srcs[0..si]) |s2| {
            if (s2 == s) dup = true;
        }
        if (!dup) cnt += 1;
    }
    const mask: usize = switch (op.kind) {
        .bin => if (op.op == .div) 1 else 0,
        .sel => if (p.vals[op.a].fused) 0 else 1,
        else => 0,
    };
    return cnt + mask;
}

/// Simula la asignación de casillas en un banco de B. false si no cabe.
fn allocSlots(p: *Plan, B: usize) bool {
    if (B > 32) return false;
    var busy = [_]bool{false} ** 32;
    // casilla reservada para la salida de una entrada (otras la usan solo si no hay más)
    var resv = [_]bool{false} ** 32;
    for (p.vals) |*v| {
        if (v.kind == .temp or v.kind == .input or (isMem(v.*) and v.kind == .inv)) v.slot = NOSLOT;
    }
    var nxt: usize = 0;
    for (p.vals) |*v| {
        if (v.kind != .input) continue;
        if (nxt >= B) return false;
        v.slot = @intCast(nxt);
        p.pin[v.pos] = @intCast(nxt);
        busy[nxt] = true;
        nxt += 1;
    }
    for (p.vals) |*v| {
        if (v.kind == .inv) p.pin[v.pos] = NOSLOT;
        if (v.kind != .inv or !v.res) continue;
        if (nxt >= B) return false;
        v.slot = @intCast(nxt);
        busy[nxt] = true;
        nxt += 1;
    }
    for (p.ops, 0..) |op, idx| {
        const n: usize = switch (op.kind) {
            .un => 1,
            .bin => 2,
            else => 3,
        };
        const srcs = [3]u32{ op.a, op.b, op.c };
        var died = [3]u16{ NOSLOT, NOSLOT, NOSLOT };
        for (srcs[0..n], 0..) |s, si| {
            const v = &p.vals[s];
            if (v.kind != .temp and v.kind != .input) continue;
            if (v.last != idx or v.slot == NOSLOT or !busy[v.slot]) continue;
            busy[v.slot] = false;
            died[si] = v.slot;
            if (v.kind == .input) {
                // queda libre la casilla de la entrada: se reserva para su salida
                resv[v.slot] = true;
            }
        }
        // casilla del resultado: la de la entrada a la que sale, si está libre; en una
        // selección, la de un operando que muere (sin movimiento); si no, la primera libre
        var want: u16 = NOSLOT;
        for (p.ov, 0..) |o, k| {
            if (o != op.d or p.pin[k] == NOSLOT) continue;
            if (!busy[p.pin[k]]) {
                want = p.pin[k];
                break;
            }
        }
        if (want == NOSLOT and op.kind == .sel) {
            // preferencia: casilla de la máscara, luego b, luego c
            for ([3]usize{ 0, 1, 2 }) |si| {
                if (died[si] != NOSLOT and !busy[died[si]] and !resvFor(p, died[si], op.d)) {
                    want = died[si];
                    break;
                }
            }
        }
        if (want == NOSLOT) {
            for (0..B) |s| {
                if (!busy[s] and !resv[s]) {
                    want = @intCast(s);
                    break;
                }
            }
        }
        if (want == NOSLOT) {
            for (0..B) |s| {
                if (!busy[s]) {
                    want = @intCast(s);
                    break;
                }
            }
        }
        if (want == NOSLOT) return false;
        p.vals[op.d].slot = want;
        busy[want] = true;
        // la reserva se cumple si es la salida de esa entrada
        for (p.ov, 0..) |o, k| {
            if (o == op.d and p.pin[k] == want) resv[want] = false;
        }
        if (p.vals[op.d].uses == 0) busy[want] = false; // valor sin usos
    }
    // casillas libres al final: las que no tienen salida ni invariante
    p.nfree_end = 0;
    var occ = [_]bool{false} ** 32;
    for (p.ov) |o| {
        const v = p.vals[o];
        if ((v.kind == .temp or v.kind == .input) and v.slot != NOSLOT) occ[v.slot] = true;
    }
    for (p.vals) |v| {
        if (v.kind == .inv and v.res) occ[v.slot] = true;
    }
    for (p.pin) |s| {
        if (s != NOSLOT) occ[s] = true;
    }
    for (0..B) |s| {
        if (!occ[s]) {
            p.free_end[p.nfree_end] = @intCast(s);
            p.nfree_end += 1;
        }
    }
    return true;
}

/// ¿Está la casilla reservada para la salida de otra entrada (no la de `v`)?
fn resvFor(p: *const Plan, slot: u16, v: u32) bool {
    for (p.pin, 0..) |s, k| {
        if (s == slot and p.ov[k] != v and p.vals[p.ov[k]].kind == .temp) return true;
    }
    return false;
}

/// Busca la configuración: cuartos entrelazados (4, 2 o 1) y qué constantes e invariantes
/// van en registro. Primero 4 cuartos (cuatro cadenas de dependencias independientes).
fn configure(p: *Plan, core: bool) bool {
    // registros fijos
    for (p.ops) |op| {
        switch (op.kind) {
            .un => switch (op.op) {
                .sqrt => p.need.zero = true,
                .round => p.need.half = true,
                .sin, .cos => p.need.half = true,
                else => {},
            },
            .bin => switch (op.op) {
                .lt, .le, .eq, .ne => if (!p.vals[op.d].fused) {
                    p.need.one = true;
                },
                else => {},
            },
            else => {},
        }
    }
    const nfix: usize = @as(usize, @intFromBool(p.need.zero)) + @intFromBool(p.need.one) + @intFromBool(p.need.half);
    // candidatos a residir, por usos
    var cand: [64]u32 = undefined;
    var nc: usize = 0;
    for (p.vals, 0..) |v, i| {
        if (isMem(v) and v.uses > 0 and nc < cand.len) {
            cand[nc] = @intCast(i);
            nc += 1;
        }
    }
    const S = struct {
        fn lt(pp: *const Plan, x: u32, y: u32) bool {
            return pp.vals[x].uses > pp.vals[y].uses;
        }
    };
    std.mem.sort(u32, cand[0..nc], @as(*const Plan, p), S.lt);
    for ([_]usize{ 4, 2, 1 }) |nh| {
        for (p.vals) |*v| v.res = false;
        p.nh = nh;
        if (!tryConfig(p, nfix, core)) {
            // sin residentes puede faltar algún temporal: con todos en registro
            for (cand[0..nc]) |ci| p.vals[ci].res = true;
            if (tryConfig(p, nfix, core)) return true;
            continue;
        }
        // añadir residentes mientras quepa
        for (cand[0..nc]) |ci| {
            p.vals[ci].res = true;
            if (!tryConfig(p, nfix, core)) p.vals[ci].res = false;
        }
        return tryConfig(p, nfix, core);
    }
    return false;
}

fn tryConfig(p: *Plan, nfix: usize, core: bool) bool {
    var nt: usize = 0;
    for (p.ops) |op| nt = @max(nt, opTemps(p, op));
    if (nt > 4) return false;
    var nconst: usize = 0;
    for (p.vals) |v| {
        if (v.kind == .konst and v.res) nconst += 1;
    }
    const shared = nfix + nt + nconst;
    if (shared >= 32) return false;
    const B = (32 - shared) / p.nh;
    if (B == 0 or !allocSlots(p, B)) return false;
    // al final hacen falta: 1 registro para romper ciclos de movimientos y 3 para máscaras
    const end_need: usize = if (core) 3 else 1;
    if (nt + p.nfree_end * p.nh < end_need) return false;
    p.B = B;
    p.nt = nt;
    // registros comunes, de v31 hacia abajo
    var r: usize = 31;
    if (p.need.zero) {
        p.fx.zero = @intCast(r);
        r -= 1;
    }
    if (p.need.one) {
        p.fx.one = @intCast(r);
        r -= 1;
    }
    if (p.need.half) {
        p.fx.half = @intCast(r);
        r -= 1;
    }
    for (0..nt) |t| {
        p.tmp[t] = @intCast(r);
        r -= 1;
    }
    for (p.vals) |*v| {
        if (v.kind == .konst and v.res) {
            v.creg = @intCast(r);
            r -= 1;
        }
    }
    return true;
}

const CacheE = struct { v: u32, r: VR };

/// Emisión de un cuarto (banco h, cuarto de memoria qd).
const QCtx = struct {
    p: *const Plan,
    h: usize,
    qd: usize,
    stride: u64 = 64,

    fn slotReg(c: QCtx, s: u16) VR {
        return @intCast(c.h * c.p.B + s);
    }
    fn off(c: QCtx, k: u32) u64 {
        return @as(u64, k) * c.stride + c.qd * 16;
    }
    /// registro de un valor: los de memoria no residentes se cargan en el temporal `ti`
    fn reg(c: QCtx, a: *Asm, v: u32, ti: *usize, cache: *[3]CacheE, nc: *usize) Error!VR {
        const x = c.p.vals[v];
        switch (x.kind) {
            .temp, .input => return c.slotReg(x.slot),
            .konst => if (x.res) return x.creg,
            .inv => if (x.res) return c.slotReg(x.slot),
        }
        for (cache[0..nc.*]) |e| {
            if (e.v == v) return e.r;
        }
        if (ti.* >= c.p.nt) return error.Unsupported;
        const t = c.p.tmp[ti.*];
        ti.* += 1;
        try a.q(true, t, c.off(x.k));
        cache[nc.*] = .{ .v = v, .r = t };
        nc.* += 1;
        return t;
    }
};

fn emitRegOp(a: *Asm, c: QCtx, op: VOp) Error!void {
    const p = c.p;
    var ti: usize = 0;
    var cache: [3]CacheE = undefined;
    var nc: usize = 0;
    const dv = p.vals[op.d];
    const d = c.slotReg(dv.slot);
    switch (op.kind) {
        .copy => unreachable,
        .un => {
            if (op.op == .sin or op.op == .cos) {
                const xv = p.vals[op.a];
                const x = if (isMem(xv) and !xv.res) blk: {
                    try a.q(true, d, c.off(xv.k));
                    break :blk d;
                } else try c.reg(a, op.a, &ti, &cache, &nc);
                if (ti + 4 > p.nt) return error.Unsupported;
                try emitTrig(a, p.fx, op.op == .cos, d, x, p.tmp[ti], p.tmp[ti + 1], p.tmp[ti + 2], p.tmp[ti + 3]);
            } else {
                const x = try c.reg(a, op.a, &ti, &cache, &nc);
                try emitUn(a, p.fx, op.op, d, x);
            }
        },
        .bin => {
            const x = try c.reg(a, op.a, &ti, &cache, &nc);
            const y = try c.reg(a, op.b, &ti, &cache, &nc);
            if (dv.fused) {
                try emitCmpMask(a, op.op, d, x, y);
            } else {
                const t: VR = if (op.op == .div) blk: {
                    if (ti >= p.nt) return error.Unsupported;
                    break :blk p.tmp[ti];
                } else 0;
                try emitBin(a, p.fx, op.op, d, x, y, t);
            }
        },
        .sel => {
            const av = p.vals[op.a];
            const rm = try c.reg(a, op.a, &ti, &cache, &nc);
            const rb = try c.reg(a, op.b, &ti, &cache, &nc);
            const rc = try c.reg(a, op.c, &ti, &cache, &nc);
            if (av.fused) {
                // la condición ya es una máscara; invertida (ne), se cambian b y c
                const rt = if (av.neg) rc else rb; // donde la máscara es 1
                const rf = if (av.neg) rb else rc;
                if (rt == rf) {
                    try a.mov(d, rt);
                } else if (d == rm) {
                    try a.v3(BSL, d, rt, rf);
                } else if (d == rf) {
                    try a.v3(BIT, d, rt, rm);
                } else if (d == rt) {
                    try a.v3(BIF, d, rf, rm);
                } else {
                    try a.mov(d, rm);
                    try a.v3(BSL, d, rt, rf);
                }
            } else {
                // m = (a == 0): elige c; si no, b
                if (rb == rc) {
                    try a.mov(d, rb);
                } else if (d != rb and d != rc) {
                    try a.v2(FCMEQZ, d, rm);
                    try a.v3(BSL, d, rc, rb);
                } else {
                    if (ti >= p.nt) return error.Unsupported;
                    const t = p.tmp[ti];
                    try a.v2(FCMEQZ, t, rm);
                    if (d == rb) try a.v3(BIT, d, rc, t) else try a.v3(BIF, d, rb, t);
                }
            }
        },
    }
}

/// Movimiento paralelo de fin de vuelta (banco h): cada entrada del estado recibe su salida.
fn emitRegMoves(a: *Asm, c: QCtx, tmp: VR) Error!void {
    const p = c.p;
    const Mv = struct { d: VR, s: VR, mem: ?u32 };
    var mv: [64]Mv = undefined;
    var n: usize = 0;
    for (p.ov, 0..) |o, k| {
        if (p.pin[k] == NOSLOT) continue; // invariante: no se mueve
        const dk = c.slotReg(p.pin[k]);
        const x = p.vals[o];
        var src: Mv = .{ .d = dk, .s = 0, .mem = null };
        switch (x.kind) {
            .temp, .input => src.s = c.slotReg(x.slot),
            .konst => if (x.res) {
                src.s = x.creg;
            } else {
                src.mem = x.k;
            },
            .inv => if (x.res) {
                src.s = c.slotReg(x.slot);
            } else {
                src.mem = x.k;
            },
        }
        if (src.mem == null and src.s == dk) continue;
        if (n >= mv.len) return error.Unsupported;
        mv[n] = src;
        n += 1;
    }
    var used_tmp = false;
    while (n > 0) {
        var pick: ?usize = null;
        for (0..n) |i| {
            var blocked = false;
            for (0..n) |j| {
                if (j != i and mv[j].mem == null and mv[j].s == mv[i].d) blocked = true;
            }
            if (!blocked) {
                pick = i;
                break;
            }
        }
        if (pick) |i| {
            if (mv[i].mem) |k| try a.q(true, mv[i].d, kq(k, c.qd)) else try a.mov(mv[i].d, mv[i].s);
            mv[i] = mv[n - 1];
            n -= 1;
        } else {
            // ciclo: el destino del primero pasa al temporal
            if (used_tmp) return error.Unsupported;
            used_tmp = true;
            const d0 = mv[0].d;
            try a.mov(tmp, d0);
            for (mv[0..n]) |*x| {
                if (x.mem == null and x.s == d0) x.s = tmp;
            }
        }
    }
}

/// Registros libres al final de la vuelta (temporales y casillas sin salida de cualquier banco).
fn endRegs(p: *const Plan, out: *[3]VR) usize {
    var n: usize = 0;
    for (p.tmp[0..p.nt]) |t| {
        if (n == 3) break;
        out[n] = t;
        n += 1;
    }
    var h: usize = 0;
    while (h < p.nh and n < 3) : (h += 1) {
        for (p.free_end[0..p.nfree_end]) |s| {
            if (n == 3) break;
            out[n] = @intCast(h * p.B + s);
            n += 1;
        }
    }
    return n;
}

pub fn genRegLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, is_const: []const bool, core: ?[]const bool) Error!Gen {
    if (!allSupported(code)) return error.Unsupported;
    if (outs.len == 0 or outs.len > 64) return error.Unsupported;
    var p = try buildPlan(gpa, code, outs, is_const);
    defer freePlan(gpa, &p);
    if (!configure(&p, core != null)) return error.Unsupported;
    const D = p.D;
    const nk: u32 = @intCast(is_const.len);
    var er: [3]VR = undefined;
    if (endRegs(&p, &er) < @as(usize, if (core != null) 3 else 1)) return error.Unsupported;

    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    // ¿se tocan v8..v15? (solo la mitad baja es de quien llama, pero se guarda entera)
    var low: usize = 32;
    for (p.tmp[0..p.nt]) |t| low = @min(low, t);
    for (p.vals) |v| {
        if (v.kind == .konst and v.res) low = @min(low, v.creg);
    }
    if (p.need.zero) low = @min(low, p.fx.zero);
    if (p.need.one) low = @min(low, p.fx.one);
    if (p.need.half) low = @min(low, p.fx.half);
    const top_bank = p.nh * p.B; // casillas v0..top_bank-1
    const save = top_bank > 8 or low <= 15;
    if (save) try a.saveD8();
    if (p.need.zero) try a.w(MOVI_ZERO | p.fx.zero);
    if (p.need.one) try a.w(FMOV_ONE | p.fx.one);
    if (p.need.half) try a.w(FMOV_HALF | p.fx.half);
    for (p.vals) |v| {
        if (v.kind == .konst and v.res) try a.q(true, v.creg, kq(v.k, 0)); // igual en los 8 carriles
    }
    const passes = 4 / p.nh;
    var loop_words: usize = 0;
    for (0..passes) |g| {
        var ctx: [4]QCtx = undefined;
        for (0..p.nh) |h| ctx[h] = .{ .p = &p, .h = h, .qd = g * p.nh + h };
        const cs = ctx[0..p.nh];
        // estado e invariantes residentes del grupo
        for (cs) |c| {
            for (p.vals) |v| {
                if (v.kind == .input or (v.kind == .inv and v.res)) try a.q(true, c.slotReg(v.slot), kq(v.k, c.qd));
            }
        }
        try a.w(MOV_X10_X2);
        // con máscaras, el bucle da n - 1 vueltas y la última va aparte
        var jz_at: ?usize = null;
        if (core != null) {
            try a.w(SUBS1_X10);
            jz_at = try a.bcondFwd(COND_EQ);
        }
        const top = a.label();
        for (p.ops) |op| {
            for (cs) |c| try emitRegOp(&a, c, op);
        }
        for (cs) |c| try emitRegMoves(&a, c, er[0]);
        try a.w(SUBS1_X10);
        try a.bcond(COND_NE, top);
        if (g == 0) loop_words = a.pos() - top;
        if (core) |cf| {
            const last = a.label();
            try a.patch(jz_at.?, last);
            const aux = nk;
            // estado de antes de la última vuelta
            for (cs) |c| {
                for (0..D) |k| {
                    const kk: u32 = @intCast(k);
                    if (p.pin[k] != NOSLOT) {
                        try a.q(false, c.slotReg(p.pin[k]), kq(aux + kk, c.qd));
                    } else {
                        const v = p.vals[k]; // los invariantes son los primeros valores
                        if (v.res) {
                            try a.q(false, c.slotReg(v.slot), kq(aux + kk, c.qd));
                        } else {
                            try a.q(true, er[0], kq(kk, c.qd));
                            try a.q(false, er[0], kq(aux + kk, c.qd));
                        }
                    }
                }
            }
            for (p.ops) |op| {
                for (cs) |c| try emitRegOp(&a, c, op);
            }
            for (cs) |c| try emitRegMoves(&a, c, er[0]);
            // máscaras: ningún bit del estado / del núcleo cambió en la última vuelta
            const tf = er[0];
            const tc = er[1];
            const tt = er[2];
            for (cs) |c| {
                try a.w(MOVI_ONES | tf);
                try a.w(MOVI_ONES | tc);
                for (0..D) |k| {
                    if (p.pin[k] == NOSLOT) continue; // invariante: no cambia
                    const kk: u32 = @intCast(k);
                    try a.q(true, tt, kq(aux + kk, c.qd));
                    try a.v3(CMEQ2D, tt, c.slotReg(p.pin[k]), tt);
                    try a.v3(AND, tf, tf, tt);
                    if (cf[k]) try a.v3(AND, tc, tc, tt);
                }
                try a.q(false, tf, kq(aux + D, c.qd));
                try a.q(false, tc, kq(aux + D + 1, c.qd));
            }
        }
        for (cs) |c| {
            for (0..D) |k| {
                if (p.pin[k] != NOSLOT) try a.q(false, c.slotReg(p.pin[k]), kq(@intCast(k), c.qd));
            }
        }
    }
    if (save) try a.restoreD8();
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa), .loop_words = loop_words, .passes = passes, .quads = p.nh };
}

/// Paso del motor por lotes (sin bucle interno): x0 = R, x1 = KTAB, x2 = nch.
/// Lee entradas en `ins[k]`, escribe solo las salidas modificadas en `outs[k]` con paso `stride`.
pub fn genBatchStep(gpa: std.mem.Allocator, code: []const Ins, ins: []const u32, outs: []const u32, is_const: []const bool, stride: u64) Error!Gen {
    if (!allSupported(code)) return error.Unsupported;
    const nk = is_const.len;
    if (ins.len == 0 or ins.len != outs.len or ins.len > 64 or nk > 256) return error.Unsupported;
    const D: u32 = @intCast(ins.len);
    const vals = try gpa.alloc(Val, nk + code.len);
    errdefer gpa.free(vals);
    const ops = try gpa.alloc(VOp, code.len);
    errdefer gpa.free(ops);
    const cur = try gpa.alloc(u32, nk);
    defer gpa.free(cur);
    const ov = try gpa.alloc(u32, D);
    errdefer gpa.free(ov);
    const pin = try gpa.alloc(u16, D);
    errdefer gpa.free(pin);
    var store_r: [64]u32 = undefined;
    const NOSTORE: u32 = std.math.maxInt(u32);
    @memset(cur, NOSLOT);
    @memset(pin, NOSLOT);
    var nv: u32 = 0;
    for (0..D) |k| {
        const ir = ins[k];
        if (ir >= nk or outs[k] >= nk or is_const[ir]) return error.Unsupported;
        var written = false;
        for (code) |ci| {
            if (ci.d == ir) written = true;
        }
        const inv = outs[k] == ir and !written;
        vals[nv] = .{ .kind = if (inv) .inv else .input, .k = ir, .pos = @intCast(k) };
        cur[ir] = nv;
        nv += 1;
        store_r[k] = if (inv) NOSTORE else outs[k];
    }
    for (0..nk) |k| {
        if (!is_const[k]) continue;
        vals[nv] = .{ .kind = .konst, .k = @intCast(k) };
        cur[k] = nv;
        nv += 1;
    }
    var no: usize = 0;
    for (code) |ci| {
        if (ci.d >= nk or ci.a >= nk) return error.Unsupported;
        const va = cur[ci.a];
        if (va == NOSLOT) return error.Unsupported;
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
        vals[nv] = .{ .kind = .temp };
        ops[no] = .{ .kind = ci.kind, .op = ci.op, .d = nv, .a = va, .b = vb, .c = vc };
        cur[ci.d] = nv;
        nv += 1;
        no += 1;
    }
    for (outs, 0..) |o, k| {
        if (o >= nk or cur[o] == NOSLOT) return error.Unsupported;
        ov[k] = cur[o];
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
            vals[s].last = @intCast(idx);
            vals[s].uses += 1;
        }
    }
    for (0..D) |k| {
        if (store_r[k] != NOSTORE) {
            vals[ov[k]].last = END;
            vals[ov[k]].uses += 1;
        }
    }
    for (ops[0..no]) |op| {
        if (op.kind != .bin) continue;
        switch (op.op) {
            .lt, .le, .eq, .ne => {},
            else => continue,
        }
        const v = op.d;
        var ok = vals[v].last != END and vals[v].uses > 0;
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
        vals[v].fused = ok;
        vals[v].neg = ok and op.op == .ne;
    }
    var p = Plan{ .vbuf = vals, .obuf = ops, .vals = vals[0..nv], .ops = ops[0..no], .ov = ov, .pin = pin, .D = D, .END = END };
    defer freePlan(gpa, &p);
    if (!configure(&p, false)) return error.Unsupported;
    var er: [3]VR = undefined;
    if (endRegs(&p, &er) < 1) return error.Unsupported;

    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    var low: usize = 32;
    for (p.tmp[0..p.nt]) |t| low = @min(low, t);
    for (p.vals) |v| {
        if (v.kind == .konst and v.res) low = @min(low, v.creg);
    }
    if (p.need.zero) low = @min(low, p.fx.zero);
    if (p.need.one) low = @min(low, p.fx.one);
    if (p.need.half) low = @min(low, p.fx.half);
    const save = p.nh * p.B > 8 or low <= 15;
    if (save) try a.saveD8();
    const cbz_done = a.pos();
    try a.w(0xB4000002); // cbz x2, done
    if (p.need.zero) try a.w(MOVI_ZERO | p.fx.zero);
    if (p.need.one) try a.w(FMOV_ONE | p.fx.one);
    if (p.need.half) try a.w(FMOV_HALF | p.fx.half);
    for (p.vals) |v| {
        if (v.kind == .konst and v.res) try a.q(true, v.creg, @as(u64, v.k) * stride);
    }

    const passes = 4 / p.nh;
    const top = a.label();
    for (0..passes) |g| {
        var ctx: [4]QCtx = undefined;
        for (0..p.nh) |h| ctx[h] = .{ .p = &p, .h = h, .qd = g * p.nh + h, .stride = stride };
        const cs = ctx[0..p.nh];
        for (cs) |c| {
            for (p.vals) |v| {
                if (v.kind == .input or (v.kind == .inv and v.res)) try a.q(true, c.slotReg(v.slot), c.off(v.k));
            }
        }
        for (p.ops) |op| {
            for (cs) |c| try emitRegOp(&a, c, op);
        }
        for (cs) |c| {
            for (0..D) |k| {
                if (store_r[k] == NOSTORE) continue;
                const x = p.vals[p.ov[k]];
                const sr: VR = switch (x.kind) {
                    .temp, .input => c.slotReg(x.slot),
                    .konst => if (x.res) x.creg else blk: {
                        try a.q(true, er[0], c.off(x.k));
                        break :blk er[0];
                    },
                    .inv => if (x.res) c.slotReg(x.slot) else blk: {
                        try a.q(true, er[0], c.off(x.k));
                        break :blk er[0];
                    },
                };
                try a.q(false, sr, c.off(store_r[k]));
            }
        }
    }
    try a.w(0x91010000); // add x0, x0, #64
    a.x9 = null;
    try a.w(SUBS1_X2);
    try a.bcond(COND_NE, top);
    const loop_words = a.pos() - top;

    const done = a.label();
    {
        const rel: i64 = @as(i64, @intCast(done)) - @as(i64, @intCast(cbz_done));
        if (rel >= (1 << 18)) return error.Unsupported; // alcance de cbz
        a.buf.items[cbz_done] |= (@as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x7FFFF) << 5;
    }
    if (save) try a.restoreD8();
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa), .loop_words = loop_words, .passes = passes, .quads = p.nh };
}

/// Recurrencia modular (x, y) -> (y, (x + y^2 + k_i) mod d) en i16 centrado: 8 vectores (.8H)
/// = 64 píxeles por llamada. Firma: (x0=xy, x1=keys, x2=nrounds, x3=consts [d×8, k×8]).
pub fn genModQR(gpa: std.mem.Allocator, pow2: bool, shift_s: u5, shift_r: u5) Error!Gen {
    if (pow2 and (shift_s >= 16 or shift_r == 0 or shift_r > 16)) return error.Unsupported;
    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    const vx = [8]VR{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const vy = [8]VR{ 8, 9, 10, 11, 12, 13, 14, 15 };
    const vd: VR = 16;
    const vk2: VR = 17;
    const vkeys: VR = 18;
    const vk: VR = 19;
    const vt = [8]VR{ 20, 21, 22, 23, 24, 25, 26, 27 };

    try a.saveD8();
    // Cargar vx[0..7], vy[0..7] desde [x0] (128 bytes c/u = 64 i16) y constantes desde [x3]
    for (0..4) |i| try a.q2(true, vx[2 * i], vx[2 * i + 1], i * 32);
    for (0..4) |i| try a.q2(true, vy[2 * i], vy[2 * i + 1], 128 + i * 32);
    try a.w(LDPQ | (0 << 15) | (@as(u32, vk2) << 10) | (3 << 5) | vd); // ldp q16, q17, [x3]

    const emitRound = struct {
        fn go(aa: *Asm, cx: [8]VR, cy: [8]VR, lane: u3, p2: bool, ss: u5, sr: u5, dreg: VR, kreg: VR, ksreg: VR, kr: VR, tv: [8]VR) Error!void {
            // Lanzar camino crítico de ys primero para solapar con dup + add de cx
            if (p2) {
                for (0..8) |v| try aa.w(SHL8H | (@as(u32, ss) << 16) | (@as(u32, cy[v]) << 5) | tv[v]);
            } else {
                for (0..8) |v| try aa.v3(MUL8H, tv[v], cy[v], kreg);
            }
            try aa.w(DUP8H_LANE | (@as(u32, lane) << 18) | (@as(u32, ksreg) << 5) | kr);
            for (0..8) |v| try aa.v3(ADD8H, cx[v], cx[v], kr);
            for (0..8) |v| try aa.v3(SQRDMULH8H, tv[v], cy[v], tv[v]);
            for (0..8) |v| try aa.v3(MLA8H, cx[v], cy[v], cy[v]);
            for (0..8) |v| try aa.v3(MLS8H, cx[v], tv[v], dreg);
            if (p2) {
                const imm: u32 = 32 - @as(u32, sr);
                for (0..8) |v| try aa.w(SRSHR8H | (imm << 16) | (@as(u32, cx[v]) << 5) | tv[v]);
            } else {
                for (0..8) |v| try aa.v3(SQRDMULH8H, tv[v], cx[v], kreg);
            }
            for (0..8) |v| try aa.v3(MLS8H, cx[v], tv[v], dreg);
        }
    }.go;

    // x10 = x2 >> 3 (bloques de 8 rondas), x9 = x2 & 7 (cola)
    try a.w(0xD343FC4A); // lsr x10, x2, #3
    try a.w(0x92400849); // and x9, x2, #7
    const cbz_tail = a.pos();
    try a.w(0xB400000A); // cbz x10, tail

    const top = a.label();
    try a.w(LDRQ_POST16 | (1 << 5) | vkeys); // ldr q18, [x1], #16
    inline for (0..8) |r| {
        const cx = if (r % 2 == 0) vx else vy;
        const cy = if (r % 2 == 0) vy else vx;
        try emitRound(&a, cx, cy, @intCast(r), pow2, shift_s, shift_r, vd, vk2, vkeys, vk, vt);
    }
    try a.w(SUBS1_X10);
    try a.bcond(COND_NE, top);
    const loop_words = a.pos() - top;

    // parchear cbz x10, tail
    const tail = a.label();
    {
        const rel: i64 = @as(i64, @intCast(tail)) - @as(i64, @intCast(cbz_tail));
        a.buf.items[cbz_tail] |= (@as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x7FFFF) << 5;
    }

    // Cola de 0..7 rondas: x9 = nrounds & 7
    const cbz_even = a.pos();
    try a.w(0xB4000009); // cbz x9, store_even
    try a.w(LDRQ | (1 << 5) | vkeys); // ldr q18, [x1]
    var j_even: [4]usize = undefined;
    var n_even: usize = 0;
    var j_odd: [4]usize = undefined;
    var n_odd: usize = 0;
    inline for (0..7) |r| {
        const cx = if (r % 2 == 0) vx else vy;
        const cy = if (r % 2 == 0) vy else vx;
        try emitRound(&a, cx, cy, @intCast(r), pow2, shift_s, shift_r, vd, vk2, vkeys, vk, vt);
        try a.w(0xF1000529); // subs x9, x9, #1
        const jf = try a.bcondFwd(COND_EQ);
        if (r % 2 == 0) {
            j_odd[n_odd] = jf;
            n_odd += 1;
        } else {
            j_even[n_even] = jf;
            n_even += 1;
        }
    }
    // si llegase aquí (imposible: x9 < 8), caer en store_odd
    const store_odd = a.label();
    for (j_odd[0..n_odd]) |jf| try a.patch(jf, store_odd);
    for (0..4) |i| try a.q2(false, vy[2 * i], vy[2 * i + 1], i * 32);
    for (0..4) |i| try a.q2(false, vx[2 * i], vx[2 * i + 1], 128 + i * 32);
    const b_done = a.pos();
    try a.w(0x14000000); // b done

    const store_even = a.label();
    {
        const rel: i64 = @as(i64, @intCast(store_even)) - @as(i64, @intCast(cbz_even));
        a.buf.items[cbz_even] |= (@as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x7FFFF) << 5;
    }
    for (j_even[0..n_even]) |jf| try a.patch(jf, store_even);
    for (0..4) |i| try a.q2(false, vx[2 * i], vx[2 * i + 1], i * 32);
    for (0..4) |i| try a.q2(false, vy[2 * i], vy[2 * i + 1], 128 + i * 32);

    const done = a.label();
    {
        const rel: i64 = @as(i64, @intCast(done)) - @as(i64, @intCast(b_done));
        a.buf.items[b_done] |= @as(u32, @bitCast(@as(i32, @intCast(rel)))) & 0x03FFFFFF;
    }
    try a.restoreD8();
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa), .loop_words = loop_words, .passes = 1, .quads = 8 };
}

/// Rondas de psc.ModChain.montRounds (ver jit.compileModMont): (x0=xy, x1=claves, x2=rondas,
/// x3=constantes [d×8, d^-1×8, round(2^15/d)×8]). 64 píxeles en 8 vectores.
pub fn genModMont(gpa: std.mem.Allocator) Error!Gen {
    const AND16B: u32 = 0x4E201C00;
    const SQDMULH8H: u32 = 0x4E60B400;
    const SHSUB8H: u32 = 0x4E602400;
    var a = Asm{ .gpa = gpa };
    errdefer a.buf.deinit(gpa);
    const vd: VR = 16;
    const vq: VR = 17;
    const vr: VR = 18;
    const vkeys: VR = 19;
    const vk: VR = 20;
    const vm: VR = 21;
    const vc: VR = 22;
    try a.saveD8();
    for (0..8) |i| try a.q2(true, @intCast(2 * i), @intCast(2 * i + 1), i * 32);
    try a.w(LDPQ | (@as(u32, vq) << 10) | (3 << 5) | vd); // ldp q16, q17, [x3]
    try a.w(LDRQ | (2 << 10) | (3 << 5) | vr); // ldr q18, [x3, #32]
    try a.w(0xD342FC4A); // lsr x10, x2, #2
    const top = a.label();
    for (0..4) |q| {
        if (q % 2 == 0) try a.w(LDRQ_POST16 | (1 << 5) | vkeys); // dos rondas
        const X: u32 = if (q % 2 == 0) 0 else 8;
        const Y: u32 = 8 - X;
        for ([3]VR{ vk, vm, vc }, 0..) |rg, i| {
            const lane: u32 = @intCast((q % 2) * 4 + i);
            try a.w(DUP8H_LANE | (lane << 18) | (@as(u32, vkeys) << 5) | rg);
        }
        for (0..8) |vi| {
            const x: VR = @intCast(X + vi);
            const y: VR = @intCast(Y + vi);
            const t0: VR = @intCast(24 + 2 * (vi % 4));
            const t1: VR = t0 + 1;
            try a.v3(AND16B, t0, y, vm);
            try a.v3(ADD8H, t0, t0, vc);
            try a.v3(MUL8H, t1, y, t0);
            try a.v3(SQDMULH8H, t0, y, t0);
            try a.v3(MUL8H, t1, t1, vq);
            try a.v3(ADD8H, x, x, vk);
            try a.v3(SQDMULH8H, t1, t1, vd);
            // los dos productos dobles acaban igual: la mitad de su resta es exacta
            try a.v3(SHSUB8H, t0, t0, t1);
            try a.v3(ADD8H, x, x, t0);
            if (q >= 2) {
                try a.v3(SQRDMULH8H, t0, x, vr);
                try a.v3(MLS8H, x, t0, vd);
            }
        }
    }
    try a.w(SUBS1_X10);
    try a.bcond(COND_NE, top);
    const loop_words = a.pos() - top;
    for (0..8) |i| try a.q2(false, @intCast(2 * i), @intCast(2 * i + 1), i * 32);
    try a.restoreD8();
    try a.w(RET);
    return .{ .words = try a.buf.toOwnedSlice(gpa), .loop_words = loop_words, .passes = 1, .quads = 8 };
}

// ------------------------------------------------------------------ memoria ejecutable

const native = builtin.cpu.arch == .aarch64;
const root = @import("root");
/// El programa puede dar su propia memoria de código (arnés sin sistema operativo):
/// `pub const zpdf_jit_mem = struct { fn alloc(n) ?[]u8; fn free([]u8) void }` en la raíz.
const root_mem = native and @hasDecl(root, "zpdf_jit_mem");
/// Fuera del arnés, solo con `-Da64jit=true`: no se ha ejecutado aún en ARM real.
pub const exec_ok = native and (root_mem or (@import("build_options").a64jit and
    (builtin.os.tag == .macos or builtin.os.tag == .linux)));

/// Invalida la caché de instrucciones tras escribir código (Linux y sin sistema operativo):
/// limpia los datos hasta el punto de unificación (dc cvau), invalida las instrucciones
/// (ic ivau), dsb para esperar a ambas e isb para que este núcleo no use lo ya captado.
pub fn flushIcache(ptr: [*]const u8, len: usize) void {
    if (!native) return;
    const ctr = asm volatile ("mrs %[r], ctr_el0"
        : [r] "=r" (-> u64),
    );
    const dline = @as(usize, 4) << @intCast((ctr >> 16) & 15);
    const iline = @as(usize, 4) << @intCast(ctr & 15);
    const start = @intFromPtr(ptr);
    const end = start + len;
    var p = start & ~(dline - 1);
    while (p < end) : (p += dline) asm volatile ("dc cvau, %[a]"
        :
        : [a] "r" (p),
        : .{ .memory = true });
    asm volatile ("dsb ish" ::: .{ .memory = true });
    p = start & ~(iline - 1);
    while (p < end) : (p += iline) asm volatile ("ic ivau, %[a]"
        :
        : [a] "r" (p),
        : .{ .memory = true });
    asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
}

const darwin = struct {
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn pthread_jit_write_protect_supported_np() c_int;
    extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
};

/// Copia el código a memoria ejecutable. null si el sistema no lo permite (se usa el
/// intérprete). La región entera (páginas) queda en el slice, para codeFree.
pub fn finish(words: []const u32) ?[]u8 {
    if (!exec_ok) return null;
    const bytes = std.mem.sliceAsBytes(words);
    if (root_mem) {
        const mem = root.zpdf_jit_mem.alloc(bytes.len) orelse return null;
        @memcpy(mem[0..bytes.len], bytes);
        flushIcache(mem.ptr, bytes.len);
        return mem;
    }
    const pg = std.heap.pageSize();
    const len = std.mem.alignForward(usize, bytes.len, pg);
    const P = std.posix.PROT;
    if (builtin.os.tag == .macos) {
        // Apple Silicon: W^X por hilo. MAP_JIT da una región que este hilo alterna entre
        // escritura y ejecución (los demás hilos la siguen viendo ejecutable). Sin runtime
        // endurecido no hace falta ningún entitlement; con él, si falta allow-jit, mmap falla,
        // y con allow-jit solo se permite una región MAP_JIT (las siguientes fallarían y esos
        // núcleos se quedarían en el intérprete: correcto, pero sin JIT).
        // En una máquina virtual (p. ej. las de GitHub) no hay W^X por hilo:
        // pthread_jit_write_protect_supported_np da 0 y la región MAP_JIT es RWX sin más.
        const wx = darwin.pthread_jit_write_protect_supported_np() != 0;
        const mem = std.posix.mmap(null, len, P.READ | P.WRITE | P.EXEC, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0) catch return null;
        if (wx) darwin.pthread_jit_write_protect_np(0);
        @memcpy(mem[0..bytes.len], bytes);
        if (wx) darwin.pthread_jit_write_protect_np(1);
        darwin.sys_icache_invalidate(mem.ptr, bytes.len);
        return mem;
    }
    // Linux: escribir, pasar a solo lectura y ejecución, invalidar la caché de instrucciones
    const mem = std.posix.mmap(null, len, P.READ | P.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return null;
    @memcpy(mem[0..bytes.len], bytes);
    std.posix.mprotect(mem, P.READ | P.EXEC) catch {
        std.posix.munmap(mem);
        return null;
    };
    flushIcache(mem.ptr, bytes.len);
    return mem;
}

pub fn codeFree(mem: []u8) void {
    if (!exec_ok) return;
    if (root_mem) return root.zpdf_jit_mem.free(mem);
    std.posix.munmap(@alignCast(mem));
}

// ------------------------------------------------------------------ pruebas (cualquier máquina)

test "a64: codificación de algunas instrucciones" {
    const gpa = std.testing.allocator;
    var a = Asm{ .gpa = gpa };
    defer a.buf.deinit(gpa);
    try a.v3(FADD, 1, 2, 3); // fadd v1.2d, v2.2d, v3.2d
    try a.v2(FCMEQZ, 4, 5); // fcmeq v4.2d, v5.2d, #0.0
    try a.q(true, 7, 64 * 3 + 32); // ldr q7, [x0, #224]
    try a.q2(false, 1, 2, 16); // stp q1, q2, [x0, #16]
    try a.q(true, 3, 70000); // movz x9, #1, lsl #16; add x9, x0, x9; ldr q3, [x9, #4464]
    try std.testing.expectEqualSlices(u32, &.{ 0x4E63D441, 0x4EE0D8A4, 0x3DC03807, 0xAD008801, 0xD2A00029, 0x8B090009, 0x3DC45D23 }, a.buf.items);
}

test "a64: el paso de oraculo cabe en registros con 4 cuartos y sin movimientos" {
    const gpa = std.testing.allocator;
    const I = Ins;
    // paso de Mandelbrot tal como lo deja psc (r0, r1 invariantes; r5..r7 constantes)
    const code = [_]I{
        .{ .kind = .bin, .op = .mul, .d = 8, .a = 4, .b = 4, .c = 0 },
        .{ .kind = .bin, .op = .mul, .d = 9, .a = 3, .b = 3, .c = 0 },
        .{ .kind = .bin, .op = .add, .d = 10, .a = 8, .b = 9, .c = 0 },
        .{ .kind = .bin, .op = .lt, .d = 10, .a = 10, .b = 6, .c = 0 },
        .{ .kind = .bin, .op = .mul, .d = 11, .a = 3, .b = 4, .c = 0 },
        .{ .kind = .bin, .op = .mul, .d = 11, .a = 5, .b = 11, .c = 0 },
        .{ .kind = .bin, .op = .sub, .d = 8, .a = 9, .b = 8, .c = 0 },
        .{ .kind = .bin, .op = .add, .d = 8, .a = 0, .b = 8, .c = 0 },
        .{ .kind = .bin, .op = .add, .d = 11, .a = 1, .b = 11, .c = 0 },
        .{ .kind = .bin, .op = .add, .d = 9, .a = 2, .b = 7, .c = 0 },
        .{ .kind = .sel, .op = .push, .d = 9, .a = 10, .b = 9, .c = 2 },
        .{ .kind = .sel, .op = .push, .d = 8, .a = 10, .b = 8, .c = 3 },
        .{ .kind = .sel, .op = .push, .d = 11, .a = 10, .b = 11, .c = 4 },
    };
    const outs = [_]u32{ 0, 1, 9, 8, 11 };
    var isc = [_]bool{false} ** 12;
    for (5..8) |k| isc[k] = true;
    const core = [_]bool{ true, true, false, true, true };
    var g = try genRegLoop(gpa, &code, &outs, &isc, &core);
    defer g.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), g.quads);
    // 13 operaciones x 4 cuartos + 2 cargas de invariantes por cuarto + subs/b.ne, y ningún
    // movimiento de registros (las selecciones escriben ya en el registro del estado)
    try std.testing.expect(g.loop_words <= 13 * 4 + 8 + 2);
    for (g.words) |w| try std.testing.expect(w & 0xFFE0FC00 != ORR);
}
