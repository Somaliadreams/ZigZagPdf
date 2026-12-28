//! Filtro JBIG2Decode (ITU-T T.88) con la organización incrustada de PDF
//! (segmentos seguidos, sin cabecera de fichero) y el flujo opcional /JBIG2Globals.
//!
//! Escrito a partir de la recomendación T.88. Soporta: cabeceras de segmento
//! (todas las variantes), información de página, fin de franja / página / fichero,
//! diccionarios de símbolos (Huffman y aritmético, refinamiento y agregados),
//! regiones de texto, diccionarios de patrones y regiones de semitono, regiones
//! genéricas (aritméticas con plantillas 0-3, píxeles AT, TPGDON, y MMR mediante
//! el decodificador G4 de ccitt.zig), refinamiento genérico (plantillas 0-1,
//! TPGRON), tablas Huffman estándar B.1-B.15 y de usuario, el decodificador
//! aritmético MQ con sus decodificadores de enteros, y los operadores de combinación.
//!
//! JBIG2 usa 1 = negro; la salida sigue la convención del filtro PDF (0 = negro),
//! así que se invierte al final.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ccitt = @import("ccitt.zig");

pub const Bitmap = struct { w: u32, h: u32, stride: usize, data: []u8 };

pub const Error = error{ OutOfMemory, InvalidData, TooLarge };

/// Depuración: imprime el tiempo de cada segmento (lo activa dbg_bilevel).
pub var prof: bool = false;
var prof_px: u64 = 0;
var prof_n: u64 = 0;
var prof_ns: u64 = 0;

/// Tope de píxeles por mapa de bits (64 MB a 1 bit por píxel; 1200 ppp en A3 cabe).
const max_pixels: u64 = 1 << 29;
/// Tope de instancias / símbolos para no colgarse con datos corruptos.
const max_count: u64 = 1 << 22;
/// Bytes leídos más allá del final tolerados antes de dar los datos por agotados.
/// Un flujo bien terminado no pide más de un par; con datos corruptos, un estado
/// con Qe diminuto puede sacar ~10^5 decisiones por byte ficticio, así que el
/// margen tiene que ser pequeño para no eternizarse.
const max_overrun: u32 = 64;

// ---------------------------------------------------------------------------
// Mapas de bits (1 = negro, filas MSB primero, bits de relleno a 0)

const Img = struct {
    w: u32 = 0,
    h: u32 = 0,
    stride: usize = 0,
    data: []u8 = &.{},

    fn init(a: Allocator, w: u32, h: u32) Error!Img {
        if (@as(u64, w) * @as(u64, h) > max_pixels) return error.TooLarge;
        const stride: usize = (@as(usize, w) + 7) / 8;
        const data = try a.alloc(u8, stride * h);
        @memset(data, 0);
        return .{ .w = w, .h = h, .stride = stride, .data = data };
    }

    inline fn row(self: *const Img, y: usize) []u8 {
        return self.data[y * self.stride ..][0..self.stride];
    }

    inline fn get(self: *const Img, x: i64, y: i64) u32 {
        if (x < 0 or y < 0 or x >= self.w or y >= self.h) return 0;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        return (self.data[uy * self.stride + (ux >> 3)] >> @intCast(7 - (ux & 7))) & 1;
    }

    inline fn set(self: *Img, x: usize, y: usize) void {
        self.data[y * self.stride + (x >> 3)] |= @as(u8, 0x80) >> @intCast(x & 7);
    }

    fn fill(self: *Img, v: u1) void {
        if (v == 0) {
            @memset(self.data, 0);
            return;
        }
        @memset(self.data, 0xff);
        self.cleanPadding();
    }

    fn cleanPadding(self: *Img) void {
        const r = self.w & 7;
        if (r == 0 or self.stride == 0) return;
        const keep: u8 = @truncate(@as(u16, 0xff) << @intCast(8 - r));
        var y: usize = 0;
        while (y < self.h) : (y += 1) self.data[y * self.stride + self.stride - 1] &= keep;
    }
};

/// 8 bits de la fila a partir del bit `off` (puede ser negativo o pasar del final: ceros).
inline fn srcByte(r: []const u8, off: i64) u8 {
    const byte = off >> 3;
    const sh: u4 = @intCast(off & 7);
    var v: u16 = 0;
    if (byte >= 0 and byte < r.len) v = @as(u16, r[@intCast(byte)]) << 8;
    if (byte + 1 >= 0 and byte + 1 < r.len) v |= r[@intCast(byte + 1)];
    return @truncate((v << sh) >> 8);
}

/// Combina `src` en `dst` con su esquina en (x, y). op: 0 OR, 1 AND, 2 XOR, 3 XNOR, 4 REPLACE.
fn compose(dst: *Img, src: *const Img, x: i64, y: i64, op: u8) void {
    const x0 = @max(x, 0);
    const x1 = @min(x + @as(i64, src.w), @as(i64, dst.w));
    const y0 = @max(y, 0);
    const y1 = @min(y + @as(i64, src.h), @as(i64, dst.h));
    if (x0 >= x1 or y0 >= y1) return;
    const bx0: usize = @intCast(x0 >> 3);
    const bx1: usize = @intCast((x1 - 1) >> 3);
    // Camino rápido: origen alineado a byte; los bytes completos se combinan de golpe.
    var nfull: usize = 0;
    if (x & 7 == 0) nfull = @intCast((x1 >> 3) - (x0 >> 3));
    const sx: usize = if (nfull > 0) @intCast((x0 - x) >> 3) else 0;
    var dy = y0;
    while (dy < y1) : (dy += 1) {
        const srow = src.row(@intCast(dy - y));
        const drow = dst.row(@intCast(dy));
        var bx = bx0;
        if (nfull > 0) {
            const d = drow[bx0..][0..nfull];
            const sr = srow[sx..][0..nfull];
            switch (op) {
                1 => for (d, sr) |*dd, ss| {
                    dd.* &= ss;
                },
                2 => for (d, sr) |*dd, ss| {
                    dd.* ^= ss;
                },
                3 => for (d, sr) |*dd, ss| {
                    dd.* = ~(dd.* ^ ss);
                },
                4 => @memcpy(d, sr),
                else => for (d, sr) |*dd, ss| {
                    dd.* |= ss;
                },
            }
            bx += nfull;
        }
        while (bx <= bx1) : (bx += 1) {
            const base: i64 = @as(i64, @intCast(bx)) * 8;
            const lo: i64 = @max(base, x0) - base;
            const hi: i64 = @min(base + 8, x1) - base;
            const mask: u8 = @truncate((@as(u16, 0xff) >> @intCast(lo)) & ~(@as(u16, 0xff) >> @intCast(hi)));
            const s = srcByte(srow, base - x);
            const d = drow[bx];
            const r: u8 = switch (op) {
                1 => d & s,
                2 => d ^ s,
                3 => ~(d ^ s),
                4 => s,
                else => d | s,
            };
            drow[bx] = (d & ~mask) | (r & mask);
        }
    }
}

// ---------------------------------------------------------------------------
// Decodificador aritmético MQ (anexo E)

const qe_table = [47][4]u16{
    .{ 0x5601, 1, 1, 1 },   .{ 0x3401, 2, 6, 0 },   .{ 0x1801, 3, 9, 0 },   .{ 0x0AC1, 4, 12, 0 },
    .{ 0x0521, 5, 29, 0 },  .{ 0x0221, 38, 33, 0 }, .{ 0x5601, 7, 6, 1 },   .{ 0x5401, 8, 14, 0 },
    .{ 0x4801, 9, 14, 0 },  .{ 0x3801, 10, 14, 0 }, .{ 0x3001, 11, 17, 0 }, .{ 0x2401, 12, 18, 0 },
    .{ 0x1C01, 13, 20, 0 }, .{ 0x1601, 29, 21, 0 }, .{ 0x5601, 15, 14, 1 }, .{ 0x5401, 16, 14, 0 },
    .{ 0x5101, 17, 15, 0 }, .{ 0x4801, 18, 16, 0 }, .{ 0x3801, 19, 17, 0 }, .{ 0x3401, 20, 18, 0 },
    .{ 0x3001, 21, 19, 0 }, .{ 0x2801, 22, 19, 0 }, .{ 0x2401, 23, 20, 0 }, .{ 0x2201, 24, 21, 0 },
    .{ 0x1C01, 25, 22, 0 }, .{ 0x1801, 26, 23, 0 }, .{ 0x1601, 27, 24, 0 }, .{ 0x1401, 28, 25, 0 },
    .{ 0x1201, 29, 26, 0 }, .{ 0x1101, 30, 27, 0 }, .{ 0x0AC1, 31, 28, 0 }, .{ 0x09C1, 32, 29, 0 },
    .{ 0x08A1, 33, 30, 0 }, .{ 0x0521, 34, 31, 0 }, .{ 0x0441, 35, 32, 0 }, .{ 0x02A1, 36, 33, 0 },
    .{ 0x0221, 37, 34, 0 }, .{ 0x0141, 38, 35, 0 }, .{ 0x0111, 39, 36, 0 }, .{ 0x0085, 40, 37, 0 },
    .{ 0x0049, 41, 38, 0 }, .{ 0x0025, 42, 39, 0 }, .{ 0x0015, 43, 40, 0 }, .{ 0x0009, 44, 41, 0 },
    .{ 0x0005, 45, 42, 0 }, .{ 0x0001, 45, 43, 0 }, .{ 0x5601, 46, 46, 0 },
};

/// Estados de contexto: (índice << 1) | MPS. Transiciones precalculadas por estado.
const MqStates = struct { qe: [94]u32, nm: [94]u8, nl: [94]u8 };
const mq_states: MqStates = blk: {
    var t: MqStates = undefined;
    for (0..94) |s| {
        const e = qe_table[s >> 1];
        const mps = s & 1;
        t.qe[s] = e[0];
        t.nm[s] = @intCast((e[1] << 1) | mps);
        t.nl[s] = @intCast((e[2] << 1) | (mps ^ e[3]));
    }
    break :blk t;
};

const Mq = struct {
    data: []const u8,
    bp: usize = 0,
    a: u32 = 0,
    c: u32 = 0,
    ct: u32 = 0,
    over: u32 = 0,

    fn init(data: []const u8) Mq {
        var m = Mq{ .data = data };
        m.c = m.byteAt(0) << 16;
        m.byteIn();
        m.c <<= 7;
        m.ct -%= 7;
        m.a = 0x8000;
        return m;
    }

    inline fn byteAt(self: *Mq, i: usize) u32 {
        if (i < self.data.len) return self.data[i];
        self.over +|= 1;
        return 0xff;
    }

    inline fn byteIn(self: *Mq) void {
        if (self.byteAt(self.bp) == 0xff) {
            if (self.byteAt(self.bp + 1) > 0x8f) {
                self.c +%= 0xff00;
                self.ct = 8;
            } else {
                self.bp += 1;
                self.c +%= self.byteAt(self.bp) << 9;
                self.ct = 7;
            }
        } else {
            self.bp += 1;
            self.c +%= self.byteAt(self.bp) << 8;
            self.ct = 8;
        }
    }

    /// Renormalización: desplaza de una vez todo lo que permitan los bits disponibles.
    inline fn renorm(self: *Mq) void {
        var n: u32 = @clz(self.a) -% 16;
        if (n > 16) n = 1; // a == 0 solo con datos corruptos
        while (n > 0) {
            if (self.ct == 0) self.byteIn();
            const k: u5 = @intCast(@min(n, self.ct));
            self.a <<= k;
            self.c <<= k;
            self.ct -= k;
            n -= k;
        }
    }

    inline fn bit(self: *Mq, cx: *u8) u32 {
        const s = cx.*;
        const qe = mq_states.qe[s];
        const mps: u32 = s & 1;
        self.a -= qe;
        if ((self.c >> 16) < qe) {
            var d: u32 = undefined;
            if (self.a < qe) {
                d = mps;
                cx.* = mq_states.nm[s];
            } else {
                d = mps ^ 1;
                cx.* = mq_states.nl[s];
            }
            self.a = qe;
            self.renorm();
            return d;
        }
        self.c -= qe << 16;
        if (self.a & 0x8000 != 0) return mps;
        var d: u32 = undefined;
        if (self.a < qe) {
            d = mps ^ 1;
            cx.* = mq_states.nl[s];
        } else {
            d = mps;
            cx.* = mq_states.nm[s];
        }
        self.renorm();
        return d;
    }

    inline fn exhausted(self: *const Mq) bool {
        return self.over > max_overrun;
    }
};

