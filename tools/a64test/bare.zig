//! Arnés del JIT AArch64 sin sistema operativo, para qemu-system-aarch64 -M virt (run.sh).
//!
//! Arranque propio (EL1): pila, FP/SIMD (CPACR_EL1.FPEN), vectores de excepción, MMU con
//! mapa identidad (bloques de 1 GB: dispositivos por debajo de 0x40000000, RAM normal con
//! caché por encima). Con la MMU apagada los accesos de datos serían de tipo dispositivo y
//! los desalineados fallarían; con ella encendida, la escritura de código necesita lo mismo
//! que en Linux: dc cvau + dsb + ic ivau + dsb + isb (jit_a64.flushIcache). QEMU no modela
//! las cachés (detecta solo la escritura sobre código traducido), así que eso se ejecuta pero
//! no se pone a prueba aquí.
//!
//! Salida por la UART PL011 (0x09000000); fin con semihosting (SYS_EXIT, código 0 si todo
//! coincide). Se compila para aarch64-linux sin libc solo para que la biblioteca estándar
//! compile entera: no se hace ninguna llamada al sistema (la memoria la da este fichero).
//!
//! Pruebas: núcleos aleatorios y los de oraculo y firmamento (código nativo contra refRun),
//! y programas enteros (oraculo, firmamento y aleatorios) con psc con JIT, sin JIT
//! (ZPDF_NOJIT, el motor por lotes) y con el JIT fallando al pedir memoria (caída al
//! intérprete), comparados bit a bit.
const std = @import("std");
const zpdf = @import("zpdf");
const progs = @import("progs");
const common = @import("common.zig");
const jit = zpdf.jit;
const psc = zpdf.psc;
const Ins = common.Ins;
const V = common.V;

// ------------------------------------------------------------------ arranque

/// El punto de entrada es el `_start` en ensamblador de abajo (std.start no pone el suyo).
pub const _start = {};

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  adrp x0, __stack_top
        \\  add x0, x0, :lo12:__stack_top
        \\  mov sp, x0
        \\  mov x0, #(3 << 20)
        \\  msr cpacr_el1, x0
        \\  isb
        \\  adrp x0, a64_vectors
        \\  add x0, x0, :lo12:a64_vectors
        \\  msr vbar_el1, x0
        \\  isb
        \\  bl kmain
        \\1: wfe
        \\  b 1b
        \\
        \\.section .text.vectors, "ax"
        \\.balign 2048
        \\a64_vectors:
        \\.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
        \\.balign 128
        \\  mov x0, #\n
        \\  b a64_exc
        \\.endr
        \\
        \\.text
    );
}

export fn a64_exc(idx: u64) callconv(.c) noreturn {
    const esr = asm volatile ("mrs %[r], esr_el1"
        : [r] "=r" (-> u64),
    );
    const elr = asm volatile ("mrs %[r], elr_el1"
        : [r] "=r" (-> u64),
    );
    const far = asm volatile ("mrs %[r], far_el1"
        : [r] "=r" (-> u64),
    );
    print("\nEXCEPCIÓN {d}: ESR={x} (EC={x}) ELR={x} FAR={x}\n", .{ idx, esr, esr >> 26, elr, far });
    exit(3);
}

extern var __bss_start: u8;
extern var __bss_end: u8;
extern var __heap_start: u8;
const RAM_END: usize = 0x40000000 + (1 << 30); // run.sh: -m 1G

var l1: [512]u64 align(4096) = undefined;

/// Mapa identidad con bloques de 1 GB (gránulo de 4 KB, T0SZ = 25: empieza en nivel 1).
fn mmuOn() void {
    @memset(&l1, 0);
    const AF: u64 = 1 << 10;
    const XN: u64 = (1 << 54) | (1 << 53);
    l1[0] = 0 | AF | XN | (0 << 2) | 1; // dispositivos (UART), atributo 0
    for (1..4) |i| l1[i] = (@as(u64, i) << 30) | AF | (3 << 8) | (1 << 2) | 1; // normal, atributo 1
    const mair: u64 = 0x00 | (0xFF << 8);
    const tcr: u64 = 25 | (1 << 8) | (1 << 10) | (3 << 12) | (0 << 14) | (1 << 23) | (1 << 32);
    asm volatile (
        \\msr mair_el1, %[mair]
        \\msr tcr_el1, %[tcr]
        \\msr ttbr0_el1, %[ttbr]
        \\dsb ish
        \\tlbi vmalle1
        \\dsb ish
        \\isb
        \\mrs x9, sctlr_el1
        \\orr x9, x9, #1
        \\orr x9, x9, #4
        \\orr x9, x9, #(1 << 12)
        \\bic x9, x9, #2
        \\bic x9, x9, #(1 << 19)
        \\msr sctlr_el1, x9
        \\isb
        :
        : [mair] "r" (mair),
          [tcr] "r" (tcr),
          [ttbr] "r" (@intFromPtr(&l1)),
        : .{ .x9 = true, .memory = true });
}

