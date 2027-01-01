//! JPEG 2000, nivel 1 (T.800 anexos C y D): decodificador aritmético MQ y las tres pasadas de
//! EBCOT sobre un bloque de código (propagación de significación, refinamiento de magnitud y
//! limpieza con modo de carrera), con todos los estilos de bloque: paso directo (bypass),
//! reinicio de contextos, terminación en cada pasada, contexto vertical causal y símbolos de
//! segmentación.
//!
//! Las magnitudes se guardan "duplicadas" (dominio S = 2·valor): al hacerse significativo en el
//! plano p el coeficiente vale 3·2^p (el centro del intervalo [2^p, 2^(p+1)) por dos) y cada
//! refinamiento en el plano p suma o resta 2^p. Así el centro del intervalo de incertidumbre
//! sale gratis, se corte donde se corte la secuencia de pasadas.
const std = @import("std");

// ------------------------------------------------------------------ decodificador MQ

// Tabla de estados (T.800 tabla C.2): probabilidad Qe, siguiente estado tras MPS y tras LPS,
// y si el LPS intercambia el símbolo más probable.
const QE_T = [47]u16{
    0x5601, 0x3401, 0x1801, 0x0AC1, 0x0521, 0x0221, 0x5601, 0x5401, 0x4801, 0x3801, 0x3001, 0x2401,
    0x1C01, 0x1601, 0x5601, 0x5401, 0x5101, 0x4801, 0x3801, 0x3401, 0x3001, 0x2801, 0x2401, 0x2201,
    0x1C01, 0x1801, 0x1601, 0x1401, 0x1201, 0x1101, 0x0AC1, 0x09C1, 0x08A1, 0x0521, 0x0441, 0x02A1,
    0x0221, 0x0141, 0x0111, 0x0085, 0x0049, 0x0025, 0x0015, 0x0009, 0x0005, 0x0001, 0x5601,
};
const NMPS_T = [47]u8{
    1,  2,  3,  4,  5,  38, 7,  8,  9,  10, 11, 12, 13, 29, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24,
    25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 45, 46,
};
const NLPS_T = [47]u8{
    1,  6,  9,  12, 29, 33, 6,  14, 14, 14, 17, 18, 20, 21, 14, 14, 15, 16, 17, 18, 19, 19, 20, 21,
    22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 46,
};
const SWITCH_T = [47]u1{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

// Un contexto es un byte: estado << 1 | mps. Tablas indexadas por ese byte.
const QE: [94]u32 = blk: {
    var t: [94]u32 = undefined;
    for (0..94) |s| t[s] = QE_T[s >> 1];
    break :blk t;
};
const NEXT_MPS: [94]u8 = blk: {
    var t: [94]u8 = undefined;
    for (0..94) |s| t[s] = (NMPS_T[s >> 1] << 1) | (s & 1);
    break :blk t;
};
const NEXT_LPS: [94]u8 = blk: {
    var t: [94]u8 = undefined;
    for (0..94) |s| t[s] = (NLPS_T[s >> 1] << 1) | ((s & 1) ^ SWITCH_T[s >> 1]);
    break :blk t;
};

pub const Mq = struct {
    data: []const u8 = &.{},
    pos: usize = 0,
    c: u32 = 0,
    a: u32 = 0,
    ct: u32 = 0,

    /// Fuera de los datos se leen 0xFF: el decodificador lo toma como marcador y rellena con unos.
    inline fn at(m: *const Mq, i: usize) u32 {
        return if (i < m.data.len) m.data[i] else 0xFF;
    }

    pub fn init(m: *Mq, data: []const u8) void {
        m.data = data;
        m.pos = 0;
        m.c = m.at(0) << 16;
        m.byteIn();
        m.c <<= 7;
        m.ct -%= 7;
        m.a = 0x8000;
    }

    inline fn byteIn(m: *Mq) void {
        if (m.at(m.pos) == 0xFF) {
            const b1 = m.at(m.pos + 1);
            if (b1 > 0x8F) {
                // marcador (o fin de datos): no se avanza, entran unos
                m.c +%= 0xFF00;
                m.ct = 8;
            } else {
                m.pos += 1;
                m.c +%= b1 << 9;
                m.ct = 7;
            }
        } else {
            m.pos += 1;
            m.c +%= m.at(m.pos) << 8;
            m.ct = 8;
        }
    }

    inline fn renorm(m: *Mq) void {
        var need: u32 = @clz(@as(u16, @truncate(m.a)));
        if (need == 0) need = 1;
        if (m.ct >= need) {
            const sh: u5 = @intCast(need);
            m.a <<= sh;
            m.c <<= sh;
            m.ct -= need;
            return;
        }
        while (need > 0) {
            if (m.ct == 0) m.byteIn();
            const k = @min(need, m.ct);
            const sh: u5 = @intCast(k);
            m.a <<= sh;
            m.c <<= sh;
            m.ct -= k;
            need -= k;
        }
    }

    pub inline fn decode(m: *Mq, cx: *u8) u32 {
        const s = cx.*;
        const qe = QE[s];
        m.a -= qe;
        if ((m.c >> 16) < qe) {
            // subintervalo inferior: LPS, salvo intercambio condicional
            var d: u32 = undefined;
            if (m.a < qe) {
                d = s & 1;
                cx.* = NEXT_MPS[s];
            } else {
                d = (s & 1) ^ 1;
                cx.* = NEXT_LPS[s];
            }
            m.a = qe;
            m.renorm();
            return d;
        } else {
            m.c -= qe << 16;
            if (m.a & 0x8000 != 0) return s & 1;
            var d: u32 = undefined;
            if (m.a < qe) {
                d = (s & 1) ^ 1;
                cx.* = NEXT_LPS[s];
            } else {
                d = s & 1;
                cx.* = NEXT_MPS[s];
            }
            m.renorm();
            return d;
        }
    }
};

/// Lectura de bits en crudo (pasadas en modo bypass): tras un 0xFF el byte siguiente solo trae
/// siete bits útiles.
const Raw = struct {
    data: []const u8 = &.{},
    pos: usize = 0,
    c: u32 = 0,
    ct: u32 = 0,

    fn init(r: *Raw, data: []const u8) void {
        r.* = .{ .data = data };
    }

    inline fn bit(r: *Raw) u32 {
        if (r.ct == 0) {
            const prev_ff = r.c == 0xFF;
            r.c = if (r.pos < r.data.len) r.data[r.pos] else 0xFF;
            r.pos += 1;
            r.ct = if (prev_ff) 7 else 8;
        }
        r.ct -= 1;
        return (r.c >> @intCast(r.ct)) & 1;
    }
};

// ------------------------------------------------------------------ contextos

// Bits de estado por coeficiente (u16). Los ocho bajos dicen qué vecinos son significativos;
// los cuatro siguientes, el signo de los vecinos horizontales y verticales.
const NB_N: u16 = 1 << 0;
const NB_S: u16 = 1 << 1;
const NB_W: u16 = 1 << 2;
const NB_E: u16 = 1 << 3;
const NB_NW: u16 = 1 << 4;
const NB_NE: u16 = 1 << 5;
const NB_SW: u16 = 1 << 6;
const NB_SE: u16 = 1 << 7;
const NG_N: u16 = 1 << 8;
const NG_S: u16 = 1 << 9;
const NG_W: u16 = 1 << 10;
const NG_E: u16 = 1 << 11;
const SIG: u16 = 1 << 12;
const VIS: u16 = 1 << 13;
const REF: u16 = 1 << 14;
const NEG: u16 = 1 << 15;
/// en modo causal, la última fila de cada franja no ve la franja siguiente
const CAUSAL_MASK: u16 = ~(NB_S | NB_SW | NB_SE | NG_S);

const CX_RL = 17;
const CX_UNI = 18;

/// Contexto de significación (tabla D.1) para cada combinación de vecinos y orientación de
/// banda: 0 LL, 1 HL, 2 LH, 3 HH.
const ZC: [4][256]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [4][256]u8 = undefined;
    for (0..4) |o| {
        for (0..256) |f| {
            const h0: u32 = @as(u32, (f >> 2) & 1) + ((f >> 3) & 1);
            const v0: u32 = @as(u32, f & 1) + ((f >> 1) & 1);
            const d: u32 = @as(u32, (f >> 4) & 1) + ((f >> 5) & 1) + ((f >> 6) & 1) + ((f >> 7) & 1);
            // HL intercambia horizontal y vertical
            const h = if (o == 1) v0 else h0;
            const v = if (o == 1) h0 else v0;
            var cx: u8 = 0;
            if (o == 3) {
                const hv = h + v;
                if (d >= 3) cx = 8 else if (d == 2) cx = if (hv >= 1) 7 else 6 else if (d == 1) cx = if (hv >= 2) 5 else if (hv == 1) 4 else 3 else cx = if (hv >= 2) 2 else if (hv == 1) 1 else 0;
            } else {
                if (h == 2) cx = 8 else if (h == 1) cx = if (v >= 1) 7 else if (d >= 1) 6 else 5 else if (v == 2) cx = 4 else if (v == 1) cx = 3 else cx = if (d >= 2) 2 else if (d == 1) 1 else 0;
            }
            t[o][f] = cx;
        }
    }
    break :blk t;
};

