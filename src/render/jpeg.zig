//! Decodificador JPEG (ITU T.81): secuencial (base y extendido, 8 bits) y progresivo, con
//! códigos Huffman. Salida: muestras de 8 bits entrelazadas (gris, RGB o CMYK).
//! Los datos dañados no hacen fallar: lo que se haya leído hasta el error se conserva.
const std = @import("std");
const parallel = @import("../parallel.zig");
const color = @import("color.zig");

pub const CmykMode = enum(u8) { none, normal, invert };

pub const Image = struct {
    w: usize,
    h: usize,
    nc: usize,
    data: []u8,
    /// CMYK con marcador Adobe: los valores vienen invertidos (lo deshace quien llama)
    adobe_inverted: bool = false,
    /// true cuando `decodeScaledRgba` emitió directamente RGBA8 (4 bytes/píxel) para una fuente nc=3
    rgba: bool = false,
};

/// orden zigzag -> orden natural
const ZZ = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

// ------------------------------------------------------------------ Huffman

const FAST = 10;

const Huff = struct {
    /// los FAST bits siguientes -> (longitud << 8) | símbolo; 0: código más largo
    fast: [1 << FAST]u16 = [_]u16{0} ** (1 << FAST),
    /// tabla combinada AC (Huffman + extend en 1 lookup):
    /// 0 = slow path; != 0: bits[0..7] = total_bits, bits[8..12] = run (16=ZRL, 31=EOB), bits[16..31] = val (i16)
    ac_fast: [1 << FAST]i32 = [_]i32{0} ** (1 << FAST),
    maxcode: [17]i32 = [_]i32{-1} ** 17,
    mincode: [17]i32 = [_]i32{0} ** 17,
    valptr: [17]i32 = [_]i32{0} ** 17,
    vals: [256]u8 = [_]u8{0} ** 256,
    ok: bool = false,

    fn build(h: *Huff, counts: []const u8, vals: []const u8) !void {
        h.* = .{};
        @memcpy(h.vals[0..vals.len], vals);
        var code: u32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            const n = counts[len - 1];
            h.valptr[len] = @intCast(k);
            h.mincode[len] = @intCast(code);
            for (0..n) |_| {
                if (code >= (@as(u32, 1) << @intCast(len))) return error.BadHuffman;
                if (len <= FAST) {
                    const sh: u5 = @intCast(FAST - len);
                    const first = code << sh;
                    const sym = vals[k];
                    const e: u16 = @intCast((len << 8) | sym);
                    const span = @as(u32, 1) << sh;
                    for (first..first + span) |i| h.fast[i] = e;
                    const run: u32 = sym >> 4;
                    const sz: u32 = sym & 15;
                    if (sz == 0) {
                        const tag: i32 = if (run == 15) 16 else 31;
                        const ae: i32 = @as(i32, @intCast(len)) | (tag << 8);
                        for (first..first + span) |i| h.ac_fast[i] = ae;
                    } else if (len + sz <= FAST) {
                        const rem: u5 = @intCast(FAST - (len + sz));
                        const rem_span = @as(u32, 1) << rem;
                        const half: i32 = @as(i32, 1) << @intCast(sz - 1);
                        const full: i32 = @as(i32, 1) << @intCast(sz);
                        const total_bits: i32 = @intCast(len + sz);
                        const run_bits: i32 = @as(i32, @intCast(run)) << 8;
                        for (0..@as(usize, @intCast(full))) |rv| {
                            const iv: i32 = @intCast(rv);
                            const ext: i16 = @intCast(if (iv < half) iv - full + 1 else iv);
                            const ae_u: u32 = @as(u32, @intCast(total_bits)) | @as(u32, @intCast(run_bits)) | (@as(u32, @as(u16, @bitCast(ext))) << 16);
                            const ae: i32 = @bitCast(ae_u);
                            const base = first | (@as(u32, @intCast(rv)) << rem);
                            for (base..base + rem_span) |i| h.ac_fast[i] = ae;
                        }
                    }
                }
                k += 1;
                code += 1;
            }
            h.maxcode[len] = if (n > 0) @as(i32, @intCast(code)) - 1 else -1;
            code <<= 1;
        }
        h.ok = true;
    }
};

/// Lector de bits del flujo entrópico: quita los 0x00 de relleno tras 0xFF y se para (dando
/// ceros) al llegar a un marcador.
const Bits = struct {
    d: []const u8,
    pos: usize,
    acc: u64 = 0, // los bits siguientes, alineados arriba
    n: u32 = 0,
    marker: bool = false,

    inline fn fill(b: *Bits) void {
        if (b.n <= 56 and !b.marker and b.pos + 8 <= b.d.len) {
            const w = std.mem.readInt(u64, b.d[b.pos..][0..8], .big);
            const has_ff = ((~w -% 0x0101010101010101) & w & 0x8080808080808080) != 0;
            if (!has_ff) {
                const take_bytes: u32 = (64 - b.n) >> 3;
                const take_bits: u32 = take_bytes << 3;
                b.acc |= (w >> @intCast(64 - take_bits)) << @intCast(64 - b.n - take_bits);
                b.n += take_bits;
                b.pos += take_bytes;
                return;
            }
        }
        while (b.n <= 56) {
            var byte: u8 = 0;
            if (!b.marker and b.pos < b.d.len) {
                byte = b.d[b.pos];
                if (byte == 0xFF) {
                    const nx: u8 = if (b.pos + 1 < b.d.len) b.d[b.pos + 1] else 0xD9;
                    if (nx == 0) {
                        b.pos += 2;
                    } else {
                        b.marker = true;
                        byte = 0;
                    }
                } else b.pos += 1;
            }
            b.acc |= @as(u64, byte) << @intCast(56 - b.n);
            b.n += 8;
        }
    }

    inline fn consume(b: *Bits, k: u32) void {
        b.acc = if (k >= 64) 0 else b.acc << @intCast(k);
        b.n -= k;
    }

    inline fn get(b: *Bits, k: u32) u32 {
        if (k == 0) return 0;
        if (b.n < k) b.fill();
        const v: u32 = @intCast(b.acc >> @intCast(64 - k));
        b.consume(k);
        return v;
    }

    inline fn skip(b: *Bits, k: u32) void {
        if (k == 0) return;
        if (b.n < k) b.fill();
        b.consume(k);
    }

    inline fn bit(b: *Bits) bool {
        return b.get(1) != 0;
    }

    inline fn huff(b: *Bits, h: *const Huff) !u8 {
        if (b.n < 16) b.fill();
        const e = h.fast[@intCast(b.acc >> (64 - FAST))];
        if (e != 0) {
            b.consume(e >> 8);
            return @truncate(e);
        }
        var len: u32 = FAST + 1;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(b.acc >> @intCast(64 - len));
            if (code <= h.maxcode[len]) {
                b.consume(len);
                const idx = h.valptr[len] + code - h.mincode[len];
                if (idx < 0 or idx > 255) return error.BadHuffman;
                return h.vals[@intCast(idx)];
            }
        }
        return error.BadHuffman;
    }

    /// `s` bits con el signo de T.81 (F.12)
    inline fn extend(b: *Bits, s: u32) i32 {
        if (s == 0 or s > 16) return 0;
        if (b.n < s) b.fill();
        const v: i32 = @intCast(b.acc >> @intCast(64 - s));
        b.consume(s);
        const half = @as(i32, 1) << @intCast(s - 1);
        return if (v < half) v - (@as(i32, 1) << @intCast(s)) + 1 else v;
    }

    /// Lectura combinada Huffman + extend para `blockSeq`: rellena una sola vez hasta 56 bits.
    inline fn huffFast(b: *Bits, h: *const Huff) !u8 {
        if (b.n < 32) b.fill();
        const e = h.fast[@intCast(b.acc >> (64 - FAST))];
        if (e != 0) {
            b.consume(e >> 8);
            return @truncate(e);
        }
        var len: u32 = FAST + 1;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(b.acc >> @intCast(64 - len));
            if (code <= h.maxcode[len]) {
                b.consume(len);
                const idx = h.valptr[len] + code - h.mincode[len];
                if (idx < 0 or idx > 255) return error.BadHuffman;
                return h.vals[@intCast(idx)];
            }
        }
        return error.BadHuffman;
    }

    /// Tras un intervalo de reinicio: se descarta lo que quede y se salta el RSTn.
    fn restart(b: *Bits) void {
        b.acc = 0;
        b.n = 0;
        b.marker = false;
        while (b.pos + 1 < b.d.len) {
            if (b.d[b.pos] == 0xFF) {
                const m = b.d[b.pos + 1];
                if (m >= 0xD0 and m <= 0xD7) {
                    b.pos += 2;
                    return;
                }
                if (m != 0 and m != 0xFF) return; // otro marcador: no hay RST
            }
            b.pos += 1;
        }
    }
};

// ------------------------------------------------------------------ decodificador

const Comp = struct {
    id: u8,
    h: u32,
    v: u32,
    tq: u8,
    td: u8 = 0,
    ta: u8 = 0,
    bw: usize = 0, // bloques por fila (hasta completar las MCU)
    bh: usize = 0,
    cw: usize = 0, // muestras reales
    ch: usize = 0,
    coefs: []i16 = &.{},
    pred: i32 = 0,
};