// ------------------------------------------------------------------ salida

const UART: usize = 0x09000000;

fn putc(c: u8) void {
    const fr: *volatile u32 = @ptrFromInt(UART + 0x18);
    while (fr.* & (1 << 5) != 0) {}
    const dr: *volatile u32 = @ptrFromInt(UART);
    dr.* = c;
}

fn puts(s: []const u8) void {
    for (s) |c| {
        if (c == '\n') putc('\r');
        putc(c);
    }
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        break :blk buf[0..];
    };
    puts(s);
}

fn exit(code: u64) noreturn {
    // semihosting SYS_EXIT (0x18) con ADP_Stopped_ApplicationExit y el código
    var blk = [2]u64{ 0x20026, code };
    asm volatile ("hlt #0xf000"
        :
        : [op] "{w0}" (@as(u32, 0x18)),
          [p] "{x1}" (&blk),
        : .{ .memory = true });
    while (true) asm volatile ("wfe");
}

pub const panic = std.debug.FullPanic(panicFn);

fn panicFn(msg: []const u8, ra: ?usize) noreturn {
    print("\nPÁNICO: {s} (desde {x})\n", .{ msg, ra orelse 0 });
    exit(2);
}

// ------------------------------------------------------------------ memoria

const FBA = std.heap.FixedBufferAllocator;
var page_fba: FBA = undefined;
var gpa_fba: FBA = undefined;
const fba_vt: std.mem.Allocator.VTable = .{ .alloc = FBA.alloc, .resize = FBA.resize, .remap = FBA.remap, .free = FBA.free };

/// Lo que pide la biblioteca estándar (y psc, para su memoria de trabajo por hilo).
pub const os = struct {
    pub const heap = struct {
        pub const page_allocator: std.mem.Allocator = .{ .ptr = @ptrCast(&page_fba), .vtable = &fba_vt };
    };
};

var code_buf: [16 << 20]u8 align(4096) = undefined;
var code_used: usize = 0;
var code_live: usize = 0;
var code_count: usize = 0;
var jit_fail = false;

/// Memoria de código del JIT (jit_a64.finish): trozos de un búfer fijo; se vacía cuando no
/// queda ninguno vivo. Con `jit_fail`, no da memoria (prueba de la caída al intérprete).
pub const zpdf_jit_mem = struct {
    pub fn alloc(n: usize) ?[]u8 {
        if (jit_fail) return null;
        const len = std.mem.alignForward(usize, n, 64);
        if (code_used + len > code_buf.len) return null;
        const m = code_buf[code_used..][0..len];
        code_used += len;
        code_live += 1;
        code_count += 1;
        return m;
    }
    pub fn free(m: []u8) void {
        _ = m;
        code_live -= 1;
        if (code_live == 0) code_used = 0;
    }
};

// ------------------------------------------------------------------ ejecutor nativo

const Native = struct {
    pub fn once(gpa: std.mem.Allocator, code: []const Ins, regs: []V) !bool {
        var c = jit.compile(gpa, code) orelse return false;
        defer c.deinit();
        c.f(@ptrCast(regs.ptr), &jit.KTAB);
        return true;
    }
    pub fn loop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, nregs: u32, regs: []V, n: u64) !bool {
        var c = jit.compileLoop(gpa, code, outs, nregs) orelse return false;
        defer c.deinit();
        const f: jit.LoopFn = @ptrCast(c.f);
        f(@ptrCast(regs.ptr), &jit.KTAB, n);
        return true;
    }
    pub fn regLoop(gpa: std.mem.Allocator, code: []const Ins, outs: []const u32, is_const: []const bool, core: ?[]const bool, regs: []V, n: u64) !bool {
        var c = jit.compileRegLoop(gpa, code, outs, is_const, core) orelse return false;
        defer c.deinit();
        const f: jit.LoopFn = @ptrCast(c.f);
        f(@ptrCast(regs.ptr), &jit.KTAB, n);
        return true;
    }
};