/// Contexto de signo (tabla D.3): índice = significación N,S,W,E | signo N,S,W,E << 4.
/// Valor: contexto | bit a invertir << 7.
const SC: [256]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        const contrib = struct {
            fn f(sig: usize, neg: usize) i32 {
                return if (sig == 0) 0 else if (neg != 0) -1 else 1;
            }
        }.f;
        var vc = contrib(i & 1, (i >> 4) & 1) + contrib((i >> 1) & 1, (i >> 5) & 1);
        var hc = contrib((i >> 2) & 1, (i >> 6) & 1) + contrib((i >> 3) & 1, (i >> 7) & 1);
        vc = @max(-1, @min(1, vc));
        hc = @max(-1, @min(1, hc));
        var cx: u8 = 9;
        var x: u8 = 0;
        if (hc == 1) {
            cx = if (vc == 1) 13 else if (vc == 0) 12 else 11;
        } else if (hc == 0) {
            cx = if (vc == 1) 10 else if (vc == 0) 9 else 10;
            if (vc == -1) x = 1;
        } else {
            cx = if (vc == 1) 11 else if (vc == 0) 12 else 13;
            x = 1;
        }
        t[i] = cx | (x << 7);
    }
    break :blk t;
};

// ------------------------------------------------------------------ bloque de código

