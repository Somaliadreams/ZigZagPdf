//! Inflate en dos etapas para flujos Deflate enormes que se consumen en orden.
//!
//! Los códigos de Huffman se descodifican por trozos en paralelo, sin saber nada de la salida
//! anterior: cada tarea busca el primer inicio de bloque de su trozo (pinflate.findStart) y deja
//! los símbolos (literales y copias) hasta el primer bloque del trozo siguiente. Un solo hilo los
//! aplica en orden, ya con la ventana de verdad delante y directamente en los búferes del
//! consumidor: copiar cuesta una cuarta parte que descodificar, así que no frena a los demás. No
//! hay marcadores que resolver ni salidas intermedias de 16 bits.
//!
//! Un trozo vale si empieza justo donde acabó el anterior. Si no (inicio falso, bloques que
//! findStart no busca), ese hilo descodifica él mismo desde donde de verdad sigue el flujo: el
//! resultado es siempre el del inflate en serie.
const std = @import("std");
const inflate = @import("inflate.zig");
const pinflate = @import("pinflate.zig");
const parallel = @import("parallel.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;

const WIN = 32768;
/// Trozo comprimido por tarea.
const CHUNK: usize = 256 << 10;
/// Símbolos como mucho por trozo antes de parar (el resto, al aplicarlos): un flujo puede tener
/// bloques de cualquier tamaño.
const MAX_SEQS: usize = 2 << 20;
const MAX_LITS: usize = 4 << 20;
/// Primer tamaño de las listas de un trozo.
const MIN_SEQS: usize = 160 << 10;
const MIN_LITS: usize = 256 << 10;
const MIN_BYTES = MIN_LITS + MIN_SEQS * @sizeOf(u32);
/// Memoria de las listas de todos los trozos en vuelo. Quien no puede crecer más se para, y el
/// resto de su trozo se descodifica al aplicarlo.
const BUDGET: usize = 40 << 20;

/// Trozos que descodifica cada tarea a la vez (inflate.decodeSyms2). En AArch64, según
/// el núcleo, dos cuestan hasta un 30 % menos que uno tras otro (Neoverse-V3, M1) o un 7 % más
/// (Neoverse-N2); en x86-64, con la mitad de registros, no se gana nada.
const LANES = if (@import("builtin").cpu.arch == .aarch64) 2 else 1;

fn Group(comptime lanes: usize) type {
    return struct {
        const Self = @This();
        task: parallel.Async = .{ .func = runGroup },
        c: [lanes]Chunk = undefined,
        n: usize = 0,

        fn runGroup(a: *parallel.Async) void {
            const g: *Self = @alignCast(@fieldParentPtr("task", a));
            for (g.c[0..g.n]) |*c| c.begin();
            if (lanes == 2 and g.n == 2 and g.c[0].start != null and g.c[1].start != null) {
                decode2(&g.c[0], &g.c[1]);
            } else for (g.c[0..g.n]) |*c| {
                if (c.start != null) c.decode();
            }
        }
    };
}

/// Los dos trozos a la vez hasta que uno acaba; el otro, solo.
fn decode2(a: *Chunk, b: *Chunk) void {
    const cs = [2]*Chunk{ a, b };
    for (cs) |c| {
        c.failed = false;
        c.sy.clear();
    }
    while (true) {
        const r = inflate.decodeSyms2(.{ &a.inf, &b.inf }, .{ &a.sy, &b.sy }, .{ a.limit, b.limit });
        const c = cs[r.k];
        c.failed = false;
        c.status = r.r catch blk: {
            c.failed = true;
            break :blk .limit;
        };
        if (!c.failed and c.status == .full and c.grow()) continue;
        return cs[1 - r.k].decodeMore();
    }
}

const Chunk = struct {
    data: []const u8 = &.{},
    gpa: Allocator = undefined,
    from: u64 = 0,
    limit: u64 = 0,
    start: ?u64 = null,
    inf: inflate.Inflater(u8) = undefined,
    sy: inflate.Syms = .{},
    status: inflate.SymStatus = .limit,
    failed: bool = false,
    oom: bool = false,
    /// lo que queda de BUDGET
    left: *std.atomic.Value(usize) = undefined,

    fn begin(c: *Chunk) void {
        c.start = if (c.from == 0) 0 else pinflate.findStart(c.gpa, c.data, c.from, c.limit);
        const st = c.start orelse return;
        c.inf = inflate.Inflater(u8).init(c.data);
        c.inf.seekBit(st);
    }

    /// Descodifica (o sigue) hasta el límite; crece mientras quepa.
    fn decode(c: *Chunk) void {
        c.sy.clear();
        c.decodeMore();
    }

    fn decodeMore(c: *Chunk) void {
        c.failed = false;
        while (true) {
            c.status = inflate.decodeSyms(&c.inf, &c.sy, c.limit) catch {
                c.failed = true;
                return;
            };
            if (c.status != .full) return;
            if (!c.grow()) return;
        }
    }

    /// Más sitio en la lista que se llenó. false: ya no crece más.
    fn grow(c: *Chunk) bool {
        const s = &c.sy;
        const more_l = s.nl + 4 * inflate.Syms.SLACK > s.lits.len;
        const more_s = s.ns + 4 * inflate.Syms.SLACK > s.seqs.len;
        if ((more_l and s.lits.len >= MAX_LITS) or (more_s and s.seqs.len >= MAX_SEQS)) return false;
        if (more_l) s.lits = c.resize(u8, s.lits, s.nl, @max(MIN_LITS, s.lits.len * 2)) orelse return c.noMem();
        if (more_s) s.seqs = c.resize(u32, s.seqs, s.ns, @max(MIN_SEQS, s.seqs.len * 2)) orelse return c.noMem();
        return true;
    }

    fn noMem(c: *Chunk) bool {
        // con algo de sitio se sigue por partes
        if (c.sy.lits.len == 0 or c.sy.seqs.len == 0) c.oom = true;
        return false;
    }

    fn resize(c: *Chunk, comptime T: type, old: []T, used: usize, n: usize) ?[]T {
        const more = (n - old.len) * @sizeOf(T);
        // (el primer tamaño no se pide: `nslots` ya cuenta con él)
        if (old.len > 0) {
            var l = c.left.load(.monotonic);
            while (true) {
                if (l < more) return null;
                l = c.left.cmpxchgWeak(l, l - more, .monotonic, .monotonic) orelse break;
            }
        }
        const b = c.gpa.alloc(T, n) catch {
            if (old.len > 0) _ = c.left.fetchAdd(more, .monotonic);
            return null;
        };
        @memcpy(b[0..used], old[0..used]);
        c.gpa.free(old);
        return b;
    }
};

/// Dónde escribe `run`: `buf[o..target]` (y hasta inflate.APPLY_SLACK bytes más), con los últimos
/// 32 KiB de la salida del flujo delante de `o`.
pub const Space = struct { buf: []u8, o: usize, target: usize };

/// Descomprime `data` (Deflate sin cabecera). `sink.space()` da dónde escribir y
/// `sink.wrote(n, z)` dice cuánto se escribió ahí y cuántos bytes comprimidos lleva leídos; cualquiera de los dos puede parar con un error.
/// Un flujo dañado o cortado acaba donde deja de tener sentido, sin error.
pub fn run(gpa: Allocator, data: []const u8, sink: anytype) !void {
    return runChunked(LANES, gpa, data, sink, CHUNK, true);
}

pub fn runChunked(comptime lanes: usize, gpa: Allocator, data: []const u8, sink: anytype, chunk: usize, release: bool) !void {
    const nchunks = @max(1, (data.len + chunk - 1) / chunk);
    const ngroups = (nchunks + lanes - 1) / lanes;
    // en vuelo: una tarea por hilo y alguna más esperando
    const nslots = @min(ngroups, parallel.threadCount() + 3, BUDGET / (MIN_BYTES * lanes));
    var left = std.atomic.Value(usize).init(BUDGET - nslots * lanes * MIN_BYTES);
    const slots = try gpa.alloc(Group(lanes), nslots);
    for (slots) |*g| {
        g.* = .{};
        for (&g.c) |*c| c.* = .{ .gpa = gpa, .data = data, .left = &left };
    }
    var next: usize = 0; // siguiente tarea que lanzar
    var cur: usize = 0; // trozo que toca aplicar
    defer {
        for (cur / lanes..next) |k| slots[k % nslots].task.wait();
        for (slots) |*g| for (&g.c) |*c| {
            gpa.free(c.sy.lits);
            gpa.free(c.sy.seqs);
        };
        gpa.free(slots);
    }
    const cbits = @as(u64, chunk) * 8;
    var pos: u64 = 0; // bit en el que sigue el flujo
    var total: usize = 0;
    var released: usize = 0;
    while (cur < nchunks) {
        while (next < ngroups and next < cur / lanes + nslots) : (next += 1) {
            const g = &slots[next % nslots];
            g.n = @min(lanes, nchunks - next * lanes);
            for (g.c[0..g.n], next * lanes..) |*c, k| {
                c.from = k * cbits;
                c.limit = if (k + 1 == nchunks) std.math.maxInt(u64) else (k + 1) * cbits;
                c.oom = false;
            }
            g.task.start();
        }
        const g = &slots[(cur / lanes) % nslots];
        if (cur % lanes == 0) g.task.wait();
        const c = &g.c[cur % lanes];
        cur += 1;
        // (el flujo ya pasó de este trozo entero)
        if (pos >= c.limit) continue;
        if (c.start == null or c.start.? != pos) {
            // no empieza donde sigue el flujo: desde ahí, en serie
            c.inf = inflate.Inflater(u8).init(data);
            c.inf.seekBit(pos);
            c.decode();
        }
        while (true) {
            if (c.oom) return error.OutOfMemory;
            var at = inflate.SymPos{};
            while (at.s < c.sy.ns or at.l < c.sy.nl) {
                const sp = try sink.space();
                const e = inflate.applySyms(sp.buf, sp.o, sp.target, &c.sy, &at, if (total < WIN) total else null) catch return;
                total += e - sp.o;
                try sink.wrote(e - sp.o, @intCast(c.inf.bitPos() >> 3));
            }
            if (c.failed or c.status != .full) break;
            c.decode();
        }
        if (c.failed or c.status == .done) return;
        pos = c.inf.bitPos();
        if (release) {
            const upto = @min(data.len, @as(usize, @intCast(pos >> 3)));
            if (upto > released + (1 << 20)) {
                platform.releasePages(data[released..upto]);
                released = upto;
            }
        }
    }
}

test "symflate igual al secuencial" {
    const gpa = std.testing.allocator;
    const z = @embedFile("testdata/chunks.z");
    const want = @embedFile("testdata/chunks.bin");
    const Sink = struct {
        got: []u8,
        n: usize = 0,
        step: usize,
        pub fn space(s: *@This()) !Space {
            return .{ .buf = s.got, .o = s.n, .target = @min(s.n + s.step, s.got.len - inflate.APPLY_SLACK) };
        }
        pub fn wrote(s: *@This(), n: usize, _: usize) !void {
            s.n += n;
        }
    };
    inline for (.{ 1, 2 }) |lanes| for ([_]usize{ 1000, 3000, 16384, 1 << 20 }) |chunk| {
        for ([_]usize{ 1, 700, 1 << 20 }) |step| {
            const got = try gpa.alloc(u8, want.len + 2 * inflate.APPLY_SLACK);
            defer gpa.free(got);
            var sink = Sink{ .got = got, .step = step };
            try runChunked(lanes, gpa, z[inflate.skipZlibHeader(z)..], &sink, chunk, false);
            try std.testing.expectEqualSlices(u8, want, got[0..sink.n]);
        }
    };
}
