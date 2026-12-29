//! Compilador de funciones PostScript (tipo 4).
//!
//! 1. Ejecución simbólica: el programa se convierte en un grafo de expresiones con nodos únicos
//!    (hash-consing), plegado de constantes y una forma normal (operandos de las operaciones
//!    conmutativas ordenados, gt/ge -> lt/le, x - c -> x + (-c), x + x -> 2x, los signos fuera
//!    de sumas y productos, condiciones sin negar...), para que dos maneras de escribir la misma
//!    cuenta den el mismo nodo. Las operaciones de pila (dup, exch, copy, index, roll)
//!    desaparecen. Un `if` sobre una condición no constante se convierte en selecciones.
//!    Solo se usan identidades exactas en f64; las que fallarían con un NaN (not (a >= b) es
//!    a < b) o con el signo del cero (-(a - b) es b - a), solo si se demuestra que no importa.
//! 2. El programa se parte en tramos que terminan en cada condicional del nivel superior. Cada
//!    tramo se ejecuta con entradas simbólicas; dos tramos que dan el mismo grafo son la misma
//!    función. La racha más larga de tramos iguales se ejecuta como un bucle.
//! 3. En el bucle, las variables se dividen en "núcleo" (las que influyen en el futuro) y
//!    "contadores" (v' = v + t(núcleo)). Si el núcleo repite exactamente su estado (bit a bit,
//!    algoritmo de Brent), el resto de pasos se calcula de golpe: los contadores avanzan
//!    q * (incremento de un periodo), solo si todo es entero y exacto en f64.
//! 4. Los grafos se evalúan como código de registros sobre vectores de 8 carriles.
//!
//! El resultado es bit a bit el del intérprete (ps.zig), salvo el signo de una salida que valga
//! cero si el programa escribe -(a - b) (ver Zeros).
const std = @import("std");
const ps = @import("ps.zig");
const Op = ps.Op;
const jit = @import("jit.zig");
const psc_nan = @import("psc_nan.zig");
const Ins = ps.Ins;

pub const W = 8;
const V = @Vector(W, f64);

var env_nomask_once = std.once(initEnvNomask);
var env_nomask_val: bool = false;
fn initEnvNomask() void {
    env_nomask_val = std.process.hasEnvVarConstant("ZPDF_NOMASK");
}
inline fn envNoMask() bool {
    env_nomask_once.call();
    return env_nomask_val;
}
const VU = @Vector(W, u64);
const MAX_STACK = 256;
const MAX_NODES = 4 << 20;
const MAX_CORE = 32;
/// altura máxima de pila para buscar el periodo en vector al terminar carriles
const PD_MAX = 16;

pub const Kind = enum(u8) { input, konst, un, bin, sel };

pub const BoolKind = enum(u8) { num, boolean, mixed };

pub const Node = struct {
    kind: Kind,
    op: Op = .push,
    bkind: BoolKind = .num,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    val: f64 = 0,
};

const Key = struct { kind: Kind, op: Op, bkind: BoolKind, a: u32, b: u32, c: u32, bits: u64 };

const Err = error{ Unsupported, OutOfMemory };

/// ¿Puede verse en el resultado el signo de un cero intermedio? Todas las operaciones de ps.op1 y
/// ps.op2 dan lo mismo con +0 y -0 (como mucho, otro cero de signo distinto; dividir por cero da
/// 0), menos atan y exp. Si el programa no las usa, -0 y +0 son intercambiables.
const Zeros = struct {
    code: []const Ins,
    same: ?bool = null,

    fn interchangeable(z: *Zeros) bool {
        if (z.same) |v| return v;
        const v = for (z.code) |ins| {
            if (ins.op == .atan or ins.op == .exp) break false;
        } else true;
        z.same = v;
        return v;
    }
};

const Builder = struct {
    gpa: std.mem.Allocator,
    zeros: ?*Zeros = null,
    /// las comparaciones que se están leyendo no ven nunca un NaN (psc_nan.zig)
    nonan: bool = false,
    nodes: std.ArrayList(Node) = .empty,
    map: std.AutoHashMapUnmanaged(Key, u32) = .empty,

    fn deinit(b: *Builder) void {
        b.nodes.deinit(b.gpa);
        b.map.deinit(b.gpa);
    }

    fn intern(b: *Builder, n: Node) Err!u32 {
        const key = Key{ .kind = n.kind, .op = n.op, .bkind = n.bkind, .a = n.a, .b = n.b, .c = n.c, .bits = @bitCast(n.val) };
        const gop = try b.map.getOrPut(b.gpa, key);
        if (gop.found_existing) return gop.value_ptr.*;
        if (b.nodes.items.len >= MAX_NODES) return error.Unsupported;
        const id: u32 = @intCast(b.nodes.items.len);
        try b.nodes.append(b.gpa, n);
        gop.value_ptr.* = id;
        return id;
    }

    fn input(b: *Builder, k: usize) Err!u32 {
        return b.intern(.{ .kind = .input, .bkind = .mixed, .a = @intCast(k) });
    }

    fn konst(b: *Builder, v: f64) Err!u32 {
        return b.intern(.{ .kind = .konst, .bkind = .num, .val = v });
    }

    fn konstBool(b: *Builder, v: bool) Err!u32 {
        return b.intern(.{ .kind = .konst, .op = .true, .bkind = .boolean, .val = if (v) 1 else 0 });
    }

    fn isK(b: *Builder, id: u32) ?f64 {
        const n = b.nodes.items[id];
        return if (n.kind == .konst) n.val else null;
    }

    fn un(b: *Builder, op_in: Op, a: u32) Err!u32 {
        const a_bk = b.nodes.items[a].bkind;
        const op: Op = if (op_in == .not) switch (a_bk) {
            .boolean => .not_boolean,
            .num => .not,
            .mixed => return error.Unsupported,
        } else op_in;
        if (b.isK(a)) |va| {
            return if (op == .not_boolean) b.konstBool(va == 0) else b.konst(ps.op1(op, va));
        }
        if (op == .cvr) return if (a_bk == .num) a else error.Unsupported;
        const n = b.nodes.items[a];
        switch (op) {
            .neg => {
                if (n.kind == .un and n.op == .neg and b.nodes.items[n.a].bkind == .num) return n.a;
                if (n.kind == .bin) switch (n.op) {
                    // -(x·k) = x·(-k)
                    .mul => {
                        if (b.isK(n.b)) |k| return b.bin(.mul, n.a, try b.konst(-k));
                        if (b.isK(n.a)) |k| return b.bin(.mul, n.b, try b.konst(-k));
                    },
                    // -(x - y) = y - x, salvo que da -0 en vez de +0 cuando x = y
                    .sub => if (b.zerosSame()) return b.bin(.sub, n.b, n.a),
                    .add => if (b.zerosSame()) {
                        if (b.isK(n.b)) |k| return b.bin(.sub, try b.konst(-k), n.a);
                        if (b.isK(n.a)) |k| return b.bin(.sub, try b.konst(-k), n.b);
                    },
                    else => {},
                };
            },
            // |-x| = |x|, ||x|| = |x|
            .abs => if (n.kind == .un) {
                if (n.op == .abs) return a;
                if (n.op == .neg) return b.un(.abs, n.a);
            },
            .not_boolean => {
                if (n.kind == .un and n.op == .not_boolean) return n.a;
                if (n.kind == .bin) switch (n.op) {
                    .eq => return b.bin(.ne, n.a, n.b),
                    .ne => return b.bin(.eq, n.a, n.b),
                    .lt => if (b.nonan) return b.bin(.le, n.b, n.a),
                    .le => if (b.nonan) return b.bin(.lt, n.b, n.a),
                    else => {},
                };
            },
            else => {},
        }
        return b.intern(.{ .kind = .un, .op = op, .bkind = if (op == .not_boolean) .boolean else .num, .a = a });
    }

    fn zerosSame(b: *Builder) bool {
        return if (b.zeros) |z| z.interchangeable() else false;
    }

    /// ¿Es un booleano de PostScript (true/false, comparación o combinación lógica de booleanos)? En O(1).
    fn isBool(b: *const Builder, id: u32) bool {
        return b.nodes.items[id].bkind == .boolean;
    }

    /// El operando de un cambio de signo.
    fn negated(b: *const Builder, id: u32) ?u32 {
        const n = b.nodes.items[id];
        return if (n.kind == .un and n.op == .neg) n.a else null;
    }

    fn bin(b: *Builder, op0: Op, a0: u32, b0: u32) Err!u32 {
        var op = op0;
        var x = a0;
        var y = b0;
        if (b.isK(x)) |vx| if (b.isK(y)) |vy| {
            const rv = ps.op2(op, vx, vy);
            const res_bool = switch (op) {
                .eq, .ne, .gt, .ge, .lt, .le => true,
                .@"and", .@"or", .xor => b.isBool(x) and b.isBool(y),
                else => false,
            };
            return if (res_bool) b.konstBool(rv != 0) else b.konst(rv);
        };
        switch (op) {
            .gt => {
                op = .lt;
                std.mem.swap(u32, &x, &y);
            },
            .ge => {
                op = .le;
                std.mem.swap(u32, &x, &y);
            },
            .sub => if (b.isK(y)) |vy| {
                op = .add;
                y = try b.konst(-vy);
            } else if (b.negated(y)) |q| {
                op = .add; // x - (-q)
                y = q;
            },
            // dividir por una potencia de dos es multiplicar por su inversa (que es exacta)
            .div => if (b.isK(y)) |vy| {
                const inv = 1 / vy;
                if (std.math.isNormal(vy) and std.math.isNormal(inv) and std.math.frexp(@abs(vy)).significand == 0.5) {
                    op = .mul;
                    y = try b.konst(inv);
                }
            },
            else => {},
        }
        if (op == .mul) {
            if (b.isK(x) != null) std.mem.swap(u32, &x, &y);
            if (b.isK(y)) |v| {
                if (v == 1 and b.nodes.items[x].bkind == .num) return x;
                if (v == -1) return b.un(.neg, x);
                if (b.negated(x)) |q| return b.bin(.mul, q, try b.konst(-v));
            } else if (b.negated(x)) |p| {
                if (b.negated(y)) |q| return b.bin(.mul, p, q);
                return b.un(.neg, try b.bin(.mul, p, y));
            } else if (b.negated(y)) |q| return b.un(.neg, try b.bin(.mul, x, q));
        }
        if (op == .mul and x == y) {
            const n = b.nodes.items[x];
            if (n.kind == .un and n.op == .abs) return b.bin(.mul, n.a, n.a); // |x|·|x| = x·x
        }
        if (op == .add) {
            if (b.isK(x) != null) std.mem.swap(u32, &x, &y);
            if (x == y) return b.bin(.mul, x, try b.konst(2));
            if (b.isK(y)) |v| {
                // x + (-0) = x; x + 0 también, salvo con x = -0
                if (v == 0 and (std.math.signbit(v) or b.zerosSame()) and b.nodes.items[x].bkind == .num) return x;
            } else if (b.negated(y)) |q| {
                return b.bin(.sub, x, q);
            } else if (b.negated(x)) |p| return b.bin(.sub, y, p);
        }
        switch (op) {
            .add, .mul, .eq, .ne, .@"and", .@"or", .xor => if (x > y) std.mem.swap(u32, &x, &y),
            else => {},
        }
        const bk: BoolKind = switch (op) {
            .lt, .le, .eq, .ne => .boolean,
            .@"and", .@"or", .xor => blk_bk: {
                const bx = b.nodes.items[x].bkind;
                const by = b.nodes.items[y].bkind;
                if (bx == .boolean and by == .boolean) break :blk_bk .boolean;
                if (bx == .num and by == .num) break :blk_bk .num;
                break :blk_bk .mixed;
            },
            else => .num,
        };
        return b.intern(.{ .kind = .bin, .op = op, .bkind = bk, .a = x, .b = y });
    }

    fn sel(b: *Builder, c: u32, t: u32, e: u32) Err!u32 {
        if (t == e) return t;
        if (b.isK(c)) |v| return if (v != 0) t else e;
        // condiciones sin negar: con las ramas cambiadas es la misma selección
        const n = b.nodes.items[c];
        if (n.kind == .un and n.op == .not_boolean) return b.sel(n.a, e, t);
        if (n.kind == .bin) switch (n.op) {
            .ne => return b.sel(try b.bin(.eq, n.a, n.b), e, t),
            .le => if (b.nonan) return b.sel(try b.bin(.lt, n.b, n.a), e, t),
            else => {},
        };
        const bk: BoolKind = if (b.nodes.items[t].bkind == b.nodes.items[e].bkind) b.nodes.items[t].bkind else .mixed;
        return b.intern(.{ .kind = .sel, .bkind = bk, .a = c, .b = t, .c = e });
    }

    fn stackOperand(b: *Builder, st: *std.ArrayList(u32)) Err!i64 {
        const id = st.pop() orelse return error.Unsupported;
        const v = b.isK(id) orelse return error.Unsupported;
        return ps.toInt(v);
    }

    /// Ejecución simbólica de code[lo..hi) sobre la pila `st`.
    fn exec(b: *Builder, code: []const Ins, lo: usize, hi: usize, st: *std.ArrayList(u32)) Err!void {
        const gpa = b.gpa;
        var pc = lo;
        while (pc < hi) {
            const ins = code[pc];
            switch (ins.op) {
                .push => {
                    if (st.items.len >= MAX_STACK) return error.Unsupported;
                    try st.append(gpa, try b.konst(ins.val));
                },
                .jz => {
                    const cnd = st.pop() orelse return error.Unsupported;
                    const t: usize = @intFromFloat(ins.val);
                    const is_else = ins.end != 0;
                    const then_end = if (is_else) t - 1 else t;
                    const end: usize = if (is_else) ins.end else t;
                    if (t <= pc or end > hi or then_end < pc + 1) return error.Unsupported;
                    if (b.isK(cnd)) |v| {
                        if (v != 0) {
                            try b.exec(code, pc + 1, then_end, st);
                        } else if (is_else) try b.exec(code, t, end, st);
                    } else {
                        var s2 = try st.clone(gpa);
                        defer s2.deinit(gpa);
                        try b.exec(code, pc + 1, then_end, st);
                        if (is_else) try b.exec(code, t, end, &s2);
                        if (st.items.len != s2.items.len) return error.Unsupported;
                        for (st.items, s2.items) |*x, y| x.* = try b.sel(cnd, x.*, y);
                    }
                    pc = end;
                    continue;
                },
                .true => {
                    if (st.items.len >= MAX_STACK) return error.Unsupported;
                    try st.append(gpa, try b.konstBool(true));
                },
                .false => {
                    if (st.items.len >= MAX_STACK) return error.Unsupported;
                    try st.append(gpa, try b.konstBool(false));
                },
                .jmp, .@"if", .ifelse => return error.Unsupported,
                .dup => {
                    const n = st.items.len;
                    if (n < 1 or n >= MAX_STACK) return error.Unsupported;
                    try st.append(gpa, st.items[n - 1]);
                },
                .exch => {
                    const n = st.items.len;
                    if (n < 2) return error.Unsupported;
                    std.mem.swap(u32, &st.items[n - 1], &st.items[n - 2]);
                },
                .pop => _ = st.pop() orelse return error.Unsupported,
                .copy => {
                    const k = try b.stackOperand(st);
                    const n = st.items.len;
                    if (k < 0 or k > n or n + @as(usize, @intCast(k)) > MAX_STACK) return error.Unsupported;
                    const kk: usize = @intCast(k);
                    for (0..kk) |i| try st.append(gpa, st.items[n - kk + i]);
                },
                .index => {
                    const k = try b.stackOperand(st);
                    const n = st.items.len;
                    if (k < 0 or @as(usize, @intCast(k)) + 1 > n) return error.Unsupported;
                    try st.append(gpa, st.items[n - 1 - @as(usize, @intCast(k))]);
                },
                .roll => {
                    const j = try b.stackOperand(st);
                    const k = try b.stackOperand(st);
                    const n = st.items.len;
                    if (k < 0 or k > n) return error.Unsupported;
                    if (k > 0) {
                        const kk: usize = @intCast(k);
                        const s = st.items[n - kk .. n];
                        const jj: usize = @intCast(@mod(j, k));
                        std.mem.rotate(u32, s, kk - jj);
                    }
                },
                else => {
                    if (ps.isUnary(ins.op)) {
                        const a = st.pop() orelse return error.Unsupported;
                        try st.append(gpa, try b.un(ins.op, a));
                    } else if (ps.isBinary(ins.op)) {
                        const y = st.pop() orelse return error.Unsupported;
                        const x = st.pop() orelse return error.Unsupported;
                        try st.append(gpa, try b.bin(ins.op, x, y));
                    } else return error.Unsupported;
                },
            }
            pc += 1;
        }
    }

    fn inputs(b: *Builder, st: *std.ArrayList(u32), n: usize) Err!void {
        st.clearRetainingCapacity();
        for (0..n) |k| try st.append(b.gpa, try b.input(k));
    }
};

/// Grafo de code[lo..hi) con `d` entradas (para psc_nan). La memoria es de `al`.
pub fn segGraph(al: std.mem.Allocator, code: []const Ins, lo: usize, hi: usize, d: usize, max_nodes: usize) Err!struct { nodes: []Node, outs: []u32 } {
    if (hi - lo > 2 * max_nodes or d > MAX_STACK) return error.Unsupported;
    var b = Builder{ .gpa = al };
    var st: std.ArrayList(u32) = .empty;
    try b.inputs(&st, d);
    try b.exec(code, lo, hi, &st);
    if (b.nodes.items.len > max_nodes) return error.Unsupported;
    return .{ .nodes = b.nodes.items, .outs = st.items };
}

/// Los tramos del programa y lo que se sabe de cada uno, para ejecutar trozos de varios.
const Segs = struct {
    code: []const Ins,
    bounds: []const usize,
    psegs: []const ps.Seg, // los mismos límites, o vacío
    nonan: []const bool, // por clase
    zeros: *Zeros,

    fn builder(sg: *const Segs, gpa: std.mem.Allocator) Builder {
        return .{ .gpa = gpa, .zeros = sg.zeros };
    }

    fn noNan(sg: *const Segs, si: usize) bool {
        return sg.nonan.len > 0 and sg.nonan[sg.psegs[si].id];
    }

    /// Builder.exec de code[lo..hi), que empieza y acaba en límites de tramo (o del programa).
    fn exec(sg: *const Segs, b: *Builder, lo0: usize, hi: usize, st: *std.ArrayList(u32)) Err!void {
        var lo = lo0;
        defer b.nonan = false;
        if (sg.nonan.len > 0) {
            const cmp = struct {
                fn f(x: usize, y: usize) std.math.Order {
                    return std.math.order(x, y);
                }
            }.f;
            var si = std.sort.upperBound(usize, sg.bounds, lo, cmp);
            while (si < sg.bounds.len and sg.bounds[si] <= hi) : (si += 1) {
                b.nonan = sg.noNan(si);
                try b.exec(sg.code, lo, sg.bounds[si], st);
                lo = sg.bounds[si];
            }
            b.nonan = false;
        }
        try b.exec(sg.code, lo, hi, st);
    }
};

// ------------------------------------------------------------------ operaciones enteras en vector
//
// Las de ps.op2 sobre valores enteros (mod, idiv, and, or, xor) sin pasar carril a carril por la
// vía escalar. Dan bit a bit lo mismo que ps.op2: si algún carril se sale del tramo en el que el
// atajo es exacto, todo el vector va por la vía escalar.

/// 2^53: por debajo, todo entero de f64 es exacto y también los productos y restas de abajo.
const EXACT: f64 = 9007199254740992.0;

/// ps.op2 carril a carril.
inline fn scalarBin(comptime L: usize, op: Op, a: @Vector(L, f64), b: @Vector(L, f64)) @Vector(L, f64) {
    var r: @Vector(L, f64) = undefined;
    inline for (0..L) |l| r[l] = ps.op2(op, a[l], b[l]);
    return r;
}

/// `r` (>= 0 o -0) con el signo de `s`: fmod da el signo del dividendo, también en el cero.
inline fn withSign(comptime L: usize, r: @Vector(L, f64), s: @Vector(L, f64)) @Vector(L, f64) {
    const UL = @Vector(L, u64);
    const sign: UL = @splat(1 << 63);
    return @bitCast(@as(UL, @bitCast(r)) | (@as(UL, @bitCast(s)) & sign));
}

/// mod: @rem de los truncados. Con |a| < 2^53 y 1 <= |b| < 2^53 el cociente redondeado no
/// llega al entero siguiente (el error es menor que 1/|b|), así que trunc(x / y) es exacto y
/// x - q * y también.
inline fn vmod(comptime L: usize, a: @Vector(L, f64), b: @Vector(L, f64)) @Vector(L, f64) {
    const VL = @Vector(L, f64);
    const ta = @trunc(a);
    const x = @abs(ta);
    const y = @abs(@trunc(b));
    const lim: VL = @splat(EXACT);
    if (!(@reduce(.And, x < lim) and @reduce(.And, y >= @as(VL, @splat(1))) and @reduce(.And, y < lim)))
        return scalarBin(L, .mod, a, b);
    const q = @trunc(x / y);
    return withSign(L, x - q * y, ta);
}

/// mod por una constante y (1 <= y < 2^52, ya sin signo ni decimales) con su inverso: sin
/// división. Con |a| < 2^51 el cociente aproximado se equivoca como mucho en 1 (error relativo
/// de 2^-52 sobre un cociente < 2^51) y se corrige; todo lo demás es exacto (< 2^53).
inline fn vmodK(comptime L: usize, a: @Vector(L, f64), y: @Vector(L, f64), inv: @Vector(L, f64)) ?@Vector(L, f64) {
    const VL = @Vector(L, f64);
    const zero: VL = @splat(0);
    const ta = @trunc(a);
    const x = @abs(ta);
    if (!@reduce(.And, x < @as(VL, @splat(EXACT / 4)))) return null;
    var r = x - @trunc(x * inv) * y;
    r = @select(f64, r < zero, r + y, r);
    r = @select(f64, r >= y, r - y, r);
    return withSign(L, r, ta);
}

/// and, or, xor: los truncados a enteros de 64 bits. Con |a|, |b| < 2^51, sumar 1,5 * 2^52 deja
/// el entero en los bits bajos de la mantisa (y se deshace igual); el resultado sigue en ese tramo.
inline fn vbits(comptime L: usize, comptime op: Op, a: @Vector(L, f64), b: @Vector(L, f64)) @Vector(L, f64) {
    const VL = @Vector(L, f64);
    const IL = @Vector(L, i64);
    const ta = @trunc(a);
    const tb = @trunc(b);
    const lim: VL = @splat(EXACT / 4);
    if (!(@reduce(.And, @abs(ta) < lim) and @reduce(.And, @abs(tb) < lim))) return scalarBin(L, op, a, b);
    const M: VL = @splat(6755399441055744.0); // 1,5 * 2^52
    const mb: IL = @bitCast(M);
    const ia = @as(IL, @bitCast(ta + M)) - mb;
    const ib = @as(IL, @bitCast(tb + M)) - mb;
    const r = switch (op) {
        .@"and" => ia & ib,
        .@"or" => ia | ib,
        .xor => ia ^ ib,
        else => unreachable,
    };
    return @as(VL, @bitCast(r + mb)) - M;
}

/// Binaria en vector, bit a bit igual que ps.op2 (las que no tienen versión, carril a carril).
inline fn vbin(comptime L: usize, op: Op, a: @Vector(L, f64), b: @Vector(L, f64)) @Vector(L, f64) {
    const VL = @Vector(L, f64);
    const zero: VL = @splat(0);
    const one: VL = @splat(1);
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => @select(f64, b != zero, a / b, zero),
        .lt => @select(f64, a < b, one, zero),
        .le => @select(f64, a <= b, one, zero),
        .eq => @select(f64, a == b, one, zero),
        .ne => @select(f64, a != b, one, zero),
        .idiv => blk: {
            const tb = @trunc(b);
            break :blk @select(f64, tb != zero, @trunc(@trunc(a) / tb), zero);
        },
        .mod => vmod(L, a, b),
        .@"and" => vbits(L, .@"and", a, b),
        .@"or" => vbits(L, .@"or", a, b),
        .xor => vbits(L, .xor, a, b),
        else => scalarBin(L, op, a, b),
    };
}

// ------------------------------------------------------------------ código de registros

const KIns = struct { kind: Kind, op: Op, d: u32, a: u32, b: u32, c: u32 };
const KConst = struct { reg: u32, v: f64 };

pub const Kernel = struct {
    nin: u32,
    nregs: u32,
    consts: []KConst,
    code: []KIns,
    outs: []u32,
    native: ?jit.Code = null, // el mismo código en máquina (8 carriles)
    /// el mismo código para el motor en línea (runLine), si es largo y no hay código nativo:
    /// instrucciones, registros (las constantes no ocupan) y registros de las salidas
    line: []PIns = &.{},
    lregs: u32 = 0,
    louts: []u32 = &.{},
    /// dominio de las entradas que supuso buildLine (las enteras dependen de él)
    ldom: []f64 = &.{},
    /// el paso en bucle (LOOP_K vueltas por llamada, salidas -> entradas), si se pudo traducir
    native_loop: ?jit.Code = null,
    /// el bucle nativo deja en regs[loop_aux + k] el estado de antes de su última vuelta y en
    /// loop_aux + D, loop_aux + D + 1 las máscaras de estado / núcleo sin cambios (jit.zig)
    loop_aux: ?u32 = null,

    fn deinit(k: *Kernel, gpa: std.mem.Allocator) void {
        if (k.native) |*n| n.deinit();
        if (k.native_loop) |*n| n.deinit();
        gpa.free(k.line);
        gpa.free(k.louts);
        gpa.free(k.ldom);
        gpa.free(k.consts);
        gpa.free(k.code);
        gpa.free(k.outs);
    }

    fn loadConsts(k: *const Kernel, comptime L: usize, regs: []@Vector(L, f64)) void {
        for (k.consts) |c| regs[c.reg] = @splat(c.v);
    }

    fn run(k: *const Kernel, comptime L: usize, regs: []@Vector(L, f64)) void {
        if (L == W) {
            if (k.native) |n| {
                n.f(@ptrCast(@alignCast(regs.ptr)), &jit.KTAB);
                return;
            }
        }
        const VL = @Vector(L, f64);
        const zero: VL = @splat(0);
        for (k.code) |i| {
            const a = regs[i.a];
            regs[i.d] = switch (i.kind) {
                .sel => @select(f64, a != zero, regs[i.b], regs[i.c]),
                .un => switch (i.op) {
                    .abs => @abs(a),
                    .neg => -a,
                    .floor => @floor(a),
                    .ceiling => @ceil(a),
                    .cvi, .truncate => @trunc(a),
                    .round => @floor(a + @as(VL, @splat(0.5))),
                    .sqrt => @sqrt(@max(zero, a)),
                    .sin => vtrig(L, a, false),
                    .cos => vtrig(L, a, true),
                    else => blk: {
                        var r: VL = undefined;
                        inline for (0..L) |l| r[l] = ps.op1(i.op, a[l]);
                        break :blk r;
                    },
                },
                .bin => vbin(L, i.op, a, regs[i.b]),
                .input, .konst => a,
            };
        }
    }
};

/// Traduce los nodos alcanzables desde `outs` a código de registros, reutilizando registros
/// en cuanto un valor deja de usarse.
fn jitIns(gpa: std.mem.Allocator, code: []const KIns) Err![]jit.Ins {
    const ji = try gpa.alloc(jit.Ins, code.len);
    for (code, ji) |ci, *o| {
        o.* = .{ .kind = switch (ci.kind) {
            .un => .un,
            .bin => .bin,
            .sel => .sel,
            else => .copy,
        }, .op = ci.op, .d = ci.d, .a = ci.a, .b = ci.b, .c = ci.c };
    }
    return ji;
}

/// Pasos por llamada del bucle nativo.
const LOOP_K = 16;
/// ventana de la segunda tortuga (detección de ciclos cortos)
const WIN2 = 64;
/// pasos por llamada cuando todos los carriles activos llevan al menos LOOP_OLD pasos
const LOOP_K_BIG = 64;
const LOOP_OLD = 32;

fn selfCheckLoop(gpa: std.mem.Allocator, k: *const Kernel, nat: jit.Code) bool {
    const D = k.outs.len;
    const regs_a = gpa.alloc(V, k.nregs) catch return false;
    defer gpa.free(regs_a);
    const regs_b = gpa.alloc(V, k.nregs) catch return false;
    defer gpa.free(regs_b);
    const saved = gpa.alloc(V, D) catch return false;
    defer gpa.free(saved);
    k.loadConsts(W, regs_a);
    k.loadConsts(W, regs_b);
    const xs = [8]f64{ -1.7, -0.5, 0.0, 0.3, 1.2, 45.0, -135.25, 16000.37 };
    for (0..D) |reg| {
        var v: V = undefined;
        for (0..W) |l| v[l] = xs[(l + reg) % 8] * (if (reg % 2 == 0) @as(f64, 1.0) else 0.25);
        regs_a[reg] = v;
        regs_b[reg] = v;
    }
    const lf: jit.LoopFn = @ptrCast(nat.f);
    lf(@ptrCast(@alignCast(regs_a.ptr)), &jit.KTAB, 3);
    // Referencia directa sin k.native
    var ref_k = k.*;
    ref_k.native = null;
    for (0..3) |_| {
        ref_k.run(W, regs_b);
        for (0..D) |i| saved[i] = regs_b[k.outs[i]];
        for (0..D) |i| regs_b[i] = saved[i];
    }
    for (0..D) |i| {
        for (0..W) |l| {
            const a = regs_a[i][l];
            const b = regs_b[i][l];
            if (std.math.isNan(a) and std.math.isNan(b)) continue;
            if (@as(u64, @bitCast(a)) != @as(u64, @bitCast(b))) return false;
        }
    }
    return true;
}

fn hasTrig(code: []const KIns) bool {
    for (code) |ci| {
        if (ci.kind == .un and (ci.op == .sin or ci.op == .cos)) return true;
    }
    return false;
}

/// Traduce el paso a un bucle nativo (registros temporales tras los del núcleo).
fn selfCheckBatch(gpa: std.mem.Allocator, k: *const Kernel, prog: []const PIns, ins: []const u32, nat: jit.Code) bool {
    const nch: usize = 5;
    const ra = gpa.alignedAlloc(V, .@"64", k.nregs * NCS) catch return false;
    defer gpa.free(ra);
    const rb = gpa.alignedAlloc(V, .@"64", k.nregs * NCS) catch return false;
    defer gpa.free(rb);
    for (ra) |*v| v.* = @splat(0);
    for (rb) |*v| v.* = @splat(0);
    for (k.consts) |kc| {
        for (0..NC) |q| {
            ra[kc.reg * NCS + q] = @splat(kc.v);
            rb[kc.reg * NCS + q] = @splat(kc.v);
        }
    }
    const xs = [8]f64{ -1.7, -0.5, 0.0, 0.3, 1.2, 45.0, -135.25, 16000.37 };
    for (ins, 0..) |ir, di| {
        for (0..nch) |q| {
            var v: V = undefined;
            for (0..W) |l| v[l] = xs[(l + di + q) % 8] * (if (di % 2 == 0) @as(f64, 1.0) else 0.25);
            ra[ir * NCS + q] = v;
            rb[ir * NCS + q] = v;
        }
    }
    const bf: jit.LoopFn = @ptrCast(nat.f);
    bf(@ptrCast(@alignCast(ra.ptr)), &jit.KTAB, 0);
    bf(@ptrCast(@alignCast(ra.ptr)), &jit.KTAB, nch);
    runPairs(prog, rb.ptr, nch);
    for (0..k.outs.len) |j| {
        const or_ = k.outs[j];
        for (0..nch) |q| {
            for (0..W) |l| {
                const a = ra[or_ * NCS + q][l];
                const b = rb[or_ * NCS + q][l];
                if (std.math.isNan(a) and std.math.isNan(b)) continue;
                if (@as(u64, @bitCast(a)) != @as(u64, @bitCast(b))) return false;
            }
        }
    }
    for (ins) |ir| {
        for (0..nch) |q| {
            for (0..W) |l| {
                const a = ra[ir * NCS + q][l];
                const b = rb[ir * NCS + q][l];
                if (std.math.isNan(a) and std.math.isNan(b)) continue;
                if (@as(u64, @bitCast(a)) != @as(u64, @bitCast(b))) return false;
            }
        }
    }
    return true;
}