pub const Seg = struct {
    /// pasadas que contiene el segmento (las ya recibidas)
    passes: u16 = 0,
    /// pasadas que puede llegar a contener (según el estilo)
    cap: u16 = 0,
    len: u32 = 0,
};

pub const STYLE_BYPASS: u8 = 0x01;
pub const STYLE_RESET: u8 = 0x02;
pub const STYLE_TERMALL: u8 = 0x04;
pub const STYLE_CAUSAL: u8 = 0x08;
pub const STYLE_SEGMARK: u8 = 0x20;

/// Capacidad del segmento que empieza en la pasada k.
pub fn segCapacity(k: u32, style: u8) u16 {
    if (style & STYLE_TERMALL != 0) return 1;
    if (style & STYLE_BYPASS != 0) {
        if (k < 10) return @intCast(10 - k);
        return if ((k - 10) % 3 == 0) 2 else 1;
    }
    return 0xFFFF;
}

pub const MAX_CB = 4096;
pub const MAX_FLAGS = 6400;

pub const Scratch = struct {
    flags: [MAX_FLAGS]u16 = undefined,
    /// resultado: magnitud en dominio S con signo (valor·2)
    out: [MAX_CB]i32 = undefined,
};

pub const Block = struct {
    w: u32,
    h: u32,
    orient: u2,
    style: u8,
    /// planos de bit de magnitud de la banda (Mb, con el desplazamiento de ROI)
    mb: u32,
    zbp: u32,
    data: []const u8,
    segs: []const Seg,
};