fn report(name: []const u8, st: common.Stats) void {
    print("{s}: {d} casos, {d} valores, {d} fallos, {d} NaN con otra carga, {d} sin traducir\n", .{ name, st.cases, st.lanes, st.fails, st.nan_payload, st.skipped });
    if (st.first_fail_len > 0) print("  primer fallo: {s}\n", .{st.first_fail[0..st.first_fail_len]});
}

// ------------------------------------------------------------------ núcleos reales

fn realKernel(gpa: std.mem.Allocator, k: psc.Kernel, core: ?[]const bool, r: std.Random, st: *common.Stats) !void {
    const code = try gpa.alloc(Ins, k.code.len);
    for (k.code, code) |ci, *o| o.* = .{ .kind = switch (ci.kind) {
        .un => .un,
        .bin => .bin,
        .sel => .sel,
        else => .copy,
    }, .op = ci.op, .d = ci.d, .a = ci.a, .b = ci.b, .c = ci.c };
    var nregs = k.nregs;
    if (k.loop_aux) |ax| nregs = ax;
    const is_const = try gpa.alloc(bool, nregs);
    @memset(is_const, false);
    const consts = try gpa.alloc(common.KConst, k.consts.len);
    for (k.consts, consts) |kc, *o| {
        is_const[kc.reg] = true;
        o.* = .{ .reg = kc.reg, .v = kc.v };
    }
    for (code) |i| if (!jit.a64.supported(i)) return;
    const loop = core != null and k.outs.len == k.nin;
    for (0..100) |i| try common.testKernel(Native, gpa, r, .strict, code, k.outs, is_const, consts, if (loop) core else null, nregs, i, st);
}

fn realKernels(gpa: std.mem.Allocator, src: []const u8, r: std.Random, st: *common.Stats) !void {
    var prog = try zpdf.ps.parse(gpa, src);
    const c = try psc.compile(gpa, prog.code, 2, 3);
    try realKernel(gpa, c.prefix, null, r, st);
    for (c.phases) |*ph| {
        var cf: [64]bool = [_]bool{false} ** 64;
        for (ph.core) |kk| cf[kk] = true;
        try realKernel(gpa, ph.step, cf[0..ph.depth], r, st);
        if (ph.glue) |gk| try realKernel(gpa, gk, null, r, st);
    }
    try realKernel(gpa, c.suffix, null, r, st);
    psc.deinit(c, gpa);
    prog.deinit(gpa);
}

// ------------------------------------------------------------------ programas enteros

var env_nojit = "ZPDF_NOJIT=1".*;
var env_list: [1][*:0]u8 = undefined;

const Variant = enum { jit, nojit, jit_fails };

fn setVariant(v: Variant) void {
    jit_fail = v == .jit_fails;
    std.os.environ = if (v == .nojit) env_list[0..1] else env_list[0..0];
}

/// Evalúa el programa con las tres variantes y compara con la de sin JIT.
/// Devuelve cuántos trozos de código nativo usó la variante con JIT.
fn wholeProgram(gpa: std.mem.Allocator, src: []const u8, pts: []const f64, name: []const u8, st: *common.Stats) !usize {
    var prog = try zpdf.ps.parse(gpa, src);
    defer prog.deinit(gpa);
    const npts = pts.len / 2;
    var outs: [3][]f64 = undefined;
    var native_codes: usize = 0;
    for ([_]Variant{ .nojit, .jit, .jit_fails }, 0..) |v, vi| {
        setVariant(v);
        const before = code_count;
        const c = psc.compile(gpa, prog.code, 2, 3) catch |e| {
            setVariant(.jit);
            if (vi == 0) return 0; // psc no lo compila: no hay nada que comparar
            return e;
        };
        if (v == .jit) native_codes = code_count - before;
        outs[vi] = try gpa.alloc(f64, npts * 3);
        c.evalBatch(pts, outs[vi], npts);
        psc.deinit(c, gpa);
    }
    setVariant(.jit);
    var nb: [64]u8 = undefined;
    for (1..3) |vi| {
        st.cases += 1;
        const nm = std.fmt.bufPrint(&nb, "{s}/{s}", .{ name, if (vi == 1) "jit" else "jit_falla" }) catch name;
        for (outs[vi], outs[0], 0..) |g, w, i| _ = common.same(st, .strict, g, w, nm, i);
    }
    return native_codes;
}