fn compileBatchOne(gpa: std.mem.Allocator, k: *const Kernel, prog: []const PIns, ins: []const u32) ?jit.Code {
    if (k.code.len == 0 or prog.len == 0) return null;
    const ji = jitIns(gpa, k.code) catch return null;
    defer gpa.free(ji);
    const isc = gpa.alloc(bool, k.nregs) catch return null;
    defer gpa.free(isc);
    @memset(isc, false);
    for (k.consts) |kc| isc[kc.reg] = true;
    var nat = jit.compileBatchStep(gpa, ji, ins, k.outs, isc, NCS * 64) orelse return null;
    if (selfCheckBatch(gpa, k, prog, ins, nat)) return nat;
    nat.deinit();
    return null;
}

fn compilePhaseBatch(gpa: std.mem.Allocator, ph: *Phase) void {
    if (!jit.enabled or W != 8 or std.process.hasEnvVarConstant("ZPDF_NOJIT")) return;
    if (ph.depth > 64) return;
    var ins1: [64]u32 = undefined;
    for (0..ph.depth) |k| ins1[k] = @intCast(k);
    ph.batch_nat = compileBatchOne(gpa, &ph.step, ph.prog, ins1[0..ph.depth]);
    if (ph.step2) |*sk| {
        if (ph.batch_nat != null) {
            ph.batch_nat2 = compileBatchOne(gpa, sk, ph.prog2, ph.step.outs[0..ph.depth]);
            if (ph.batch_nat2 == null) {
                ph.batch_nat.?.deinit();
                ph.batch_nat = null;
            }
        }
    }
}

fn addLoop(gpa: std.mem.Allocator, k: *Kernel, core: ?[]const bool) Err!void {
    if (!jit.enabled or W != 8 or k.code.len == 0 or k.native == null or std.process.hasEnvVarConstant("ZPDF_NOJIT")) return;
    if (k.outs.len != k.nin or hasTrig(k.code)) return;
    const ji = try jitIns(gpa, k.code);
    defer gpa.free(ji);
    const base_nregs = k.nregs;
    // primero con los registros en ymm; si no caben, en memoria
    const isc = try gpa.alloc(bool, k.nregs);
    defer gpa.free(isc);
    @memset(isc, false);
    for (k.consts) |kc| isc[kc.reg] = true;
    if (!std.process.hasEnvVarConstant("ZPDF_NOREGJIT")) {
        if (core) |cf| {
            if (jit.compileRegLoop(gpa, ji, k.outs, isc, cf)) |nat| {
                k.loop_aux = k.nregs;
                k.nregs += @intCast(k.outs.len + 2);
                if (selfCheckLoop(gpa, k, nat)) {
                    k.native_loop = nat;
                    return;
                }
                var bad = nat;
                bad.deinit();
                k.loop_aux = null;
                k.nregs = base_nregs;
            }
        }
        if (jit.compileRegLoop(gpa, ji, k.outs, isc, null)) |nat| {
            if (selfCheckLoop(gpa, k, nat)) {
                k.native_loop = nat;
                return;
            }
            var bad = nat;
            bad.deinit();
        }
    }
    if (jit.compileLoop(gpa, ji, k.outs, k.nregs)) |nat| {
        k.nregs += @intCast(k.outs.len);
        if (selfCheckLoop(gpa, k, nat)) {
            k.native_loop = nat;
        } else {
            var bad = nat;
            bad.deinit();
            k.nregs = base_nregs;
        }
    }
}

fn buildKernel(gpa: std.mem.Allocator, b: *Builder, nin: usize, outs: []const u32) Err!Kernel {
    return buildKernelEx(gpa, b, nin, outs, false);
}

/// Con keep_in, los registros de entrada no se reutilizan: tras run siguen teniendo el estado de
/// antes del paso (el bucle sin código nativo compara con él sin copiarlo).
fn buildKernelEx(gpa: std.mem.Allocator, b: *Builder, nin: usize, outs: []const u32, keep_in: bool) Err!Kernel {
    return buildKernelOpt(gpa, b, nin, outs, keep_in, std.math.maxInt(usize));
}

/// buildKernelEx que solo traduce a código nativo los núcleos de menos de `max_native`
/// instrucciones.
fn buildKernelOpt(gpa: std.mem.Allocator, b: *Builder, nin: usize, outs: []const u32, keep_in: bool, max_native: usize) Err!Kernel {
    const nodes = b.nodes.items;
    const nn = nodes.len;
    const reach = try gpa.alloc(bool, nn);
    defer gpa.free(reach);
    @memset(reach, false);
    for (outs) |o| reach[o] = true;
    var i = nn;
    while (i > 0) {
        i -= 1;
        if (!reach[i]) continue;
        const n = nodes[i];
        switch (n.kind) {
            .un => reach[n.a] = true,
            .bin => {
                reach[n.a] = true;
                reach[n.b] = true;
            },
            .sel => {
                reach[n.a] = true;
                reach[n.b] = true;
                reach[n.c] = true;
            },
            else => {},
        }
    }
    const NONE = std.math.maxInt(u32);
    const last = try gpa.alloc(u32, nn);
    defer gpa.free(last);
    @memset(last, 0);
    for (nodes, 0..) |n, id| {
        if (!reach[id]) continue;
        const u: u32 = @intCast(id);
        switch (n.kind) {
            .un => last[n.a] = u,
            .bin => {
                last[n.a] = u;
                last[n.b] = u;
            },
            .sel => {
                last[n.a] = u;
                last[n.b] = u;
                last[n.c] = u;
            },
            else => {},
        }
    }
    for (outs) |o| last[o] = NONE;

    const reg = try gpa.alloc(u32, nn);
    defer gpa.free(reg);
    var consts: std.ArrayList(KConst) = .empty;
    errdefer consts.deinit(gpa);
    var code: std.ArrayList(KIns) = .empty;
    errdefer code.deinit(gpa);
    var free: std.ArrayList(u32) = .empty;
    defer free.deinit(gpa);
    var nregs: u32 = @intCast(nin);
    // entradas y constantes primero (registros fijos)
    for (nodes, 0..) |n, id| {
        if (!reach[id]) continue;
        switch (n.kind) {
            .input => {
                if (n.a >= nin) return error.Unsupported;
                reg[id] = n.a;
            },
            .konst => {
                reg[id] = nregs;
                try consts.append(gpa, .{ .reg = nregs, .v = n.val });
                nregs += 1;
            },
            else => {},
        }
    }
    for (nodes, 0..) |n, id| {
        if (!reach[id]) continue;
        if (n.kind == .input or n.kind == .konst) continue;
        const u: u32 = @intCast(id);
        // liberar operandos que mueren aquí (las constantes nunca)
        const ops = [3]u32{ n.a, n.b, n.c };
        const cnt: usize = switch (n.kind) {
            .un => 1,
            .bin => 2,
            else => 3,
        };
        for (ops[0..cnt], 0..) |o, j| {
            if (last[o] != u or nodes[o].kind == .konst or (keep_in and nodes[o].kind == .input)) continue;
            var dup = false;
            for (ops[0..j]) |p| {
                if (p == o) dup = true;
            }
            if (!dup) try free.append(gpa, reg[o]);
        }
        const d = free.pop() orelse blk: {
            nregs += 1;
            break :blk nregs - 1;
        };
        reg[id] = d;
        try code.append(gpa, .{ .kind = n.kind, .op = n.op, .d = d, .a = reg[n.a], .b = if (cnt >= 2) reg[n.b] else 0, .c = if (cnt >= 3) reg[n.c] else 0 });
        if (last[id] == 0) try free.append(gpa, d); // valor sin usos (no debería pasar)
    }
    const kouts = try gpa.alloc(u32, outs.len);
    for (outs, 0..) |o, j| kouts[j] = reg[o];
    var native: ?jit.Code = null;
    if (jit.enabled and W == 8 and code.items.len > 0 and code.items.len < max_native and !hasTrig(code.items) and !std.process.hasEnvVarConstant("ZPDF_NOJIT")) {
        const ji = try jitIns(gpa, code.items);
        defer gpa.free(ji);
        native = jit.compile(gpa, ji);
    }
    return .{
        .nin = @intCast(nin),
        .nregs = @max(nregs, 1),
        .consts = try consts.toOwnedSlice(gpa),
        .code = try code.toOwnedSlice(gpa),
        .outs = kouts,
        .native = native,
    };
}

const vtrig = @import("trig.zig").vtrig;

// ------------------------------------------------------------------ motor en línea

/// Núcleos sin bucle (prefijo, sufijo, código entre bucles) de al menos LINE_MIN instrucciones
/// sin código nativo van por el motor en línea; de LINE_NATIVE_MAX en adelante ni se traducen:
/// el código no cabría en las cachés y se leería entero cada W puntos.
const LINE_MIN = 256;
const LINE_NATIVE_MAX = 16384;
const LINE_MAX_REGS = 256;

/// buildKernel para los núcleos sin bucle: con el motor en línea si es largo. `dom`: el dominio
/// de las entradas, si se sabe (solo el prefijo: sus entradas son las de la función).
fn buildKernelLine(gpa: std.mem.Allocator, b: *Builder, nin: usize, outs: []const u32, dom: ?[]const f64) Err!Kernel {
    var k = try buildKernelOpt(gpa, b, nin, outs, false, LINE_NATIVE_MAX);
    errdefer k.deinit(gpa);
    if (k.native == null and k.code.len >= LINE_MIN) {
        try buildLine(gpa, b, nin, outs, &k, dom);
        // con muchos valores vivos a la vez, los registros de LNB carriles no caben en las
        // cachés: mejor el núcleo de W carriles
        if (k.lregs > LINE_MAX_REGS) {
            gpa.free(k.line);
            gpa.free(k.louts);
            gpa.free(k.ldom);
            k.line = &.{};
            k.louts = &.{};
            k.ldom = &.{};
        }
    }
    return k;
}

// ------------------------------------------------------------------ tramos de valores

/// Lo que se sabe de un valor en todos los puntos: está en [lo, hi]; int: es entero; nz: puede
/// ser -0; fin: nunca es infinito ni NaN. Los extremos salen de las mismas operaciones de f64
/// que el valor (redondear es monótono), así que valen exactamente.
pub const Rng = struct {
    lo: f64 = -std.math.inf(f64),
    hi: f64 = std.math.inf(f64),
    int: bool = false,
    nz: bool = true,
    fin: bool = false,
};
const I32M: f64 = 2147483647;
/// más que cualquier i64 (las operaciones de bits saturan a i64)
const BIG: f64 = 9.3e18;
/// enteros que caben exactos en f32 (mod por constante en carriles enteros)
const F24: f64 = 16777216;

/// ¿Puede ir en un carril i32? Entero, finito, sin -0 (un i32 no lo distingue) y en rango.
fn capable(r: Rng) bool {
    return r.fin and r.int and !r.nz and r.lo >= -I32M and r.hi <= I32M;
}

/// ¿Puede valer +0? (el tramo lo contiene)
fn hasZero(r: Rng) bool {
    return r.lo <= 0 and r.hi >= 0;
}

fn mk(lo: f64, hi: f64, int: bool, nz: bool) Rng {
    const fin = std.math.isFinite(lo) and std.math.isFinite(hi);
    if (!fin) return .{ .int = int, .nz = nz };
    return .{ .lo = lo, .hi = hi, .int = int, .nz = nz, .fin = true };
}

/// Entero con signo de 64 bits (toInt satura): finito, sin -0.
const RBITS: Rng = .{ .lo = -BIG, .hi = BIG, .int = true, .nz = false, .fin = true };

pub fn rangeOf(nodes: []const Node, rg: []const Rng, id: usize, dom: ?[]const f64) Rng {
    const n = nodes[id];
    switch (n.kind) {
        .input => {
            const d = dom orelse return .{};
            if (2 * n.a + 1 >= d.len) return .{};
            if (!std.math.isFinite(d[2 * n.a]) or !std.math.isFinite(d[2 * n.a + 1])) return .{};
            const lo = @min(d[2 * n.a], d[2 * n.a + 1]);
            const hi = @max(d[2 * n.a], d[2 * n.a + 1]);
            // el recorte puede dar -0 si el tramo toca el cero
            return mk(lo, hi, false, hasZero(.{ .lo = lo, .hi = hi }));
        },
        .konst => {
            const v = n.val;
            if (!std.math.isFinite(v)) return .{};
            return .{ .lo = v, .hi = v, .int = v == @trunc(v), .nz = @as(u64, @bitCast(v)) == @as(u64, @bitCast(@as(f64, -0.0))), .fin = true };
        },
        .sel => {
            const t = rg[n.b];
            const e = rg[n.c];
            if (!t.fin or !e.fin) return .{ .int = t.int and e.int };
            return mk(@min(t.lo, e.lo), @max(t.hi, e.hi), t.int and e.int, t.nz or e.nz);
        },
        .un => {
            const a = rg[n.a];
            switch (n.op) {
                .not => return RBITS,
                .not_boolean => return mk(0, 1, true, false),
                .abs => {
                    if (!a.fin) return .{};
                    const m = @max(@abs(a.lo), @abs(a.hi));
                    return mk(if (hasZero(a)) 0 else @min(@abs(a.lo), @abs(a.hi)), m, a.int, false);
                },
                .neg => {
                    if (!a.fin) return .{};
                    return mk(-a.hi, -a.lo, a.int, hasZero(a));
                },
                .floor, .ceiling, .cvi, .truncate, .round => {
                    if (!a.fin) return .{};
                    // -0: trunc y ceiling de (-1, 0), y el -0 que ya hubiera (round nunca)
                    const nz = switch (n.op) {
                        .round => false,
                        .floor => a.nz,
                        else => a.nz or (a.lo < 0 and a.hi > -1),
                    };
                    return mk(ps.op1(n.op, a.lo), ps.op1(n.op, a.hi), true, nz);
                },
                .sin, .cos => {
                    if (!a.fin) return .{};
                    return mk(-1, 1, false, true);
                },
                else => return .{},
            }
        },
        .bin => {
            const a = rg[n.a];
            const b = rg[n.b];
            switch (n.op) {
                .lt, .le, .eq, .ne, .gt, .ge => return .{ .lo = 0, .hi = 1, .int = true, .nz = false, .fin = true },
                .@"and", .@"or", .xor => {
                    if (!a.fin or !b.fin) return RBITS;
                    // los truncados, como mucho una unidad más lejos del cero
                    const m = @max(@max(@abs(a.lo), @abs(a.hi)), @max(@abs(b.lo), @abs(b.hi))) + 1;
                    if (m >= BIG / 4) return RBITS;
                    // la potencia de dos por encima: el resultado no tiene bits más altos
                    var p: f64 = 1;
                    while (p <= m) p *= 2;
                    if (a.lo >= 0 and b.lo >= 0) {
                        if (n.op == .@"and") return mk(0, @min(a.hi, b.hi), true, false);
                        return mk(0, p - 1, true, false);
                    }
                    return mk(-p, p - 1, true, false);
                },
                .bitshift => return RBITS,
                else => {},
            }
            if (!a.fin or !b.fin) return .{};
            switch (n.op) {
                .add => return mk(a.lo + b.lo, a.hi + b.hi, a.int and b.int, a.nz and b.nz),
                .sub => return mk(a.lo - b.hi, a.hi - b.lo, a.int and b.int, a.nz and hasZero(b)),
                .mul => {
                    if (n.a == n.b) {
                        const s = @max(a.lo * a.lo, a.hi * a.hi);
                        return mk(if (hasZero(a)) 0 else @min(a.lo * a.lo, a.hi * a.hi), s, a.int, false);
                    }
                    const p = [4]f64{ a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi };
                    // -0: un producto nulo (o que se queda en cero sin ser enteros) con signo negativo
                    const zero = hasZero(a) or hasZero(b) or a.nz or b.nz or !(a.int and b.int);
                    const neg = a.lo < 0 or a.nz or b.lo < 0 or b.nz;
                    return mk(@min(@min(p[0], p[1]), @min(p[2], p[3])), @max(@max(p[0], p[1]), @max(p[2], p[3])), a.int and b.int, zero and neg);
                },
                .div => {
                    if (!(b.lo > 0 or b.hi < 0)) return .{};
                    const p = [4]f64{ a.lo / b.lo, a.lo / b.hi, a.hi / b.lo, a.hi / b.hi };
                    return mk(@min(@min(p[0], p[1]), @min(p[2], p[3])), @max(@max(p[0], p[1]), @max(p[2], p[3])), false, true);
                },
                .idiv, .mod => {
                    // |resultado| <= |trunc(a)| (y en mod, < |trunc(b)|); con trunc(b) = 0, 0.
                    // Signo: el de a en mod; en idiv, el de a por el de b
                    var m = @max(@abs(@trunc(a.lo)), @abs(@trunc(a.hi)));
                    if (n.op == .mod) m = @min(m, @max(@max(@abs(@trunc(b.lo)), @abs(@trunc(b.hi))) - 1, 0));
                    const apos = a.lo >= 0 and !a.nz;
                    if (n.op == .mod) return mk(if (a.lo <= -1) -m else 0, if (a.hi >= 1) m else 0, true, !apos);
                    const bpos = b.lo >= 0 and !b.nz;
                    if (apos and bpos) return mk(0, m, true, false);
                    return mk(-m, m, true, true);
                },
                .atan => return mk(0, 360, false, true),
                else => return .{},
            }
        },
    }
}

/// Operaciones en carriles i32 del motor en línea (con el operando constante como en PBIN)
const IBIN = [_]Op{ .add, .sub, .mul, .@"and", .@"or", .xor };

/// ¿Se calcula el nodo en enteros? Si su valor cabe (capable), la operación tiene versión
/// entera y sus operandos también caben. Sumas y productos solo si ya llega algún entero: si
/// no, convertir los operandos cuesta más que la operación.
fn wantInt(nodes: []const Node, rg: []const Rng, isI: []const bool, id: usize) bool {
    const n = nodes[id];
    if (n.kind != .bin or !capable(rg[id])) return false;
    const ka = nodes[n.a].kind == .konst;
    const kb = nodes[n.b].kind == .konst;
    switch (n.op) {
        .add, .sub, .mul, .@"and", .@"or", .xor => {
            if (!capable(rg[n.a]) or !capable(rg[n.b]) or (ka and kb)) return false;
            if (n.op == .add or n.op == .sub or n.op == .mul) return isI[n.a] or isI[n.b];
            return true;
        },
        .mod => {
            if (!kb or ka) return false;
            const y = @abs(@trunc(nodes[n.b].val));
            const a = rg[n.a];
            return y >= 1 and y < F24 and capable(a) and a.lo >= 0 and a.hi < F24;
        },
        else => return false,
    }
}

/// Traduce los nodos alcanzables desde `outs` a instrucciones del motor por lotes (PIns,
/// sueltas) para runLine.
/// - Las constantes no tienen registro (un programa largo puede tener miles, y en el motor cada
///   registro son NB carriles): van como el operando constante de la instrucción y, si hay otra
///   (sel con dos), se pone antes en un registro temporal.
/// - Con el dominio de las entradas, los valores enteros que caben en i32 (rangeOf) se calculan
///   en carriles enteros: el mismo valor exacto que en f64, con la mitad de bytes y operaciones
///   más baratas (mod sin división). Cada valor tiene su registro en su tipo y, si otra
///   instrucción lo lee en el otro, una copia convertida (exacta) que se hace la primera vez.
fn buildLine(gpa: std.mem.Allocator, b: *Builder, nin: usize, outs: []const u32, k: *Kernel, dom: ?[]const f64) Err!void {
    const nodes = b.nodes.items;
    const nn = nodes.len;
    const reach = try gpa.alloc(bool, nn);
    defer gpa.free(reach);
    @memset(reach, false);
    for (outs) |o| reach[o] = true;
    var i = nn;
    while (i > 0) {
        i -= 1;
        if (!reach[i]) continue;
        const n = nodes[i];
        switch (n.kind) {
            .un => reach[n.a] = true,
            .bin => {
                reach[n.a] = true;
                reach[n.b] = true;
            },
            .sel => {
                reach[n.a] = true;
                reach[n.b] = true;
                reach[n.c] = true;
            },
            else => {},
        }
    }
    // tramos y tipo (entero o no) de cada valor
    const rg = try gpa.alloc(Rng, nn);
    defer gpa.free(rg);
    const isI = try gpa.alloc(bool, nn);
    defer gpa.free(isI);
    for (0..nn) |id| {
        rg[id] = if (reach[id]) rangeOf(nodes, rg, id, dom) else .{};
        isI[id] = reach[id] and dom != null and wantInt(nodes, rg, isI, id);
    }
    // último uso de cada valor en cada tipo (lastF, lastI; NONE: salida, no se libera). La
    // copia en el otro tipo se hace en su primer uso: ahí el original tiene que seguir vivo.
    const NONE = std.math.maxInt(u32);
    const lastF = try gpa.alloc(u32, nn);
    defer gpa.free(lastF);
    const lastI = try gpa.alloc(u32, nn);
    defer gpa.free(lastI);
    @memset(lastF, 0);
    @memset(lastI, 0);
    {
        const conv = try gpa.alloc(bool, nn); // ¿ya tiene copia en el otro tipo?
        defer gpa.free(conv);
        @memset(conv, false);
        for (nodes, 0..) |n, id| {
            if (!reach[id]) continue;
            const u: u32 = @intCast(id);
            const ops = [3]u32{ n.a, n.b, n.c };
            const cnt: usize = switch (n.kind) {
                .un => 1,
                .bin => 2,
                .sel => 3,
                else => 0,
            };
            for (ops[0..cnt]) |o| {
                if (nodes[o].kind == .konst) continue;
                if (isI[id]) lastI[o] = u else lastF[o] = u;
                // la copia se hace aquí: el original tiene que llegar hasta aquí
                if (isI[o] != isI[id] and !conv[o]) {
                    conv[o] = true;
                    if (isI[o]) lastI[o] = u else lastF[o] = u;
                }
            }
        }
    }
    for (outs) |o| {
        lastF[o] = NONE;
        lastI[o] = NONE;
    }
    const reg = try gpa.alloc(u32, nn); // registro en su tipo
    defer gpa.free(reg);
    const twin = try gpa.alloc(u32, nn); // copia en el otro tipo (NONE: aún no)
    defer gpa.free(twin);
    @memset(twin, NONE);
    var free: std.ArrayList(u32) = .empty;
    defer free.deinit(gpa);
    var code: std.ArrayList(PIns) = .empty;
    errdefer code.deinit(gpa);
    var nregs: u32 = @intCast(nin);
    // temporales de las constantes que no caben como operando: números provisionales (TMP + j)
    // que al final pasan detrás de los demás registros
    const TMP: u32 = NONE - 8;
    var ntmp: u32 = 0;
    const alloc = struct {
        fn f(fr: *std.ArrayList(u32), nr: *u32) u32 {
            return fr.pop() orelse blk: {
                nr.* += 1;
                break :blk nr.* - 1;
            };
        }
    }.f;
    for (nodes, 0..) |n, id| {
        if (!reach[id]) continue;
        switch (n.kind) {
            .input => {
                if (n.a >= nin) return error.Unsupported;
                reg[id] = n.a;
            },
            .konst => {},
            else => {
                const u: u32 = @intCast(id);
                const cnt: usize = switch (n.kind) {
                    .un => 1,
                    .bin => 2,
                    else => 3,
                };
                const ops = [3]u32{ n.a, n.b, n.c };
                const ti = isI[id];
                // copias al tipo de esta instrucción que aún no estén hechas
                for (ops[0..cnt]) |o| {
                    if (nodes[o].kind == .konst or isI[o] == ti or twin[o] != NONE) continue;
                    twin[o] = alloc(&free, &nregs);
                    try code.append(gpa, .{ .fop = @intCast((if (ti) P_F2I else P_I2F) * NK), .d = twin[o], .a = reg[o], .b = 0 });
                }
                var p: PIns = .{ .fop = 0, .op = n.op, .d = 0, .a = 0, .b = 0 };
                // clase y operandos que pueden ser la constante (como en buildPairs)
                var cpos: [3]bool = .{ false, false, false };
                if (ti) {
                    if (n.op == .mod) {
                        p.fop = P_IMODK * NK;
                        cpos = .{ false, true, false };
                    } else {
                        p.fop = @intCast((P_IB + opIndex(&IBIN, n.op).?) * NK);
                        cpos = .{ true, true, false };
                    }
                } else switch (n.kind) {
                    .bin => if (opIndex(&PBIN, n.op)) |oi| {
                        p.fop = @intCast(oi * NK);
                        cpos = .{ true, true, false };
                    } else {
                        p.fop = PBIN.len * NK;
                    },
                    .un => p.fop = @intCast((P_UN + (opIndex(&PUN, if (n.op == .cvi) .truncate else n.op) orelse PUN.len)) * NK),
                    else => {
                        p.fop = P_SEL * NK;
                        cpos = .{ true, true, true };
                    },
                }
                var r3: [3]u32 = .{ 0, 0, 0 };
                var used_k = false;
                var tj: u32 = 0;
                for (ops[0..cnt], 0..) |o, j| {
                    if (nodes[o].kind != .konst) {
                        r3[j] = if (isI[o] == ti) reg[o] else twin[o];
                        continue;
                    }
                    if (cpos[j] and !used_k) {
                        used_k = true;
                        p.fop += @intCast(j + 1);
                        p.k = nodes[o].val;
                        continue;
                    }
                    // otra constante (solo en las de f64: wantInt no deja dos): a un temporal
                    if (ti) return error.Unsupported;
                    try code.append(gpa, .{ .fop = P_MOV * NK + 1, .k = nodes[o].val, .d = TMP + tj, .a = 0, .b = 0 });
                    r3[j] = TMP + tj;
                    tj += 1;
                }
                ntmp = @max(ntmp, tj);
                // b igual que a: una sola carga (si ninguna es constante)
                if (n.kind == .bin and cpos[0] and !used_k and n.a == n.b) p.fop += NK - 1;
                // liberar lo que muere aquí, en cada tipo (las constantes no tienen registro)
                for (ops[0..cnt], 0..) |o, j| {
                    if (nodes[o].kind == .konst) continue;
                    var dup = false;
                    for (ops[0..j]) |q| {
                        if (q == o) dup = true;
                    }
                    if (dup) continue;
                    if (lastF[o] == u) try free.append(gpa, if (isI[o]) twin[o] else reg[o]);
                    if (lastI[o] == u) try free.append(gpa, if (isI[o]) reg[o] else twin[o]);
                }
                const d = alloc(&free, &nregs);
                reg[id] = d;
                p.d = d;
                p.a = r3[0];
                p.b = r3[1];
                p.c = r3[2];
                try code.append(gpa, p);
                if (lastF[id] == 0 and lastI[id] == 0) try free.append(gpa, d);
            },
        }
    }
    // salidas, en f64: las constantes y las enteras sin copia, a registros propios al final
    const louts = try gpa.alloc(u32, outs.len);
    errdefer gpa.free(louts);
    for (outs, 0..) |o, j| {
        if (nodes[o].kind == .konst) {
            try code.append(gpa, .{ .fop = P_MOV * NK + 1, .k = nodes[o].val, .d = nregs, .a = 0, .b = 0 });
            louts[j] = nregs;
            nregs += 1;
        } else if (isI[o]) {
            if (twin[o] == NONE) {
                try code.append(gpa, .{ .fop = P_I2F * NK, .d = nregs, .a = reg[o], .b = 0 });
                twin[o] = nregs;
                nregs += 1;
            }
            louts[j] = twin[o];
        } else louts[j] = reg[o];
    }
    for (code.items) |*p| {
        inline for (.{ "d", "a", "b", "c" }) |f| {
            if (@field(p, f) >= TMP) @field(p, f) = nregs + (@field(p, f) - TMP);
        }
    }
    k.line = try code.toOwnedSlice(gpa);
    k.lregs = @max(nregs + ntmp, 1);
    k.louts = louts;
    if (dom) |d| k.ldom = try gpa.dupe(f64, d[0..@min(d.len, 2 * nin)]);
}

/// Carriles por tanda del motor en línea: más que en el bucle (NB), porque aquí el coste fijo de
/// cada instrucción (despacho y lectura de su código, que puede ocupar megas) se reparte entre
/// todos los carriles, y los registros vivos son pocos. LNCS: paso entre registros (ver NCS).
const LNB = 1024;
const LNCS = LNB / W + 1;

/// El código de buildLine (instrucciones sueltas) sobre los `nch` primeros trozos de cada
/// registro.
fn runLineCode(pc: []const PIns, R: [*]V, nch: usize) void {
    @setEvalBranchQuota(100000);
    for (pc) |i| {
        switch (i.fop) {
            inline 0...P_ALL * NK - 1 => |xk| {
                const x = xk / NK;
                if (comptime (x < P_PB or x >= P_IB)) execSingle(xk, LNCS, i, R, nch) else unreachable;
            },
            else => unreachable,
        }
    }
}

threadlocal var tl_line: []align(128) u8 = &.{};

/// Registros del motor en línea del hilo (aparte de los de evalImpl y evalStream).
fn getLineMem(k: *const Kernel) ?[*]V {
    const bytes = @as(usize, k.lregs) * LNCS * @sizeOf(V);
    if (tl_line.len < bytes) {
        if (tl_line.len > 0) @import("../heap.zig").page.free(tl_line);
        tl_line = &.{};
        const n = std.mem.alignForward(usize, bytes, 4096);
        tl_line = @import("../heap.zig").page.alignedAlloc(u8, .fromByteUnits(128), n) catch return null;
    }
    return @ptrCast(@alignCast(tl_line.ptr));
}

/// Motor en línea: el núcleo `k` sobre cnt puntos, LNB a la vez; cada instrucción se aplica a
/// todos antes de pasar a la siguiente, así que el código (que puede ocupar megas) se lee una
/// vez cada LNB puntos y no cada W, y cada despacho hace LNB / W vectores. Entrada j del punto p:
/// src[p * ss + j] (recortada a dom, como en evalImpl); salida j: dst[p * ds + j], del registro
/// louts[lo + j]. src y dst pueden ser la misma memoria (cada tanda se lee antes de escribirse).
/// Las mismas operaciones que Kernel.run, en el mismo orden: el mismo resultado bit a bit.
fn runLine(k: *const Kernel, src: [*]const f64, ss: usize, dst: [*]f64, ds: usize, lo: usize, cnt: usize, dom: ?[]const f64) bool {
    const R = getLineMem(k) orelse return false;
    const no = k.louts.len - lo;
    var p0: usize = 0;
    while (p0 < cnt) : (p0 += LNB) {
        const n = @min(LNB, cnt - p0);
        const nch = (n + W - 1) / W;
        for (0..k.nin) |j| {
            const Rj = R + j * LNCS;
            for (0..nch) |q| {
                var v: V = @splat(0);
                for (0..W) |l| {
                    const p = q * W + l;
                    if (p < n) v[l] = src[(p0 + p) * ss + j];
                }
                if (dom) |dm| {
                    v = @max(@as(V, @splat(dm[2 * j])), @min(v, @as(V, @splat(dm[2 * j + 1]))));
                    v = @select(f64, v != v, @as(V, @splat(dm[2 * j])), v);
                } else if (k.ldom.len > 2 * j + 1) {
                    // el código supone el dominio: lo de fuera se lleva al borde (lo de dentro,
                    // ni se toca: el mismo resultado que sin recortar)
                    const dlo: V = @splat(k.ldom[2 * j]);
                    const dhi: V = @splat(k.ldom[2 * j + 1]);
                    v = @select(f64, v < dlo, dlo, v);
                    v = @select(f64, v > dhi, dhi, v);
                    v = @select(f64, v != v, dlo, v);
                }
                Rj[q] = v;
            }
        }
        runLineCode(k.line, R, nch);
        for (0..no) |j| {
            const Rf: [*]const f64 = @ptrCast(R + k.louts[lo + j] * LNCS);
            for (0..n) |p| dst[(p0 + p) * ds + j] = Rf[p];
        }
    }
    return true;
}

