//! JPEG 2000: flujo de código (T.800 anexo A), estructura de teselas, resoluciones, bandas,
//! precintos y bloques de código (anexo B), nivel 2 (cabeceras de paquete con árboles de
//! etiquetas y los cinco órdenes de progresión más POC) y la orquestación del resto: nivel 1
//! en paralelo por bloques, ondícula inversa, transformación de componentes (RCT/ICT) y
//! desplazamiento de nivel.
//!
//! Con `reduce` se descartan los niveles de resolución más finos: sus paquetes se leen (hay que
//! atravesarlos) pero sus bloques no se decodifican ni se guardan sus datos.
//!
//! Robustez: todo índice y tamaño sale de los datos, así que se comprueba; si los datos se
//! acaban o están dañados se decodifica lo que haya llegado.
const std = @import("std");
const Allocator = std.mem.Allocator;
const parallel = @import("../../parallel.zig");
const t1 = @import("t1.zig");
const dwt = @import("dwt.zig");

pub const Error = error{ BadJpx, TooLarge, OutOfMemory };

pub const CompInfo = struct { prec: u8, signed: bool, dx: u32, dy: u32 };

/// Un plano por componente: valores sin signo de `info.prec` bits (como mucho 16), con el
/// desplazamiento de nivel aplicado (los componentes con signo quedan centrados en la mitad
/// del rango).
pub const Plane = struct { info: CompInfo, x0: u32, y0: u32, w: u32, h: u32, data: []u16 };

pub const Planes = struct {
    /// rejilla de referencia ya reducida
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    reduce: u8,
    comps: []Plane,
};

/// Límite de muestras de salida (suma de todos los planos).
const MAX_SAMPLES: u64 = 1 << 28;
/// Límite de bloques de código por tesela (flujos dañados con bloques diminutos).
const MAX_CBS: u64 = 1 << 22;
/// Límite de precintos totales por tesela (evita OOM en `PBand` con ppx/ppy minúsculos o muchas componentes).
const MAX_PRECS: u64 = 1 << 19;
/// Coeficientes por lote de teselas (memoria de trabajo acotada).
const BATCH_COEFS: u64 = 1 << 25;

// ------------------------------------------------------------------ parámetros

const Cp = struct {
    levels: u8 = 5,
    cbw: u8 = 6,
    cbh: u8 = 6,
    style: u8 = 0,
    rev: bool = false,
    ppx: [33]u8 = [_]u8{15} ** 33,
    ppy: [33]u8 = [_]u8{15} ** 33,
};

const Cod = struct {
    sop: bool = false,
    eph: bool = false,
    prog: u8 = 0,
    layers: u16 = 1,
    mct: u8 = 0,
    cp: Cp = .{},
};

const Qc = struct {
    style: u8 = 0,
    guard: u8 = 1,
    n: u8 = 0,
    exp: [97]u8 = [_]u8{0} ** 97,
    mant: [97]u16 = [_]u16{0} ** 97,
};

const Poc = struct { rs: u8, cs: u16, lye: u16, re: u8, ce: u16, prog: u8 };

const Header = struct {
    cod: ?Cod = null,
    coc: ?[]?Cp = null,
    qcd: ?Qc = null,
    qcc: ?[]?Qc = null,
    rgn: ?[]?u8 = null,
    poc: std.ArrayList(Poc) = .empty,
};

const Siz = struct {
    x1: u32,
    y1: u32,
    x0: u32,
    y0: u32,
    tw: u32,
    th: u32,
    tx0: u32,
    ty0: u32,
    nc: u16,
    comps: []CompInfo,
    ntx: u32,
    nty: u32,
};

const TilePart = struct {
    hdr: Header = .{},
    parts: std.ArrayList([]const u8) = .empty,
    ppt: std.ArrayList(u8) = .empty,
    ppm: std.ArrayList(u8) = .empty,
    seen: bool = false,
};

const Cs = struct {
    siz: Siz,
    main: Header,
    tiles: []TilePart,
    ppm: std.ArrayList(u8) = .empty,
    has_ppm: bool = false,
};

// ------------------------------------------------------------------ lectura de marcadores

const Rd = struct {
    d: []const u8,
    p: usize = 0,
    fn u8_(r: *Rd) Error!u8 {
        if (r.p >= r.d.len) return error.BadJpx;
        r.p += 1;
        return r.d[r.p - 1];
    }
    fn u16_(r: *Rd) Error!u16 {
        if (r.p + 2 > r.d.len) return error.BadJpx;
        r.p += 2;
        return std.mem.readInt(u16, r.d[r.p - 2 ..][0..2], .big);
    }
    fn u32_(r: *Rd) Error!u32 {
        if (r.p + 4 > r.d.len) return error.BadJpx;
        r.p += 4;
        return std.mem.readInt(u32, r.d[r.p - 4 ..][0..4], .big);
    }
    fn comp(r: *Rd, nc: u16) Error!u16 {
        return if (nc < 257) try r.u8_() else try r.u16_();
    }
    fn left(r: *const Rd) usize {
        return r.d.len - @min(r.p, r.d.len);
    }
};

fn parseSiz(a: Allocator, seg: []const u8) Error!Siz {
    var r = Rd{ .d = seg };
    _ = try r.u16_(); // Rsiz
    var s: Siz = undefined;
    s.x1 = try r.u32_();
    s.y1 = try r.u32_();
    s.x0 = try r.u32_();
    s.y0 = try r.u32_();
    s.tw = try r.u32_();
    s.th = try r.u32_();
    s.tx0 = try r.u32_();
    s.ty0 = try r.u32_();
    s.nc = try r.u16_();
    if (s.nc == 0 or s.nc > 16384) return error.BadJpx;
    if (s.x1 <= s.x0 or s.y1 <= s.y0 or s.tw == 0 or s.th == 0) return error.BadJpx;
    if (s.tx0 > s.x0 or s.ty0 > s.y0) return error.BadJpx;
    if (@as(u64, s.tx0) + s.tw <= s.x0 or @as(u64, s.ty0) + s.th <= s.y0) return error.BadJpx;
    s.comps = try a.alloc(CompInfo, s.nc);
    for (s.comps) |*c| {
        const ss = try r.u8_();
        const dx = try r.u8_();
        const dy = try r.u8_();
        if (dx == 0 or dy == 0) return error.BadJpx;
        c.* = .{ .prec = @min(38, (ss & 0x7F) + 1), .signed = ss & 0x80 != 0, .dx = dx, .dy = dy };
    }
    const ntx = (@as(u64, s.x1) - s.tx0 + s.tw - 1) / s.tw;
    const nty = (@as(u64, s.y1) - s.ty0 + s.th - 1) / s.th;
    if (ntx * nty > 65535) return error.BadJpx;
    s.ntx = @intCast(ntx);
    s.nty = @intCast(nty);
    return s;
}

fn parseCp(r: *Rd, custom: bool) Error!Cp {
    var cp = Cp{};
    cp.levels = try r.u8_();
    if (cp.levels > 32) return error.BadJpx;
    cp.cbw = (try r.u8_()) + 2;
    cp.cbh = (try r.u8_()) + 2;
    if (cp.cbw > 10 or cp.cbh > 10 or cp.cbw + cp.cbh > 12) return error.BadJpx;
    cp.style = try r.u8_();
    cp.rev = (try r.u8_()) == 1;
    if (custom) {
        for (0..@as(usize, cp.levels) + 1) |k| {
            const b = r.u8_() catch break;
            cp.ppx[k] = b & 0xF;
            cp.ppy[k] = b >> 4;
        }
    }
    return cp;
}