fn gridPoints(gpa: std.mem.Allocator, x0: f64, x1: f64, y0: f64, y1: f64, n: usize, r: std.Random) ![]f64 {
    const pts = try gpa.alloc(f64, n * n * 2 + 64);
    for (0..n) |y| for (0..n) |x| {
        const i = (y * n + x) * 2;
        pts[i] = x0 + (x1 - x0) * (@as(f64, @floatFromInt(x)) + 0.5) / @as(f64, @floatFromInt(n));
        pts[i + 1] = y0 + (y1 - y0) * (@as(f64, @floatFromInt(y)) + 0.5) / @as(f64, @floatFromInt(n));
    };
    // y algunos fuera del dominio o raros
    var i: usize = n * n * 2;
    while (i < pts.len) : (i += 1) pts[i] = common.randVal(r);
    return pts;
}

// ------------------------------------------------------------------ principal

export fn kmain() callconv(.c) noreturn {
    @memset(@as([*]u8, @ptrCast(&__bss_start))[0 .. @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start)], 0);
    mmuOn();
    const heap0 = std.mem.alignForward(usize, @intFromPtr(&__heap_start), 4096);
    const page_len: usize = 128 << 20;
    page_fba = FBA.init(@as([*]u8, @ptrFromInt(heap0))[0..page_len]);
    gpa_fba = FBA.init(@as([*]u8, @ptrFromInt(heap0 + page_len))[0 .. RAM_END - heap0 - page_len]);
    env_list[0] = &env_nojit;
    setVariant(.jit);
    print("a64test: JIT AArch64 de zpdf (habilitado: {})\n", .{jit.enabled});
    run() catch |e| {
        print("error: {s}\n", .{@errorName(e)});
        exit(4);
    };
}

fn run() !noreturn {
    const gpa = gpa_fba.allocator();
    var prng = std.Random.DefaultPrng.init(0xa64_0bad);
    const r = prng.random();
    var total = common.Stats{};

    {
        var st = common.Stats{};
        for (0..10) |_| {
            try common.kernelTests(Native, gpa, r, .strict, 400, &st);
            gpa_fba.reset();
        }
        report("núcleos aleatorios", st);
        total.add(st);
    }
    for ([_][]const u8{ progs.oraculo, progs.firmamento }, [_][]const u8{ "oraculo", "firmamento" }) |src, nm| {
        if (src.len == 0) {
            print("{s}: no incluido (zig build a64bare -Da64progs=DIR)\n", .{nm});
            continue;
        }
        var st = common.Stats{};
        try realKernels(gpa, src, r, &st);
        gpa_fba.reset();
        var nb: [64]u8 = undefined;
        report(std.fmt.bufPrint(&nb, "{s}: núcleos", .{nm}) catch nm, st);
        total.add(st);
        var st2 = common.Stats{};
        const pts = if (std.mem.eql(u8, nm, "oraculo"))
            try gridPoints(gpa, -2.1, 0.7, -1.4, 1.4, 192, r)
        else
            try gridPoints(gpa, -0.8, 0.4, -0.6, 0.6, 128, r);
        const ncode = try wholeProgram(gpa, src, pts, nm, &st2);
        gpa_fba.reset();
        report(std.fmt.bufPrint(&nb, "{s}: programa entero ({d} trozos nativos)", .{ nm, ncode }) catch nm, st2);
        if (ncode == 0) {
            print("  ERROR: no se usó el JIT\n", .{});
            total.fails += 1;
        }
        total.add(st2);
    }
    {
        var st = common.Stats{};
        var used: usize = 0;
        var nprog: usize = 0;
        for (0..40) |pi| {
            const src = try common.randProgram(gpa, r);
            var pts: [2 * 1500]f64 = undefined;
            for (&pts) |*p| p.* = if (r.uintLessThan(u32, 50) == 0) common.randVal(r) else (r.float(f64) - 0.5) * 6;
            var nb: [32]u8 = undefined;
            const n = try wholeProgram(gpa, src, &pts, std.fmt.bufPrint(&nb, "aleatorio{d}", .{pi}) catch "aleatorio", &st);
            if (n > 0) used += 1;
            nprog += 1;
            gpa_fba.reset();
        }
        report("programas aleatorios", st);
        print("  {d} de {d} usaron código nativo\n", .{ used, nprog });
        total.add(st);
    }
    report("TOTAL", total);
    exit(if (total.fails == 0) 0 else 1);
}