// ------------------------------------------------------------------ programa compilado

/// Origen y destino de los puntos de evalStream.
pub const Stream = struct {
    ctx: *anyopaque,
    /// Carga hasta ids.len puntos (m entradas cada uno) en `in` y sus identificadores en `ids`;
    /// devuelve cuántos (0: no quedan más).
    pull: *const fn (ctx: *anyopaque, in: []f64, ids: []u32) usize,
    /// Las salidas (n por punto) de los puntos `ids`.
    push: *const fn (ctx: *anyopaque, ids: []const u32, out: []const f64) void,
};

/// Un bucle: `count` repeticiones de un paso (uno o varios tramos seguidos) sobre una pila de
/// altura `depth`. Un programa puede tener varios seguidos (p. ej. 400 pasos A y luego 9600
/// pasos "A + trampa"), cada uno con su núcleo y sus contadores.
pub const Phase = struct {
    depth: usize, // altura de la pila (entrada y salida del paso)
    step: Kernel,
    count: usize, // repeticiones del paso
    core: []u32 = &.{}, // variables del núcleo (comparadas en la detección de ciclos)
    counters: []u32 = &.{}, // variables contador
    detect: bool = false,
    /// código entre este bucle y el siguiente (de depth a la altura del siguiente); null si no hay
    glue: ?Kernel = null,
    /// el paso no reutiliza los registros de entrada (buildKernelEx)
    keep_in: bool = false,
    /// se evalúa con el motor por lotes (runBatch)
    batch: bool = false,
    /// el paso con entradas y salidas intercambiadas (swapKernel): el motor por lotes alterna
    /// uno y otro y no copia las salidas a las entradas
    step2: ?Kernel = null,
    /// step y step2 para el motor por lotes (buildPairs)
    prog: []PIns = &.{},
    prog2: []PIns = &.{},
    /// step y step2 compilados a código nativo para el motor por lotes
    batch_nat: ?jit.Code = null,
    batch_nat2: ?jit.Code = null,

    fn deinit(ph: *Phase, gpa: std.mem.Allocator) void {
        ph.step.deinit(gpa);
        if (ph.step2) |*k2| k2.deinit(gpa);
        if (ph.batch_nat) |*n| n.deinit();
        if (ph.batch_nat2) |*n| n.deinit();
        gpa.free(ph.prog);
        gpa.free(ph.prog2);

        if (ph.glue) |*g| g.deinit(gpa);
        gpa.free(ph.core);
        gpa.free(ph.counters);
    }
};

pub const Compiled = struct {
    m: usize,
    n: usize,
    depth: usize, // altura de la pila a la entrada del sufijo
    sd: usize = 0, // paso de `states` (la mayor altura de pila entre etapas)
    prefix: Kernel,
    phases: []Phase = &.{},
    count: usize, // repeticiones de todos los bucles (informativo)
    suffix: Kernel,
    /// el sufijo (sus n salidas) depende de una sola variable del bucle: sus resultados se
    /// recuerdan por el valor (bit a bit) de esa variable
    suf_key: ?u32 = null,
    uid: u64 = 0, // identifica el programa en la memoria del sufijo de cada hilo
    /// cadena modular con clave (x, y) -> (y, (x + y^2 + k_i) mod d), si se reconoció
    mod_chain: ?ModChain = null,

    /// Evalúa un punto. Las entradas ya vienen recortadas al dominio.
    pub fn evalOne(c: *const Compiled, in: []const f64, out: []f64) void {
        c.evalBatch(in, out, 1);
    }

    /// Evalúa `count` puntos (entradas consecutivas de m valores; salidas de n valores).
    pub fn evalBatch(c: *const Compiled, in: []const f64, out: []f64, count: usize) void {
        c.evalBatchDom(in, out, count, null);
    }

    /// Como evalBatch, recortando antes cada entrada k a [dom[2k], dom[2k+1]] (NaN -> dom[2k]).
    pub fn evalBatchDom(c: *const Compiled, in: []const f64, out: []f64, count: usize, dom: ?[]const f64) void {
        if (c.mod_chain) |*mc| {
            mc.evalBatch(in, out, count, dom, c.m, c.n);
            return;
        }
        c.evalImpl(in, out, count, dom, null);
    }

    /// Con `prep`, se para antes del último bucle y deja ahí los estados (paso sd) de los puntos.
    fn evalImpl(c: *const Compiled, in: []const f64, out: []f64, count: usize, dom: ?[]const f64, prep: ?[]f64) void {
        // trozos grandes: cada trozo acaba con carriles vacíos mientras terminan los últimos
        // puntos (los caros), así que cuantos menos trozos, mejor
        const CH = 4096;
        const SD = c.sd; // paso entre puntos en `states`
        const nph = if (prep != null) c.phases.len - 1 else c.phases.len;
        // memoria: primero los registros de cada paso y su sonda (de laneWidth carriles, cada
        // fase alineada a 128 bytes), luego los del prefijo, el sufijo y el código intermedio
        var sbytes: usize = 0;
        var gnr: usize = 0;
        var maxs: usize = 0;
        for (c.phases) |*ph| {
            sbytes += phaseBytes(ph);
            if (ph.glue) |*gk| gnr = @max(gnr, gk.nregs);
            maxs = @max(maxs, ph.step.nregs);
        }
        const need_v = c.prefix.nregs + c.suffix.nregs + gnr;
        const need_s = maxs + CH * SD + 2 * SD;
        const scratch = getScratch(sbytes + need_v * @sizeOf(V) + need_s * @sizeOf(f64)) orelse {
            if (prep) |pp| @memset(pp, 0) else @memset(out[0 .. count * c.n], 0);
            return;
        };
        const vregs: [*]V = @ptrCast(@alignCast(scratch.ptr + sbytes));
        const pregs = vregs[0..c.prefix.nregs];
        const xregs = vregs[c.prefix.nregs..][0..c.suffix.nregs];
        const gregs = vregs[c.prefix.nregs + xregs.len ..][0..gnr];
        const fbase: [*]f64 = @ptrCast(@alignCast(scratch.ptr + sbytes + need_v * @sizeOf(V)));
        const scal = fbase[0..maxs];
        const states = fbase[maxs..][0 .. CH * SD];
        const tmp = fbase[maxs + CH * SD ..][0 .. 2 * SD];

        c.prefix.loadConsts(W, pregs);
        c.suffix.loadConsts(W, xregs);
        {
            var off: usize = 0;
            for (c.phases) |*ph| {
                const nr = ph.step.nregs;
                if (!ph.batch) inline for (.{ W, WIDE }) |WL| if (laneWidth(ph) == WL) {
                    const r: [*]@Vector(WL, f64) = @ptrCast(@alignCast(scratch.ptr + off));
                    ph.step.loadConsts(WL, r[0..nr]);
                    ph.step.loadConsts(WL, r[nr .. 2 * nr]);
                };
                off += phaseBytes(ph);
            }
        }

        var s0: usize = 0;
        while (s0 < count) : (s0 += CH) {
            const cnt: usize = @min(CH, count - s0);
            // prefijo
            const D0 = c.prefix.outs.len;
            var g: usize = 0;
            if (c.prefix.line.len > 0 and runLine(&c.prefix, in[s0 * c.m ..].ptr, c.m, states.ptr, SD, 0, cnt, dom)) g = cnt;
            while (g < cnt) : (g += W) {
                for (0..c.m) |k| {
                    var v: V = @splat(0);
                    for (0..W) |l| {
                        if (g + l < cnt) v[l] = in[(s0 + g + l) * c.m + k];
                    }
                    if (dom) |dm| {
                        // la misma expresión que std.math.clamp (y luego NaN -> mínimo)
                        v = @max(@as(V, @splat(dm[2 * k])), @min(v, @as(V, @splat(dm[2 * k + 1]))));
                        v = @select(f64, v != v, @as(V, @splat(dm[2 * k])), v);
                    }
                    pregs[k] = v;
                }
                c.prefix.run(W, pregs);
                for (0..W) |l| {
                    if (g + l >= cnt) break;
                    for (0..D0) |k| states[(g + l) * SD + k] = pregs[c.prefix.outs[k]][l];
                }
            }
            // bucles, con el código intermedio entre uno y otro
            {
                var off: usize = 0;
                for (c.phases[0..nph]) |*ph| {
                    const nr = ph.step.nregs;
                    if (ph.batch) {
                        runBatch(c, ph, scratch.ptr + off, states[0 .. cnt * SD], cnt);
                    } else inline for (.{ W, WIDE }) |WL| if (laneWidth(ph) == WL) {
                        const r: [*]@Vector(WL, f64) = @ptrCast(@alignCast(scratch.ptr + off));
                        c.runLoop(ph, WL, r[0..nr], r[nr .. 2 * nr], scal[0..nr], states[0 .. cnt * SD], tmp, cnt);
                    };
                    off += phaseBytes(ph);
                    if (ph.glue) |*gk| {
                        if (gk.line.len == 0 or !runLine(gk, states.ptr, SD, states.ptr, SD, 0, cnt, null)) {
                            gk.loadConsts(W, gregs[0..gk.nregs]);
                            runStates(gk, gregs[0..gk.nregs], states, SD, cnt);
                        }
                    }
                }
            }
            if (prep) |pp| {
                @memcpy(pp[s0 * SD ..][0 .. cnt * SD], states[0 .. cnt * SD]);
                continue;
            }
            c.suffixStates(xregs, states[0 .. cnt * SD], cnt, out[s0 * c.n ..][0 .. cnt * c.n]);
        }
    }

    /// El sufijo de cnt estados (paso sd) a sus n salidas. `xregs` con las constantes cargadas.
    fn suffixStates(c: *const Compiled, xregs: []V, states: []f64, cnt: usize, out: []f64) void {
        const D = c.depth;
        const SD = c.sd;
        const fd = c.suffix.outs.len;
        if (c.suf_key) |key| {
            if (fd >= c.n) if (getMemo(c)) |memo| {
                var q: usize = 0;
                while (q < cnt) : (q += MEMO_CH) {
                    const qn = @min(MEMO_CH, cnt - q);
                    c.suffixMemo(memo, xregs, states[q * SD .. (q + qn) * SD], out[q * c.n ..][0 .. qn * c.n], key, qn);
                }
                return;
            };
        }
        if (c.suffix.line.len > 0 and fd >= c.n and runLine(&c.suffix, states.ptr, SD, out.ptr, c.n, fd - c.n, cnt, null)) return;
        var g: usize = 0;
        while (g < cnt) : (g += W) {
            for (0..D) |k| {
                var v: V = @splat(0);
                for (0..W) |l| {
                    if (g + l < cnt) v[l] = states[(g + l) * SD + k];
                }
                xregs[k] = v;
            }
            c.suffix.run(W, xregs);
            for (0..W) |l| {
                if (g + l >= cnt) break;
                const o = out[(g + l) * c.n ..][0..c.n];
                for (0..c.n) |j| {
                    o[j] = if (fd >= c.n) xregs[c.suffix.outs[fd - c.n + j]][l] else 0;
                }
            }
        }
    }

    /// ¿Sirve evalStream con un motor por lotes persistente? (el último bucle va por lotes y
    /// acaba en el sufijo)
    pub fn streamable(c: *const Compiled) bool {
        if (c.phases.len == 0) return false;
        const ph = &c.phases[c.phases.len - 1];
        return ph.batch and ph.count > 0 and ph.depth == c.depth;
    }

    /// Evalúa los puntos que va dando `src` hasta que se acaben, en este hilo. El último bucle
    /// es un motor por lotes que no se vacía entre peticiones: los puntos caros que quedan al
    /// final de una tanda siguen junto a los de la siguiente, en vez de correr casi solos (con
    /// tandas sueltas, cada una acaba con unos pocos carriles ocupados durante miles de pasos).
    /// Mismos resultados que evalBatchDom. Requiere streamable().
    pub fn evalStream(c: *const Compiled, src: Stream, dom: ?[]const f64) void {
        const G = 2048; // puntos por petición
        const OB = 512; // estados terminados por tanda del sufijo
        const SD = c.sd;
        const ph = &c.phases[c.phases.len - 1];
        const eb = std.mem.alignForward(usize, batchBytes(ph), 128);
        const xb = c.suffix.nregs * @sizeOf(V);
        const nf = G * c.m + G * SD + (OB + NB) * (SD + c.n);
        const ni = G + OB + NB;
        // con pasos previos: otro juego de registros (detrás de todo) y G marcas
        const pre_steps: u64 = if (hasHeavyOp(&ph.step)) 2 else PRE;
        const use_pre = ph.count > pre_steps;
        const base = eb + xb + nf * @sizeOf(f64) + ni * @sizeOf(u32);
        const pre_at = std.mem.alignForward(usize, base, 128);
        const mem = getStreamMem(if (use_pre) pre_at + eb + G else base) orelse return;
        const xregs: []V = @as([*]V, @ptrCast(@alignCast(mem.ptr + eb)))[0..c.suffix.nregs];
        const fb: [*]f64 = @ptrCast(@alignCast(mem.ptr + eb + xb));
        const in = fb[0 .. G * c.m];
        const qst = fb[G * c.m ..][0 .. G * SD];
        const dst = fb[G * c.m + G * SD ..][0 .. (OB + NB) * SD];
        const outb = fb[G * c.m + G * SD + (OB + NB) * SD ..][0 .. (OB + NB) * c.n];
        const ib: [*]u32 = @ptrCast(@alignCast(mem.ptr + eb + xb + nf * @sizeOf(f64)));
        const ids = ib[0..G];
        const did = ib[G..][0 .. OB + NB];
        c.suffix.loadConsts(W, xregs);
        var b: Batch = undefined;
        b.init(c, ph, mem.ptr);
        b.dst = dst;
        b.did = did;
        b.qst = qst;
        b.qid = ids[0..0];
        var pb: Batch = undefined;
        var fin: []bool = &.{};
        if (use_pre) {
            pb.init(c, ph, mem.ptr + pre_at);
            fin = @as([*]bool, @ptrCast(mem.ptr + pre_at + eb))[0..G];
            b.pre = pre_steps;
        }
        var done = false;
        while (true) {
            // (con pasos previos una tanda puede acabar entera: se pide otra)
            while (b.next >= b.cnt and !done) {
                const n = src.pull(src.ctx, in, ids);
                if (n == 0) {
                    done = true;
                } else {
                    c.evalImpl(in[0 .. n * c.m], &.{}, n, dom, qst[0 .. n * SD]);
                    var nq = n;
                    if (use_pre) {
                        // los que ya acabaron, directos a la salida; los demás, juntos a la cola
                        pb.prerun(qst, n, pre_steps, fin);
                        nq = 0;
                        for (0..n) |p| {
                            const sv = qst[p * SD ..][0..ph.depth];
                            if (fin[p]) {
                                did[b.nd] = ids[p];
                                @memcpy(dst[b.nd * SD ..][0..ph.depth], sv);
                                b.nd += 1;
                                if (b.nd >= OB) {
                                    c.suffixStates(xregs, dst[0 .. b.nd * SD], b.nd, outb[0 .. b.nd * c.n]);
                                    src.push(src.ctx, did[0..b.nd], outb[0 .. b.nd * c.n]);
                                    b.nd = 0;
                                }
                            } else {
                                if (nq != p) {
                                    ids[nq] = ids[p];
                                    std.mem.copyForwards(f64, qst[nq * SD ..][0..ph.depth], sv);
                                }
                                nq += 1;
                            }
                        }
                    }
                    b.qid = ids[0..nq];
                    b.next = 0;
                    b.cnt = nq;
                }
            }
            if (!b.busy()) break;
            b.step();
            if (b.nd >= OB) {
                c.suffixStates(xregs, dst[0 .. b.nd * SD], b.nd, outb[0 .. b.nd * c.n]);
                src.push(src.ctx, did[0..b.nd], outb[0 .. b.nd * c.n]);
                b.nd = 0;
            }
        }
        if (b.nd > 0) {
            c.suffixStates(xregs, dst[0 .. b.nd * SD], b.nd, outb[0 .. b.nd * c.n]);
            src.push(src.ctx, did[0..b.nd], outb[0 .. b.nd * c.n]);
        }
        _ = stat_vec.fetchAdd(b.steps, .monotonic);
    }

    /// Sufijo con memoria: solo se evalúan los valores de la variable `key` que no estén ya en
    /// la tabla del hilo (el resultado es el mismo, porque el sufijo solo depende de ella).
    fn suffixMemo(c: *const Compiled, memo: *Memo, xregs: []V, states: []const f64, out: []f64, key: u32, cnt: usize) void {
        const D = c.depth;
        const n = c.n;
        const fd = c.suffix.outs.len;
        // 1: aciertos (casilla de la tabla) y fallos sin repetir (índice en la lista)
        const MISS: u32 = 1 << 31;
        var loc_key: [2 * MEMO_CH]u64 = undefined;
        var loc_idx: [2 * MEMO_CH]u32 = undefined;
        var loc_used = [_]bool{false} ** (2 * MEMO_CH);
        var src: [MEMO_CH]u32 = undefined;
        var todo: [MEMO_CH]u64 = undefined;
        var nt: usize = 0;
        for (0..cnt) |p| {
            const kb: u64 = @bitCast(states[p * c.sd + key]);
            const slot = memoHash(kb, MEMO_SLOTS);
            if (memo.used[slot] and memo.keys[slot] == kb) {
                src[p] = @intCast(slot);
                continue;
            }
            var h = memoHash(kb, 2 * MEMO_CH);
            while (loc_used[h] and loc_key[h] != kb) h = (h + 1) & (2 * MEMO_CH - 1);
            if (!loc_used[h]) {
                loc_used[h] = true;
                loc_key[h] = kb;
                loc_idx[h] = @intCast(nt);
                todo[nt] = kb;
                nt += 1;
            }
            src[p] = MISS | loc_idx[h];
        }
        // 2: los fallos, de W en W (las demás entradas del sufijo no se leen)
        const res = memo.tmp[0 .. nt * n];
        var g: usize = 0;
        while (g < nt) : (g += W) {
            for (0..D) |k| xregs[k] = @splat(0);
            var v: V = @splat(0);
            for (0..W) |l| {
                if (g + l < nt) v[l] = @bitCast(todo[g + l]);
            }
            xregs[key] = v;
            c.suffix.run(W, xregs);
            for (0..W) |l| {
                if (g + l >= nt) break;
                for (0..n) |j| res[(g + l) * n + j] = xregs[c.suffix.outs[fd - n + j]][l];
            }
        }
        // 3: salidas (copias de n valores, casi siempre 1 a 4: sin llamar a memcpy)
        for (0..cnt) |p| {
            const o = out[p * n ..][0..n];
            const sp = src[p];
            const from = if (sp & MISS != 0) res[(sp & ~MISS) * n ..][0..n] else memo.vals[sp * n ..][0..n];
            for (o, from) |*d, v| d.* = v;
        }
        // 4: los nuevos a la tabla
        for (0..nt) |t| {
            const slot = memoHash(todo[t], MEMO_SLOTS);
            memo.used[slot] = true;
            memo.keys[slot] = todo[t];
            @memcpy(memo.vals[slot * n ..][0..n], res[t * n ..][0..n]);
        }
    }

    fn stepScalar(_: *const Compiled, ph: *const Phase, scal: []f64, st: []f64, tmp: []f64) void {
        const s = &ph.step;
        const r: []@Vector(1, f64) = @as([*]@Vector(1, f64), @ptrCast(@alignCast(scal.ptr)))[0..scal.len];
        for (st, 0..) |v, k| r[k] = @splat(v);
        s.run(1, r);
        for (0..ph.depth) |k| tmp[k] = r[s.outs[k]][0];
        @memcpy(st, tmp[0..ph.depth]);
    }

    /// Termina un carril cuyo núcleo ha entrado en un ciclo de periodo `lam` tras `it` pasos.
    fn finishLane(c: *const Compiled, ph: *const Phase, scal: []f64, st: []f64, tmp: []f64, it: usize, lam: usize) void {
        const s = &ph.step;
        s.loadConsts(1, @as([*]@Vector(1, f64), @ptrCast(@alignCast(scal.ptr)))[0..scal.len]);
        var rem = ph.count - it;
        if (rem == 0) return;
        const D = ph.depth;
        var s0: [64]f64 = undefined;
        const save = s0[0..@min(D, 64)];
        @memcpy(save, st[0..save.len]);
        // punto fijo (lo normal tras escapar: las selecciones lo congelan todo): un paso que no
        // cambia ningún bit, ni del núcleo ni de los contadores, ya no cambiará nada
        if (D <= 64) {
            c.stepScalar(ph, scal, st, tmp);
            rem -= 1;
            var same = true;
            for (0..D) |k| {
                if (@as(u64, @bitCast(st[k])) != @as(u64, @bitCast(save[k]))) same = false;
            }
            if (same or rem == 0) return;
            @memcpy(save, st[0..save.len]);
        }
        var ok = D <= 64;
        const LIM: f64 = 4503599627370496.0; // 2^52
        for (ph.counters) |k| {
            if (@trunc(st[k]) != st[k] or @abs(st[k]) >= LIM) ok = false;
        }
        // periodo mínimo del núcleo: se avanza hasta que repite el estado guardado (lam pasos
        // como mucho, porque lam es un periodo, aunque quizá no el mínimo)
        var per: usize = 0;
        var found = false;
        while (per < lam and rem > 0) {
            c.stepScalar(ph, scal, st, tmp);
            per += 1;
            rem -= 1;
            for (ph.counters) |k| {
                if (@trunc(st[k]) != st[k] or @abs(st[k]) >= LIM) ok = false;
            }
            var eqc = true;
            for (ph.core) |k| {
                if (@as(u64, @bitCast(st[k])) != @as(u64, @bitCast(save[k]))) eqc = false;
            }
            if (eqc) {
                found = true;
                break;
            }
        }
        if (rem == 0) return;
        if (ok and found) {
            const q: f64 = @floatFromInt(rem / per);
            for (ph.counters) |k| {
                const v = st[k] + q * (st[k] - save[k]);
                if (@abs(v) >= LIM) ok = false;
            }
            if (ok) {
                for (ph.counters) |k| st[k] = st[k] + q * (st[k] - save[k]);
                rem %= per;
            }
        }
        for (0..rem) |_| c.stepScalar(ph, scal, st, tmp);
    }

    fn runLoop(c: *const Compiled, ph: *const Phase, comptime WL: usize, regs: []@Vector(WL, f64), probe: []@Vector(WL, f64), scal: []f64, states: []f64, tmp: []f64, cnt: usize) void {
        const s = &ph.step;
        const VW = @Vector(WL, f64);
        const VUW = @Vector(WL, u64);
        // el bucle nativo es de W carriles
        const nat: ?jit.Code = if (WL == W) s.native_loop else null;
        const D = ph.depth;
        const NONE = std.math.maxInt(usize);
        var pix = [_]usize{NONE} ** WL;
        const VI = @Vector(WL, u64);
        var itv: VI = @splat(0);
        var act: @Vector(WL, bool) = @splat(false);
        const cntv: VI = @splat(@as(u64, @intCast(ph.count)));
        var lam: @Vector(WL, u32) = @splat(0);
        var pow: @Vector(WL, u32) = @splat(1);
        var tort: [MAX_CORE]VUW = undefined;
        // segunda tortuga, de ventana fija: Brent tarda hasta el doble de los pasos que lleva el
        // carril en ver un ciclo corto (las órbitas que convergen acaban en ciclos de redondeo
        // de periodo 2..50 tras cientos de pasos); esta lo ve a menos de WIN2 pasos
        var tort2: [MAX_CORE]VUW = undefined;
        var lam2: @Vector(WL, u32) = @splat(0);
        var newst: [if (WL == W) MAX_STACK else 64]VW = undefined;
        var prevst: [64]VW = undefined;
        // máscaras de "sin cambios" sin bucle nativo (si el análisis repartió todas las variables)
        const sw_masks = nat == null and D <= prevst.len and ph.core.len + ph.counters.len == D and !envNoMask();
        var next: usize = 0;
        var active: usize = 0;
        const nc = if (ph.detect) ph.core.len else 0;
        // estadísticas (ZPDF_DEBUG): llamadas al bucle por bloques / de un paso, carriles a finishLane
        var st_blk: u64 = 0;
        var st_one: u64 = 0;
        var st_det: u64 = 0;
        defer {
            _ = stat_vec.fetchAdd(st_blk, .monotonic);
            _ = stat_scal.fetchAdd(st_one, .monotonic);
            _ = stat_lanes.fetchAdd(st_det, .monotonic);
        }
        while (true) {
            // rellenar carriles libres
            for (0..WL) |l| {
                if (pix[l] != NONE or next >= cnt) continue;
                pix[l] = next;
                itv[l] = 0;
                act[l] = true;
                lam[l] = 0;
                pow[l] = 1;
                for (0..D) |k| regs[k][l] = states[next * c.sd + k];
                for (ph.core[0..nc], 0..) |k, j| tort[j][l] = @bitCast(regs[k][l]);
                for (ph.core[0..nc], 0..) |k, j| tort2[j][l] = @bitCast(regs[k][l]);
                lam2[l] = 0;
                next += 1;
                active += 1;
                if (ph.count == 0) {
                    pix[l] = NONE;
                    act[l] = false;
                    active -= 1;
                }
            }
            if (active == 0) break;
            // LOOP_K pasos de una vez si ningún carril activo se pasa de la cuenta; si no, uno
            // (LOOP_K_BIG si todos los carriles llevan ya un rato: son los caros, y así se
            // comprueba menos a menudo; al final, los pasos que falten de una vez)
            const maxit = @reduce(.Max, @select(u64, act, itv, @as(VI, @splat(0))));
            const minit = @reduce(.Min, @select(u64, act, itv, @as(VI, @splat(std.math.maxInt(u64)))));
            const want: u64 = if (minit >= LOOP_OLD) LOOP_K_BIG else LOOP_K;
            var kstep: u64 = if (nat != null) @max(1, @min(want, ph.count - maxit)) else 1;
            if (kstep > 1) st_blk += 1 else st_one += 1;
            if (nat != null) {
                const lf: jit.LoopFn = @ptrCast(nat.?.f);
                lf(@ptrCast(@alignCast(regs.ptr)), &jit.KTAB, kstep);
            } else {
                // Sin bucle nativo: pasos de uno en uno, mirando en cada uno solo si algún carril
                // tiene algo que atender (estado igual a la tortuga, o núcleo sin cambios); lo demás
                // (cuenta, Brent) se sabe de antemano. Sale en el mismo paso en que saldría yendo de
                // uno en uno por todo el bucle, así que el resultado es el mismo.
                const big: u32 = std.math.maxInt(u32);
                const brent = @reduce(.Min, @select(u32, act, @min(pow -% lam, @as(@Vector(WL, u32), @splat(WIN2)) -% lam2), @as(@Vector(WL, u32), @splat(big))));
                const lim: u64 = @max(1, @min(ph.count - maxit, brent));
                const ones: VUW = @splat(std.math.maxInt(u64));
                const inact: VUW = @select(u64, act, @as(VUW, @splat(0)), ones);
                const mvars: []const u32 = if (ph.detect) ph.core else &.{};
                var done: u64 = 0;
                // con las entradas conservadas, el estado anterior está en regs[0..D] hasta mover
                // las salidas; si no, se copia antes de cada paso
                const keep = ph.keep_in;
                // mover las salidas a las entradas necesita copia si alguna salida es otra entrada
                var perm = false;
                for (0..D) |k| {
                    if (s.outs[k] < D and s.outs[k] != k) perm = true;
                }
                while (true) {
                    if (sw_masks and !keep) for (0..D) |k| {
                        prevst[k] = regs[k];
                    };
                    s.run(WL, regs);
                    done += 1;
                    // diferencias del estado nuevo (0 en un carril: hay que mirarlo)
                    var ev_any = false;
                    if (done < lim) {
                        var dt: VUW = if (nc > 0) inact else ones;
                        var dt2: VUW = dt;
                        for (ph.core[0..nc], 0..) |k, j| {
                            const nb: VUW = @bitCast(regs[s.outs[k]]);
                            dt |= nb ^ tort[j];
                            dt2 |= nb ^ tort2[j];
                        }
                        dt = @min(dt, dt2);
                        var dc: VUW = ones;
                        if (sw_masks) {
                            dc = inact;
                            const pv: []const VW = if (keep) regs[0..D] else prevst[0..D];
                            if (mvars.len > 0) {
                                for (mvars) |k| dc |= @as(VUW, @bitCast(regs[s.outs[k]])) ^ @as(VUW, @bitCast(pv[k]));
                            } else for (0..D) |k| {
                                dc |= @as(VUW, @bitCast(regs[s.outs[k]])) ^ @as(VUW, @bitCast(pv[k]));
                            }
                        }
                        ev_any = @reduce(.Min, @min(dt, dc)) == 0;
                    }
                    const last = done >= lim or ev_any;
                    // el estado anterior para las máscaras de fuera, solo al salir
                    if (last and sw_masks and keep) for (0..D) |k| {
                        prevst[k] = regs[k];
                    };
                    if (perm) {
                        for (0..D) |k| newst[k] = regs[s.outs[k]];
                        for (0..D) |k| regs[k] = newst[k];
                    } else for (0..D) |k| {
                        if (s.outs[k] != k) regs[k] = regs[s.outs[k]];
                    }
                    if (last) break;
                }
                kstep = done;
            }
            // lam: pasos desde que la tortuga se puso (estados iguales a lam pasos = periodo)
            lam += @as(@Vector(WL, u32), @splat(@as(u32, @intCast(kstep))));
            lam2 += @as(@Vector(WL, u32), @splat(@as(u32, @intCast(kstep))));
            var eq: @Vector(WL, bool) = @splat(nc > 0);
            // (solo sin bucle nativo: el nativo mira cada 16 o 64 pasos, como hace Brent)
            var eq2: @Vector(WL, bool) = @splat(nc > 0 and nat == null);
            for (ph.core[0..nc], 0..) |k, j| {
                const bits: VUW = @bitCast(regs[k]);
                eq = @select(bool, bits == tort[j], eq, @as(@Vector(WL, bool), @splat(false)));
                eq2 = @select(bool, bits == tort2[j], eq2, @as(@Vector(WL, bool), @splat(false)));
            }
            // periodo (o múltiplo) que vale para cada carril: el de la tortuga que lo vio
            const plam = @select(u32, eq2 & ~eq, lam2, lam);
            eq = eq | eq2;
            itv += @as(VI, @splat(kstep));
            const donev = itv >= cntv;
            const F: @Vector(WL, bool) = @splat(false);
            // máscaras del bucle nativo: punto fijo de todo el estado (no cambiará nada más) o
            // del núcleo (los contadores suben lo mismo en cada paso)
            var fixed_now = F;
            var core_now = F;
            if (s.loop_aux) |ax| if (nat != null) {
                const ones: VUW = @splat(std.math.maxInt(u64));
                fixed_now = @select(bool, act, @as(VUW, @bitCast(regs[ax + D])) == ones, F);
                if (ph.detect) core_now = @select(bool, fixed_now, F, @select(bool, act, @as(VUW, @bitCast(regs[ax + D + 1])) == ones, F));
            };
            // las mismas máscaras sin bucle nativo: sin ellas, un carril que ya no cambia (escapado
            // o en su punto fijo) esperaba a la tortuga de Brent, hasta el doble de pasos
            if (sw_masks and nat == null) {
                var ce: @Vector(WL, bool) = act;
                for (ph.core) |k| ce = ce & (@as(VUW, @bitCast(regs[k])) == @as(VUW, @bitCast(prevst[k])));
                var ae = ce;
                for (ph.counters) |k| ae = ae & (@as(VUW, @bitCast(regs[k])) == @as(VUW, @bitCast(prevst[k])));
                fixed_now = ae;
                if (ph.detect) core_now = @select(bool, ae, F, ce);
            }
            const ev = @select(bool, act, eq | donev | fixed_now | core_now, F);
            if (@reduce(.Or, ev)) {
                // primero lo que se resuelve sin más pasos
                var needp = F;
                for (0..WL) |l| {
                    if (!ev[l]) continue;
                    const st = states[pix[l] * c.sd ..][0..D];
                    for (0..D) |k| st[k] = regs[k][l];
                    var handled = donev[l] or fixed_now[l];
                    if (!handled and core_now[l]) {
                        const ax: ?u32 = if (nat != null) s.loop_aux.? else null;
                        const rem: f64 = @floatFromInt(ph.count - itv[l]);
                        const LIM: f64 = 4503599627370496.0; // 2^52
                        var ok = true;
                        for (ph.counters) |k| {
                            const cur = regs[k][l];
                            const prev = if (ax) |a| regs[a + k][l] else prevst[k][l];
                            const inc = rem * (cur - prev);
                            const fin = cur + inc;
                            if (@trunc(cur) != cur or @trunc(prev) != prev or @abs(cur) >= LIM or @abs(prev) >= LIM or @abs(inc) >= LIM or @abs(fin) >= LIM) ok = false;
                        }
                        if (ok) {
                            for (ph.counters) |k| {
                                const prev = if (ax) |a| regs[a + k][l] else prevst[k][l];
                                st[k] = regs[k][l] + rem * (regs[k][l] - prev);
                            }
                            handled = true;
                        }
                    }
                    if (handled) {
                        pix[l] = NONE;
                        act[l] = false;
                        active -= 1;
                    } else needp[l] = true;
                }
                if (@reduce(.Or, needp)) c.probeLanes(ph, WL, regs, probe, scal, states, tmp, needp, itv, plam, &pix, &act, &active, &st_det);
            }
            // Brent: al llegar lam a la potencia, la tortuga salta a la liebre
            const upd = lam >= pow;
            if (@reduce(.Or, upd)) {
                for (ph.core[0..nc], 0..) |k, j| tort[j] = @select(u64, upd, @as(VUW, @bitCast(regs[k])), tort[j]);
                pow = @select(u32, upd, pow * @as(@Vector(WL, u32), @splat(2)), pow);
                lam = @select(u32, upd, @as(@Vector(WL, u32), @splat(0)), lam);
            }
            const upd2 = lam2 >= @as(@Vector(WL, u32), @splat(WIN2));
            if (nat == null and @reduce(.Or, upd2)) {
                for (ph.core[0..nc], 0..) |k, j| tort2[j] = @select(u64, upd2, @as(VUW, @bitCast(regs[k])), tort2[j]);
                lam2 = @select(u32, upd2, @as(@Vector(WL, u32), @splat(0)), lam2);
            }
        }
    }

    /// Termina los carriles `needp` (detectados por la tortuga, sin terminar la cuenta).
    /// Pasos de prueba en vector: se busca el periodo p <= PMAX del núcleo desde el estado
    /// actual. Con p, el estado tras los rem pasos que faltan es el de r = rem % p pasos con los
    /// contadores avanzados (rem / p) veces lo que suben en un periodo (enteros exactos, como en
    /// finishLane). Si no cambia ningún bit, es un punto fijo. Lo demás, carril a carril en
    /// finishLane.
    fn probeLanes(c: *const Compiled, ph: *const Phase, comptime WL: usize, regs: []const @Vector(WL, f64), probe: []@Vector(WL, f64), scal: []f64, states: []f64, tmp: []f64, needp: @Vector(WL, bool), itv: @Vector(WL, u64), lam: @Vector(WL, u32), pix: *[WL]usize, act: *@Vector(WL, bool), active: *usize, st_det: *u64) void {
        const s = &ph.step;
        const VW = @Vector(WL, f64);
        const VUW = @Vector(WL, u64);
        const nat: ?jit.Code = if (WL == W) s.native_loop else null;
        const D = ph.depth;
        const NONE = std.math.maxInt(usize);
        const PMAX = 16;
        const F: @Vector(WL, bool) = @splat(false);
        var per: @Vector(WL, u32) = @splat(0);
        var hist: [PMAX + 1][PD_MAX]VW = undefined;
        var fixed = F;
        const zero32: @Vector(WL, u32) = @splat(0);
        if (D <= PD_MAX) {
            for (0..D) |k| hist[0][k] = regs[k];
            // con el bucle nativo, de paso en paso sobre la copia (entradas = salidas)
            const lfp: ?jit.LoopFn = if (nat) |nl| @ptrCast(nl.f) else null;
            if (lfp != null) for (0..D) |k| {
                probe[k] = regs[k];
            };
            var j: u32 = 1;
            while (j <= PMAX) : (j += 1) {
                if (lfp) |f| {
                    f(@ptrCast(@alignCast(probe.ptr)), &jit.KTAB, 1);
                    for (0..D) |k| hist[j][k] = probe[k];
                } else {
                    for (0..D) |k| probe[k] = hist[j - 1][k];
                    s.run(WL, probe);
                    for (0..D) |k| hist[j][k] = probe[s.outs[k]];
                }
                var ceq = needp;
                for (ph.core) |k| {
                    const ne = @as(VUW, @bitCast(hist[j][k])) != @as(VUW, @bitCast(hist[0][k]));
                    ceq = @select(bool, ne, F, ceq);
                }
                if (j == 1) {
                    var all = ceq;
                    for (ph.counters) |k| {
                        const ne = @as(VUW, @bitCast(hist[1][k])) != @as(VUW, @bitCast(hist[0][k]));
                        all = @select(bool, ne, F, all);
                    }
                    fixed = all;
                }
                per = @select(u32, ceq & (per == zero32), @as(@Vector(WL, u32), @splat(j)), per);
                if (!@reduce(.Or, needp & (per == zero32))) break;
            }
        }
        for (0..WL) |l| {
            if (!needp[l]) continue;
            const st = states[pix[l] * c.sd ..][0..D];
            var handled = fixed[l];
            if (!handled and per[l] != 0) {
                const p: usize = per[l];
                const rem = ph.count - itv[l];
                const r = rem % p;
                const q: f64 = @floatFromInt(rem / p);
                const LIM: f64 = 4503599627370496.0; // 2^52
                var ok = true;
                for (ph.counters) |k| {
                    const a0 = hist[0][k][l];
                    const ap = hist[p][k][l];
                    const ar = hist[r][k][l];
                    const inc = q * (ap - a0);
                    const fin = ar + inc;
                    if (@trunc(a0) != a0 or @trunc(ap) != ap or @trunc(ar) != ar or @abs(a0) >= LIM or @abs(ap) >= LIM or @abs(ar) >= LIM or @abs(inc) >= LIM or @abs(fin) >= LIM) ok = false;
                }
                if (ok) {
                    for (ph.core) |k| st[k] = hist[r][k][l];
                    for (ph.counters) |k| st[k] = hist[r][k][l] + q * (hist[p][k][l] - hist[0][k][l]);
                    handled = true;
                }
            }
            if (!handled) {
                st_det.* += 1;
                // lam: periodo en pasos (múltiplo del real si se iba de LOOP_K en LOOP_K)
                c.finishLane(ph, scal, st, tmp, itv[l], lam[l]);
            }
            pix[l] = NONE;
            act.*[l] = false;
            active.* -= 1;
        }
    }
};

