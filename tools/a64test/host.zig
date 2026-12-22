//! Pruebas del JIT AArch64 en cualquier máquina: el código generado se ejecuta en el emulador
//! de emu.zig y se compara con la referencia (Kernel.run de psc). Además:
//!  - escribe un listado en sintaxis de LLVM y los bytes generados (--asm x.s x.bin) para
//!    contrastar la codificación con el ensamblador de LLVM (run_host.sh);
//!  - con programas tipo 4 (.ps), prueba sus núcleos reales y cuenta instrucciones por paso.
//!
//! Uso: a64host [--n casos] [--seed s] [--asm x.s x.bin] [programa.ps ...]
const std = @import("std");
const zpdf = @import("zpdf");
const common = @import("common.zig");
const emu = @import("emu.zig");
const a64 = common.a64;
const Ins = common.Ins;
const V = common.V;

var listing: ?*std.ArrayList(u8) = null;
var listing_bin: ?*std.ArrayList(u8) = null;
var listing_gpa: std.mem.Allocator = undefined;
var nfun: usize = 0;
var dump = false;
const MAX_LISTED = 6000;

fn record(g: a64.Gen) void {
    const l = listing orelse return;
    const lb = listing_bin.?;
    if (nfun >= MAX_LISTED) return;
    var pre_buf: [16]u8 = undefined;
    const pre = std.fmt.bufPrint(&pre_buf, "{d}", .{nfun}) catch unreachable;
    nfun += 1;
    var line: [128]u8 = undefined;
    for (g.words, 0..) |w, pc| {
        const t = emu.dis(w, pc, pre, &line);
        l.writer(listing_gpa).print("L{s}_{d}:\n\t{s}\n", .{ pre, pc, t }) catch {};
        lb.appendSlice(listing_gpa, std.mem.asBytes(&w)) catch {};
    }
    l.writer(listing_gpa).print("L{s}_{d}:\n", .{ pre, g.words.len }) catch {};
}

var stack: [4096]u64 align(16) = undefined;

fn exec(g: a64.Gen, regs: []V, n: u64) !u64 {
    var c = emu.Cpu{};
    c.x[0] = @intFromPtr(regs.ptr);
    c.x[1] = @intFromPtr(&zpdf.jit.KTAB);
    c.x[2] = n;
    c.x[31] = @intFromPtr(&stack) + stack.len * 8;
    try emu.run(&c, g.words, 1 << 32);
    return c.executed;
}

/// Ejecutor para common.testKernel: genera y emula.
const Emu = struct {
    pub fn once(gpa: std.mem.Allocator, code: []const Ins, regs: []V) !bool {
        var g = a64.genCompile(gpa, code) catch |e| switch (e) {
            error.Unsupported => return false,
            else => return e,
        };
        defer g.deinit(gpa);
        record(g);
        _ = try exec(g, regs, 0);
        return true;
    }
    pub fn loop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, nregs: u32, regs: []V, n: u64) !bool {
        var g = a64.genLoop(gpa, code, outs, nregs) catch |e| switch (e) {
            error.Unsupported => return false,
            else => return e,
        };
        defer g.deinit(gpa);
        record(g);
        _ = try exec(g, regs, n);
        return true;
    }
    pub fn regLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, is_const: []const bool, core: ?[]const bool, regs: []V, n: u64) !bool {
        var g = a64.genRegLoop(gpa, code, outs, is_const, core) catch |e| switch (e) {
            error.Unsupported => return false,
            else => return e,
        };
        defer g.deinit(gpa);
        record(g);
        _ = try exec(g, regs, n);
        return true;
    }
};

fn report(name: []const u8, st: common.Stats) void {
    std.debug.print("{s}: {d} casos, {d} valores comparados, {d} fallos, {d} sin traducir\n", .{ name, st.cases, st.lanes, st.fails, st.skipped });
    if (st.first_fail_len > 0) std.debug.print("  primer fallo: {s}\n", .{st.first_fail[0..st.first_fail_len]});
}