/// Decodificador de enteros IAx (anexo A.2). null = OOB.
const IntDec = struct {
    cx: [512]u8 = [_]u8{0} ** 512,

    inline fn b(self: *IntDec, mq: *Mq, prev: *u32) u32 {
        const d = mq.bit(&self.cx[prev.*]);
        prev.* = if (prev.* < 256) (prev.* << 1) | d else (((prev.* << 1) | d) & 511) | 256;
        return d;
    }

    fn decode(self: *IntDec, mq: *Mq) ?i64 {
        var prev: u32 = 1;
        const s = self.b(mq, &prev);
        var nbits: u6 = undefined;
        var off: i64 = undefined;
        if (self.b(mq, &prev) == 0) {
            nbits = 2;
            off = 0;
        } else if (self.b(mq, &prev) == 0) {
            nbits = 4;
            off = 4;
        } else if (self.b(mq, &prev) == 0) {
            nbits = 6;
            off = 20;
        } else if (self.b(mq, &prev) == 0) {
            nbits = 8;
            off = 84;
        } else if (self.b(mq, &prev) == 0) {
            nbits = 12;
            off = 340;
        } else {
            nbits = 32;
            off = 4436;
        }
        var v: i64 = 0;
        var i: u6 = 0;
        while (i < nbits) : (i += 1) v = (v << 1) | self.b(mq, &prev);
        v += off;
        if (s == 1) {
            if (v == 0) return null;
            return -v;
        }
        return v;
    }
};

/// Decodificador IAID de longitud fija.
const IdDec = struct {
    len: u5,
    cx: []u8,

    fn init(a: Allocator, len: u5) Error!IdDec {
        const cx = try a.alloc(u8, @as(usize, 2) << len);
        @memset(cx, 0);
        return .{ .len = len, .cx = cx };
    }

    fn decode(self: *IdDec, mq: *Mq) u32 {
        var prev: u32 = 1;
        var i: u5 = 0;
        while (i < self.len) : (i += 1) prev = (prev << 1) | mq.bit(&self.cx[prev]);
        return prev - (@as(u32, 1) << self.len);
    }
};

fn codeLen(n: u64) u5 {
    var l: u6 = 0;
    while (l < 31 and (@as(u64, 1) << l) < n) l += 1;
    return @intCast(l);
}

// ---------------------------------------------------------------------------
// Huffman (anexo B)

const HBits = struct {
    data: []const u8,
    pos: usize = 0, // en bits

    inline fn bit(self: *HBits) u32 {
        const byte = self.pos >> 3;
        const sh: u3 = @intCast(7 - (self.pos & 7));
        self.pos += 1;
        if (byte >= self.data.len) return 0;
        return (self.data[byte] >> sh) & 1;
    }

    fn bits(self: *HBits, n: u6) u32 {
        var v: u64 = 0;
        var i: u6 = 0;
        while (i < n) : (i += 1) v = (v << 1) | self.bit();
        return @truncate(v);
    }

    fn alignByte(self: *HBits) void {
        self.pos = (self.pos + 7) & ~@as(usize, 7);
    }

    fn bytePos(self: *const HBits) usize {
        return (self.pos + 7) >> 3;
    }

    fn exhausted(self: *const HBits) bool {
        return self.pos > self.data.len * 8 + 8 * max_overrun;
    }
};

const LineKind = enum(u2) { normal, lower, upper, oob };
const HLine = struct { plen: u8, rlen: u8, low: i64, kind: LineKind = .normal };

const HTable = struct {
    first: [34]u64 = [_]u64{0} ** 34,
    count: [34]u32 = [_]u32{0} ** 34,
    start: [34]u32 = [_]u32{0} ** 34,
    sorted: []HLine = &.{},

    /// Asignación canónica de B.3: por longitud de prefijo, en el orden de las líneas.
    fn build(a: Allocator, lines: []const HLine) Error!HTable {
        var t = HTable{};
        for (lines) |l| {
            if (l.plen > 32) return error.InvalidData;
            if (l.plen > 0) t.count[l.plen] += 1;
        }
        var off: u32 = 0;
        var len: usize = 1;
        while (len <= 32) : (len += 1) {
            t.first[len] = (t.first[len - 1] + (if (len == 1) 0 else t.count[len - 1])) << 1;
            t.start[len] = off;
            off += t.count[len];
        }
        const sorted = try a.alloc(HLine, off);
        var fill = t.start;
        for (lines) |l| {
            if (l.plen == 0) continue;
            sorted[fill[l.plen]] = l;
            fill[l.plen] += 1;
        }
        t.sorted = sorted;
        return t;
    }

    /// Devuelve null para OOB.
    fn decode(self: *const HTable, br: *HBits) Error!?i64 {
        var code: u64 = 0;
        var len: usize = 1;
        while (len <= 32) : (len += 1) {
            code = (code << 1) | br.bit();
            const n = self.count[len];
            if (n != 0 and code >= self.first[len] and code - self.first[len] < n) {
                const l = self.sorted[self.start[len] + @as(usize, @intCast(code - self.first[len]))];
                return switch (l.kind) {
                    .oob => null,
                    .normal => l.low + @as(i64, br.bits(@intCast(@min(l.rlen, 32)))),
                    .lower => l.low - @as(i64, br.bits(32)),
                    .upper => l.low + @as(i64, br.bits(32)),
                };
            }
        }
        return error.InvalidData;
    }
};

fn L(p: u8, r: u8, low: i64) HLine {
    return .{ .plen = p, .rlen = r, .low = low };
}
fn Lo(p: u8, low: i64) HLine {
    return .{ .plen = p, .rlen = 32, .low = low, .kind = .lower };
}
fn Up(p: u8, low: i64) HLine {
    return .{ .plen = p, .rlen = 32, .low = low, .kind = .upper };
}
fn Oob(p: u8) HLine {
    return .{ .plen = p, .rlen = 0, .low = 0, .kind = .oob };
}

/// Tablas estándar B.1 .. B.15 (índice 0 = B.1).
const std_lines = [15][]const HLine{
    &.{ L(1, 4, 0), L(2, 8, 16), L(3, 16, 272), Up(3, 65808) },
    &.{ L(1, 0, 0), L(2, 0, 1), L(3, 0, 2), L(4, 3, 3), L(5, 6, 11), Up(6, 75), Oob(6) },
    &.{ L(8, 8, -256), L(1, 0, 0), L(2, 0, 1), L(3, 0, 2), L(4, 3, 3), L(5, 6, 11), Lo(8, -257), Up(7, 75), Oob(6) },
    &.{ L(1, 0, 1), L(2, 0, 2), L(3, 0, 3), L(4, 3, 4), L(5, 6, 12), Up(5, 76) },
    &.{ L(7, 8, -255), L(1, 0, 1), L(2, 0, 2), L(3, 0, 3), L(4, 3, 4), L(5, 6, 12), Lo(7, -256), Up(6, 76) },
    &.{
        L(5, 10, -2048), L(4, 9, -1024), L(4, 8, -512), L(4, 7, -256), L(5, 6, -128), L(5, 5, -64), L(4, 5, -32),
        L(2, 7, 0),      L(3, 7, 128),   L(3, 8, 256),  L(4, 9, 512),  L(4, 10, 1024), Lo(6, -2049), Up(6, 2048),
    },
    &.{
        L(4, 9, -1024), L(3, 8, -512), L(4, 7, -256), L(5, 6, -128), L(5, 5, -64), L(4, 5, -32), L(4, 5, 0),
        L(5, 5, 32),    L(5, 6, 64),   L(4, 7, 128),  L(3, 8, 256),  L(3, 9, 512), L(3, 10, 1024), Lo(5, -1025),
        Up(5, 2048),
    },
    &.{
        L(8, 3, -15), L(9, 1, -7),  L(8, 1, -5),  L(9, 0, -3),  L(7, 0, -2),  L(4, 0, -1),  L(2, 1, 0),
        L(5, 0, 2),   L(6, 0, 3),   L(3, 4, 4),   L(6, 1, 20),  L(4, 4, 22),  L(4, 5, 38),  L(5, 6, 70),
        L(5, 7, 134), L(6, 7, 262), L(7, 8, 390), L(6, 10, 646), Lo(9, -16), Up(9, 1670), Oob(2),
    },
    &.{
        L(8, 4, -31), L(9, 2, -15), L(8, 2, -11), L(9, 1, -7),  L(7, 1, -5),  L(4, 1, -3),  L(3, 1, -1),
        L(3, 1, 1),   L(5, 1, 3),   L(6, 1, 5),   L(3, 5, 7),   L(6, 2, 39),  L(4, 5, 43),  L(4, 6, 75),
        L(5, 7, 139), L(5, 8, 267), L(6, 8, 523), L(7, 9, 779), L(6, 11, 1291), Lo(9, -32), Up(9, 3339),
        Oob(2),
    },
    &.{
        L(7, 4, -21), L(8, 0, -5),  L(7, 0, -4),  L(5, 0, -3),  L(2, 2, -2),  L(5, 0, 2),    L(6, 0, 3),
        L(7, 0, 4),   L(8, 0, 5),   L(2, 6, 6),   L(5, 5, 70),  L(6, 5, 102), L(6, 6, 134),  L(6, 7, 198),
        L(6, 8, 326), L(6, 9, 582), L(6, 10, 1094), L(7, 11, 2118), Lo(8, -22), Up(8, 4166), Oob(2),
    },
    &.{
        L(1, 0, 1), L(2, 1, 2), L(4, 0, 4),  L(4, 1, 5),  L(5, 1, 7),  L(5, 2, 9),  L(6, 2, 13),
        L(7, 2, 17), L(7, 3, 21), L(7, 4, 29), L(7, 5, 45), L(7, 6, 77), Up(7, 141),
    },
    &.{
        L(1, 0, 1), L(2, 0, 2), L(3, 1, 3),  L(5, 0, 5),  L(5, 1, 6),  L(6, 1, 8),  L(7, 0, 10),
        L(7, 1, 11), L(7, 2, 13), L(7, 3, 17), L(7, 4, 25), L(8, 5, 41), Up(8, 73),
    },
    &.{
        L(1, 0, 1), L(3, 0, 2), L(4, 0, 3),  L(5, 0, 4),  L(4, 1, 5),  L(3, 3, 7),  L(6, 1, 15),
        L(6, 2, 17), L(6, 3, 21), L(6, 4, 29), L(6, 5, 45), L(7, 6, 77), Up(7, 141),
    },
    &.{ L(3, 0, -2), L(3, 0, -1), L(1, 0, 0), L(3, 0, 1), L(3, 0, 2) },
    &.{
        L(7, 4, -24), L(6, 2, -8), L(5, 1, -4), L(4, 0, -2), L(3, 0, -1), L(1, 0, 0), L(3, 0, 1),
        L(4, 0, 2),   L(5, 1, 3),  L(6, 2, 5),  L(7, 4, 9),  Lo(7, -25),  Up(7, 25),
    },
};

/// Tabla de usuario (segmento de tablas, 7.4.13).
fn parseUserTable(a: Allocator, d: []const u8) Error!HTable {
    if (d.len < 9) return error.InvalidData;
    const flags = d[0];
    const htoob = flags & 1 != 0;
    const htps: u6 = @intCast(((flags >> 1) & 7) + 1);
    const htrs: u6 = @intCast(((flags >> 4) & 7) + 1);
    const low: i64 = std.mem.readInt(i32, d[1..5], .big);
    const high: i64 = std.mem.readInt(i32, d[5..9], .big);
    var br = HBits{ .data = d[9..] };
    var lines: std.ArrayList(HLine) = .empty;
    var cur = low;
    while (cur < high) {
        if (br.pos > br.data.len * 8 or lines.items.len > 1 << 16) return error.InvalidData;
        const pl: u8 = @intCast(br.bits(htps));
        const rl: u8 = @intCast(br.bits(htrs));
        if (rl > 32) return error.InvalidData;
        try lines.append(a, L(pl, rl, cur));
        cur += @as(i64, 1) << @intCast(rl);
    }
    try lines.append(a, Lo(@intCast(br.bits(htps)), low - 1));
    try lines.append(a, Up(@intCast(br.bits(htps)), high));
    if (htoob) try lines.append(a, Oob(@intCast(br.bits(htps))));
    return HTable.build(a, lines.items);
}