const State = struct {
    w: u32,
    h: u32,
    st: u32,
    f: []u16,
    m: []i32,
    zc: *const [256]u8,
    causal: bool,
    cx: [19]u8,
    mq: Mq = .{},
    raw: Raw = .{},

    fn resetCx(s: *State) void {
        s.cx = initCx();
    }
};

fn initCx() [19]u8 {
    var cx = [_]u8{0} ** 19;
    cx[0] = 4 << 1;
    cx[CX_RL] = 3 << 1;
    cx[CX_UNI] = 46 << 1;
    return cx;
}

inline fn setSig(f: [*]u16, i: usize, st: usize, neg: bool) void {
    if (neg) {
        f[i] |= SIG | NEG;
        f[i - st] |= NB_S | NG_S;
        f[i + st] |= NB_N | NG_N;
        f[i - 1] |= NB_E | NG_E;
        f[i + 1] |= NB_W | NG_W;
    } else {
        f[i] |= SIG;
        f[i - st] |= NB_S;
        f[i + st] |= NB_N;
        f[i - 1] |= NB_E;
        f[i + 1] |= NB_W;
    }
    f[i - st - 1] |= NB_SE;
    f[i - st + 1] |= NB_SW;
    f[i + st - 1] |= NB_NE;
    f[i + st + 1] |= NB_NW;
}

inline fn decodeSign(mq: *Mq, cx: *[19]u8, flc: u16) bool {
    const idx = (flc & 0xF) | ((flc >> 4) & 0xF0);
    const e = SC[idx];
    return (mq.decode(&cx[e & 31]) ^ (e >> 7)) != 0;
}

// Las pasadas copian el estado del decodificador a variables locales: así el compilador lo
// mantiene en registros (si no, cada escritura en las banderas obliga a releerlo de memoria).

fn passSpp(s: *State, comptime raw: bool, bp: u5) void {
    var mq = s.mq;
    var rw = s.raw;
    var cx = s.cx;
    defer {
        s.mq = mq;
        s.raw = rw;
        s.cx = cx;
    }
    const f = s.f.ptr;
    const m = s.m.ptr;
    const zc = s.zc;
    const st: usize = s.st;
    const w: usize = s.w;
    const h: usize = s.h;
    const causal = s.causal;
    const one: i32 = @as(i32, 3) << bp;
    var y0: usize = 0;
    while (y0 < h) : (y0 += 4) {
        const ye = @min(y0 + 4, h);
        for (0..w) |x| {
            var i: usize = (y0 + 1) * st + x + 1;
            // columna sin vecinos significativos ni coeficientes por codificar: nada que hacer
            if (ye - y0 == 4) {
                const any = (f[i] | f[i + st] | f[i + 2 * st] | f[i + 3 * st]);
                if (any & 0xFF == 0) continue;
            }
            var j: usize = y0 * w + x;
            var y = y0;
            while (y < ye) : (y += 1) {
                const fl = f[i];
                const flc = if (causal and y - y0 == 3) fl & CAUSAL_MASK else fl;
                if (fl & (SIG | VIS) == 0 and flc & 0xFF != 0) {
                    const bit = if (raw) rw.bit() else mq.decode(&cx[zc[flc & 0xFF]]);
                    if (bit != 0) {
                        const neg = if (raw) rw.bit() != 0 else decodeSign(&mq, &cx, flc);
                        m[j] = one;
                        setSig(f, i, st, neg);
                    }
                    f[i] |= VIS;
                }
                i += st;
                j += w;
            }
        }
    }
}