pub var stat_vec = std.atomic.Value(u64).init(0);
pub var stat_scal = std.atomic.Value(u64).init(0);
pub var stat_lanes = std.atomic.Value(u64).init(0);
threadlocal var tl_scratch: []align(128) u8 = &.{};
threadlocal var tl_stream: []align(128) u8 = &.{};

/// Memoria del hilo para evalStream (aparte de la de evalImpl, que usa por medio).
fn getStreamMem(bytes: usize) ?[]align(128) u8 {
    if (tl_stream.len < bytes) {
        if (tl_stream.len > 0) @import("../heap.zig").page.free(tl_stream);
        tl_stream = &.{};
        const n = std.mem.alignForward(usize, bytes, 4096);
        tl_stream = @import("../heap.zig").page.alignedAlloc(u8, .fromByteUnits(128), n) catch return null;
    }
    return tl_stream[0..bytes];
}

// ------------------------------------------------------------------ memoria del sufijo

const MEMO_SLOTS = 4096;
const MEMO_CH = 1024; // puntos por llamada a suffixMemo

const Memo = struct {
    uid: u64,
    n: usize,
    used: []bool,
    keys: []u64,
    vals: []f64,
    tmp: []f64,
};

threadlocal var tl_memo: ?*Memo = null;
var memo_uid = std.atomic.Value(u64).init(1);

inline fn memoHash(k: u64, comptime size: usize) usize {
    const sh: u6 = comptime @intCast(64 - @as(usize, std.math.log2_int(usize, size)));
    return @intCast((k *% 0x9E3779B97F4A7C15) >> sh);
}

/// La tabla del hilo para el programa `c` (vacía si era de otro).
fn getMemo(c: *const Compiled) ?*Memo {
    if (tl_memo) |m| {
        if (m.uid == c.uid) return m;
        if (m.n >= c.n) {
            m.uid = c.uid;
            @memset(m.used, false);
            return m;
        }
        const pa = @import("../heap.zig").page;
        pa.free(m.used);
        pa.free(m.keys);
        pa.free(m.vals);
        pa.free(m.tmp);
        pa.destroy(m);
        tl_memo = null;
    }
    const pa = @import("../heap.zig").page;
    const m = pa.create(Memo) catch return null;
    m.* = .{
        .uid = c.uid,
        .n = c.n,
        .used = pa.alloc(bool, MEMO_SLOTS) catch return null,
        .keys = pa.alloc(u64, MEMO_SLOTS) catch return null,
        .vals = pa.alloc(f64, MEMO_SLOTS * c.n) catch return null,
        .tmp = pa.alloc(f64, MEMO_CH * c.n) catch return null,
    };
    @memset(m.used, false);
    tl_memo = m;
    return m;
}

/// Si las n últimas salidas del núcleo dependen de una sola de sus entradas, cuál.
fn singleDep(k: *const Kernel, n: usize) ?u32 {
    if (k.nin > 64 or k.outs.len < n) return null;
    var written = [_]bool{false} ** 4096;
    if (k.nregs > written.len) return null;
    var deps: u64 = 0;
    for (k.code) |i| {
        const ops = [3]u32{ i.a, i.b, i.c };
        const cnt: usize = switch (i.kind) {
            .un, .input, .konst => 1,
            .bin => 2,
            .sel => 3,
        };
        for (ops[0..cnt]) |r| {
            if (r < k.nin and !written[r]) deps |= @as(u64, 1) << @intCast(r);
        }
        written[i.d] = true;
    }
    for (k.outs[k.outs.len - n ..]) |o| {
        if (o < k.nin and !written[o]) deps |= @as(u64, 1) << @intCast(o);
    }
    if (@popCount(deps) != 1) return null;
    return @ctz(deps);
}

/// Carriles del bucle sin código nativo: con más carriles, cada instrucción interpretada hace
/// más trabajo por cada vez que se despacha (el bucle nativo es de W)
const WIDE = 16;

fn laneWidth(ph: *const Phase) usize {
    return if (ph.step.native_loop != null or ph.depth > 64) W else WIDE;
}

/// Memoria de los registros de un paso y de su sonda (múltiplo de 128 bytes, para que la fase
/// siguiente quede alineada para vectores de WIDE carriles).
fn phaseBytes(ph: *const Phase) usize {
    if (ph.batch) return std.mem.alignForward(usize, batchBytes(ph), 128);
    return std.mem.alignForward(usize, 2 * ph.step.nregs * laneWidth(ph) * @sizeOf(f64), 128);
}

/// El paso `k` (de D variables) con los registros de entrada y de salida intercambiados: lee el
/// estado donde `k` deja el suyo y lo deja donde `k` lo lee. Es un renombrado de registros, así
/// que calcula lo mismo. null si alguna salida que cambia de registro es una constante, otra
/// entrada o la de otra variable.
fn swapKernel(gpa: std.mem.Allocator, k: *const Kernel, D: usize) Err!?Kernel {
    const sig = try gpa.alloc(u32, k.nregs);
    defer gpa.free(sig);
    for (sig, 0..) |*v, i| v.* = @intCast(i);
    for (0..D) |j| {
        const o = k.outs[j];
        if (o == j) continue;
        if (o < D or sig[o] != o) return null;
        for (k.consts) |kc| {
            if (kc.reg == o) return null;
        }
        sig[j] = o;
        sig[o] = @intCast(j);
    }
    const mapr = struct {
        fn f(s: []const u32, r: u32) u32 {
            return if (r < s.len) s[r] else r;
        }
    }.f;
    const code = try gpa.dupe(KIns, k.code);
    errdefer gpa.free(code);
    for (code) |*i| {
        i.a = mapr(sig, i.a);
        i.b = mapr(sig, i.b);
        i.c = mapr(sig, i.c);
        i.d = mapr(sig, i.d);
    }
    const outs = try gpa.alloc(u32, k.outs.len);
    errdefer gpa.free(outs);
    for (outs, k.outs) |*o, ko| o.* = mapr(sig, ko);
    const consts = try gpa.dupe(KConst, k.consts);
    return .{ .nin = k.nin, .nregs = k.nregs, .consts = consts, .code = code, .outs = outs };
}

/// ¿Sirve el motor por lotes? Hace falta el reparto en núcleo y contadores, y que ninguna
/// salida de un contador comparta registro con otra salida (el salto de periodo la escribe).
fn batchOk(ph: *const Phase) bool {
    const D = ph.depth;
    if (!ph.keep_in or !ph.detect or D > 64 or ph.core.len + ph.counters.len != D) return false;
    const outs = ph.step.outs;
    for (ph.counters) |k| {
        for (0..D) |j| {
            if (j != k and outs[j] == outs[k]) return false;
        }
    }
    return true;
}

// ------------------------------------------------------------------ motor por lotes

/// Carriles del motor por lotes (bucle sin código nativo). Cada instrucción del paso se aplica
/// de una vez a todos los carriles activos, en un bucle sin despacho por medio: el coste de
/// interpretar se reparte entre NB carriles en vez de W o WIDE.
const NB = 256;
const NC = NB / W; // trozos de W carriles por registro
/// Paso entre registros, en trozos y en carriles: uno más que NC, para que dos registros no
/// disten un múltiplo de 4 KB (con 2 KB justos, la escritura de un registro y la lectura de otro
/// a 4 KB se toman por dependientes en x86 y el bucle se atasca).
const NCS = NC + 1;
const NBS = NCS * W;
/// Pasos entre puestas de la tortuga de ventana (la de todos los carriles a la vez): ve los
/// periodos de hasta WINB pasos poco después de que empiecen.
const WINB = 64;
/// La tortuga de Brent (para periodos de más de WINB, raros) solo se compara en los pasos
/// múltiplos de BRK, y se pone siempre en uno de ellos: así un periodo P se ve a lo sumo con
/// P * BRK pasos, y la comprobación de cada paso es más barata.
const BRK = 8;
/// Pasos entre comprobaciones de sucesos (divide a BRK y a WINB).
const CHK = 4;
/// Pasos que da cada punto de evalStream antes del motor por lotes, todos a la vez y sin
/// buscar ciclos (ver Batch.prerun): los que para entonces ya no cambian (en un fractal, los
/// que escapan pronto, casi todos) no pasan por fill, handle ni retire.
const PRE = 8;

/// Memoria de una fase por lotes: registros (nregs x NBS), tortugas (2 x D x NB) y 8 datos por
/// carril (NB cada uno).
fn batchBytes(ph: *const Phase) usize {
    return (ph.step.nregs * NBS + (2 * ph.depth + 8) * NB) * @sizeOf(f64);
}

// ------------------------------------------------------------------ pares (motor por lotes)

/// Instrucción del motor por lotes: una de Kernel o un par "t = a op1 b; d = t op2 ..." en el
/// que t no pasa por memoria (se guarda en d1 solo si alguien más lo lee). El motor aplica cada
/// instrucción a todos los trozos seguidos, leyendo y escribiendo los registros en memoria: en
/// un par se ahorra la lectura de t y, casi siempre, su escritura. `fop` junta clase,
/// operaciones y posición de t en un solo número (un solo salto para despacharla).
const PIns = struct {
    fop: u16,
    op: Op = .push, // para las operaciones sin versión en vector
    k: f64 = 0, // valor del operando constante (ver NK)
    st: bool = false, // par: guardar t en d1
    d: u32,
    a: u32,
    b: u32,
    c: u32 = 0, // par: el otro operando de la segunda (el primero, si es sel)
    e: u32 = 0, // par con sel: el otro operando
    d1: u32 = 0,
    f: u32 = 0, // trío y cuarteto: la condición del sel
    x: u32 = 0, // cuarteto: el otro operando de la tercera
};

// sueltas: 8 binarias + genérica, 9 unarias + genérica, sel, copia
const PBIN = [_]Op{ .add, .sub, .mul, .div, .lt, .le, .eq, .ne, .idiv, .mod, .@"and", .@"or", .xor };
const PUN = [_]Op{ .abs, .neg, .floor, .ceiling, .truncate, .round, .sqrt, .sin, .cos };
const P_UN = PBIN.len + 1;
const P_SEL = P_UN + PUN.len + 1;
const P_MOV = P_SEL + 1;
// pares: primera add/sub/mul; segunda binaria (t a la izquierda o a la derecha) o sel (t en
// a, b o c); con o sin guardar t
const P1 = [_]Op{ .add, .sub, .mul };
const P2 = [_]Op{ .add, .sub, .mul, .lt, .le };
const P_PB = P_MOV + 1; // P1 x P2 x 2 x 2
const P_PS = P_PB + P1.len * P2.len * 4; // P1 x 3 x 2
const P_T3 = P_PS + P1.len * 3 * 2; // P1 x P1 x 2 x 2
const P_T4 = P_T3 + P1.len * P1.len * 2 * 2; // P1 x P1 x P1 x 2 x 2 x 2
const P_END = P_T4 + P1.len * P1.len * P1.len * 2 * 2 * 2;
// enteros i32 (solo el motor en línea): IBIN, mod por constante y conversiones
const P_IB = P_END;
const P_IMODK = P_IB + IBIN.len;
const P_F2I = P_IMODK + 1;
const P_I2F = P_F2I + 1;
const P_ALL = P_I2F + 1;
/// Trozo de W enteros: en la primera mitad del trozo de f64 (mismo paso, así un registro
/// puede cambiar de tipo de una instrucción a otra sin que un trozo pise al siguiente)
const VI32 = @Vector(W, i32);

inline fn ldI(P: [*]const V, q: usize) VI32 {
    return @as(*const VI32, @ptrCast(&P[q])).*;
}

inline fn stI(P: [*]V, q: usize, v: VI32) void {
    @as(*VI32, @ptrCast(&P[q])).* = v;
}
/// Cada clase va en NK variantes según qué operando de fuera es una constante (ninguno, a, b,
/// c o e): ese operando se toma de un registro de la CPU en vez de cargarlo en cada trozo (el
/// bucle está limitado por las cargas). La última variante es b igual que a (x * x): una carga.
const NK = 6;

fn opIndex(comptime list: []const Op, op: Op) ?usize {
    for (list, 0..) |o, i| {
        if (o == op) return i;
    }
    return null;
}

fn readsReg(n: KIns, r: u32) bool {
    return n.a == r or ((n.kind == .bin or n.kind == .sel) and n.b == r) or (n.kind == .sel and n.c == r);
}

/// Si las instrucciones i e i+1 de `k` pueden ir en un par, ¿hay que guardar t?
fn pairNeed(k: *const Kernel, i: usize) ?bool {
    const code = k.code;
    if (i + 1 >= code.len) return null;
    const ins = code[i];
    if (ins.kind != .bin or opIndex(&P1, ins.op) == null) return null;
    const nx = code[i + 1];
    const t = ins.d;
    const in_a = nx.a == t;
    const in_b = (nx.kind == .bin or nx.kind == .sel) and nx.b == t;
    const in_c = nx.kind == .sel and nx.c == t;
    const uses = @as(u8, @intFromBool(in_a)) + @intFromBool(in_b) + @intFromBool(in_c);
    const o2 = if (nx.kind == .bin) opIndex(&P2, nx.op) else null;
    if (uses != 1 or (o2 == null and nx.kind != .sel)) return null;
    // ¿lo lee otra antes de pisarse, o es una salida?
    if (nx.d == t) return false;
    var j = i + 2;
    while (j < code.len) : (j += 1) {
        if (readsReg(code[j], t)) return true;
        if (code[j].d == t) return false;
    }
    for (k.outs) |o| {
        if (o == t) return true;
    }
    return false;
}

/// ¿Tiene que ir `y` detrás de `x` (x antes en el código)? Si y lee lo que escribe x, escribe
/// lo que x lee o escribe lo mismo.
fn mustFollow(x: KIns, y: KIns) bool {
    return readsReg(y, x.d) or readsReg(x, y.d) or x.d == y.d;
}

/// El mismo código reordenado para formar más pares: tras una instrucción que puede abrir un par
/// se adelanta, si se puede, la primera que lee su resultado (los registros se reutilizan, así
/// que solo si no tiene que ir detrás de ninguna de las que salta). Cada carril hace las mismas
/// operaciones con los mismos valores: solo cambia el orden entre operaciones independientes.
fn schedule(gpa: std.mem.Allocator, code: []const KIns) Err![]KIns {
    const WIN = 64; // instrucciones que se miran hacia delante
    const n = code.len;
    const out = try gpa.alloc(KIns, n);
    errdefer gpa.free(out);
    const done = try gpa.alloc(bool, n);
    defer gpa.free(done);
    @memset(done, false);
    var first: usize = 0; // primera sin emitir
    var no: usize = 0;
    while (no < n) {
        var pick = first;
        if (no > 0) {
            const last = out[no - 1];
            if (last.kind == .bin and opIndex(&P1, last.op) != null) {
                var j = first;
                const lim = @min(n, first + WIN);
                search: while (j < lim) : (j += 1) {
                    if (done[j]) continue;
                    const y = code[j];
                    if (readsReg(y, last.d)) {
                        const pairable = (y.kind == .bin and opIndex(&P2, y.op) != null) or y.kind == .sel;
                        if (!pairable) break;
                        for (first..j) |q| {
                            if (!done[q] and mustFollow(code[q], y)) break :search;
                        }
                        pick = j;
                        break;
                    }
                    // otra que escribe t: la que lo lea después ya no lee este
                    if (y.d == last.d) break;
                }
            }
        }
        out[no] = code[pick];
        no += 1;
        done[pick] = true;
        while (first < n and done[first]) first += 1;
    }
    return out;
}