// ---------------------------------------------------------------------------
// Región genérica (6.2)

const tpgd_ctx = [4]u32{ 0x9B25, 0x0795, 0x00E5, 0x0195 };
const nominal_at = [4][8]i32{
    .{ 3, -1, -3, -1, 2, -2, -2, -2 },
    .{ 3, -1, 0, 0, 0, 0, 0, 0 },
    .{ 2, -1, 0, 0, 0, 0, 0, 0 },
    .{ 2, -1, 0, 0, 0, 0, 0, 0 },
};

fn ctxSize(tmpl: u2) usize {
    return switch (tmpl) {
        0 => 1 << 16,
        1 => 1 << 13,
        else => 1 << 10,
    };
}

inline fn rowBit(r: []const u8, x: usize) u32 {
    const byte = x >> 3;
    if (byte >= r.len) return 0;
    return (r[byte] >> @intCast(7 - (x & 7))) & 1;
}

/// Camino rápido con los píxeles AT nominales: el contexto se mantiene con
/// ventanas deslizantes por fila (y-2, y-1, y) en lugar de recalcularlo.
fn genericFast(comptime T: u2, img: *Img, mq0: *Mq, cx: []u8, tpgdon: bool, zero: []const u8) void {
    // n0: bits de la fila actual; n1/sh1/l1: ventana de la fila y-1 (anchura, posición
    // en el contexto y adelanto); n2/sh2/l2: ventana de la fila y-2.
    const P = switch (T) {
        0 => [_]u5{ 4, 7, 4, 4, 5, 11, 3 },
        1 => [_]u5{ 3, 6, 3, 4, 4, 9, 3 },
        2 => [_]u5{ 2, 5, 2, 3, 3, 7, 2 },
        3 => [_]u5{ 4, 6, 4, 3, 0, 0, 0 },
    };
    const n0 = P[0];
    const m0: u32 = (1 << n0) - 1;
    const m1: u32 = (1 << P[1]) - 1;
    const sh1 = P[2];
    const l1 = P[3];
    const m2: u32 = (1 << P[4]) - 1;
    const sh2 = P[5];
    const l2 = P[6];
    const has2 = P[4] != 0;
    // Copia local del decodificador: así sus registros no se recargan tras cada
    // escritura en la tabla de contextos.
    var mq = mq0.*;
    defer mq0.* = mq;
    const w: usize = img.w;
    const nfull = w >> 3;
    const rem = w & 7;
    var ltp: u32 = 0;
    var y: usize = 0;
    while (y < img.h) : (y += 1) {
        const r = img.row(y);
        if (tpgdon) {
            ltp ^= mq.bit(&cx[tpgd_ctx[T]]);
            if (ltp != 0) {
                if (y > 0) @memcpy(r, img.row(y - 1));
                continue;
            }
        }
        if (mq.exhausted()) return;
        const r1: []const u8 = if (y >= 1) img.row(y - 1) else zero;
        const r2: []const u8 = if (y >= 2) img.row(y - 2) else zero;
        var w0: u32 = 0;
        var w1: u32 = 0;
        var w2: u32 = 0;
        var i: usize = 0;
        while (i < l1) : (i += 1) w1 = (w1 << 1) | rowBit(r1, i);
        if (has2) {
            i = 0;
            while (i < l2) : (i += 1) w2 = (w2 << 1) | rowBit(r2, i);
        }
        var bx: usize = 0;
        while (bx < nfull) : (bx += 1) {
            // 16 bits de las filas de arriba: el bit 15 es el píxel 8*bx
            const v1: u32 = (@as(u32, r1[bx]) << 8) | (if (bx + 1 < r1.len) r1[bx + 1] else 0);
            const v2: u32 = if (has2) (@as(u32, r2[bx]) << 8) | (if (bx + 1 < r2.len) r2[bx + 1] else 0) else 0;
            var acc: u32 = 0;
            inline for (0..8) |k| {
                const ctx = (w2 << sh2) | (w1 << sh1) | w0;
                const b = mq.bit(&cx[ctx]);
                w0 = ((w0 << 1) | b) & m0;
                acc = (acc << 1) | b;
                w1 = ((w1 << 1) | ((v1 >> (15 - l1 - k)) & 1)) & m1;
                if (has2) w2 = ((w2 << 1) | ((v2 >> (15 - l2 - k)) & 1)) & m2;
            }
            r[bx] = @truncate(acc);
        }
        if (rem != 0) {
            var acc: u32 = 0;
            var x: usize = nfull * 8;
            while (x < w) : (x += 1) {
                const ctx = (w2 << sh2) | (w1 << sh1) | w0;
                const b = mq.bit(&cx[ctx]);
                w0 = ((w0 << 1) | b) & m0;
                acc = (acc << 1) | b;
                w1 = ((w1 << 1) | rowBit(r1, x + l1)) & m1;
                if (has2) w2 = ((w2 << 1) | rowBit(r2, x + l2)) & m2;
            }
            r[nfull] = @truncate(acc << @intCast(8 - rem));
        }
    }
}

inline fn px(g: *const Img, x: i64, y: i64) u32 {
    return g.get(x, y);
}

fn ctxSlow(g: *const Img, x: i64, y: i64, tmpl: u2, at: [8]i32) u32 {
    return switch (tmpl) {
        0 => px(g, x - 1, y) | px(g, x - 2, y) << 1 | px(g, x - 3, y) << 2 | px(g, x - 4, y) << 3 |
            px(g, x + at[0], y + at[1]) << 4 | px(g, x + 2, y - 1) << 5 | px(g, x + 1, y - 1) << 6 |
            px(g, x, y - 1) << 7 | px(g, x - 1, y - 1) << 8 | px(g, x - 2, y - 1) << 9 |
            px(g, x + at[2], y + at[3]) << 10 | px(g, x + at[4], y + at[5]) << 11 |
            px(g, x + 1, y - 2) << 12 | px(g, x, y - 2) << 13 | px(g, x - 1, y - 2) << 14 |
            px(g, x + at[6], y + at[7]) << 15,
        1 => px(g, x - 1, y) | px(g, x - 2, y) << 1 | px(g, x - 3, y) << 2 | px(g, x + at[0], y + at[1]) << 3 |
            px(g, x + 2, y - 1) << 4 | px(g, x + 1, y - 1) << 5 | px(g, x, y - 1) << 6 |
            px(g, x - 1, y - 1) << 7 | px(g, x - 2, y - 1) << 8 | px(g, x + 2, y - 2) << 9 |
            px(g, x + 1, y - 2) << 10 | px(g, x, y - 2) << 11 | px(g, x - 1, y - 2) << 12,
        2 => px(g, x - 1, y) | px(g, x - 2, y) << 1 | px(g, x + at[0], y + at[1]) << 2 |
            px(g, x + 1, y - 1) << 3 | px(g, x, y - 1) << 4 | px(g, x - 1, y - 1) << 5 |
            px(g, x - 2, y - 1) << 6 | px(g, x + 1, y - 2) << 7 | px(g, x, y - 2) << 8 |
            px(g, x - 1, y - 2) << 9,
        3 => px(g, x - 1, y) | px(g, x - 2, y) << 1 | px(g, x - 3, y) << 2 | px(g, x - 4, y) << 3 |
            px(g, x + at[0], y + at[1]) << 4 | px(g, x + 1, y - 1) << 5 | px(g, x, y - 1) << 6 |
            px(g, x - 1, y - 1) << 7 | px(g, x - 2, y - 1) << 8 | px(g, x - 3, y - 1) << 9,
    };
}

const GenericParams = struct {
    w: u32,
    h: u32,
    tmpl: u2,
    tpgdon: bool = false,
    at: [8]i32,
    skip: ?*const Img = null,
};

/// Decodificación genérica aritmética. `cx` debe tener ctxSize(tmpl) entradas.
fn genericArith(a: Allocator, mq: *Mq, cx: []u8, p: GenericParams) Error!Img {
    var img = try Img.init(a, p.w, p.h);
    if (p.w == 0 or p.h == 0) return img;
    var nominal = true;
    const nat: usize = if (p.tmpl == 0) 8 else 2;
    for (0..nat) |i| {
        if (p.at[i] != nominal_at[p.tmpl][i]) nominal = false;
    }
    if (nominal and p.skip == null) {
        const zero = try a.alloc(u8, img.stride);
        @memset(zero, 0);
        switch (p.tmpl) {
            0 => genericFast(0, &img, mq, cx, p.tpgdon, zero),
            1 => genericFast(1, &img, mq, cx, p.tpgdon, zero),
            2 => genericFast(2, &img, mq, cx, p.tpgdon, zero),
            3 => genericFast(3, &img, mq, cx, p.tpgdon, zero),
        }
        return img;
    }
    var ltp: u32 = 0;
    var y: usize = 0;
    while (y < p.h) : (y += 1) {
        if (p.tpgdon) {
            ltp ^= mq.bit(&cx[tpgd_ctx[p.tmpl]]);
            if (ltp != 0) {
                if (y > 0) @memcpy(img.row(y), img.row(y - 1));
                continue;
            }
        }
        if (mq.exhausted()) break;
        var x: usize = 0;
        while (x < p.w) : (x += 1) {
            if (p.skip) |s| {
                if (s.get(@intCast(x), @intCast(y)) != 0) continue;
            }
            const ctx = ctxSlow(&img, @intCast(x), @intCast(y), p.tmpl, p.at);
            if (mq.bit(&cx[ctx]) != 0) img.set(x, y);
        }
    }
    return img;
}

/// Decodificación genérica MMR a partir de `data[off.*..]`; avanza `off` a lo consumido.
fn genericMmr(a: Allocator, data: []const u8, off: *usize, w: u32, h: u32) Error!Img {
    var img = try Img.init(a, w, h);
    if (w == 0 or h == 0 or off.* >= data.len) return img;
    var g4 = ccitt.G4.init(a, data[off.*..], w) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return img,
    };
    defer g4.deinit();
    var y: usize = 0;
    while (y < h) : (y += 1) {
        if (!g4.row(img.row(y))) break;
    }
    g4.skipEofb();
    off.* += g4.consumedBytes();
    return img;
}

// ---------------------------------------------------------------------------
// Refinamiento genérico (6.3)

const RefineParams = struct {
    w: u32,
    h: u32,
    tmpl: u1,
    ref: *const Img,
    dx: i64,
    dy: i64,
    tpgron: bool = false,
    at: [4]i8 = .{ -1, -1, -1, -1 },
};

fn refineArith(a: Allocator, mq: *Mq, cx: []u8, p: RefineParams) Error!Img {
    var img = try Img.init(a, p.w, p.h);
    const r = p.ref;
    var ltp: u32 = 0;
    var y: i64 = 0;
    while (y < p.h) : (y += 1) {
        // SLTP comparte contexto con la vecindad en la que solo está a 1 el píxel
        // central de la referencia; con la numeración de bits de abajo eso es 0x100
        // (plantilla 0) y 0x80 (plantilla 1). Comprobado contra pdfium.
        if (p.tpgron) ltp ^= mq.bit(&cx[if (p.tmpl == 0) 0x0100 else 0x0080]);
        if (mq.exhausted()) break;
        var x: i64 = 0;
        while (x < p.w) : (x += 1) {
            const rx = x - p.dx;
            const ry = y - p.dy;
            if (ltp != 0) {
                const v = r.get(rx, ry);
                var uniform = true;
                var j: i64 = -1;
                outer: while (j <= 1) : (j += 1) {
                    var i: i64 = -1;
                    while (i <= 1) : (i += 1) {
                        if (r.get(rx + i, ry + j) != v) {
                            uniform = false;
                            break :outer;
                        }
                    }
                }
                if (uniform) {
                    if (v != 0) img.set(@intCast(x), @intCast(y));
                    continue;
                }
            }
            const ctx: u32 = if (p.tmpl == 0)
                px(&img, x - 1, y) | px(&img, x + 1, y - 1) << 1 | px(&img, x, y - 1) << 2 |
                    px(&img, x + p.at[0], y + p.at[1]) << 3 |
                    px(r, rx + 1, ry + 1) << 4 | px(r, rx, ry + 1) << 5 | px(r, rx - 1, ry + 1) << 6 |
                    px(r, rx + 1, ry) << 7 | px(r, rx, ry) << 8 | px(r, rx - 1, ry) << 9 |
                    px(r, rx + 1, ry - 1) << 10 | px(r, rx, ry - 1) << 11 |
                    px(r, rx + p.at[2], ry + p.at[3]) << 12
            else
                px(&img, x - 1, y) | px(&img, x + 1, y - 1) << 1 | px(&img, x, y - 1) << 2 |
                    px(&img, x - 1, y - 1) << 3 |
                    px(r, rx + 1, ry + 1) << 4 | px(r, rx, ry + 1) << 5 | px(r, rx + 1, ry) << 6 |
                    px(r, rx, ry) << 7 | px(r, rx - 1, ry) << 8 | px(r, rx, ry - 1) << 9;
            if (mq.bit(&cx[ctx]) != 0) img.set(@intCast(x), @intCast(y));
        }
    }
    return img;
}

