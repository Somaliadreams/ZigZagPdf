//! Inflate paralelo para flujos Deflate enormes (imágenes de gigapíxeles, xref de millones de
//! objetos, retículas).
//!
//! El flujo comprimido se parte en trozos. Para cada corte se busca, probando bit a bit, el inicio
//! de un bloque dinámico que se descomprima sin errores. Cada trozo se descomprime en su hilo con
//! salida u16: la ventana de 32 KiB anterior es desconocida y se representa con marcadores
//! (256 + índice). En cuanto los últimos 32 KiB no tienen marcadores (también a mitad de bloque)
//! sigue en bytes, en bloques de tamaño fijo reutilizados. Un trozo es válido si termina
//! exactamente en el inicio del siguiente. Un solo hilo a la vez encadena las ventanas en orden, y
//! los trozos encadenados se traducen y entregan (en orden o no, según el consumidor). La memoria
//! en vuelo está acotada: los trozos se dimensionan por la salida esperada y, pasado un tope, solo
//! se descomprime el trozo que espera la cadena.
//! Si algo no cuadra (inicio falso, error), ese trozo se rehace en secuencial con la ventana real:
//! el resultado es siempre el exacto.
const std = @import("std");
const inflate = @import("inflate.zig");
const parallel = @import("parallel.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;

const WIN = 32768;
var prof_on = false;
var prof_once = std.once(readProf);
fn readProf() void {
    prof_on = std.process.hasEnvVarConstant("ZPDF_PROF");
}
fn profOn() bool {
    prof_once.call();
    return prof_on;
}
pub const CHUNK: usize = 2 << 20;

/// Para 4 longitudes de 3 bits (12 bits): suma de Kraft en unidades de 2^-7 (bits 0..8), cuántas
/// son no nulas (bits 9..11) y cuántas valen 1 (bits 12..14).
const kraft4: [4096]u16 = blk: {
    @setEvalBranchQuota(200000);
    var t: [4096]u16 = undefined;
    for (0..4096) |v| {
        var sum: u16 = 0;
        var used: u16 = 0;
        var ones: u16 = 0;
        for (0..4) |j| {
            const l = (v >> (3 * j)) & 7;
            if (l == 0) continue;
            used += 1;
            if (l == 1) ones += 1;
            sum += @as(u16, 128) >> @intCast(l);
        }
        t[v] = sum | (used << 9) | (ones << 12);
    }
    break :blk t;
};

/// Filtro rápido de cabecera de bloque dinámico: tipos, tamaños y código de longitudes completo.
/// Sin saltos hasta la decisión final (casi siempre «no»): los saltos imprevisibles eran lo caro.
fn plausibleHeader(data: []const u8, b: u64) bool {
    const h = bits56At(data, b);
    const hlit = (h >> 3) & 31;
    const hdist = (h >> 8) & 31;
    const nbits: u6 = @intCast((((h >> 13) & 15) + 4) * 3); // 12..57 bits de longitudes
    // longitudes del código de longitudes (3 bits cada una), de 4 en 4 con la tabla
    const lo = bits56At(data, b + 17) & ((@as(u64, 1) << @min(nbits, 48)) - 1);
    const hi = bits56At(data, b + 17 + 48) & ((@as(u64, 1) << (nbits -| 48)) - 1);
    const e = [5]u16{ kraft4[lo & 0xFFF], kraft4[(lo >> 12) & 0xFFF], kraft4[(lo >> 24) & 0xFFF], kraft4[(lo >> 36) & 0xFFF], kraft4[hi] };
    var sum: u32 = 0;
    var used: u32 = 0;
    var ones: u32 = 0;
    inline for (e) |x| {
        sum += x & 511;
        used += (x >> 9) & 7;
        ones += x >> 12;
    }
    // BTYPE = 10, tamaños válidos, y Kraft (en unidades de 2^-7) completo o un único código de
    // longitud 1
    const ok = ((h >> 1) & 3 == 2) and hlit <= 29 and hdist <= 29 and used > 0 and
        (sum == 128 or (used == 1 and ones == 1));
    return ok;
}

/// 56 bits (al menos) a partir del bit `bit`.
inline fn bits56At(data: []const u8, bit: u64) u64 {
    const byte: usize = @intCast(bit >> 3);
    if (byte + 8 <= data.len) return std.mem.readInt(u64, data[byte..][0..8], .little) >> @intCast(bit & 7);
    var w: u64 = 0;
    var k: usize = 0;
    while (k < 8 and byte + k < data.len) : (k += 1) w |= @as(u64, data[byte + k]) << @intCast(k * 8);
    return w >> @intCast(bit & 7);
}

/// Salida de las pruebas de findStart, una por hilo (se reutiliza: no se libera).
threadlocal var find_buf: ?[]u16 = null;

/// Busca un bloque sin comprimir (`BTYPE=00`, alineado a byte) y devuelve el bit exacto del
/// bloque siguiente (siempre en bit 0 de un byte, validado por dos bloques consecutivos).
fn findStoredStart(data: []const u8, from_bit: u64, end_bit: u64, scratch: []u16) ?u64 {
    const start_byte: usize = @intCast((from_bit + 7) >> 3);
    const end_byte: usize = @min(data.len, @as(usize, @intCast(end_bit >> 3)));
    if (start_byte + 10 > end_byte) return null;
    var p: usize = start_byte;
    while (p + 5 < end_byte) : (p += 1) {
        if (data[p] != 0) continue;
        const len = std.mem.readInt(u16, data[p + 1 ..][0..2], .little);
        const nlen = std.mem.readInt(u16, data[p + 3 ..][0..2], .little);
        if (len < 1024 or (len ^ nlen) != 0xFFFF) continue;
        const q = p + 5 + len;
        if (q + 5 > data.len) continue;
        const qbit = @as(u64, q) * 8;
        if (qbit >= end_bit) continue;
        // Validar el bloque siguiente en q (siempre empieza en bit 0): otro stored o un dinámico válido
        if ((data[q] & 0xFE) == 0) {
            const len2 = std.mem.readInt(u16, data[q + 1 ..][0..2], .little);
            const nlen2 = std.mem.readInt(u16, data[q + 3 ..][0..2], .little);
            if ((len2 ^ nlen2) == 0xFFFF and q + 5 + len2 <= data.len) return qbit;
        }
        if (plausibleHeader(data, qbit)) {
            var inf = inflate.Inflater(u16).init(data);
            inf.seekBit(qbit);
            if (inf.run(scratch, WIN, null, true)) |r| {
                switch (r.status) {
                    .block_end, .out_full, .done => return qbit,
                    .stop_reached => {},
                }
            } else |_| {}
        }
    }
    return null;
}

pub fn findStart(gpa: Allocator, data: []const u8, from: u64, to: u64) ?u64 {
    _ = gpa;
    // prueba corta: la cabecera entera y 512 símbolos sin error. Lo que de verdad filtra es que
    // las tres tablas de Huffman salgan completas: con ellas, la basura casi nunca da error al
    // descodificarse, así que alargar la prueba apenas sirve. Un inicio falso solo cuesta que el
    // trozo anterior siga hasta el inicio siguiente. Los WIN primeros valores hacen de historia:
    // da igual lo que valgan.
    if (find_buf == null) find_buf = @import("heap.zig").page.alloc(u16, WIN + 512) catch return null;
    const scratch = find_buf.?;
    const end = @min(to, @as(u64, data.len) * 8);
    // Primero comprobar bloques sin comprimir (BTYPE=00) en todo el trozo: el barrido por bytes
    // cuesta microsegundos y evita recorrer bit a bit megabytes de datos literales.
    if (findStoredStart(data, from, end, scratch)) |c| return c;
    // En bloques dinámicos normales hay un inicio cada ~16–64 KiB; acotar la búsqueda bit a bit a
    // los primeros 64 KiB del trozo evita quemar CPU recorriendo enteros bloques gigantes o fijos
    // donde no existe ninguna cabecera dinámica (si no hay inicio aquí, el trozo anterior sigue).
    const dyn_end = @min(end, from +| (64 * 1024 * 8));
    var b = from;
    while (b < dyn_end) : (b += 48) {
        // 48 posiciones de golpe: candidatas las que empiezan por BFINAL=0, BTYPE=10 (bits 0,0,1)
        // (un último bloque no se busca: su trozo se une al anterior)
        const w = bits56At(data, b);
        var m = ~w & ~(w >> 1) & (w >> 2) & ((@as(u64, 1) << 48) - 1);
        while (m != 0) : (m &= m - 1) {
            const c = b + @ctz(m);
            if (c >= dyn_end) return null;
            if (!plausibleHeader(data, c)) continue;
            var inf = inflate.Inflater(u16).init(data);
            inf.seekBit(c);
            const r = inf.run(scratch, WIN, null, true) catch continue;
            switch (r.status) {
                // un bloque entero, o la salida llena sin error: es un inicio de verdad
                .block_end, .out_full, .done => return c,
                .stop_reached => continue,
            }
        }
    }
    return null;
}


/// u16 con marcadores -> u8, con una tabla de 256 + WIN entradas (valor -> byte): bloques de 32
/// sin marcadores se estrechan de golpe; los demás, por tabla y sin saltos.
fn translateLut(src: []const u16, dst: []u8, lut: *const [256 + WIN]u8) void {
    const V = @Vector(32, u16);
    var i: usize = 0;
    while (i + 32 <= src.len) : (i += 32) {
        const v: V = src[i..][0..32].*;
        if (@reduce(.Max, v) < 256) {
            const n: @Vector(32, u8) = @truncate(v);
            dst[i..][0..32].* = n;
        } else {
            inline for (0..32) |k| dst[i + k] = lut[src[i + k]];
        }
    }
    while (i < src.len) : (i += 1) dst[i] = lut[src[i]];
}

/// ¿Quedan marcadores en los últimos WIN valores?
fn hasMarkers(v: []const u16) bool {
    const V = @Vector(16, u16);
    var i: usize = 0;
    var acc: V = @splat(0);
    while (i + 16 <= v.len) : (i += 16) acc |= v[i..][0..16].*;
    var r: u16 = @reduce(.Or, acc);
    while (i < v.len) : (i += 1) r |= v[i];
    return r >= 256;
}

/// Lectura anticipada secuencial: toca las páginas en orden, hasta `ahead` bytes por delante
/// del progreso de los descompresores (en un disco mecánico, leer desordenado es muy lento).
const Prefetch = struct {
    data: []const u8,
    progress: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    seq: std.atomic.Value(u32) = .init(0), // cambia con cada avance: para dormir sin girar
    ahead: usize,
    release: bool = true,
    sink: u8 = 0,

    fn advance(pf: *Prefetch, prog: usize) void {
        pf.progress.store(prog, .monotonic);
        _ = pf.seq.fetchAdd(1, .release);
        std.Thread.Futex.wake(&pf.seq, 1);
    }

    fn finish(pf: *Prefetch) void {
        pf.stop.store(true, .monotonic);
        _ = pf.seq.fetchAdd(1, .release);
        std.Thread.Futex.wake(&pf.seq, 1);
    }

    fn run(pf: *Prefetch) void {
        var pos: usize = 0;
        var released: usize = 0;
        var acc: u8 = 0;
        while (pos < pf.data.len and !pf.stop.load(.monotonic)) {
            const sq = pf.seq.load(.acquire);
            const prog = pf.progress.load(.monotonic);
            // lo que ya quedó atrás (con margen) deja de ocupar memoria del proceso
            if (pf.release and prog > released + (4 << 20) + (1 << 20)) {
                const upto = prog - (1 << 20);
                platform.releasePages(pf.data[released..upto]);
                released = upto;
            }
            const limit = prog + pf.ahead;
            if (pos >= limit) {
                // en Windows sleep() de menos de 1 ms es Sleep(0): giraría gastando un núcleo
                std.Thread.Futex.timedWait(&pf.seq, sq, 20 * std.time.ns_per_ms) catch {};
                continue;
            }
            const end = @min(pf.data.len, limit, pos + (1 << 20));
            while (pos < end) : (pos += 4096) acc +%= pf.data[pos];
        }
        pf.sink = acc;
    }
};

// ---------------------------------------------------------------- salida por bloques

/// Salida descomprimida de un trozo en bloques de tamaño fijo, reutilizados. Cada bloque lleva
/// delante los WIN valores que lo preceden en el flujo (para las referencias hacia atrás): así
/// nada crece duplicándose ni se copia entero, y la memoria en vuelo se cuenta exacta. La parte
/// con marcadores va en bloques u16; el resto, en bloques de bytes.
fn BlockOf(comptime T: type, comptime n: usize) type {
    return struct {
        const Self = @This();
        len: usize = 0, // valores de salida tras la ventana
        buf: [WIN + n]T = undefined,

        fn payload(b: *const Self) []const T {
            return b.buf[WIN .. WIN + b.len];
        }
        /// Los WIN valores del flujo que acaban donde acaba este bloque.
        fn tail(b: *const Self) *const [WIN]T {
            return b.buf[b.len..][0..WIN];
        }
    };
}
const Block = BlockOf(u8, 256 << 10);
const Block16 = BlockOf(u16, 128 << 10);

fn Pool(comptime B: type) type {
    return struct {
        const Self = @This();
        gpa: Allocator,
        mu: std.Thread.Mutex = .{},
        free: std.ArrayList(*B) = .empty,
        all: std.ArrayList(*B) = .empty,

        fn get(p: *Self) ?*B {
            p.mu.lock();
            defer p.mu.unlock();
            if (p.free.pop()) |b| {
                b.len = 0;
                return b;
            }
            // hueco reservado de antemano: devolverlo luego nunca falla
            p.free.ensureTotalCapacity(p.gpa, p.all.items.len + 1) catch return null;
            p.all.ensureUnusedCapacity(p.gpa, 1) catch return null;
            const b = p.gpa.create(B) catch return null;
            p.all.appendAssumeCapacity(b);
            b.len = 0;
            return b;
        }
        fn put(p: *Self, b: *B) void {
            p.mu.lock();
            defer p.mu.unlock();
            p.free.appendAssumeCapacity(b);
        }
        fn deinit(p: *Self) void {
            for (p.all.items) |b| p.gpa.destroy(b);
            p.all.deinit(p.gpa);
            p.free.deinit(p.gpa);
        }
    };
}

const Pools = struct {
    gpa: Allocator,
    b8: Pool(Block),
    b16: Pool(Block16),

    fn init(gpa: Allocator) Pools {
        return .{ .gpa = gpa, .b8 = .{ .gpa = gpa }, .b16 = .{ .gpa = gpa } };
    }
    fn deinit(p: *Pools) void {
        p.b8.deinit();
        p.b16.deinit();
    }
};

const Piece = struct {
    start: u64 = 0,
    stop: ?u64 = null, // inicio del trozo siguiente (null: hasta el final del flujo)
    /// Salida con posibles marcadores (el primero lleva delante los marcadores 256+i).
    b16: std.ArrayList(*Block16) = .empty,
    /// El resto de la salida, ya en bytes (cuando no quedan marcadores en la ventana).
    b8: std.ArrayList(*Block) = .empty,
    end_bit: u64 = 0,
    ok: bool = false,
    too_big: bool = false,
    reached_stop: bool = false,
    finished: bool = false, // llegó al bloque final

    fn len(p: *const Piece) usize {
        var n: usize = 0;
        for (p.b16.items) |b| n += b.len;
        for (p.b8.items) |b| n += b.len;
        return n;
    }
    fn bytes(p: *const Piece) usize {
        return p.b16.items.len * @sizeOf(Block16) + p.b8.items.len * @sizeOf(Block);
    }
    fn drop(p: *Piece, pools: *Pools) void {
        for (p.b16.items) |b| pools.b16.put(b);
        for (p.b8.items) |b| pools.b8.put(b);
        p.b16.clearRetainingCapacity();
        p.b8.clearRetainingCapacity();
    }
    fn deinit(p: *Piece, gpa: Allocator) void {
        p.b16.deinit(gpa);
        p.b8.deinit(gpa);
    }
};

var n16_total = std.atomic.Value(usize).init(0);
var n8_total = std.atomic.Value(usize).init(0);

fn decodePiece(pools: *Pools, data: []const u8, p: *Piece, max_out: usize, shared_total: ?*std.atomic.Value(usize)) void {
    p.drop(pools);
    p.too_big = false;
    if (shared_total) |st| {
        if (st.load(.monotonic) > max_out +| (32 << 20)) {
            p.too_big = true;
            return;
        }
    }
    const b = pools.b16.get() orelse return;
    for (0..WIN) |i| b.buf[i] = @intCast(256 + i);
    p.b16.append(pools.gpa, b) catch {
        pools.b16.put(b);
        return;
    };
    decodeFrom(pools, data, p, p.start, max_out, shared_total);
}

/// Sigue descomprimiendo el trozo desde `bit` (inicio de bloque), a continuación de su salida.
fn decodeFrom(pools: *Pools, data: []const u8, p: *Piece, bit: u64, max_out: usize, shared_total: ?*std.atomic.Value(usize)) void {
    p.ok = false;
    p.reached_stop = false;
    var out_len = p.len();
    var inf = inflate.Inflater(u16).init(data);
    var u8mode = p.b8.items.len > 0;
    var inf8: inflate.Inflater(u8) = undefined;
    if (u8mode) {
        inf8 = inflate.Inflater(u8).init(data);
        inf8.seekBit(bit);
    } else inf.seekBit(bit);
    const prof = profOn();
    var since_check: usize = 0;
    while (true) {
        const at_header = if (u8mode) inf8.state == .header else inf.state == .header;
        if (at_header) {
            if (p.stop) |sb| {
                const bp = if (u8mode) inf8.bitPos() else inf.bitPos();
                if (bp == sb) {
                    p.reached_stop = true;
                    break;
                }
                if (bp > sb) break; // se pasó: inicio siguiente falso
            }
        }
        if (!u8mode and since_check >= WIN) {
            since_check = 0;
            const t = p.b16.items[p.b16.items.len - 1].tail();
            // (si aún no hay WIN valores de salida, la cola incluye marcadores iniciales)
            if (!hasMarkers(t)) {
                // a partir de aquí ninguna referencia alcanza la ventana desconocida: bytes
                const b = pools.b8.get() orelse return;
                for (t, 0..) |v, k| b.buf[k] = @intCast(v);
                p.b8.append(pools.gpa, b) catch {
                    pools.b8.put(b);
                    return;
                };
                inf8 = inf.retype(u8);
                u8mode = true;
                continue;
            }
        }
        const r = if (u8mode) blk: {
            const b = p.b8.items[p.b8.items.len - 1];
            const r = inf8.run(&b.buf, WIN + b.len, p.stop, true) catch return;
            const got = r.o - WIN - b.len;
            if (prof) _ = n8_total.fetchAdd(got, .monotonic);
            out_len += got;
            b.len = r.o - WIN;
            if (out_len > max_out) {
                p.too_big = true;
                return;
            }
            if (shared_total) |st| {
                if (st.fetchAdd(got, .monotonic) +| got > max_out +| (32 << 20)) {
                    p.too_big = true;
                    return;
                }
            }
            if (r.status == .out_full) {
                const nb = pools.b8.get() orelse return;
                @memcpy(nb.buf[0..WIN], b.tail());
                p.b8.append(pools.gpa, nb) catch {
                    pools.b8.put(nb);
                    return;
                };
            }
            break :blk r.status;
        } else blk: {
            const b = p.b16.items[p.b16.items.len - 1];
            const r = inf.run(&b.buf, WIN + b.len, p.stop, true) catch return;
            const got = r.o - WIN - b.len;
            if (prof) _ = n16_total.fetchAdd(got, .monotonic);
            since_check += got;
            out_len += got;
            b.len = r.o - WIN;
            if (out_len > max_out) {
                p.too_big = true;
                return;
            }
            if (shared_total) |st| {
                if (st.fetchAdd(got, .monotonic) +| got > max_out +| (32 << 20)) {
                    p.too_big = true;
                    return;
                }
            }
            if (r.status == .out_full) {
                const nb = pools.b16.get() orelse return;
                @memcpy(nb.buf[0..WIN], b.tail());
                p.b16.append(pools.gpa, nb) catch {
                    pools.b16.put(nb);
                    return;
                };
            }
            break :blk r.status;
        };
        switch (r) {
            .done => {
                p.finished = true;
                break;
            },
            .stop_reached => {
                p.reached_stop = true;
                break;
            },
            .block_end, .out_full => {},
        }
    }
    p.end_bit = if (u8mode) inf8.bitPos() else inf.bitPos();
    p.ok = true;
}

// ---------------------------------------------------------------- API

/// Salida objetivo por trozo cuando se conoce el tamaño descomprimido: los trozos comprimidos se
/// eligen para que cada uno dé más o menos esto (la memoria en vuelo es trozos × esto).
const OUT_TARGET: usize = 1 << 20;
const CHUNK_MIN: usize = 64 << 10;
/// Tope de salida descomprimida en vuelo (sin entregar todavía).
const INFLIGHT_MAX: usize = 32 << 20;

fn chunkFor(in_len: usize, expect: usize, default: usize) usize {
    if (expect == 0) return default;
    const c: u128 = @as(u128, in_len) * OUT_TARGET / expect;
    return @intCast(std.math.clamp(c, CHUNK_MIN, CHUNK));
}

/// Descomprime `data` (Deflate sin cabecera zlib) y llama a `sink.consume(bytes)` con la
/// salida en orden, en trozos contiguos. Devuelve el número total de bytes.
pub fn run(gpa: Allocator, data: []const u8, sink: anytype) !usize {
    return runHint(gpa, data, sink, 0);
}

/// Como `run`, sabiendo (si no es 0) el tamaño aproximado de la salida: así los trozos se
/// dimensionan para que la memoria en vuelo quede acotada.
pub fn runHint(gpa: Allocator, data: []const u8, sink: anytype, expect: usize) !usize {
    return engine(true, gpa, data, sink, 1, chunkFor(data.len, expect, CHUNK / 4), .{});
}

pub fn runChunked(gpa: Allocator, data: []const u8, sink: anytype, chunk: usize) !usize {
    return engine(true, gpa, data, sink, 1, chunk, .{});
}

/// Ajustes para consumidores que quieren poca memoria (p. ej. el xref en flujo).
pub const Opts = struct {
    /// tamaño aproximado de la salida (0: no se sabe)
    expect: usize = 0,
    /// trozo comprimido (0: según `expect`)
    chunk: usize = 0,
    /// tope de salida en vuelo
    inflight_max: usize = INFLIGHT_MAX,
    /// la entrada es un fichero proyectado: lo ya encadenado sale del conjunto de trabajo
    release_input: bool = false,
    /// trozos a la vez como mucho (0: según los hilos); con trozos que dan mucha salida, la
    /// memoria en vuelo es esto por la salida de un trozo
    slots: usize = 0,
    /// hilos como mucho (0: todos): deja el resto del pool a otras etapas que trabajan a la vez
    workers: usize = 0,
    /// hilo de lectura anticipada en flujos enormes (con él, la entrada no se suelta por trozos)
    prefetch: bool = true,
    /// tope de salida total: si un trozo o la cadena pasan de aquí, para con error.TooBig
    max_out: usize = std.math.maxInt(usize),
    /// en modo desordenado, si es true se consume solo la casilla más antigua sin entregar
    /// (acota la memoria de consumidores con dependencias entre filas, p. ej. predictor PNG)
    backpressure: ?*const std.atomic.Value(bool) = null,
};

fn optChunk(data: []const u8, o: Opts) usize {
    return if (o.chunk != 0) o.chunk else chunkFor(data.len, o.expect, CHUNK / 4);
}

pub fn runOpts(gpa: Allocator, data: []const u8, sink: anytype, o: Opts) !usize {
    return engine(true, gpa, data, sink, 1, optChunk(data, o), o);
}

pub fn runUnorderedOpts(gpa: Allocator, data: []const u8, sink: anytype, unit: usize, o: Opts) !usize {
    return engine(false, gpa, data, sink, unit, optChunk(data, o), o);
}

test "pinflate igual al secuencial" {
    const gpa = std.testing.allocator;
    const z = @embedFile("testdata/chunks.z");
    const want = @embedFile("testdata/chunks.bin");
    const Sink = struct {
        got: std.ArrayList(u8) = .empty,
        gpa: Allocator,
        pub fn consume(s: *@This(), b: []const u8) !void {
            try s.got.appendSlice(s.gpa, b);
        }
    };
    for ([_]usize{ 3000, 16384, 1 << 20 }) |chunk| {
        var sink = Sink{ .gpa = gpa };
        defer sink.got.deinit(gpa);
        _ = try runChunked(gpa, z[inflate.skipZlibHeader(z)..], &sink, chunk);
        try std.testing.expectEqualSlices(u8, want, sink.got.items);
    }
}

/// Inflate paralelo para consumidores que aceptan la salida desordenada:
/// `sink.consumeAt(w, offset, bytes)` se llama desde varios hilos a la vez (w: número de hilo,
/// < parallel.threadCount(); un mismo w nunca se usa a la vez en dos hilos), con trozos
/// contiguos de la salida y su posición en el flujo. Cada byte se entrega exactamente una vez.
/// La parte con marcadores se corta en múltiplos de `unit` de la posición global; el resto va
/// por bloques de BLK bytes.
pub fn runUnordered(gpa: Allocator, data: []const u8, sink: anytype, unit: usize) !usize {
    return runUnorderedHint(gpa, data, sink, unit, 0);
}

pub fn runUnorderedHint(gpa: Allocator, data: []const u8, sink: anytype, unit: usize, expect: usize) !usize {
    return engine(false, gpa, data, sink, unit, chunkFor(data.len, expect, CHUNK / 4), .{});
}

pub fn runUnorderedChunked(gpa: Allocator, data: []const u8, sink: anytype, unit: usize, chunk: usize) !usize {
    return engine(false, gpa, data, sink, unit, chunk, .{});
}

const S_FREE: u8 = 0;
const S_DECODING: u8 = 1;
const S_DECODED: u8 = 2;
const S_READY: u8 = 3;
const S_CONSUMING: u8 = 4;
const S_TRANSLATING: u8 = 5;
const S_TRANSLATED: u8 = 6;

const StartInfo = struct {
    state: std.atomic.Value(u8) = .init(0), // 0 sin pedir, 1 buscando, 2 hecho
    bit: ?u64 = null,
};

const Slot = struct {
    piece: Piece = .{},
    k: usize = 0, // índice del trozo comprimido que ocupa la casilla
    state: std.atomic.Value(u8) = .init(S_FREE),
    /// trozo al que le toca la casilla. Quien coge un trozo lo hace antes de cambiar `state`: sin
    /// esto, si el sistema lo para ahí, otro da la vuelta al anillo y la ve libre.
    turn: std.atomic.Value(usize) = .init(0),
    empty: bool = false, // sin inicio propio (o descartado): no aporta salida
    stop_k: usize = 0, // índice del trozo en cuyo inicio termina este
    bytes: usize = 0, // memoria de su salida (cuenta en U.inflight)
    offset: usize = 0, // posición de su salida en el flujo (la fija la cadena)
    seq: std.atomic.Value(usize) = .init(0), // orden de entrega (modo ordenado / prioridad)
    lut: [256 + WIN]u8 = undefined, // valor u16 -> byte: identidad y luego la ventana anterior
    /// bloques b16 ya traducidos a bytes en paralelo (modo ordenado)
    t8: std.ArrayList(*Block) = .empty,
};

/// Bytes de salida traducidos por llamada al consumidor (antes de redondear a `unit`).
const SUB: usize = 128 << 10;

/// Los hilos, sin barreras: buscan inicios, descomprimen trozos (u16 con marcadores y luego
/// bloques de bytes), encadenan ventanas (uno a la vez, en orden) y traducen+entregan los trozos
/// ya encadenados. `ordered`: se entrega en el orden del flujo con `sink.consume(bytes)`.
fn engine(comptime ordered: bool, gpa: Allocator, data: []const u8, sink: anytype, unit: usize, chunk: usize, opts: Opts) !usize {
    const nt = @max(1, if (opts.workers != 0) @min(opts.workers, parallel.threadCount()) else parallel.threadCount());
    const nchunks = @max(1, (data.len + chunk - 1) / chunk);
    // suficientes casillas para que un bloque gigante o fijo (varios trozos vacíos) no pare
    // a los demás hilos esperando a que avance la cadena
    const nslots = if (opts.slots != 0) @max(2, opts.slots) else nt * 2 + 8;
    const starts = try gpa.alloc(StartInfo, nchunks);
    defer gpa.free(starts);
    for (starts) |*s| s.* = .{};
    starts[0].bit = 0;
    starts[0].state.store(2, .monotonic);
    var pools = Pools.init(gpa);
    defer pools.deinit();
    const slots = try gpa.alloc(Slot, nslots);
    defer {
        for (slots) |*sl| {
            sl.piece.deinit(gpa);
            sl.t8.deinit(gpa);
        }
        gpa.free(slots);
    }
    for (slots, 0..) |*sl, i| sl.* = .{ .turn = .init(i) };
    const scratch = try gpa.alloc([]u8, nt);
    for (scratch) |*s| s.* = &.{};
    defer {
        for (scratch) |s| gpa.free(s);
        gpa.free(scratch);
    }
    var pf = Prefetch{ .data = data, .ahead = (nslots + 2) * chunk, .release = opts.release_input };
    const pf_thread: ?std.Thread = if (opts.prefetch and data.len > 64 * chunk and data.len > (64 << 20)) std.Thread.spawn(.{ .stack_size = 64 << 10 }, Prefetch.run, .{&pf}) catch null else null;
    defer if (pf_thread) |t| {
        pf.finish();
        t.join();
    };
    const Sink = @TypeOf(sink);
    const U = struct {
        gpa: Allocator,
        data: []const u8,
        sink: Sink,
        unit: usize,
        chunk: usize,
        nchunks: usize,
        starts: []StartInfo,
        slots: []Slot,
        scratch: [][]u8,
        pools: *Pools,
        pf: *Prefetch,
        inflight_max: usize,
        max_out: usize,
        backpressure: ?*const std.atomic.Value(bool),
        /// sacar del conjunto de trabajo la entrada ya encadenada (sin hilo de lectura anticipada)
        release_input: bool,
        released: usize = 0,
        next_decode: std.atomic.Value(usize) = .init(0),
        /// trozos a partir de aquí sobran (el flujo terminó antes)
        limit: std.atomic.Value(usize),
        pending: std.atomic.Value(usize) = .init(0), // casillas listas o entregándose
        /// bytes de esas casillas: con un consumidor lento (que espera), la cadena seguiría
        /// descomprimiendo de uno en uno sin tope; pasado inflight_max se espera a que entregue
        backlog: std.atomic.Value(usize) = .init(0),
        cap_backlog: bool, // solo con casillas acotadas (opts.slots): el resto, como antes
        /// bytes de salida descomprimida aún sin entregar: si se pasan de INFLIGHT_MAX solo se
        /// empieza el trozo que espera la cadena
        inflight: std.atomic.Value(usize) = .init(0),
        chain_at: std.atomic.Value(usize) = .init(0), // copia de chain_pos para leer sin cerrojo
        chain_done: std.atomic.Value(bool) = .init(false),
        consume_seq: std.atomic.Value(usize) = .init(0),
        chain_mu: std.Thread.Mutex = .{},
        // estado de la cadena (solo con chain_mu)
        chain_pos: usize = 0,
        ready_seq: usize = 0,
        window: [WIN]u8 = [_]u8{0} ** WIN,
        offset: usize = 0,
        skip_until: usize = 0,
        decoded_total: std.atomic.Value(usize) = .init(0),
        oom: std.atomic.Value(bool) = .init(false),
        sink_err: ?anyerror = null,
        // perfil (ns sumados entre hilos)
        t_find: std.atomic.Value(u64) = .init(0),
        t_dec: std.atomic.Value(u64) = .init(0),
        t_cons: std.atomic.Value(u64) = .init(0),
        t_wait: std.atomic.Value(u64) = .init(0),
        n_fallback: usize = 0,
        peak: std.atomic.Value(usize) = .init(0),

        const Self = @This();

        fn wake(_: *Self) void {
            parallel.kick();
        }

        fn getStart(u: *Self, k: usize) ?u64 {
            if (k >= u.nchunks) return null;
            const s = &u.starts[k];
            if (s.state.load(.acquire) == 2) return s.bit;
            if (s.state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
                const t0 = std.time.nanoTimestamp();
                const from = @as(u64, k) * u.chunkBits();
                s.bit = findStart(u.gpa, u.data, from, from + u.chunkBits());
                s.state.store(2, .release);
                _ = u.t_find.fetchAdd(@intCast(std.time.nanoTimestamp() - t0), .monotonic);
                return s.bit;
            }
            while (s.state.load(.acquire) != 2) std.Thread.yield() catch {};
            return s.bit;
        }

        fn chunkBits(u: *const Self) u64 {
            return @as(u64, u.chunk) * 8;
        }

        /// Primer inicio existente con índice >= k (y su índice), o null si no hay.
        fn nextStart(u: *Self, k_in: usize) ?struct { k: usize, bit: u64 } {
            var k = k_in;
            while (k < u.nchunks) : (k += 1) {
                if (u.getStart(k)) |b| return .{ .k = k, .bit = b };
            }
            return null;
        }

        fn addInflight(u: *Self, n: usize) void {
            const t = u.inflight.fetchAdd(n, .acq_rel) + n;
            _ = u.peak.fetchMax(t, .monotonic);
        }

        fn tryDecode(u: *Self) bool {
            const k = u.next_decode.load(.acquire);
            if (k >= u.limit.load(.acquire)) return false;
            const sl = &u.slots[k % u.slots.len];
            // (en este orden: con el turno ya visto, `state` no puede ser el de la vuelta anterior)
            if (sl.turn.load(.acquire) != k or sl.state.load(.acquire) != S_FREE) return false;
            if (k > u.chain_at.load(.acquire) and u.inflight.load(.acquire) > u.inflight_max) return false;
            if (u.cap_backlog and u.backlog.load(.acquire) > u.inflight_max) return false;
            if (u.next_decode.cmpxchgStrong(k, k + 1, .acq_rel, .acquire) != null) return true; // otro la cogió: reintentar
            sl.k = k;
            sl.empty = false;
            sl.state.store(S_DECODING, .release);
            const p = &sl.piece;
            // el final primero: así el inicio de este suele estar ya buscado por el anterior
            var nx = u.nextStart(k + 1);
            if (u.getStart(k)) |st| {
                const t0 = std.time.nanoTimestamp();
                p.start = st;
                p.stop = if (nx) |n| n.bit else null;
                p.ok = false;
                p.too_big = false;
                p.reached_stop = false;
                p.finished = false;
                const shared_tot: ?*std.atomic.Value(usize) = if (u.max_out < std.math.maxInt(usize)) &u.decoded_total else null;
                decodePiece(u.pools, u.data, p, u.max_out, shared_tot);
                // se pasó del inicio siguiente (era falso): se sigue hasta el próximo, y los
                // trozos de en medio los salta la cadena
                while (p.ok and !p.finished and !p.reached_stop and !p.too_big) {
                    nx = u.nextStart(nx.?.k + 1);
                    p.stop = if (nx) |n| n.bit else null;
                    decodeFrom(u.pools, u.data, p, p.end_bit, u.max_out, shared_tot);
                }
                _ = u.t_dec.fetchAdd(@intCast(std.time.nanoTimestamp() - t0), .monotonic);
            } else sl.empty = true;
            sl.stop_k = if (nx) |n| n.k else u.nchunks;
            sl.bytes = if (sl.empty) 0 else p.bytes();
            u.addInflight(sl.bytes);
            sl.state.store(S_DECODED, .release);
            u.wake();
            return true;
        }

        /// Descompresión secuencial de un trozo cuyo inicio es seguro, con la ventana real, hasta
        /// caer exactamente en el inicio de un trozo posterior (o el final del flujo).
        fn fallback(u: *Self, pos: usize, sl: *Slot) void {
            u.n_fallback += 1;
            const p = &sl.piece;
            p.drop(u.pools);
            var b = u.pools.b8.get() orelse {
                u.oom.store(true, .release);
                return;
            };
            @memcpy(b.buf[0..WIN], &u.window);
            p.b8.append(u.gpa, b) catch {
                u.pools.b8.put(b);
                u.oom.store(true, .release);
                return;
            };
            var inf = inflate.Inflater(u8).init(u.data);
            inf.seekBit(p.start);
            var tgt = u.nextStart(pos + 1);
            p.finished = false;
            p.reached_stop = false;
            while (true) {
                if (inf.state == .header) {
                    const bp = inf.bitPos();
                    while (tgt) |t| {
                        if (t.bit >= bp) break;
                        tgt = u.nextStart(t.k + 1);
                    }
                }
                const r = inf.run(&b.buf, WIN + b.len, if (tgt) |t| t.bit else null, true) catch {
                    p.finished = true; // flujo dañado: se queda lo descomprimido
                    break;
                };
                b.len = r.o - WIN;
                switch (r.status) {
                    .done => {
                        p.finished = true;
                        break;
                    },
                    .stop_reached => {
                        p.reached_stop = true;
                        u.skip_until = tgt.?.k;
                        break;
                    },
                    .block_end => {},
                    .out_full => {
                        if (u.offset +| p.len() > u.max_out) {
                            p.too_big = true;
                            break;
                        }
                        const nb = u.pools.b8.get() orelse {
                            u.oom.store(true, .release);
                            return;
                        };
                        @memcpy(nb.buf[0..WIN], b.tail());
                        p.b8.append(u.gpa, nb) catch {
                            u.pools.b8.put(nb);
                            u.oom.store(true, .release);
                            return;
                        };
                        b = nb;
                    },
                }
            }
            p.end_bit = inf.bitPos();
        }

        /// Encadena en orden los trozos ya descomprimidos (un solo hilo a la vez).
        fn tryChain(u: *Self) bool {
            if (u.chain_done.load(.acquire)) return false;
            if (!u.chain_mu.tryLock()) return false;
            defer u.chain_mu.unlock();
            var did = false;
            while (true) {
                const pos = u.chain_pos;
                if (pos >= u.limit.load(.acquire) or u.oom.load(.acquire)) {
                    u.chain_done.store(true, .release);
                    u.wake();
                    return true;
                }
                const sl = &u.slots[pos % u.slots.len];
                if (sl.state.load(.acquire) != S_DECODED or sl.k != pos) return did;
                did = true;
                u.chain_pos = pos + 1;
                u.chain_at.store(pos + 1, .release);
                if (sl.empty or pos < u.skip_until) {
                    u.release(sl);
                    u.free(sl);
                    u.wake();
                    continue;
                }
                const p = &sl.piece;
                u.skip_until = sl.stop_k;
                if (p.too_big) {
                    if (u.sink_err == null) u.sink_err = error.TooBig;
                    u.limit.store(0, .release);
                    u.chain_done.store(true, .release);
                    u.release(sl);
                    u.free(sl);
                    u.wake();
                    return true;
                }
                if (!(p.ok and (p.finished or p.reached_stop))) {
                    u.fallback(pos, sl);
                    const nb = p.bytes();
                    u.addInflight(nb);
                    _ = u.inflight.fetchSub(sl.bytes, .acq_rel);
                    sl.bytes = nb;
                    if (p.too_big) {
                        if (u.sink_err == null) u.sink_err = error.TooBig;
                        u.limit.store(0, .release);
                        u.chain_done.store(true, .release);
                        u.release(sl);
                        u.free(sl);
                        u.wake();
                        return true;
                    }
                    if (u.oom.load(.acquire)) continue;
                }
                if (u.offset +| p.len() > u.max_out) {
                    if (u.sink_err == null) u.sink_err = error.TooBig;
                    u.limit.store(0, .release);
                    u.chain_done.store(true, .release);
                    u.release(sl);
                    u.free(sl);
                    u.wake();
                    return true;
                }
                sl.offset = u.offset;
                sl.seq.store(u.ready_seq, .monotonic);
                u.ready_seq += 1;
                for (0..256) |i| sl.lut[i] = @intCast(i);
                @memcpy(sl.lut[256..], &u.window);
                // ventana siguiente: últimos WIN bytes de (ventana ++ salida del trozo)
                var nw: [WIN]u8 = undefined;
                // cada bloque lleva delante los WIN valores que lo preceden (el primero u16,
                // marcadores: la tabla los convierte en la ventana anterior)
                if (p.b8.items.len > 0) {
                    @memcpy(&nw, p.b8.items[p.b8.items.len - 1].tail());
                } else if (p.b16.items.len > 0) {
                    translateLut(p.b16.items[p.b16.items.len - 1].tail(), &nw, &sl.lut);
                } else nw = u.window;
                u.window = nw;
                u.offset += p.len();
                u.pf.advance(@intCast(p.start >> 3));
                if (u.release_input) {
                    // nadie vuelve a leer lo anterior al trozo encadenado
                    const upto: usize = @intCast(p.start >> 3);
                    if (upto > u.released + (1 << 20)) {
                        platform.releasePages(u.data[u.released..upto]);
                        u.released = upto;
                    }
                }
                if (p.finished) u.limit.store(pos + 1, .release);
                _ = u.pending.fetchAdd(1, .acq_rel);
                _ = u.backlog.fetchAdd(sl.bytes, .acq_rel);
                sl.state.store(if (ordered and p.b16.items.len == 0) S_TRANSLATED else S_READY, .release);
                u.wake();
            }
        }

        /// La casilla queda libre: su salida deja de contar y sus bloques vuelven a la reserva.
        fn release(u: *Self, sl: *Slot) void {
            _ = u.inflight.fetchSub(sl.bytes, .acq_rel);
            sl.bytes = 0;
            sl.piece.drop(u.pools);
            for (sl.t8.items) |b| u.pools.b8.put(b);
            sl.t8.clearRetainingCapacity();
        }

        fn free(u: *Self, sl: *Slot) void {
            sl.turn.store(sl.k + u.slots.len, .release);
            sl.state.store(S_FREE, .release);
        }

        /// En modo ordenado, traduce b16 -> t8 en paralelo antes de la entrega en orden.
        fn tryTranslate(u: *Self) bool {
            var best: ?*Slot = null;
            for (u.slots) |*sl| {
                if (sl.state.load(.acquire) != S_READY) continue;
                if (best == null or sl.seq.load(.monotonic) < best.?.seq.load(.monotonic)) best = sl;
            }
            const sl = best orelse return false;
            if (sl.state.cmpxchgStrong(S_READY, S_TRANSLATING, .acq_rel, .acquire) != null) return true;
            const PAYLOAD = 256 << 10;
            var cur: ?*Block = null;
            for (sl.piece.b16.items) |b16| {
                if (!u.oom.load(.acquire)) {
                    const src = b16.payload();
                    var a: usize = 0;
                    while (a < src.len) {
                        if (cur == null) {
                            cur = u.pools.b8.get() orelse {
                                u.oom.store(true, .release);
                                break;
                            };
                            sl.t8.append(u.gpa, cur.?) catch {
                                u.pools.b8.put(cur.?);
                                cur = null;
                                u.oom.store(true, .release);
                                break;
                            };
                        }
                        const dst_b = cur.?;
                        const take = @min(PAYLOAD - dst_b.len, src.len - a);
                        translateLut(src[a .. a + take], dst_b.buf[WIN + dst_b.len ..][0..take], &sl.lut);
                        dst_b.len += take;
                        a += take;
                        if (dst_b.len == PAYLOAD) cur = null;
                    }
                }
                u.pools.b16.put(b16);
            }
            sl.piece.b16.clearRetainingCapacity();
            // b16 se ha devuelto y sustituido por t8 (mitad de memoria): actualizar contadores
            const new_bytes = sl.piece.bytes() + sl.t8.items.len * @sizeOf(Block);
            const old_bytes = sl.bytes;
            if (new_bytes < old_bytes) {
                const diff = old_bytes - new_bytes;
                _ = u.inflight.fetchSub(diff, .acq_rel);
                _ = u.backlog.fetchSub(diff, .acq_rel);
                sl.bytes = new_bytes;
            } else if (new_bytes > old_bytes) {
                const diff = new_bytes - old_bytes;
                u.addInflight(diff);
                _ = u.backlog.fetchAdd(diff, .acq_rel);
                sl.bytes = new_bytes;
            }
            sl.state.store(S_TRANSLATED, .release);
            u.wake();
            return true;
        }

        fn tryConsume(u: *Self, w: usize) bool {
            const want_state: u8 = if (ordered) S_TRANSLATED else S_READY;
            if (!ordered) {
                var best: ?*Slot = null;
                var best_seq: usize = 0;
                for (u.slots) |*sl| {
                    if (sl.state.load(.acquire) != want_state) continue;
                    const sq = sl.seq.load(.monotonic);
                    if (best == null or sq < best_seq) {
                        best = sl;
                        best_seq = sq;
                    }
                }
                const sl = best orelse return false;
                if (u.backpressure) |bp| {
                    if (bp.load(.acquire)) {
                        for (u.slots) |*other| {
                            if (other.state.load(.acquire) == S_CONSUMING and other.seq.load(.monotonic) < best_seq) return false;
                        }
                    }
                }
                if (sl.state.cmpxchgStrong(want_state, S_CONSUMING, .acq_rel, .acquire) != null) return true;
                const t0 = std.time.nanoTimestamp();
                u.consume(sl, w);
                _ = u.t_cons.fetchAdd(@intCast(std.time.nanoTimestamp() - t0), .monotonic);
                _ = u.backlog.fetchSub(sl.bytes, .acq_rel);
                u.release(sl);
                u.free(sl);
                _ = u.pending.fetchSub(1, .acq_rel);
                u.wake();
                return true;
            }
            for (u.slots) |*sl| {
                if (sl.state.load(.acquire) != want_state) continue;
                if (sl.seq.load(.monotonic) != u.consume_seq.load(.acquire)) continue;
                if (sl.state.cmpxchgStrong(want_state, S_CONSUMING, .acq_rel, .acquire) != null) continue;
                if (sl.seq.load(.monotonic) != u.consume_seq.load(.acquire)) {
                    // entre mirarla y cogerla la entregó otro y ya lleva un trozo posterior
                    sl.state.store(want_state, .release);
                    u.wake();
                    continue;
                }
                const t0 = std.time.nanoTimestamp();
                u.consume(sl, w);
                _ = u.t_cons.fetchAdd(@intCast(std.time.nanoTimestamp() - t0), .monotonic);
                _ = u.backlog.fetchSub(sl.bytes, .acq_rel);
                u.release(sl);
                _ = u.consume_seq.fetchAdd(1, .acq_rel);
                u.free(sl);
                _ = u.pending.fetchSub(1, .acq_rel);
                u.wake();
                return true;
            }
            return false;
        }

        fn deliver(u: *Self, w: usize, off: usize, b: []const u8) void {
            if (ordered) {
                if (u.sink_err != null) return;
                u.sink.consume(b) catch |e| {
                    u.sink_err = e;
                    u.oom.store(true, .release); // corta la cadena
                };
            } else u.sink.consumeAt(w, off, b);
        }

        fn consume(u: *Self, sl: *Slot, w: usize) void {
            const p = &sl.piece;
            var off = sl.offset;
            const un = @max(1, u.unit);
            for (sl.t8.items) |b| {
                if (b.len == 0) continue;
                u.deliver(w, off, b.payload());
                off += b.len;
            }
            for (p.b16.items) |b16| {
                const src = b16.payload();
                if (src.len == 0) continue;
                if (u.scratch[w].len == 0) {
                    u.scratch[w] = u.gpa.alloc(u8, SUB + un) catch {
                        u.oom.store(true, .release);
                        return;
                    };
                }
                const buf = u.scratch[w];
                var a: usize = 0;
                while (a < src.len) {
                    // cortes en múltiplos de `unit` de la posición global
                    const g = off + a + SUB;
                    const ge = (g + un - 1) / un * un;
                    const e = @min(src.len, ge - off);
                    translateLut(src[a..e], buf[0 .. e - a], &sl.lut);
                    u.deliver(w, off + a, buf[0 .. e - a]);
                    a = e;
                }
                off += src.len;
            }
            for (p.b8.items) |b| {
                if (b.len == 0) continue;
                u.deliver(w, off, b.payload());
                off += b.len;
            }
            if (!ordered) {
                const SinkT = switch (@typeInfo(Sink)) {
                    .pointer => |pi| pi.child,
                    else => Sink,
                };
                if (@hasDecl(SinkT, "endPiece")) u.sink.endPiece(w);
            }
        }

        fn worker(u: *Self, w: usize, _: usize) void {
            while (true) {
                const ep = parallel.signal();
                if (u.tryChain()) continue;
                if (u.tryConsume(w)) continue;
                if (ordered and u.tryTranslate()) continue;
                // si ya hay trozos listos esperando al consumidor, ayudar antes al pool (ppar/bigpath)
                if (ordered and u.pending.load(.acquire) >= 3 and parallel.helpOne()) continue;
                if (u.tryDecode()) continue;
                // cadena terminada y todo entregado: lo que aún se descomprima sobra
                if (u.chain_done.load(.acquire) and u.pending.load(.acquire) == 0) break;
                // sin nada propio que hacer: tareas en cola (p. ej. el forEach de un consumidor)
                if (parallel.helpOne()) continue;
                const t0 = std.time.nanoTimestamp();
                parallel.idleWait(ep, 2 * std.time.ns_per_ms);
                _ = u.t_wait.fetchAdd(@intCast(std.time.nanoTimestamp() - t0), .monotonic);
            }
        }
    };
    var u = U{
        .gpa = gpa,
        .data = data,
        .sink = sink,
        .unit = unit,
        .chunk = chunk,
        .nchunks = nchunks,
        .starts = starts,
        .slots = slots,
        .scratch = scratch,
        .pools = &pools,
        .pf = &pf,
        .inflight_max = opts.inflight_max,
        .max_out = opts.max_out,
        .backpressure = opts.backpressure,
        .cap_backlog = opts.slots != 0,
        .release_input = opts.release_input and pf_thread == null,
        .limit = .init(nchunks),
    };
    parallel.forEachWorker(nt, &u, U.worker);
    if (profOn()) std.debug.print("pinflate: trozo {d} KB x {d}, buscar {d} ms, descomprimir {d} ms, entregar {d} ms, esperar {d} ms (sumas), rescates {d}, en vuelo max {d} MB, bloques {d}\n", .{
        chunk >> 10,                         nchunks,                              u.t_find.load(.monotonic) / 1000000,
        u.t_dec.load(.monotonic) / 1000000,  u.t_cons.load(.monotonic) / 1000000, u.t_wait.load(.monotonic) / 1000000,
        u.n_fallback,                        u.peak.load(.monotonic) >> 20,        pools.b8.all.items.len + pools.b16.all.items.len,
    });
    if (profOn()) std.debug.print("pinflate: u16 {d} MB, u8 {d} MB (acumulado)\n", .{ n16_total.load(.monotonic) >> 20, n8_total.load(.monotonic) >> 20 });
    if (u.sink_err) |e| return e;
    if (u.oom.load(.acquire)) return error.OutOfMemory;
    return u.offset;
}

test "pinflate desordenado igual al secuencial" {
    const gpa = std.testing.allocator;
    const z = @embedFile("testdata/chunks.z");
    const want = @embedFile("testdata/chunks.bin");
    const Sink = struct {
        got: []u8,
        n: std.atomic.Value(usize) = .init(0),
        pub fn consumeAt(s: *@This(), _: usize, offset: usize, b: []const u8) void {
            if (offset + b.len <= s.got.len) @memcpy(s.got[offset..][0..b.len], b);
            _ = s.n.fetchAdd(b.len, .monotonic);
        }
    };
    for ([_]usize{ 3000, 16384, 1 << 20 }) |chunk| {
        const got = try gpa.alloc(u8, want.len);
        defer gpa.free(got);
        @memset(got, 0);
        var sink = Sink{ .got = got };
        const n = try runUnorderedChunked(gpa, z[inflate.skipZlibHeader(z)..], &sink, 7, chunk);
        try std.testing.expectEqual(want.len, n);
        try std.testing.expectEqual(want.len, sink.n.load(.monotonic));
        try std.testing.expectEqualSlices(u8, want, got);
    }
}

test "pinflate bloques stored (BTYPE=00) igual al secuencial" {
    const gpa = std.testing.allocator;
    // Construir 6 bloques stored de 4096 bytes cada uno (el último con BFINAL=1)
    const nblk = 6;
    const bsz = 4096;
    var want = try gpa.alloc(u8, nblk * bsz);
    defer gpa.free(want);
    for (want, 0..) |*b, i| b.* = @truncate((i *% 131) ^ (i >> 5));
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (0..nblk) |k| {
        const last: u8 = if (k + 1 == nblk) 1 else 0;
        try stream.append(gpa, last);
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], bsz, .little);
        std.mem.writeInt(u16, hdr[2..4], ~@as(u16, bsz), .little);
        try stream.appendSlice(gpa, &hdr);
        try stream.appendSlice(gpa, want[k * bsz .. (k + 1) * bsz]);
    }
    // findStoredStart debe detectar el inicio exacto del segundo bloque
    const found = findStart(gpa, stream.items, 0, @as(u64, stream.items.len) * 8);
    try std.testing.expectEqual(@as(?u64, (5 + bsz) * 8), found);
    // runUnorderedChunked con trozos pequeños debe reconstruir todos los bytes
    const Sink = struct {
        got: []u8,
        pub fn consumeAt(s: *@This(), _: usize, offset: usize, b: []const u8) void {
            @memcpy(s.got[offset..][0..b.len], b);
        }
    };
    const got = try gpa.alloc(u8, want.len);
    defer gpa.free(got);
    @memset(got, 0);
    var sink = Sink{ .got = got };
    const n = try runUnorderedChunked(gpa, stream.items, &sink, 16, 4096);
    try std.testing.expectEqual(want.len, n);
    try std.testing.expectEqualSlices(u8, want, got);
}
