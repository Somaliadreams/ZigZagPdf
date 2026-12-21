//! Pruebas del JIT AArch64 comunes al emulador (host.zig, en cualquier máquina) y al arnés
//! sin sistema operativo de QEMU (bare.zig, código nativo).
//!
//! Referencia: `refRun` repite la semántica de Kernel.run de psc.zig (8 carriles, las mismas
//! expresiones vectoriales de Zig); en QEMU, además, se compara el programa entero con psc con
//! y sin JIT (bare.zig).
const std = @import("std");
const zpdf = @import("zpdf");
pub const jit = zpdf.jit;
pub const a64 = jit.a64;
pub const Ins = jit.Ins;
pub const V = @Vector(8, f64);
const VU = @Vector(8, u64);

/// Kernel.run de psc.zig (L = 8), solo con las operaciones que traduce el JIT.
pub fn refRun(code: []const Ins, regs: []V) void {
    const zero: V = @splat(0);
    const one: V = @splat(1);
    for (code) |i| {
        const a = regs[i.a];
        regs[i.d] = switch (i.kind) {
            .copy => a,
            .sel => @select(f64, a != zero, regs[i.b], regs[i.c]),
            .un => switch (i.op) {
                .abs => @abs(a),
                .neg => -a,
                .floor => @floor(a),
                .ceiling => @ceil(a),
                .cvi, .truncate => @trunc(a),
                .round => @floor(a + @as(V, @splat(0.5))),
                .sqrt => @sqrt(@max(zero, a)),
                .sin => jit.trig.vtrig(8, a, false),
                .cos => jit.trig.vtrig(8, a, true),
                else => unreachable,
            },
            .bin => blk: {
                const b = regs[i.b];
                break :blk switch (i.op) {
                    .add => a + b,
                    .sub => a - b,
                    .mul => a * b,
                    .div => @select(f64, b != zero, a / b, zero),
                    .lt => @select(f64, a < b, one, zero),
                    .le => @select(f64, a <= b, one, zero),
                    .eq => @select(f64, a == b, one, zero),
                    .ne => @select(f64, a != b, one, zero),
                    else => unreachable,
                };
            },
        };
    }
}

/// Paso de bucle de referencia: núcleo y movimiento paralelo salidas -> entradas.
pub fn refStep(code: []const Ins, outs: []const u32, regs: []V) void {
    refRun(code, regs);
    var tmp: [64]V = undefined;
    for (outs, 0..) |o, k| tmp[k] = regs[o];
    for (outs, 0..) |_, k| regs[k] = tmp[k];
}

// ------------------------------------------------------------------ comparación

pub const Mode = enum {
    /// bit a bit; dos NaN con distinta carga se cuentan aparte (LLVM puede conmutar los
    /// operandos de add/mul en el intérprete, y entonces cambia qué NaN se propaga)
    strict,
    /// emulador en otra máquina: el intérprete de referencia es x86 (otro NaN por defecto)
    nan_any,
};

pub const Stats = struct {
    cases: u64 = 0,
    lanes: u64 = 0,
    fails: u64 = 0,
    nan_payload: u64 = 0,
    skipped: u64 = 0, // el JIT no lo tradujo (operaciones o registros)
    first_fail: [200]u8 = undefined,
    first_fail_len: usize = 0,

    pub fn add(s: *Stats, o: Stats) void {
        s.cases += o.cases;
        s.lanes += o.lanes;
        s.fails += o.fails;
        s.nan_payload += o.nan_payload;
        s.skipped += o.skipped;
        if (s.first_fail_len == 0 and o.first_fail_len > 0) {
            s.first_fail = o.first_fail;
            s.first_fail_len = o.first_fail_len;
        }
    }
};

fn isNan(x: u64) bool {
    return (x & 0x7FF0000000000000) == 0x7FF0000000000000 and (x & 0xFFFFFFFFFFFFF) != 0;
}