const Dec = struct {
    gpa: std.mem.Allocator,
    w: usize = 0,
    h: usize = 0,
    nc: usize = 0,
    comps: [4]Comp = undefined,
    hmax: u32 = 1,
    vmax: u32 = 1,
    mcux: usize = 0,
    mcuy: usize = 0,
    progressive: bool = false,
    qt: [4][64]u16 = [_][64]u16{[_]u16{1} ** 64} ** 4,
    dc: [4]Huff = [_]Huff{.{}} ** 4,
    ac: [4]Huff = [_]Huff{.{}} ** 4,
    restart: u32 = 0,
    adobe: bool = false,
    transform: i32 = -1,
    eobrun: u32 = 0,
    frame: bool = false,
    scale_shift: u3 = 0, // 0=1/1 (8x8), 1=1/2 (4x4), 2=1/4 (2x2), 3=1/8 (1x1)
    q_aan: [4][64]f32 = undefined,
    planes: [4][]u8 = .{ &.{}, &.{}, &.{}, &.{} },
    direct_done: bool = false,
    scan_blocks: u64 = 0,

    fn deinit(d: *Dec) void {
        if (!d.frame) return;
        for (d.comps[0..d.nc]) |c| if (c.coefs.len > 0) d.gpa.free(c.coefs);
        for (d.planes[0..d.nc]) |p| if (p.len > 0) d.gpa.free(p);
    }

    const MAX_MEM_BYTES: u64 = 512 << 20;
    const MAX_SCANS: usize = 1024;
    /// Presupuesto total de bloques decodificados en barridos progresivos (evita cuelgues con 1024 SOS sobre imágenes grandes).
    const MAX_SCAN_BLOCKS: u64 = 64_000_000;

    fn ensureCoefs(d: *Dec) !void {
        var total: u64 = 0;
        for (d.comps[0..d.nc]) |c| {
            total +|= @as(u64, c.bw) *| @as(u64, c.bh) *| (64 * @sizeOf(i16));
        }
        if (total > MAX_MEM_BYTES) return error.TooBig;
        for (d.comps[0..d.nc]) |*c| {
            if (c.coefs.len == 0) {
                c.coefs = try d.gpa.alloc(i16, c.bw * c.bh * 64);
                @memset(c.coefs, 0);
            }
        }
    }

    fn ensurePlanes(d: *Dec) !void {
        const bs: usize = @as(usize, 8) >> d.scale_shift;
        var total: u64 = 0;
        for (d.comps[0..d.nc]) |c| {
            total +|= @as(u64, c.bw) *| @as(u64, bs) *| @as(u64, c.bh) *| @as(u64, bs);
        }
        if (total > MAX_MEM_BYTES) return error.TooBig;
        for (d.comps[0..d.nc], 0..) |c, i| {
            if (d.planes[i].len == 0) {
                d.planes[i] = try d.gpa.alloc(u8, c.bw * bs * c.bh * bs);
                @memset(d.planes[i], 128);
            }
        }
    }

    fn prepQuant(d: *Dec) void {
        for (0..4) |t| {
            for (0..8) |v| {
                for (0..8) |u| {
                    d.q_aan[t][v * 8 + u] = @as(f32, @floatFromInt(d.qt[t][v * 8 + u])) * AAN_SCALE[v] * AAN_SCALE[u] * 0.125;
                }
            }
        }
    }

    fn sof(d: *Dec, seg: []const u8, progressive: bool) !void {
        if (d.frame) return error.BadJpeg;
        if (seg.len < 6) return error.BadJpeg;
        if (seg[0] != 8) return error.Unsupported; // 12 bits
        d.h = be16(seg[1..]);
        d.w = be16(seg[3..]);
        d.nc = seg[5];
        if (d.w == 0 or d.h == 0) return error.Unsupported; // DNL
        if (!(d.nc == 1 or d.nc == 3 or d.nc == 4)) return error.Unsupported;
        if (seg.len < 6 + 3 * d.nc) return error.BadJpeg;
        if (d.w * d.h > (1 << 28)) return error.TooBig;
        d.progressive = progressive;
        for (0..d.nc) |i| {
            const p = seg[6 + 3 * i ..];
            const hh: u32 = p[1] >> 4;
            const vv: u32 = p[1] & 15;
            if (hh < 1 or hh > 4 or vv < 1 or vv > 4 or p[2] > 3) return error.BadJpeg;
            d.comps[i] = .{ .id = p[0], .h = hh, .v = vv, .tq = p[2] };
            d.hmax = @max(d.hmax, hh);
            d.vmax = @max(d.vmax, vv);
        }
        if (d.nc == 1) {
            // un solo componente: la MCU es un bloque, sea cual sea su muestreo
            d.comps[0].h = 1;
            d.comps[0].v = 1;
            d.hmax = 1;
            d.vmax = 1;
        }
        d.mcux = (d.w + 8 * d.hmax - 1) / (8 * d.hmax);
        d.mcuy = (d.h + 8 * d.vmax - 1) / (8 * d.vmax);
        // Solo usar IDCT escalada si la imagen tiene tamaño suficiente
        while (d.scale_shift > 0) {
            const sc: usize = @as(usize, 1) << d.scale_shift;
            if (d.w >= 16 * sc and d.h >= 16 * sc) break;
            d.scale_shift -= 1;
        }
        for (d.comps[0..d.nc]) |*c| {
            c.bw = d.mcux * c.h;
            c.bh = d.mcuy * c.v;
            c.cw = (d.w * c.h + d.hmax - 1) / d.hmax;
            c.ch = (d.h * c.v + d.vmax - 1) / d.vmax;
        }
        d.frame = true;
    }

    fn dht(d: *Dec, seg: []const u8) !void {
        var p: usize = 0;
        while (p + 17 <= seg.len) {
            const tc = seg[p] >> 4;
            const th = seg[p] & 15;
            if (tc > 1 or th > 3) return error.BadJpeg;
            const counts = seg[p + 1 .. p + 17];
            var total: usize = 0;
            for (counts) |c| total += c;
            if (total > 256 or p + 17 + total > seg.len) return error.BadJpeg;
            const t = if (tc == 0) &d.dc[th] else &d.ac[th];
            try t.build(counts, seg[p + 17 .. p + 17 + total]);
            p += 17 + total;
        }
    }

    fn dqt(d: *Dec, seg: []const u8) !void {
        var p: usize = 0;
        while (p < seg.len) {
            const pq = seg[p] >> 4;
            const tq = seg[p] & 15;
            if (tq > 3) return error.BadJpeg;
            p += 1;
            const sz: usize = if (pq == 0) 64 else 128;
            if (p + sz > seg.len) return error.BadJpeg;
            for (0..64) |i| {
                d.qt[tq][ZZ[i]] = if (pq == 0) seg[p + i] else @intCast(be16(seg[p + 2 * i ..]));
            }
            p += sz;
        }
    }

    /// Un barrido (SOS): devuelve dónde acaban sus datos.
    fn scan(d: *Dec, seg: []const u8, data: []const u8, start: usize) !usize {
        if (!d.frame or seg.len < 1) return error.BadJpeg;
        const ns = seg[0];
        if (ns < 1 or ns > 4 or seg.len < 1 + 2 * @as(usize, ns) + 3) return error.BadJpeg;
        var sc: [4]*Comp = undefined;
        for (0..ns) |i| {
            const id = seg[1 + 2 * i];
            const t = seg[2 + 2 * i];
            const c = for (d.comps[0..d.nc]) |*c| {
                if (c.id == id) break c;
            } else return error.BadJpeg;
            for (0..i) |prev| if (sc[prev] == c) return error.BadJpeg;
            c.td = t >> 4;
            c.ta = t & 15;
            if (c.td > 3 or c.ta > 3) return error.BadJpeg;
            sc[i] = c;
        }
        const q = seg[1 + 2 * @as(usize, ns) ..];
        const ss: u32 = q[0];
        const se: u32 = @min(q[1], 63);
        const ah: u32 = q[2] >> 4;
        const al: u32 = q[2] & 15;
        if (!d.progressive) {
            if (ss != 0) return error.BadJpeg;
            if (d.direct_done) return start;
        } else if (ss == 0 and se != 0) return error.BadJpeg;
        for (sc[0..ns]) |c| c.pred = 0;
        d.eobrun = 0;
        var b = Bits{ .d = data, .pos = start };
        const S = Scan{ .ss = ss, .se = if (d.progressive) se else 63, .ah = ah, .al = al };
        // Camino directo para JPEG base entrelazado de un barrido: decodifica bloque a bloque
        // en la pila y ejecuta la IDCT escalada directo a `planes`, sin reservar decenas de MB en `coefs`.
        if (!d.progressive and ns == d.nc and !d.direct_done) {
            for (sc[0..ns]) |c| {
                if (!d.dc[c.td].ok or !d.ac[c.ta].ok) return error.BadHuffman;
            }
            try d.ensurePlanes();
            d.prepQuant();
            const bs: usize = @as(usize, 8) >> d.scale_shift;
            var sc_idx: [4]usize = undefined;
            for (0..ns) |i| sc_idx[i] = (@intFromPtr(sc[i]) - @intFromPtr(&d.comps[0])) / @sizeOf(Comp);
            // Decodificación Huffman + IDCT en paralelo por intervalos de reinicio (DRI / RST0..RST7):
            // cada segmento reinicia predictores DC y frontera de bits, así que es 100% independiente.
            const total_mcus: usize = if (ns == 1)
                ((sc[0].cw + 7) / 8) *| ((sc[0].ch + 7) / 8)
            else
                d.mcux *| d.mcuy;
            if (d.restart > 0 and parallel.threadCount() > 1 and total_mcus > d.restart *| 3 and data.len - start >= 32768) dri_par: {
                const nseg = (total_mcus - 1) / d.restart + 1;
                if (nseg < 4 or nseg > 65536) break :dri_par;
                var seg_starts = d.gpa.alloc(usize, nseg) catch break :dri_par;
                defer d.gpa.free(seg_starts);
                var seg_ends = d.gpa.alloc(usize, nseg) catch break :dri_par;
                defer d.gpa.free(seg_ends);
                var si: usize = 0;
                seg_starts[0] = start;
                var pos: usize = start;
                var exp_rst: u8 = 0;
                var scan_end: usize = data.len;
                var ok_dri = true;
                while (pos < data.len) {
                    const ff = std.mem.indexOfScalarPos(u8, data, pos, 0xFF) orelse break;
                    // Saltar bytes de relleno 0xFF consecutivos (ISO/IEC 10918-1 §B.1.1.2)
                    var mpos = ff + 1;
                    while (mpos < data.len and data[mpos] == 0xFF) mpos += 1;
                    if (mpos >= data.len) break;
                    const mk = data[mpos];
                    if (mk == 0x00) {
                        pos = mpos + 1;
                        continue;
                    }
                    if (mk >= 0xD0 and mk <= 0xD7) {
                        if ((mk & 7) != (exp_rst & 7) or si + 1 >= nseg) {
                            ok_dri = false;
                            break;
                        }
                        seg_ends[si] = ff;
                        si += 1;
                        seg_starts[si] = mpos + 1;
                        exp_rst +%= 1;
                        pos = mpos + 1;
                        continue;
                    }
                    scan_end = ff;
                    break;
                }
                if (!ok_dri or si + 1 != nseg) break :dri_par;
                seg_ends[si] = scan_end;
                for (0..ns) |i| @memset(d.planes[sc_idx[i]], 128);
                const DriJob = struct {
                    d: *const Dec,
                    data: []const u8,
                    sc: [4]Comp,
                    sc_idx: [4]usize,
                    ns: usize,
                    bs: usize,
                    total_mcus: usize,
                    nbx1: usize,
                    starts: []const usize,
                    ends: []const usize,
                    fn run(j: *const @This(), idx: usize) void {
                        var lcomps = j.sc;
                        for (0..j.ns) |i| lcomps[i].pred = 0;
                        var lb = Bits{ .d = j.data[0..j.ends[idx]], .pos = j.starts[idx] };
                        const mcu0 = idx * j.d.restart;
                        const mcu1 = @min(j.total_mcus, mcu0 + j.d.restart);
                        if (j.ns == 1) {
                            const c = &lcomps[0];
                            const stride = c.bw * j.bs;
                            const plane = j.d.planes[j.sc_idx[0]];
                            for (mcu0..mcu1) |mcu| {
                                const by = mcu / j.nbx1;
                                const bx = mcu % j.nbx1;
                                j.d.decodeDirectBlock(&lb, c, plane[by * j.bs * stride + bx * j.bs ..], stride) catch break;
                            }
                        } else {
                            for (mcu0..mcu1) |mcu| {
                                const my = mcu / j.d.mcux;
                                const mx = mcu % j.d.mcux;
                                for (0..j.ns) |i| {
                                    const c = &lcomps[i];
                                    const stride = c.bw * j.bs;
                                    const plane = j.d.planes[j.sc_idx[i]];
                                    for (0..c.v) |v| for (0..c.h) |h| {
                                        const bx = mx * c.h + h;
                                        const by = my * c.v + v;
                                        j.d.decodeDirectBlock(&lb, c, plane[by * j.bs * stride + bx * j.bs ..], stride) catch return;
                                    };
                                }
                            }
                        }
                    }
                };
                var sc_copy: [4]Comp = undefined;
                for (0..ns) |i| sc_copy[i] = sc[i].*;
                const job = DriJob{
                    .d = d,
                    .data = data,
                    .sc = sc_copy,
                    .sc_idx = sc_idx,
                    .ns = ns,
                    .bs = bs,
                    .total_mcus = total_mcus,
                    .nbx1 = if (ns == 1) (sc[0].cw + 7) / 8 else 1,
                    .starts = seg_starts,
                    .ends = seg_ends,
                };
                parallel.forEach(nseg, &job, DriJob.run);
                d.direct_done = true;
                return scan_end;
            }
            var count: usize = 0;
            if (ns == 1) {
                const c = sc[0];
                const ci = sc_idx[0];
                const nbx = (c.cw + 7) / 8;
                const nby = (c.ch + 7) / 8;
                const stride = c.bw * bs;
                const plane = d.planes[ci];
                @memset(plane, 128);
                const use_par_1 = d.scale_shift <= 1 and nby >= 4 and nbx *| nby >= 2048 and parallel.threadCount() > 1 and nbx <= (1 << 16);
                if (use_par_1) par1: {
                    if (d.scale_shift == 0) {
                        const batch_rows = std.math.clamp(@max(@as(usize, 1), 16384 / nbx), 4, nby);
                        const batch_blks = batch_rows *| nbx;
                        if (batch_blks == 0 or batch_blks *| @sizeOf([64]i16) > (8 << 20)) break :par1;
                        const coefs_buf = d.gpa.alloc([64]i16, batch_blks) catch break :par1;
                        defer d.gpa.free(coefs_buf);
                        const has_ac_buf = d.gpa.alloc(u8, batch_blks) catch break :par1;
                        defer d.gpa.free(has_ac_buf);
                        const Job1 = struct {
                            d: *const Dec,
                            c: *const Comp,
                            plane: []u8,
                            stride: usize,
                            nbx: usize,
                            by0: usize,
                            coefs: []const [64]i16,
                            has_ac: []const u8,
                            fn run(j: *const @This(), r_off: usize) void {
                                const by = j.by0 + r_off;
                                var bi = r_off * j.nbx;
                                for (0..j.nbx) |bx| {
                                    idct8(&j.coefs[bi], j.has_ac[bi] != 0, &j.d.q_aan[j.c.tq], j.d.qt[j.c.tq][0], j.plane[by * 8 * j.stride + bx * 8 ..], j.stride);
                                    bi += 1;
                                }
                            }
                        };
                        var by0: usize = 0;
                        var aborted = false;
                        while (by0 < nby and !aborted) {
                            const rows = @min(batch_rows, nby - by0);
                            var bi: usize = 0;
                            var rows_full: usize = 0;
                            fill1: for (0..rows) |_| {
                                for (0..nbx) |_| {
                                    if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                                        b.restart();
                                        c.pred = 0;
                                        d.eobrun = 0;
                                    }
                                    count += 1;
                                    const hac = d.decodeBlockFast(&b, c, &coefs_buf[bi]) catch {
                                        aborted = true;
                                        break :fill1;
                                    };
                                    has_ac_buf[bi] = @intFromBool(hac);
                                    bi += 1;
                                }
                                rows_full += 1;
                            }
                            if (rows_full > 0) {
                                const bj = Job1{ .d = d, .c = c, .plane = plane, .stride = stride, .nbx = nbx, .by0 = by0, .coefs = coefs_buf, .has_ac = has_ac_buf };
                                parallel.forEach(rows_full, &bj, Job1.run);
                            }
                            if (aborted and bi > rows_full * nbx) {
                                const by = by0 + rows_full;
                                const k0 = rows_full * nbx;
                                for (0..bi - k0) |bx| {
                                    idct8(&coefs_buf[k0 + bx], has_ac_buf[k0 + bx] != 0, &d.q_aan[c.tq], d.qt[c.tq][0], plane[by * 8 * stride + bx * 8 ..], stride);
                                }
                            }
                            by0 += rows_full;
                        }
                        d.direct_done = true;
                        return b.pos;
                    } else if (d.scale_shift == 1) {
                        const batch_rows = std.math.clamp(@max(@as(usize, 1), 32768 / nbx), 4, nby);
                        const batch_blks = batch_rows *| nbx;
                        if (batch_blks == 0 or batch_blks *| @sizeOf([16]i16) > (8 << 20)) break :par1;
                        const coefs_buf = d.gpa.alloc([16]i16, batch_blks) catch break :par1;
                        defer d.gpa.free(coefs_buf);
                        const has_ac_buf = d.gpa.alloc(u8, batch_blks) catch break :par1;
                        defer d.gpa.free(has_ac_buf);
                        const Job1s = struct {
                            d: *const Dec,
                            c: *const Comp,
                            plane: []u8,
                            stride: usize,
                            nbx: usize,
                            by0: usize,
                            coefs: []const [16]i16,
                            has_ac: []const u8,
                            fn run(j: *const @This(), r_off: usize) void {
                                const by = j.by0 + r_off;
                                var bi = r_off * j.nbx;
                                for (0..j.nbx) |bx| {
                                    idct4(&j.coefs[bi], j.has_ac[bi] != 0, &j.d.qt[j.c.tq], j.plane[by * 4 * j.stride + bx * 4 ..], j.stride);
                                    bi += 1;
                                }
                            }
                        };
                        var by0: usize = 0;
                        var aborted = false;
                        while (by0 < nby and !aborted) {
                            const rows = @min(batch_rows, nby - by0);
                            var bi: usize = 0;
                            var rows_full: usize = 0;
                            fill1s: for (0..rows) |_| {
                                for (0..nbx) |_| {
                                    if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                                        b.restart();
                                        c.pred = 0;
                                        d.eobrun = 0;
                                    }
                                    count += 1;
                                    const hac = d.decodeBlockFast4(&b, c, &coefs_buf[bi]) catch {
                                        aborted = true;
                                        break :fill1s;
                                    };
                                    has_ac_buf[bi] = @intFromBool(hac);
                                    bi += 1;
                                }
                                rows_full += 1;
                            }
                            if (rows_full > 0) {
                                const bj = Job1s{ .d = d, .c = c, .plane = plane, .stride = stride, .nbx = nbx, .by0 = by0, .coefs = coefs_buf, .has_ac = has_ac_buf };
                                parallel.forEach(rows_full, &bj, Job1s.run);
                            }
                            if (aborted and bi > rows_full * nbx) {
                                const by = by0 + rows_full;
                                const k0 = rows_full * nbx;
                                for (0..bi - k0) |bx| {
                                    idct4(&coefs_buf[k0 + bx], has_ac_buf[k0 + bx] != 0, &d.qt[c.tq], plane[by * 4 * stride + bx * 4 ..], stride);
                                }
                            }
                            by0 += rows_full;
                        }
                        d.direct_done = true;
                        return b.pos;
                    }
                }
                outer1: for (0..nby) |by| {
                    for (0..nbx) |bx| {
                        if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                            b.restart();
                            c.pred = 0;
                            d.eobrun = 0;
                        }
                        count += 1;
                        d.decodeDirectBlock(&b, c, plane[by * bs * stride + bx * bs ..], stride) catch break :outer1;
                    }
                }
            } else {
                for (0..ns) |i| @memset(d.planes[sc_idx[i]], 128);
                // Para imágenes grandes a escala 1:1 o 1/2 con varios hilos: decodificar Huffman por
                // tiras de filas de MCU (~1-2 MiB en L3) y ejecutar la IDCT en paralelo.
                var blks_per_mcu: usize = 0;
                for (sc[0..ns]) |c| blks_per_mcu += c.h * c.v;
                const use_par_idct = d.scale_shift <= 1 and d.mcuy >= 4 and d.mcux *| d.mcuy >= 2048 and parallel.threadCount() > 1 and blks_per_mcu > 0;
                if (use_par_idct and d.scale_shift == 1) par4: {
                    const blks_per_row = d.mcux *| blks_per_mcu;
                    if (blks_per_row == 0 or blks_per_row > (1 << 16)) break :par4;
                    const batch_rows = std.math.clamp(@max(@as(usize, 1), 32768 / blks_per_row), 4, d.mcuy);
                    const batch_blks = batch_rows *| blks_per_row;
                    if (batch_blks == 0 or batch_blks *| @sizeOf([16]i16) > (8 << 20)) break :par4;
                    const coefs_buf = d.gpa.alloc([16]i16, batch_blks) catch break :par4;
                    defer d.gpa.free(coefs_buf);
                    const has_ac_buf = d.gpa.alloc(u8, batch_blks) catch break :par4;
                    defer d.gpa.free(has_ac_buf);
                    const BatchJob4 = struct {
                        d: *const Dec,
                        sc: [4]*Comp,
                        sc_idx: [4]usize,
                        ns: usize,
                        blks_per_row: usize,
                        my0: usize,
                        coefs: []const [16]i16,
                        has_ac: []const u8,
                        fn run(j: *const @This(), r_off: usize) void {
                            const my = j.my0 + r_off;
                            var bi = r_off * j.blks_per_row;
                            for (0..j.d.mcux) |mx| {
                                for (0..j.ns) |i| {
                                    const c = j.sc[i];
                                    const ci = j.sc_idx[i];
                                    const stride = c.bw * 4;
                                    const plane = j.d.planes[ci];
                                    for (0..c.v) |v| for (0..c.h) |h| {
                                        const bx = mx * c.h + h;
                                        const by = my * c.v + v;
                                        idct4(&j.coefs[bi], j.has_ac[bi] != 0, &j.d.qt[c.tq], plane[by * 4 * stride + bx * 4 ..], stride);
                                        bi += 1;
                                    };
                                }
                            }
                        }
                    };
                    var my0: usize = 0;
                    var aborted = false;
                    while (my0 < d.mcuy and !aborted) {
                        const rows = @min(batch_rows, d.mcuy - my0);
                        var bi: usize = 0;
                        var rows_full: usize = 0;
                        fill_batch4: for (0..rows) |_| {
                            for (0..d.mcux) |_| {
                                if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                                    b.restart();
                                    for (sc[0..ns]) |c| c.pred = 0;
                                    d.eobrun = 0;
                                }
                                count += 1;
                                for (sc[0..ns]) |c| {
                                    for (0..c.v * c.h) |_| {
                                        const hac = d.decodeBlockFast4(&b, c, &coefs_buf[bi]) catch {
                                            aborted = true;
                                            break :fill_batch4;
                                        };
                                        has_ac_buf[bi] = @intFromBool(hac);
                                        bi += 1;
                                    }
                                }
                            }
                            rows_full += 1;
                        }
                        if (rows_full > 0) {
                            const bj = BatchJob4{
                                .d = d,
                                .sc = sc,
                                .sc_idx = sc_idx,
                                .ns = ns,
                                .blks_per_row = blks_per_row,
                                .my0 = my0,
                                .coefs = coefs_buf,
                                .has_ac = has_ac_buf,
                            };
                            parallel.forEach(rows_full, &bj, BatchJob4.run);
                        }
                        if (aborted and bi > rows_full * blks_per_row) {
                            const my = my0 + rows_full;
                            var k_idx = rows_full * blks_per_row;
                            partial4: for (0..d.mcux) |mx| {
                                for (0..ns) |i| {
                                    const c = sc[i];
                                    const ci = sc_idx[i];
                                    const stride = c.bw * 4;
                                    const plane = d.planes[ci];
                                    for (0..c.v) |v| for (0..c.h) |h| {
                                        if (k_idx >= bi) break :partial4;
                                        const bx = mx * c.h + h;
                                        const by = my * c.v + v;
                                        idct4(&coefs_buf[k_idx], has_ac_buf[k_idx] != 0, &d.qt[c.tq], plane[by * 4 * stride + bx * 4 ..], stride);
                                        k_idx += 1;
                                    };
                                }
                            }
                        }
                        my0 += rows_full;
                    }
                    d.direct_done = true;
                    return b.pos;
                } else if (use_par_idct) par: {
                    const blks_per_row = d.mcux *| blks_per_mcu;
                    if (blks_per_row == 0 or blks_per_row > (1 << 16)) break :par;
                    const batch_rows = std.math.clamp(@max(@as(usize, 1), 16384 / blks_per_row), 4, d.mcuy);
                    const batch_blks = batch_rows *| blks_per_row;
                    if (batch_blks == 0 or batch_blks *| @sizeOf([64]i16) > (8 << 20)) break :par;
                    const coefs_buf = d.gpa.alloc([64]i16, batch_blks) catch break :par;
                    defer d.gpa.free(coefs_buf);
                    const has_ac_buf = d.gpa.alloc(u8, batch_blks) catch break :par;
                    defer d.gpa.free(has_ac_buf);
                    const BatchJob = struct {
                        d: *const Dec,
                        sc: [4]*Comp,
                        sc_idx: [4]usize,
                        ns: usize,
                        blks_per_row: usize,
                        my0: usize,
                        coefs: []const [64]i16,
                        has_ac: []const u8,
                        fn run(j: *const @This(), r_off: usize) void {
                            const my = j.my0 + r_off;
                            var bi = r_off * j.blks_per_row;
                            for (0..j.d.mcux) |mx| {
                                for (0..j.ns) |i| {
                                    const c = j.sc[i];
                                    const ci = j.sc_idx[i];
                                    const stride = c.bw * 8;
                                    const plane = j.d.planes[ci];
                                    for (0..c.v) |v| for (0..c.h) |h| {
                                        const bx = mx * c.h + h;
                                        const by = my * c.v + v;
                                        idct8(&j.coefs[bi], j.has_ac[bi] != 0, &j.d.q_aan[c.tq], j.d.qt[c.tq][0], plane[by * 8 * stride + bx * 8 ..], stride);
                                        bi += 1;
                                    };
                                }
                            }
                        }
                    };
                    var my0: usize = 0;
                    var aborted = false;
                    while (my0 < d.mcuy and !aborted) {
                        const rows = @min(batch_rows, d.mcuy - my0);
                        var bi: usize = 0;
                        var rows_full: usize = 0;
                        fill_batch: for (0..rows) |r_off| {
                            _ = r_off;
                            for (0..d.mcux) |_| {
                                if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                                    b.restart();
                                    for (sc[0..ns]) |c| c.pred = 0;
                                    d.eobrun = 0;
                                }
                                count += 1;
                                for (sc[0..ns]) |c| {
                                    for (0..c.v * c.h) |_| {
                                        const hac = d.decodeBlockFast(&b, c, &coefs_buf[bi]) catch {
                                            aborted = true;
                                            break :fill_batch;
                                        };
                                        has_ac_buf[bi] = @intFromBool(hac);
                                        bi += 1;
                                    }
                                }
                            }
                            rows_full += 1;
                        }
                        if (rows_full > 0) {
                            const bj = BatchJob{
                                .d = d,
                                .sc = sc,
                                .sc_idx = sc_idx,
                                .ns = ns,
                                .blks_per_row = blks_per_row,
                                .my0 = my0,
                                .coefs = coefs_buf,
                                .has_ac = has_ac_buf,
                            };
                            parallel.forEach(rows_full, &bj, BatchJob.run);
                        }
                        // Si se truncó a mitad de una fila parcial, emitir los bloques válidos de esa fila
                        if (aborted and bi > rows_full * blks_per_row) {
                            const my = my0 + rows_full;
                            var k_idx = rows_full * blks_per_row;
                            partial: for (0..d.mcux) |mx| {
                                for (0..ns) |i| {
                                    const c = sc[i];
                                    const ci = sc_idx[i];
                                    const stride = c.bw * 8;
                                    const plane = d.planes[ci];
                                    for (0..c.v) |v| for (0..c.h) |h| {
                                        if (k_idx >= bi) break :partial;
                                        const bx = mx * c.h + h;
                                        const by = my * c.v + v;
                                        idct8(&coefs_buf[k_idx], has_ac_buf[k_idx] != 0, &d.q_aan[c.tq], d.qt[c.tq][0], plane[by * 8 * stride + bx * 8 ..], stride);
                                        k_idx += 1;
                                    };
                                }
                            }
                        }
                        my0 += rows_full;
                    }
                    d.direct_done = true;
                    return b.pos;
                }
                outer2: for (0..d.mcuy) |my| {
                    for (0..d.mcux) |mx| {
                        if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                            b.restart();
                            for (sc[0..ns]) |c| c.pred = 0;
                            d.eobrun = 0;
                        }
                        count += 1;
                        for (sc[0..ns], 0..) |c, i| {
                            const ci = sc_idx[i];
                            const stride = c.bw * bs;
                            const plane = d.planes[ci];
                            for (0..c.v) |v| for (0..c.h) |h| {
                                const bx = mx * c.h + h;
                                const by = my * c.v + v;
                                d.decodeDirectBlock(&b, c, plane[by * bs * stride + bx * bs ..], stride) catch break :outer2;
                            };
                        }
                    }
                }
            }
            d.direct_done = true;
            return b.pos;
        }
        try d.ensureCoefs();
        var scan_blks: u64 = 0;
        if (ns == 1) {
            const c = sc[0];
            scan_blks = @as(u64, (c.cw + 7) / 8) *| @as(u64, (c.ch + 7) / 8);
        } else {
            var per_mcu: u64 = 0;
            for (sc[0..ns]) |c| per_mcu +|= @as(u64, c.h) *| @as(u64, c.v);
            scan_blks = @as(u64, d.mcux) *| @as(u64, d.mcuy) *| per_mcu;
        }
        if (d.scan_blocks +| scan_blks > MAX_SCAN_BLOCKS) return error.TooBig;
        d.scan_blocks +|= scan_blks;
        var count: usize = 0;
        if (ns == 1) {
            const c = sc[0];
            const nbx = (c.cw + 7) / 8;
            const nby = (c.ch + 7) / 8;
            outer: for (0..nby) |by| {
                for (0..nbx) |bx| {
                    if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                        b.restart();
                        c.pred = 0;
                        d.eobrun = 0;
                    }
                    count += 1;
                    const blk = c.coefs[(by * c.bw + bx) * 64 ..][0..64];
                    d.block(&b, c, blk, S) catch break :outer;
                }
            }
        } else {
            outer: for (0..d.mcuy) |my| {
                for (0..d.mcux) |mx| {
                    if (d.restart > 0 and count > 0 and count % d.restart == 0) {
                        b.restart();
                        for (sc[0..ns]) |c| c.pred = 0;
                        d.eobrun = 0;
                    }
                    count += 1;
                    for (sc[0..ns]) |c| {
                        for (0..c.v) |v| for (0..c.h) |h| {
                            const bx = mx * c.h + h;
                            const by = my * c.v + v;
                            const blk = c.coefs[(by * c.bw + bx) * 64 ..][0..64];
                            d.block(&b, c, blk, S) catch break :outer;
                        };
                    }
                }
            }
        }
        return b.pos;
    }

    const Scan = struct { ss: u32, se: u32, ah: u32, al: u32 };

    inline fn block(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16, s: Scan) !void {
        if (!d.progressive) return d.blockSeq(b, c, blk);
        if (s.ss == 0) {
            // DC
            if (s.ah == 0) {
                const t = try b.huff(&d.dc[c.td]);
                c.pred +%= b.extend(t);
                blk[0] = @truncate(c.pred *% (@as(i32, 1) << @intCast(s.al)));
            } else if (b.bit()) {
                blk[0] |= @truncate(@as(i32, 1) << @intCast(s.al));
            }
            return;
        }
        if (s.ah == 0) return d.acFirst(b, c, blk, s);
        return d.acRefine(b, c, blk, s);
    }

    inline fn decodeDirectBlock(d: *const Dec, b: *Bits, c: *Comp, out: []u8, stride: usize) !void {
        const dct = &d.dc[c.td];
        const act = &d.ac[c.ta];
        const t = try b.huffFast(dct);
        c.pred +%= b.extend(t);
        const dc_val: i16 = @truncate(c.pred);
        switch (d.scale_shift) {
            3 => {
                // 1/8 (1x1): solo DC; saltar AC usando `ac_fast` sin escribir ni extender
                var k: u32 = 1;
                while (k < 64) {
                    if (b.n < 32) b.fill();
                    const ent = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
                    if (ent != 0) {
                        const bits: u32 = @intCast(ent & 0xFF);
                        const run: u32 = @intCast((ent >> 8) & 0x1F);
                        b.consume(bits);
                        if (run == 31) break;
                        if (run == 16) {
                            k += 16;
                            continue;
                        }
                        k += run;
                        if (k > 63) return error.BadJpeg;
                        k += 1;
                        continue;
                    }
                    const rs = try b.huffFast(act);
                    const r = rs >> 4;
                    const sz = rs & 15;
                    if (sz == 0) {
                        if (r != 15) break;
                        k += 16;
                        continue;
                    }
                    k += r;
                    if (k > 63) return error.BadJpeg;
                    b.skip(sz);
                    k += 1;
                }
                const dc = @as(f32, @floatFromInt(@as(i32, dc_val) * d.qt[c.tq][0])) * 0.125 + 128.0;
                out[0] = @intFromFloat(std.math.clamp(@round(dc), 0, 255));
                return;
            },
            2 => {
                // 1/4 (2x2): solo coeficientes (0,0), (0,1), (1,0), (1,1) -> k <= 4
                var c2 = [4]i16{ dc_val, 0, 0, 0 };
                var has_ac = false;
                var k: u32 = 1;
                while (k < 64) {
                    if (b.n < 32) b.fill();
                    const ent = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
                    if (ent != 0) {
                        const bits: u32 = @intCast(ent & 0xFF);
                        const run: u32 = @intCast((ent >> 8) & 0x1F);
                        b.consume(bits);
                        if (run == 31) break;
                        if (run == 16) {
                            k += 16;
                            continue;
                        }
                        k += run;
                        if (k > 63) return error.BadJpeg;
                        if (k <= 4 and k != 3) {
                            const v: i16 = @intCast(ent >> 16);
                            if (v != 0) {
                                has_ac = true;
                                switch (k) {
                                    1 => c2[1] = v,
                                    2 => c2[2] = v,
                                    4 => c2[3] = v,
                                    else => unreachable,
                                }
                            }
                        }
                        k += 1;
                        continue;
                    }
                    const rs = try b.huffFast(act);
                    const r = rs >> 4;
                    const sz = rs & 15;
                    if (sz == 0) {
                        if (r != 15) break;
                        k += 16;
                        continue;
                    }
                    k += r;
                    if (k > 63) return error.BadJpeg;
                    if (k <= 4 and k != 3) {
                        const v: i16 = @truncate(b.extend(sz));
                        if (v != 0) {
                            has_ac = true;
                            switch (k) {
                                1 => c2[1] = v,
                                2 => c2[2] = v,
                                4 => c2[3] = v,
                                else => unreachable,
                            }
                        }
                    } else b.skip(sz);
                    k += 1;
                }
                idct2(&c2, has_ac, &d.qt[c.tq], out, stride);
                return;
            },
            1 => {
                // 1/2 (4x4): solo coeficientes en 4x4 superior izquierdo (k <= 27)
                var c4 = [_]i16{0} ** 16;
                c4[0] = dc_val;
                var has_ac = false;
                var k: u32 = 1;
                while (k < 64) {
                    if (b.n < 32) b.fill();
                    const ent = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
                    if (ent != 0) {
                        const bits: u32 = @intCast(ent & 0xFF);
                        const run: u32 = @intCast((ent >> 8) & 0x1F);
                        b.consume(bits);
                        if (run == 31) break;
                        if (run == 16) {
                            k += 16;
                            continue;
                        }
                        k += run;
                        if (k > 63) return error.BadJpeg;
                        if (k <= 27) {
                            const z = ZZ[k];
                            const row = z >> 3;
                            const col = z & 7;
                            if (row < 4 and col < 4) {
                                const v: i16 = @intCast(ent >> 16);
                                if (v != 0) {
                                    has_ac = true;
                                    c4[row * 4 + col] = v;
                                }
                            }
                        }
                        k += 1;
                        continue;
                    }
                    const rs = try b.huffFast(act);
                    const r = rs >> 4;
                    const sz = rs & 15;
                    if (sz == 0) {
                        if (r != 15) break;
                        k += 16;
                        continue;
                    }
                    k += r;
                    if (k > 63) return error.BadJpeg;
                    if (k <= 27) {
                        const z = ZZ[k];
                        const row = z >> 3;
                        const col = z & 7;
                        if (row < 4 and col < 4) {
                            const v: i16 = @truncate(b.extend(sz));
                            if (v != 0) {
                                has_ac = true;
                                c4[row * 4 + col] = v;
                            }
                        } else b.skip(sz);
                    } else b.skip(sz);
                    k += 1;
                }
                idct4(&c4, has_ac, &d.qt[c.tq], out, stride);
                return;
            },
            else => {
                var blk: [64]i16 = undefined;
                const has_ac = try d.decodeAcFast(b, c, dc_val, &blk);
                idct8(&blk, has_ac, &d.q_aan[c.tq], d.qt[c.tq][0], out, stride);
            },
        }
    }

    /// Decodifica DC + AC 4x4 (escala 1/2) de un bloque usando la tabla combinada `ac_fast`.
    inline fn decodeBlockFast4(d: *Dec, b: *Bits, c: *Comp, c4: *[16]i16) !bool {
        const dct = &d.dc[c.td];
        const act = &d.ac[c.ta];
        const t = try b.huffFast(dct);
        c.pred +%= b.extend(t);
        const dc_val: i16 = @truncate(c.pred);
        c4[0] = dc_val;
        if (b.n < 32) b.fill();
        const ent0 = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
        if (ent0 != 0 and ((ent0 >> 8) & 0x1F) == 31) {
            b.consume(@intCast(ent0 & 0xFF));
            return false;
        }
        @memset(c4[1..], 0);
        var has_ac = false;
        var k: u32 = 1;
        while (k < 64) {
            if (b.n < 32) b.fill();
            const ent = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
            if (ent != 0) {
                const bits: u32 = @intCast(ent & 0xFF);
                const run: u32 = @intCast((ent >> 8) & 0x1F);
                b.consume(bits);
                if (run == 31) break;
                if (run == 16) {
                    k += 16;
                    continue;
                }
                k += run;
                if (k > 63) return error.BadJpeg;
                if (k <= 27) {
                    const z = ZZ[k];
                    const row = z >> 3;
                    const col = z & 7;
                    if (row < 4 and col < 4) {
                        const v: i16 = @intCast(ent >> 16);
                        if (v != 0) {
                            has_ac = true;
                            c4[row * 4 + col] = v;
                        }
                    }
                }
                k += 1;
                continue;
            }
            const rs = try b.huffFast(act);
            const r = rs >> 4;
            const sz = rs & 15;
            if (sz == 0) {
                if (r != 15) break;
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.BadJpeg;
            if (k <= 27) {
                const z = ZZ[k];
                const row = z >> 3;
                const col = z & 7;
                if (row < 4 and col < 4) {
                    const v: i16 = @truncate(b.extend(sz));
                    if (v != 0) {
                        has_ac = true;
                        c4[row * 4 + col] = v;
                    }
                } else b.skip(sz);
            } else b.skip(sz);
            k += 1;
        }
        return has_ac;
    }

    /// Decodifica DC + AC de un bloque 8x8 usando la tabla combinada `ac_fast`.
    inline fn decodeBlockFast(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16) !bool {
        const dct = &d.dc[c.td];
        const t = try b.huffFast(dct);
        c.pred +%= b.extend(t);
        return d.decodeAcFast(b, c, @truncate(c.pred), blk);
    }

    /// Decodifica AC de un bloque 8x8 dado su DC, usando la tabla combinada `ac_fast`.
    /// Si el bloque solo tiene DC (primer símbolo AC = EOB), evita poner a cero `blk[1..64]`.
    inline fn decodeAcFast(d: *const Dec, b: *Bits, c: *Comp, dc_val: i16, blk: *[64]i16) !bool {
        const act = &d.ac[c.ta];
        blk[0] = dc_val;
        // Atajo DC-only: comprobar si el primer símbolo AC es EOB antes de limpiar blk[1..64]
        if (b.n < 32) b.fill();
        const ent0 = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
        if (ent0 != 0 and ((ent0 >> 8) & 0x1F) == 31) {
            b.consume(@intCast(ent0 & 0xFF));
            return false;
        }
        @memset(blk[1..], 0);
        var has_ac = false;
        var k: u32 = 1;
        while (k < 64) {
            if (b.n < 32) b.fill();
            const ent = act.ac_fast[@intCast(b.acc >> (64 - FAST))];
            if (ent != 0) {
                const bits: u32 = @intCast(ent & 0xFF);
                const run: u32 = @intCast((ent >> 8) & 0x1F);
                b.consume(bits);
                if (run == 31) break;
                if (run == 16) {
                    k += 16;
                    continue;
                }
                k += run;
                if (k > 63) return error.BadJpeg;
                const v: i16 = @intCast(ent >> 16);
                blk[ZZ[k]] = v;
                has_ac = true;
                k += 1;
                continue;
            }
            const rs = try b.huffFast(act);
            const r = rs >> 4;
            const sz = rs & 15;
            if (sz == 0) {
                if (r != 15) break;
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.BadJpeg;
            const v: i16 = @truncate(b.extend(sz));
            if (v != 0) {
                has_ac = true;
                blk[ZZ[k]] = v;
            }
            k += 1;
        }
        return has_ac;
    }

    inline fn blockSeq(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16) !void {
        const dct = &d.dc[c.td];
        const act = &d.ac[c.ta];
        if (!dct.ok or !act.ok) return error.BadHuffman;
        // blockSeq escribe en `c.coefs` ya puesto a cero, pero aseguramos blk[1..64] limpio si no era EOB
        _ = try d.decodeBlockFast(b, c, blk);
    }

    fn acFirst(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16, s: Scan) !void {
        if (d.eobrun > 0) {
            d.eobrun -= 1;
            return;
        }
        const act = &d.ac[c.ta];
        if (!act.ok) return error.BadHuffman;
        var k = s.ss;
        while (k <= s.se) {
            const rs = try b.huff(act);
            const r: u32 = rs >> 4;
            const sz: u32 = rs & 15;
            if (sz == 0) {
                if (r < 15) {
                    d.eobrun = (@as(u32, 1) << @intCast(r)) - 1;
                    if (r > 0) d.eobrun += b.get(r);
                    break;
                }
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.BadJpeg;
            blk[ZZ[k]] = @truncate(b.extend(sz) *% (@as(i32, 1) << @intCast(s.al)));
            k += 1;
        }
    }

    fn acRefine(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16, s: Scan) !void {
        const p1: i16 = @truncate(@as(i32, 1) << @intCast(s.al));
        const m1: i16 = -%p1;
        const act = &d.ac[c.ta];
        if (!act.ok) return error.BadHuffman;
        var k = s.ss;
        if (d.eobrun == 0) {
            while (k <= s.se) : (k += 1) {
                const rs = try b.huff(act);
                var r: i32 = rs >> 4;
                const sz: u32 = rs & 15;
                var val: i16 = 0;
                if (sz != 0) {
                    val = if (b.bit()) p1 else m1;
                } else if (r != 15) {
                    d.eobrun = @as(u32, 1) << @intCast(r);
                    if (r > 0) d.eobrun += b.get(@intCast(r));
                    break;
                }
                while (k <= s.se) {
                    const z = ZZ[k];
                    if (blk[z] != 0) {
                        if (b.bit() and (blk[z] & p1) == 0) blk[z] +%= if (blk[z] >= 0) p1 else m1;
                    } else {
                        if (r == 0) break;
                        r -= 1;
                    }
                    k += 1;
                }
                if (val != 0 and k <= s.se) blk[ZZ[k]] = val;
            }
        }
        if (d.eobrun > 0) {
            while (k <= s.se) : (k += 1) {
                const z = ZZ[k];
                if (blk[z] != 0 and b.bit() and (blk[z] & p1) == 0) blk[z] +%= if (blk[z] >= 0) p1 else m1;
            }
            d.eobrun -= 1;
        }
    }
};

fn be16(p: []const u8) usize {
    return (@as(usize, p[0]) << 8) | p[1];
}

// ------------------------------------------------------------------ IDCT y color

const V8 = @Vector(8, f32);
const V4 = @Vector(4, f32);

/// Factores de preescala AAN (Arai-Agui-Nakajima): a0 = 1, ak = cos(k·π/16)·√2.
const AAN_SCALE = [8]f32{
    1.0,
    1.387039845,
    1.306562965,
    1.175875602,
    1.0,
    0.785694958,
    0.541196100,
    0.275899379,
};

/// cols[u][x] = C(u)/2 · cos((2x+1)uπ/16)
const IDCT_COLS: [8][8]f32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [8][8]f32 = undefined;
    for (0..8) |u| {
        for (0..8) |x| {
            const cu: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            t[u][x] = @floatCast(0.5 * cu * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
        }
    }
    break :blk t;
};

/// Base 4x4 exacta como media 2x2 de IDCT_COLS (para reducción 1/2).
const IDCT4_COLS: [4]V4 = blk: {
    var t: [4]V4 = undefined;
    for (0..4) |u| {
        var a: [4]f32 = undefined;
        for (0..4) |x| a[x] = 0.5 * (IDCT_COLS[u][2 * x] + IDCT_COLS[u][2 * x + 1]);
        t[u] = a;
    }
    break :blk t;
};

/// Base 2x2 exacta como media 4x4 de IDCT_COLS (para reducción 1/4).
const IDCT2_COLS: [2][2]f32 = blk: {
    var t: [2][2]f32 = undefined;
    for (0..2) |u| {
        for (0..2) |x| {
            t[u][x] = 0.25 * (IDCT_COLS[u][4 * x] + IDCT_COLS[u][4 * x + 1] + IDCT_COLS[u][4 * x + 2] + IDCT_COLS[u][4 * x + 3]);
        }
    }
    break :blk t;
};

/// 1D AAN IDCT en paralelo sobre 8 carriles (`d[0..8]` son 8 filas/columnas simultáneas).
inline fn aan1d(d: *[8]V8) void {
    const tmp10 = d[0] + d[4];
    const tmp11 = d[0] - d[4];
    const tmp13 = d[2] + d[6];
    const tmp12 = (d[2] - d[6]) * @as(V8, @splat(1.414213562)) - tmp13;
    const tmp0 = tmp10 + tmp13;
    const tmp3 = tmp10 - tmp13;
    const tmp1 = tmp11 + tmp12;
    const tmp2 = tmp11 - tmp12;

    const z13 = d[5] + d[3];
    const z10 = d[5] - d[3];
    const z11 = d[1] + d[7];
    const z12 = d[1] - d[7];
    const tmp7 = z11 + z13;
    const tmp11o = (z11 - z13) * @as(V8, @splat(1.414213562));
    const z5 = (z10 + z12) * @as(V8, @splat(1.847759065));
    const tmp10o = @as(V8, @splat(1.082392200)) * z12 - z5;
    const tmp12o = @as(V8, @splat(-2.613125930)) * z10 + z5;
    const tmp6 = tmp12o - tmp7;
    const tmp5 = tmp11o - tmp6;
    const tmp4 = tmp10o + tmp5;

    d[0] = tmp0 + tmp7;
    d[7] = tmp0 - tmp7;
    d[1] = tmp1 + tmp6;
    d[6] = tmp1 - tmp6;
    d[2] = tmp2 + tmp5;
    d[5] = tmp2 - tmp5;
    d[3] = tmp3 - tmp4;
    d[4] = tmp3 + tmp4;
}

/// Transposición 8x8 de `V8` in-place mediante `@shuffle`.
inline fn transpose8(r: *[8]V8) void {
    const a0 = @shuffle(f32, r[0], r[1], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 4, ~@as(i32, 4), 5, ~@as(i32, 5) });
    const a1 = @shuffle(f32, r[0], r[1], [8]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
    const a2 = @shuffle(f32, r[2], r[3], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 4, ~@as(i32, 4), 5, ~@as(i32, 5) });
    const a3 = @shuffle(f32, r[2], r[3], [8]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
    const a4 = @shuffle(f32, r[4], r[5], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 4, ~@as(i32, 4), 5, ~@as(i32, 5) });
    const a5 = @shuffle(f32, r[4], r[5], [8]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
    const a6 = @shuffle(f32, r[6], r[7], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 4, ~@as(i32, 4), 5, ~@as(i32, 5) });
    const a7 = @shuffle(f32, r[6], r[7], [8]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });

    const b0 = @shuffle(f32, a0, a2, [8]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1), 4, 5, ~@as(i32, 4), ~@as(i32, 5) });
    const b1 = @shuffle(f32, a0, a2, [8]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3), 6, 7, ~@as(i32, 6), ~@as(i32, 7) });
    const b2 = @shuffle(f32, a1, a3, [8]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1), 4, 5, ~@as(i32, 4), ~@as(i32, 5) });
    const b3 = @shuffle(f32, a1, a3, [8]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3), 6, 7, ~@as(i32, 6), ~@as(i32, 7) });
    const b4 = @shuffle(f32, a4, a6, [8]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1), 4, 5, ~@as(i32, 4), ~@as(i32, 5) });
    const b5 = @shuffle(f32, a4, a6, [8]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3), 6, 7, ~@as(i32, 6), ~@as(i32, 7) });
    const b6 = @shuffle(f32, a5, a7, [8]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1), 4, 5, ~@as(i32, 4), ~@as(i32, 5) });
    const b7 = @shuffle(f32, a5, a7, [8]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3), 6, 7, ~@as(i32, 6), ~@as(i32, 7) });

    r[0] = @shuffle(f32, b0, b4, [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) });
    r[1] = @shuffle(f32, b1, b5, [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) });
    r[2] = @shuffle(f32, b2, b6, [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) });
    r[3] = @shuffle(f32, b3, b7, [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) });
    r[4] = @shuffle(f32, b0, b4, [8]i32{ 4, 5, 6, 7, ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) });
    r[5] = @shuffle(f32, b1, b5, [8]i32{ 4, 5, 6, 7, ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) });
    r[6] = @shuffle(f32, b2, b6, [8]i32{ 4, 5, 6, 7, ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) });
    r[7] = @shuffle(f32, b3, b7, [8]i32{ 4, 5, 6, 7, ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) });
}