/// Núcleos reales de un programa tipo 4: pruebas y recuento de instrucciones por paso.
fn realProgram(gpa: std.mem.Allocator, path: []const u8, r: std.Random, st: *common.Stats) !void {
    const src = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 30);
    defer gpa.free(src);
    var prog = try zpdf.ps.parse(gpa, src);
    defer prog.deinit(gpa);
    const c = try zpdf.psc.compile(gpa, prog.code, 2, 3);
    defer zpdf.psc.deinit(c, gpa);
    std.debug.print("== {s}: {d} fases\n", .{ path, c.phases.len });
    try realKernel(gpa, "prefijo", c.prefix, null, r, st);
    for (c.phases) |*ph| {
        var cf: [64]bool = [_]bool{false} ** 64;
        for (ph.core) |k| cf[k] = true;
        try realKernel(gpa, "paso", ph.step, cf[0..ph.depth], r, st);
        if (ph.glue) |gk| try realKernel(gpa, "unión", gk, null, r, st);
    }
    try realKernel(gpa, "sufijo", c.suffix, null, r, st);
}

fn realKernel(gpa: std.mem.Allocator, name: []const u8, k: zpdf.psc.Kernel, core: ?[]const bool, r: std.Random, st: *common.Stats) !void {
    const code = try gpa.alloc(Ins, k.code.len);
    defer gpa.free(code);
    for (k.code, code) |ci, *o| o.* = .{ .kind = switch (ci.kind) {
        .un => .un,
        .bin => .bin,
        .sel => .sel,
        else => .copy,
    }, .op = ci.op, .d = ci.d, .a = ci.a, .b = ci.b, .c = ci.c };
    // nregs sin los auxiliares que psc añadió para el bucle nativo de esta máquina
    var nregs = k.nregs;
    if (k.loop_aux) |ax| nregs = ax;
    const is_const = try gpa.alloc(bool, nregs);
    defer gpa.free(is_const);
    @memset(is_const, false);
    const consts = try gpa.alloc(common.KConst, k.consts.len);
    defer gpa.free(consts);
    for (k.consts, consts) |kc, *o| {
        is_const[kc.reg] = true;
        o.* = .{ .reg = kc.reg, .v = kc.v };
    }
    const sup = a64.genCompile(gpa, code);
    if (sup) |g0| {
        var g = g0;
        g.deinit(gpa);
    } else |_| {
        std.debug.print("  {s}: {d} instrucciones, no traducible (operaciones)\n", .{ name, code.len });
        return;
    }
    const is_loop = core != null and k.outs.len == k.nin;
    if (!is_loop) {
        var g = try a64.genCompile(gpa, code);
        defer g.deinit(gpa);
        std.debug.print("  {s}: {d} instrucciones del núcleo -> {d} de AArch64 (8 carriles)\n", .{ name, code.len, g.words.len });
    } else {
        const cf = core.?;
        for ([_]?[]const bool{ cf, null }) |cc| {
            if (a64.genRegLoop(gpa, code, k.outs, is_const, cc)) |g0| {
                var g = g0;
                defer g.deinit(gpa);
                // dinámico: (vueltas 65 - vueltas 1) / 64
                const regs = try gpa.alignedAlloc(V, .@"64", nregs + k.outs.len + 4);
                defer gpa.free(regs);
                common.fillRegs(r, regs, consts);
                const e1 = try exec(g, regs, 1);
                common.fillRegs(r, regs, consts);
                const e65 = try exec(g, regs, 65);
                std.debug.print("  {s} en registros (máscaras {}): {d} instrucciones del núcleo, {d} cuartos entrelazados x {d} pases; {d} instrucciones por paso (8 carriles), {d} fijas por llamada\n", .{ name, cc != null, code.len, g.quads, g.passes, (e65 - e1) / 64, e1 - (e65 - e1) / 64 });
                if (dump) {
                    var line: [128]u8 = undefined;
                    for (g.words, 0..) |w, pc| std.debug.print("    {d:>4}: {s}\n", .{ pc, emu.dis(w, pc, "", &line) });
                }
            } else |e| std.debug.print("  {s} en registros (máscaras {}): {s}\n", .{ name, cc != null, @errorName(e) });
        }
        if (a64.genLoop(gpa, code, k.outs, nregs)) |g0| {
            var g = g0;
            defer g.deinit(gpa);
            std.debug.print("  {s} en memoria: {d} instrucciones por paso\n", .{ name, g.loop_words });
        } else |_| {}
    }
    var kst = common.Stats{};
    for (0..40) |i| try common.testKernel(Emu, gpa, r, .nan_any, code, k.outs, is_const, consts, if (is_loop) core else null, nregs, i, &kst);
    report(name, kst);
    st.add(kst);
}