/// Compara dos valores; true si valen como iguales.
pub fn same(st: *Stats, mode: Mode, got: f64, want: f64, what: []const u8, idx: usize) bool {
    st.lanes += 1;
    const g: u64 = @bitCast(got);
    const w: u64 = @bitCast(want);
    if (g == w) return true;
    if (isNan(g) and isNan(w)) {
        if (mode == .strict) st.nan_payload += 1;
        return true;
    }
    st.fails += 1;
    if (st.first_fail_len == 0) {
        const s = std.fmt.bufPrint(&st.first_fail, "{s}[{d}]: jit {x:0>16} ({e}) ref {x:0>16} ({e})", .{ what, idx, g, got, w, want }) catch st.first_fail[0..0];
        st.first_fail_len = s.len;
    }
    return false;
}

// ------------------------------------------------------------------ valores y núcleos aleatorios

/// Valores de prueba: casos límite (±0, ±inf, NaN, subnormales, empates de redondeo,
/// enteros grandes) mezclados con valores normales.
pub fn randVal(r: std.Random) f64 {
    const edge = [_]f64{
        0,                      -0.0,                      1,          -1,
        0.5,                    -0.5,                      1.5,        -1.5,
        2.5,                    -2.5,                      std.math.inf(f64), -std.math.inf(f64),
        std.math.nan(f64),      1e300,                     -1e300,     4.9406564584124654e-324,
        -2.2250738585072009e-308, 4503599627370497.0,      -0.49999999999999994, 0.49999999999999994,
        9007199254740993.0,     1e-310,                    3,          4,
    };
    if (r.uintLessThan(u32, 3) == 0) return edge[r.uintLessThan(usize, edge.len)];
    return switch (r.uintLessThan(u32, 3)) {
        0 => (r.float(f64) - 0.5) * 8,
        1 => @round((r.float(f64) - 0.5) * 16) / 2, // medios exactos
        else => (r.float(f64) - 0.5) * 1e6,
    };
}

pub const KConst = struct { reg: u32, v: f64 };

pub const RK = struct {
    code: []Ins,
    outs: []u32,
    is_const: []bool,
    consts: []KConst,
    core: []bool,
    nregs: u32,

    pub fn deinit(k: *RK, gpa: std.mem.Allocator) void {
        gpa.free(k.code);
        gpa.free(k.outs);
        gpa.free(k.is_const);
        gpa.free(k.consts);
        gpa.free(k.core);
    }
};

const UN_OPS = [_]zpdf.ps.Op{ .abs, .neg, .floor, .ceiling, .cvi, .truncate, .round, .sqrt };
const BIN_OPS = [_]zpdf.ps.Op{ .add, .sub, .mul, .div, .lt, .le, .eq, .ne, .add, .mul, .sub };
const CMP_OPS = [_]zpdf.ps.Op{ .lt, .le, .eq, .ne };