/// El código de `k` para el motor por lotes, con pares donde se pueda (si un par tiene que
/// guardar t y el siguiente no, mejor el siguiente).
fn buildPairs(gpa: std.mem.Allocator, k0: *const Kernel) Err![]PIns {
    const code = try schedule(gpa, k0.code);
    defer gpa.free(code);
    var kk = k0.*;
    kk.code = code;
    const k = &kk;
    var out: std.ArrayList(PIns) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < code.len) {
        const ins = code[i];
        if (pairNeed(k, i)) |need| if (!(need and pairNeed(k, i + 1) == false)) {
            const o1 = opIndex(&P1, ins.op).?;
            const nx = code[i + 1];
            const t = ins.d;
            const in_a = nx.a == t;
            const in_b = (nx.kind == .bin or nx.kind == .sel) and nx.b == t;
            const o2 = if (nx.kind == .bin) opIndex(&P2, nx.op) else null;
            const sti: usize = @intFromBool(need);
            var p: PIns = .{ .fop = 0, .st = need, .d = nx.d, .a = ins.a, .b = ins.b, .d1 = t };
            if (o2) |oi2| {
                p.c = if (in_a) nx.b else nx.a;
                p.fop = @intCast(P_PB + ((o1 * P2.len + oi2) * 2 + @intFromBool(in_b)) * 2 + sti);
                // trío: el resultado u del par solo lo lee un sel siguiente, como valor (el patrón
                // "si cond, nuevo valor; si no, el de antes" de los bucles): u no pasa por memoria
                // cuarteto: lo mismo con una tercera add/sub/mul entre el par y el sel
                if (!need and oi2 < P1.len and pairNeed(k, i + 1) == false and code[i + 2].kind == .bin and
                    opIndex(&P1, code[i + 2].op) != null and pairNeed(k, i + 2) == false and
                    code[i + 3].kind == .sel and code[i + 3].a != code[i + 2].d)
                {
                    const th = code[i + 2];
                    const sl = code[i + 3];
                    const r3 = th.b == nx.d; // u a la derecha de la tercera
                    const upos2 = sl.c == th.d;
                    var p4 = p;
                    p4.d = sl.d;
                    p4.f = sl.a;
                    p4.x = if (r3) th.a else th.b;
                    p4.e = if (upos2) sl.b else sl.c;
                    const o3 = opIndex(&P1, th.op).?;
                    p4.fop = @intCast(P_T4 + ((((o1 * P1.len + oi2) * P1.len + o3) * 2 + @intFromBool(in_b)) * 2 + @intFromBool(r3)) * 2 + @intFromBool(upos2));
                    try out.append(gpa, withConstR(k, p4, &[4]u32{ p4.a, p4.b, p4.c, p4.x }, 4));
                    i += 4;
                    continue;
                }
                if (!need and oi2 < P1.len and pairNeed(k, i + 1) == false and code[i + 2].kind == .sel and code[i + 2].a != nx.d) {
                    const sl = code[i + 2];
                    const upos2 = sl.c == nx.d;
                    var p3 = p;
                    p3.d = sl.d;
                    p3.f = sl.a;
                    p3.e = if (upos2) sl.b else sl.c;
                    p3.fop = @intCast(P_T3 + ((o1 * P1.len + oi2) * 2 + @intFromBool(in_b)) * 2 + @intFromBool(upos2));
                    try out.append(gpa, withConst(k, p3, 4));
                    i += 3;
                    continue;
                }
            } else {
                // sel: t en la posición pos; los otros dos operandos, en orden, en c y e
                const pos: usize = if (in_a) 0 else if (in_b) 1 else 2;
                p.c = if (pos == 0) nx.b else nx.a;
                p.e = if (pos == 2) nx.b else nx.c;
                p.fop = @intCast(P_PS + (o1 * 3 + pos) * 2 + sti);
            }
            try out.append(gpa, withConst(k, p, if (o2 != null) 3 else 4));
            i += 2;
            continue;
        };
        var p: PIns = .{ .fop = 0, .op = ins.op, .d = ins.d, .a = ins.a, .b = ins.b, .c = ins.c };
        p.fop = switch (ins.kind) {
            .bin => @intCast(opIndex(&PBIN, ins.op) orelse PBIN.len),
            .un => @intCast(P_UN + (opIndex(&PUN, if (ins.op == .cvi) .truncate else ins.op) orelse PUN.len)),
            .sel => P_SEL,
            .input, .konst => P_MOV,
        };
        // operandos de fuera que pueden ser constantes: a y b en una binaria; a, b y c en sel
        const nop: usize = if (p.fop < PBIN.len) 2 else if (p.fop == P_SEL) 3 else 0;
        try out.append(gpa, withConst(k, p, nop));
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// `p` con fop en la variante de su primer operando de fuera (de los `nop` primeros de a, b,
/// c, e) que sea una constante del núcleo.
fn withConst(k: *const Kernel, p: PIns, nop: usize) PIns {
    return withConstR(k, p, &[4]u32{ p.a, p.b, p.c, p.e }, nop);
}

/// withConst con los operandos de fuera en otro orden (`regs`; en el cuarteto, x va cuarto).
fn withConstR(k: *const Kernel, p: PIns, regs: []const u32, nop: usize) PIns {
    var r = p;
    r.fop = p.fop * NK;
    if (nop != 0 and p.fop != P_SEL and p.a == p.b) {
        r.fop += NK - 1;
        return r;
    }
    for (regs[0..nop], 1..) |reg, km| {
        for (k.consts) |kc| {
            if (kc.reg == reg) {
                r.fop += @intCast(km);
                r.k = kc.v;
                return r;
            }
        }
    }
    return r;
}

/// Operando de fuera: del registro en memoria o, si es la constante, de K.
inline fn ld(comptime isk: bool, P: [*]const V, q: usize, K: V) V {
    return if (isk) K else P[q];
}

inline fn pbin(comptime op: Op, a: V, b: V) V {
    return vbin(W, op, a, b);
}

/// El programa de pares sobre los `nch` primeros trozos de cada registro (las mismas
/// operaciones que Kernel.run, en el mismo orden).
/// Una instrucción suelta (sin pares) sobre los `nch` primeros trozos de cada registro, con S
/// trozos por registro: las de f64 (PBIN, genérica, unarias, sel, copia y constante) y las
/// enteras del motor en línea. La comparten runPairs y runLineCode.
inline fn execSingle(comptime xk: usize, comptime S: usize, i: PIns, R: [*]V, nch: usize) void {
    const zero: V = @splat(0);
    const A = R + i.a * S;
    const B = R + i.b * S;
    const C = R + i.c * S;
    const Dd = R + i.d * S;
    const K: V = @splat(i.k);
    const x = xk / NK;
    const km = xk % NK;
    const ka = km == 1;
    const kb = km == 2;
    const kc = km == 3;
    const sq = km == NK - 1; // b es a
    if (x >= P_IB) {
        if (x == P_F2I or x == P_I2F) {
            if (km != 0) unreachable;
            // valores enteros exactos que caben en i32 (buildLine): sin pérdida
            if (x == P_F2I) {
                for (0..nch) |q| stI(Dd, q, @intFromFloat(A[q]));
            } else for (0..nch) |q| Dd[q] = @floatFromInt(ldI(A, q));
        } else if (x == P_IMODK) {
            // x en [0, 2^24) y 1 <= y < 2^24: el cociente en f32 con el inverso se
            // equivoca como mucho en 1 (error relativo < 2^-23 sobre x / y < 2^24 / y,
            // y con y = 1 o 2 el inverso es exacto); se corrige con un paso
            if (km != 2) unreachable;
            const VF = @Vector(W, f32);
            const yf = @abs(@trunc(i.k));
            const y: VI32 = @splat(@intFromFloat(yf));
            const inv: VF = @splat(1 / @as(f32, @floatCast(yf)));
            const z: VI32 = @splat(0);
            for (0..nch) |q| {
                const xv = ldI(A, q);
                const qv: VI32 = @intFromFloat(@as(VF, @floatFromInt(xv)) * inv);
                var r = xv -% qv *% y;
                r = @select(i32, r < z, r +% y, r);
                r = @select(i32, r >= y, r -% y, r);
                stI(Dd, q, r);
            }
        } else {
            if (km > 2 and !sq) unreachable;
            const KI: VI32 = if (ka or kb) @splat(@as(i32, @intFromFloat(i.k))) else @splat(0);
            for (0..nch) |q| {
                const a = if (ka) KI else ldI(A, q);
                const b = if (sq) a else if (kb) KI else ldI(B, q);
                stI(Dd, q, switch (IBIN[x - P_IB]) {
                    .add => a +% b,
                    .sub => a -% b,
                    .mul => a *% b,
                    .@"and" => a & b,
                    .@"or" => a | b,
                    .xor => a ^ b,
                    else => unreachable,
                });
            }
        }
    } else if (x < P_UN) {
        if (x == PBIN.len) {
            if (km != 0) unreachable;
            for (0..nch) |q| {
                var r: V = undefined;
                inline for (0..W) |l| r[l] = ps.op2(i.op, A[q][l], B[q][l]);
                Dd[q] = r;
            }
        } else {
            if (km > 2 and !sq) unreachable;
            // mod por una constante: con su inverso, sin dividir (si no se sale del
            // tramo exacto; si no, como las demás)
            modk: {
                if (comptime !(PBIN[x] == .mod and kb)) break :modk;
                const y = @abs(@trunc(i.k));
                if (!(y >= 1 and y < EXACT / 2)) break :modk;
                const yv: V = @splat(y);
                const inv: V = @splat(1 / y);
                for (0..nch) |q| Dd[q] = vmodK(W, A[q], yv, inv) orelse vmod(W, A[q], K);
                return;
            }
            for (0..nch) |q| {
                const a = ld(ka, A, q, K);
                Dd[q] = pbin(PBIN[x], a, if (sq) a else ld(kb, B, q, K));
            }
        }
    } else if (x < P_SEL) {
        if (km != 0) unreachable;
        const oi = x - P_UN;
        if (oi == PUN.len) {
            for (0..nch) |q| {
                var r: V = undefined;
                inline for (0..W) |l| r[l] = ps.op1(i.op, A[q][l]);
                Dd[q] = r;
            }
        } else for (0..nch) |q| {
            const a = A[q];
            Dd[q] = switch (PUN[oi]) {
                .abs => @abs(a),
                .neg => -a,
                .floor => @floor(a),
                .ceiling => @ceil(a),
                .truncate => @trunc(a),
                .round => @floor(a + @as(V, @splat(0.5))),
                .sqrt => @sqrt(@max(zero, a)),
                .sin => vtrig(W, a, false),
                .cos => vtrig(W, a, true),
                else => unreachable,
            };
        }
    } else if (x == P_SEL) {
        if (km > 3) unreachable;
        for (0..nch) |q| Dd[q] = @select(f64, ld(ka, A, q, K) != zero, ld(kb, B, q, K), ld(kc, C, q, K));
    } else if (x == P_MOV) {
        // con a constante: la constante en todos los carriles (motor en línea)
        if (km > 1) unreachable;
        for (0..nch) |q| Dd[q] = ld(ka, A, q, K);
    } else unreachable;
}

fn runPairs(pc: []const PIns, R: [*]V, nch: usize) void {
    @setEvalBranchQuota(100000);
    const zero: V = @splat(0);
    for (pc) |i| {
        const A = R + i.a * NCS;
        const B = R + i.b * NCS;
        const C = R + i.c * NCS;
        const Dd = R + i.d * NCS;
        const K: V = @splat(i.k);
        switch (i.fop) {
            inline 0...P_END * NK - 1 => |xk| {
                const x = xk / NK;
                const km = xk % NK;
                const ka = km == 1;
                const kb = km == 2;
                const kc = km == 3;
                const ke = km == 4;
                const sq = km == NK - 1; // b es a
                if (x < P_PB) {
                    execSingle(xk, NCS, i, R, nch);
                } else if (x < P_PS) {
                    if (km == 4) unreachable;
                    const y = x - P_PB;
                    const st = y % 2 != 0;
                    const right = (y / 2) % 2 != 0; // t a la derecha de la segunda
                    const o2 = P2[(y / 4) % P2.len];
                    const o1 = P1[y / 4 / P2.len];
                    const D1 = R + i.d1 * NCS;
                    for (0..nch) |q| {
                        const a = ld(ka, A, q, K);
                        const t = pbin(o1, a, if (sq) a else ld(kb, B, q, K));
                        if (st) D1[q] = t;
                        const c = ld(kc, C, q, K);
                        Dd[q] = if (right) pbin(o2, c, t) else pbin(o2, t, c);
                    }
                } else if (x >= P_T4) {
                    const y = x - P_T4;
                    const upos2 = y % 2 != 0;
                    const r3 = (y / 2) % 2 != 0;
                    const right = (y / 4) % 2 != 0;
                    const o3 = P1[(y / 8) % P1.len];
                    const o2 = P1[(y / 8 / P1.len) % P1.len];
                    const o1 = P1[y / 8 / P1.len / P1.len];
                    const E = R + i.e * NCS;
                    const F = R + i.f * NCS;
                    const X = R + i.x * NCS;
                    for (0..nch) |q| {
                        const a = ld(ka, A, q, K);
                        const t = pbin(o1, a, if (sq) a else ld(kb, B, q, K));
                        const c = ld(kc, C, q, K);
                        const u = if (right) pbin(o2, c, t) else pbin(o2, t, c);
                        const xv = ld(ke, X, q, K);
                        const v = if (r3) pbin(o3, xv, u) else pbin(o3, u, xv);
                        const e = E[q];
                        const cn = F[q] != zero;
                        Dd[q] = if (upos2) @select(f64, cn, e, v) else @select(f64, cn, v, e);
                    }
                } else if (x >= P_T3) {
                    const y = x - P_T3;
                    const upos2 = y % 2 != 0; // u en la tercera posición del sel
                    const right = (y / 2) % 2 != 0;
                    const o2 = P1[(y / 4) % P1.len];
                    const o1 = P1[y / 4 / P1.len];
                    const E = R + i.e * NCS;
                    const F = R + i.f * NCS;
                    for (0..nch) |q| {
                        const a = ld(ka, A, q, K);
                        const t = pbin(o1, a, if (sq) a else ld(kb, B, q, K));
                        const c = ld(kc, C, q, K);
                        const u = if (right) pbin(o2, c, t) else pbin(o2, t, c);
                        const e = ld(ke, E, q, K);
                        const cn = F[q] != zero;
                        Dd[q] = if (upos2) @select(f64, cn, e, u) else @select(f64, cn, u, e);
                    }
                } else {
                    const y = x - P_PS;
                    const st = y % 2 != 0;
                    const pos = (y / 2) % 3;
                    const o1 = P1[y / 6];
                    const D1 = R + i.d1 * NCS;
                    const E = R + i.e * NCS;
                    for (0..nch) |q| {
                        const a = ld(ka, A, q, K);
                        const t = pbin(o1, a, if (sq) a else ld(kb, B, q, K));
                        if (st) D1[q] = t;
                        const c = ld(kc, C, q, K);
                        const e = ld(ke, E, q, K);
                        Dd[q] = switch (pos) {
                            0 => @select(f64, t != zero, c, e),
                            1 => @select(f64, c != zero, t, e),
                            else => @select(f64, c != zero, e, t),
                        };
                    }
                }
            },
            else => unreachable,
        }
    }
}

/// Paso con operaciones caras (sin/cos/sqrt/div): comprobar ciclos en cada paso y con ventana
/// más corta para no gastar pasos de más en órbitas ya convergidas.
fn hasHeavyOp(s: *const Kernel) bool {
    for (s.code) |ci| {
        if ((ci.kind == .un and (ci.op == .sin or ci.op == .cos or ci.op == .sqrt)) or
            (ci.kind == .bin and ci.op == .div))
            return true;
    }
    return false;
}

const Batch = struct {
    c: *const Compiled,
    ph: *const Phase,
    R: [*]V,
    Rf: [*]f64,
    T: [*]u64, // tortuga de Brent, todas las variables: T[k * NB + l]
    T2: [*]u64, // tortuga de ventana (se pone en todos los carriles cada WINB pasos)
    meta: [*]Meta,
    nxt: [*]u64, // min(tdue, tend): un solo dato que mirar en cada paso
    inact: [*]u64, // todo unos: hueco, o carril que ya no busca ciclos
    /// cola de estados de entrada (paso sd); sin `qid`, los resultados vuelven a su sitio
    qst: []f64 = &.{},
    qid: ?[]const u32 = null,
    next: usize = 0,
    cnt: usize = 0,
    /// con `qid`: estados terminados (paso sd) y su identificador
    dst: []f64 = &.{},
    did: []u32 = &.{},
    nd: usize = 0,
    nact: usize = 0,
    g: u64 = 0,
    /// cota inferior del primer paso de fin (tend) de los carriles activos
    mtend: u64 = std.math.maxInt(u64),
    /// pasos que los puntos de la cola ya han dado (prerun)
    pre: u64 = 0,
    t2reset: u64 = 0,
    steps: u64 = 0,
    holes: [NB]u16 = undefined,
    nholes: usize = 0,
    perm: bool = false,
    mvk: [64]u32 = undefined, // variables que cambian de registro al pasar de salida a entrada
    nmv: usize = 0,
    chk: [2]u32 = undefined,
    nchk: usize = 0,
    nchk2: usize = 0, // variables del filtro si da demasiados sucesos en balde
    nhandle: u64 = 0, // carriles atendidos en esta ventana
    wsteps: u64 = 0, // `steps` al empezar la ventana
    /// registro donde está ahora cada variable (entrada del próximo paso) y donde deja el
    /// paso su nuevo valor; con step2 se intercambian en cada paso
    inr: [64]u32 = undefined,
    outr: [64]u32 = undefined,
    alt: bool = false, // alterna step y step2
    odd: bool = false, // el próximo paso es step2
    chk_step: u64 = CHK,
    winb: u64 = WINB,

    const NONE: u64 = std.math.maxInt(u64);
    /// Valor imposible para una tortuga recién puesta (un NaN señalizador: ninguna operación
    /// lo da, y las entradas vienen de números del PDF): no coincide hasta que se ponga de verdad.
    const SENT: u64 = 0x7ff0_0000_dead_0001;

    /// Datos de un carril que solo se miran en handle (juntos: una sola línea de caché).
    const Meta = struct {
        start: u64, // paso global en que empezó el carril (itv = g - start; se adelanta al saltar)
        tstart: u64, // paso en que se puso la tortuga de Brent
        pow: u64,
        tdue: u64, // próximo salto de la tortuga (tstart + pow)
        tend: u64, // paso en que termina (start + count)
        pix: u64, // punto del carril (NONE: hueco)
    };
    const LIM: f64 = 4503599627370496.0; // 2^52

    fn init(b: *Batch, c: *const Compiled, ph: *const Phase, mem: [*]u8) void {
        const s = &ph.step;
        const D = ph.depth;
        const nr = s.nregs;
        const u: [*]u64 = @ptrCast(@alignCast(mem));
        b.* = .{
            .c = c,
            .ph = ph,
            .R = @ptrCast(@alignCast(mem)),
            .Rf = @ptrCast(@alignCast(mem)),
            .T = u + nr * NBS,
            .T2 = u + nr * NBS + D * NB,
            .nxt = u + nr * NBS + 2 * D * NB,
            .inact = u + nr * NBS + (2 * D + 1) * NB,
            .meta = @ptrCast(u + nr * NBS + (2 * D + 2) * NB),
        };
        for (s.consts) |kc| {
            for (0..NC) |q| b.R[kc.reg * NCS + q] = @splat(kc.v);
        }
        @memset(b.nxt[0..NB], NONE);
        @memset(b.inact[0..NB], NONE);
        for (b.meta[0..NB]) |*mt| mt.pix = NONE;
        // salidas -> entradas: las variables que cambian de registro; con una salida que es
        // otra entrada hay que copiar con un intermedio
        for (0..D) |k| {
            if (s.outs[k] < D and s.outs[k] != k) b.perm = true;
            if (s.outs[k] != k) {
                b.mvk[b.nmv] = @intCast(k);
                b.nmv += 1;
            }
            b.inr[k] = @intCast(k);
            b.outr[k] = s.outs[k];
        }
        b.alt = ph.step2 != null;
        // Filtro de sucesos: una variable del núcleo que cambia (las que pasan sin cambiar
        // siempre coinciden); handle comprueba luego todo el núcleo. Si esa variable se repite
        // a menudo sin que lo haga el resto (handle en balde), se mira también otra.
        for (ph.core) |k| {
            if (s.outs[k] != k and b.nchk2 < b.chk.len) {
                b.chk[b.nchk2] = k;
                b.nchk2 += 1;
            }
        }
        b.nchk = @min(b.nchk2, 1);
        if (hasHeavyOp(s)) {
            b.chk_step = 1;
            b.winb = 32;
        }
    }

    /// valor de la variable k tras el paso (en handle) y de antes del paso
    inline fn new(b: *const Batch, k: usize, l: usize) f64 {
        return b.Rf[b.outr[k] * NBS + l];
    }
    inline fn old(b: *const Batch, k: usize, l: usize) f64 {
        return b.Rf[b.inr[k] * NBS + l];
    }

    /// Pone en el carril l el punto p de la cola, con las tortugas en su estado inicial.
    fn fill(b: *Batch, l: usize, p: usize) void {
        const st = b.qst[p * b.c.sd ..][0..b.ph.depth];
        // la tortuga de ventana, en el estado inicial (el punto puede llegar ya en su ciclo,
        // p. ej. tras un bucle anterior); la de Brent, sin poner hasta su primer salto: basta
        // con que no coincidan las variables del filtro (sin filtro, el núcleo no cambia nunca
        // y el primer paso ya lo ve)
        for (st, 0..) |v, k| {
            b.Rf[b.inr[k] * NBS + l] = v;
            b.T2[k * NB + l] = @bitCast(v);
        }
        for (b.chk[0..b.nchk]) |k| b.T[k * NB + l] = SENT;
        b.meta[l].start = b.g;
        b.meta[l].tstart = b.g;
        b.meta[l].pow = b.winb;
        // la tortuga se pone siempre en pasos múltiplos de BRK (ver BRK)
        b.meta[l].tdue = (b.g + b.winb + BRK - 1) / BRK * BRK;
        b.meta[l].tend = b.g + b.ph.count - b.pre;
        b.mtend = @min(b.mtend, b.meta[l].tend);
        b.nxt[l] = @min(b.meta[l].tdue, b.meta[l].tend);
        b.inact[l] = 0;
        b.meta[l].pix = if (b.qid) |ids| ids[p] else p;
    }

    /// Los k primeros pasos (k < count) de los n estados de `st` (paso sd), de NB en NB, sin
    /// sucesos ni tortugas; en st queda el estado tras ellos y fin[p] dice si el último paso no
    /// lo cambió (punto fijo: es ya el estado final). Usa los registros de `b` (un Batch aparte
    /// del que lleva los carriles).
    fn prerun(b: *Batch, st: []f64, n: usize, k: u64, fin: []bool) void {
        const D = b.ph.depth;
        const sd = b.c.sd;
        const inr0 = b.inr;
        const outr0 = b.outr;
        const odd0 = b.odd;
        defer {
            b.inr = inr0;
            b.outr = outr0;
            b.odd = odd0;
        }
        var g0: usize = 0;
        while (g0 < n) : (g0 += NB) {
            const nl = @min(NB, n - g0);
            const nch = (nl + W - 1) / W;
            b.inr = inr0;
            b.outr = outr0;
            b.odd = odd0;
            // los carriles de relleno del último trozo, copia del último punto (valores normales)
            for (0..D) |v| {
                const r = b.Rf + b.inr[v] * NBS;
                for (0..nch * W) |l| r[l] = st[(g0 + @min(l, nl - 1)) * sd + v];
            }
            var s: u64 = 0;
            while (true) {
                if (if (b.odd) b.ph.batch_nat2 else b.ph.batch_nat) |nat| {
                    const bf: jit.LoopFn = @ptrCast(nat.f);
                    bf(@ptrCast(@alignCast(b.R)), &jit.KTAB, nch);
                } else {
                    runPairs(if (b.odd) b.ph.prog2 else b.ph.prog, b.R, nch);
                }
                s += 1;
                if (s == k) break;
                b.advance(nch);
            }
            for (0..nl) |l| {
                var core_same = true;
                for (b.ph.core) |v| {
                    if (@as(u64, @bitCast(b.new(v, l))) != @as(u64, @bitCast(b.old(v, l)))) core_same = false;
                }
                for (0..D) |v| {
                    st[(g0 + l) * sd + v] = b.new(v, l);
                }
                var done = false;
                if (core_same) {
                    var all_same = true;
                    for (b.ph.counters) |v| {
                        if (@as(u64, @bitCast(b.new(v, l))) != @as(u64, @bitCast(b.old(v, l)))) all_same = false;
                    }
                    if (all_same) {
                        done = true;
                    } else if (b.ph.detect) {
                        const rem: f64 = @floatFromInt(b.ph.count - k);
                        var ok = true;
                        for (b.ph.counters) |v| {
                            const cur = b.new(v, l);
                            const pv = b.old(v, l);
                            const inc = rem * (cur - pv);
                            const fv = cur + inc;
                            if (@trunc(cur) != cur or @trunc(pv) != pv or @abs(cur) >= LIM or @abs(pv) >= LIM or @abs(inc) >= LIM or @abs(fv) >= LIM) ok = false;
                        }
                        if (ok) {
                            for (b.ph.counters) |v| {
                                const cur = b.new(v, l);
                                const pv = b.old(v, l);
                                st[(g0 + l) * sd + v] = cur + rem * (cur - pv);
                            }
                            done = true;
                        }
                    }
                }
                fin[g0 + l] = done;
            }
        }
    }

    /// Lleva el carril src (ya con su estado en las entradas) al hueco dst.
    fn move(b: *Batch, dst: usize, src: usize) void {
        for (0..b.ph.depth) |k| {
            const r = b.inr[k] * NBS;
            b.Rf[r + dst] = b.Rf[r + src];
            b.T[k * NB + dst] = b.T[k * NB + src];
            b.T2[k * NB + dst] = b.T2[k * NB + src];
        }
        b.meta[dst] = b.meta[src];
        b.nxt[dst] = b.nxt[src];
        b.inact[dst] = b.inact[src];
        b.nxt[src] = NONE;
        b.inact[src] = NONE;
        b.meta[src].pix = NONE;
    }

    /// Escribe el estado final del carril l y lo deja como hueco (se rellena tras el paso).
    fn retire(b: *Batch, l: usize) void {
        const sd = b.c.sd;
        const st = if (b.qid == null) b.qst[b.meta[l].pix * sd ..][0..b.ph.depth] else blk: {
            b.did[b.nd] = @intCast(b.meta[l].pix);
            b.nd += 1;
            break :blk b.dst[(b.nd - 1) * sd ..][0..b.ph.depth];
        };
        for (st, 0..) |*v, k| v.* = b.new(k, l);
        b.meta[l].pix = NONE;
        b.nxt[l] = NONE;
        b.inact[l] = NONE;
        b.holes[b.nholes] = @intCast(l);
        b.nholes += 1;
    }

    /// Los huecos del paso: puntos nuevos mientras queden; si no, se compacta con los últimos.
    fn refill(b: *Batch) void {
        var nh: usize = 0;
        for (b.holes[0..b.nholes]) |h| {
            if (b.next < b.cnt) {
                b.fill(h, b.next);
                b.next += 1;
            } else {
                b.holes[nh] = h;
                nh += 1;
            }
        }
        for (b.holes[0..nh]) |h| {
            while (b.nact > 0 and b.meta[b.nact - 1].pix == NONE) b.nact -= 1;
            if (h >= b.nact) continue;
            b.move(h, b.nact - 1);
            b.nact -= 1;
        }
        while (b.nact > 0 and b.meta[b.nact - 1].pix == NONE) b.nact -= 1;
        b.nholes = 0;
    }

    /// El núcleo del carril l repite su estado de hace P pasos (`src`: los valores de entonces,
    /// como bits). Los contadores suben lo mismo en cada periodo: se saltan los periodos enteros
    /// que quedan (como en probeLanes, solo con enteros exactos) y el carril sigue los pasos que
    /// sobran, ya sin buscar ciclos. Devuelve true si el carril ha terminado.
    fn jump(b: *Batch, l: usize, P: u64, src: Prev) bool {
        const ph = b.ph;
        const rem = b.meta[l].tend - b.g;
        const qn = rem / P;
        const r = rem % P;
        const q: f64 = @floatFromInt(qn);
        var ok = true;
        for (ph.counters) |k| {
            const cur = b.new(k, l);
            const pv = b.prev(src, k, l);
            const inc = q * (cur - pv);
            const fin = cur + inc;
            if (@trunc(cur) != cur or @trunc(pv) != pv or @abs(cur) >= LIM or @abs(pv) >= LIM or @abs(inc) >= LIM or @abs(fin) >= LIM) ok = false;
        }
        if (ok) {
            for (ph.counters) |k| {
                const o = b.outr[k] * NBS + l;
                const cur = b.Rf[o];
                const pv = b.prev(src, k, l);
                b.Rf[o] = cur + q * (cur - pv);
            }
            b.meta[l].start -%= qn * P;
            b.meta[l].tend = b.g + r;
            b.mtend = @min(b.mtend, b.meta[l].tend);
            if (r == 0) {
                b.retire(l);
                return true;
            }
        }
        b.inact[l] = NONE;
        b.meta[l].tdue = NONE;
        b.nxt[l] = b.meta[l].tend;
        return false;
    }

    /// De dónde sale el estado de hace P pasos: el de antes del paso o una tortuga.
    const Prev = enum { old, t, t2 };
    inline fn prev(b: *const Batch, src: Prev, k: usize, l: usize) f64 {
        return switch (src) {
            .old => b.old(k, l),
            .t => @bitCast(b.T[k * NB + l]),
            .t2 => @bitCast(b.T2[k * NB + l]),
        };
    }

    fn handle(b: *Batch, l: usize) void {
        b.nhandle += 1;
        const ph = b.ph;
        const D = ph.depth;
        const g = b.g;
        if (b.meta[l].tend == g) return b.retire(l);
        if (b.inact[l] == 0) {
            var core_same = true;
            for (ph.core) |k| {
                if (@as(u64, @bitCast(b.new(k, l))) != @as(u64, @bitCast(b.old(k, l)))) core_same = false;
            }
            if (core_same) {
                // nada cambia: punto fijo de todo el estado
                var all_same = true;
                for (ph.counters) |k| {
                    if (@as(u64, @bitCast(b.new(k, l))) != @as(u64, @bitCast(b.old(k, l)))) all_same = false;
                }
                if (all_same) return b.retire(l);
                if (b.jump(l, 1, .old)) return;
            } else {
                var teq = true;
                var t2eq = true;
                for (ph.core) |k| {
                    const nb: u64 = @bitCast(b.new(k, l));
                    if (nb != b.T[k * NB + l]) teq = false;
                    if (nb != b.T2[k * NB + l]) t2eq = false;
                }
                if (teq) {
                    if (b.jump(l, g - b.meta[l].tstart, .t)) return;
                } else if (t2eq) {
                    if (b.jump(l, g - @max(b.t2reset, b.meta[l].start), .t2)) return;
                }
            }
        }
        if (b.meta[l].tdue == g) {
            // Brent: la tortuga salta a la liebre
            for (0..D) |k| b.T[k * NB + l] = @bitCast(b.new(k, l));
            b.meta[l].tstart = g;
            b.meta[l].pow *= 2;
            b.meta[l].tdue = g + b.meta[l].pow;
        }
        b.nxt[l] = @min(b.meta[l].tdue, b.meta[l].tend);
    }

    /// Los trozos con algún carril que atender (`evq`) y qué carriles (`evm`): núcleo igual que
    /// antes del paso o que una tortuga, o paso de Brent o de fin. Solo con las variables del
    /// filtro (chk): handle comprueba el resto. Sin `eq`, solo los pasos de fin y de Brent.
    fn scan(b: *const Batch, comptime brent: bool, comptime eq: bool, nch: usize, evq: *[NC]u16, evm: *[NC]u8) usize {
        return switch (if (eq) b.nchk else 0) {
            inline 0...2 => |nk| b.scanK(brent, eq, nk, nch, evq, evm),
            else => unreachable,
        };
    }

    /// scan con las nk variables del filtro fijas (direcciones fuera del bucle).
    inline fn scanK(b: *const Batch, comptime brent: bool, comptime eq: bool, comptime nk: usize, nch: usize, evq: *[NC]u16, evm: *[NC]u8) usize {
        const VUq = @Vector(W, u64);
        const z: VUq = @splat(0);
        const gv: VUq = @splat(b.g);
        const nxtv: [*]const VUq = @ptrCast(@alignCast(b.nxt));
        const inactv: [*]const VUq = @ptrCast(@alignCast(b.inact));
        var pn: [nk][*]const VUq = undefined;
        var po: [nk][*]const VUq = undefined;
        var pt: [nk][*]const VUq = undefined;
        var pt2: [nk][*]const VUq = undefined;
        inline for (0..nk) |j| {
            const k = b.chk[j];
            pn[j] = @ptrCast(b.R + b.outr[k] * NCS);
            po[j] = @ptrCast(b.R + b.inr[k] * NCS);
            pt[j] = @ptrCast(@alignCast(b.T + k * NB));
            pt2[j] = @ptrCast(@alignCast(b.T2 + k * NB));
        }
        var n: usize = 0;
        for (0..nch) |q| {
            var ev = nxtv[q] == gv;
            if (eq) {
                var dt: VUq = inactv[q];
                var dt2 = dt;
                var dc = dt;
                inline for (0..nk) |j| {
                    const nb = pn[j][q];
                    if (brent) dt |= nb ^ pt[j][q];
                    dt2 |= nb ^ pt2[j][q];
                    dc |= nb ^ po[j][q];
                }
                ev = ev | (dt2 == z) | (dc == z);
                if (brent) ev = ev | (dt == z);
            }
            const m: u8 = @bitCast(ev);
            evq[n] = @intCast(q);
            evm[n] = m;
            n += @intFromBool(m != 0);
        }
        return n;
    }

    /// ¿Queda trabajo (carriles activos o puntos en la cola)?
    fn busy(b: *const Batch) bool {
        return b.nact > 0 or b.next < b.cnt;
    }

    /// Salidas -> entradas tras un paso (los nch primeros trozos).
    inline fn advance(b: *Batch, nch: usize) void {
        const s = &b.ph.step;
        const D = b.ph.depth;
        if (b.alt) {
            // el próximo paso lee donde este ha escrito
            for (b.mvk[0..b.nmv]) |k| std.mem.swap(u32, &b.inr[k], &b.outr[k]);
            b.odd = !b.odd;
        } else if (!b.perm) {
            for (b.mvk[0..b.nmv]) |k| {
                const o = s.outs[k];
                for (0..nch) |q| b.R[k * NCS + q] = b.R[o * NCS + q];
            }
        } else {
            var tmpv: [64]V = undefined;
            for (0..nch) |q| {
                for (0..D) |k| tmpv[k] = b.R[s.outs[k] * NCS + q];
                for (0..D) |k| b.R[k * NCS + q] = tmpv[k];
            }
        }
    }

    /// Unos pasos de todos los carriles (rellenando antes los libres con la cola) y, tras el
    /// último, los sucesos.
    fn step(b: *Batch) void {
        while (b.nact < NB and b.next < b.cnt) {
            b.fill(b.nact, b.next);
            b.next += 1;
            b.nact += 1;
        }
        if (b.nact == 0) return;
        const D = b.ph.depth;
        const VUq = @Vector(W, u64);
        const T2v: [*]VUq = @ptrCast(@alignCast(b.T2));
        const nch = (b.nact + W - 1) / W;
        // Pasos seguidos sin mirar sucesos, hasta el próximo múltiplo de CHK (las igualdades se
        // siguen viendo después: un punto fijo no cambia y un ciclo vuelve a coincidir; los pasos
        // de Brent y de ventana son múltiplos de CHK), sin pasar nunca el primer fin de un carril
        // (ese paso sí es exacto).
        var ns: u64 = b.chk_step - b.g % b.chk_step;
        if (b.mtend - b.g < ns) ns = b.mtend - b.g;
        while (true) {
            if (if (b.odd) b.ph.batch_nat2 else b.ph.batch_nat) |nat| {
                const bf: jit.LoopFn = @ptrCast(nat.f);
                bf(@ptrCast(@alignCast(b.R)), &jit.KTAB, nch);
            } else {
                runPairs(if (b.odd) b.ph.prog2 else b.ph.prog, b.R, nch);
            }
            b.g += 1;
            b.steps += nch;
            ns -= 1;
            if (ns == 0) break;
            b.advance(nch);
        }
        // ¿algún carril que atender? (igual a una tortuga, núcleo sin cambios, Brent, fin)
        var evq: [NC]u16 = undefined;
        var evm: [NC]u8 = undefined;
        const nevq = if (b.g % BRK == 0)
            b.scan(true, true, nch, &evq, &evm)
        else if (b.g % b.chk_step == 0)
            b.scan(false, true, nch, &evq, &evm)
        else
            b.scan(false, false, nch, &evq, &evm);
        for (evq[0..nevq], evm[0..nevq]) |q, m0| {
            var m = m0;
            while (m != 0) {
                const bit: u3 = @intCast(@ctz(m));
                m &= m - 1;
                const l = q * W + bit;
                if (l < b.nact and b.meta[l].pix != NONE) b.handle(l);
            }
        }
        b.advance(nch);
        if (b.g >= b.mtend) {
            // el primer fin ya pasó: el siguiente (el mínimo de nxt es cota del de tend; si es
            // un paso de Brent, múltiplo de CHK, la parada no cuesta nada)
            const nxtv: [*]const VUq = @ptrCast(@alignCast(b.nxt));
            var mv: VUq = @splat(NONE);
            for (0..(b.nact + W - 1) / W) |q| mv = @min(mv, nxtv[q]);
            b.mtend = @reduce(.Min, mv);
        }
        if (b.nholes > 0) b.refill();
        // tortuga de ventana: en todos los carriles a la vez
        if (b.g % b.winb == 0) {
            const nch2 = (b.nact + W - 1) / W;
            for (0..D) |k| {
                const r = b.inr[k] * NCS;
                for (0..nch2) |q| T2v[k * NC + q] = @bitCast(b.R[r + q]);
            }
            b.t2reset = b.g;
            // más de un carril atendido por cada 8 pasos de carril: el filtro no filtra
            if (b.nchk < b.nchk2 and b.nhandle * 8 > (b.steps - b.wsteps) * W) b.nchk = b.nchk2;
            b.nhandle = 0;
            b.wsteps = b.steps;
        }
    }
};

/// Evalúa la fase `ph` (sin bucle nativo) sobre los cnt estados, NB carriles a la vez.
/// Resultado igual bit a bit que runLoop: cada carril hace sus pasos y los saltos de periodo
/// son los mismos (exactos).
fn runBatch(c: *const Compiled, ph: *const Phase, mem: [*]u8, states: []f64, cnt: usize) void {
    if (ph.count == 0) return;
    var b: Batch = undefined;
    b.init(c, ph, mem);
    b.qst = states;
    b.cnt = cnt;
    while (b.busy()) b.step();
    _ = stat_vec.fetchAdd(b.steps, .monotonic);
}

/// Aplica el núcleo `k` (sin bucle) a los cnt estados de `states` (paso sd), en su sitio.
fn runStates(k: *const Kernel, regs: []V, states: []f64, sd: usize, cnt: usize) void {
    const din = k.nin;
    const dout = k.outs.len;
    var g: usize = 0;
    while (g < cnt) : (g += W) {
        for (0..din) |j| {
            var v: V = @splat(0);
            for (0..W) |l| {
                if (g + l < cnt) v[l] = states[(g + l) * sd + j];
            }
            regs[j] = v;
        }
        k.run(W, regs);
        for (0..W) |l| {
            if (g + l >= cnt) break;
            for (0..dout) |j| states[(g + l) * sd + j] = regs[k.outs[j]][l];
        }
    }
}

fn getScratch(bytes: usize) ?[]align(128) u8 {
    if (tl_scratch.len < bytes) {
        if (tl_scratch.len > 0) @import("../heap.zig").page.free(tl_scratch);
        tl_scratch = &.{};
        const n = std.mem.alignForward(usize, bytes, 4096);
        tl_scratch = @import("../heap.zig").page.alignedAlloc(u8, .fromByteUnits(128), n) catch return null;
    }
    return tl_scratch[0..bytes];
}

// ------------------------------------------------------------------ compilación

const SigCtx = struct {
    pub fn hash(_: SigCtx, k: []const u32) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: SigCtx, a: []const u32, b: []const u32) bool {
        return std.mem.eql(u32, a, b);
    }
};

const SegMemo = struct { lo: usize, hi: usize, d: usize, dout: usize, cls: u32 };

/// Una instrucción con los destinos de salto relativos al comienzo del tramo.
inline fn relIns(ins: Ins, lo: usize) [2]u64 {
    var v: u64 = @bitCast(ins.val);
    var e: u64 = ins.end;
    if (ins.op == .jz or ins.op == .jmp) {
        v = @as(u64, @intFromFloat(ins.val)) -% lo;
        if (ins.end != 0) e = @as(u64, ins.end) -% lo;
    }
    return .{ (@as(u64, @intFromEnum(ins.op)) << 32) | (e & 0xffffffff), v };
}