// ---------------------------------------------------------------------------
// Región de texto (6.4)

const TextArith = struct {
    iadt: IntDec = .{},
    iafs: IntDec = .{},
    iads: IntDec = .{},
    iait: IntDec = .{},
    iari: IntDec = .{},
    iardw: IntDec = .{},
    iardh: IntDec = .{},
    iardx: IntDec = .{},
    iardy: IntDec = .{},
    iaid: IdDec,
};

const TextTables = struct {
    fs: *const HTable,
    ds: *const HTable,
    dt: *const HTable,
    rdw: *const HTable,
    rdh: *const HTable,
    rdx: *const HTable,
    rdy: *const HTable,
    rsize: *const HTable,
    /// null: códigos de símbolo de longitud fija `codelen` (agregados en diccionarios Huffman)
    syms: ?*const HTable,
};

const TextParams = struct {
    w: u32,
    h: u32,
    ninst: u64,
    strips: u32 = 1,
    logstrips: u6 = 0,
    syms: []const Img,
    codelen: u5,
    defpixel: u1 = 0,
    combop: u8 = 0,
    transposed: bool = false,
    refcorner: u2 = 1, // 0 abajo-izq, 1 arriba-izq, 2 abajo-der, 3 arriba-der
    dsoffset: i64 = 0,
    refine: bool = false,
    rtmpl: u1 = 0,
    rat: [4]i8 = .{ -1, -1, -1, -1 },
};

const TextCoder = union(enum) {
    arith: struct { mq: *Mq, d: *TextArith },
    huff: struct { br: *HBits, t: *const TextTables },
};

fn textRegion(a: Allocator, p: *const TextParams, coder: TextCoder, grcx: []u8) Error!Img {
    var img = try Img.init(a, p.w, p.h);
    if (p.defpixel != 0) img.fill(1);
    textRegionInto(a, p, coder, grcx, &img) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {}, // datos dañados: queda lo decodificado hasta ahí
    };
    return img;
}

fn textRegionInto(a: Allocator, p: *const TextParams, coder: TextCoder, grcx: []u8, img: *Img) Error!void {
    const ninst = @min(p.ninst, max_count);
    // Presupuesto de trabajo de composición (bytes tocados): con datos corruptos
    // podrían pedirse millones de instancias grandes.
    var work: u64 = 0;
    const budget: u64 = 16 * @as(u64, img.data.len) + (1 << 24);

    const S = struct {
        fn dec(c: TextCoder, comptime which: []const u8) Error!?i64 {
            switch (c) {
                .arith => |ar| return @field(ar.d, "ia" ++ which).decode(ar.mq),
                .huff => |hu| return @field(hu.t, which).decode(hu.br),
            }
        }
        fn need(v: ?i64) Error!i64 {
            return v orelse error.InvalidData;
        }
        fn gone(c: TextCoder) bool {
            return switch (c) {
                .arith => |ar| ar.mq.exhausted(),
                .huff => |hu| hu.br.exhausted(),
            };
        }
    };

    var stript: i64 = try S.need(try S.dec(coder, "dt"));
    stript *= -@as(i64, p.strips);
    var firsts: i64 = 0;
    var n: u64 = 0;
    while (n < ninst) {
        if (S.gone(coder)) return error.InvalidData;
        const dt = try S.need(try S.dec(coder, "dt"));
        stript += dt * p.strips;
        var first = true;
        var curs: i64 = 0;
        // La franja termina con OOB, que se lee también tras la última instancia
        // (importa en los agregados, donde el flujo continúa después).
        while (true) {
            if (first) {
                const dfs = try S.need(try S.dec(coder, "fs"));
                firsts += dfs;
                curs = firsts;
                first = false;
            } else {
                const ids = (try S.dec(coder, "ds")) orelse break;
                if (n >= ninst) return; // más instancias de las anunciadas
                curs += ids + p.dsoffset;
            }
            if (S.gone(coder)) return error.InvalidData;
            var curt: i64 = 0;
            if (p.strips != 1) {
                curt = switch (coder) {
                    .arith => |ar| try S.need(ar.d.iait.decode(ar.mq)),
                    .huff => |hu| hu.br.bits(p.logstrips),
                };
            }
            const t = stript + curt;
            const id: u64 = switch (coder) {
                .arith => |ar| ar.d.iaid.decode(ar.mq),
                .huff => |hu| if (hu.t.syms) |st| @intCast(@max(0, try S.need(try st.decode(hu.br)))) else hu.br.bits(p.codelen),
            };
            var ri: i64 = 0;
            if (p.refine) {
                ri = switch (coder) {
                    .arith => |ar| try S.need(ar.d.iari.decode(ar.mq)),
                    .huff => |hu| hu.br.bit(),
                };
            }
            var ib: Img = undefined;
            const have = id < p.syms.len;
            if (ri != 0) {
                const rdw = try S.need(try S.dec(coder, "rdw"));
                const rdh = try S.need(try S.dec(coder, "rdh"));
                const rdx = try S.need(try S.dec(coder, "rdx"));
                const rdy = try S.need(try S.dec(coder, "rdy"));
                if (!have) return error.InvalidData;
                const ibo = &p.syms[@intCast(id)];
                const nw = @as(i64, ibo.w) + rdw;
                const nh = @as(i64, ibo.h) + rdh;
                if (nw < 0 or nh < 0 or nw > 1 << 20 or nh > 1 << 20) return error.InvalidData;
                const rp = RefineParams{
                    .w = @intCast(nw),
                    .h = @intCast(nh),
                    .tmpl = p.rtmpl,
                    .ref = ibo,
                    .dx = @divFloor(rdw, 2) + rdx,
                    .dy = @divFloor(rdh, 2) + rdy,
                    .at = p.rat,
                };
                switch (coder) {
                    .arith => |ar| ib = try refineArith(a, ar.mq, grcx, rp),
                    .huff => |hu| {
                        const bmsize = try S.need(try hu.t.rsize.decode(hu.br));
                        hu.br.alignByte();
                        const start = hu.br.pos >> 3;
                        if (bmsize < 0 or start > hu.br.data.len) return error.InvalidData;
                        const end = @min(hu.br.data.len, start + @as(usize, @intCast(@min(bmsize, 1 << 30))));
                        var sub = Mq.init(hu.br.data[start..end]);
                        ib = try refineArith(a, &sub, grcx, rp);
                        hu.br.pos = (start + @as(usize, @intCast(@min(bmsize, 1 << 30)))) * 8;
                    },
                }
            } else {
                if (!have) return error.InvalidData;
                ib = p.syms[@intCast(id)];
            }
            const wi: i64 = ib.w;
            const hi: i64 = ib.h;
            if (!p.transposed and (p.refcorner == 2 or p.refcorner == 3)) curs += wi - 1;
            if (p.transposed and (p.refcorner == 0 or p.refcorner == 2)) curs += hi - 1;
            const s = curs;
            var x: i64 = undefined;
            var y: i64 = undefined;
            if (!p.transposed) {
                switch (p.refcorner) {
                    1 => {
                        x = s;
                        y = t;
                    },
                    3 => {
                        x = s - wi + 1;
                        y = t;
                    },
                    0 => {
                        x = s;
                        y = t - hi + 1;
                    },
                    2 => {
                        x = s - wi + 1;
                        y = t - hi + 1;
                    },
                }
            } else {
                switch (p.refcorner) {
                    1 => {
                        x = t;
                        y = s;
                    },
                    3 => {
                        x = t - wi + 1;
                        y = s;
                    },
                    0 => {
                        x = t;
                        y = s - hi + 1;
                    },
                    2 => {
                        x = t - wi + 1;
                        y = s - hi + 1;
                    },
                }
            }
            work += @as(u64, ib.h) * (ib.stride + 1);
            if (work > budget) return;
            compose(img, &ib, x, y, p.combop);
            if (!p.transposed and (p.refcorner == 1 or p.refcorner == 0)) curs += wi - 1;
            if (p.transposed and (p.refcorner == 1 or p.refcorner == 3)) curs += hi - 1;
            n += 1;
        }
    }
}

// ---------------------------------------------------------------------------
// Segmentos

const RegionInfo = struct { w: u32, h: u32, x: i64, y: i64, op: u8 };

const Reader = struct {
    d: []const u8,
    pos: usize = 0,

    fn u8_(self: *Reader) Error!u8 {
        if (self.pos >= self.d.len) return error.InvalidData;
        self.pos += 1;
        return self.d[self.pos - 1];
    }
    fn i8_(self: *Reader) Error!i8 {
        return @bitCast(try self.u8_());
    }
    fn u16_(self: *Reader) Error!u16 {
        if (self.pos + 2 > self.d.len) return error.InvalidData;
        self.pos += 2;
        return std.mem.readInt(u16, self.d[self.pos - 2 ..][0..2], .big);
    }
    fn u32_(self: *Reader) Error!u32 {
        if (self.pos + 4 > self.d.len) return error.InvalidData;
        self.pos += 4;
        return std.mem.readInt(u32, self.d[self.pos - 4 ..][0..4], .big);
    }
    fn i32_(self: *Reader) Error!i32 {
        return @bitCast(try self.u32_());
    }
    fn rest(self: *const Reader) []const u8 {
        return self.d[@min(self.pos, self.d.len)..];
    }
    fn region(self: *Reader) Error!RegionInfo {
        const w = try self.u32_();
        const h = try self.u32_();
        const x = try self.i32_();
        const y = try self.i32_();
        const f = try self.u8_();
        return .{ .w = w, .h = h, .x = x, .y = y, .op = f & 7 };
    }
};

const Seg = struct {
    num: u32,
    typ: u8,
    refs: []u32,
    data: []const u8,
    /// Altura indicada al final de una región genérica de longitud desconocida.
    rows_override: ?u32 = null,
    // resultados
    syms: ?[]Img = null,
    pats: ?[]Img = null,
    table: ?HTable = null,
    region: ?Img = null,
    gbcx: ?[]u8 = null,
    grcx: ?[]u8 = null,
};