/// Núcleo aleatorio con la forma de los de psc: entradas 0..D, constantes después y
/// temporales al final; los registros se reutilizan y algunas entradas se pisan.
pub fn randKernel(gpa: std.mem.Allocator, r: std.Random) !RK {
    const D: u32 = 1 + r.uintLessThan(u32, 6);
    const C: u32 = r.uintLessThan(u32, 5);
    const T: u32 = 1 + r.uintLessThan(u32, 9);
    const nregs = D + C + T;
    const N = 1 + r.uintLessThan(usize, 28);
    var code: std.ArrayList(Ins) = .empty;
    errdefer code.deinit(gpa);
    var defined: [64]bool = [_]bool{false} ** 64;
    var is_cmp: [64]bool = [_]bool{false} ** 64;
    for (0..D + C) |k| defined[k] = true;
    const is_const = try gpa.alloc(bool, nregs);
    errdefer gpa.free(is_const);
    @memset(is_const, false);
    var consts: std.ArrayList(KConst) = .empty;
    errdefer consts.deinit(gpa);
    for (D..D + C) |k| {
        is_const[k] = true;
        try consts.append(gpa, .{ .reg = @intCast(k), .v = randVal(r) });
    }
    const pick = struct {
        fn f(rr: std.Random, def: []const bool, n: u32) u32 {
            while (true) {
                const k = rr.uintLessThan(u32, n);
                if (def[k]) return k;
            }
        }
    }.f;
    for (0..N) |_| {
        // destino: un temporal casi siempre; a veces una entrada (se pisa)
        const d: u32 = if (r.uintLessThan(u32, 5) == 0) r.uintLessThan(u32, D) else D + C + r.uintLessThan(u32, T);
        var ins: Ins = .{ .kind = .copy, .op = .push, .d = d, .a = 0, .b = 0, .c = 0 };
        const t = r.uintLessThan(u32, 100);
        if (t < 6) {
            ins.kind = .copy;
            ins.a = pick(r, &defined, nregs);
        } else if (t < 30) {
            ins.kind = .un;
            ins.op = UN_OPS[r.uintLessThan(usize, UN_OPS.len)];
            ins.a = pick(r, &defined, nregs);
        } else if (t < 78) {
            ins.kind = .bin;
            ins.op = BIN_OPS[r.uintLessThan(usize, BIN_OPS.len)];
            ins.a = pick(r, &defined, nregs);
            ins.b = pick(r, &defined, nregs);
        } else {
            ins.kind = .sel;
            // condición: casi siempre una comparación (máscara), a veces cualquier valor
            var cond = pick(r, &defined, nregs);
            if (r.uintLessThan(u32, 4) != 0) {
                var tries: usize = 0;
                while (!is_cmp[cond] and tries < 20) : (tries += 1) cond = pick(r, &defined, nregs);
            }
            ins.a = cond;
            ins.b = pick(r, &defined, nregs);
            ins.c = pick(r, &defined, nregs);
        }
        try code.append(gpa, ins);
        defined[d] = true;
        is_cmp[d] = ins.kind == .bin and std.mem.indexOfScalar(zpdf.ps.Op, &CMP_OPS, ins.op) != null;
    }
    const outs = try gpa.alloc(u32, D);
    errdefer gpa.free(outs);
    for (0..D) |k| {
        outs[k] = if (r.uintLessThan(u32, 4) == 0) @intCast(k) else pick(r, &defined, nregs);
    }
    const core = try gpa.alloc(bool, D);
    for (core) |*c| c.* = r.boolean();
    return .{ .code = try code.toOwnedSlice(gpa), .outs = outs, .is_const = is_const, .consts = try consts.toOwnedSlice(gpa), .core = core, .nregs = nregs };
}

/// Rellena los registros: entradas y temporales al azar por carril, constantes iguales en
/// los 8 carriles (como loadConsts de psc).
pub fn fillRegs(r: std.Random, regs: []V, consts: []const KConst) void {
    for (regs) |*x| {
        for (0..8) |l| x[l] = randVal(r);
    }
    for (consts) |c| regs[c.reg] = @splat(c.v);
}

// ------------------------------------------------------------------ ejecutor

/// Lo que hace falta de cada lado: compilar y llamar (nativo) o emular.
/// E.once(code, regs) bool; E.loop(code, outs, nregs, regs, n) bool;
/// E.regLoop(code, outs, is_const, core, regs, n) bool  (false: no traducido)
pub fn kernelTests(comptime E: type, gpa: std.mem.Allocator, r: std.Random, mode: Mode, n_cases: usize, st: *Stats) !void {
    for (0..n_cases) |ci| {
        var k = try randKernel(gpa, r);
        defer k.deinit(gpa);
        try testKernel(E, gpa, r, mode, k.code, k.outs, k.is_const, k.consts, k.core, k.nregs, ci, st);
    }
}