fn segHash(code: []const Ins, lo: usize, hi: usize, d: usize) u64 {
    var h: u64 = d *% 0x9E3779B97F4A7C15 +% (hi - lo);
    for (code[lo..hi]) |ins| {
        const r = relIns(ins, lo);
        h = (h ^ r[0]) *% 0xFF51AFD7ED558CCD;
        h = std.math.rotl(u64, h, 31) ^ r[1];
        h *%= 0xC4CEB9FE1A85EC53;
    }
    return h ^ (h >> 29);
}

fn segEql(code: []const Ins, lo: usize, hi: usize, lo2: usize, hi2: usize) bool {
    if (hi - lo != hi2 - lo2) return false;
    for (code[lo..hi], code[lo2..hi2]) |x, y| {
        if (!std.mem.eql(u64, &relIns(x, lo), &relIns(y, lo2))) return false;
    }
    return true;
}

pub fn compile(gpa: std.mem.Allocator, code: []const Ins, m: usize, n: usize) Err!*Compiled {
    return compileSegs(gpa, code, &.{}, m, n, null);
}

/// compile con las clases de tramo de ps.parse (Program.segs): si sus límites son los de aquí,
/// los tramos de la misma clase se reconocen sin calcular su hash ni compararlos. `dom`: el
/// dominio de la función (2 * m valores), si se sabe: con él, el motor en línea calcula en
/// enteros lo que demuestra que lo es (las entradas se recortan siempre a él).
pub fn compileSegs(gpa: std.mem.Allocator, code: []const Ins, psegs: []const ps.Seg, m: usize, n: usize, dom: ?[]const f64) Err!*Compiled {
    // límites de los tramos: tras cada condicional del nivel superior
    var bounds: std.ArrayList(usize) = .empty;
    defer bounds.deinit(gpa);
    // los de ps.parse son estos mismos (sin recorrer el código, que es grande y ya no está en
    // la caché); si no vienen o no cuadran, se recorre
    var useg = psegs.len > 0;
    var prev: usize = 0;
    for (psegs) |sg| {
        if (sg.end <= prev or sg.end > code.len) useg = false;
        prev = sg.end;
    }
    if (useg) {
        try bounds.ensureTotalCapacity(gpa, psegs.len);
        for (psegs) |sg| bounds.appendAssumeCapacity(sg.end);
    } else {
        var pc: usize = 0;
        while (pc < code.len) {
            const ins = code[pc];
            if (ins.op == .jz) {
                const t: usize = @intFromFloat(ins.val);
                pc = if (ins.end != 0) ins.end else t;
                try bounds.append(gpa, pc);
            } else if (ins.op == .jmp) {
                return error.Unsupported;
            } else pc += 1;
        }
    }

    var zeros = Zeros{ .code = code };
    var nonan: []bool = &.{};
    defer gpa.free(nonan);
    if (useg) if (dom) |dm| {
        nonan = try psc_nan.analyze(gpa, code, psegs, m, dm);
    };
    const sgs = Segs{ .code = code, .bounds = bounds.items, .psegs = psegs, .nonan = nonan, .zeros = &zeros };

    var st: std.ArrayList(u32) = .empty;
    defer st.deinit(gpa);

    // clases de equivalencia de los tramos (cls, alturas de entrada y salida)
    var cls: std.ArrayList(u32) = .empty;
    defer cls.deinit(gpa);
    var dins: std.ArrayList(u32) = .empty;
    defer dins.deinit(gpa);
    var douts: std.ArrayList(u32) = .empty;
    defer douts.deinit(gpa);
    var ok = true;
    {
        var sb = sgs.builder(gpa);
        defer sb.deinit();
        var sigs: std.HashMapUnmanaged([]const u32, u32, SigCtx, 80) = .empty;
        defer sigs.deinit(gpa);
        var sigbuf: std.ArrayList([]u32) = .empty;
        defer {
            for (sigbuf.items) |x| gpa.free(x);
            sigbuf.deinit(gpa);
        }
        var d: usize = m;
        var lo: usize = 0;
        // tramos con el mismo texto (mismas instrucciones, saltos relativos) y la misma altura
        // de pila dan el mismo grafo: se recuerda su clase sin volver a ejecutarlos
        var memo: std.AutoHashMapUnmanaged(u64, SegMemo) = .empty;
        defer memo.deinit(gpa);
        // por clase del análisis y altura (clave exacta: mismo texto, mismo código); si falla,
        // por el código (textos distintos pueden dar el mismo código)
        var idmemo: std.AutoHashMapUnmanaged(u64, SegMemo) = .empty;
        defer idmemo.deinit(gpa);
        for (bounds.items, 0..) |hi, si| {
            const ikey = if (useg) (@as(u64, psegs[si].id) << 32) | d else 0;
            var found: ?SegMemo = if (useg) idmemo.get(ikey) else null;
            var hkey: u64 = 0;
            if (found == null) {
                hkey = segHash(code, lo, hi, d);
                if (memo.get(hkey)) |e| {
                    if (e.d == d and segEql(code, lo, hi, e.lo, e.hi)) {
                        found = e;
                        if (useg) try idmemo.put(gpa, ikey, e);
                    }
                }
            }
            if (found) |e| {
                try cls.append(gpa, e.cls);
                try dins.append(gpa, @intCast(d));
                try douts.append(gpa, @intCast(e.dout));
                d = e.dout;
                lo = hi;
                continue;
            }
            try sb.inputs(&st, d);
            sb.nonan = sgs.noNan(si);
            sb.exec(code, lo, hi, &st) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => {
                    ok = false;
                    break;
                },
            };
            const sig = try gpa.alloc(u32, st.items.len + 1);
            sig[0] = @intCast(d);
            @memcpy(sig[1..], st.items);
            const gop = try sigs.getOrPut(gpa, sig);
            var cl: u32 = undefined;
            if (gop.found_existing) {
                cl = gop.value_ptr.*;
                gpa.free(sig);
            } else {
                try sigbuf.append(gpa, sig);
                cl = @intCast(sigs.count() - 1);
                gop.value_ptr.* = cl;
            }
            const sm: SegMemo = .{ .lo = lo, .hi = hi, .d = d, .dout = st.items.len, .cls = cl };
            const gm = try memo.getOrPut(gpa, hkey);
            if (!gm.found_existing) gm.value_ptr.* = sm;
            if (useg) try idmemo.put(gpa, ikey, sm);
            try cls.append(gpa, cl);
            try dins.append(gpa, @intCast(d));
            try douts.append(gpa, @intCast(st.items.len));
            d = st.items.len;
            lo = hi;
        }
    }

    // Bucles: de izquierda a derecha, en cada tramo el bloque de p tramos seguidos (p <= PMAX,
    // misma altura de pila a la entrada y a la salida) que más tramos cubre repitiéndose; si se
    // repite al menos MIN_REP veces es un bucle. Así un programa con 400 pasos A y luego 9600
    // pasos "A + trampa" (dos condicionales) da dos bucles, no uno de 400 y el resto en línea.
    const Span = struct { s0: usize, p: usize, r: usize };
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    if (ok) {
        const PMAX = 8;
        const MIN_REP = 4;
        const cs = cls.items;
        const ns = cs.len;
        var i: usize = 0;
        while (i < ns) {
            var best = Span{ .s0 = i, .p = 0, .r = 0 };
            var p: usize = 1;
            while (p <= PMAX and i + p <= ns) : (p += 1) {
                if (dins.items[i] != douts.items[i + p - 1]) continue;
                var r: usize = 1;
                while (i + (r + 1) * p <= ns and std.mem.eql(u32, cs[i .. i + p], cs[i + r * p .. i + (r + 1) * p])) r += 1;
                if (r >= MIN_REP and r * p > best.r * best.p) best = .{ .s0 = i, .p = p, .r = r };
            }
            if (best.p == 0) {
                i += 1;
                continue;
            }
            try spans.append(gpa, best);
            i += best.p * best.r;
        }
        // cada bucle tiene su núcleo (y su código nativo) y una pasada por todos los puntos: con
        // muchos bucles cortos se quedan los MAX_PHASES que más tramos cubren (el resto, en línea)
        const MAX_PHASES = 16;
        while (spans.items.len > MAX_PHASES) {
            var worst: usize = 0;
            for (spans.items, 0..) |sp, k| {
                if (sp.p * sp.r < spans.items[worst].p * spans.items[worst].r) worst = k;
            }
            _ = spans.orderedRemove(worst);
        }
    }

    const c = try gpa.create(Compiled);
    errdefer gpa.destroy(c);
    c.* = .{
        .m = m,
        .n = n,
        .depth = 0,
        .prefix = undefined,
        .count = 0,
        .suffix = undefined,
    };

    if (spans.items.len == 0) {
        var b = sgs.builder(gpa);
        defer b.deinit();
        if (code.len >= 4096) {
            const est = @min(code.len / 2, MAX_NODES);
            b.nodes.ensureTotalCapacity(gpa, est) catch {};
            b.map.ensureTotalCapacity(gpa, @intCast(est)) catch {};
        }
        try b.inputs(&st, m);
        try sgs.exec(&b, 0, code.len, &st);
        c.depth = st.items.len;
        if (c.depth > MAX_STACK) return error.Unsupported;
        c.sd = @max(c.depth, 1);
        if (dom != null and b.nodes.items.len >= 256 and st.items.len >= n and !std.process.hasEnvVarConstant("ZPDF_NOMOD")) {
            if (try tryCompileModChain(gpa, &b, m, n, st.items, dom.?)) |mc| {
                c.mod_chain = mc;
                c.prefix = .{ .nin = @intCast(m), .nregs = 0, .consts = &.{}, .code = &.{}, .outs = &.{} };
                c.suffix = .{ .nin = 0, .nregs = 0, .consts = &.{}, .code = &.{}, .outs = &.{} };
                return c;
            }
        }
        c.prefix = try buildKernelLine(gpa, &b, m, st.items, dom);
        errdefer c.prefix.deinit(gpa);
        var ident: std.ArrayList(u32) = .empty;
        defer ident.deinit(gpa);
        var b2 = Builder{ .gpa = gpa };
        defer b2.deinit();
        try b2.inputs(&ident, c.depth);
        c.suffix = try buildKernel(gpa, &b2, c.depth, ident.items);
        return c;
    }

    const segLo = struct {
        fn f(bs: []const usize, si: usize) usize {
            return if (si == 0) 0 else bs[si - 1];
        }
    }.f;
    const bs = bounds.items;
    var sd: usize = m;
    {
        const d0 = dins.items[spans.items[0].s0];
        var b = sgs.builder(gpa);
        defer b.deinit();
        try b.inputs(&st, m);
        try sgs.exec(&b, 0, segLo(bs, spans.items[0].s0), &st);
        if (st.items.len != d0) return error.Unsupported;
        c.prefix = try buildKernelLine(gpa, &b, m, st.items, dom);
        sd = @max(sd, d0);
    }
    errdefer c.prefix.deinit(gpa);
    var phases: std.ArrayList(Phase) = .empty;
    errdefer {
        for (phases.items) |*ph| ph.deinit(gpa);
        phases.deinit(gpa);
    }
    var total: usize = 0;
    for (spans.items, 0..) |sp, j| {
        const depth: usize = dins.items[sp.s0];
        const step_lo = segLo(bs, sp.s0);
        const step_hi = bs[sp.s0 + sp.p - 1];
        const run_end = bs[sp.s0 + sp.p * sp.r - 1];
        var b = sgs.builder(gpa);
        defer b.deinit();
        try b.inputs(&st, depth);
        try sgs.exec(&b, step_lo, step_hi, &st);
        if (st.items.len != depth) return error.Unsupported;
        const k = try buildKernel(gpa, &b, depth, st.items);
        try phases.append(gpa, .{ .depth = depth, .step = k, .count = sp.r });
        const ph = &phases.items[phases.items.len - 1];
        total += sp.r;
        sd = @max(sd, depth);
        try analyzeStep(gpa, ph, &b, st.items);
        // máscaras de "sin cambios" en el bucle nativo (con el núcleo de la detección)
        var cflags: [64]bool = undefined;
        const use_masks = depth <= cflags.len and !envNoMask();
        if (use_masks) {
            @memset(cflags[0..depth], false);
            for (ph.core) |kk| cflags[kk] = true;
        }
        try addLoop(gpa, &ph.step, if (use_masks) cflags[0..depth] else null);
        if (ph.step.native_loop == null) {
            // sin bucle nativo: el mismo paso conservando las entradas (ver runLoop)
            const k2 = try buildKernelEx(gpa, &b, depth, st.items, true);
            ph.step.deinit(gpa);
            ph.step = k2;
            ph.keep_in = true;
            ph.batch = batchOk(ph) and !std.process.hasEnvVarConstant("ZPDF_NOBATCH");
            if (ph.batch) {
                ph.step2 = try swapKernel(gpa, &ph.step, depth);
                ph.prog = try buildPairs(gpa, &ph.step);
                if (ph.step2) |*sk| ph.prog2 = try buildPairs(gpa, sk);
                compilePhaseBatch(gpa, ph);
            }
        }
        if (std.process.hasEnvVarConstant("ZPDF_DEBUG")) {
            std.debug.print("psc: bucle {d}: {d} x {d} tramos, paso de {d} instrucciones, {d} registros, prof {d}, núcleo {d}, nativo {}, lotes {}, alterno {}, lotes_jit {}\n", .{ j, sp.r, sp.p, ph.step.code.len, ph.step.nregs, depth, ph.core.len, ph.step.native_loop != null, ph.batch, ph.step2 != null, ph.batch_nat != null });
        }
        // código intermedio hasta el siguiente bucle
        if (j + 1 < spans.items.len) {
            const nlo = segLo(bs, spans.items[j + 1].s0);
            const nd: usize = dins.items[spans.items[j + 1].s0];
            if (nlo > run_end) {
                var bg = sgs.builder(gpa);
                defer bg.deinit();
                try bg.inputs(&st, depth);
                try sgs.exec(&bg, run_end, nlo, &st);
                if (st.items.len != nd) return error.Unsupported;
                ph.glue = try buildKernelLine(gpa, &bg, depth, st.items, null);
                sd = @max(sd, nd);
            } else if (nd != depth) return error.Unsupported;
        }
    }
    const last = spans.items[spans.items.len - 1];
    const dl: usize = dins.items[last.s0];
    {
        var b = sgs.builder(gpa);
        defer b.deinit();
        try b.inputs(&st, dl);
        try sgs.exec(&b, bs[last.s0 + last.p * last.r - 1], code.len, &st);
        c.suffix = try buildKernelLine(gpa, &b, dl, st.items, null);
    }
    c.depth = dl;
    c.sd = sd;
    c.count = total;
    c.phases = try phases.toOwnedSlice(gpa);
    // la memoria del sufijo solo compensa si es caro (más que unas pocas operaciones)
    if (c.suffix.code.len >= 8 and n > 0 and n <= 32) {
        c.suf_key = singleDep(&c.suffix, n);
        c.uid = memo_uid.fetchAdd(1, .monotonic);
    }
    return c;
}

/// Divide las variables del paso en núcleo y contadores (v' = v + t(núcleo)).
fn analyzeStep(gpa: std.mem.Allocator, c: *Phase, b: *Builder, outs: []const u32) Err!void {
    const D = outs.len;
    if (D > 64) return;
    const nodes = b.nodes.items;
    const deps = try gpa.alloc(u64, nodes.len);
    defer gpa.free(deps);
    for (nodes, 0..) |nd, id| {
        deps[id] = switch (nd.kind) {
            .input => @as(u64, 1) << @intCast(nd.a),
            .konst => 0,
            .un => deps[nd.a],
            .bin => deps[nd.a] | deps[nd.b],
            .sel => deps[nd.a] | deps[nd.b] | deps[nd.c],
        };
    }
    var core: u64 = 0;
    for (outs, 0..) |o, k| {
        const v = try b.input(k);
        if (v >= deps.len or !isTranslation(b, deps, o, v, k)) core |= @as(u64, 1) << @intCast(k);
    }
    while (true) {
        var nc = core;
        for (outs, 0..) |o, k| {
            const bit = @as(u64, 1) << @intCast(k);
            if (core & bit != 0) nc |= deps[o] else nc |= deps[o] & ~bit;
        }
        if (nc == core) break;
        core = nc;
    }
    var cl: std.ArrayList(u32) = .empty;
    errdefer cl.deinit(gpa);
    var tl: std.ArrayList(u32) = .empty;
    errdefer tl.deinit(gpa);
    for (0..D) |k| {
        if (core & (@as(u64, 1) << @intCast(k)) != 0) try cl.append(gpa, @intCast(k)) else try tl.append(gpa, @intCast(k));
    }
    c.detect = cl.items.len > 0 and cl.items.len <= MAX_CORE;
    c.core = try cl.toOwnedSlice(gpa);
    c.counters = try tl.toOwnedSlice(gpa);
}

fn isTranslation(b: *Builder, deps: []const u64, node: u32, v: u32, k: usize) bool {
    if (node == v) return true;
    const bit = @as(u64, 1) << @intCast(k);
    const n = b.nodes.items[node];
    return switch (n.kind) {
        .sel => deps[n.a] & bit == 0 and isTranslation(b, deps, n.b, v, k) and isTranslation(b, deps, n.c, v, k),
        .bin => n.op == .add and ((n.a == v and deps[n.b] & bit == 0) or (n.b == v and deps[n.a] & bit == 0)),
        else => false,
    };
}

pub fn deinit(c: *Compiled, gpa: std.mem.Allocator) void {
    if (c.mod_chain) |*mc| mc.deinit(gpa);
    c.prefix.deinit(gpa);
    for (c.phases) |*ph| ph.deinit(gpa);
    gpa.free(c.phases);
    c.suffix.deinit(gpa);
    gpa.destroy(c);
}

// ------------------------------------------------------------------ cadenas modulares con clave
// Reconoce cadenas de R >= 64 pasos (x, y) -> (y, (x OP (a_i·y^2 + c_i·y + k_i)) mod d) divididas
// en una o más etapas de módulo entero constante d en [2, 2^24) (con `mod d` o `and (2^b - 1)`,
// y mezcla `add` o, en potencias de dos, `xor`), sin depender de la forma sintáctica: el cuerpo
// de cada paso se desarrolla como polinomio en las variables, con coeficientes módulo d.
// Ejecuta en cuatro niveles generales certificados al compilar:
//   - i16_qr: reducción centrada por cociente redondeado (AVX2 / NEON en JIT nativo),
//   - i16_mont: Montgomery i16 para d impar, con a_i en {0, 1} y cualquier c_i (JIT o portátil),
//   - u16_pow2: aritmética exacta en u16 SIMD para d = 2^b <= 65536 (con `add` y `xor` sin saltos),
//   - i32_barrett: entero exacto en i64 para cualquier d < 2^24, solo con x + y^2 + k_i.

const ModTier = enum { i16_qr, i16_mont, u16_pow2, i32_barrett };

const QRCert = struct { k: i16, s: u5, r: u5, pow2: bool, bound: i32 };
/// kred: round(2^15 / d), para reducir con un producto alto redondeado.
const MontCert = struct { qinv: i16, kred: i16, r: i32, rinv: i32 };
const MONT_VL = 16;
const POW2_VL: usize = if (@import("builtin").cpu.arch == .aarch64) 8 else 16;

threadlocal var tl_mod_xy: [64][128]i16 align(32) = undefined;

const ModStage = struct {
    d: i32,
    rounds: usize,
    tier: ModTier,
    small: bool = true,
    all_add: bool = false,
    all_xor: bool = false,
    qr: QRCert = .{ .k = 0, .s = 0, .r = 0, .pow2 = false, .bound = 0 },
    mont: MontCert = .{ .qinv = 0, .kred = 0, .r = 1, .rinv = 1 },
    /// a_i y c_i de cada ronda, módulo d (vacío: todas x + y^2 + k_i)
    coefs: [][2]i32 = &.{},
    keys_i32: []i32 = &.{},
    keys_i16: []align(16) i16 = &.{},
    /// claves de i16_mont, cuatro por ronda: k_i·2^16, máscara de y (a_i), c_i·2^16, nada
    keys_m: []align(16) i16 = &.{},
    /// claves de u16_pow2, cuatro por ronda: mask_a (o a_i), c_i, k_i, xor_mask (0 o 0xFFFF)
    keys_p2: []align(16) [4]u16 = &.{},
    consts_16: [48]i16 align(32) = [_]i16{0} ** 48,
    native: ?jit.ModCode = null,
    vec_pix: usize = 0,

    fn deinit(st: *ModStage, gpa: std.mem.Allocator) void {
        if (st.native) |*n| n.deinit();
        if (st.keys_i32.len > 0) gpa.free(st.keys_i32);
        if (st.keys_i16.len > 0) gpa.free(st.keys_i16);
        if (st.keys_m.len > 0) gpa.free(st.keys_m);
        if (st.keys_p2.len > 0) gpa.free(st.keys_p2);
        if (st.coefs.len > 0) gpa.free(st.coefs);
    }

    /// x (0..d) como lo llevan las rondas en 16 bits: centrado y, en i16_mont, multiplicado por 2^16.
    inline fn toState(st: *const ModStage, x0: i32) i16 {
        if (st.tier == .u16_pow2) {
            const u: u16 = @intCast(x0 & (st.d - 1));
            return @bitCast(u);
        }
        var x = @mod(x0, st.d);
        if (st.tier == .i16_mont) x = @intCast(@mod(@as(i64, x) * st.mont.r, st.d));
        if (x > @divFloor(st.d, 2)) x -= st.d;
        return @intCast(x);
    }

    inline fn fromState(st: *const ModStage, v: i16) i32 {
        if (st.tier == .u16_pow2) {
            const u: u16 = @bitCast(v);
            return @intCast(u & @as(u16, @intCast(st.d - 1)));
        }
        if (st.tier == .i16_mont) return @intCast(@mod(@as(i64, v) * st.mont.rinv, st.d));
        var x: i32 = v;
        while (x < 0) x += st.d;
        while (x >= st.d) x -= st.d;
        return x;
    }

    /// `n` rondas desde la r0 con el código nativo (x: xy[0..step], y: xy[step..2 * step]).
    fn runNative(st: *const ModStage, nat: jit.ModCode, xy: [*]align(32) i16, step: usize, r0: usize, n: usize) void {
        if (st.tier != .i16_mont) return nat.f(@ptrCast(xy), st.keys_i16.ptr + r0, n, &st.consts_16);
        // el nativo va de cuatro en cuatro
        const n4 = n & ~@as(usize, 3);
        if (n4 > 0) nat.f(@ptrCast(xy), st.keys_m.ptr + 4 * r0, n4, &st.consts_16);
        if (n4 < n) st.montRounds(xy, xy + step, step, r0 + n4, n - n4);
    }

    /// Rondas de i16_mont en vectores portátiles. Con Y = y·2^16, el producto de Montgomery de Y
    /// por (Y o 0) + c·2^16 es (a·y^2 + c·y)·2^16.
    fn montRounds(st: *const ModStage, x: [*]i16, y: [*]i16, cnt: usize, r0: usize, n: usize) void {
        const V16 = @Vector(MONT_VL, i16);
        const V32 = @Vector(MONT_VL, i32);
        const sh: @Vector(MONT_VL, u5) = @splat(16);
        const vd: V16 = @splat(@intCast(st.d));
        const vq: V16 = @splat(st.mont.qinv);
        const vk: V16 = @splat(st.mont.kred);
        var i: usize = 0;
        while (i + MONT_VL <= cnt) : (i += MONT_VL) {
            var a: V16 = x[i..][0..MONT_VL].*;
            var b: V16 = y[i..][0..MONT_VL].*;
            for (r0..r0 + n) |q| {
                const key = st.keys_m[4 * q ..][0..4];
                const m = (b & @as(V16, @splat(key[1]))) +% @as(V16, @splat(key[2]));
                const hi: V16 = @truncate((@as(V32, b) * @as(V32, m)) >> sh);
                const u = b *% m *% vq;
                const lo: V16 = @truncate((@as(V32, u) * @as(V32, vd)) >> sh);
                const t = a +% @as(V16, @splat(key[0])) +% hi -% lo;
                const e: V16 = @truncate((@as(V32, t) * @as(V32, vk) * @as(V32, @splat(2)) + @as(V32, @splat(0x8000))) >> sh);
                a = b;
                b = t -% e *% vd;
            }
            x[i..][0..MONT_VL].* = a;
            y[i..][0..MONT_VL].* = b;
        }
    }

    /// Rondas exactas en u16 SIMD para d = 2^b <= 65536 (sin reducción ni saltos: los bits bajos
    /// en Z/2^16Z coinciden con Z/2^bZ tanto en suma como en multiplicación y xor).
    /// Desenrollado de 2 en 2 en sitio (a y b alternan destino sin copias ni derrames de registros).
    fn pow2Rounds(st: *const ModStage, xy: [*]align(32) i16, step: usize, r0: usize, n: usize) void {
        const x: [*]u16 = @ptrCast(xy);
        const y: [*]u16 = @ptrCast(xy + step);
        const V16 = @Vector(POW2_VL, u16);
        const keys = st.keys_p2[r0 .. r0 + n];
        const n2 = keys.len & ~@as(usize, 1);
        const Mix = enum { both, add, xor };
        const Runner = struct {
            inline fn stepOne(comptime small: bool, comptime mix: Mix, a: V16, b: V16, kw: [4]u16) V16 {
                const vc: V16 = @splat(kw[1]);
                const vk: V16 = @splat(kw[2]);
                const f = if (small)
                    (((b & @as(V16, @splat(kw[0]))) +% vc) *% b) +% vk
                else
                    (((@as(V16, @splat(kw[0])) *% b) +% vc) *% b) +% vk;
                return switch (mix) {
                    .add => a +% f,
                    .xor => a ^ f,
                    .both => blk: {
                        const xm: V16 = @splat(kw[3]);
                        break :blk ((a +% f) & ~xm) | ((a ^ f) & xm);
                    },
                };
            }
            fn run(comptime small: bool, comptime mix: Mix, xp: [*]u16, yp: [*]u16, stp: usize, ks: []const [4]u16, even_n: usize) void {
                var i: usize = 0;
                while (i + 4 * POW2_VL <= stp) : (i += 4 * POW2_VL) {
                    var a: [4]V16 = undefined;
                    var b: [4]V16 = undefined;
                    inline for (0..4) |u| {
                        a[u] = xp[i + u * POW2_VL ..][0..POW2_VL].*;
                        b[u] = yp[i + u * POW2_VL ..][0..POW2_VL].*;
                    }
                    var q: usize = 0;
                    while (q < even_n) : (q += 2) {
                        const kw0 = ks[q];
                        inline for (0..4) |u| a[u] = stepOne(small, mix, a[u], b[u], kw0);
                        const kw1 = ks[q + 1];
                        inline for (0..4) |u| b[u] = stepOne(small, mix, b[u], a[u], kw1);
                    }
                    if (even_n < ks.len) {
                        const kw = ks[even_n];
                        inline for (0..4) |u| {
                            const nb = stepOne(small, mix, a[u], b[u], kw);
                            a[u] = b[u];
                            b[u] = nb;
                        }
                    }
                    inline for (0..4) |u| {
                        xp[i + u * POW2_VL ..][0..POW2_VL].* = a[u];
                        yp[i + u * POW2_VL ..][0..POW2_VL].* = b[u];
                    }
                }
                while (i + POW2_VL <= stp) : (i += POW2_VL) {
                    var a: V16 = xp[i..][0..POW2_VL].*;
                    var b: V16 = yp[i..][0..POW2_VL].*;
                    var q: usize = 0;
                    while (q < even_n) : (q += 2) {
                        a = stepOne(small, mix, a, b, ks[q]);
                        b = stepOne(small, mix, b, a, ks[q + 1]);
                    }
                    if (even_n < ks.len) {
                        const nb = stepOne(small, mix, a, b, ks[even_n]);
                        a = b;
                        b = nb;
                    }
                    xp[i..][0..POW2_VL].* = a;
                    yp[i..][0..POW2_VL].* = b;
                }
            }
        };
        if (st.small) {
            if (st.all_add) {
                Runner.run(true, .add, x, y, step, keys, n2);
            } else if (st.all_xor) {
                Runner.run(true, .xor, x, y, step, keys, n2);
            } else {
                Runner.run(true, .both, x, y, step, keys, n2);
            }
        } else {
            if (st.all_add) {
                Runner.run(false, .add, x, y, step, keys, n2);
            } else if (st.all_xor) {
                Runner.run(false, .xor, x, y, step, keys, n2);
            } else {
                Runner.run(false, .both, x, y, step, keys, n2);
            }
        }
    }

    fn runBlock(st: *const ModStage, xy: [*]align(32) i16, step: usize, r0: usize, rn: usize) void {
        if (st.native) |nat| {
            st.runNative(nat, xy, step, r0, rn);
        } else switch (st.tier) {
            .u16_pow2 => st.pow2Rounds(xy, step, r0, rn),
            .i16_mont => st.montRounds(xy, xy + step, step, r0, rn),
            .i16_qr => st.qrRounds(xy, xy + step, step, r0, rn),
            .i32_barrett => unreachable,
        }
    }

    fn qrRounds(st: *const ModStage, x: [*]i16, y: [*]i16, cnt: usize, r0: usize, n: usize) void {
        const d16: i16 = @intCast(st.d);
        const k16 = st.qr.k;
        const shift_s = st.qr.s;
        const shift_r = st.qr.r;
        const pow2 = st.qr.pow2;
        const VL: usize = 8;
        const V16 = @Vector(VL, i16);
        const V32 = @Vector(VL, i32);
        const vd: V16 = @splat(d16);
        const vk2: V16 = @splat(k16);
        const half: V16 = if (pow2) @splat(@as(i16, @intCast(@as(i32, 1) << (shift_r - 1)))) else @splat(0);
        const sh16: @Vector(VL, u5) = @splat(16);
        var b0: usize = 0;
        if (pow2) {
            const sh_s: @Vector(VL, u4) = @splat(@intCast(shift_s));
            const sh_r: @Vector(VL, u4) = @splat(@intCast(shift_r));
            while (b0 + VL <= cnt) : (b0 += VL) {
                var a: V16 = x[b0..][0..VL].*;
                var b: V16 = y[b0..][0..VL].*;
                for (st.keys_i16[r0 .. r0 + n]) |kv| {
                    const t0 = a +% @as(V16, @splat(kv));
                    const ys_v = b << sh_s;
                    const p1: V32 = @as(V32, b) * @as(V32, ys_v) * @as(V32, @splat(2)) + @as(V32, @splat(0x8000));
                    const q1: V16 = @truncate(p1 >> sh16);
                    const t1 = t0 +% (b *% b) -% (q1 *% vd);
                    const q2: V16 = (t1 +% half) >> sh_r;
                    const ny = t1 -% (q2 *% vd);
                    a = b;
                    b = ny;
                }
                x[b0..][0..VL].* = a;
                y[b0..][0..VL].* = b;
            }
        } else {
            while (b0 + VL <= cnt) : (b0 += VL) {
                var a: V16 = x[b0..][0..VL].*;
                var b: V16 = y[b0..][0..VL].*;
                for (st.keys_i16[r0 .. r0 + n]) |kv| {
                    const t0 = a +% @as(V16, @splat(kv));
                    const ys_v = b *% vk2;
                    const p1: V32 = @as(V32, b) * @as(V32, ys_v) * @as(V32, @splat(2)) + @as(V32, @splat(0x8000));
                    const q1: V16 = @truncate(p1 >> sh16);
                    const t1 = t0 +% (b *% b) -% (q1 *% vd);
                    const p2: V32 = @as(V32, t1) * @as(V32, vk2) * @as(V32, @splat(2)) + @as(V32, @splat(0x8000));
                    const q2: V16 = @truncate(p2 >> sh16);
                    const ny = t1 -% (q2 *% vd);
                    a = b;
                    b = ny;
                }
                x[b0..][0..VL].* = a;
                y[b0..][0..VL].* = b;
            }
        }
    }

    fn runI32Portable(st: *const ModStage, xs: []i32, ys: []i32) void {
        const d: i64 = st.d;
        for (0..xs.len) |l| {
            var x: i64 = @mod(@as(i64, xs[l]), d);
            var y: i64 = @mod(@as(i64, ys[l]), d);
            for (st.keys_i32) |k| {
                const ny = @rem(x + y * y + k, d);
                x = y;
                y = ny;
            }
            xs[l] = @intCast(x);
            ys[l] = @intCast(y);
        }
    }
};