fn passMrp(s: *State, comptime raw: bool, bp: u5) void {
    var mq = s.mq;
    var rw = s.raw;
    var cx = s.cx;
    defer {
        s.mq = mq;
        s.raw = rw;
        s.cx = cx;
    }
    const f = s.f.ptr;
    const m = s.m.ptr;
    const st: usize = s.st;
    const w: usize = s.w;
    const h: usize = s.h;
    const causal = s.causal;
    const half: i32 = @as(i32, 1) << bp;
    var y0: usize = 0;
    while (y0 < h) : (y0 += 4) {
        const ye = @min(y0 + 4, h);
        for (0..w) |x| {
            var i: usize = (y0 + 1) * st + x + 1;
            if (ye - y0 == 4) {
                const any = (f[i] | f[i + st] | f[i + 2 * st] | f[i + 3 * st]);
                if (any & SIG == 0) continue;
            }
            var j: usize = y0 * w + x;
            var y = y0;
            while (y < ye) : (y += 1) {
                const fl = f[i];
                if (fl & (SIG | VIS) == SIG) {
                    var bit: u32 = undefined;
                    if (raw) {
                        bit = rw.bit();
                    } else {
                        const flc = if (causal and y - y0 == 3) fl & CAUSAL_MASK else fl;
                        const c: usize = if (fl & REF != 0) 16 else if (flc & 0xFF != 0) 15 else 14;
                        bit = mq.decode(&cx[c]);
                    }
                    m[j] = if (bit != 0) m[j] + half else m[j] - half;
                    f[i] = fl | REF;
                }
                i += st;
                j += w;
            }
        }
    }
}

fn passCup(s: *State, bp: u5, segmark: bool) void {
    var mq = s.mq;
    var cx = s.cx;
    defer {
        s.mq = mq;
        s.cx = cx;
    }
    const f = s.f.ptr;
    const m = s.m.ptr;
    const zc = s.zc;
    const st: usize = s.st;
    const w: usize = s.w;
    const h: usize = s.h;
    const causal = s.causal;
    const m3: u16 = if (causal) CAUSAL_MASK else 0xFFFF;
    const one: i32 = @as(i32, 3) << bp;
    var y0: usize = 0;
    while (y0 < h) : (y0 += 4) {
        const ye = @min(y0 + 4, h);
        for (0..w) |x| {
            const ia: usize = (y0 + 1) * st + x + 1;
            const ja: usize = y0 * w + x;
            var ys = y0;
            if (ye - y0 == 4) {
                const busy = (f[ia] | f[ia + st] | f[ia + 2 * st]) & (SIG | VIS | 0xFF) |
                    (f[ia + 3 * st] & m3 & (SIG | VIS | 0xFF));
                if (busy == 0) {
                    // modo de carrera: un bit dice si alguno de los cuatro se hace significativo
                    if (mq.decode(&cx[CX_RL]) == 0) continue;
                    var r: usize = mq.decode(&cx[CX_UNI]) << 1;
                    r |= mq.decode(&cx[CX_UNI]);
                    const i = ia + r * st;
                    const fl = f[i];
                    const flc = if (causal and r == 3) fl & CAUSAL_MASK else fl;
                    const neg = decodeSign(&mq, &cx, flc);
                    m[ja + r * w] = one;
                    setSig(f, i, st, neg);
                    ys = y0 + r + 1;
                }
            }
            var y = ys;
            var i = ia + (ys - y0) * st;
            var j = ja + (ys - y0) * w;
            while (y < ye) : (y += 1) {
                const fl = f[i];
                if (fl & (SIG | VIS) == 0) {
                    const flc = if (causal and y - y0 == 3) fl & CAUSAL_MASK else fl;
                    if (mq.decode(&cx[zc[flc & 0xFF]]) != 0) {
                        const neg = decodeSign(&mq, &cx, flc);
                        m[j] = one;
                        setSig(f, i, st, neg);
                    }
                }
                f[i] = f[i] & ~VIS;
                i += st;
                j += w;
            }
        }
    }
    if (segmark) {
        for (0..4) |_| _ = mq.decode(&cx[CX_UNI]);
    }
}