fn parseQc(r: *Rd) Error!Qc {
    var q = Qc{};
    const s = try r.u8_();
    q.style = s & 0x1F;
    q.guard = s >> 5;
    switch (q.style) {
        0 => {
            const n = @min(97, r.left());
            for (0..n) |k| q.exp[k] = (try r.u8_()) >> 3;
            q.n = @intCast(n);
        },
        1, 2 => {
            const n = if (q.style == 1) @min(1, r.left() / 2) else @min(97, r.left() / 2);
            for (0..n) |k| {
                const v = try r.u16_();
                q.exp[k] = @intCast(v >> 11);
                q.mant[k] = v & 0x7FF;
            }
            q.n = @intCast(n);
        },
        else => return error.BadJpx,
    }
    return q;
}

fn headerMarker(a: Allocator, h: *Header, m: u16, seg: []const u8, nc: u16) Error!void {
    var r = Rd{ .d = seg };
    switch (m) {
        0xFF52 => { // COD
            var c = Cod{};
            const s = try r.u8_();
            c.sop = s & 2 != 0;
            c.eph = s & 4 != 0;
            c.prog = try r.u8_();
            c.layers = try r.u16_();
            if (c.layers == 0) c.layers = 1;
            c.mct = try r.u8_();
            c.cp = try parseCp(&r, s & 1 != 0);
            h.cod = c;
        },
        0xFF53 => { // COC
            const ci = try r.comp(nc);
            if (ci >= nc) return;
            const s = try r.u8_();
            const cp = try parseCp(&r, s & 1 != 0);
            if (h.coc == null) {
                h.coc = try a.alloc(?Cp, nc);
                @memset(h.coc.?, null);
            }
            h.coc.?[ci] = cp;
        },
        0xFF5C => h.qcd = try parseQc(&r), // QCD
        0xFF5D => { // QCC
            const ci = try r.comp(nc);
            if (ci >= nc) return;
            const q = try parseQc(&r);
            if (h.qcc == null) {
                h.qcc = try a.alloc(?Qc, nc);
                @memset(h.qcc.?, null);
            }
            h.qcc.?[ci] = q;
        },
        0xFF5E => { // RGN
            const ci = try r.comp(nc);
            if (ci >= nc) return;
            _ = try r.u8_();
            const sh = try r.u8_();
            if (h.rgn == null) {
                h.rgn = try a.alloc(?u8, nc);
                @memset(h.rgn.?, null);
            }
            h.rgn.?[ci] = sh;
        },
        0xFF5F => { // POC
            const csz: usize = if (nc < 257) 1 else 2;
            const esz = 5 + 2 * csz;
            while (r.left() >= esz) {
                const rs = try r.u8_();
                const cs = try r.comp(nc);
                const lye = try r.u16_();
                const re = try r.u8_();
                var ce: u16 = try r.comp(nc);
                if (ce == 0) ce = if (csz == 1) 256 else 16384;
                const pr = try r.u8_();
                try h.poc.append(a, .{ .rs = rs, .cs = cs, .lye = lye, .re = re, .ce = ce, .prog = pr });
            }
        },
        else => {},
    }
}

fn parse(a: Allocator, data: []const u8) Error!Cs {
    if (data.len < 4 or data[0] != 0xFF or data[1] != 0x4F) return error.BadJpx;
    var pos: usize = 2;
    var siz: ?Siz = null;
    var main = Header{};
    var cs: Cs = undefined;
    var ppm: std.ArrayList(u8) = .empty;
    var has_ppm = false;
    // cabecera principal
    while (true) {
        if (pos + 4 > data.len) return error.BadJpx;
        const m = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (m == 0xFF90) break;
        if (m == 0xFFD9) return error.BadJpx;
        if (m >> 8 != 0xFF) return error.BadJpx;
        const l = std.mem.readInt(u16, data[pos + 2 ..][0..2], .big);
        if (l < 2 or pos + 2 + l > data.len) return error.BadJpx;
        const seg = data[pos + 4 .. pos + 2 + l];
        pos += 2 + l;
        switch (m) {
            0xFF51 => siz = try parseSiz(a, seg),
            0xFF60 => { // PPM
                if (seg.len > 1) try ppm.appendSlice(a, seg[1..]);
                has_ppm = true;
            },
            else => if (siz) |s| try headerMarker(a, &main, m, seg, s.nc),
        }
    }
    const s = siz orelse return error.BadJpx;
    cs = .{ .siz = s, .main = main, .tiles = try a.alloc(TilePart, s.ntx * s.nty), .ppm = ppm, .has_ppm = has_ppm };
    for (cs.tiles) |*t| t.* = .{};
    var ppm_pos: usize = 0;
    // partes de tesela
    while (pos + 12 <= data.len) {
        const m = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (m == 0xFFD9) break;
        if (m != 0xFF90 or std.mem.readInt(u16, data[pos + 2 ..][0..2], .big) != 10) {
            // resincronizar: buscar el siguiente SOT
            const nx = std.mem.indexOfPos(u8, data, pos + 1, &.{ 0xFF, 0x90, 0x00, 0x0A }) orelse break;
            pos = nx;
            continue;
        }
        const sot = pos;
        const isot = std.mem.readInt(u16, data[pos + 4 ..][0..2], .big);
        const psot = std.mem.readInt(u32, data[pos + 6 ..][0..4], .big);
        var end: usize = if (psot == 0) data.len else @min(data.len, sot + @as(usize, psot));
        if (psot != 0 and psot < 14) end = @min(data.len, sot + 14);
        if (psot == 0 and end >= 2 and data[end - 2] == 0xFF and data[end - 1] == 0xD9) end -= 2;
        pos += 12;
        const valid = isot < cs.tiles.len;
        var tp: TilePart = .{};
        const t = if (valid) &cs.tiles[isot] else &tp;
        // cabecera de la parte
        var got_sod = false;
        while (pos + 2 <= end) {
            const mm = std.mem.readInt(u16, data[pos..][0..2], .big);
            if (mm == 0xFF93) {
                pos += 2;
                got_sod = true;
                break;
            }
            if (pos + 4 > end) break;
            const l = std.mem.readInt(u16, data[pos + 2 ..][0..2], .big);
            if (l < 2 or pos + 2 + l > end) break;
            const seg = data[pos + 4 .. pos + 2 + l];
            pos += 2 + l;
            if (mm == 0xFF61) {
                if (seg.len > 1) try t.ppt.appendSlice(a, seg[1..]);
            } else {
                headerMarker(a, &t.hdr, mm, seg, s.nc) catch {};
            }
        }
        if (got_sod and valid) {
            t.seen = true;
            try t.parts.append(a, data[@min(pos, end)..end]);
            if (has_ppm and ppm_pos + 4 <= cs.ppm.items.len) {
                const n = std.mem.readInt(u32, cs.ppm.items[ppm_pos..][0..4], .big);
                ppm_pos += 4;
                const e = @min(cs.ppm.items.len, ppm_pos + n);
                try t.ppm.appendSlice(a, cs.ppm.items[ppm_pos..e]);
                ppm_pos = e;
            }
        }
        pos = @max(end, pos);
    }
    return cs;
}

// ------------------------------------------------------------------ estructura de tesela