/// Bloque de coeficientes (orden natural) -> 8x8 muestras en `out` (AAN separable SIMD).
fn idct8(coef: *const [64]i16, has_ac: bool, q_aan: *const [64]f32, q0: u16, out: []u8, stride: usize) void {
    if (!has_ac) {
        const dc = @as(f32, @floatFromInt(@as(i32, coef[0]) * q0)) * 0.125 + 128.0;
        const v: u8 = @intFromFloat(std.math.clamp(@round(dc), 0, 255));
        for (0..8) |y| @memset(out[y * stride ..][0..8], v);
        return;
    }
    var r: [8]V8 = undefined;
    inline for (0..8) |v| {
        const cv: @Vector(8, i16) = coef[v * 8 ..][0..8].*;
        const fv: V8 = @floatFromInt(cv);
        const qv: V8 = q_aan[v * 8 ..][0..8].*;
        r[v] = fv * qv;
    }
    // 1D IDCT por columnas (8 columnas en paralelo), transponer, 1D IDCT por filas, transponer
    aan1d(&r);
    transpose8(&r);
    aan1d(&r);
    transpose8(&r);
    const half: V8 = @splat(128.5);
    const zero: V8 = @splat(0);
    const maxv: V8 = @splat(255);
    inline for (0..8) |y| {
        const cl = @min(@max(@floor(r[y] + half), zero), maxv);
        const iv: @Vector(8, u8) = @intFromFloat(cl);
        out[y * stride ..][0..8].* = iv;
    }
}