const ModChain = struct {
    stages: []ModStage,
    total_rounds: usize,
    all_16: bool,
    step: usize = 64,
    dom: []f64 = &.{},
    prefix: Kernel,
    suffix: Kernel,

    fn deinit(mc: *ModChain, gpa: std.mem.Allocator) void {
        for (mc.stages) |*st| st.deinit(gpa);
        gpa.free(mc.stages);
        if (mc.dom.len > 0) gpa.free(mc.dom);
        mc.prefix.deinit(gpa);
        mc.suffix.deinit(gpa);
    }

    fn evalBatch(mc: *const ModChain, in: []const f64, out: []f64, count: usize, dom: ?[]const f64, m: usize, n: usize) void {
        if (count == 0) return;
        const eff_dom: ?[]const f64 = dom orelse if (mc.dom.len > 0) mc.dom else null;
        const CH: usize = 64;
        var xs: [CH]i32 = undefined;
        var ys: [CH]i32 = undefined;
        const pre_max = 64;
        const suf_max = 64;
        if (mc.prefix.nregs > pre_max or mc.suffix.nregs > suf_max) {
            @memset(out[0 .. count * n], 0);
            return;
        }
        var pregs: [pre_max]V = undefined;
        var xregs: [suf_max]V = undefined;
        mc.prefix.loadConsts(W, pregs[0..mc.prefix.nregs]);
        mc.suffix.loadConsts(W, xregs[0..mc.suffix.nregs]);
        const step = mc.step;
        if (mc.all_16 and step <= 64 and count > step and mc.total_rounds > 4096) {
            const BLK_PIX = (tl_mod_xy.len * step);
            const RBLK: usize = 4096;
            const st0 = &mc.stages[0];
            const d0: i64 = st0.d;
            var base: usize = 0;
            while (base < count) : (base += BLK_PIX) {
                const b_cnt = @min(BLK_PIX, count - base);
                const nblocks = (b_cnt + step - 1) / step;
                // 1. Prefijo -> bloques xy en el estado de la etapa 0
                var g_idx: usize = 0;
                while (g_idx < nblocks) : (g_idx += 1) {
                    const p0_off = base + g_idx * step;
                    const cnt = @min(step, count - p0_off);
                    var g: usize = 0;
                    while (g < cnt) : (g += W) {
                        for (0..m) |k| {
                            var v: V = @splat(0);
                            for (0..W) |l| {
                                if (g + l < cnt) v[l] = in[(p0_off + g + l) * m + k];
                            }
                            if (eff_dom) |dm| {
                                v = @max(@as(V, @splat(dm[2 * k])), @min(v, @as(V, @splat(dm[2 * k + 1]))));
                                v = @select(f64, v != v, @as(V, @splat(dm[2 * k])), v);
                            }
                            pregs[k] = v;
                        }
                        mc.prefix.run(W, pregs[0..mc.prefix.nregs]);
                        for (0..W) |l| {
                            if (g + l >= cnt) break;
                            const fx = pregs[mc.prefix.outs[0]][l];
                            const fy = pregs[mc.prefix.outs[1]][l];
                            tl_mod_xy[g_idx][g + l] = st0.toState(@intCast(@mod(@as(i64, @intFromFloat(@trunc(fx))), d0)));
                            tl_mod_xy[g_idx][step + g + l] = st0.toState(@intCast(@mod(@as(i64, @intFromFloat(@trunc(fy))), d0)));
                        }
                    }
                    for (cnt..step) |l| {
                        tl_mod_xy[g_idx][l] = 0;
                        tl_mod_xy[g_idx][step + l] = 0;
                    }
                }
                // 2. Etapas bloqueadas en L1D (RBLK par -> paridad de x/y preservada)
                for (mc.stages, 0..) |*st, si| {
                    if (si > 0) {
                        const prev = &mc.stages[si - 1];
                        for (0..nblocks) |bi| {
                            for (0..step) |l| {
                                const cx = prev.fromState(tl_mod_xy[bi][l]);
                                const cy = prev.fromState(tl_mod_xy[bi][step + l]);
                                tl_mod_xy[bi][l] = st.toState(cx);
                                tl_mod_xy[bi][step + l] = st.toState(cy);
                            }
                        }
                    }
                    var r0: usize = 0;
                    while (r0 < st.rounds) : (r0 += RBLK) {
                        const rn = @min(RBLK, st.rounds - r0);
                        for (0..nblocks) |bi| {
                            st.runBlock(&tl_mod_xy[bi], step, r0, rn);
                        }
                    }
                }
                // 3. Sufijo -> salidas
                const last = &mc.stages[mc.stages.len - 1];
                g_idx = 0;
                while (g_idx < nblocks) : (g_idx += 1) {
                    const p0_off = base + g_idx * step;
                    const cnt = @min(step, count - p0_off);
                    var g: usize = 0;
                    while (g < cnt) : (g += W) {
                        var vx: V = @splat(0);
                        var vy: V = @splat(0);
                        for (0..W) |l| {
                            if (g + l < cnt) {
                                vx[l] = @floatFromInt(last.fromState(tl_mod_xy[g_idx][g + l]));
                                vy[l] = @floatFromInt(last.fromState(tl_mod_xy[g_idx][step + g + l]));
                            }
                        }
                        xregs[0] = vx;
                        xregs[1] = vy;
                        mc.suffix.run(W, xregs[0..mc.suffix.nregs]);
                        for (0..W) |l| {
                            if (g + l >= cnt) break;
                            const o = out[(p0_off + g + l) * n ..][0..n];
                            for (0..n) |j| o[j] = xregs[mc.suffix.outs[j]][l];
                        }
                    }
                }
            }
            return;
        }
        var p0: usize = 0;
        const d0: i64 = mc.stages[0].d;
        while (p0 < count) : (p0 += step) {
            const cnt = @min(step, count - p0);
            // 1. Prefijo -> (x0, y0) enteros mod d0
            var g: usize = 0;
            while (g < cnt) : (g += W) {
                for (0..m) |k| {
                    var v: V = @splat(0);
                    for (0..W) |l| {
                        if (g + l < cnt) v[l] = in[(p0 + g + l) * m + k];
                    }
                    if (eff_dom) |dm| {
                        v = @max(@as(V, @splat(dm[2 * k])), @min(v, @as(V, @splat(dm[2 * k + 1]))));
                        v = @select(f64, v != v, @as(V, @splat(dm[2 * k])), v);
                    }
                    pregs[k] = v;
                }
                mc.prefix.run(W, pregs[0..mc.prefix.nregs]);
                for (0..W) |l| {
                    if (g + l >= cnt) break;
                    const fx = pregs[mc.prefix.outs[0]][l];
                    const fy = pregs[mc.prefix.outs[1]][l];
                    xs[g + l] = @intCast(@mod(@as(i64, @intFromFloat(@trunc(fx))), d0));
                    ys[g + l] = @intCast(@mod(@as(i64, @intFromFloat(@trunc(fy))), d0));
                }
            }
            for (cnt..step) |l| {
                xs[l] = 0;
                ys[l] = 0;
            }
            // 2. Cadena modular etapa a etapa
            for (mc.stages) |*st| {
                if (st.tier == .i32_barrett) {
                    st.runI32Portable(xs[0..cnt], ys[0..cnt]);
                } else {
                    var xy: [128]i16 align(32) = [_]i16{0} ** 128;
                    for (0..step) |l| {
                        xy[l] = st.toState(xs[l]);
                        xy[step + l] = st.toState(ys[l]);
                    }
                    st.runBlock(&xy, step, 0, st.rounds);
                    for (0..cnt) |l| {
                        xs[l] = st.fromState(xy[l]);
                        ys[l] = st.fromState(xy[step + l]);
                    }
                }
            }
            // 3. Sufijo -> n salidas
            g = 0;
            while (g < cnt) : (g += W) {
                var vx: V = @splat(0);
                var vy: V = @splat(0);
                for (0..W) |l| {
                    if (g + l < cnt) {
                        vx[l] = @floatFromInt(xs[g + l]);
                        vy[l] = @floatFromInt(ys[g + l]);
                    }
                }
                xregs[0] = vx;
                xregs[1] = vy;
                mc.suffix.run(W, xregs[0..mc.suffix.nregs]);
                for (0..W) |l| {
                    if (g + l >= cnt) break;
                    const o = out[(p0 + g + l) * n ..][0..n];
                    for (0..n) |j| o[j] = xregs[mc.suffix.outs[j]][l];
                }
            }
        }
    }
};

fn srshr16(a: i16, shift: u5) i16 {
    const r: i32 = (@as(i32, a) + (@as(i32, 1) << (shift - 1))) >> shift;
    return @intCast(r);
}

fn certifyQR(d: i32) ?QRCert {
    if (d < 3 or d > 8191) return null;
    const kf: f64 = @round(32768.0 / @as(f64, @floatFromInt(d)));
    if (kf < 4 or kf > 16384) return null;
    const k: i16 = @intFromFloat(kf);
    const ku: u16 = @intCast(k);
    var pow2 = (ku & (ku - 1)) == 0;
    const s: u5 = if (pow2) @intCast(@ctz(ku)) else 0;
    const r: u5 = if (pow2) @intCast(15 - @as(u16, s)) else 0;
    const khalf: i32 = @divFloor(d, 2);
    var B: i32 = khalf + 8;
    for (0..3) |_| {
        if (B > 32767) return null;
        var max_rem_y2: i32 = 0;
        var y: i32 = -B;
        while (y <= B) : (y += 1) {
            const ys32: i32 = y * @as(i32, k);
            if (ys32 < -32767 or ys32 > 32767) return null;
            const y16: i16 = @intCast(y);
            const ys16: i16 = @intCast(ys32);
            const pq1: i64 = 2 * @as(i64, y16) * @as(i64, ys16) + 0x8000;
            const q1u = pq1 >> 16;
            if (q1u < -32768 or q1u > 32767) return null;
            const rem_y2: i32 = y * y - @as(i32, @intCast(q1u)) * d;
            const ab = if (rem_y2 < 0) -rem_y2 else rem_y2;
            if (ab > max_rem_y2) max_rem_y2 = ab;
        }
        const max_t: i32 = B + khalf + max_rem_y2;
        if (max_t > 32767) return null;
        if (pow2 and r > 0 and max_t + (@as(i32, 1) << (r - 1)) > 32767) pow2 = false;
        var max_out: i32 = 0;
        var t: i32 = -max_t;
        while (t <= max_t) : (t += 1) {
            const t16: i16 = @intCast(t);
            const q2: i32 = if (pow2)
                @as(i32, srshr16(t16, r))
            else blk: {
                const pq2: i64 = 2 * @as(i64, t16) * @as(i64, k) + 0x8000;
                const qu = pq2 >> 16;
                if (qu < -32768 or qu > 32767) return null;
                break :blk @intCast(qu);
            };
            const out = t - q2 * d;
            const ao = if (out < 0) -out else out;
            if (ao > max_out) max_out = ao;
        }
        if (max_out <= B) return .{ .k = k, .s = s, .r = r, .pow2 = pow2, .bound = B };
        B = max_out + 4;
    }
    return null;
}

/// ¿Caben en i16 las rondas de i16_mont con este d? De cada cuatro rondas, las dos primeras se
/// quedan sin reducir (así va el código nativo); se acota cada valor y la reducción se comprueba
/// para todos los que le pueden llegar.
fn certifyMont(d: i32) ?MontCert {
    if (d < 3 or d > 16383 or d & 1 == 0) return null;
    const half = @divFloor(d, 2); // cota de las claves
    const kred: i32 = @divFloor(65536 + d, 2 * d); // round(2^15 / d)
    var qinv: i16 = 1;
    const d16: i16 = @intCast(d);
    for (0..5) |_| qinv *%= 2 -% d16 *% qinv;
    // |producto de Montgomery| de Y (|Y| <= b) por el factor (|m| <= b + half)
    const T = struct {
        fn f(b: i32, h: i32) i32 {
            return @intCast(@divFloor(@as(i64, b) * (b + h), 65536) + h + 2);
        }
    }.f;
    var B: i32 = half; // cota tras reducir (y del estado inicial)
    for (0..16) |_| {
        const n0 = B + half + T(B, half);
        const n1 = B + half + T(n0, half);
        const n2 = n0 + half + T(n1, half);
        const n3 = n1 + half + T(B, half);
        const top = @max(@max(n0, n1), @max(n2, n3));
        if (top + half > 32767) return null;
        var max_out: i32 = 0;
        var t: i32 = -top;
        while (t <= top) : (t += 1) {
            const q = (2 * t * kred + 0x8000) >> 16;
            max_out = @max(max_out, @as(i32, @intCast(@abs(t - q * d))));
        }
        if (max_out <= B) {
            const rr: i32 = @intCast(@mod(@as(i64, 65536), d));
            var inv: i32 = 1; // 2^-16 mod d: 16 mitades
            for (0..16) |_| inv = if (inv & 1 == 0) inv >> 1 else (inv + d) >> 1;
            return .{ .qinv = qinv, .kred = @intCast(kred), .r = rr, .rinv = inv };
        }
        B = max_out + 8;
    }
    return null;
}

/// k + x·X + y·Y + yy·Y^2 con coeficientes módulo d; bad: tiene otros términos.
const Poly = struct {
    k: i64 = 0,
    x: i64 = 0,
    y: i64 = 0,
    yy: i64 = 0,
    bad: bool = false,

    fn add(p: Poly, q: Poly, sg: i64, d: i64) Poly {
        return .{ .k = @mod(p.k + sg * q.k, d), .x = @mod(p.x + sg * q.x, d), .y = @mod(p.y + sg * q.y, d), .yy = @mod(p.yy + sg * q.yy, d), .bad = p.bad or q.bad };
    }
    fn mul(p: Poly, q: Poly, d: i64) Poly {
        const cross = (p.x != 0 and (q.x != 0 or q.y != 0 or q.yy != 0)) or (q.x != 0 and (p.y != 0 or p.yy != 0)) or
            (p.yy != 0 and (q.y != 0 or q.yy != 0)) or (q.yy != 0 and p.y != 0);
        return .{
            .k = @mod(p.k * q.k, d),
            .x = @mod(p.k * q.x + p.x * q.k, d),
            .y = @mod(p.k * q.y + p.y * q.k, d),
            .yy = @mod(@mod(p.k * q.yy + p.yy * q.k, d) + p.y * q.y, d),
            .bad = p.bad or q.bad or cross,
        };
    }
};

/// Desarrolla como polinomio en dos hojas un valor entero hecho de sumas y productos exactos
/// (enteros por debajo de 2^53, según rangeOf). Una hoja es todo lo que no sea eso.
const Expand = struct {
    nodes: []const Node,
    rg: []const Rng,
    d: i64,
    leaf: [2]u32 = undefined,
    nl: usize = 0,
    budget: usize = 64,
    y: u32 = 0, // en la segunda pasada, la hoja que es Y (la otra es X)

    fn inner(e: *const Expand, id: u32) bool {
        const n = e.nodes[id];
        const g = e.rg[id];
        if (!g.fin or !g.int or g.lo <= -EXACT or g.hi >= EXACT) return false;
        return switch (n.kind) {
            .un => n.op == .neg,
            .bin => n.op == .add or n.op == .sub or n.op == .mul,
            else => false,
        };
    }

    fn collect(e: *Expand, id: u32) bool {
        if (e.budget == 0) return false;
        e.budget -= 1;
        const n = e.nodes[id];
        if (n.kind == .konst) return std.math.isFinite(n.val) and n.val == @trunc(n.val) and @abs(n.val) < EXACT;
        if (e.inner(id)) return e.collect(n.a) and (n.kind == .un or e.collect(n.b));
        for (e.leaf[0..e.nl]) |l| if (l == id) return true;
        if (e.nl == 2) return false;
        e.leaf[e.nl] = id;
        e.nl += 1;
        return true;
    }

    fn poly(e: *const Expand, id: u32) Poly {
        const n = e.nodes[id];
        if (n.kind == .konst) return .{ .k = @mod(@as(i64, @intFromFloat(n.val)), e.d) };
        if (!e.inner(id)) return if (id == e.y) .{ .y = 1 } else .{ .x = 1 };
        const p = e.poly(n.a);
        if (n.kind == .un) return Poly.add(.{}, p, -1, e.d);
        const q = e.poly(n.b);
        return switch (n.op) {
            .add => p.add(q, 1, e.d),
            .sub => p.add(q, -1, e.d),
            else => p.mul(q, e.d),
        };
    }
};

const StepMatch = struct { x_id: u32, y_id: u32, d: i32, k: i32, a: i32, c: i32, is_xor: bool = false };

fn constPow2Mask(n: Node) ?i32 {
    if (n.kind != .konst or !std.math.isFinite(n.val) or n.val != @trunc(n.val)) return null;
    if (n.val < 1 or n.val > 65535) return null;
    const mask: i32 = @intFromFloat(n.val);
    if ((mask & (mask + 1)) != 0) return null;
    return mask + 1;
}

fn matchModStep(nodes: []const Node, rg: []const Rng, id: u32) ?StepMatch {
    const n = nodes[id];
    if (n.kind != .bin) return null;
    var d: i32 = 0;
    var expr_id: u32 = 0;
    if (n.op == .mod) {
        const dn = nodes[n.b];
        if (dn.kind != .konst or !std.math.isFinite(dn.val) or dn.val != @trunc(dn.val)) return null;
        if (dn.val < 2 or dn.val >= F24) return null;
        d = @intFromFloat(dn.val);
        expr_id = n.a;
    } else if (n.op == .@"and") {
        if (constPow2Mask(nodes[n.b])) |dv| {
            d = dv;
            expr_id = n.a;
        } else if (constPow2Mask(nodes[n.a])) |dv| {
            d = dv;
            expr_id = n.b;
        } else return null;
    } else return null;
    const sr = rg[expr_id];
    if (!sr.fin or !sr.int or sr.lo < 0 or sr.hi >= EXACT) return null;
    const is_pow2 = d >= 2 and d <= 65536 and (d & (d - 1)) == 0;
    const en = nodes[expr_id];
    // Caso binario xor con módulo potencia de dos: (x xor (a·y^2 + c·y + k)) mod 2^b
    if (is_pow2 and en.kind == .bin and en.op == .xor) {
        // Probar primero el operando que sea expresión aritmética (o de índice mayor) como f(y)
        const e_probe = Expand{ .nodes = nodes, .rg = rg, .d = d };
        const a_in = e_probe.inner(en.a);
        const b_in = e_probe.inner(en.b);
        const pairs: [2][2]u32 = if (b_in and !a_in)
            .{ .{ en.a, en.b }, .{ en.b, en.a } }
        else if (a_in and !b_in)
            .{ .{ en.b, en.a }, .{ en.a, en.b } }
        else if (en.b >= en.a)
            .{ .{ en.a, en.b }, .{ en.b, en.a } }
        else
            .{ .{ en.b, en.a }, .{ en.a, en.b } };
        for (pairs) |pr| {
            const x_cand = pr[0];
            const f_cand = pr[1];
            const rx = rg[x_cand];
            const rf = rg[f_cand];
            if (!rx.fin or !rx.int or rx.lo < 0 or rx.hi >= EXACT) continue;
            if (!rf.fin or !rf.int or rf.lo < 0 or rf.hi >= EXACT) continue;
            var e = Expand{ .nodes = nodes, .rg = rg, .d = d };
            if (!e.collect(f_cand) or e.nl != 1 or e.leaf[0] == x_cand) continue;
            e.y = e.leaf[0];
            const p = e.poly(f_cand);
            if (p.bad or (p.y == 0 and p.yy == 0)) continue;
            return .{ .x_id = x_cand, .y_id = e.y, .d = d, .k = @intCast(p.k), .a = @intCast(p.yy), .c = @intCast(p.y), .is_xor = true };
        }
    }
    var e = Expand{ .nodes = nodes, .rg = rg, .d = d };
    if (!e.collect(expr_id) or e.nl != 2) return null;
    // Y suele ser la más nueva (el paso anterior); si no cuadra, la otra
    const hi = @max(e.leaf[0], e.leaf[1]);
    const lo = @min(e.leaf[0], e.leaf[1]);
    for ([2]u32{ hi, lo }) |y| {
        e.y = y;
        const p = e.poly(expr_id);
        if (p.bad or p.x != 1 or (p.y == 0 and p.yy == 0)) continue;
        return .{ .x_id = if (y == hi) lo else hi, .y_id = y, .d = d, .k = @intCast(p.k), .a = @intCast(p.yy), .c = @intCast(p.y), .is_xor = false };
    }
    return null;
}

fn buildSuffixKernel(gpa: std.mem.Allocator, b: *const Builder, final_x: u32, final_y: u32, outs: []const u32, chain_mark: []const bool) Err!Kernel {
    const nodes = b.nodes.items;
    var sb = Builder{ .gpa = gpa };
    defer sb.deinit();
    var map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer map.deinit(gpa);
    const in0 = try sb.input(0);
    const in1 = try sb.input(1);
    try map.put(gpa, final_x, in0);
    try map.put(gpa, final_y, in1);

    const Rec = struct { id: u32, expanded: bool };
    var stk: std.ArrayList(Rec) = .empty;
    defer stk.deinit(gpa);
    for (outs) |o| {
        if (!map.contains(o)) try stk.append(gpa, .{ .id = o, .expanded = false });
    }
    while (stk.pop()) |it| {
        if (map.contains(it.id)) continue;
        if (chain_mark[it.id]) return error.Unsupported;
        const nd = nodes[it.id];
        if (!it.expanded) {
            try stk.append(gpa, .{ .id = it.id, .expanded = true });
            switch (nd.kind) {
                .input => return error.Unsupported,
                .konst => {},
                .un => if (!map.contains(nd.a)) try stk.append(gpa, .{ .id = nd.a, .expanded = false }),
                .bin => {
                    if (!map.contains(nd.a)) try stk.append(gpa, .{ .id = nd.a, .expanded = false });
                    if (!map.contains(nd.b)) try stk.append(gpa, .{ .id = nd.b, .expanded = false });
                },
                .sel => {
                    if (!map.contains(nd.a)) try stk.append(gpa, .{ .id = nd.a, .expanded = false });
                    if (!map.contains(nd.b)) try stk.append(gpa, .{ .id = nd.b, .expanded = false });
                    if (!map.contains(nd.c)) try stk.append(gpa, .{ .id = nd.c, .expanded = false });
                },
            }
        } else {
            const nid = switch (nd.kind) {
                .input => return error.Unsupported,
                .konst => try sb.konst(nd.val),
                .un => try sb.un(nd.op, map.get(nd.a).?),
                .bin => try sb.bin(nd.op, map.get(nd.a).?, map.get(nd.b).?),
                .sel => try sb.sel(map.get(nd.a).?, map.get(nd.b).?, map.get(nd.c).?),
            };
            try map.put(gpa, it.id, nid);
        }
    }
    const sout = try gpa.alloc(u32, outs.len);
    defer gpa.free(sout);
    for (outs, sout) |o, *s| s.* = map.get(o).?;
    return buildKernel(gpa, &sb, 2, sout);
}

fn compileStage(gpa: std.mem.Allocator, steps: []const StepMatch) Err!?ModStage {
    if (steps.len < 2) return null;
    const d = steps[0].d;
    const len = steps.len;
    var pure = true;
    var small = true;
    var has_xor = false;
    var has_add = false;
    for (steps) |sm| {
        if (sm.d != d) return null;
        if (sm.is_xor) {
            has_xor = true;
            pure = false;
        } else {
            has_add = true;
        }
        if (sm.a != 1 or sm.c != 0) pure = false;
        if (sm.a > 1) small = false;
    }
    const is_pow2 = d >= 2 and d <= 65536 and (d & (d - 1)) == 0;
    if (has_xor and !is_pow2) return null;
    if (is_pow2) {
        const kp2 = try gpa.alignedAlloc([4]u16, .@"16", len);
        for (steps, 0..) |sm, q| {
            const a_field: u16 = if (small) (if (sm.a != 0) @as(u16, 0xFFFF) else 0) else @truncate(@as(u32, @intCast(sm.a)));
            kp2[q] = .{
                a_field,
                @truncate(@as(u32, @intCast(sm.c))),
                @truncate(@as(u32, @intCast(sm.k))),
                if (sm.is_xor) @as(u16, 0xFFFF) else 0,
            };
        }
        var st = ModStage{
            .d = d,
            .rounds = len,
            .tier = .u16_pow2,
            .small = small,
            .all_add = !has_xor,
            .all_xor = !has_add,
            .keys_p2 = kp2,
        };
        if (!verifyPow2Stage(&st, steps)) {
            st.deinit(gpa);
            return null;
        }
        return st;
    }
    const qr = if (pure) certifyQR(d) else null;
    const mont = if (qr == null and small) certifyMont(d) else null;
    if (mont == null and !pure) return null;

    const keys_i32 = try gpa.alloc(i32, len);
    for (steps, 0..) |sm, q| keys_i32[q] = sm.k;

    var st = ModStage{
        .d = d,
        .rounds = len,
        .tier = .i32_barrett,
        .keys_i32 = keys_i32,
    };
    errdefer st.deinit(gpa);

    if (mont) |mt| {
        st.tier = .i16_mont;
        st.mont = mt;
        const coefs = try gpa.alloc([2]i32, len);
        for (steps, 0..) |sm, q| coefs[q] = .{ sm.a, sm.c };
        st.coefs = coefs;
        const km = try gpa.alignedAlloc(i16, .@"16", len * 4);
        for (steps, 0..) |sm, q| {
            km[4 * q ..][0..4].* = .{ st.toState(sm.k), if (sm.a != 0) -1 else 0, st.toState(sm.c), 0 };
        }
        st.keys_m = km;
        const L: usize = if (jit.a64.exec_ok) 8 else 16;
        for ([3]i16{ @intCast(d), mt.qinv, mt.kred }, 0..) |v, q| @memset(st.consts_16[q * L ..][0..L], v);
        if (len >= 4 and jit.mod_qr_pix > 0 and !std.process.hasEnvVarConstant("ZPDF_NOJIT")) {
            if (jit.compileModMont(gpa)) |nat| {
                if (verifyModNative(&st, nat, jit.mod_qr_pix)) {
                    st.native = nat;
                    st.vec_pix = jit.mod_qr_pix;
                } else {
                    var bad = nat;
                    bad.deinit();
                }
            }
        }
    }
    if (qr) |qc| {
        st.tier = .i16_qr;
        st.qr = qc;
        const pad = (len + 7) & ~@as(usize, 7);
        const k16 = try gpa.alignedAlloc(i16, .@"16", pad + 8);
        @memset(k16, 0);
        const khalf = @divFloor(d, 2);
        for (steps, 0..) |sm, idx| {
            k16[idx] = @intCast(if (sm.k > khalf) sm.k - d else sm.k);
        }
        st.keys_i16 = k16;
        const k2: i16 = if (qc.pow2 and !jit.a64.exec_ok)
            @intCast(@as(i32, 1) << (qc.r - 1))
        else
            qc.k;
        if (jit.a64.exec_ok) {
            for (0..8) |l| {
                st.consts_16[l] = @intCast(d);
                st.consts_16[8 + l] = k2;
            }
        } else {
            for (0..16) |l| {
                st.consts_16[l] = @intCast(d);
                st.consts_16[16 + l] = k2;
            }
        }
        if (jit.mod_qr_pix > 0 and !std.process.hasEnvVarConstant("ZPDF_NOJIT")) {
            if (jit.compileModQR(gpa, qc.pow2, qc.s, qc.r)) |nat| {
                if (verifyModNative(&st, nat, jit.mod_qr_pix)) {
                    st.native = nat;
                    st.vec_pix = jit.mod_qr_pix;
                } else {
                    var bad = nat;
                    bad.deinit();
                }
            }
        }
    }
    return st;
}

fn verifyPow2Stage(st: *const ModStage, steps: []const StepMatch) bool {
    const mask: i64 = st.d - 1;
    const seeds = [_]i32{ 0, 1, st.d - 1, st.d - 2, @divFloor(st.d, 2), @divFloor(st.d, 2) + 1, @divFloor(st.d, 3), 17 };
    const checks = [_]usize{ st.rounds, 1, 3, 4, 14 };
    for (checks) |nr| {
        if (nr > st.rounds) continue;
        var xy: [128]i16 align(32) = [_]i16{0} ** 128;
        var rx: [64]i64 = undefined;
        var ry: [64]i64 = undefined;
        for (0..64) |p| {
            const x0 = @mod(seeds[p % seeds.len], st.d);
            const y0 = @mod(seeds[(p / seeds.len + p) % seeds.len], st.d);
            xy[p] = st.toState(x0);
            xy[64 + p] = st.toState(y0);
            rx[p] = x0;
            ry[p] = y0;
        }
        st.pow2Rounds(&xy, 64, 0, nr);
        for (0..64) |p| {
            var x = rx[p];
            var y = ry[p];
            for (steps[0..nr]) |sm| {
                const f = @as(i64, sm.a) * y * y + @as(i64, sm.c) * y + @as(i64, sm.k);
                const ny = if (sm.is_xor) (x ^ (f & mask)) & mask else (x + f) & mask;
                x = y;
                y = ny;
            }
            if (st.fromState(xy[p]) != x or st.fromState(xy[64 + p]) != y) return false;
        }
    }
    return true;
}