const Doc = struct {
    a: Allocator,
    segs: std.ArrayList(Seg) = .empty,
    page: ?Img = null,
    page_unknown_h: bool = false,
    page_used_h: u32 = 0,
    page_final_h: ?u32 = null,
    defpixel: u1 = 0,
    ended: bool = false,
    std_cache: [15]?*const HTable = [_]?*const HTable{null} ** 15,

    fn find(self: *Doc, num: u32) ?*Seg {
        var i = self.segs.items.len;
        while (i > 0) {
            i -= 1;
            if (self.segs.items[i].num == num) return &self.segs.items[i];
        }
        return null;
    }

    // --- lectura de cabeceras ---

    fn parseHeader(self: *Doc, r: *Reader) Error!Seg {
        const num = try r.u32_();
        const flags = try r.u8_();
        const typ = flags & 63;
        const b0 = try r.u8_();
        var count: u32 = b0 >> 5;
        if (count == 7) {
            r.pos -= 1;
            const v = try r.u32_();
            count = v & 0x1fffffff;
            const skip = (@as(usize, count) + 8) / 8;
            if (r.pos + skip > r.d.len) return error.InvalidData;
            r.pos += skip;
        } else if (count > 4) return error.InvalidData;
        if (@as(usize, count) * 1 > r.d.len) return error.InvalidData;
        const refs = try self.a.alloc(u32, count);
        for (refs) |*x| {
            x.* = if (num <= 256) try r.u8_() else if (num <= 65536) try r.u16_() else try r.u32_();
        }
        if (flags & 0x40 != 0) _ = try r.u32_() else _ = try r.u8_();
        const len = try r.u32_();
        return .{ .num = num, .typ = typ, .refs = refs, .data = &.{}, .rows_override = if (len == 0xffffffff) 0 else null, .table = null };
    }

    /// Longitud de una región genérica inmediata de longitud desconocida (7.2.7).
    fn unknownLength(d: []const u8, start: usize, seg: *Seg) Error!usize {
        if (start + 18 > d.len) return error.InvalidData;
        const mmr = d[start + 17] & 1 != 0;
        var i = start + 18;
        while (i + 6 <= d.len) : (i += 1) {
            const hit = if (mmr) d[i] == 0 and d[i + 1] == 0 else d[i] == 0xff and d[i + 1] == 0xac;
            if (hit) {
                seg.rows_override = std.mem.readInt(u32, d[i + 2 ..][0..4], .big);
                return i + 6 - start;
            }
        }
        seg.rows_override = null;
        return d.len - start;
    }

    fn run(self: *Doc, d0: []const u8) Error!void {
        var d = d0;
        var random_access = false;
        // Cabecera de fichero JBIG2 (no debería estar en PDF, pero se tolera).
        const magic = [_]u8{ 0x97, 0x4A, 0x42, 0x32, 0x0D, 0x0A, 0x1A, 0x0A };
        if (d.len >= 9 and std.mem.eql(u8, d[0..8], &magic)) {
            const fl = d[8];
            var p: usize = 9;
            if (fl & 2 == 0) p += 4;
            random_access = fl & 1 == 0;
            d = d[@min(p, d.len)..];
        }
        var r = Reader{ .d = d };
        if (random_access) {
            var list: std.ArrayList(struct { seg: Seg, len: u32 }) = .empty;
            while (r.pos < d.len) {
                const seg = self.parseHeader(&r) catch break;
                r.pos -= 4;
                const len = try r.u32_();
                try list.append(self.a, .{ .seg = seg, .len = len });
                if (seg.typ == 51) break;
            }
            for (list.items) |*it| {
                const len: usize = if (it.len == 0xffffffff) d.len - r.pos else it.len;
                const end = @min(d.len, r.pos + len);
                it.seg.data = d[r.pos..end];
                r.pos = end;
                try self.process(it.seg);
                if (self.ended) return;
            }
            return;
        }
        while (r.pos < d.len and !self.ended) {
            var seg = self.parseHeader(&r) catch break;
            var len: usize = undefined;
            if (seg.rows_override != null) {
                len = unknownLength(d, r.pos, &seg) catch break;
            } else {
                r.pos -= 4;
                len = try r.u32_();
            }
            const end = @min(d.len, r.pos + len);
            seg.data = d[r.pos..end];
            r.pos = end;
            try self.process(seg);
        }
    }

    fn process(self: *Doc, seg0: Seg) Error!void {
        try self.segs.append(self.a, seg0);
        const seg = &self.segs.items[self.segs.items.len - 1];
        const t0 = if (prof) std.time.nanoTimestamp() else 0;
        defer if (prof) {
            std.debug.print("  segmento {d} tipo {d} {d} bytes: {d:.3} ms (símbolos {d}, px {d}, {d:.3} ms)\n", .{ seg.num, seg.typ, seg.data.len, @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1e6, prof_n, prof_px, @as(f64, @floatFromInt(prof_ns)) / 1e6 });
            prof_n = 0;
            prof_px = 0;
            prof_ns = 0;
        };
        const res = switch (seg.typ) {
            0 => self.symbolDict(seg),
            4, 6, 7 => self.textSeg(seg),
            16 => self.patternDict(seg),
            20, 22, 23 => self.halftoneSeg(seg),
            36, 38, 39 => self.genericSeg(seg),
            40, 42, 43 => self.refineSeg(seg),
            48 => self.pageInfo(seg),
            49, 51 => {
                self.ended = true;
                return;
            },
            50 => self.endStripe(seg),
            53 => self.tableSeg(seg),
            else => {},
        };
        res catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {}, // segmento dañado: se ignora y se sigue
        };
    }

    fn tableSeg(self: *Doc, seg: *Seg) Error!void {
        seg.table = try parseUserTable(self.a, seg.data);
    }

    // --- página ---

    fn pageInfo(self: *Doc, seg: *Seg) Error!void {
        if (self.page != null) return;
        var r = Reader{ .d = seg.data };
        const w = try r.u32_();
        const h = try r.u32_();
        _ = try r.u32_();
        _ = try r.u32_();
        const flags = try r.u8_();
        const striping = r.u16_() catch 0;
        self.defpixel = @intCast((flags >> 2) & 1);
        var hh = h;
        if (h == 0xffffffff) {
            self.page_unknown_h = true;
            hh = if (striping & 0x8000 != 0) striping & 0x7fff else 0;
        }
        if (w == 0 or w > 1 << 20) return error.InvalidData;
        var img = try Img.init(self.a, w, hh);
        if (self.defpixel != 0) img.fill(1);
        self.page = img;
        self.page_used_h = hh;
    }

    fn ensureHeight(self: *Doc, need: u64) Error!void {
        const pg = if (self.page) |*p| p else return;
        if (!self.page_unknown_h) return;
        if (need * pg.w > max_pixels) return error.TooLarge;
        const need32: u32 = @intCast(need);
        if (need32 > self.page_used_h) self.page_used_h = need32;
        if (need <= pg.h) return;
        const max_h: u64 = max_pixels / @max(@as(u64, pg.w), 1);
        const nh: u32 = @intCast(@min(max_h, @max(need, @as(u64, pg.h) * 2)));
        var img = try Img.init(self.a, pg.w, nh);
        if (self.defpixel != 0) img.fill(1);
        @memcpy(img.data[0..pg.data.len], pg.data);
        pg.* = img;
    }

    fn endStripe(self: *Doc, seg: *Seg) Error!void {
        var r = Reader{ .d = seg.data };
        const y = try r.u32_();
        if (self.page_unknown_h) {
            try self.ensureHeight(@as(u64, y) + 1);
            self.page_final_h = y + 1;
        }
    }

    fn place(self: *Doc, seg: *Seg, img: Img, ri: RegionInfo) Error!void {
        const immediate = seg.typ & 2 != 0;
        if (!immediate) {
            seg.region = img;
            return;
        }
        if (self.page == null) return;
        if (ri.y >= 0) try self.ensureHeight(@as(u64, @intCast(ri.y)) + img.h);
        compose(&self.page.?, &img, ri.x, ri.y, if (ri.op > 4) 0 else ri.op);
    }

    /// Filtra regiones absurdas antes de decodificarlas (datos corruptos): mucho
    /// más grandes que la página, o inmediatas que caen enteras fuera de ella.
    /// El error solo descarta este segmento.
    fn checkRegion(self: *Doc, seg: *const Seg, ri: *RegionInfo) Error!void {
        if (@as(u64, ri.w) * ri.h > max_pixels) return error.TooLarge;
        // Sin página, una región inmediata no tiene dónde ir: ni se decodifica.
        const pg = self.page orelse return if (seg.typ & 2 != 0) error.InvalidData else {};
        const pw: i64 = pg.w;
        if (ri.w > 2 * pw + 4096) return error.TooLarge;
        if (!self.page_unknown_h and ri.h > 2 * @as(i64, pg.h) + 4096) return error.TooLarge;
        if (seg.typ & 2 != 0) {
            const x0: i64 = ri.x;
            const y0: i64 = ri.y;
            if (x0 >= pw or x0 + ri.w <= 0 or y0 + ri.h <= 0) return error.InvalidData;
            if (!self.page_unknown_h and y0 >= pg.h) return error.InvalidData;
        }
    }

    // --- tablas y símbolos referidos ---

    fn refTables(self: *Doc, seg: *const Seg) Error![]*const HTable {
        var out: std.ArrayList(*const HTable) = .empty;
        for (seg.refs) |n| {
            if (self.find(n)) |s| {
                if (s.table) |*t| try out.append(self.a, t);
            }
        }
        return out.items;
    }

    fn refSyms(self: *Doc, seg: *const Seg) Error![]Img {
        var out: std.ArrayList(Img) = .empty;
        for (seg.refs) |n| {
            if (self.find(n)) |s| {
                if (s.syms) |sy| try out.appendSlice(self.a, sy);
            }
        }
        return out.items;
    }

    fn stdTable(self: *Doc, i: usize) Error!*const HTable {
        if (self.std_cache[i - 1]) |t| return t;
        const t = try self.a.create(HTable);
        t.* = try HTable.build(self.a, std_lines[i - 1]);
        self.std_cache[i - 1] = t;
        return t;
    }

    // --- diccionario de símbolos (6.5 / 7.4.2) ---

    fn symbolDict(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        const flags = try r.u16_();
        const huff = flags & 1 != 0;
        const refagg = flags & 2 != 0;
        const ctx_used = flags & 0x100 != 0;
        const ctx_retained = flags & 0x200 != 0;
        const tmpl: u2 = @intCast((flags >> 10) & 3);
        const rtmpl: u1 = @intCast((flags >> 12) & 1);
        var at: [8]i32 = nominal_at[tmpl];
        if (!huff) {
            const nat: usize = if (tmpl == 0) 8 else 2;
            for (0..nat) |i| at[i] = try r.i8_();
        }
        var rat: [4]i8 = .{ -1, -1, -1, -1 };
        if (refagg and rtmpl == 0) {
            for (&rat) |*v| v.* = try r.i8_();
        }
        const nex = try r.u32_();
        const nnew = try r.u32_();
        if (nnew > max_count or nex > max_count * 2) return error.InvalidData;

        const insyms = try self.refSyms(seg);
        const tables = try self.refTables(seg);
        var tix: usize = 0;
        const total: u64 = @as(u64, insyms.len) + nnew;
        const codelen = codeLen(total);

        // Tablas Huffman
        var t_dh: *const HTable = undefined;
        var t_dw: *const HTable = undefined;
        var t_bm: *const HTable = undefined;
        var t_agg: *const HTable = undefined;
        if (huff) {
            const dh_sel = (flags >> 2) & 3;
            const dw_sel = (flags >> 4) & 3;
            t_dh = switch (dh_sel) {
                0 => try self.stdTable(4),
                1 => try self.stdTable(5),
                3 => blk: {
                    if (tix >= tables.len) return error.InvalidData;
                    tix += 1;
                    break :blk tables[tix - 1];
                },
                else => return error.InvalidData,
            };
            t_dw = switch (dw_sel) {
                0 => try self.stdTable(2),
                1 => try self.stdTable(3),
                3 => blk: {
                    if (tix >= tables.len) return error.InvalidData;
                    tix += 1;
                    break :blk tables[tix - 1];
                },
                else => return error.InvalidData,
            };
            if (flags & 0x40 != 0) {
                if (tix >= tables.len) return error.InvalidData;
                t_bm = tables[tix];
                tix += 1;
            } else t_bm = try self.stdTable(1);
            if (flags & 0x80 != 0) {
                if (tix >= tables.len) return error.InvalidData;
                t_agg = tables[tix];
                tix += 1;
            } else t_agg = try self.stdTable(1);
        }

        // Contextos aritméticos (posiblemente heredados)
        const gbcx = try a.alloc(u8, ctxSize(tmpl));
        @memset(gbcx, 0);
        const grcx = try a.alloc(u8, 1 << 13);
        @memset(grcx, 0);
        if (ctx_used) {
            var i = seg.refs.len;
            while (i > 0) {
                i -= 1;
                if (self.find(seg.refs[i])) |s| {
                    if (s.typ == 0 and s.syms != null) {
                        if (s.gbcx) |g| {
                            if (g.len == gbcx.len) @memcpy(gbcx, g);
                        }
                        if (s.grcx) |g| @memcpy(grcx, g);
                        break;
                    }
                }
            }
        }

        const data = r.rest();
        var mq = Mq.init(data);
        var hb = HBits{ .data = data };
        var ad: ?*TextArith = null;
        var iadh = IntDec{};
        var iadw = IntDec{};
        var iaex = IntDec{};
        var iaai = IntDec{};
        if (!huff) {
            const t = try a.create(TextArith);
            t.* = .{ .iaid = try IdDec.init(a, codelen) };
            ad = t;
        }

        // Tablas para los agregados Huffman
        var agg_tabs: ?*TextTables = null;
        if (huff and refagg) {
            const tt = try a.create(TextTables);
            tt.* = .{
                .fs = try self.stdTable(6),
                .ds = try self.stdTable(8),
                .dt = try self.stdTable(11),
                .rdw = try self.stdTable(15),
                .rdh = try self.stdTable(15),
                .rdx = try self.stdTable(15),
                .rdy = try self.stdTable(15),
                .rsize = try self.stdTable(1),
                .syms = null,
            };
            agg_tabs = tt;
        }

        const all = try a.alloc(Img, @intCast(total));
        @memcpy(all[0..insyms.len], insyms);
        const newsyms = all[insyms.len..];
        @memset(newsyms, Img{});
        const widths = try a.alloc(u32, nnew);

        var nd: u32 = 0;
        var hcheight: i64 = 0;
        var sym_px: u64 = 0;
        const px_budget: u64 = (1 << 25) + @as(u64, data.len) * 512;
        decode_loop: while (nd < nnew) {
            if (mq.exhausted() or hb.exhausted()) break;
            const dh = if (huff) try t_dh.decode(&hb) else iadh.decode(&mq);
            hcheight += dh orelse return error.InvalidData;
            if (hcheight < 0 or hcheight > 1 << 20) return error.InvalidData;
            var symwidth: i64 = 0;
            var totwidth: i64 = 0;
            const hcfirst = nd;
            while (true) {
                const dwv = (if (huff) try t_dw.decode(&hb) else iadw.decode(&mq)) orelse break;
                if (nd >= nnew) break :decode_loop;
                symwidth += dwv;
                totwidth += symwidth;
                if (symwidth < 0 or symwidth > 1 << 20 or totwidth > 1 << 26) return error.InvalidData;
                // Presupuesto de píxeles del diccionario, ligado al tamaño de los datos.
                sym_px += @as(u64, @intCast(symwidth)) * @as(u64, @intCast(hcheight));
                if (sym_px > px_budget) return error.TooLarge;
                if (mq.exhausted() or hb.exhausted()) break :decode_loop;
                const sw: u32 = @intCast(symwidth);
                const sh: u32 = @intCast(hcheight);
                if (!huff or refagg) {
                    if (!refagg) {
                        const tq = if (prof) std.time.nanoTimestamp() else 0;
                        newsyms[nd] = try genericArith(a, &mq, gbcx, .{ .w = sw, .h = sh, .tmpl = tmpl, .at = at });
                        if (prof) {
                            prof_px += @as(u64, sw) * sh;
                            prof_n += 1;
                            prof_ns += @intCast(std.time.nanoTimestamp() - tq);
                        }
                    } else {
                        const ninst = (if (huff) try t_agg.decode(&hb) else iaai.decode(&mq)) orelse return error.InvalidData;
                        if (ninst == 1) {
                            var id: u64 = undefined;
                            var rdx: i64 = undefined;
                            var rdy: i64 = undefined;
                            if (huff) {
                                id = hb.bits(codelen);
                                rdx = (try agg_tabs.?.rdx.decode(&hb)) orelse return error.InvalidData;
                                rdy = (try agg_tabs.?.rdy.decode(&hb)) orelse return error.InvalidData;
                            } else {
                                id = ad.?.iaid.decode(&mq);
                                rdx = ad.?.iardx.decode(&mq) orelse return error.InvalidData;
                                rdy = ad.?.iardy.decode(&mq) orelse return error.InvalidData;
                            }
                            if (id >= insyms.len + nd) return error.InvalidData;
                            const rp = RefineParams{ .w = sw, .h = sh, .tmpl = rtmpl, .ref = &all[@intCast(id)], .dx = rdx, .dy = rdy, .at = rat };
                            if (huff) {
                                const bmsize = (try agg_tabs.?.rsize.decode(&hb)) orelse return error.InvalidData;
                                hb.alignByte();
                                const start = hb.pos >> 3;
                                if (bmsize < 0 or start > data.len) return error.InvalidData;
                                const bl: usize = @intCast(@min(bmsize, 1 << 30));
                                var sub = Mq.init(data[start..@min(data.len, start + bl)]);
                                newsyms[nd] = try refineArith(a, &sub, grcx, rp);
                                hb.pos = (start + bl) * 8;
                            } else {
                                newsyms[nd] = try refineArith(a, &mq, grcx, rp);
                            }
                        } else {
                            if (ninst < 1) return error.InvalidData;
                            const tp = TextParams{
                                .w = sw,
                                .h = sh,
                                .ninst = @intCast(ninst),
                                .syms = all[0 .. insyms.len + nd],
                                .codelen = codelen,
                                .refine = true,
                                .rtmpl = rtmpl,
                                .rat = rat,
                            };
                            if (huff) {
                                newsyms[nd] = try textRegion(a, &tp, .{ .huff = .{ .br = &hb, .t = agg_tabs.? } }, grcx);
                            } else {
                                newsyms[nd] = try textRegion(a, &tp, .{ .arith = .{ .mq = &mq, .d = ad.? } }, grcx);
                            }
                        }
                    }
                } else {
                    widths[nd] = sw;
                }
                nd += 1;
            }
            if (huff and !refagg) {
                // Mapa colectivo de la clase de altura
                const bmsize = (try t_bm.decode(&hb)) orelse return error.InvalidData;
                hb.alignByte();
                const start = hb.pos >> 3;
                if (bmsize < 0 or start > data.len) return error.InvalidData;
                const tw: u32 = @intCast(totwidth);
                const hh: u32 = @intCast(hcheight);
                var coll: Img = undefined;
                if (bmsize == 0) {
                    coll = try Img.init(a, tw, hh);
                    const n = @min(coll.data.len, data.len - start);
                    @memcpy(coll.data[0..n], data[start..][0..n]);
                    coll.cleanPadding();
                    hb.pos = (start + coll.data.len) * 8;
                } else {
                    const bl: usize = @intCast(@min(bmsize, 1 << 30));
                    var off: usize = 0;
                    coll = try genericMmr(a, data[start..@min(data.len, start + bl)], &off, tw, hh);
                    hb.pos = (start + bl) * 8;
                }
                var x: i64 = 0;
                var i = hcfirst;
                while (i < nd) : (i += 1) {
                    var s = try Img.init(a, widths[i], hh);
                    compose(&s, &coll, -x, 0, 4);
                    newsyms[i] = s;
                    x += widths[i];
                }
            }
        }

        // Símbolos exportados
        const flagsx = try a.alloc(bool, @intCast(total));
        @memset(flagsx, false);
        var idx: u64 = 0;
        var cur = false;
        var guard: u64 = 0;
        while (idx < total) {
            guard += 1;
            if (guard > total * 2 + 16) break;
            const runlen = (if (huff) try (try self.stdTable(1)).decode(&hb) else iaex.decode(&mq)) orelse break;
            if (runlen < 0 or idx + @as(u64, @intCast(runlen)) > total) break;
            var k: u64 = 0;
            while (k < @as(u64, @intCast(runlen))) : (k += 1) flagsx[@intCast(idx + k)] = cur;
            idx += @intCast(runlen);
            cur = !cur;
        }
        var ex: std.ArrayList(Img) = .empty;
        for (all, 0..) |s, i| {
            if (flagsx[i]) try ex.append(a, s);
        }
        seg.syms = ex.items;
        if (ctx_retained) {
            seg.gbcx = gbcx;
            seg.grcx = grcx;
        }
    }

    // --- región de texto (7.4.3) ---

    fn textSeg(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        var ri = try r.region();
        try self.checkRegion(seg, &ri);
        const flags = try r.u16_();
        const huff = flags & 1 != 0;
        const refine = flags & 2 != 0;
        const logstrips: u6 = @intCast((flags >> 2) & 3);
        const refcorner: u2 = @intCast((flags >> 4) & 3);
        const transposed = flags & 0x40 != 0;
        const combop: u8 = @intCast((flags >> 7) & 3);
        const defpixel: u1 = @intCast((flags >> 9) & 1);
        var dsoff: i64 = (flags >> 10) & 31;
        if (dsoff >= 16) dsoff -= 32;
        const rtmpl: u1 = @intCast((flags >> 15) & 1);
        var hflags: u16 = 0;
        if (huff) hflags = try r.u16_();
        var rat: [4]i8 = .{ -1, -1, -1, -1 };
        if (refine and rtmpl == 0) {
            for (&rat) |*v| v.* = try r.i8_();
        }
        const ninst = try r.u32_();
        const syms = try self.refSyms(seg);
        const codelen = codeLen(syms.len);

        const tp = TextParams{
            .w = ri.w,
            .h = ri.h,
            .ninst = ninst,
            .strips = @as(u32, 1) << @intCast(logstrips),
            .logstrips = logstrips,
            .syms = syms,
            .codelen = codelen,
            .defpixel = defpixel,
            .combop = combop,
            .transposed = transposed,
            .refcorner = refcorner,
            .dsoffset = dsoff,
            .refine = refine,
            .rtmpl = rtmpl,
            .rat = rat,
        };
        const grcx = try a.alloc(u8, 1 << 13);
        @memset(grcx, 0);
        var img: Img = undefined;
        if (!huff) {
            var mq = Mq.init(r.rest());
            const ta = try a.create(TextArith);
            ta.* = .{ .iaid = try IdDec.init(a, codelen) };
            img = try textRegion(a, &tp, .{ .arith = .{ .mq = &mq, .d = ta } }, grcx);
        } else {
            const tables = try self.refTables(seg);
            var tix: usize = 0;
            const Pick = struct {
                fn user(tabs: []*const HTable, i: *usize) Error!*const HTable {
                    if (i.* >= tabs.len) return error.InvalidData;
                    i.* += 1;
                    return tabs[i.* - 1];
                }
            };
            var tt: TextTables = undefined;
            tt.fs = switch (hflags & 3) {
                0 => try self.stdTable(6),
                1 => try self.stdTable(7),
                3 => try Pick.user(tables, &tix),
                else => return error.InvalidData,
            };
            tt.ds = switch ((hflags >> 2) & 3) {
                0 => try self.stdTable(8),
                1 => try self.stdTable(9),
                2 => try self.stdTable(10),
                else => try Pick.user(tables, &tix),
            };
            tt.dt = switch ((hflags >> 4) & 3) {
                0 => try self.stdTable(11),
                1 => try self.stdTable(12),
                2 => try self.stdTable(13),
                else => try Pick.user(tables, &tix),
            };
            inline for (.{ "rdw", "rdh", "rdx", "rdy" }, 0..) |name, k| {
                @field(tt, name) = switch ((hflags >> (6 + 2 * k)) & 3) {
                    0 => try self.stdTable(14),
                    1 => try self.stdTable(15),
                    3 => try Pick.user(tables, &tix),
                    else => return error.InvalidData,
                };
            }
            tt.rsize = if (hflags & 0x4000 != 0) try Pick.user(tables, &tix) else try self.stdTable(1);
            // Tabla de códigos de símbolo (7.4.3.1.7)
            var hb = HBits{ .data = r.rest() };
            var rl: [35]HLine = undefined;
            for (&rl, 0..) |*l, i| l.* = L(@intCast(hb.bits(4)), 0, @intCast(i));
            const rtab = try HTable.build(a, &rl);
            const lens = try a.alloc(HLine, syms.len);
            var i: usize = 0;
            while (i < syms.len) {
                const c = (try rtab.decode(&hb)) orelse return error.InvalidData;
                if (hb.exhausted()) return error.InvalidData;
                if (c < 32) {
                    lens[i] = L(@intCast(c), 0, @intCast(i));
                    i += 1;
                } else {
                    var rep: usize = undefined;
                    var v: u8 = 0;
                    switch (c) {
                        32 => {
                            if (i == 0) return error.InvalidData;
                            v = lens[i - 1].plen;
                            rep = 3 + hb.bits(2);
                        },
                        33 => rep = 3 + hb.bits(3),
                        else => rep = 11 + hb.bits(7),
                    }
                    var k: usize = 0;
                    while (k < rep and i < syms.len) : (k += 1) {
                        lens[i] = L(v, 0, @intCast(i));
                        i += 1;
                    }
                }
            }
            hb.alignByte();
            const stab = try a.create(HTable);
            stab.* = try HTable.build(a, lens);
            tt.syms = stab;
            img = try textRegion(a, &tp, .{ .huff = .{ .br = &hb, .t = &tt } }, grcx);
        }
        try self.place(seg, img, ri);
    }

    // --- patrones y semitonos (6.6, 6.7) ---

    fn patternDict(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        const flags = try r.u8_();
        const mmr = flags & 1 != 0;
        const tmpl: u2 = @intCast((flags >> 1) & 3);
        const pw = try r.u8_();
        const ph = try r.u8_();
        const graymax = try r.u32_();
        if (graymax > 1 << 16 or pw == 0 or ph == 0) return error.InvalidData;
        const n: u32 = graymax + 1;
        const cw: u32 = n * pw;
        var coll: Img = undefined;
        if (mmr) {
            var off: usize = 0;
            coll = try genericMmr(a, r.rest(), &off, cw, ph);
        } else {
            var mq = Mq.init(r.rest());
            const cx = try a.alloc(u8, ctxSize(tmpl));
            @memset(cx, 0);
            var at = nominal_at[tmpl];
            at[0] = -@as(i32, pw);
            at[1] = 0;
            coll = try genericArith(a, &mq, cx, .{ .w = cw, .h = ph, .tmpl = tmpl, .at = at });
        }
        const pats = try a.alloc(Img, n);
        for (pats, 0..) |*p, i| {
            p.* = try Img.init(a, pw, ph);
            compose(p, &coll, -@as(i64, @intCast(i)) * pw, 0, 4);
        }
        seg.pats = pats;
    }

    fn halftoneSeg(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        var ri = try r.region();
        try self.checkRegion(seg, &ri);
        const flags = try r.u8_();
        const mmr = flags & 1 != 0;
        const tmpl: u2 = @intCast((flags >> 1) & 3);
        const enable_skip = flags & 8 != 0;
        const combop: u8 = (flags >> 4) & 7;
        const defpixel: u1 = @intCast((flags >> 7) & 1);
        const gw = try r.u32_();
        const gh = try r.u32_();
        const gx: i64 = try r.i32_();
        const gy: i64 = try r.i32_();
        const rx: i64 = try r.u16_();
        const ry: i64 = try r.u16_();
        var pats: []Img = &.{};
        for (seg.refs) |n| {
            if (self.find(n)) |s| {
                if (s.pats) |p| {
                    pats = p;
                    break;
                }
            }
        }
        if (pats.len == 0) return error.InvalidData;
        if (@as(u64, gw) * gh > 1 << 24) return error.TooLarge;
        var img = try Img.init(a, ri.w, ri.h);
        if (defpixel != 0) img.fill(1);
        const pw: i64 = pats[0].w;
        const ph: i64 = pats[0].h;
        var skip: ?Img = null;
        if (enable_skip) {
            var sk = try Img.init(a, gw, gh);
            var mg: i64 = 0;
            while (mg < gh) : (mg += 1) {
                var ng: i64 = 0;
                while (ng < gw) : (ng += 1) {
                    const x = (gx + mg * ry + ng * rx) >> 8;
                    const y = (gy + mg * rx - ng * ry) >> 8;
                    if (x + pw <= 0 or x >= ri.w or y + ph <= 0 or y >= ri.h) sk.set(@intCast(ng), @intCast(mg));
                }
            }
            skip = sk;
        }
        const bpp: u5 = codeLen(pats.len);
        if (@as(u64, gw) * gh * @max(@as(u64, bpp), 1) > (1 << 25)) return error.TooLarge;
        // Decodificación de la imagen de grises (C.5)
        const vals = try a.alloc(u32, @as(usize, gw) * gh);
        @memset(vals, 0);
        if (bpp > 0 and gw > 0 and gh > 0) {
            const data = r.rest();
            const planes = try a.alloc(Img, bpp);
            var mq = Mq.init(data);
            const cx = try a.alloc(u8, ctxSize(tmpl));
            @memset(cx, 0);
            var off: usize = 0;
            var at = nominal_at[tmpl];
            if (tmpl <= 1) at[0] = 3 else at[0] = 2;
            at[1] = -1;
            var j: usize = bpp;
            while (j > 0) {
                j -= 1;
                if (mmr) {
                    planes[j] = try genericMmr(a, data, &off, gw, gh);
                } else {
                    planes[j] = try genericArith(a, &mq, cx, .{ .w = gw, .h = gh, .tmpl = tmpl, .at = at, .skip = if (skip) |*s| s else null });
                }
                if (j + 1 < bpp) {
                    for (planes[j].data, planes[j + 1].data) |*d, s| d.* ^= s;
                }
            }
            var mg: usize = 0;
            while (mg < gh) : (mg += 1) {
                var ng: usize = 0;
                while (ng < gw) : (ng += 1) {
                    var v: u32 = 0;
                    var k: usize = bpp;
                    while (k > 0) {
                        k -= 1;
                        v = (v << 1) | planes[k].get(@intCast(ng), @intCast(mg));
                    }
                    vals[mg * gw + ng] = v;
                }
            }
        }
        var work: u64 = 0;
        const budget: u64 = 16 * @as(u64, img.data.len) + (1 << 24);
        var mg: i64 = 0;
        outer_ht: while (mg < gh) : (mg += 1) {
            var ng: i64 = 0;
            while (ng < gw) : (ng += 1) {
                const x = (gx + mg * ry + ng * rx) >> 8;
                const y = (gy + mg * rx - ng * ry) >> 8;
                const v = @min(vals[@intCast(mg * gw + ng)], pats.len - 1);
                const pat = &pats[v];
                if (x + @as(i64, pat.w) > 0 and x < @as(i64, ri.w) and y + @as(i64, pat.h) > 0 and y < @as(i64, ri.h)) {
                    work += @as(u64, pat.h) * (pat.stride + 1);
                    if (work > budget) break :outer_ht;
                    compose(&img, pat, x, y, if (combop > 4) 0 else combop);
                } else {
                    work += 1;
                    if (work > budget) break :outer_ht;
                }
            }
        }
        try self.place(seg, img, ri);
    }

    // --- regiones genéricas ---

    fn genericSeg(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        var ri = try r.region();
        const flags = try r.u8_();
        const mmr = flags & 1 != 0;
        const tmpl: u2 = @intCast((flags >> 1) & 3);
        const tpgdon = flags & 8 != 0;
        var at = nominal_at[tmpl];
        if (!mmr) {
            const nat: usize = if (tmpl == 0) 8 else 2;
            for (0..nat) |i| at[i] = try r.i8_();
        }
        if (seg.rows_override) |rows| {
            if (ri.h == 0xffffffff or rows < ri.h) ri.h = rows;
        }
        try self.checkRegion(seg, &ri);
        var img: Img = undefined;
        if (mmr) {
            var off: usize = 0;
            img = try genericMmr(a, r.rest(), &off, ri.w, ri.h);
        } else {
            var mq = Mq.init(r.rest());
            const cx = try a.alloc(u8, ctxSize(tmpl));
            @memset(cx, 0);
            img = try genericArith(a, &mq, cx, .{ .w = ri.w, .h = ri.h, .tmpl = tmpl, .tpgdon = tpgdon, .at = at });
        }
        try self.place(seg, img, ri);
    }

    fn refineSeg(self: *Doc, seg: *Seg) Error!void {
        const a = self.a;
        var r = Reader{ .d = seg.data };
        var ri = try r.region();
        try self.checkRegion(seg, &ri);
        const flags = try r.u8_();
        const tmpl: u1 = @intCast(flags & 1);
        const tpgron = flags & 2 != 0;
        var at: [4]i8 = .{ -1, -1, -1, -1 };
        if (tmpl == 0) {
            for (&at) |*v| v.* = try r.i8_();
        }
        var ref: Img = undefined;
        var found = false;
        for (seg.refs) |n| {
            if (self.find(n)) |s| {
                if (s.region) |reg| {
                    ref = reg;
                    found = true;
                    break;
                }
            }
        }
        if (!found) {
            const pg = &(self.page orelse return error.InvalidData);
            ref = try Img.init(a, ri.w, ri.h);
            compose(&ref, pg, -ri.x, -ri.y, 4);
        }
        var mq = Mq.init(r.rest());
        const cx = try a.alloc(u8, 1 << 13);
        @memset(cx, 0);
        const img = try refineArith(a, &mq, cx, .{ .w = ri.w, .h = ri.h, .tmpl = tmpl, .ref = &ref, .dx = 0, .dy = 0, .tpgron = tpgron, .at = at });
        try self.place(seg, img, ri);
    }
};