/// IDCT 4x4 (reducción 1/2) sobre los coeficientes del cuadrante superior izquierdo.
fn idct4(c4: *const [16]i16, has_ac: bool, q: *const [64]u16, out: []u8, stride: usize) void {
    if (!has_ac) {
        const dc = @as(f32, @floatFromInt(@as(i32, c4[0]) * q[0])) * 0.125 + 128.0;
        const v: u8 = @intFromFloat(std.math.clamp(@round(dc), 0, 255));
        for (0..4) |y| @memset(out[y * stride ..][0..4], v);
        return;
    }
    var tmp: [4]V4 = undefined;
    inline for (0..4) |v| {
        var acc: V4 = @splat(0);
        inline for (0..4) |u| {
            const f = c4[v * 4 + u];
            if (f != 0) {
                const fv: f32 = @floatFromInt(@as(i32, f) * q[v * 8 + u]);
                acc += @as(V4, @splat(fv)) * IDCT4_COLS[u];
            }
        }
        tmp[v] = acc;
    }
    const half: V4 = @splat(128.5);
    const zero: V4 = @splat(0);
    const maxv: V4 = @splat(255);
    inline for (0..4) |y| {
        var acc: V4 = half;
        inline for (0..4) |v| acc += @as(V4, @splat(IDCT4_COLS[v][y])) * tmp[v];
        const cl = @min(@max(@floor(acc), zero), maxv);
        const iv: @Vector(4, u8) = @intFromFloat(cl);
        out[y * stride ..][0..4].* = iv;
    }
}