const TagTree = struct {
    nodes: []Node = &.{},
    w: [24]u32 = undefined,
    off: [24]u32 = undefined,
    nlev: u8 = 0,
    const Node = struct { low: u16 = 0, val: u16 = 0xFFFF };

    fn init(a: Allocator, w0: u32, h0: u32) Error!TagTree {
        var t = TagTree{};
        if (w0 == 0 or h0 == 0) return t;
        var w = w0;
        var h = h0;
        var total: u64 = 0;
        while (true) {
            t.w[t.nlev] = w;
            t.off[t.nlev] = @intCast(total);
            total +|= @as(u64, w) * @as(u64, h);
            if (total > (1 << 24)) return error.TooLarge;
            t.nlev += 1;
            if ((w <= 1 and h <= 1) or t.nlev == 24) break;
            w = (w + 1) / 2;
            h = (h + 1) / 2;
        }
        t.nodes = try a.alloc(Node, @intCast(total));
        @memset(t.nodes, .{});
        return t;
    }

    /// ¿Es el valor de la hoja (x, y) menor que `thresh`? Lee los bits necesarios.
    fn decode(t: *TagTree, br: *BitReader, x: u32, y: u32, thresh: u32) bool {
        var low: u32 = 0;
        var lev: u32 = t.nlev;
        var leaf: *Node = undefined;
        while (lev > 0) {
            lev -= 1;
            const sh: u5 = @intCast(lev);
            const n = &t.nodes[t.off[lev] + (y >> sh) * t.w[lev] + (x >> sh)];
            if (low > n.low) n.low = @intCast(@min(low, 0xFFFE)) else low = n.low;
            while (low < thresh and low < n.val) {
                if (br.bit() != 0) n.val = @intCast(low) else low += 1;
            }
            n.low = @intCast(@min(low, 0xFFFE));
            leaf = n;
        }
        return leaf.val < thresh;
    }
};

const BitReader = struct {
    d: []const u8 = &.{},
    pos: usize = 0,
    cur: u32 = 0,
    ct: u32 = 0,
    eof: bool = false,

    fn bit(br: *BitReader) u32 {
        if (br.ct == 0) {
            if (br.pos >= br.d.len) {
                br.eof = true;
                return 0;
            }
            const prev_ff = br.cur == 0xFF;
            br.cur = br.d[br.pos];
            br.pos += 1;
            br.ct = if (prev_ff) 7 else 8;
        }
        br.ct -= 1;
        return (br.cur >> @intCast(br.ct)) & 1;
    }

    fn bits(br: *BitReader, n: u32) u32 {
        var v: u32 = 0;
        for (0..@min(n, 32)) |_| v = (v << 1) | br.bit();
        return v;
    }

    /// Fin de una cabecera de paquete: se descarta el resto del byte y, si era 0xFF, también
    /// el byte de relleno que le sigue.
    fn alignEnd(br: *BitReader) void {
        if (br.cur == 0xFF) br.pos += 1;
        br.ct = 0;
        br.cur = 0;
    }
};

const CodeBlock = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    included: bool = false,
    zbp: u8 = 0,
    lblock: u8 = 3,
    npasses: u16 = 0,
    /// datos: un trozo del flujo si llegaron de una vez; si no, copia propia
    data: []const u8 = &.{},
    own: std.ArrayList(u8) = .empty,
    segs: std.ArrayList(t1.Seg) = .empty,

    fn addData(cb: *CodeBlock, a: Allocator, chunk: []const u8) Error!void {
        if (chunk.len == 0) return;
        if (cb.data.len == 0) {
            cb.data = chunk;
            return;
        }
        if (cb.own.items.len == 0) try cb.own.appendSlice(a, cb.data);
        try cb.own.appendSlice(a, chunk);
        cb.data = cb.own.items;
    }
};

const PBand = struct {
    ncbx: u32 = 0,
    ncby: u32 = 0,
    cbs: []CodeBlock = &.{},
    incl: TagTree = .{},
    zb: TagTree = .{},
};

const Band = struct {
    orient: u2,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    mb: u32,
    delta: f32,
    ox: u32 = 0,
    oy: u32 = 0,
};

const Res = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    nb: u8,
    bands: [3]Band,
    ppx: u8,
    ppy: u8,
    npx: u32,
    npy: u32,
    prec: []PBand,
    done: []u16,
};

const TComp = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    cp: Cp,
    qc: Qc,
    roi: u8,
    res: []Res,
    nkeep: u32,
    buf: []i32 = &.{},
    w: u32 = 0,
    h: u32 = 0,
};

const TileDec = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    cod: Cod,
    comps: []TComp,
    pocs: []const Poc,
};

fn ceilShr(v: i64, s: u32) i64 {
    if (s >= 63) return if (v > 0) 1 else 0;
    return -((-v) >> @intCast(s));
}

fn ceilDivU(v: u64, d: u64) u64 {
    return (v + d - 1) / d;
}

/// Parámetros resueltos por componente para una tesela (precedencias de A.6).
fn resolve(cs: *const Cs, th: *const Header, c: usize) ?struct { cod: Cod, cp: Cp, qc: Qc, roi: u8 } {
    var cod = th.cod orelse cs.main.cod orelse return null;
    var cp: Cp = (cs.main.cod orelse cod).cp;
    if (cs.main.coc) |cc| {
        if (cc[c]) |v| cp = v;
    }
    if (th.cod) |cd| cp = cd.cp;
    if (th.coc) |cc| {
        if (cc[c]) |v| cp = v;
    }
    var qc: Qc = if (cs.main.qcd) |q| q else .{};
    if (cs.main.qcc) |qq| {
        if (qq[c]) |v| qc = v;
    }
    if (th.qcd) |q| qc = q;
    if (th.qcc) |qq| {
        if (qq[c]) |v| qc = v;
    }
    var roi: u8 = 0;
    if (cs.main.rgn) |rr| {
        if (rr[c]) |v| roi = v;
    }
    if (th.rgn) |rr| {
        if (rr[c]) |v| roi = v;
    }
    cod.cp = cp;
    return .{ .cod = cod, .cp = cp, .qc = qc, .roi = roi };
}

fn tileRect(s: *const Siz, ti: u32) [4]u32 {
    const p = ti % s.ntx;
    const q = ti / s.ntx;
    const x0 = @max(@as(u64, s.tx0) + @as(u64, p) * s.tw, s.x0);
    const y0 = @max(@as(u64, s.ty0) + @as(u64, q) * s.th, s.y0);
    const x1 = @min(@as(u64, s.tx0) + @as(u64, p + 1) * s.tw, s.x1);
    const y1 = @min(@as(u64, s.ty0) + @as(u64, q + 1) * s.th, s.y1);
    return .{ @intCast(x0), @intCast(y0), @intCast(@max(x1, x0)), @intCast(@max(y1, y0)) };
}

/// Índices de cuantificación (exponente, mantisa) de la banda.
fn bandQuant(qc: *const Qc, levels: u32, r: u32, orient: u32) struct { eps: i32, mant: u16 } {
    if (qc.style == 1) {
        const nb: i32 = if (r == 0) @intCast(levels) else @intCast(levels - r + 1);
        return .{ .eps = @as(i32, qc.exp[0]) - @as(i32, @intCast(levels)) + nb, .mant = qc.mant[0] };
    }
    const idx: usize = if (r == 0) 0 else 3 * (r - 1) + orient;
    if (qc.n == 0) return .{ .eps = 8, .mant = 0 };
    const k = @min(idx, qc.n - 1);
    return .{ .eps = qc.exp[k], .mant = qc.mant[k] };
}