/// Prueba un núcleo en las tres formas (una vez, bucle en memoria, bucle en registros con y
/// sin máscaras) contra la referencia. Sin `core_opt` (núcleos que no son pasos de bucle:
/// salidas que no vuelven a las entradas), solo la primera.
pub fn testKernel(comptime E: type, gpa: std.mem.Allocator, r: std.Random, mode: Mode, code: []const Ins, outs: []const u32, is_const: []const bool, consts: []const KConst, core_opt: ?[]const bool, nregs: u32, ci: usize, st: *Stats) !void {
    const D = outs.len;
    const total = nregs + 2 * D + 4;
    const regs = try gpa.alignedAlloc(V, .@"64", total);
    defer gpa.free(regs);
    const want = try gpa.alignedAlloc(V, .@"64", total);
    defer gpa.free(want);
    var name_buf: [48]u8 = undefined;
    // una vez
    {
        fillRegs(r, regs, consts);
        @memcpy(want, regs);
        refRun(code, want);
        st.cases += 1;
        if (try E.once(gpa, code, regs)) {
            const nm = std.fmt.bufPrint(&name_buf, "once#{d}", .{ci}) catch "once";
            for (0..nregs) |k| for (0..8) |l| {
                _ = same(st, mode, regs[k][l], want[k][l], nm, k * 8 + l);
            };
        } else st.skipped += 1;
    }
    const core = core_opt orelse return;
    const ns = [_]u64{ 1, 2, 3, 16, 64 };
    // bucle en memoria
    {
        const n = ns[r.uintLessThan(usize, ns.len)];
        fillRegs(r, regs, consts);
        @memcpy(want, regs);
        for (0..n) |_| refStep(code, outs, want);
        st.cases += 1;
        if (try E.loop(gpa, code, outs, nregs, regs, n)) {
            const nm = std.fmt.bufPrint(&name_buf, "loop#{d} n={d}", .{ ci, n }) catch "loop";
            for (0..D) |k| for (0..8) |l| {
                _ = same(st, mode, regs[k][l], want[k][l], nm, k * 8 + l);
            };
        } else st.skipped += 1;
    }
    // bucle en registros, sin y con máscaras
    for ([_]bool{ false, true }) |with_core| {
        const n = ns[r.uintLessThan(usize, ns.len)];
        fillRegs(r, regs, consts);
        @memcpy(want, regs);
        var prev: [64]V = undefined;
        for (0..n) |it| {
            if (it == n - 1) @memcpy(prev[0..D], want[0..D]);
            refStep(code, outs, want);
        }
        st.cases += 1;
        if (try E.regLoop(gpa, code, outs, is_const, if (with_core) core else null, regs, n)) {
            const nm = std.fmt.bufPrint(&name_buf, "reg#{d} n={d} core={}", .{ ci, n, with_core }) catch "reg";
            for (0..D) |k| for (0..8) |l| {
                _ = same(st, mode, regs[k][l], want[k][l], nm, k * 8 + l);
            };
            if (with_core) {
                const aux = nregs;
                for (0..D) |k| for (0..8) |l| {
                    _ = same(st, mode, regs[aux + k][l], prev[k][l], nm, (aux + k) * 8 + l);
                };
                // máscaras: todo unos donde ningún bit cambió en la última vuelta
                const ones: VU = @splat(std.math.maxInt(u64));
                const zeros: VU = @splat(0);
                var all: @Vector(8, bool) = @splat(true);
                var cor: @Vector(8, bool) = @splat(true);
                for (0..D) |k| {
                    const eq = @as(VU, @bitCast(want[k])) == @as(VU, @bitCast(prev[k]));
                    all = all & eq;
                    if (core[k]) cor = cor & eq;
                }
                const mall: V = @bitCast(@select(u64, all, ones, zeros));
                const mcor: V = @bitCast(@select(u64, cor, ones, zeros));
                for (0..8) |l| {
                    _ = same(st, .strict, regs[aux + D][l], mall[l], nm, (aux + D) * 8 + l);
                    _ = same(st, .strict, regs[aux + D + 1][l], mcor[l], nm, (aux + D + 1) * 8 + l);
                }
            }
        } else st.skipped += 1;
    }
}

// ------------------------------------------------------------------ programas PostScript aleatorios