/// IDCT 2x2 (reducción 1/4) sobre los 4 coeficientes superiores izquierdos.
fn idct2(c2: *const [4]i16, has_ac: bool, q: *const [64]u16, out: []u8, stride: usize) void {
    const f00: f32 = @floatFromInt(@as(i32, c2[0]) * q[0]);
    if (!has_ac) {
        const v: u8 = @intFromFloat(std.math.clamp(@round(f00 * 0.125 + 128.0), 0, 255));
        out[0] = v;
        out[1] = v;
        out[stride] = v;
        out[stride + 1] = v;
        return;
    }
    const f01: f32 = @floatFromInt(@as(i32, c2[1]) * q[1]);
    const f10: f32 = @floatFromInt(@as(i32, c2[2]) * q[8]);
    const f11: f32 = @floatFromInt(@as(i32, c2[3]) * q[9]);
    const b0 = IDCT2_COLS[0][0];
    const b1 = IDCT2_COLS[1][0]; // IDCT2_COLS[1][1] == -b1
    const t00 = f00 * b0 + f01 * b1;
    const t01 = f00 * b0 - f01 * b1;
    const t10 = f10 * b0 + f11 * b1;
    const t11 = f10 * b0 - f11 * b1;
    out[0] = @intFromFloat(std.math.clamp(@floor(t00 * b0 + t10 * b1 + 128.5), 0, 255));
    out[1] = @intFromFloat(std.math.clamp(@floor(t01 * b0 + t11 * b1 + 128.5), 0, 255));
    out[stride] = @intFromFloat(std.math.clamp(@floor(t00 * b0 - t10 * b1 + 128.5), 0, 255));
    out[stride + 1] = @intFromFloat(std.math.clamp(@floor(t01 * b0 - t11 * b1 + 128.5), 0, 255));
}