// ---------------------------------------------------------------------------
// Caché de globales: los libros escaneados comparten un mismo /JBIG2Globals
// (diccionario de símbolos) entre cientos de páginas; se decodifica una vez.
// Lo cacheado es inmutable; cada entrada lleva un contador de usuarios para
// poder desalojarla solo cuando nadie la usa.

const GlobalsEntry = struct {
    hash: u64,
    len: usize,
    arena: std.heap.ArenaAllocator,
    segs: []Seg = &.{},
    users: u32 = 1,
    stamp: u64 = 0,
    cached: bool = false,

    fn destroy(self: *GlobalsEntry) void {
        self.arena.deinit();
        @import("../heap.zig").page.destroy(self);
    }
};

var gcache_mutex: std.Thread.Mutex = .{};
var gcache: [16]?*GlobalsEntry = .{null} ** 16;
var gcache_clock: u64 = 0;

/// Devuelve los segmentos globales decodificados (o null si no se pueden cachear,
/// p. ej. porque los globales traen información de página).
fn acquireGlobals(g: []const u8) Error!?*GlobalsEntry {
    const h = std.hash.Wyhash.hash(0x4a42_3247, g);
    {
        gcache_mutex.lock();
        defer gcache_mutex.unlock();
        for (gcache) |slot| {
            if (slot) |en| {
                if (en.hash == h and en.len == g.len) {
                    en.users += 1;
                    gcache_clock += 1;
                    en.stamp = gcache_clock;
                    return en;
                }
            }
        }
    }
    const e = try @import("../heap.zig").page.create(GlobalsEntry);
    e.* = .{ .hash = h, .len = g.len, .arena = std.heap.ArenaAllocator.init(@import("../heap.zig").page) };
    var doc = Doc{ .a = e.arena.allocator() };
    doc.run(g) catch |err| switch (err) {
        error.OutOfMemory => {
            e.destroy();
            return error.OutOfMemory;
        },
        else => {},
    };
    if (doc.page != null) {
        e.destroy();
        return null;
    }
    for (doc.segs.items) |*sg| sg.data = &.{};
    e.segs = doc.segs.items;
    gcache_mutex.lock();
    defer gcache_mutex.unlock();
    var best: ?usize = null;
    for (gcache, 0..) |slot, i| {
        if (slot) |en| {
            if (en.users == 0 and (best == null or (gcache[best.?] != null and en.stamp < gcache[best.?].?.stamp))) best = i;
        } else {
            best = i;
            break;
        }
    }
    if (best) |i| {
        if (gcache[i]) |old| old.destroy();
        gcache_clock += 1;
        e.stamp = gcache_clock;
        e.cached = true;
        gcache[i] = e;
    }
    return e;
}