/// Programa tipo 4 con un paso repetido (como oraculo): `pre` + R x (condición { cuerpo } if)
/// + sufijo. m = 2 entradas, n = 3 salidas. El cuerpo deja la pila como estaba.
pub fn randProgram(gpa: std.mem.Allocator, r: std.Random) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const w = struct {
        fn s(o: *std.ArrayList(u8), g: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
            var b: [128]u8 = undefined;
            try o.appendSlice(g, try std.fmt.bufPrint(&b, fmt, args));
        }
    }.s;
    const depth: usize = 3 + r.uintLessThan(usize, 3); // altura de la pila en el bucle
    try out.appendSlice(gpa, "{ ");
    for (2..depth) |_| try w(&out, gpa, "{d} ", .{r.uintLessThan(u32, 3)});
    // uno o dos pasos distintos que se alternan, y quizá una segunda fase
    var steps: [2][]u8 = undefined;
    const nsteps: usize = 1 + r.uintLessThan(usize, 2);
    for (0..nsteps) |si| steps[si] = try randStep(gpa, r, depth);
    defer for (steps[0..nsteps]) |s| gpa.free(s);
    const R = 20 + r.uintLessThan(usize, 300);
    for (0..R) |i| try out.appendSlice(gpa, steps[i % nsteps]);
    if (r.boolean()) {
        const s2 = try randStep(gpa, r, depth);
        defer gpa.free(s2);
        const R2 = 10 + r.uintLessThan(usize, 200);
        for (0..R2) |_| try out.appendSlice(gpa, s2);
    }
    // sufijo: deja 3 valores
    var h = depth;
    while (h > 3) : (h -= 1) try out.appendSlice(gpa, if (r.boolean()) "add " else "exch pop ");
    try out.appendSlice(gpa, "abs 1 add sqrt }");
    return out.toOwnedSlice(gpa);
}

fn randStep(gpa: std.mem.Allocator, r: std.Random, depth: usize) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(gpa);
    var b: [96]u8 = undefined;
    // condición sobre una copia de un elemento de la pila
    const cmps = [_][]const u8{ "lt", "le", "gt", "ge", "eq", "ne" };
    try o.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d} index {d} {s} {{ ", .{ r.uintLessThan(usize, depth), r.uintLessThan(u32, 9), cmps[r.uintLessThan(usize, cmps.len)] }));
    try randBody(gpa, r, &o, depth, 0);
    try o.appendSlice(gpa, "} if\n");
    return o.toOwnedSlice(gpa);
}

/// Operaciones aleatorias que dejan la pila con la misma altura.
fn randBody(gpa: std.mem.Allocator, r: std.Random, o: *std.ArrayList(u8), depth: usize, nest: u32) !void {
    var b: [96]u8 = undefined;
    var h = depth;
    const n = 2 + r.uintLessThan(usize, 12);
    const un = [_][]const u8{ "abs", "neg", "floor", "ceiling", "round", "truncate", "cvi", "sqrt" };
    const bin = [_][]const u8{ "add", "sub", "mul", "div", "add", "mul", "sub" };
    for (0..n) |_| {
        const t = r.uintLessThan(u32, 100);
        if (t < 20) {
            try o.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d} index ", .{r.uintLessThan(usize, h)}));
            h += 1;
        } else if (t < 30) {
            const vals = [_][]const u8{ "0.5", "2", "-1", "3", "0.25", "0", "1.5", "-2.5" };
            try o.appendSlice(gpa, vals[r.uintLessThan(usize, vals.len)]);
            try o.appendSlice(gpa, " ");
            h += 1;
        } else if (t < 45) {
            try o.appendSlice(gpa, un[r.uintLessThan(usize, un.len)]);
            try o.appendSlice(gpa, " ");
        } else if (t < 75 and h > 1) {
            try o.appendSlice(gpa, bin[r.uintLessThan(usize, bin.len)]);
            try o.appendSlice(gpa, " ");
            h -= 1;
        } else if (t < 85 and h > 1) {
            try o.appendSlice(gpa, "exch ");
        } else if (t < 92 and h > 2) {
            try o.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d} {d} roll ", .{ h, @as(i32, @intCast(r.uintLessThan(u32, 5))) - 2 }));
        } else if (nest < 1 and h >= 2) {
            // condicional anidado: se convierte en selecciones
            try o.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d} index {d} lt {{ ", .{ r.uintLessThan(usize, h), r.uintLessThan(u32, 5) }));
            try randBody(gpa, r, o, h, nest + 1);
            try o.appendSlice(gpa, "} { ");
            try randBody(gpa, r, o, h, nest + 1);
            try o.appendSlice(gpa, "} ifelse ");
        }
    }
    while (h > depth) : (h -= 1) try o.appendSlice(gpa, if (r.boolean()) "add " else "exch pop ");
    while (h < depth) : (h += 1) try o.appendSlice(gpa, "dup ");
}