fn idctBlockScaled(d: *const Dec, tq: u8, coef: *const [64]i16, out: []u8, stride: usize) void {
    switch (d.scale_shift) {
        3 => {
            const dc = @as(f32, @floatFromInt(@as(i32, coef[0]) * d.qt[tq][0])) * 0.125 + 128.0;
            out[0] = @intFromFloat(std.math.clamp(@round(dc), 0, 255));
        },
        2 => {
            const c2 = [4]i16{ coef[0], coef[1], coef[8], coef[9] };
            const has_ac = (c2[1] | c2[2] | c2[3]) != 0;
            idct2(&c2, has_ac, &d.qt[tq], out, stride);
        },
        1 => {
            var c4: [16]i16 = undefined;
            var ac: i16 = 0;
            inline for (0..4) |v| {
                inline for (0..4) |u| {
                    const val = coef[v * 8 + u];
                    c4[v * 4 + u] = val;
                    if (v != 0 or u != 0) ac |= val;
                }
            }
            idct4(&c4, ac != 0, &d.qt[tq], out, stride);
        },
        else => {
            var ac: i32 = 0;
            for (coef[1..]) |v| ac |= v;
            idct8(coef, ac != 0, &d.q_aan[tq], d.qt[tq][0], out, stride);
        },
    }
}

pub fn decode(gpa: std.mem.Allocator, data: []const u8) !Image {
    return decodeScaled(gpa, data, 0);
}

/// Decodifica JPEG con reducción opcional 1/(2^reduce) (0=1:1, 1=1/2, 2=1/4, 3=1/8).
pub fn decodeScaled(gpa: std.mem.Allocator, data: []const u8, reduce: u8) !Image {
    return decodeScaledOpt(gpa, data, reduce, false, null);
}

