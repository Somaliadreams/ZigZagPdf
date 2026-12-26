//! Decodificador JPEG (ITU T.81): secuencial (base y extendido, 8 bits) y progresivo, con
//! códigos Huffman. Salida: muestras de 8 bits entrelazadas (gris, RGB o CMYK).
//! Los datos dañados no hacen fallar: lo que se haya leído hasta el error se conserva.
const std = @import("std");
const parallel = @import("../parallel.zig");

pub const Image = struct {
    w: usize,
    h: usize,
    nc: usize,
    data: []u8,
    /// CMYK con marcador Adobe: los valores vienen invertidos (lo deshace quien llama)
    adobe_inverted: bool = false,
};

/// orden zigzag -> orden natural
const ZZ = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

// ------------------------------------------------------------------ Huffman

const FAST = 9;

const Huff = struct {
    /// los FAST bits siguientes -> (longitud << 8) | símbolo; 0: código más largo
    fast: [1 << FAST]u16 = [_]u16{0} ** (1 << FAST),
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
                    const e: u16 = @intCast((len << 8) | vals[k]);
                    for (first..first + (@as(u32, 1) << sh)) |i| h.fast[i] = e;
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
        if (s == 0) return 0;
        if (s > 16) return 0;
        const v: i32 = @intCast(b.get(s));
        const half = @as(i32, 1) << @intCast(s - 1);
        return if (v < half) v - (@as(i32, 1) << @intCast(s)) + 1 else v;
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

    fn deinit(d: *Dec) void {
        if (!d.frame) return;
        for (d.comps[0..d.nc]) |c| d.gpa.free(c.coefs);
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
        var done: usize = 0;
        errdefer for (d.comps[0..done]) |c| d.gpa.free(c.coefs);
        for (d.comps[0..d.nc]) |*c| {
            c.bw = d.mcux * c.h;
            c.bh = d.mcuy * c.v;
            c.cw = (d.w * c.h + d.hmax - 1) / d.hmax;
            c.ch = (d.h * c.v + d.vmax - 1) / d.vmax;
            c.coefs = try d.gpa.alloc(i16, c.bw * c.bh * 64);
            @memset(c.coefs, 0);
            done += 1;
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
        } else if (ss == 0 and se != 0) return error.BadJpeg;
        for (sc[0..ns]) |c| c.pred = 0;
        d.eobrun = 0;
        var b = Bits{ .d = data, .pos = start };
        const S = Scan{ .ss = ss, .se = if (d.progressive) se else 63, .ah = ah, .al = al };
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

    inline fn blockSeq(d: *Dec, b: *Bits, c: *Comp, blk: *[64]i16) !void {
        const dct = &d.dc[c.td];
        const act = &d.ac[c.ta];
        if (!dct.ok or !act.ok) return error.BadHuffman;
        const t = try b.huff(dct);
        c.pred +%= b.extend(t);
        blk[0] = @truncate(c.pred);
        var k: u32 = 1;
        while (k < 64) {
            const rs = try b.huff(act);
            const r = rs >> 4;
            const sz = rs & 15;
            if (sz == 0) {
                if (r != 15) break;
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.BadJpeg;
            blk[ZZ[k]] = @truncate(b.extend(sz));
            k += 1;
        }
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

/// cols[u][x] = C(u)/2 · cos((2x+1)uπ/16)
const IDCT_COLS: [8]V8 = blk: {
    @setEvalBranchQuota(10000);
    var t: [8]V8 = undefined;
    for (0..8) |u| {
        var a: [8]f32 = undefined;
        for (0..8) |x| {
            const cu: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            a[x] = @floatCast(0.5 * cu * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
        }
        t[u] = a;
    }
    break :blk t;
};

/// Bloque de coeficientes (orden natural) -> 8x8 muestras en `out` (paso `stride`).
fn idct(coef: *const [64]i16, q: *const [64]u16, out: []u8, stride: usize) void {
    var ac: i32 = 0;
    for (coef[1..]) |v| ac |= v;
    if (ac == 0) {
        const dc = @as(f32, @floatFromInt(@as(i32, coef[0]) * q[0])) / 8.0 + 128.0;
        const v: u8 = @intFromFloat(std.math.clamp(@round(dc), 0, 255));
        for (0..8) |y| @memset(out[y * stride ..][0..8], v);
        return;
    }
    // filas: tmp[v] = Σ_u F[v][u] · cols[u]
    var tmp: [8]V8 = undefined;
    for (0..8) |v| {
        var acc: V8 = @splat(0);
        for (0..8) |u| {
            const f = coef[v * 8 + u];
            if (f == 0) continue;
            const fv: f32 = @floatFromInt(@as(i32, f) * q[v * 8 + u]);
            acc += @as(V8, @splat(fv)) * IDCT_COLS[u];
        }
        tmp[v] = acc;
    }
    // columnas: out[y] = Σ_v cols[v][y] · tmp[v]
    const half: V8 = @splat(128.5);
    for (0..8) |y| {
        var acc: V8 = half;
        for (0..8) |v| acc += @as(V8, @splat(IDCT_COLS[v][y])) * tmp[v];
        const cl = @min(@max(@floor(acc), @as(V8, @splat(0))), @as(V8, @splat(255)));
        const iv: @Vector(8, u8) = @intFromFloat(cl);
        out[y * stride ..][0..8].* = iv;
    }
}

pub fn decode(gpa: std.mem.Allocator, data: []const u8) !Image {
    if (data.len < 4 or data[0] != 0xFF or data[1] != 0xD8) return error.BadJpeg;
    var d = Dec{ .gpa = gpa };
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
    return output(&d);
}

fn output(d: *Dec) !Image {
    const gpa = d.gpa;
    // planos de muestras (con el relleno de las MCU)
    var planes: [4][]u8 = undefined;
    var np: usize = 0;
    defer for (planes[0..np]) |p| gpa.free(p);
    for (d.comps[0..d.nc]) |c| {
        planes[np] = try gpa.alloc(u8, c.bw * 8 * c.bh * 8);
        np += 1;
    }
    const IJob = struct {
        d: *const Dec,
        planes: *const [4][]u8,
        fn run(j: *const @This(), i: usize) void {
            // tarea i: una fila de bloques de un componente
            var ci: usize = 0;
            var row = i;
            while (row >= j.d.comps[ci].bh) {
                row -= j.d.comps[ci].bh;
                ci += 1;
            }
            const c = &j.d.comps[ci];
            const stride = c.bw * 8;
            for (0..c.bw) |bx| {
                const coef = c.coefs[(row * c.bw + bx) * 64 ..][0..64];
                idct(coef, &j.d.qt[c.tq], j.planes[ci][row * 8 * stride + bx * 8 ..], stride);
            }
        }
    };
    var nrows: usize = 0;
    for (d.comps[0..d.nc]) |c| nrows += c.bh;
    const ij = IJob{ .d = d, .planes = &planes };
    parallel.forEach(nrows, &ij, IJob.run);

    const out = try gpa.alloc(u8, d.w * d.h * d.nc);
    errdefer gpa.free(out);
    const ycc = (d.nc == 3 and (d.transform == 1 or (d.transform == -1 and !(d.comps[0].id == 'R' and d.comps[1].id == 'G' and d.comps[2].id == 'B')))) or
        (d.nc == 4 and d.transform == 2);
    const CJob = struct {
        d: *const Dec,
        planes: *const [4][]u8,
        out: []u8,
        ycc: bool,
        const RB = 16;
        fn run(j: *const @This(), i: usize) void {
            const dd = j.d;
            const w = dd.w;
            const nc = dd.nc;
            const y0 = i * RB;
            const y1 = @min(dd.h, y0 + RB);
            var rowbuf: [4][]u8 = undefined;
            var bufs: [4][8192]u8 = undefined;
            const big = w > 8192;
            var heap: ?[]u8 = null;
            if (big) heap = @import("../heap.zig").page.alloc(u8, w * 4) catch return;
            defer if (heap) |hp| @import("../heap.zig").page.free(hp);
            for (0..nc) |k| rowbuf[k] = if (heap) |hp| hp[k * w ..][0..w] else bufs[k][0..w];
            for (y0..y1) |y| {
                for (0..nc) |k| sampleRow(dd, k, j.planes[k], y, rowbuf[k]);
                const o = j.out[y * w * nc ..][0 .. w * nc];
                if (nc == 1) {
                    @memcpy(o, rowbuf[0]);
                    continue;
                }
                for (0..w) |x| {
                    if (j.ycc) {
                        const yy: f32 = @floatFromInt(rowbuf[0][x]);
                        const cb: f32 = @as(f32, @floatFromInt(rowbuf[1][x])) - 128;
                        const cr: f32 = @as(f32, @floatFromInt(rowbuf[2][x])) - 128;
                        var rr = to8(yy + 1.402 * cr);
                        var gg = to8(yy - 0.344136 * cb - 0.714136 * cr);
                        var bb = to8(yy + 1.772 * cb);
                        if (nc == 4) {
                            // YCCK -> CMYK
                            rr = 255 - rr;
                            gg = 255 - gg;
                            bb = 255 - bb;
                        }
                        o[x * nc] = rr;
                        o[x * nc + 1] = gg;
                        o[x * nc + 2] = bb;
                    } else {
                        for (0..3) |k| o[x * nc + k] = rowbuf[k][x];
                    }
                    if (nc == 4) o[x * nc + 3] = rowbuf[3][x];
                }
            }
        }
    };
    const cj = CJob{ .d = d, .planes = &planes, .out = out, .ycc = ycc };
    parallel.forEach((d.h + CJob.RB - 1) / CJob.RB, &cj, CJob.run);
    return .{ .w = d.w, .h = d.h, .nc = d.nc, .data = out, .adobe_inverted = d.adobe and d.nc == 4 };
}

inline fn to8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

/// Fila `y` de la imagen para el componente k: muestreo bilineal con los centros alineados
/// (el filtro triangular habitual para 2:1), bordes replicados.
fn sampleRow(d: *const Dec, k: usize, plane: []const u8, y: usize, out: []u8) void {
    const c = &d.comps[k];
    const stride = c.bw * 8;
    if (c.h == d.hmax and c.v == d.vmax) {
        @memcpy(out, plane[y * stride ..][0..d.w]);
        return;
    }
    const fy = (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(c.v)) / @as(f32, @floatFromInt(d.vmax)) - 0.5;
    const yc = std.math.clamp(fy, 0, @as(f32, @floatFromInt(c.ch - 1)));
    const ya: usize = @intFromFloat(@floor(yc));
    const yb = @min(ya + 1, c.ch - 1);
    const wy = yc - @as(f32, @floatFromInt(ya));
    const ra = plane[ya * stride ..];
    const rb = plane[yb * stride ..];
    const sx = @as(f32, @floatFromInt(c.h)) / @as(f32, @floatFromInt(d.hmax));
    const maxx: f32 = @floatFromInt(c.cw - 1);
    for (out, 0..) |*o, x| {
        const fx = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5) * sx - 0.5, 0, maxx);
        const xa: usize = @intFromFloat(@floor(fx));
        const xb = @min(xa + 1, c.cw - 1);
        const wx = fx - @as(f32, @floatFromInt(xa));
        const top = @as(f32, @floatFromInt(ra[xa])) * (1 - wx) + @as(f32, @floatFromInt(ra[xb])) * wx;
        const bot = @as(f32, @floatFromInt(rb[xa])) * (1 - wx) + @as(f32, @floatFromInt(rb[xb])) * wx;
        o.* = @intFromFloat(@min(255, @max(0, @round(top * (1 - wy) + bot * wy))));
    }
}