fn releaseGlobals(e: *GlobalsEntry) void {
    gcache_mutex.lock();
    defer gcache_mutex.unlock();
    e.users -= 1;
    if (!e.cached and e.users == 0) e.destroy();
}

// ---------------------------------------------------------------------------
// Entrada principal

/// Decodifica un flujo JBIG2Decode (con sus globales opcionales). La salida usa
/// la convención del filtro PDF: 0 = negro.
pub fn decode(gpa: Allocator, data: []const u8, globals: ?[]const u8) Error!Bitmap {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var doc = Doc{ .a = arena.allocator() };
    var gent: ?*GlobalsEntry = null;
    defer if (gent) |e| releaseGlobals(e);
    if (globals) |g| {
        gent = try acquireGlobals(g);
        if (gent) |e| {
            try doc.segs.appendSlice(doc.a, e.segs);
        } else {
            doc.run(g) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            doc.ended = false;
        }
    }
    doc.run(data) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => if (doc.page == null) return e,
    };
    const pg = doc.page orelse return error.InvalidData;
    var h = pg.h;
    if (doc.page_unknown_h) {
        h = @min(h, doc.page_final_h orelse doc.page_used_h);
    }
    const out = try gpa.alloc(u8, pg.stride * h);
    for (out, pg.data[0..out.len]) |*o, s| o.* = ~s;
    return .{ .w = pg.w, .h = h, .stride = pg.stride, .data = out };
}