pub fn main() !void {
    var dbg = std.heap.DebugAllocator(.{}){};
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    var n_cases: usize = 3000;
    var seed: u64 = 0x5eed_a64;
    var asm_s: ?[]const u8 = null;
    var asm_b: ?[]const u8 = null;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--n")) {
            i += 1;
            n_cases = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed")) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 0);
        } else if (std.mem.eql(u8, args[i], "--asm")) {
            asm_s = args[i + 1];
            asm_b = args[i + 2];
            i += 2;
        } else if (std.mem.eql(u8, args[i], "--dump")) {
            dump = true;
        } else try files.append(gpa, args[i]);
    }
    var lst: std.ArrayList(u8) = .empty;
    defer lst.deinit(gpa);
    var lbin: std.ArrayList(u8) = .empty;
    defer lbin.deinit(gpa);
    if (asm_s != null) {
        listing = &lst;
        listing_bin = &lbin;
        listing_gpa = gpa;
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var total = common.Stats{};

    // operaciones sin traducción: se rechazan (el intérprete se queda con ellas)
    {
        const bad = [_]Ins{.{ .kind = .un, .op = .ln, .d = 1, .a = 0, .b = 0, .c = 0 }};
        if (a64.genCompile(gpa, &bad)) |g0| {
            var g = g0;
            g.deinit(gpa);
            std.debug.print("ERROR: ln traducido\n", .{});
            total.fails += 1;
        } else |_| {}
    }

    // todas las operaciones con registros lejanos (más de 64 KB: x9 = x0 + parte alta)
    {
        var code: std.ArrayList(Ins) = .empty;
        defer code.deinit(gpa);
        const far: u32 = 1100;
        const uns = [_]zpdf.ps.Op{ .abs, .neg, .floor, .ceiling, .cvi, .truncate, .round, .sqrt };
        const bins = [_]zpdf.ps.Op{ .add, .sub, .mul, .div, .lt, .le, .eq, .ne };
        for (uns, 0..) |op, j| try code.append(gpa, .{ .kind = .un, .op = op, .d = far + 3 + @as(u32, @intCast(j)), .a = if (j % 2 == 0) 0 else far, .b = 0, .c = 0 });
        for (bins, 0..) |op, j| try code.append(gpa, .{ .kind = .bin, .op = op, .d = far + 20 + @as(u32, @intCast(j)), .a = far + 3 + @as(u32, @intCast(j)), .b = if (j % 2 == 0) 1 else far + 1, .c = 0 });
        try code.append(gpa, .{ .kind = .sel, .op = .push, .d = far + 40, .a = far + 24, .b = 0, .c = far + 2 });
        try code.append(gpa, .{ .kind = .copy, .op = .push, .d = 2, .a = far + 40, .b = 0, .c = 0 });
        const isc = try gpa.alloc(bool, far + 50);
        defer gpa.free(isc);
        @memset(isc, false);
        var cst = common.Stats{};
        for (0..20) |ci| try common.testKernel(Emu, gpa, r, .nan_any, code.items, &.{ 2, 1, 0 }, isc, &.{}, &.{ true, false, true }, far + 50, ci, &cst);
        report("registros lejanos", cst);
        total.add(cst);
    }

    for (files.items) |f| try realProgram(gpa, f, r, &total);

    var st = common.Stats{};
    // Prueba del generador modular i16 (pow2 y no-pow2) y colas 0..17
    {
        const cases = [_]struct { d: i32, k: i16, pow2: bool, ss: u5, sr: u5 }{
            .{ .d = 4093, .k = 8, .pow2 = true, .ss = 3, .sr = 12 },
            .{ .d = 997, .k = 33, .pow2 = false, .ss = 0, .sr = 0 },
        };
        var fails: usize = 0;
        var checked: usize = 0;
        for (cases) |tc| {
            var g = try a64.genModQR(gpa, tc.pow2, tc.ss, tc.sr);
            defer g.deinit(gpa);
            record(g);
            var keys: [32]i16 align(16) = undefined;
            for (&keys, 0..) |*kv, ki| {
                const raw: i32 = @intCast((ki * 137 + 53) % @as(usize, @intCast(tc.d)));
                kv.* = @intCast(if (raw > @divFloor(tc.d, 2)) raw - tc.d else raw);
            }
            var consts: [16]i16 align(16) = undefined;
            for (0..8) |l| {
                consts[l] = @intCast(tc.d);
                consts[8 + l] = tc.k;
            }
            for ([_]u64{ 0, 1, 2, 7, 8, 9, 15, 16, 17, 25 }) |nr| {
                var xy: [128]i16 align(16) = undefined;
                var rx: [64]i64 = undefined;
                var ry: [64]i64 = undefined;
                for (0..64) |p| {
                    const x0: i32 = @intCast((p * 97 + 13) % @as(usize, @intCast(tc.d)));
                    const y0: i32 = @intCast((p * 193 + 7) % @as(usize, @intCast(tc.d)));
                    xy[p] = @intCast(if (x0 > @divFloor(tc.d, 2)) x0 - tc.d else x0);
                    xy[64 + p] = @intCast(if (y0 > @divFloor(tc.d, 2)) y0 - tc.d else y0);
                    rx[p] = x0;
                    ry[p] = y0;
                }
                var cpu = emu.Cpu{};
                cpu.x[0] = @intFromPtr(&xy);
                cpu.x[1] = @intFromPtr(&keys);
                cpu.x[2] = nr;
                cpu.x[3] = @intFromPtr(&consts);
                cpu.x[31] = @intFromPtr(&stack) + stack.len * 8;
                try emu.run(&cpu, g.words, 1 << 24);
                for (0..nr) |rd| {
                    for (0..64) |p| {
                        const kv = @mod(@as(i64, keys[rd]), tc.d);
                        const ny = @mod(rx[p] + ry[p] * ry[p] + kv, tc.d);
                        rx[p] = ry[p];
                        ry[p] = ny;
                    }
                }
                for (0..64) |p| {
                    const gx = @mod(@as(i64, xy[p]), tc.d);
                    const gy = @mod(@as(i64, xy[64 + p]), tc.d);
                    checked += 2;
                    if (gx != rx[p] or gy != ry[p]) {
                        fails += 1;
                        if (fails == 1) std.debug.print("modQR fallo d={d} nr={d} p={d}: got ({d},{d}) want ({d},{d})\n", .{ tc.d, nr, p, gx, gy, rx[p], ry[p] });
                    }
                }
            }
        }
        std.debug.print("modQR i16: {d} valores comparados, {d} fallos\n", .{ checked, fails });
        if (fails > 0) return error.Fail;
    }
    // Rondas modulares de Montgomery con a·y^2 + c·y + k, a en {0, 1} (jit.compileModMont)
    {
        var fails: usize = 0;
        var checked: usize = 0;
        var g = try a64.genModMont(gpa);
        defer g.deinit(gpa);
        record(g);
        for ([_]i32{ 3, 5, 997, 3001, 4021, 4093, 5003 }) |d| {
            const cen = struct {
                fn f(v: i64, dd: i32) i16 {
                    const m = @mod(v, dd);
                    return @intCast(if (m > @divFloor(dd, 2)) m - dd else m);
                }
            }.f;
            const NR = 64;
            var keys: [4 * NR]i16 align(16) = undefined;
            var co: [NR][3]i64 = undefined;
            for (0..NR) |q| {
                co[q] = .{ r.uintLessThan(u8, 2), r.intRangeLessThan(i32, 0, d), r.intRangeLessThan(i32, 0, d) };
                if (q % 3 == 0) co[q][1] = 0;
                keys[4 * q ..][0..4].* = .{ cen(co[q][2] * 65536, d), if (co[q][0] == 1) -1 else 0, cen(co[q][1] * 65536, d), 0 };
            }
            var qinv: i16 = 1;
            const d16: i16 = @intCast(d);
            for (0..5) |_| qinv *%= 2 -% d16 *% qinv;
            var consts: [24]i16 align(16) = undefined;
            @memset(consts[0..8], d16);
            @memset(consts[8..16], qinv);
            @memset(consts[16..24], @intCast(@min(32767, @divFloor(65536 + d, 2 * d))));
            for ([_]u64{ 4, 8, 12, 64 }) |nr| {
                var xy: [128]i16 align(16) = undefined;
                var want: [2][64]i64 = undefined;
                for (0..64) |q| for (0..2) |h| {
                    want[h][q] = r.intRangeLessThan(i32, 0, d);
                    xy[h * 64 + q] = cen(want[h][q] * 65536, d);
                };
                var cpu = emu.Cpu{};
                cpu.x[0] = @intFromPtr(&xy);
                cpu.x[1] = @intFromPtr(&keys);
                cpu.x[2] = nr;
                cpu.x[3] = @intFromPtr(&consts);
                cpu.x[31] = @intFromPtr(&stack) + stack.len * 8;
                try emu.run(&cpu, g.words, 1 << 24);
                for (co[0..nr]) |k| for (0..64) |q| {
                    const y = want[1][q];
                    const ny = @mod(want[0][q] + k[0] * y * y + k[1] * y + k[2], d);
                    want[0][q] = y;
                    want[1][q] = ny;
                };
                for (0..64) |q| for (0..2) |h| {
                    checked += 1;
                    if (@mod(@as(i64, xy[h * 64 + q]), d) != @mod(want[h][q] * 65536, d)) fails += 1;
                };
            }
        }
        std.debug.print("modMont i16: {d} valores comparados, {d} fallos\n", .{ checked, fails });
        if (fails > 0) return error.Fail;
    }
    // Prueba de sin/cos en bucle (estilo firmamento: paso + trampa trigonométrica)
    {
        const trig_code = [_]Ins{
            .{ .kind = .bin, .op = .mul, .d = 7, .a = 2, .b = 2, .c = 0 },
            .{ .kind = .bin, .op = .mul, .d = 8, .a = 3, .b = 3, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 9, .a = 7, .b = 8, .c = 0 },
            .{ .kind = .bin, .op = .lt, .d = 9, .a = 9, .b = 5, .c = 0 },
            .{ .kind = .bin, .op = .mul, .d = 10, .a = 2, .b = 6, .c = 0 },
            .{ .kind = .un, .op = .sin, .d = 10, .a = 10, .b = 0, .c = 0 },
            .{ .kind = .un, .op = .cos, .d = 11, .a = 10, .b = 0, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 10, .a = 10, .b = 11, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 7, .a = 7, .b = 0, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 8, .a = 8, .b = 1, .c = 0 },
            .{ .kind = .sel, .op = .push, .d = 2, .a = 9, .b = 7, .c = 2 },
            .{ .kind = .sel, .op = .push, .d = 3, .a = 9, .b = 8, .c = 3 },
            .{ .kind = .bin, .op = .add, .d = 4, .a = 4, .b = 10, .c = 0 },
        };
        var isc = [_]bool{false} ** 12;
        isc[5] = true;
        isc[6] = true;
        var cst = common.Stats{};
        const edges = [_]f64{ 0, -0.0, 1, -1, 45.0, -45.0, 90.0, -90.0, 135.25, 180.0, -270.0, 360.0, 16000.37, std.math.nan(f64) };
        const nregs_t: u32 = 12;
        const regs = try gpa.alignedAlloc(common.V, .@"64", nregs_t + 14);
        defer gpa.free(regs);
        const want = try gpa.alignedAlloc(common.V, .@"64", nregs_t + 14);
        defer gpa.free(want);
        const outs_t = [_]u32{ 0, 1, 2, 3, 4 };
        const core_t = [_]bool{ true, true, true, true, false };
        for (0..10) |ci| {
            for (0..5) |ri| {
                for (0..8) |l| regs[ri][l] = if (r.boolean()) edges[r.uintLessThan(usize, edges.len)] else (r.float(f64) - 0.5) * 4000.0;
            }
            regs[5] = @splat(4.0);
            regs[6] = @splat(16000.0);
            @memcpy(want[0..nregs_t], regs[0..nregs_t]);
            common.refRun(&trig_code, want);
            cst.cases += 1;
            if (try Emu.once(gpa, &trig_code, regs)) {
                for (0..nregs_t) |k| for (0..8) |l| {
                    _ = common.same(&cst, .nan_any, regs[k][l], want[k][l], "trig once", k * 8 + l);
                };
            } else cst.skipped += 1;
            const nstep: u64 = if (ci % 2 == 0) 3 else 16;
            for (0..5) |ri| {
                for (0..8) |l| regs[ri][l] = if (r.boolean()) edges[r.uintLessThan(usize, edges.len)] else (r.float(f64) - 0.5) * 8.0;
            }
            regs[5] = @splat(4.0);
            regs[6] = @splat(16000.0);
            @memcpy(want[0..nregs_t], regs[0..nregs_t]);
            for (0..nstep) |_| common.refStep(&trig_code, &outs_t, want);
            cst.cases += 1;
            if (try Emu.loop(gpa, &trig_code, &outs_t, nregs_t, regs, nstep)) {
                for (0..outs_t.len) |k| for (0..8) |l| {
                    _ = common.same(&cst, .nan_any, regs[k][l], want[k][l], "trig loop", k * 8 + l);
                };
            } else cst.skipped += 1;
            for (0..5) |ri| {
                for (0..8) |l| regs[ri][l] = if (r.boolean()) edges[r.uintLessThan(usize, edges.len)] else (r.float(f64) - 0.5) * 8.0;
            }
            regs[5] = @splat(4.0);
            regs[6] = @splat(16000.0);
            @memcpy(want[0..nregs_t], regs[0..nregs_t]);
            for (0..nstep) |_| common.refStep(&trig_code, &outs_t, want);
            cst.cases += 1;
            if (try Emu.regLoop(gpa, &trig_code, &outs_t, isc[0..], &core_t, regs, nstep)) {
                for (0..outs_t.len) |k| for (0..8) |l| {
                    _ = common.same(&cst, .nan_any, regs[k][l], want[k][l], "trig reg", k * 8 + l);
                };
            } else cst.skipped += 1;
        }
        report("sin/cos bucle", cst);
        total.add(cst);
    }
    // Prueba de genBatchStep (estrategia de lotes con paso entre registros y sin pisar entradas)
    {
        const bcode = [_]Ins{
            .{ .kind = .bin, .op = .mul, .d = 10, .a = 2, .b = 2, .c = 0 },
            .{ .kind = .bin, .op = .mul, .d = 11, .a = 3, .b = 3, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 12, .a = 10, .b = 11, .c = 0 },
            .{ .kind = .bin, .op = .lt, .d = 12, .a = 12, .b = 5, .c = 0 },
            .{ .kind = .bin, .op = .mul, .d = 13, .a = 2, .b = 6, .c = 0 },
            .{ .kind = .un, .op = .sin, .d = 13, .a = 13, .b = 0, .c = 0 },
            .{ .kind = .un, .op = .cos, .d = 14, .a = 13, .b = 0, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 13, .a = 13, .b = 14, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 10, .a = 10, .b = 0, .c = 0 },
            .{ .kind = .bin, .op = .add, .d = 11, .a = 11, .b = 1, .c = 0 },
            .{ .kind = .sel, .op = .push, .d = 7, .a = 12, .b = 10, .c = 2 },
            .{ .kind = .sel, .op = .push, .d = 8, .a = 12, .b = 11, .c = 3 },
            .{ .kind = .bin, .op = .add, .d = 9, .a = 4, .b = 13, .c = 0 },
        };
        const bins = [_]u32{ 0, 1, 2, 3, 4 };
        const bouts = [_]u32{ 0, 1, 7, 8, 9 };
        var bisc = [_]bool{false} ** 15;
        bisc[5] = true;
        bisc[6] = true;
        const NCS: usize = 33;
        var g = try a64.genBatchStep(gpa, &bcode, &bins, &bouts, &bisc, NCS * 64);
        defer g.deinit(gpa);
        record(g);
        const R = try gpa.alignedAlloc(common.V, .@"64", 15 * NCS);
        defer gpa.free(R);
        const ref = try gpa.alignedAlloc(common.V, .@"64", 15);
        defer gpa.free(ref);
        const edges = [_]f64{ 0, -0.0, 1, -1, 45.0, -45.0, 90.0, -90.0, 135.25, 180.0, -270.0, 360.0, 16000.37, std.math.nan(f64) };
        var bst = common.Stats{};
        for ([_]u64{ 0, 1, 2, 5 }) |nch| {
            @memset(R, @splat(0));
            for (0..NCS) |q| {
                R[5 * NCS + q] = @splat(4.0);
                R[6 * NCS + q] = @splat(16000.0);
            }
            for (0..nch) |q| {
                for (bins) |ir| {
                    for (0..8) |l| R[ir * NCS + q][l] = if (r.boolean()) edges[r.uintLessThan(usize, edges.len)] else (r.float(f64) - 0.5) * 4000.0;
                }
            }
            const saved = try gpa.dupe(common.V, R);
            defer gpa.free(saved);
            var cpu = emu.Cpu{};
            cpu.x[0] = @intFromPtr(R.ptr);
            cpu.x[1] = @intFromPtr(&zpdf.jit.KTAB);
            cpu.x[2] = nch;
            cpu.x[31] = @intFromPtr(&stack) + stack.len * 8;
            try emu.run(&cpu, g.words, 1 << 24);
            bst.cases += 1;
            for (0..nch) |q| {
                for (0..15) |ri| ref[ri] = saved[ri * NCS + q];
                common.refRun(&bcode, ref);
                for (bouts) |oreg| for (0..8) |l| {
                    _ = common.same(&bst, .nan_any, R[oreg * NCS + q][l], ref[oreg][l], "batch out", oreg * 8 + l);
                };
                for (bins) |ireg| for (0..8) |l| {
                    _ = common.same(&bst, .nan_any, R[ireg * NCS + q][l], saved[ireg * NCS + q][l], "batch in", ireg * 8 + l);
                };
            }
        }
        report("batchStep lotes", bst);
        total.add(bst);
    }
    // Prueba exacta del paso bucle 1 de firmamento (20 ops, 2x sin, 5 vars, alterno)
    {
        // vars: 0=cx, 1=cy, 2=n, 3=zx, 4=zy
        // consts: 5=4.0, 6=2.0, 7=1.0, 8=16000.0, 9=0.85, 10=100.0
        // outs: 0, 1, 11(nn2), 12(fzx), 13(nzy)
        const fcode = [_]Ins{
            .{ .kind = .bin, .op = .mul, .d = 14, .a = 3, .b = 3, .c = 0 }, // zx2
            .{ .kind = .bin, .op = .mul, .d = 15, .a = 4, .b = 4, .c = 0 }, // zy2
            .{ .kind = .bin, .op = .add, .d = 16, .a = 14, .b = 15, .c = 0 }, // mag
            .{ .kind = .bin, .op = .lt, .d = 16, .a = 16, .b = 5, .c = 0 }, // c1
            .{ .kind = .bin, .op = .mul, .d = 17, .a = 3, .b = 4, .c = 0 }, // zx*zy
            .{ .kind = .bin, .op = .mul, .d = 17, .a = 6, .b = 17, .c = 0 }, // 2*zx*zy
            .{ .kind = .bin, .op = .sub, .d = 14, .a = 14, .b = 15, .c = 0 }, // zx2-zy2
            .{ .kind = .bin, .op = .add, .d = 14, .a = 14, .b = 0, .c = 0 }, // nx
            .{ .kind = .bin, .op = .add, .d = 17, .a = 17, .b = 1, .c = 0 }, // ny
            .{ .kind = .bin, .op = .add, .d = 15, .a = 2, .b = 7, .c = 0 }, // nn
            .{ .kind = .sel, .op = .push, .d = 12, .a = 16, .b = 14, .c = 3 }, // nzx
            .{ .kind = .sel, .op = .push, .d = 13, .a = 16, .b = 17, .c = 4 }, // nzy
            .{ .kind = .sel, .op = .push, .d = 11, .a = 16, .b = 15, .c = 2 }, // nn2
            .{ .kind = .bin, .op = .mul, .d = 14, .a = 12, .b = 8, .c = 0 }, // nzx*16000
            .{ .kind = .un, .op = .sin, .d = 14, .a = 14, .b = 0, .c = 0 }, // sin(nzx*16000)
            .{ .kind = .bin, .op = .mul, .d = 15, .a = 13, .b = 8, .c = 0 }, // nzy*16000
            .{ .kind = .un, .op = .sin, .d = 15, .a = 15, .b = 0, .c = 0 }, // sin(nzy*16000)
            .{ .kind = .bin, .op = .mul, .d = 14, .a = 14, .b = 15, .c = 0 }, // sx*sy
            .{ .kind = .bin, .op = .lt, .d = 14, .a = 9, .b = 14, .c = 0 }, // 0.85 < sx*sy
            .{ .kind = .sel, .op = .push, .d = 12, .a = 14, .b = 10, .c = 12 }, // fzx
        };
        const fins = [_]u32{ 0, 1, 2, 3, 4 };
        const fouts = [_]u32{ 0, 1, 11, 12, 13 };
        var fisc = [_]bool{false} ** 18;
        for (5..11) |k| fisc[k] = true;
        const NCS: usize = 33;
        var g = try a64.genBatchStep(gpa, &fcode, &fins, &fouts, &fisc, NCS * 64);
        defer g.deinit(gpa);
        record(g);
        std.debug.print("firmamento batchStep: {d} instrucciones, passes={d}, quads={d}\n", .{ g.words.len, g.passes, g.quads });
        const R = try gpa.alignedAlloc(common.V, .@"64", 18 * NCS);
        defer gpa.free(R);
        const ref = try gpa.alignedAlloc(common.V, .@"64", 18);
        defer gpa.free(ref);
        var fst = common.Stats{};
        const nch: u64 = 8;
        @memset(R, @splat(0));
        const consts = [_]f64{ 4.0, 2.0, 1.0, 16000.0, 0.85, 100.0 };
        for (0..NCS) |q| {
            for (consts, 0..) |cv, k| R[(5 + k) * NCS + q] = @splat(cv);
        }
        for (0..nch) |q| {
            for (0..8) |l| {
                R[0 * NCS + q][l] = -0.8 + 1.2 * r.float(f64);
                R[1 * NCS + q][l] = -0.6 + 1.2 * r.float(f64);
                R[2 * NCS + q][l] = @floatFromInt(r.uintLessThan(u32, 400));
                R[3 * NCS + q][l] = (r.float(f64) - 0.5) * 4.2;
                R[4 * NCS + q][l] = (r.float(f64) - 0.5) * 4.2;
            }
        }
        const saved = try gpa.dupe(common.V, R);
        defer gpa.free(saved);
        var cpu = emu.Cpu{};
        cpu.x[0] = @intFromPtr(R.ptr);
        cpu.x[1] = @intFromPtr(&zpdf.jit.KTAB);
        cpu.x[2] = nch;
        cpu.x[31] = @intFromPtr(&stack) + stack.len * 8;
        try emu.run(&cpu, g.words, 1 << 24);
        fst.cases += 1;
        for (0..nch) |q| {
            for (0..18) |ri| ref[ri] = saved[ri * NCS + q];
            common.refRun(&fcode, ref);
            for (fouts) |oreg| for (0..8) |l| {
                _ = common.same(&fst, .nan_any, R[oreg * NCS + q][l], ref[oreg][l], "firm out", q * 100 + oreg * 8 + l);
            };
            for (fins) |ireg| for (0..8) |l| {
                _ = common.same(&fst, .nan_any, R[ireg * NCS + q][l], saved[ireg * NCS + q][l], "firm in", q * 100 + ireg * 8 + l);
            };
        }
        report("firmamento batchStep", fst);
        total.add(fst);
    }
    try common.kernelTests(Emu, gpa, r, .nan_any, n_cases, &st);
    report("núcleos aleatorios", st);
    total.add(st);

    if (asm_s) |p| {
        try std.fs.cwd().writeFile(.{ .sub_path = p, .data = lst.items });
        try std.fs.cwd().writeFile(.{ .sub_path = asm_b.?, .data = lbin.items });
        std.debug.print("listado: {d} funciones, {d} instrucciones en {s}\n", .{ nfun, lbin.items.len / 4, p });
    }
    report("TOTAL", total);
    if (total.fails > 0) std.process.exit(1);
}