fn buildTile(a: Allocator, cs: *const Cs, ti: u32, reduce: u8, nprecs_out: *u64) Error!?TileDec {
    const s = &cs.siz;
    const tp = &cs.tiles[ti];
    const rc = tileRect(s, ti);
    var td = TileDec{ .x0 = rc[0], .y0 = rc[1], .x1 = rc[2], .y1 = rc[3], .cod = undefined, .comps = try a.alloc(TComp, s.nc), .pocs = &.{} };
    td.pocs = if (tp.hdr.poc.items.len > 0) tp.hdr.poc.items else cs.main.poc.items;
    var ncbs: u64 = 0;
    var nprecs: u64 = 0;
    for (td.comps, 0..) |*tc, c| {
        const rv = resolve(cs, &tp.hdr, c) orelse return null;
        if (c == 0) td.cod = rv.cod;
        const ci = s.comps[c];
        tc.* = .{
            .x0 = @intCast(ceilDivU(td.x0, ci.dx)),
            .y0 = @intCast(ceilDivU(td.y0, ci.dy)),
            .x1 = @intCast(ceilDivU(td.x1, ci.dx)),
            .y1 = @intCast(ceilDivU(td.y1, ci.dy)),
            .cp = rv.cp,
            .qc = rv.qc,
            .roi = rv.roi,
            .res = undefined,
            .nkeep = 0,
        };
        const nl: u32 = tc.cp.levels;
        const nres = nl + 1;
        tc.nkeep = nres - @min(reduce, nl);
        tc.res = try a.alloc(Res, nres);
        for (tc.res, 0..) |*res, ri| {
            const r: u32 = @intCast(ri);
            const sh = nl - r;
            res.x0 = @intCast(ceilShr(tc.x0, sh));
            res.y0 = @intCast(ceilShr(tc.y0, sh));
            res.x1 = @intCast(ceilShr(tc.x1, sh));
            res.y1 = @intCast(ceilShr(tc.y1, sh));
            res.nb = if (r == 0) 1 else 3;
            // bandas
            for (0..res.nb) |bi| {
                const orient: u2 = if (r == 0) 0 else @intCast(bi + 1);
                const nb: u32 = if (r == 0) nl else nl - r + 1;
                const xob: i64 = orient & 1;
                const yob: i64 = orient >> 1;
                const half: i64 = if (nb == 0) 0 else @as(i64, 1) << @intCast(nb - 1);
                const bx0 = ceilShr(@as(i64, tc.x0) - xob * half, nb);
                const by0 = ceilShr(@as(i64, tc.y0) - yob * half, nb);
                const bx1 = ceilShr(@as(i64, tc.x1) - xob * half, nb);
                const by1 = ceilShr(@as(i64, tc.y1) - yob * half, nb);
                const q = bandQuant(&tc.qc, nl, r, orient);
                const gain: i32 = switch (orient) {
                    0 => 0,
                    1, 2 => 1,
                    3 => 2,
                };
                const eps = @max(0, q.eps);
                const mb: i32 = @as(i32, tc.qc.guard) + eps - 1 + tc.roi;
                const e2: i32 = @as(i32, ci.prec) + gain - eps;
                const delta: f32 = std.math.ldexp(@as(f32, 1.0) + @as(f32, @floatFromInt(q.mant)) / 2048.0, e2);
                res.bands[bi] = .{
                    .orient = orient,
                    .x0 = @intCast(@max(0, bx0)),
                    .y0 = @intCast(@max(0, by0)),
                    .x1 = @intCast(@max(0, bx1)),
                    .y1 = @intCast(@max(0, by1)),
                    .mb = @intCast(@max(0, mb)),
                    .delta = delta,
                };
            }
            // precintos
            var ppx: u8 = tc.cp.ppx[ri];
            var ppy: u8 = tc.cp.ppy[ri];
            if (r > 0) {
                ppx = @max(ppx, 1);
                ppy = @max(ppy, 1);
            }
            res.ppx = ppx;
            res.ppy = ppy;
            if (res.x1 > res.x0 and res.y1 > res.y0) {
                res.npx = @intCast(ceilDivU(res.x1, @as(u64, 1) << @intCast(ppx)) - (res.x0 >> @intCast(ppx)));
                res.npy = @intCast(ceilDivU(res.y1, @as(u64, 1) << @intCast(ppy)) - (res.y0 >> @intCast(ppy)));
            } else {
                res.npx = 0;
                res.npy = 0;
            }
            const np = @as(u64, res.npx) * res.npy;
            if (np > MAX_PRECS) return error.TooLarge;
            nprecs +|= np * @as(u64, res.nb);
            if (nprecs > MAX_PRECS) return error.TooLarge;
            res.prec = try a.alloc(PBand, np * res.nb);
            res.done = try a.alloc(u16, np);
            @memset(res.done, 0);
            const pbx: u5 = @intCast(if (r == 0) ppx else ppx - 1);
            const pby: u5 = @intCast(if (r == 0) ppy else ppy - 1);
            const xcb: u5 = @intCast(@min(tc.cp.cbw, pbx));
            const ycb: u5 = @intCast(@min(tc.cp.cbh, pby));
            for (0..res.npy) |py| {
                for (0..res.npx) |px| {
                    const p = py * res.npx + px;
                    // rectángulo del precinto en coordenadas de banda
                    const gx0: u64 = ((res.x0 >> @intCast(ppx)) + @as(u64, px)) << pbx;
                    const gy0: u64 = ((res.y0 >> @intCast(ppy)) + @as(u64, py)) << pby;
                    const gx1 = gx0 + (@as(u64, 1) << pbx);
                    const gy1 = gy0 + (@as(u64, 1) << pby);
                    for (0..res.nb) |bi| {
                        const b = &res.bands[bi];
                        const pb = &res.prec[p * res.nb + bi];
                        pb.* = .{};
                        const rx0 = @max(gx0, b.x0);
                        const ry0 = @max(gy0, b.y0);
                        const rx1 = @min(gx1, b.x1);
                        const ry1 = @min(gy1, b.y1);
                        if (rx1 <= rx0 or ry1 <= ry0) continue;
                        const cx0 = rx0 >> xcb;
                        const cy0 = ry0 >> ycb;
                        pb.ncbx = @intCast(ceilDivU(rx1, @as(u64, 1) << xcb) - cx0);
                        pb.ncby = @intCast(ceilDivU(ry1, @as(u64, 1) << ycb) - cy0);
                        ncbs += @as(u64, pb.ncbx) * pb.ncby;
                        if (ncbs > MAX_CBS) return error.TooLarge;
                        pb.cbs = try a.alloc(CodeBlock, @as(usize, pb.ncbx) * pb.ncby);
                        for (0..pb.ncby) |j| {
                            for (0..pb.ncbx) |i| {
                                const x0 = (cx0 + i) << xcb;
                                const y0 = (cy0 + j) << ycb;
                                pb.cbs[j * pb.ncbx + i] = .{
                                    .x0 = @intCast(@max(x0, rx0)),
                                    .y0 = @intCast(@max(y0, ry0)),
                                    .x1 = @intCast(@min(x0 + (@as(u64, 1) << xcb), rx1)),
                                    .y1 = @intCast(@min(y0 + (@as(u64, 1) << ycb), ry1)),
                                };
                            }
                        }
                        pb.incl = try TagTree.init(a, pb.ncbx, pb.ncby);
                        pb.zb = try TagTree.init(a, pb.ncbx, pb.ncby);
                    }
                }
            }
        }
        // posiciones de las bandas en la disposición de Mallat de la resolución conservada
        for (1..tc.nkeep) |ri| {
            const prev = &tc.res[ri - 1];
            const res = &tc.res[ri];
            for (res.bands[0..3]) |*b| {
                b.ox = if (b.orient & 1 != 0) prev.x1 - prev.x0 else 0;
                b.oy = if (b.orient & 2 != 0) prev.y1 - prev.y0 else 0;
            }
        }
        const top = &tc.res[tc.nkeep - 1];
        tc.w = top.x1 - top.x0;
        tc.h = top.y1 - top.y0;
    }
    nprecs_out.* = nprecs;
    return td;
}