/// Decodifica un bloque. El resultado queda en `sc.out[0 .. w*h]` (dominio S con signo).
pub fn decodeBlock(b: *const Block, sc: *Scratch) void {
    const w = b.w;
    const h = b.h;
    const n = w * h;
    if (n == 0 or n > MAX_CB) return;
    @memset(sc.out[0..n], 0);
    const st = w + 2;
    const nf = st * (h + 2);
    if (nf > MAX_FLAGS) return;
    if (b.zbp >= b.mb) return;
    const bp0: i32 = @as(i32, @intCast(b.mb - b.zbp)) - 1;
    // más de 30 planos no caben en i32 en el dominio S: datos dañados o ROI desmesurado
    if (bp0 > 29) return;
    @memset(sc.flags[0..nf], 0);
    var s = State{
        .w = w,
        .h = h,
        .st = st,
        .f = sc.flags[0..nf],
        .m = sc.out[0..n],
        .zc = &ZC[b.orient],
        .causal = b.style & STYLE_CAUSAL != 0,
        .cx = initCx(),
    };
    const bypass = b.style & STYLE_BYPASS != 0;
    const segmark = b.style & STYLE_SEGMARK != 0;
    var k: u32 = 0; // índice de pasada
    var off: usize = 0;
    outer: for (b.segs) |seg| {
        const start = @min(off, b.data.len);
        const end = @min(off + seg.len, b.data.len);
        off += seg.len;
        const sd = b.data[start..end];
        const raw = bypass and k >= 10 and k % 3 != 0;
        if (raw) s.raw.init(sd) else s.mq.init(sd);
        for (0..seg.passes) |_| {
            const t = k % 3;
            const bp = bp0 - @as(i32, @intCast((k + 2) / 3));
            if (bp < 0) break :outer;
            const bpu: u5 = @intCast(bp);
            switch (t) {
                1 => if (raw) passSpp(&s, true, bpu) else passSpp(&s, false, bpu),
                2 => if (raw) passMrp(&s, true, bpu) else passMrp(&s, false, bpu),
                else => passCup(&s, bpu, segmark),
            }
            if (b.style & STYLE_RESET != 0) s.resetCx();
            k += 1;
        }
    }
    // signo
    for (0..h) |y| {
        const fi = (y + 1) * st + 1;
        const row = sc.out[y * w ..][0..w];
        for (row, 0..) |*v, x| {
            if (sc.flags[fi + x] & NEG != 0) v.* = -v.*;
        }
    }
}

test "tablas de contexto" {
    // sin vecinos: contexto 0 en todas las orientaciones
    for (0..4) |o| try std.testing.expectEqual(@as(u8, 0), ZC[o][0]);
    // dos vecinos horizontales en LL: 8; en HL (intercambio) con dos verticales: 8
    try std.testing.expectEqual(@as(u8, 8), ZC[0][NB_W | NB_E]);
    try std.testing.expectEqual(@as(u8, 8), ZC[1][NB_N | NB_S]);
    try std.testing.expectEqual(@as(u8, 8), ZC[3][NB_NW | NB_NE | NB_SW]);
    // signo: vecino E positivo -> contexto 12 sin inversión; negativo -> 12 invertido
    try std.testing.expectEqual(@as(u8, 12), SC[0b1000]);
    try std.testing.expectEqual(@as(u8, 12 | 0x80), SC[0b1000 | 0b1000_0000]);
}

test "capacidad de segmentos" {
    try std.testing.expectEqual(@as(u16, 10), segCapacity(0, STYLE_BYPASS));
    try std.testing.expectEqual(@as(u16, 2), segCapacity(10, STYLE_BYPASS));
    try std.testing.expectEqual(@as(u16, 1), segCapacity(12, STYLE_BYPASS));
    try std.testing.expectEqual(@as(u16, 1), segCapacity(5, STYLE_TERMALL | STYLE_BYPASS));
}