fn tryCompileModChain(gpa: std.mem.Allocator, b: *Builder, m: usize, n: usize, outs: []const u32, dom: []const f64) Err!?ModChain {
    const nodes = b.nodes.items;
    const nn = nodes.len;
    const reach = try gpa.alloc(bool, nn);
    defer gpa.free(reach);
    @memset(reach, false);
    const out_slice = outs[outs.len - n ..];
    for (out_slice) |o| reach[o] = true;
    var i = nn;
    while (i > 0) {
        i -= 1;
        if (!reach[i]) continue;
        const nd = nodes[i];
        switch (nd.kind) {
            .un => reach[nd.a] = true,
            .bin => {
                reach[nd.a] = true;
                reach[nd.b] = true;
            },
            .sel => {
                reach[nd.a] = true;
                reach[nd.b] = true;
                reach[nd.c] = true;
            },
            else => {},
        }
    }
    const rg = try gpa.alloc(Rng, nn);
    defer gpa.free(rg);
    for (0..nn) |id| rg[id] = if (reach[id]) rangeOf(nodes, rg, id, dom) else .{};

    // Busca la cadena más larga de pasos Feistel (permite cambios de módulo entre etapas)
    var best_end: u32 = 0;
    var best_len: usize = 0;
    const visited = try gpa.alloc(bool, nn);
    defer gpa.free(visited);
    @memset(visited, false);
    var id = nn;
    while (id > 0) {
        id -= 1;
        if (!reach[id] or visited[id]) continue;
        const sm0 = matchModStep(nodes, rg, @intCast(id)) orelse continue;
        visited[id] = true;
        var len: usize = 1;
        var prev_y = sm0.y_id;
        var prev_x = sm0.x_id;
        while (true) {
            if (!reach[prev_y]) break;
            const sm = matchModStep(nodes, rg, prev_y) orelse break;
            if (sm.y_id != prev_x) break;
            visited[prev_y] = true;
            len += 1;
            prev_y = sm.y_id;
            prev_x = sm.x_id;
        }
        if (len > best_len) {
            best_len = len;
            best_end = @intCast(id);
        }
    }
    if (best_len < 64) return null;

    // Recolecta pasos y marca nodos internos de la cadena
    const steps = try gpa.alloc(StepMatch, best_len);
    defer gpa.free(steps);
    const chain_mark = try gpa.alloc(bool, nn);
    defer gpa.free(chain_mark);
    @memset(chain_mark, false);
    var cur: u32 = best_end;
    var final_x: u32 = 0;
    var init_x: u32 = 0;
    var init_y: u32 = 0;
    var kpos = best_len;
    while (kpos > 0) {
        kpos -= 1;
        const sm = matchModStep(nodes, rg, cur) orelse return null;
        steps[kpos] = sm;
        if (kpos == best_len - 1) final_x = sm.y_id;
        if (kpos == 0) {
            init_x = sm.x_id;
            init_y = sm.y_id;
        }
        chain_mark[cur] = true;
        cur = sm.y_id;
    }
    const rx0 = rg[init_x];
    const ry0 = rg[init_y];
    if (!rx0.fin or !rx0.int or rx0.lo < 0 or rx0.hi >= EXACT or
        !ry0.fin or !ry0.int or ry0.lo < 0 or ry0.hi >= EXACT) return null;

    // Dividir en etapas contiguas de igual módulo d (máx 8 etapas)
    var st_list: std.ArrayList(ModStage) = .empty;
    var keep_stages = false;
    defer if (!keep_stages) {
        for (st_list.items) |*st| st.deinit(gpa);
        st_list.deinit(gpa);
    };
    try st_list.ensureTotalCapacity(gpa, 8);
    var seg0: usize = 0;
    while (seg0 < best_len) {
        if (st_list.items.len >= 8) return null;
        var seg1 = seg0 + 1;
        while (seg1 < best_len and steps[seg1].d == steps[seg0].d) : (seg1 += 1) {}
        const st = (try compileStage(gpa, steps[seg0..seg1])) orelse return null;
        st_list.appendAssumeCapacity(st);
        seg0 = seg1;
    }

    // Verifica que prefijo solo use entradas y no sea enorme
    var prefix = buildKernel(gpa, b, m, &.{ init_x, init_y }) catch return null;
    var keep_pre = false;
    defer if (!keep_pre) prefix.deinit(gpa);
    if (prefix.code.len > 64 or prefix.nregs > 64) return null;
    // Verifica que sufijo solo dependa de (final_x, final_y) y constantes
    var suffix = buildSuffixKernel(gpa, b, final_x, best_end, out_slice, chain_mark) catch return null;
    var keep_suf = false;
    defer if (!keep_suf) suffix.deinit(gpa);
    if (suffix.code.len > 128 or suffix.nregs > 64) return null;

    var all_16 = true;
    var any_native = false;
    for (st_list.items) |*st| {
        if (st.tier == .i32_barrett) all_16 = false;
        if (st.native != null or st.tier == .u16_pow2) any_native = true;
    }
    const builtin = @import("builtin");
    const fast_portable = builtin.cpu.arch == .aarch64 or
        (builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3));
    if (!builtin.is_test and !any_native and !fast_portable) return null;

    const dom_copy = try gpa.dupe(f64, dom);
    errdefer gpa.free(dom_copy);
    const stages_slice = try st_list.toOwnedSlice(gpa);
    keep_stages = true;
    keep_pre = true;
    keep_suf = true;
    comptime std.debug.assert(jit.mod_qr_pix == 0 or jit.mod_qr_pix == 64);
    const mc = ModChain{
        .stages = stages_slice,
        .total_rounds = best_len,
        .all_16 = all_16,
        .step = 64,
        .dom = dom_copy,
        .prefix = prefix,
        .suffix = suffix,
    };
    if (std.process.hasEnvVarConstant("ZPDF_DEBUG")) {
        for (mc.stages, 0..) |st, si| {
            std.debug.print("psc: modchain[{d}/{d}] d={d}, rondas={d}, nivel={s}, jit={}, pow2={}, k={d}\n", .{
                si + 1, mc.stages.len, st.d, st.rounds, @tagName(st.tier), st.native != null, st.qr.pow2, st.qr.k,
            });
        }
    }
    return mc;
}

fn verifyModNative(mc: *const ModStage, nat: jit.ModCode, npix: usize) bool {
    const d = mc.d;
    const d64: i64 = d;
    const seeds = [_]i32{ 0, 1, d - 1, d - 2, @divFloor(d, 2), @divFloor(d, 2) + 1, @divFloor(d, 3), 17 };
    const checks = [_]usize{ mc.rounds, 1, 3, 4, 14 };
    for (checks) |nr| {
        if (nr > mc.rounds) continue;
        var xy: [128]i16 align(32) = [_]i16{0} ** 128;
        var rx: [64]i64 = undefined;
        var ry: [64]i64 = undefined;
        for (0..npix) |p| {
            const x0 = if (p < seeds.len) @mod(seeds[p], d) else @as(i32, @intCast((p * 97 + 13) % @as(usize, @intCast(d))));
            const y0 = if (p < seeds.len) @mod(seeds[(p + 3) % seeds.len], d) else @as(i32, @intCast((p * 193 + 7) % @as(usize, @intCast(d))));
            xy[p] = mc.toState(x0);
            xy[npix + p] = mc.toState(y0);
            rx[p] = x0;
            ry[p] = y0;
        }
        mc.runNative(nat, &xy, npix, 0, nr);
        for (0..npix) |p| {
            if (!(p < 8 or (p & 7) == 0 or p == npix - 1)) continue;
            var x = rx[p];
            var y = ry[p];
            for (mc.keys_i32[0..nr], 0..) |kv, q| {
                const co: [2]i32 = if (mc.coefs.len > 0) mc.coefs[q] else .{ 1, 0 };
                const ny = @rem(x + co[0] * y * y + co[1] * y + kv, d64);
                x = y;
                y = ny;
            }
            const gx = @as(i64, mc.fromState(xy[p]));
            const gy = @as(i64, mc.fromState(xy[npix + p]));
            if (gx != x or gy != y) return false;
        }
    }
    return true;
}

// ------------------------------------------------------------------ pruebas

fn checkSame(src: []const u8, m: usize, n: usize, pts: []const f64) !void {
    const gpa = std.testing.allocator;
    var p = try ps.parse(gpa, src);
    defer p.deinit(gpa);
    const c = try compile(gpa, p.code, m, n);
    defer deinit(c, gpa);
    const cnt = pts.len / m;
    const out = try gpa.alloc(f64, cnt * n);
    defer gpa.free(out);
    c.evalBatch(pts, out, cnt);
    for (0..cnt) |i| {
        var st: [256]f64 = undefined;
        @memcpy(st[0..m], pts[i * m ..][0..m]);
        const sp = ps.run(p.code, &st, m);
        for (0..n) |j| {
            const want = if (sp >= n) st[sp - n + j] else 0;
            try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(out[i * n + j])));
        }
    }
}

test "psc igual al intérprete" {
    try checkSame("{ 2 copy mul 0.01 mul sin 1 add 2 div 3 1 roll 0.9 mul sin exch 1.3 mul cos add 2 add 4 div dup 1 exch sub }", 2, 3, &.{ 10, 20, 0.5, 0.25, -3, 7 });
    try checkSame("{ dup 0 gt { 1 } { 2 } ifelse exch pop }", 1, 1, &.{ 5, -5, 0 });
    // bucle con variantes equivalentes, núcleo y contador
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ 0 0 0\n");
    const pasos = [_][]const u8{
        "2 copy dup mul exch dup mul add 4 lt {2 copy mul 2 mul 3 1 roll dup mul exch dup mul exch sub 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll} if\n",
        "2 copy 0 index mul 2 1 roll dup mul exch add 4 exch gt {2 copy mul 2 exch mul 3 -2 roll 1 copy mul exch dup mul exch sub 4 index exch add exch 3 index add 3 2 roll 1 exch add 3 1 roll} if\n",
    };
    var rng = std.Random.DefaultPrng.init(7);
    for (0..300) |_| try src.appendSlice(gpa, pasos[rng.random().uintLessThan(usize, 2)]);
    try src.appendSlice(gpa, "pop pop 3 1 roll pop pop dup 300 ge {pop 0 0 0} {sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div} ifelse }");
    var pts: [2 * 40]f64 = undefined;
    for (0..40) |i| {
        pts[2 * i] = -2.1 + 2.8 * rng.random().float(f64);
        pts[2 * i + 1] = -1.4 + 2.8 * rng.random().float(f64);
    }
    pts[0] = -0.1;
    pts[1] = 0.1; // interior: ciclo
    pts[2] = 0.3;
    pts[3] = 0.0;
    try checkSame(src.items, 2, 3, &pts);
    {
        var p = try ps.parse(gpa, src.items);
        defer p.deinit(gpa);
        const c = try compile(gpa, p.code, 2, 3);
        defer deinit(c, gpa);
        try std.testing.expectEqual(@as(usize, 1), c.phases.len);
        try std.testing.expect(c.count >= 299);
        try std.testing.expectEqual(@as(usize, 1), c.phases[0].counters.len);
    }
}

test "psc: varios bucles seguidos (paso A y luego A + trampa)" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ 0 0 0\n");
    const paso = "2 copy dup mul exch dup mul add 4 lt {2 copy mul 2 mul 3 1 roll dup mul exch dup mul exch sub 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll} if\n";
    const trampa = "2 copy 16000 mul sin exch 16000 mul sin mul 0.85 gt {exch pop 100 exch} if\n";
    for (0..50) |_| try src.appendSlice(gpa, paso);
    for (0..300) |_| {
        try src.appendSlice(gpa, paso);
        try src.appendSlice(gpa, trampa);
    }
    try src.appendSlice(gpa, "pop pop 3 1 roll pop pop dup 350 ge {pop 0 0 0} {sqrt 40 mul dup sin 1 add 2 div exch dup 50 add cos 1 add 2 div exch 110 add sin 1 add 2 div} ifelse }");
    var rng = std.Random.DefaultPrng.init(11);
    var pts: [2 * 200]f64 = undefined;
    for (0..200) |i| {
        pts[2 * i] = -0.8 + 1.2 * rng.random().float(f64);
        pts[2 * i + 1] = -0.6 + 1.2 * rng.random().float(f64);
    }
    try checkSame(src.items, 2, 3, &pts);
    var p = try ps.parse(gpa, src.items);
    defer p.deinit(gpa);
    const c = try compile(gpa, p.code, 2, 3);
    defer deinit(c, gpa);
    try std.testing.expectEqual(@as(usize, 2), c.phases.len);
    try std.testing.expect(c.count >= 340);

    // con código distinto entre los dos bucles (va en `glue`)
    src.clearRetainingCapacity();
    try src.appendSlice(gpa, "{ 0 0 0\n");
    for (0..30) |_| try src.appendSlice(gpa, paso);
    try src.appendSlice(gpa, "2 copy add 0 lt {exch 0.5 mul exch} if\n");
    for (0..40) |_| {
        try src.appendSlice(gpa, paso);
        try src.appendSlice(gpa, trampa);
    }
    try src.appendSlice(gpa, "pop pop 3 1 roll pop pop dup 70 ge {pop 0 0 0} {sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div} ifelse }");
    try checkSame(src.items, 2, 3, &pts);
    var p2 = try ps.parse(gpa, src.items);
    defer p2.deinit(gpa);
    const c2 = try compile(gpa, p2.code, 2, 3);
    defer deinit(c2, gpa);
    try std.testing.expectEqual(@as(usize, 2), c2.phases.len);
    try std.testing.expect(c2.phases[0].glue != null);
}

test "psc: evalStream igual que evalBatch" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ 0 0 0\n");
    const paso = "2 copy dup mul exch dup mul add 4 lt {2 copy mul 2 mul 3 1 roll dup mul exch dup mul exch sub 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll} if\n";
    const trampa = "2 copy 16000 mul sin exch 16000 mul sin mul 0.85 gt {exch pop 100 exch} if\n";
    for (0..40) |_| try src.appendSlice(gpa, paso);
    for (0..600) |_| {
        try src.appendSlice(gpa, paso);
        try src.appendSlice(gpa, trampa);
    }
    try src.appendSlice(gpa, "pop pop 3 1 roll pop pop dup 640 ge {pop 0 0 0} {sqrt 40 mul dup sin 1 add 2 div exch dup 50 add cos 1 add 2 div exch 110 add sin 1 add 2 div} ifelse }");
    var p = try ps.parse(gpa, src.items);
    defer p.deinit(gpa);
    const c = try compile(gpa, p.code, 2, 3);
    defer deinit(c, gpa);
    try std.testing.expect(c.streamable());
    const N = 3000;
    const in = try gpa.alloc(f64, 2 * N);
    defer gpa.free(in);
    var rng = std.Random.DefaultPrng.init(13);
    for (0..N) |i| {
        in[2 * i] = -0.8 + 1.2 * rng.random().float(f64);
        in[2 * i + 1] = -0.6 + 1.2 * rng.random().float(f64);
    }
    const want = try gpa.alloc(f64, 3 * N);
    defer gpa.free(want);
    c.evalBatch(in, want, N);
    const got = try gpa.alloc(f64, 3 * N);
    defer gpa.free(got);
    @memset(got, -1);
    // peticiones de tamaños variados, en desorden: la cola se rellena muchas veces
    const SC = struct {
        in: []const f64,
        out: []f64,
        cur: usize = 0,
        rng: std.Random.DefaultPrng,
        fn pull(ctx: *anyopaque, buf: []f64, ids: []u32) usize {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(1 + s.rng.random().uintLessThan(usize, 300), ids.len, s.in.len / 2 - s.cur);
            for (0..n) |k| {
                const id = s.in.len / 2 - 1 - (s.cur + k);
                buf[2 * k] = s.in[2 * id];
                buf[2 * k + 1] = s.in[2 * id + 1];
                ids[k] = @intCast(id);
            }
            s.cur += n;
            return n;
        }
        fn push(ctx: *anyopaque, ids: []const u32, out: []const f64) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            for (ids, 0..) |id, q| @memcpy(s.out[3 * id ..][0..3], out[3 * q ..][0..3]);
        }
    };
    var sc = SC{ .in = in, .out = got, .rng = std.Random.DefaultPrng.init(3) };
    c.evalStream(.{ .ctx = &sc, .pull = SC.pull, .push = SC.push }, null);
    for (want, got) |w, g| try std.testing.expectEqual(@as(u64, @bitCast(w)), @as(u64, @bitCast(g)));
    // y los dos, iguales al intérprete en una muestra
    try checkSame(src.items, 2, 3, in[0..200]);
}

test "psc: sin/cos en vector igual que el escalar" {
    var rng = std.Random.DefaultPrng.init(5);
    const R = rng.random();
    const scales = [_]f64{ 1, 100, 1000, 16000, 1e6, 1e8, 2e9 };
    for (scales) |sc| {
        for (0..2000) |_| {
            var a: @Vector(8, f64) = undefined;
            for (0..8) |l| a[l] = (R.float(f64) * 2 - 1) * sc;
            if (R.boolean()) {
                for (0..8) |l| a[l] = @round(a[l] / 90) * 90 + (R.float(f64) - 0.5) * 1e-9 * sc;
            }
            inline for (.{ false, true }) |ic| {
                const r = vtrig(8, a, ic);
                for (0..8) |l| {
                    const want = ps.op1(if (ic) .cos else .sin, a[l]);
                    try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(r[l])));
                }
            }
        }
    }
}

test "psc: operaciones enteras en vector igual que ps.op2" {
    const e = EXACT;
    const vals = [_]f64{ 0, -0.0, 1, -1, 2, 3, -3, 7.9, -7.9, 0.5, -0.5, 4093, -4093, 4092.5, 16752648, -16752648, 1e9 + 7, e / 4 - 1, e / 4, -e / 4, e / 2 - 1, e / 2, e - 1, e, -e, e + 2, 3 * e, 1e300, -1e300, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), 1e-300, 123456789.25 };
    var rng = std.Random.DefaultPrng.init(11);
    const ops = [_]Op{ .mod, .idiv, .@"and", .@"or", .xor, .add, .sub, .mul, .div, .lt, .le, .eq, .ne, .bitshift };
    var xs: [4096]f64 = undefined;
    for (&xs, 0..) |*x, i| {
        x.* = if (i < vals.len) vals[i] else switch (i % 4) {
            0 => @floatFromInt(rng.random().intRangeAtMost(i64, -5000, 5000)),
            1 => @floatFromInt(rng.random().intRangeAtMost(i64, -(1 << 52), 1 << 52)),
            2 => (rng.random().float(f64) - 0.5) * 1e6,
            else => vals[rng.random().uintLessThan(usize, vals.len)],
        };
    }
    for (ops) |op| {
        var k: usize = 0;
        while (k + W <= xs.len) : (k += 1) {
            var a: V = undefined;
            var b: V = undefined;
            for (0..W) |l| {
                a[l] = xs[(k + l) % xs.len];
                b[l] = xs[(k * 7 + l * 13 + 5) % xs.len];
            }
            const r = vbin(W, op, a, b);
            for (0..W) |l| try std.testing.expectEqual(@as(u64, @bitCast(ps.op2(op, a[l], b[l]))), @as(u64, @bitCast(r[l])));
        }
    }
    // mod por constante (motor por lotes): todos los divisores válidos de la tabla
    for (xs[0..200]) |kv| {
        const y = @abs(@trunc(kv));
        if (!(y >= 1 and y < EXACT / 2)) continue;
        var k: usize = 0;
        while (k + W <= xs.len) : (k += W) {
            const a: V = xs[k..][0..W].*;
            const r = vmodK(W, a, @splat(y), @splat(1 / y)) orelse continue;
            for (0..W) |l| try std.testing.expectEqual(@as(u64, @bitCast(ps.op2(.mod, a[l], kv))), @as(u64, @bitCast(r[l])));
        }
    }
}

test "psc: motor en línea igual al intérprete" {
    const gpa = std.testing.allocator;
    // rondas de Feistel enteras (mod, idiv, xor...), sel con dos constantes, una operación sin
    // versión en vector con constante y salidas constantes
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ cvi exch cvi exch\n");
    var rng = std.Random.DefaultPrng.init(5);
    for (0..300) |i| {
        const k = rng.random().uintLessThan(u32, 4093);
        // texto antes y después de la clave
        const t: [2][]const u8 = switch (i % 6) {
            0 => .{ "dup dup mul ", " add 3 -1 roll add 4093 mod\n" },
            1 => .{ "0 index dup mul ", " exch add 3 2 roll add 4093 mod\n" },
            2 => .{ "dup ", " xor 3 1 roll exch 7 idiv add 4093 mod\n" },
            3 => .{ "dup 5 gt { ", " } { 17 } ifelse 3 -1 roll add 4093 mod\n" },
            4 => .{ "dup ", " and exch 2 bitshift or 4093 mod exch\n" },
            else => .{ "dup 1.5 exp ", " mod cvi add 4093 mod exch\n" },
        };
        var buf: [16]u8 = undefined;
        try src.appendSlice(gpa, t[0]);
        try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "{d}", .{k}));
        try src.appendSlice(gpa, t[1]);
    }
    try src.appendSlice(gpa, "exch 4092 div exch 4092 div 1 2 index sub 0.25 }");
    var pts: [2 * 300]f64 = undefined;
    for (0..300) |i| {
        pts[2 * i] = rng.random().float(f64) * 1000;
        pts[2 * i + 1] = rng.random().float(f64) * 1000;
    }
    pts[0] = -3.5;
    pts[1] = 1e17;
    try checkSame(src.items, 2, 4, &pts);
    var p = try ps.parse(gpa, src.items);
    defer p.deinit(gpa);
    const c = try compile(gpa, p.code, 2, 4);
    defer deinit(c, gpa);
    try std.testing.expect(c.prefix.line.len > 0);
    // con dominio: carriles enteros donde se demuestra (las entradas se recortan a él)
    try checkSameDom(src.items, 2, 4, &pts, &.{ 0, 1000, 0, 1000 });
    try checkSameDom(src.items, 2, 4, &pts, &.{ -50, 1000, 0, 1e6 });
}

/// checkSame con el dominio: el intérprete recibe las entradas recortadas (como Function.eval)
fn checkSameDom(src: []const u8, m: usize, n: usize, pts: []const f64, dom: []const f64) !void {
    const gpa = std.testing.allocator;
    var p = try ps.parse(gpa, src);
    defer p.deinit(gpa);
    const c = try compileSegs(gpa, p.code, p.segs, m, n, dom);
    defer deinit(c, gpa);
    const cnt = pts.len / m;
    const out = try gpa.alloc(f64, cnt * n);
    defer gpa.free(out);
    const out2 = try gpa.alloc(f64, cnt * n);
    defer gpa.free(out2);
    c.evalBatch(pts, out, cnt);
    c.evalBatchDom(pts, out2, cnt, dom);
    for (0..cnt) |i| {
        var st: [256]f64 = undefined;
        for (0..m) |k| {
            st[k] = std.math.clamp(pts[i * m + k], dom[2 * k], dom[2 * k + 1]);
            if (std.math.isNan(st[k])) st[k] = dom[2 * k];
        }
        const sp = ps.run(p.code, &st, m);
        for (0..n) |j| {
            const want = if (sp >= n) st[sp - n + j] else 0;
            try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(out[i * n + j])));
            try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(out2[i * n + j])));
        }
    }
}

test "psc: modchain igual al intérprete" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { d: u32, rounds: usize, pow2: bool }{
        .{ .d = 4093, .rounds = 200, .pow2 = true },
        .{ .d = 4093, .rounds = 201, .pow2 = true },
        .{ .d = 997, .rounds = 200, .pow2 = false },
    };
    var rng = std.Random.DefaultPrng.init(29);
    for (cases) |cs| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try src.appendSlice(gpa, "{ cvi exch cvi exch\n");
        var buf: [96]u8 = undefined;
        for (0..cs.rounds) |_| {
            const k = rng.random().uintLessThan(u32, cs.d);
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup dup mul {d} add 3 -1 roll add {d} mod\n", .{ k, cs.d }));
        }
        try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "exch {d} div exch {d} div 1 2 index sub }}", .{ cs.d - 1, cs.d - 1 }));
        var pts: [2 * 80]f64 = undefined;
        for (0..80) |i| {
            pts[2 * i] = rng.random().float(f64) * @as(f64, @floatFromInt(cs.d - 1));
            pts[2 * i + 1] = rng.random().float(f64) * @as(f64, @floatFromInt(cs.d - 1));
        }
        const dom = [_]f64{ 0, @floatFromInt(cs.d - 1), 0, @floatFromInt(cs.d - 1) };
        try checkSameDom(src.items, 2, 3, &pts, &dom);
        var p = try ps.parse(gpa, src.items);
        defer p.deinit(gpa);
        const c = try compileSegs(gpa, p.code, p.segs, 2, 3, &dom);
        defer deinit(c, gpa);
        try std.testing.expect(c.mod_chain != null);
        try std.testing.expectEqual(ModTier.i16_qr, c.mod_chain.?.stages[0].tier);
        try std.testing.expectEqual(cs.pow2, c.mod_chain.?.stages[0].qr.pow2);
        try std.testing.expectEqual(cs.rounds, c.mod_chain.?.total_rounds);
        if (jit.mod_qr_pix > 0) try std.testing.expect(c.mod_chain.?.stages[0].native != null);
    }
}

test "psc: formas distintas del mismo paso dan un solo bucle" {
    const gpa = std.testing.allocator;
    // cada una dice lo mismo que la primera: 2x = x + x, b - a = -(a - b), lt = ge not, ramas
    // cambiadas, restas de negados, giros de pila...
    const pasos = [_][]const u8{
        "2 copy dup mul exch dup mul add 4 lt {2 copy mul 2 mul 3 1 roll dup mul exch dup mul exch sub 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll} if\n",
        "2 copy dup mul exch dup mul add 4 ge not {2 copy mul dup add 3 1 roll 1 copy mul exch dup mul sub neg 4 index add exch 3 index add 3 2 roll -1 sub 3 1 roll} if\n",
        "1 index dup mul 1 index dup mul add 4 exch le {} {2 copy mul .5 div 3 1 roll dup mul neg exch dup mul add 4 index add exch 3 index neg sub 3 -1 roll 1 add 3 1 roll} ifelse\n",
        "2 copy neg dup mul exch neg dup mul add 4 lt not not {2 copy neg mul -2 mul 3 1 roll dup mul exch dup mul exch neg add 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll} if\n",
    };
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ 0 0 0\n");
    var rng = std.Random.DefaultPrng.init(11);
    for (0..300) |_| try src.appendSlice(gpa, pasos[rng.random().uintLessThan(usize, pasos.len)]);
    try src.appendSlice(gpa, "pop pop 3 1 roll pop pop dup 300 ge {pop 0 0 0} {sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div} ifelse }");
    var pts: [2 * 80]f64 = undefined;
    for (0..80) |i| {
        pts[2 * i] = -2.1 + 2.8 * rng.random().float(f64);
        pts[2 * i + 1] = -1.4 + 2.8 * rng.random().float(f64);
    }
    pts[0..6].* = .{ 0, 0, 0, -0.0, -0.1, 0.1 };
    const dom = [_]f64{ -2.1, 0.7, -1.4, 1.4 };
    try checkSameDom(src.items, 2, 3, &pts, &dom);
    var p = try ps.parse(gpa, src.items);
    defer p.deinit(gpa);
    const c = try compileSegs(gpa, p.code, p.segs, 2, 3, &dom);
    defer deinit(c, gpa);
    try std.testing.expectEqual(@as(usize, 1), c.phases.len);
    try std.testing.expect(c.count >= 299);
}

test "psc: con NaN posible, ge not no es lt" {
    const gpa = std.testing.allocator;
    // x crece hasta infinito, y inf - inf = NaN: la comparación con NaN sale falsa y su
    // negación, cierta
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ 0 exch\n");
    for (0..40) |i| try src.appendSlice(gpa, if (i % 2 == 0)
        "dup dup mul dup sub 1 ge not { exch 1 add exch dup mul } if\n"
    else
        "dup dup mul dup sub 1 lt { exch 1 add exch dup mul } if\n");
    try src.appendSlice(gpa, "pop }");
    try checkSameDom(src.items, 1, 1, &.{ 0.5, 1, 2, 3, 100, -7 }, &.{ -1000, 1000 });
    // lo mismo sin poder acotar una rama
    try checkSameDom("{ dup dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup mul dup sub 0 ge not {1} {2} ifelse exch pop }", 1, 1, &.{ 0.5, 1, 2, 3, -7 }, &.{ -1000, 1000 });
    // atan y exp ven el signo del cero: -(a - b) no se cambia
    try checkSameDom("{ dup dup sub neg exch pop -1 atan }", 1, 1, &.{ 0.5, 1 }, &.{ -10, 10 });
}

test "psc: modchain con rondas lineales y cuadráticas" {
    const gpa = std.testing.allocator;
    const formas = [_][]const u8{ // k, c, d (c = 0: cuadrática)
        "dup dup mul {k} add 3 -1 roll add {d} mod\n",
        "dup {c} mul {k} add 3 -1 roll add {d} mod\n",
        "exch 1 index {k} exch {c} mul add add {d} mod\n",
        "dup dup {c} add mul {k} add 3 -1 roll add {d} mod\n", // y^2 + c·y
        "dup dup mul 3 -1 roll add {k} neg sub {d} mod\n",
    };
    var rng = std.Random.DefaultPrng.init(31);
    const r = rng.random();
    for ([_]u32{ 3, 7, 997, 3001, 4021, 4093, 4096, 5003, 6007 }) |d| {
        for ([_]usize{ 200, 203, 5001 }) |rounds| {
            if (rounds > 300 and d != 4021) continue;
            var src: std.ArrayList(u8) = .empty;
            defer src.deinit(gpa);
            try src.appendSlice(gpa, "{ cvi 2 -1 roll cvi exch\n");
            for (0..rounds) |_| {
                var f = formas[r.uintLessThan(usize, formas.len)];
                while (std.mem.indexOfScalar(u8, f, '{')) |i| {
                    try src.appendSlice(gpa, f[0..i]);
                    var buf: [16]u8 = undefined;
                    const v = switch (f[i + 1]) {
                        'k' => r.uintLessThan(u32, d),
                        'c' => 1 + r.uintLessThan(u32, d - 1),
                        else => d,
                    };
                    try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "{d}", .{v}));
                    f = f[i + 3 ..];
                }
                try src.appendSlice(gpa, f);
            }
            var buf: [96]u8 = undefined;
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "exch {d} div exch {d} div 1 2 index sub }}", .{ d - 1, d - 1 }));
            var pts: [2 * 200]f64 = undefined;
            for (&pts) |*v| v.* = r.float(f64) * 1000;
            const dom = [_]f64{ 0, 1000, 0, 1000 };
            try checkSameDom(src.items, 2, 3, &pts, &dom);
            var p = try ps.parse(gpa, src.items);
            defer p.deinit(gpa);
            const c = try compileSegs(gpa, p.code, p.segs, 2, 3, &dom);
            defer deinit(c, gpa);
            if (d % 2 == 1) {
                try std.testing.expect(c.mod_chain != null);
                try std.testing.expectEqual(ModTier.i16_mont, c.mod_chain.?.stages[0].tier);
                if (jit.mod_qr_pix > 0) try std.testing.expect(c.mod_chain.?.stages[0].native != null);
            } else if ((d & (d - 1)) == 0) {
                try std.testing.expect(c.mod_chain != null);
                try std.testing.expectEqual(ModTier.u16_pow2, c.mod_chain.?.stages[0].tier);
            }
        }
    }
}

test "psc: modchain multietapa (mod primo + binario add/xor con mod/and)" {
    const gpa = std.testing.allocator;
    var rng = std.Random.DefaultPrng.init(41);
    const r = rng.random();
    const p_mod: u32 = 3889;
    const d2: u32 = 4096;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "{ cvi exch cvi exch\n");
    var buf: [128]u8 = undefined;
    // Etapa 1: 120 rondas mod primo (lineales y cuadráticas)
    for (0..120) |_| {
        const k = r.uintLessThan(u32, p_mod);
        if (r.boolean()) {
            const c = 2 + r.uintLessThan(u32, p_mod - 2);
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup {d} mul {d} add 3 -1 roll add {d} mod\n", .{ c, k, p_mod }));
        } else {
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup dup mul {d} add 3 -1 roll add {d} mod\n", .{ k, p_mod }));
        }
    }
    // Etapa 2: 120 rondas binarias (add/xor + 4096 mod / 4095 and)
    for (0..120) |_| {
        const k = r.uintLessThan(u32, d2);
        const mix = if (r.boolean()) "xor" else "add";
        const red = if (r.boolean()) "4095 and" else "4096 mod";
        if (r.boolean()) {
            const c = 2 + r.uintLessThan(u32, d2 - 2);
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup {d} mul {d} add 3 -1 roll {s} {s}\n", .{ c, k, mix, red }));
        } else {
            try src.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup dup mul {d} add 3 -1 roll {s} {s}\n", .{ k, mix, red }));
        }
    }
    try src.appendSlice(gpa, "exch 4095 div exch 4095 div 1 2 index sub }");
    var pts: [2 * 200]f64 = undefined;
    for (&pts) |*v| v.* = r.float(f64) * 1000;
    const dom = [_]f64{ 0, 1000, 0, 1000 };
    try checkSameDom(src.items, 2, 3, &pts, &dom);
    var p = try ps.parse(gpa, src.items);
    defer p.deinit(gpa);
    const c = try compileSegs(gpa, p.code, p.segs, 2, 3, &dom);
    defer deinit(c, gpa);
    try std.testing.expect(c.mod_chain != null);
    try std.testing.expectEqual(@as(usize, 2), c.mod_chain.?.stages.len);
    try std.testing.expectEqual(ModTier.i16_mont, c.mod_chain.?.stages[0].tier);
    try std.testing.expectEqual(ModTier.u16_pow2, c.mod_chain.?.stages[1].tier);
    try std.testing.expectEqual(@as(usize, 240), c.mod_chain.?.total_rounds);
}