// ------------------------------------------------------------------ nivel 2

const PktItem = struct { cb: *CodeBlock, len: u32 };

const T2 = struct {
    a: Allocator,
    td: *TileDec,
    body: []const u8,
    pos: usize = 0,
    /// cabeceras aparte (PPM/PPT)
    sep: bool,
    hbr: BitReader = .{},
    list: std.ArrayList(PktItem) = .empty,
    stop: bool = false,

    fn numPasses(br: *BitReader) u32 {
        if (br.bit() == 0) return 1;
        if (br.bit() == 0) return 2;
        const v = br.bits(2);
        if (v < 3) return 3 + v;
        const w = br.bits(5);
        if (w < 31) return 6 + w;
        return 37 + br.bits(7);
    }

    fn packet(st: *T2, c: usize, r: usize, p: usize) Error!void {
        const tc = &st.td.comps[c];
        const res = &tc.res[r];
        const keep = r < tc.nkeep;
        const style = tc.cp.style;
        // SOP
        if (st.pos + 6 <= st.body.len and st.body[st.pos] == 0xFF and st.body[st.pos + 1] == 0x91) st.pos += 6;
        var ibr = BitReader{ .d = st.body, .pos = st.pos };
        const br: *BitReader = if (st.sep) &st.hbr else &ibr;
        if (br.pos >= br.d.len) {
            st.stop = true;
            return;
        }
        st.list.clearRetainingCapacity();
        if (br.bit() != 0) {
            const l: u32 = res.done[p];
            for (0..res.nb) |bi| {
                const pb = &res.prec[p * res.nb + bi];
                for (0..pb.ncby) |cy| {
                    for (0..pb.ncbx) |cx| {
                        const cb = &pb.cbs[cy * pb.ncbx + cx];
                        const inc = if (!cb.included)
                            pb.incl.decode(br, @intCast(cx), @intCast(cy), l + 1)
                        else
                            br.bit() != 0;
                        if (!inc) continue;
                        if (!cb.included) {
                            var t: u32 = 1;
                            while (t < 74 and !pb.zb.decode(br, @intCast(cx), @intCast(cy), t)) t += 1;
                            cb.zbp = @intCast(t - 1);
                            cb.included = true;
                        }
                        const np = numPasses(br);
                        while (br.bit() != 0) {
                            if (cb.lblock < 32) cb.lblock += 1;
                            if (br.eof) break;
                        }
                        if (@as(u32, cb.npasses) + np > 2000) {
                            st.stop = true;
                            return;
                        }
                        var rem = np;
                        var total: u64 = 0;
                        while (rem > 0) {
                            if (cb.segs.items.len == 0 or cb.segs.items[cb.segs.items.len - 1].passes >= cb.segs.items[cb.segs.items.len - 1].cap) {
                                try cb.segs.append(st.a, .{ .cap = t1.segCapacity(cb.npasses, style) });
                            }
                            const sg = &cb.segs.items[cb.segs.items.len - 1];
                            const n = @min(rem, sg.cap - sg.passes);
                            const nbits = cb.lblock + std.math.log2_int(u32, n);
                            const len = br.bits(nbits);
                            sg.passes += @intCast(n);
                            sg.len +|= len;
                            cb.npasses += @intCast(n);
                            rem -= n;
                            total += len;
                        }
                        try st.list.append(st.a, .{ .cb = cb, .len = @intCast(@min(total, 0xFFFFFFFF)) });
                    }
                }
            }
        }
        res.done[p] += 1;
        br.alignEnd();
        // EPH
        if (br.pos + 2 <= br.d.len and br.d[br.pos] == 0xFF and br.d[br.pos + 1] == 0x92) br.pos += 2;
        if (!st.sep) st.pos = br.pos;
        // cuerpo
        for (st.list.items) |it| {
            const e = @min(st.body.len, st.pos + @as(usize, it.len));
            const chunk = st.body[@min(st.pos, e)..e];
            if (keep) try it.cb.addData(st.a, chunk);
            st.pos = e;
        }
        if (br.eof) st.stop = true;
    }

    fn tryPacket(st: *T2, l: u32, r: usize, c: usize, p: usize) Error!void {
        if (st.stop) return;
        const res = &st.td.comps[c].res[r];
        if (res.done[p] != l) return;
        try st.packet(c, r, p);
    }
};

const PosEntry = struct { ky: u64, kx: u64, c: u16, r: u8, p: u32 };

fn posKeys(td: *const TileDec, siz: *const Siz, c: usize, r: usize, px: u32, py: u32) [2]u64 {
    const tc = &td.comps[c];
    const res = &tc.res[r];
    const sh: u6 = @intCast(tc.cp.levels - r);
    const ci = siz.comps[c];
    const ppx: u6 = @intCast(res.ppx);
    const ppy: u6 = @intCast(res.ppy);
    const mx = (@as(u64, 1) << ppx) - 1;
    const my = (@as(u64, 1) << ppy) - 1;
    // el primer precinto, si está recortado por el borde de la tesela, se visita en su origen
    const kx: u64 = if (px == 0 and res.x0 & mx != 0) td.x0 else ((((@as(u64, res.x0) >> ppx) + px) << ppx) << sh) * ci.dx;
    const ky: u64 = if (py == 0 and res.y0 & my != 0) td.y0 else ((((@as(u64, res.y0) >> ppy) + py) << ppy) << sh) * ci.dy;
    return .{ kx, ky };
}