/// Igual que `decodeScaled`, pero cuando el JPEG tiene 3 componentes emite RGBA8 (alpha=255)
/// directamente en un único búfer sin necesidad de copia ni conversión RGB->RGBA posterior.
pub fn decodeScaledRgba(gpa: std.mem.Allocator, data: []const u8, reduce: u8) !Image {
    return decodeScaledOpt(gpa, data, reduce, true, null);
}

/// Decodifica JPEG permitiendo especificar `want_rgba` y `/ColorTransform` del diccionario `/DecodeParms`
/// de PDF (ISO 32000-1 §7.4.8: 0 = sin conversión YCbCr/YCCK, 1 = con conversión, null = deducir).
pub fn decodeScaledOpt(gpa: std.mem.Allocator, data: []const u8, reduce: u8, want_rgba: bool, color_transform: ?i32) !Image {
    return decodeScaledOptEx(gpa, data, reduce, want_rgba, color_transform, .none);
}

pub fn decodeScaledOptEx(gpa: std.mem.Allocator, data: []const u8, reduce: u8, want_rgba: bool, color_transform: ?i32, cmyk_mode: CmykMode) !Image {
    if (data.len < 4 or data[0] != 0xFF or data[1] != 0xD8) return error.BadJpeg;
    var d = Dec{ .gpa = gpa, .scale_shift = @intCast(@min(reduce, 3)) };
    defer d.deinit();
    var pos: usize = 2;
    var scans: usize = 0;
    while (pos < data.len) {
        // siguiente marcador
        while (pos < data.len and data[pos] != 0xFF) pos += 1;
        while (pos < data.len and data[pos] == 0xFF) pos += 1;
        if (pos >= data.len) break;
        const m = data[pos];
        pos += 1;
        switch (m) {
            0xD9 => break,
            0x00, 0x01, 0xD0...0xD8 => continue,
            else => {},
        }
        if (pos + 2 > data.len) break;
        const len = be16(data[pos..]);
        if (len < 2 or pos + len > data.len) {
            if (scans > 0) break;
            return error.BadJpeg;
        }
        const seg = data[pos + 2 .. pos + len];
        pos += len;
        switch (m) {
            0xC0, 0xC1 => try d.sof(seg, false),
            0xC2 => try d.sof(seg, true),
            0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.Unsupported,
            0xC4 => try d.dht(seg),
            0xDB => try d.dqt(seg),
            0xDD => {
                if (seg.len >= 2) d.restart = @intCast(be16(seg));
            },
            0xEE => {
                if (seg.len >= 12 and std.mem.eql(u8, seg[0..5], "Adobe")) {
                    d.adobe = true;
                    d.transform = seg[11];
                }
            },
            0xDA => {
                if (scans >= Dec.MAX_SCANS) return error.BadJpeg;
                pos = d.scan(seg, data, pos) catch |e| {
                    if (scans > 0) break;
                    return e;
                };
                scans += 1;
            },
            else => {},
        }
    }
    if (!d.frame or scans == 0) return error.BadJpeg;
    return output(&d, want_rgba, color_transform, cmyk_mode);
}

fn output(d: *Dec, want_rgba: bool, color_transform: ?i32, cmyk_mode: CmykMode) !Image {
    const gpa = d.gpa;
    const sc: usize = @as(usize, 1) << d.scale_shift;
    const bs: usize = @as(usize, 8) >> d.scale_shift;
    const out_w = (d.w + sc - 1) / sc;
    const out_h = (d.h + sc - 1) / sc;
    if (!d.direct_done) {
        try d.ensurePlanes();
        d.prepQuant();
        const IJob = struct {
            d: *const Dec,
            bs: usize,
            fn run(j: *const @This(), i: usize) void {
                var ci: usize = 0;
                var row = i;
                while (row >= j.d.comps[ci].bh) {
                    row -= j.d.comps[ci].bh;
                    ci += 1;
                }
                const c = &j.d.comps[ci];
                const stride = c.bw * j.bs;
                for (0..c.bw) |bx| {
                    const coef = c.coefs[(row * c.bw + bx) * 64 ..][0..64];
                    idctBlockScaled(j.d, c.tq, coef, j.d.planes[ci][row * j.bs * stride + bx * j.bs ..], stride);
                }
            }
        };
        var nrows: usize = 0;
        for (d.comps[0..d.nc]) |c| nrows += c.bh;
        const ij = IJob{ .d = d, .bs = bs };
        parallel.forEach(nrows, &ij, IJob.run);
    }

    const emit_cmyk: CmykMode = if (d.nc == 4) cmyk_mode else .none;
    const emit_rgba = (want_rgba and d.nc == 3) or emit_cmyk != .none;
    if (emit_cmyk != .none) color.ensureCmykLut();
    const out_nc: usize = if (emit_rgba) 4 else d.nc;
    if (@as(u64, out_w) *| @as(u64, out_h) *| @as(u64, out_nc) > Dec.MAX_MEM_BYTES) return error.TooBig;
    const out = try gpa.alloc(u8, out_w * out_h * out_nc);
    errdefer gpa.free(out);
    const ycc = if (d.adobe)
        ((d.nc == 3 and d.transform == 1) or (d.nc == 4 and d.transform == 2))
    else if (color_transform) |ct|
        (ct != 0 and (d.nc == 3 or d.nc == 4))
    else
        (d.nc == 3 and !(d.comps[0].id == 'R' and d.comps[1].id == 'G' and d.comps[2].id == 'B'));
    const CJob = struct {
        d: *const Dec,
        out: []u8,
        out_w: usize,
        out_h: usize,
        out_nc: usize,
        sc: usize,
        bs: usize,
        ycc: bool,
        emit_rgba: bool,
        emit_cmyk: CmykMode,
        const RB = 16;
        fn run(j: *const @This(), i: usize) void {
            const dd = j.d;
            const w = j.out_w;
            const nc = dd.nc;
            const onc = j.out_nc;
            const y0 = i * RB;
            const y1 = @min(j.out_h, y0 + RB);
            var rowbuf: [4][]u8 = undefined;
            var bufs: [4][8192]u8 = undefined;
            var need_buf = false;
            var full_plane: [4]bool = .{ false, false, false, false };
            for (0..nc) |k| {
                full_plane[k] = dd.comps[k].h == dd.hmax and dd.comps[k].v == dd.vmax;
                if (!full_plane[k]) need_buf = true;
            }
            const big = need_buf and w > 8192;
            var heap: ?[]u8 = null;
            if (big) heap = @import("../heap.zig").page.alloc(u8, w * 4) catch return;
            defer if (heap) |hp| @import("../heap.zig").page.free(hp);
            for (0..nc) |k| {
                if (!full_plane[k]) rowbuf[k] = if (heap) |hp| hp[k * w ..][0..w] else bufs[k][0..w];
            }
            const V16i = @Vector(16, i32);
            const k128i: V16i = @splat(128);
            const k32768: V16i = @splat(32768);
            const k1402i: V16i = @splat(91881);
            const k0344i: V16i = @splat(22554);
            const k0714i: V16i = @splat(46802);
            const k1772i: V16i = @splat(116130);
            const z0i: V16i = @splat(0);
            const m255i: V16i = @splat(255);
            const sh16: @Vector(16, u5) = @splat(16);
            const v255_16: @Vector(16, u8) = @splat(255);
            for (y0..y1) |y| {
                var rows: [4][]const u8 = undefined;
                for (0..nc) |k| {
                    if (full_plane[k]) {
                        const stride = dd.comps[k].bw * j.bs;
                        rows[k] = dd.planes[k][y * stride ..][0..w];
                    } else {
                        sampleRow(dd, k, dd.planes[k], y, w, j.sc, j.bs, rowbuf[k]);
                        rows[k] = rowbuf[k];
                    }
                }
                const o = j.out[y * w * onc ..][0 .. w * onc];
                if (nc == 1) {
                    @memcpy(o, rows[0]);
                    continue;
                }
                if (j.ycc) {
                    const r0 = rows[0];
                    const r1 = rows[1];
                    const r2 = rows[2];
                    var x: usize = 0;
                    if (nc == 3 and j.emit_rgba) {
                        while (x + 16 <= w) : (x += 16) {
                            const yy: V16i = @as(V16i, @as(@Vector(16, u8), r0[x..][0..16].*)) << sh16;
                            const cb: V16i = @as(V16i, @as(@Vector(16, u8), r1[x..][0..16].*)) - k128i;
                            const cr: V16i = @as(V16i, @as(@Vector(16, u8), r2[x..][0..16].*)) - k128i;
                            const rr: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1402i * cr + k32768) >> sh16))));
                            const gg: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy - k0344i * cb - k0714i * cr + k32768) >> sh16))));
                            const bb: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1772i * cb + k32768) >> sh16))));
                            inline for (0..16) |q| {
                                o[(x + q) * 4 ..][0..4].* = .{ rr[q], gg[q], bb[q], 255 };
                            }
                        }
                    } else if (nc == 3) {
                        while (x + 16 <= w) : (x += 16) {
                            const yy: V16i = @as(V16i, @as(@Vector(16, u8), r0[x..][0..16].*)) << sh16;
                            const cb: V16i = @as(V16i, @as(@Vector(16, u8), r1[x..][0..16].*)) - k128i;
                            const cr: V16i = @as(V16i, @as(@Vector(16, u8), r2[x..][0..16].*)) - k128i;
                            const rr: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1402i * cr + k32768) >> sh16))));
                            const gg: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy - k0344i * cb - k0714i * cr + k32768) >> sh16))));
                            const bb: [16]u8 = @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1772i * cb + k32768) >> sh16))));
                            inline for (0..16) |q| {
                                o[(x + q) * 3] = rr[q];
                                o[(x + q) * 3 + 1] = gg[q];
                                o[(x + q) * 3 + 2] = bb[q];
                            }
                        }
                    } else {
                        const r3 = rows[3];
                        while (x + 16 <= w) : (x += 16) {
                            const yy: V16i = @as(V16i, @as(@Vector(16, u8), r0[x..][0..16].*)) << sh16;
                            const cb: V16i = @as(V16i, @as(@Vector(16, u8), r1[x..][0..16].*)) - k128i;
                            const cr: V16i = @as(V16i, @as(@Vector(16, u8), r2[x..][0..16].*)) - k128i;
                            const rr: [16]u8 = v255_16 - @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1402i * cr + k32768) >> sh16))));
                            const gg: [16]u8 = v255_16 - @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy - k0344i * cb - k0714i * cr + k32768) >> sh16))));
                            const bb: [16]u8 = v255_16 - @as(@Vector(16, u8), @intCast(@min(m255i, @max(z0i, (yy + k1772i * cb + k32768) >> sh16))));
                            if (j.emit_cmyk == .normal) {
                                inline for (0..16) |q| {
                                    o[(x + q) * 4 ..][0..4].* = color.cmykU8ToRGBA(rr[q], gg[q], bb[q], r3[x + q]);
                                }
                            } else if (j.emit_cmyk == .invert) {
                                inline for (0..16) |q| {
                                    o[(x + q) * 4 ..][0..4].* = color.cmykU8ToRGBA(255 - rr[q], 255 - gg[q], 255 - bb[q], 255 - r3[x + q]);
                                }
                            } else {
                                inline for (0..16) |q| {
                                    o[(x + q) * 4] = rr[q];
                                    o[(x + q) * 4 + 1] = gg[q];
                                    o[(x + q) * 4 + 2] = bb[q];
                                    o[(x + q) * 4 + 3] = r3[x + q];
                                }
                            }
                        }
                    }
                    while (x < w) : (x += 1) {
                        const yy: f32 = @floatFromInt(r0[x]);
                        const cb: f32 = @as(f32, @floatFromInt(r1[x])) - 128;
                        const cr: f32 = @as(f32, @floatFromInt(r2[x])) - 128;
                        var rr = to8(yy + 1.402 * cr);
                        var gg = to8(yy - 0.344136 * cb - 0.714136 * cr);
                        var bb = to8(yy + 1.772 * cb);
                        if (nc == 4) {
                            rr = 255 - rr;
                            gg = 255 - gg;
                            bb = 255 - bb;
                        }
                        if (j.emit_cmyk == .normal) {
                            o[x * 4 ..][0..4].* = color.cmykU8ToRGBA(rr, gg, bb, rows[3][x]);
                        } else if (j.emit_cmyk == .invert) {
                            o[x * 4 ..][0..4].* = color.cmykU8ToRGBA(255 - rr, 255 - gg, 255 - bb, 255 - rows[3][x]);
                        } else if (j.emit_rgba) {
                            o[x * 4 ..][0..4].* = .{ rr, gg, bb, 255 };
                        } else {
                            o[x * nc] = rr;
                            o[x * nc + 1] = gg;
                            o[x * nc + 2] = bb;
                            if (nc == 4) o[x * nc + 3] = rows[3][x];
                        }
                    }
                } else if (j.emit_cmyk == .normal) {
                    const r0 = rows[0];
                    const r1 = rows[1];
                    const r2 = rows[2];
                    const r3 = rows[3];
                    for (0..w) |x| o[x * 4 ..][0..4].* = color.cmykU8ToRGBA(r0[x], r1[x], r2[x], r3[x]);
                } else if (j.emit_cmyk == .invert) {
                    const r0 = rows[0];
                    const r1 = rows[1];
                    const r2 = rows[2];
                    const r3 = rows[3];
                    for (0..w) |x| o[x * 4 ..][0..4].* = color.cmykU8ToRGBA(255 - r0[x], 255 - r1[x], 255 - r2[x], 255 - r3[x]);
                } else if (j.emit_rgba) {
                    const r0 = rows[0];
                    const r1 = rows[1];
                    const r2 = rows[2];
                    for (0..w) |x| o[x * 4 ..][0..4].* = .{ r0[x], r1[x], r2[x], 255 };
                } else {
                    for (0..w) |x| {
                        for (0..nc) |k| o[x * nc + k] = rows[k][x];
                    }
                }
            }
        }
    };
    const cj = CJob{ .d = d, .out = out, .out_w = out_w, .out_h = out_h, .out_nc = out_nc, .sc = sc, .bs = bs, .ycc = ycc, .emit_rgba = emit_rgba, .emit_cmyk = emit_cmyk };
    parallel.forEach((out_h + CJob.RB - 1) / CJob.RB, &cj, CJob.run);
    return .{ .w = out_w, .h = out_h, .nc = d.nc, .data = out, .adobe_inverted = d.adobe and d.nc == 4, .rgba = emit_rgba };
}

