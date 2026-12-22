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

const Chunk = struct {
    task: parallel.Async = .{ .func = runChunk },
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

    fn runChunk(a: *parallel.Async) void {
        const c: *Chunk = @alignCast(@fieldParentPtr("task", a));
        c.start = if (c.from == 0) 0 else pinflate.findStart(c.gpa, c.data, c.from, c.limit);
        const st = c.start orelse return;
        c.inf = inflate.Inflater(u8).init(c.data);
        c.inf.seekBit(st);
        c.decode();
    }

    /// Descodifica (o sigue) hasta el límite; crece mientras quepa.
    fn decode(c: *Chunk) void {
        c.failed = false;
        c.sy.clear();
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
        if (more_l) s.lits = resize(u8, c.gpa, s.lits, s.nl, @max(256 << 10, s.lits.len * 2)) orelse return c.noMem();
        if (more_s) s.seqs = resize(u32, c.gpa, s.seqs, s.ns, @max(160 << 10, s.seqs.len * 2)) orelse return c.noMem();
        return true;
    }

    fn noMem(c: *Chunk) bool {
        // con algo de sitio se sigue por partes
        if (c.sy.lits.len == 0 or c.sy.seqs.len == 0) c.oom = true;
        return false;
    }

    fn resize(comptime T: type, gpa: Allocator, old: []T, used: usize, n: usize) ?[]T {
        const b = gpa.alloc(T, n) catch return null;
        @memcpy(b[0..used], old[0..used]);
        gpa.free(old);
        return b;
    }
};

/// Dónde escribe `run`: `buf[o..target]` (y hasta inflate.APPLY_SLACK bytes más), con los últimos
/// 32 KiB de la salida del flujo delante de `o`.
pub const Space = struct { buf: []u8, o: usize, target: usize };

/// Descomprime `data` (Deflate sin cabecera). `sink.space()` da dónde escribir y
/// `sink.wrote(n)` dice cuánto se escribió ahí; cualquiera de los dos puede parar con un error.
/// Un flujo dañado o cortado acaba donde deja de tener sentido, sin error.
pub fn run(gpa: Allocator, data: []const u8, sink: anytype) !void {
    return runChunked(gpa, data, sink, CHUNK, true);
}

pub fn runChunked(gpa: Allocator, data: []const u8, sink: anytype, chunk: usize, release: bool) !void {
    const nchunks = @max(1, (data.len + chunk - 1) / chunk);
    const nt = parallel.threadCount();
    // en vuelo: los que caben a la vez en los hilos y alguno más esperando
    const nslots = @min(nchunks, nt + 3);
    const slots = try gpa.alloc(Chunk, nslots);
    for (slots) |*c| c.* = .{ .gpa = gpa, .data = data };
    var next: usize = 0; // siguiente trozo que lanzar
    var cur: usize = 0;
    defer {
        for (cur..next) |k| slots[k % nslots].task.wait();
        for (slots) |*c| {
            gpa.free(c.sy.lits);
            gpa.free(c.sy.seqs);
        }
        gpa.free(slots);
    }
    const cbits = @as(u64, chunk) * 8;
    var pos: u64 = 0; // bit en el que sigue el flujo
    var total: usize = 0;
    var released: usize = 0;
    while (cur < nchunks) {
        while (next < nchunks and next < cur + nslots) : (next += 1) {
            const c = &slots[next % nslots];
            c.from = next * cbits;
            c.limit = if (next + 1 == nchunks) std.math.maxInt(u64) else (next + 1) * cbits;
            c.oom = false;
            c.task.start();
        }
        const c = &slots[cur % nslots];
        c.task.wait();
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
                try sink.wrote(e - sp.o);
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
        pub fn wrote(s: *@This(), n: usize) !void {
            s.n += n;
        }
    };
    for ([_]usize{ 1000, 3000, 16384, 1 << 20 }) |chunk| {
        for ([_]usize{ 1, 700, 1 << 20 }) |step| {
            const got = try gpa.alloc(u8, want.len + 2 * inflate.APPLY_SLACK);
            defer gpa.free(got);
            var sink = Sink{ .got = got, .step = step };
            try runChunked(gpa, z[inflate.skipZlibHeader(z)..], &sink, chunk, false);
            try std.testing.expectEqualSlices(u8, want, got[0..sink.n]);
        }
    }
}