// ---------------------------------------------------------------------------
// Pruebas

test "tablas Huffman estándar completas (Kraft = 1)" {
    for (std_lines) |lines| {
        var sum: f64 = 0;
        for (lines) |l| sum += std.math.pow(f64, 2, -@as(f64, @floatFromInt(l.plen)));
        try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 1e-12);
    }
}

test "Huffman B.3: códigos canónicos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try HTable.build(arena.allocator(), std_lines[2]);
    // 0 -> 0; 10 -> 1; 1110+011 -> 6; 111110 -> OOB; 11111110 + 00000000 -> -256
    const data = [_]u8{ 0b0_10_1110_0, 0b11_111110, 0b11111110, 0b00000000 };
    var br = HBits{ .data = &data };
    try std.testing.expectEqual(@as(?i64, 0), try t.decode(&br));
    try std.testing.expectEqual(@as(?i64, 1), try t.decode(&br));
    try std.testing.expectEqual(@as(?i64, 6), try t.decode(&br));
    try std.testing.expectEqual(@as(?i64, null), try t.decode(&br));
    try std.testing.expectEqual(@as(?i64, -256), try t.decode(&br));
}

test "compose con operadores y recorte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dst = try Img.init(a, 20, 3);
    var src = try Img.init(a, 5, 2);
    src.fill(1);
    compose(&dst, &src, 6, 1, 0);
    try std.testing.expectEqual(@as(u32, 1), dst.get(6, 1));
    try std.testing.expectEqual(@as(u32, 1), dst.get(10, 2));
    try std.testing.expectEqual(@as(u32, 0), dst.get(11, 2));
    try std.testing.expectEqual(@as(u32, 0), dst.get(5, 1));
    compose(&dst, &src, 8, 1, 2); // XOR
    try std.testing.expectEqual(@as(u32, 0), dst.get(9, 1));
    try std.testing.expectEqual(@as(u32, 1), dst.get(12, 1));
    compose(&dst, &src, -3, -1, 4); // REPLACE recortado
    try std.testing.expectEqual(@as(u32, 1), dst.get(0, 0));
    try std.testing.expectEqual(@as(u32, 1), dst.get(1, 0));
    try std.testing.expectEqual(@as(u32, 0), dst.get(2, 0));
    var empty = try Img.init(a, 4, 4);
    compose(&dst, &empty, 6, 1, 3); // XNOR con ceros = negar
    try std.testing.expectEqual(@as(u32, 0), dst.get(6, 1));
    try std.testing.expectEqual(@as(u32, 1), dst.get(5, 1) ^ 1);
}

/// Decodifica y compara con el mapa esperado (filas empaquetadas, 1 = negro).
fn expectDecode(data: []const u8, glob: ?[]const u8, w: u32, h: u32, black: []const u8) !void {
    const bm = try decode(std.testing.allocator, data, glob);
    defer std.testing.allocator.free(bm.data);
    try std.testing.expectEqual(w, bm.w);
    try std.testing.expectEqual(h, bm.h);
    const stride: usize = (w + 7) / 8;
    for (0..h) |y| {
        for (0..stride) |i| {
            const rem = w - @as(u32, @intCast(i * 8));
            const mask: u8 = if (rem >= 8) 0xff else @truncate(@as(u16, 0xff00) >> @intCast(rem));
            try std.testing.expectEqual(black[y * stride + i] & mask, ~bm.data[y * bm.stride + i] & mask);
        }
    }
}

// Flujos sintéticos generados con un codificador propio (escrito desde T.88).
test "genérica plantilla 0 con TPGDON" {
    try expectDecode("\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x00\x00\x28\x00\x00\x00\x14\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x26\x00\x01\x00\x00\x00\x31\x00\x00\x00\x28\x00\x00\x00\x14\x00\x00\x00\x00\x00\x00\x00\x00\x00\x08\x03\xff\xfd\xff\x02\xfe\xfe\xfe\x14\x4e\x6a\x96\x27\xce\x16\x23\xb1\x3b\x7e\x7d\xbf\x2c\xdf\xe8\x56\x11\x36\x39\xf0\xff\xac\x00\x00\x00\x02\x31\x00\x01\x00\x00\x00\x00", null, 40, 20, "\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\x00\x70\x07\x00\x60\x00\x70\x07\x00\x60\x03\x80\x38\x03\x80\x03\x80\x38\x03\x80\x1c\x01\xc0\x1c\x00\x1c\x01\xc0\x1c\x00\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\x03\x80\x38\x03\x80\x1c\x01\xc0\x1c\x00\x1c\x01\xc0\x1c\x00\xe0\x0e\x00\xe0\x00\xe0\x0e\x00\xe0\x00\x00\x70\x07\x00\x60\x00\x70\x07\x00\x60");
}

test "genérica plantilla 2 con AT desplazado" {
    try expectDecode("\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x00\x00\x28\x00\x00\x00\x14\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x26\x00\x01\x00\x00\x00\x43\x00\x00\x00\x28\x00\x00\x00\x14\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\xfd\xff\x15\x55\x12\x10\x91\x35\xca\xd1\x69\x1c\xa3\xff\x21\xd4\x7a\x47\x45\x28\x08\xb1\xcb\x55\xe0\x91\x64\xab\xde\x67\x6d\xa8\x04\x0c\xfd\x1e\xef\x24\x3e\x13\x53\xa5\x13\x1d\xae\x42\x3f\xff\xac", null, 40, 20, "\x60\x0e\x00\xe0\x00\xa0\x0e\x00\xe0\x00\x20\x70\x07\x00\x60\x10\x70\x07\x00\x60\x0b\x80\x38\x03\x80\x07\x80\x38\x03\x80\x1e\x01\xc0\x1c\x00\x1d\x01\xc0\x1c\x00\xe0\x8e\x00\xe0\x00\xe0\x4e\x00\xe0\x00\xe0\x2e\x00\xe0\x00\xe0\x1e\x00\xe0\x00\xe0\x06\x00\xe0\x00\x03\x84\x38\x03\x80\x1c\x03\xc0\x1c\x00\x1c\x00\xc0\x1c\x00\xe0\x0e\x80\xe0\x00\xe0\x0e\x40\xe0\x00\x00\x70\x27\x00\x60\x00\x70\x17\x00\x60");
}

test "diccionario global + texto traspuesto" {
    try expectDecode("\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x00\x00\x30\x00\x00\x00\x20\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x06\x20\x01\x01\x00\x00\x00\x2e\x00\x00\x00\x30\x00\x00\x00\x20\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x64\x00\x00\x00\x0c\x8b\xed\x44\x92\xc3\xae\x16\xd1\xee\x11\x49\x85\x5e\x05\xd7\x78\xf0\xfe\xbf\xb3\xbf\xff\xac", "\x00\x00\x00\x01\x00\x00\x01\x00\x00\x00\x2b\x04\x00\x02\xff\x00\x00\x00\x05\x00\x00\x00\x05\x55\x5b\x21\x33\x06\x7b\x46\xf3\x84\x26\xe4\x57\xdf\xbd\x8f\x03\x73\xf8\x72\xb9\xad\x88\xf3\x47\x62\x79\x84\x5e\xdf\xff\xac", 48, 32, "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x18\x00\x00\x00\x63\x00\x18\x00\x00\x00\x63\x00\x18\x00\x00\x00\x63\x00\x08\x00\x00\x00\x21\x00\x00\x00\x00\x00\x00\x00\x07\x38\x00\x00\x00\xe0\x00\x42\x00\x00\x00\x08\x03\x5a\x00\x00\x00\x68\x01\xce\x00\x00\x00\x38\x05\xac\x00\x00\x00\xb0\x00\x0b\xff\x00\x00\x00\x00\x03\xbd\x00\x00\x00\x00\x06\x73\x00\x00\x00\x00\x0e\xf6\x00\x00\x00\x00\x0c\xe5\x00\x00\x00\x00\x0e\xfd\xc0\x00\x00\x00\x00\x1c\xe0\x00\x00\x00\x00\x1e\xf0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x10\x00\x00\x00\x00\x0c\x6f\x78\x00\x00\x00\x06\x3e\x70\x00\x00\x00\x00\x39\xc8\x00\x00\x00\x00\x1e\xf0\x00\x00\x00\x00\x31\x80\x00\x00\x00\x00\x27\x38\x00\x00\x00\x00\x02\x10\x00\x00\x00\x00\x3f\xf0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00");
}

test "datos basura no revientan" {
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var buf: [4096]u8 = undefined;
    var it: usize = 0;
    while (it < 300) : (it += 1) {
        rnd.bytes(&buf);
        // segmento de información de página válido seguido de basura
        const hdr = [_]u8{ 0, 0, 0, 0, 48, 0, 1, 0, 0, 0, 19, 0, 0, 0, 64, 0, 0, 0, 48, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        @memcpy(buf[0..hdr.len], &hdr);
        // tipo de segmento siguiente aleatorio pero plausible
        const types = [_]u8{ 0, 6, 7, 16, 22, 38, 39, 42, 50, 53 };
        buf[hdr.len + 4] = types[it % types.len];
        buf[hdr.len + 5] = 0;
        const n = 40 + it * 13 % (buf.len - 40);
        const bm = decode(std.testing.allocator, buf[0..n], null) catch continue;
        std.testing.allocator.free(bm.data);
    }
}

test "halftoneSeg acotado por presupuesto de trabajo" {
    // Página 64×64 + diccionario de 1 patrón 255×255 (MMR vacío) + región halftone con gw=4096, gh=4096, rx=0, ry=0
    // Antes del blindaje, bpp=0 no leía planos y componía 16.7M veces el patrón 255×255 (~136 GB de trabajo).
    const a = std.testing.allocator;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(a);
    const W = struct {
        fn u32be(out: *std.ArrayList(u8), al: Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            try out.appendSlice(al, &b);
        }
        fn u16be(out: *std.ArrayList(u8), al: Allocator, v: u16) !void {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, v, .big);
            try out.appendSlice(al, &b);
        }
    };
    // Seg 0: PageInfo (48), len = 19
    try W.u32be(&stream, a, 0);
    try stream.appendSlice(a, &.{ 48, 0, 1 });
    try W.u32be(&stream, a, 19);
    try W.u32be(&stream, a, 64); // w
    try W.u32be(&stream, a, 64); // h
    try stream.appendSlice(a, &([_]u8{0} ** 11));
    // Seg 1: PatternDict (16), len = 7 (flags=1 MMR, pw=255, ph=255, graymax=0)
    try W.u32be(&stream, a, 1);
    try stream.appendSlice(a, &.{ 16, 0, 1 });
    try W.u32be(&stream, a, 7);
    try stream.appendSlice(a, &.{ 1, 255, 255 });
    try W.u32be(&stream, a, 0);
    // Seg 2: ImmediateHalftoneRegion (22), ref=[1], len = 17 + 21 = 38
    try W.u32be(&stream, a, 2);
    try stream.appendSlice(a, &.{ 22, 0x20, 1, 1 }); // 1 ref: seg 1, page 1
    try W.u32be(&stream, a, 38);
    // RegionInfo: w=64, h=64, x=0, y=0, op=0
    try W.u32be(&stream, a, 64);
    try W.u32be(&stream, a, 64);
    try W.u32be(&stream, a, 0);
    try W.u32be(&stream, a, 0);
    try stream.append(a, 0);
    // Halftone header: flags=0, gw=4096, gh=4096, gx=0, gy=0, rx=0, ry=0
    try stream.append(a, 0);
    try W.u32be(&stream, a, 4096);
    try W.u32be(&stream, a, 4096);
    try W.u32be(&stream, a, 0);
    try W.u32be(&stream, a, 0);
    try W.u16be(&stream, a, 0);
    try W.u16be(&stream, a, 0);

    const bm = try decode(a, stream.items, null);
    defer a.free(bm.data);
    try std.testing.expectEqual(@as(u32, 64), bm.w);
    try std.testing.expectEqual(@as(u32, 64), bm.h);
}