inline fn to8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

/// Fila `y` de la imagen para el componente k: muestreo bilineal con los centros alineados
/// (el filtro triangular habitual para 2:1, vectorizado en enteros para 4:2:0 y 4:2:2), bordes replicados.
fn sampleRow(d: *const Dec, k: usize, plane: []const u8, y: usize, out_w: usize, sc: usize, bs: usize, out: []u8) void {
    const c = &d.comps[k];
    const stride = c.bw * bs;
    if (c.h == d.hmax and c.v == d.vmax) {
        @memcpy(out, plane[y * stride ..][0..out_w]);
        return;
    }
    const cw = @max(@as(usize, 1), (c.cw + sc - 1) / sc);
    const ch = @max(@as(usize, 1), (c.ch + sc - 1) / sc);
    // Vía rápida en enteros para sobremuestreo 2:1 horizontal (4:2:0 y 4:2:2)
    if (c.h * 2 == d.hmax and (c.v == d.vmax or c.v * 2 == d.vmax) and cw >= 2) {
        // 1) Mezcla vertical 3:1 (o copia directa en 4:2:2)
        const v2 = c.v * 2 == d.vmax;
        const ya: usize = if (!v2) @min(y, ch - 1) else if (y == 0) 0 else @min((y - 1) >> 1, ch - 1);
        const yb: usize = if (!v2) ya else @min((y + 1) >> 1, ch - 1);
        const near_is_a = !v2 or ((y & 1) != 0);
        const rnear = plane[(if (near_is_a) ya else yb) * stride ..];
        const rfar = plane[(if (near_is_a) yb else ya) * stride ..];
        // 2) Sobremuestreo horizontal 2:1 con filtro triangular [1/4, 3/4] / [3/4, 1/4]
        const mixV = struct {
            inline fn get(rn: []const u8, rf: []const u8, idx: usize, v2_: bool) u16 {
                return if (!v2_) rn[idx] else (@as(u16, rn[idx]) * 3 + @as(u16, rf[idx]) + 2) >> 2;
            }
        }.get;
        out[0] = @intCast(mixV(rnear, rfar, 0, v2));
        if (out_w > 1) {
            const V16 = @Vector(16, u16);
            var sx: usize = 0;
            // Cada par de entrada (sx, sx+1) produce dos salidas: out[2*sx+1] y out[2*sx+2]
            while (sx + 16 < cw and (sx + 16) * 2 + 1 <= out_w) : (sx += 16) {
                var a: V16 = undefined;
                var b: V16 = undefined;
                if (!v2) {
                    a = @as(@Vector(16, u8), rnear[sx..][0..16].*);
                    b = @as(@Vector(16, u8), rnear[sx + 1 ..][0..16].*);
                } else {
                    const an: V16 = @as(@Vector(16, u8), rnear[sx..][0..16].*);
                    const af: V16 = @as(@Vector(16, u8), rfar[sx..][0..16].*);
                    const bn: V16 = @as(@Vector(16, u8), rnear[sx + 1 ..][0..16].*);
                    const bf: V16 = @as(@Vector(16, u8), rfar[sx + 1 ..][0..16].*);
                    a = (an * @as(V16, @splat(3)) + af + @as(V16, @splat(2))) >> @as(@Vector(16, u4), @splat(2));
                    b = (bn * @as(V16, @splat(3)) + bf + @as(V16, @splat(2))) >> @as(@Vector(16, u4), @splat(2));
                }
                const o1: [16]u8 = @as(@Vector(16, u8), @intCast((a * @as(V16, @splat(3)) + b + @as(V16, @splat(2))) >> @as(@Vector(16, u4), @splat(2))));
                const o2: [16]u8 = @as(@Vector(16, u8), @intCast((a + b * @as(V16, @splat(3)) + @as(V16, @splat(2))) >> @as(@Vector(16, u4), @splat(2))));
                const base = sx * 2 + 1;
                inline for (0..16) |q| {
                    out[base + q * 2] = o1[q];
                    out[base + q * 2 + 1] = o2[q];
                }
            }
            var x = sx * 2 + 1;
            while (x < out_w) : (x += 1) {
                const xa = @min((x - 1) >> 1, cw - 1);
                const xb = @min((x + 1) >> 1, cw - 1);
                const va = mixV(rnear, rfar, xa, v2);
                const vb = mixV(rnear, rfar, xb, v2);
                out[x] = @intCast(if ((x & 1) != 0) (va * 3 + vb + 2) >> 2 else (va + vb * 3 + 2) >> 2);
            }
        }
        return;
    }
    const fy = (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(c.v)) / @as(f32, @floatFromInt(d.vmax)) - 0.5;
    const yc = std.math.clamp(fy, 0, @as(f32, @floatFromInt(ch - 1)));
    const ya: usize = @intFromFloat(@floor(yc));
    const yb = @min(ya + 1, ch - 1);
    const wy = yc - @as(f32, @floatFromInt(ya));
    const ra = plane[ya * stride ..];
    const rb = plane[yb * stride ..];
    const sx = @as(f32, @floatFromInt(c.h)) / @as(f32, @floatFromInt(d.hmax));
    const maxx: f32 = @floatFromInt(cw - 1);
    for (out, 0..) |*o, x| {
        const fx = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5) * sx - 0.5, 0, maxx);
        const xa: usize = @intFromFloat(@floor(fx));
        const xb = @min(xa + 1, cw - 1);
        const wx = fx - @as(f32, @floatFromInt(xa));
        const top = @as(f32, @floatFromInt(ra[xa])) * (1 - wx) + @as(f32, @floatFromInt(ra[xb])) * wx;
        const bot = @as(f32, @floatFromInt(rb[xa])) * (1 - wx) + @as(f32, @floatFromInt(rb[xb])) * wx;
        o.* = @intFromFloat(@min(255, @max(0, @round(top * (1 - wy) + bot * wy))));
    }
}

test "jpeg progresivo CMYK enorme rechaza reserva de coeficientes sin OOM" {
    const gpa = std.testing.allocator;
    // SOI + SOF2 (progresivo, 8-bit, 16384x16384, 4 componentes 1x1 -> coefs = 2 GiB > MAX_MEM_BYTES)
    // + DHT mínimo + SOS
    const data = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC2, 0x00, 0x14, 0x08, 0x40, 0x00, 0x40, 0x00, 0x04,
        0x01, 0x11, 0x00, 0x02, 0x11, 0x00, 0x03, 0x11, 0x00, 0x04, 0x11, 0x00,
        0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
        0xFF, 0xD9,
    };
    try std.testing.expectError(error.TooBig, decode(gpa, &data));
}

test "jpeg progresivo con exceso de barridos corta limpiamente por MAX_SCAN_BLOCKS" {
    const gpa = std.testing.allocator;
    // Imagen progresiva 2048x2048 1 componente = 65_536 bloques/barrido.
    // Con 1000 barridos SOS declarados -> 65.5M > MAX_SCAN_BLOCKS (64M): debe cortar sin colgarse.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    // SOI + DQT(0) + SOF2 (2048x2048, 1 comp 1x1) + DHT(DC 0 y AC 0 mínimos)
    try buf.appendSlice(gpa, &.{
        0xFF, 0xD8,
        0xFF, 0xDB, 0x00, 0x43, 0x00,
    });
    try buf.appendNTimes(gpa, 16, 64);
    try buf.appendSlice(gpa, &.{
        0xFF, 0xC2, 0x00, 0x0B, 0x08, 0x08, 0x00, 0x08, 0x00, 0x01, 0x01, 0x11, 0x00,
        // DHT DC 0: 1 símbolo de longitud 1 (valor 0)
        0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
        // DHT AC 0: 1 símbolo de longitud 1 (valor 0x00 = EOB)
        0xFF, 0xC4, 0x00, 0x14, 0x10, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
    });
    // 1000 barridos AC (ss=1, se=63, ah=0, al=0) con payload mínimo
    for (0..1000) |_| {
        try buf.appendSlice(gpa, &.{ 0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x3F, 0x00, 0x00 });
    }
    try buf.appendSlice(gpa, &.{ 0xFF, 0xD9 });
    const img = try decode(gpa, buf.items);
    defer gpa.free(img.data);
    try std.testing.expectEqual(@as(u32, 2048), img.w);
    try std.testing.expectEqual(@as(u32, 2048), img.h);
}