fn tier2(a: Allocator, siz: *const Siz, td: *TileDec, tp: *const TilePart) Error!void {
    // cuerpo de la tesela: las partes concatenadas
    var body: []const u8 = &.{};
    if (tp.parts.items.len == 1) {
        body = tp.parts.items[0];
    } else if (tp.parts.items.len > 1) {
        var all: std.ArrayList(u8) = .empty;
        for (tp.parts.items) |pt| try all.appendSlice(a, pt);
        body = all.items;
    }
    if (body.len == 0) return;
    var st = T2{ .a = a, .td = td, .body = body, .sep = false };
    if (tp.ppm.items.len > 0) {
        st.sep = true;
        st.hbr = .{ .d = tp.ppm.items };
    } else if (tp.ppt.items.len > 0) {
        st.sep = true;
        st.hbr = .{ .d = tp.ppt.items };
    }
    const nc = td.comps.len;
    var maxres: usize = 0;
    for (td.comps) |tc| maxres = @max(maxres, tc.res.len);
    const def = [1]Poc{.{ .rs = 0, .cs = 0, .lye = td.cod.layers, .re = 33, .ce = @intCast(@min(nc, 16384)), .prog = td.cod.prog }};
    const pocs: []const Poc = if (td.pocs.len > 0) td.pocs else &def;
    var ents: std.ArrayList(PosEntry) = .empty;
    for (pocs) |pc| {
        if (st.stop) break;
        const lye: u32 = @min(pc.lye, td.cod.layers);
        const rs: usize = pc.rs;
        const re: usize = @min(@as(usize, pc.re), maxres);
        const c0: usize = pc.cs;
        const c1: usize = @min(@as(usize, pc.ce), nc);
        if (rs >= re or c0 >= c1 or lye == 0) continue;
        switch (pc.prog) {
            0 => { // LRCP
                lrcp: for (0..lye) |l| {
                    for (rs..re) |r| {
                        for (c0..c1) |c| {
                            const tc = &td.comps[c];
                            if (r >= tc.res.len) continue;
                            for (0..tc.res[r].done.len) |p| {
                                if (st.stop) break :lrcp;
                                try st.tryPacket(@intCast(l), r, c, p);
                            }
                        }
                    }
                }
            },
            1 => { // RLCP
                rlcp: for (rs..re) |r| {
                    for (0..lye) |l| {
                        for (c0..c1) |c| {
                            const tc = &td.comps[c];
                            if (r >= tc.res.len) continue;
                            for (0..tc.res[r].done.len) |p| {
                                if (st.stop) break :rlcp;
                                try st.tryPacket(@intCast(l), r, c, p);
                            }
                        }
                    }
                }
            },
            2, 3, 4 => { // RPCL, PCRL, CPRL: orden por posición
                ents.clearRetainingCapacity();
                for (c0..c1) |c| {
                    const tc = &td.comps[c];
                    for (rs..@min(re, tc.res.len)) |r| {
                        const res = &tc.res[r];
                        for (0..res.npy) |py| {
                            for (0..res.npx) |px| {
                                if (ents.items.len >= MAX_PRECS) return error.TooLarge;
                                const k = posKeys(td, siz, c, r, @intCast(px), @intCast(py));
                                try ents.append(a, .{ .kx = k[0], .ky = k[1], .c = @intCast(c), .r = @intCast(r), .p = @intCast(py * res.npx + px) });
                            }
                        }
                    }
                }
                const Cmp = struct {
                    fn rpcl(_: void, x: PosEntry, y: PosEntry) bool {
                        if (x.r != y.r) return x.r < y.r;
                        if (x.ky != y.ky) return x.ky < y.ky;
                        if (x.kx != y.kx) return x.kx < y.kx;
                        return x.c < y.c;
                    }
                    fn pcrl(_: void, x: PosEntry, y: PosEntry) bool {
                        if (x.ky != y.ky) return x.ky < y.ky;
                        if (x.kx != y.kx) return x.kx < y.kx;
                        if (x.c != y.c) return x.c < y.c;
                        return x.r < y.r;
                    }
                    fn cprl(_: void, x: PosEntry, y: PosEntry) bool {
                        if (x.c != y.c) return x.c < y.c;
                        if (x.ky != y.ky) return x.ky < y.ky;
                        if (x.kx != y.kx) return x.kx < y.kx;
                        return x.r < y.r;
                    }
                };
                switch (pc.prog) {
                    2 => std.mem.sort(PosEntry, ents.items, {}, Cmp.rpcl),
                    3 => std.mem.sort(PosEntry, ents.items, {}, Cmp.pcrl),
                    else => std.mem.sort(PosEntry, ents.items, {}, Cmp.cprl),
                }
                pos_loop: for (ents.items) |e| {
                    for (0..lye) |l| {
                        if (st.stop) break :pos_loop;
                        try st.tryPacket(@intCast(l), e.r, e.c, e.p);
                    }
                }
            },
            else => {},
        }
    }
}

// ------------------------------------------------------------------ nivel 1 en paralelo

const T1Job = struct { cb: *const CodeBlock, band: *const Band, tc: *const TComp };

const T1Ctx = struct {
    jobs: []const T1Job,
    scratch: []t1.Scratch,

    fn run(ctx: *const T1Ctx, worker: usize, i: usize) void {
        const j = ctx.jobs[i];
        const cb = j.cb;
        const band = j.band;
        const tc = j.tc;
        const sc = &ctx.scratch[worker];
        const w = cb.x1 - cb.x0;
        const h = cb.y1 - cb.y0;
        const blk = t1.Block{
            .w = w,
            .h = h,
            .orient = band.orient,
            .style = tc.cp.style,
            .mb = band.mb,
            .zbp = cb.zbp,
            .data = cb.data,
            .segs = cb.segs.items,
        };
        if (cb.npasses == 0 or cb.data.len == 0) {
            const ox0: usize = band.ox + (cb.x0 - band.x0);
            const oy0: usize = band.oy + (cb.y0 - band.y0);
            for (0..h) |y| @memset(tc.buf[(oy0 + y) * tc.w + ox0 ..][0..w], 0);
            return;
        }
        t1.decodeBlock(&blk, sc);
        const ox: usize = band.ox + (cb.x0 - band.x0);
        const oy: usize = band.oy + (cb.y0 - band.y0);
        const stride: usize = tc.w;
        const roi: u5 = @intCast(@min(tc.roi, 30));
        if (roi > 0) {
            const thr: i32 = @as(i32, 1) << roi;
            for (sc.out[0 .. w * h]) |*v| {
                const neg = v.* < 0;
                var m: i32 = if (neg) -v.* else v.*;
                if ((m >> 1) >= thr) m >>= roi;
                v.* = if (neg) -m else m;
            }
        }
        if (tc.cp.rev) {
            for (0..h) |y| {
                const src = sc.out[y * w ..][0..w];
                const dst = tc.buf[(oy + y) * stride + ox ..][0..w];
                for (src, dst) |v, *d| d.* = @divTrunc(v, 2);
            }
        } else {
            const f: f32 = 0.5 * band.delta;
            const fb: [*]f32 = @ptrCast(tc.buf.ptr);
            for (0..h) |y| {
                const src = sc.out[y * w ..][0..w];
                const dst = fb[(oy + y) * stride + ox ..][0..w];
                for (src, dst) |v, *d| d.* = @as(f32, @floatFromInt(v)) * f;
            }
        }
    }
};

// ------------------------------------------------------------------ ondícula y salida

const DwtCtx = struct {
    tcs: []const *TComp,
    tmp: []i32,
    tmp_len: usize,
    par: bool,

    fn runOne(ctx: *const DwtCtx, worker: usize, i: usize) void {
        const tc = ctx.tcs[i];
        if (tc.w == 0 or tc.h == 0) return;
        var rects: [34]dwt.Rect = undefined;
        for (0..tc.nkeep) |r| rects[r] = .{ .x0 = tc.res[r].x0, .y0 = tc.res[r].y0, .x1 = tc.res[r].x1, .y1 = tc.res[r].y1 };
        const tmp = ctx.tmp;
        if (tc.cp.rev) {
            dwt.inverse(i32, true, tc.buf, tc.w, rects[0..tc.nkeep], tmp, ctx.tmp_len, ctx.par, worker);
        } else {
            const fb: []f32 = @as([*]f32, @ptrCast(tc.buf.ptr))[0..tc.buf.len];
            const ft: []f32 = @as([*]f32, @ptrCast(tmp.ptr))[0..tmp.len];
            dwt.inverse(f32, false, fb, tc.w, rects[0..tc.nkeep], ft, ctx.tmp_len, ctx.par, worker);
        }
    }
};

const StoreJob = struct { td: *const TileDec, c: u16, mct: bool, y0: u32, y1: u32 };

const StoreCtx = struct {
    jobs: []const StoreJob,
    planes: []Plane,
    siz: *const Siz,

    inline fn rint(v: f32) i32 {
        // redondeo al par más cercano, como lrintf
        const m: f32 = 12582912.0;
        const c = std.math.clamp(v, -4.0e6, 4.0e6);
        return @intFromFloat((c + m) - m);
    }

    fn put(pl: *const Plane, shift: i32, maxv: i32, drop: u5, idx: usize, v: i32) void {
        const x = std.math.clamp(v + shift, 0, maxv);
        pl.data[idx] = @intCast(x >> drop);
    }

    fn run(ctx: *const StoreCtx, i: usize) void {
        const j = ctx.jobs[i];
        const td = j.td;
        const n: usize = if (j.mct) 3 else 1;
        var pls: [3]*const Plane = undefined;
        var tcs: [3]*const TComp = undefined;
        var shift: [3]i32 = undefined;
        var maxv: [3]i32 = undefined;
        var drop: [3]u5 = undefined;
        for (0..n) |k| {
            const c = j.c + k;
            pls[k] = &ctx.planes[c];
            tcs[k] = &td.comps[c];
            const prec = ctx.siz.comps[c].prec;
            const pe: u5 = @intCast(@min(prec, 30));
            shift[k] = @as(i32, 1) << (pe - 1);
            maxv[k] = (@as(i32, 1) << pe) - 1;
            drop[k] = if (pe > 16) pe - 16 else 0;
        }
        const tc0 = tcs[0];
        const top = &tc0.res[tc0.nkeep - 1];
        const pl0 = pls[0];
        const ox: usize = top.x0 - pl0.x0;
        const oy: usize = top.y0 - pl0.y0;
        const w: usize = tc0.w;
        const rev = tc0.cp.rev;
        for (j.y0..j.y1) |y| {
            const base = y * w;
            const pbase = (oy + y) * pl0.w + ox;
            if (!j.mct) {
                if (rev) {
                    for (0..w) |x| put(pl0, shift[0], maxv[0], drop[0], pbase + x, tc0.buf[base + x]);
                } else {
                    const fb: [*]const f32 = @ptrCast(tc0.buf.ptr);
                    for (0..w) |x| put(pl0, shift[0], maxv[0], drop[0], pbase + x, rint(fb[base + x]));
                }
                continue;
            }
            if (rev) {
                // RCT inversa
                for (0..w) |x| {
                    const y_ = tcs[0].buf[base + x];
                    const u = tcs[1].buf[base + x];
                    const v = tcs[2].buf[base + x];
                    const g = y_ - ((u + v) >> 2);
                    put(pls[0], shift[0], maxv[0], drop[0], pbase + x, v + g);
                    put(pls[1], shift[1], maxv[1], drop[1], pbase + x, g);
                    put(pls[2], shift[2], maxv[2], drop[2], pbase + x, u + g);
                }
            } else {
                // ICT inversa
                const f0: [*]const f32 = @ptrCast(tcs[0].buf.ptr);
                const f1: [*]const f32 = @ptrCast(tcs[1].buf.ptr);
                const f2: [*]const f32 = @ptrCast(tcs[2].buf.ptr);
                for (0..w) |x| {
                    const y_ = f0[base + x];
                    const cb = f1[base + x];
                    const cr = f2[base + x];
                    put(pls[0], shift[0], maxv[0], drop[0], pbase + x, rint(y_ + 1.402 * cr));
                    put(pls[1], shift[1], maxv[1], drop[1], pbase + x, rint(y_ - 0.344136 * cb - 0.714136 * cr));
                    put(pls[2], shift[2], maxv[2], drop[2], pbase + x, rint(y_ + 1.772 * cb));
                }
            }
        }
    }
};

// ------------------------------------------------------------------ entrada

/// Decodifica un flujo de código J2K. La memoria devuelta sale de `a` (pensado para un arena).
pub fn decode(a: Allocator, data: []const u8, reduce_req: u8) Error!Planes {
    var cs = try parse(a, data);
    const s = &cs.siz;
    if (cs.main.cod == null) {
        // sin COD principal: hace falta uno en cada tesela
        var any = false;
        for (cs.tiles) |t| any = any or t.hdr.cod != null;
        if (!any) return error.BadJpx;
    }
    // reducción efectiva: no más que los niveles de cualquier componente de cualquier tesela vista
    var reduce: u8 = reduce_req;
    if (cs.main.cod) |cd| reduce = @min(reduce, cd.cp.levels);
    if (cs.main.coc) |cc| {
        for (cc) |v| if (v) |cp| {
            reduce = @min(reduce, cp.levels);
        };
    }
    for (cs.tiles) |*t| {
        if (!t.seen) continue;
        if (t.hdr.cod) |cd| reduce = @min(reduce, cd.cp.levels);
        if (t.hdr.coc) |cc| {
            for (cc) |v| if (v) |cp| {
                reduce = @min(reduce, cp.levels);
            };
        }
    }
    const rs: u32 = reduce;
    var out = Planes{
        .x0 = @intCast(ceilShr(s.x0, rs)),
        .y0 = @intCast(ceilShr(s.y0, rs)),
        .x1 = @intCast(ceilShr(s.x1, rs)),
        .y1 = @intCast(ceilShr(s.y1, rs)),
        .reduce = reduce,
        .comps = try a.alloc(Plane, s.nc),
    };
    var total: u64 = 0;
    for (out.comps, s.comps) |*pl, ci| {
        const cx0: u32 = @intCast(ceilShr(@intCast(ceilDivU(s.x0, ci.dx)), rs));
        const cy0: u32 = @intCast(ceilShr(@intCast(ceilDivU(s.y0, ci.dy)), rs));
        const cx1: u32 = @intCast(ceilShr(@intCast(ceilDivU(s.x1, ci.dx)), rs));
        const cy1: u32 = @intCast(ceilShr(@intCast(ceilDivU(s.y1, ci.dy)), rs));
        const w = cx1 - cx0;
        const h = cy1 - cy0;
        total += @as(u64, w) * h;
        if (total > MAX_SAMPLES) return error.TooLarge;
        var info = ci;
        info.prec = @min(ci.prec, 16);
        pl.* = .{ .info = info, .x0 = cx0, .y0 = cy0, .w = w, .h = h, .data = &.{} };
    }
    for (out.comps, s.comps) |*pl, ci| {
        pl.data = try a.alloc(u16, @as(usize, pl.w) * pl.h);
        // valor neutro donde no llegue ninguna tesela
        const mid: u16 = if (pl.info.prec > 0) @as(u16, 1) << @intCast(pl.info.prec - 1) else 0;
        @memset(pl.data, if (ci.signed) mid else 0);
    }

    const nth = parallel.threadCount();
    const scratch = try a.alloc(t1.Scratch, nth);
    const hgpa = @import("../../heap.zig").gpa;
    var ti: u32 = 0;
    const ntiles: u32 = @intCast(cs.tiles.len);
    while (ti < ntiles) {
        var arena = std.heap.ArenaAllocator.init(hgpa);
        defer arena.deinit();
        const ta = arena.allocator();
        // lote de teselas (acotado tanto por coeficientes como por precintos y número de teselas)
        var tds: std.ArrayList(TileDec) = .empty;
        // Reservar arenas por hilo cuando hay varias teselas en el lote para paralelizar buildTile + tier2.
        var batch_tis: [256]u32 = undefined;
        var n_batch: usize = 0;
        {
            var est_coefs: u64 = 0;
            while (ti < ntiles and n_batch < 256) : (ti += 1) {
                const tp = &cs.tiles[ti];
                if (!tp.seen) continue;
                const rc = tileRect(s, ti);
                const tw: u64 = if (rc[2] > rc[0]) @intCast(@max(0, ceilShr(rc[2], rs) - ceilShr(rc[0], rs))) else 0;
                const th: u64 = if (rc[3] > rc[1]) @intCast(@max(0, ceilShr(rc[3], rs) - ceilShr(rc[1], rs))) else 0;
                const tile_coefs = tw *| th *| s.nc;
                if (n_batch > 0 and est_coefs +| tile_coefs > BATCH_COEFS) break;
                est_coefs +|= tile_coefs;
                batch_tis[n_batch] = ti;
                n_batch += 1;
            }
        }
        if (n_batch == 0) continue;
        var worker_arenas: []std.heap.ArenaAllocator = &.{};
        defer {
            for (worker_arenas) |*wa| wa.deinit();
            if (worker_arenas.len > 0) hgpa.free(worker_arenas);
        }
        if (n_batch >= 4 and nth > 1) {
            worker_arenas = try hgpa.alloc(std.heap.ArenaAllocator, nth);
            for (worker_arenas) |*wa| wa.* = std.heap.ArenaAllocator.init(hgpa);
            const slots = try ta.alloc(?TileDec, n_batch);
            @memset(slots, null);
            var oom_flag = std.atomic.Value(bool).init(false);
            var batch_precs = std.atomic.Value(u64).init(0);
            const T2Ctx = struct {
                cs: *const Cs,
                s: *const Siz,
                reduce: u8,
                tis: []const u32,
                arenas: []std.heap.ArenaAllocator,
                slots: []?TileDec,
                oom: *std.atomic.Value(bool),
                precs: *std.atomic.Value(u64),
                fn run(ctx: *const @This(), wid: usize, k: usize) void {
                    if (ctx.oom.load(.monotonic)) return;
                    if (ctx.precs.load(.monotonic) >= MAX_PRECS) return;
                    const wa = ctx.arenas[wid].allocator();
                    const idx = ctx.tis[k];
                    const tp = &ctx.cs.tiles[idx];
                    var tile_precs: u64 = 0;
                    var td = (buildTile(wa, ctx.cs, idx, ctx.reduce, &tile_precs) catch |e| {
                        if (e == error.OutOfMemory) ctx.oom.store(true, .monotonic);
                        return;
                    }) orelse return;
                    _ = ctx.precs.fetchAdd(tile_precs, .monotonic);
                    for (td.comps) |*tc| {
                        const n = @as(usize, tc.w) * tc.h;
                        tc.buf = wa.alloc(i32, n) catch {
                            ctx.oom.store(true, .monotonic);
                            return;
                        };
                    }
                    tier2(wa, ctx.s, &td, tp) catch |e| {
                        if (e == error.OutOfMemory) ctx.oom.store(true, .monotonic);
                    };
                    ctx.slots[k] = td;
                }
            };
            const t2ctx = T2Ctx{
                .cs = &cs,
                .s = s,
                .reduce = reduce,
                .tis = batch_tis[0..n_batch],
                .arenas = worker_arenas,
                .slots = slots,
                .oom = &oom_flag,
                .precs = &batch_precs,
            };
            parallel.forEachWorker(n_batch, &t2ctx, T2Ctx.run);
            if (oom_flag.load(.monotonic)) return error.OutOfMemory;
            for (slots) |sl| {
                if (sl) |td| try tds.append(ta, td);
            }
        } else {
            var batch_precs: u64 = 0;
            for (batch_tis[0..n_batch]) |idx| {
                if (tds.items.len > 0 and batch_precs >= MAX_PRECS) {
                    // devolver las teselas restantes al siguiente lote
                    ti = idx;
                    break;
                }
                const tp = &cs.tiles[idx];
                var tile_precs: u64 = 0;
                var td = (buildTile(ta, &cs, idx, reduce, &tile_precs) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => continue,
                }) orelse continue;
                batch_precs +|= tile_precs;
                for (td.comps) |*tc| {
                    const n = @as(usize, tc.w) * tc.h;
                    // sin poner a cero: cada bloque de código escribe su zona (los vacíos, ceros)
                    tc.buf = try ta.alloc(i32, n);
                }
                tier2(ta, s, &td, tp) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => {},
                };
                try tds.append(ta, td);
            }
        }
        if (tds.items.len == 0) continue;
        // nivel 1
        var jobs: std.ArrayList(T1Job) = .empty;
        for (tds.items) |*td| {
            for (td.comps) |*tc| {
                for (tc.res[0..tc.nkeep]) |*res| {
                    for (res.prec, 0..) |*pb, k| {
                        const band = &res.bands[k % res.nb];
                        for (pb.cbs) |*cb| {
                            if (cb.x1 <= cb.x0 or cb.y1 <= cb.y0) continue;
                            try jobs.append(ta, .{ .cb = cb, .band = band, .tc = tc });
                        }
                    }
                }
            }
        }
        // los bloques grandes primero reparten mejor la carga
        std.mem.sort(T1Job, jobs.items, {}, struct {
            fn lt(_: void, x: T1Job, y: T1Job) bool {
                return x.cb.data.len > y.cb.data.len;
            }
        }.lt);
        const t1ctx = T1Ctx{ .jobs = jobs.items, .scratch = scratch };
        parallel.forEachWorker(jobs.items.len, &t1ctx, T1Ctx.run);
        // ondícula
        var tcs: std.ArrayList(*TComp) = .empty;
        var maxw: usize = 0;
        var maxh: usize = 0;
        for (tds.items) |*td| {
            for (td.comps) |*tc| {
                if (tc.nkeep > 1 and tc.w > 0 and tc.h > 0) try tcs.append(ta, tc);
                maxw = @max(maxw, tc.w);
                maxh = @max(maxh, tc.h);
            }
        }
        const tl = dwt.tmpLen(maxw, maxh);
        const tmp = try ta.alignedAlloc(i32, comptime std.mem.Alignment.fromByteUnits(64), tl * nth);
        if (tcs.items.len >= nth) {
            const dc = DwtCtx{ .tcs = tcs.items, .tmp = tmp, .tmp_len = tl, .par = false };
            parallel.forEachWorker(tcs.items.len, &dc, DwtCtx.runOne);
        } else {
            const dc = DwtCtx{ .tcs = tcs.items, .tmp = tmp, .tmp_len = tl, .par = true };
            for (0..tcs.items.len) |k| DwtCtx.runOne(&dc, 0, k);
        }
        // transformación de componentes y paso a planos
        var sjobs: std.ArrayList(StoreJob) = .empty;
        for (tds.items) |*td| {
            const tcs0 = td.comps;
            var mct = td.cod.mct != 0 and s.nc >= 3 and tcs0[0].cp.rev == tcs0[1].cp.rev and tcs0[1].cp.rev == tcs0[2].cp.rev;
            if (mct) {
                for (1..3) |k| {
                    if (tcs0[k].w != tcs0[0].w or tcs0[k].h != tcs0[0].h or tcs0[k].res[tcs0[k].nkeep - 1].x0 != tcs0[0].res[tcs0[0].nkeep - 1].x0 or tcs0[k].res[tcs0[k].nkeep - 1].y0 != tcs0[0].res[tcs0[0].nkeep - 1].y0) mct = false;
                }
            }
            var c: usize = 0;
            while (c < s.nc) {
                const grp = mct and c == 0;
                const tc = &tcs0[c];
                const pl = &out.comps[c];
                const top = &tc.res[tc.nkeep - 1];
                // la tesela debe caer dentro del plano
                const fits = tc.w > 0 and tc.h > 0 and top.x0 >= pl.x0 and top.y0 >= pl.y0 and top.x0 - pl.x0 + tc.w <= pl.w and top.y0 - pl.y0 + tc.h <= pl.h;
                if (fits) {
                    var y: u32 = 0;
                    while (y < tc.h) : (y += 32) {
                        try sjobs.append(ta, .{ .td = td, .c = @intCast(c), .mct = grp, .y0 = y, .y1 = @min(y + 32, tc.h) });
                    }
                }
                c += if (grp) 3 else 1;
            }
        }
        const sc = StoreCtx{ .jobs = sjobs.items, .planes = out.comps, .siz = s };
        parallel.forEach(sjobs.items.len, &sc, StoreCtx.run);
    }
    return out;
}
