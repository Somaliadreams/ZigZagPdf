//! Fuentes CFF (Compact Font Format) tal como llegan incrustadas en un PDF: FontFile3 con
//! /Subtype /Type1C (CFF desnudo), /CIDFontType0C (CFF con claves CID) y /OpenType cuya
//! sfnt lleva una tabla 'CFF '. Lee las estructuras descritas en la nota técnica 5176 de
//! Adobe e interpreta los charstrings Type 2 (nota 5177); los charstrings Type 1 dentro de
//! un CFF (CharstringType 1, rarísimos) se admiten en su forma sencilla.
//!
//! Todo es tolerante a datos corruptos: cada lectura comprueba límites, la pila y la
//! profundidad de subrutinas están acotadas y hay un tope de operaciones por glifo, de modo
//! que una fuente rota nunca cuelga ni revienta: se devuelve lo que se haya podido dibujar.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = @import("geom.zig").Path;

/// La especificación fija 48 argumentos; se deja margen para fuentes descuidadas.
const max_stack = 96;
/// Profundidad máxima de llamadas a subrutinas (la especificación dice 10).
const max_depth = 10;
/// Tope de operadores ejecutados por glifo: corta bucles de subrutinas maliciosas.
const max_ops: u32 = 1 << 18;
const unset_width: u32 = 0xFFFF_FFFF;
const default_fm = [6]f64{ 0.001, 0, 0, 0.001, 0, 0 };

// ---------------------------------------------------------------------------------------
// Lectura de bajo nivel

fn rd16(d: []const u8, o: usize) u16 {
    if (o >= d.len or d.len - o < 2) return 0;
    return (@as(u16, d[o]) << 8) | d[o + 1];
}

fn rd32(d: []const u8, o: usize) u32 {
    if (o >= d.len or d.len - o < 4) return 0;
    return std.mem.readInt(u32, d[o..][0..4], .big);
}

/// Convierte un operando de DICT a desplazamiento; los valores absurdos se quedan en 0.
fn toOff(v: f64) usize {
    if (!std.math.isFinite(v) or v < 0 or v >= 1e9) return 0;
    return @intFromFloat(v);
}

/// Estructura INDEX: contador, tamaño de desplazamiento y matriz de desplazamientos
/// (que empiezan en 1, relativos al byte anterior a los datos).
const Index = struct {
    d: []const u8 = &.{},
    count: u32 = 0,
    osz: u8 = 1,
    offs: usize = 0,
    base: usize = 0,
    end: usize = 0,

    fn off(ix: *const Index, i: usize) usize {
        const o = ix.offs + i * ix.osz;
        if (o >= ix.d.len or ix.d.len - o < ix.osz) return 0;
        var v: usize = 0;
        for (ix.d[o .. o + ix.osz]) |b| v = (v << 8) | b;
        return v;
    }

    /// Elemento i; vacío si no existe o sus desplazamientos son incoherentes.
    fn get(ix: *const Index, i: usize) []const u8 {
        if (i >= ix.count) return &.{};
        const a = ix.off(i);
        const b = ix.off(i + 1);
        if (a == 0 or b < a or b > ix.d.len - ix.base) return &.{};
        const s = ix.base + a;
        const e = ix.base + b;
        return ix.d[s..e];
    }
};

/// Lee un INDEX que empieza en `pos`. Nunca falla: si está roto devuelve uno vacío cuyo
/// final es el del bloque (así lo que venga detrás tampoco se leerá).
fn readIndex(d: []const u8, pos: usize) Index {
    if (pos >= d.len or d.len - pos < 2) return .{ .d = d, .end = d.len };
    const n = rd16(d, pos);
    if (n == 0) return .{ .d = d, .end = pos + 2 };
    if (d.len - pos < 3) return .{ .d = d, .end = d.len };
    const osz = d[pos + 2];
    if (osz < 1 or osz > 4) return .{ .d = d, .end = d.len };
    const offs = pos + 3;
    const arr = (@as(usize, n) + 1) * osz;
    if (arr > d.len - offs) return .{ .d = d, .end = d.len };
    var ix = Index{ .d = d, .count = n, .osz = osz, .offs = offs, .base = offs + arr - 1 };
    const last = ix.off(n);
    ix.end = if (last > d.len - ix.base) d.len else ix.base + last;
    return ix;
}

/// Sesgo que se suma al número de subrutina (depende de cuántas hay).
fn subrBias(n: u32) i32 {
    if (n < 1240) return 107;
    if (n < 33900) return 1131;
    return 32768;
}

/// Recorre un DICT: acumula operandos y devuelve cada operador. Los operadores de dos
/// bytes (12 x) se devuelven como 1200 + x.
const DictIter = struct {
    d: []const u8,
    pos: usize = 0,
    args: [48]f64 = undefined,
    n: usize = 0,

    fn next(it: *DictIter) ?u16 {
        it.n = 0;
        const d = it.d;
        while (it.pos < d.len) {
            const b0 = d[it.pos];
            if (b0 <= 21) {
                it.pos += 1;
                if (b0 == 12) {
                    if (it.pos >= d.len) return null;
                    const b1 = d[it.pos];
                    it.pos += 1;
                    return 1200 + @as(u16, b1);
                }
                return b0;
            }
            var v: f64 = 0;
            if (b0 >= 32 and b0 <= 246) {
                v = @floatFromInt(@as(i32, b0) - 139);
                it.pos += 1;
            } else if (b0 >= 247 and b0 <= 250) {
                if (d.len - it.pos < 2) return null;
                v = @floatFromInt((@as(i32, b0) - 247) * 256 + d[it.pos + 1] + 108);
                it.pos += 2;
            } else if (b0 >= 251 and b0 <= 254) {
                if (d.len - it.pos < 2) return null;
                v = @floatFromInt(-(@as(i32, b0) - 251) * 256 - @as(i32, d[it.pos + 1]) - 108);
                it.pos += 2;
            } else if (b0 == 28) {
                if (d.len - it.pos < 3) return null;
                v = @floatFromInt(@as(i16, @bitCast(rd16(d, it.pos + 1))));
                it.pos += 3;
            } else if (b0 == 29) {
                if (d.len - it.pos < 5) return null;
                v = @floatFromInt(@as(i32, @bitCast(rd32(d, it.pos + 1))));
                it.pos += 5;
            } else if (b0 == 30) {
                it.pos += 1;
                v = it.real();
            } else {
                // 22-27, 31 y 255 están reservados: se saltan
                it.pos += 1;
                continue;
            }
            if (it.n < it.args.len) {
                it.args[it.n] = v;
                it.n += 1;
            }
        }
        return null;
    }

    /// Número real en BCD: nibbles 0-9, a '.', b 'E', c 'E-', e '-', f fin.
    fn real(it: *DictIter) f64 {
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        while (it.pos < it.d.len) {
            const b = it.d[it.pos];
            it.pos += 1;
            for ([2]u8{ b >> 4, b & 15 }) |nib| {
                if (nib == 0xf) return parseReal(buf[0..n]);
                if (n + 2 > buf.len) continue;
                switch (nib) {
                    0...9 => {
                        buf[n] = '0' + nib;
                        n += 1;
                    },
                    0xa => {
                        buf[n] = '.';
                        n += 1;
                    },
                    0xb => {
                        buf[n] = 'E';
                        n += 1;
                    },
                    0xc => {
                        buf[n] = 'E';
                        buf[n + 1] = '-';
                        n += 2;
                    },
                    0xe => {
                        buf[n] = '-';
                        n += 1;
                    },
                    else => {},
                }
            }
        }
        return parseReal(buf[0..n]);
    }
};

fn parseReal(s: []const u8) f64 {
    if (s.len == 0) return 0;
    const v = std.fmt.parseFloat(f64, s) catch return 0;
    return if (std.math.isFinite(v)) v else 0;
}

// ---------------------------------------------------------------------------------------
// Matrices: [a b c d e f] con la convención de PDF (vector fila por la izquierda).

fn mulM(a: [6]f64, b: [6]f64) [6]f64 {
    return .{
        a[0] * b[0] + a[1] * b[2],
        a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2],
        a[2] * b[1] + a[3] * b[3],
        a[4] * b[0] + a[5] * b[2] + b[4],
        a[4] * b[1] + a[5] * b[3] + b[5],
    };
}

/// ¿Escala razonable para una FontMatrix (entre 1/16384 y 1 de em por unidad)?
fn saneFm(m: [6]f64) bool {
    for (m) |v| if (!std.math.isFinite(v)) return false;
    const det = @abs(m[0] * m[3] - m[1] * m[2]);
    return det > 1.0 / (16384.0 * 16384.0) and det <= 4.0;
}

// ---------------------------------------------------------------------------------------
// Fuente

/// Lo que depende del Private DICT (por FD en las fuentes CID).
const FD = struct {
    subrs: Index = .{},
    bias: i32 = 107,
    dwx: f64 = 0,
    nwx: f64 = 0,
    /// Matriz final de la fuente para este FD (unidades del charstring -> em).
    fm: [6]f64 = default_fm,
};

/// Par (SID o CID, gid) para buscar glifos al revés que el charset.
const Pair = struct { key: u16, gid: u16 };

pub const Font = struct {
    data: []const u8,
    charstrings: Index,
    gsubrs: Index,
    gbias: i32,
    strings: Index,
    cs_type: u8 = 2,
    cid: bool = false,
    fds: []FD,
    /// FD de cada glifo (solo CID; vacío si no).
    fd_of: []u8,
    /// gid -> SID (o CID en fuentes CID).
    charset: []u16,
    /// charset invertido y ordenado por clave.
    inv: []Pair,
    /// código -> gid según el Encoding propio.
    enc: [256]u16 = [_]u16{0} ** 256,
    /// Avances calculados bajo demanda (bits de f32; unset_width si falta).
    widths: []u32,

    /// Analiza un CFF (o un OpenType con tabla 'CFF '). `data` debe vivir más que la fuente.
    pub fn parse(gpa: Allocator, data_in: []const u8) !Font {
        var data = data_in;
        if (data.len >= 4 and (std.mem.eql(u8, data[0..4], "OTTO") or std.mem.eql(u8, data[0..4], "\x00\x01\x00\x00") or std.mem.eql(u8, data[0..4], "true"))) {
            data = findCffTable(data) orelse return error.NoCffTable;
        }
        if (data.len < 4 or data[0] != 1) return error.BadCff;
        const hdr_size = data[2];
        const names = readIndex(data, hdr_size);
        const tops = readIndex(data, names.end);
        const strings = readIndex(data, tops.end);
        const gsubrs = readIndex(data, strings.end);
        const top = tops.get(0);
        if (top.len == 0) return error.BadCff;

        var fm = default_fm;
        var has_fm = false;
        var cs_off: usize = 0;
        var priv_size: usize = 0;
        var priv_off: usize = 0;
        var charset_off: usize = 0;
        var enc_off: usize = 0;
        var cs_type: u8 = 2;
        var cid = false;
        var fdarray_off: usize = 0;
        var fdselect_off: usize = 0;
        var it = DictIter{ .d = top };
        while (it.next()) |op| {
            const a = it.args[0..it.n];
            if (a.len == 0) continue;
            switch (op) {
                15 => charset_off = toOff(a[a.len - 1]),
                16 => enc_off = toOff(a[a.len - 1]),
                17 => cs_off = toOff(a[a.len - 1]),
                18 => if (a.len >= 2) {
                    priv_size = toOff(a[a.len - 2]);
                    priv_off = toOff(a[a.len - 1]);
                },
                1206 => cs_type = if (a[0] == 1) 1 else 2,
                1207 => if (a.len >= 6) {
                    fm = a[0..6].*;
                    has_fm = true;
                },
                1230 => cid = true,
                1236 => fdarray_off = toOff(a[a.len - 1]),
                1237 => fdselect_off = toOff(a[a.len - 1]),
                else => {},
            }
        }
        if (cs_off == 0 or cs_off >= data.len) return error.BadCff;
        const cstr = readIndex(data, cs_off);
        const n: u32 = cstr.count;
        if (n == 0) return error.BadCff;
        if (!saneFm(fm)) {
            fm = default_fm;
            has_fm = false;
        }

        // FDs: uno solo con el Private del Top DICT, o el FDArray entero si es CID
        var fds: []FD = &.{};
        errdefer if (fds.len > 0) gpa.free(fds);
        var fd_of: []u8 = &.{};
        errdefer if (fd_of.len > 0) gpa.free(fd_of);
        if (cid and fdarray_off != 0) {
            const fda = readIndex(data, fdarray_off);
            const nfd: usize = @max(1, @min(fda.count, 256));
            fds = try gpa.alloc(FD, nfd);
            for (fds, 0..) |*fd, k| {
                const fdict = fda.get(k);
                var fdm = default_fm;
                var fd_has_fm = false;
                var psize: usize = 0;
                var poff: usize = 0;
                var fit = DictIter{ .d = fdict };
                while (fit.next()) |op| {
                    const a = fit.args[0..fit.n];
                    switch (op) {
                        18 => if (a.len >= 2) {
                            psize = toOff(a[a.len - 2]);
                            poff = toOff(a[a.len - 1]);
                        },
                        1207 => if (a.len >= 6) {
                            fdm = a[0..6].*;
                            fd_has_fm = saneFm(fdm);
                        },
                        else => {},
                    }
                }
                // La matriz efectiva combina la del FD y la del Top DICT; si solo hay una
                // se usa esa, y si el producto queda absurdo se descarta.
                var mat = default_fm;
                if (fd_has_fm and has_fm) {
                    const prod = mulM(fdm, fm);
                    mat = if (saneFm(prod) and @abs(prod[0] * prod[3] - prod[1] * prod[2]) > 1e-9) prod else fdm;
                } else if (fd_has_fm) {
                    mat = fdm;
                } else if (has_fm) {
                    mat = fm;
                }
                fd.* = readPrivate(data, psize, poff, mat);
            }
            fd_of = try gpa.alloc(u8, n);
            @memset(fd_of, 0);
            readFdSelect(data, fdselect_off, fd_of);
        } else {
            fds = try gpa.alloc(FD, 1);
            fds[0] = readPrivate(data, priv_size, priv_off, fm);
        }

        const charset = try gpa.alloc(u16, n);
        errdefer gpa.free(charset);
        readCharset(data, charset_off, cid, charset);

        const inv = try gpa.alloc(Pair, n);
        errdefer gpa.free(inv);
        for (inv, 0..) |*pp, g| pp.* = .{ .key = charset[g], .gid = @intCast(g) };
        std.sort.pdq(Pair, inv, {}, struct {
            fn lt(_: void, x: Pair, y: Pair) bool {
                return if (x.key != y.key) x.key < y.key else x.gid < y.gid;
            }
        }.lt);

        const widths = try gpa.alloc(u32, n);
        @memset(widths, unset_width);

        var f = Font{
            .data = data,
            .charstrings = cstr,
            .gsubrs = gsubrs,
            .gbias = subrBias(gsubrs.count),
            .strings = strings,
            .cs_type = cs_type,
            .cid = cid,
            .fds = fds,
            .fd_of = fd_of,
            .charset = charset,
            .inv = inv,
            .widths = widths,
        };
        if (!cid) f.readEncoding(enc_off);
        return f;
    }

    pub fn deinit(f: *Font, gpa: Allocator) void {
        gpa.free(f.fds);
        if (f.fd_of.len > 0) gpa.free(f.fd_of);
        gpa.free(f.charset);
        gpa.free(f.inv);
        gpa.free(f.widths);
        f.* = undefined;
    }

    pub fn numGlyphs(f: *const Font) u32 {
        return f.charstrings.count;
    }

    pub fn isCid(f: *const Font) bool {
        return f.cid;
    }

    fn fdFor(f: *const Font, gid: u32) *const FD {
        if (gid < f.fd_of.len) {
            const k = f.fd_of[gid];
            if (k < f.fds.len) return &f.fds[k];
        }
        return &f.fds[0];
    }

    /// Matriz de la fuente para el glifo (unidades del charstring -> em).
    pub fn fontMatrix(f: *const Font, gid: u32) [6]f64 {
        return f.fdFor(gid).fm;
    }

    /// gid cuya clave de charset (SID o CID) es `key`; 0 si no hay.
    fn gidOfKey(f: *const Font, key: u32) u32 {
        if (key > 0xFFFF) return 0;
        var lo: usize = 0;
        var hi: usize = f.inv.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (f.inv[mid].key < key) lo = mid + 1 else hi = mid;
        }
        if (lo < f.inv.len and f.inv[lo].key == key) return f.inv[lo].gid;
        return 0;
    }

    /// Cadena de un SID (estándar o del String INDEX).
    pub fn sidString(f: *const Font, sid: u32) []const u8 {
        if (sid < std_strings.len) return std_strings[sid];
        return f.strings.get(sid - std_strings.len);
    }

    /// Nombre del glifo (vacío en fuentes CID).
    pub fn glyphName(f: *const Font, gid: u32) []const u8 {
        if (f.cid or gid >= f.charset.len) return "";
        return f.sidString(f.charset[gid]);
    }

    /// Glifo por nombre, vía charset y cadenas estándar; 0 si no hay.
    pub fn glyphByName(f: *const Font, name: []const u8) u32 {
        if (f.cid) return 0;
        if (std_sid_map.get(name)) |sid| {
            const g = f.gidOfKey(sid);
            if (g != 0 or sid == 0) return g;
        }
        var k: u32 = 0;
        while (k < f.strings.count) : (k += 1) {
            if (std.mem.eql(u8, f.strings.get(k), name)) {
                const g = f.gidOfKey(k + @as(u32, std_strings.len));
                if (g != 0) return g;
            }
        }
        return 0;
    }

    /// Glifo del código según el Encoding propio de la fuente; 0 si no hay.
    pub fn encodingGid(f: *const Font, code: u8) u32 {
        return f.enc[code];
    }

    /// CID -> gid por el charset (identidad si la fuente no es CID).
    pub fn cidToGid(f: *const Font, cid_v: u32) u32 {
        if (!f.cid) return cid_v;
        if (cid_v == 0) return 0;
        return f.gidOfKey(cid_v);
    }

    fn readEncoding(f: *Font, off: usize) void {
        const d = f.data;
        if (off <= 1) {
            const tbl = if (off == 0) &std_encoding else &expert_encoding;
            for (tbl, 0..) |sid, code| {
                if (sid != 0) f.enc[code] = @intCast(f.gidOfKey(sid));
            }
            return;
        }
        if (off >= d.len) return;
        const fmt = d[off];
        var pos = off + 1;
        const ng = f.numGlyphs();
        switch (fmt & 0x7f) {
            0 => {
                if (pos >= d.len) return;
                const nc = d[pos];
                pos += 1;
                var k: usize = 0;
                while (k < nc and pos < d.len) : (k += 1) {
                    if (k + 1 < ng) f.enc[d[pos]] = @intCast(k + 1);
                    pos += 1;
                }
            },
            1 => {
                if (pos >= d.len) return;
                const nr = d[pos];
                pos += 1;
                var gid: usize = 1;
                var k: usize = 0;
                while (k < nr and pos + 2 <= d.len) : (k += 1) {
                    const first: usize = d[pos];
                    const left: usize = d[pos + 1];
                    pos += 2;
                    var j: usize = 0;
                    while (j <= left and first + j < 256) : (j += 1) {
                        if (gid < ng) f.enc[first + j] = @intCast(gid);
                        gid += 1;
                    }
                }
            },
            else => return,
        }
        // suplementos: códigos adicionales que apuntan a glifos por SID
        if (fmt & 0x80 != 0 and pos < d.len) {
            const ns = d[pos];
            pos += 1;
            var k: usize = 0;
            while (k < ns and pos + 3 <= d.len) : (k += 1) {
                const code = d[pos];
                const sid = rd16(d, pos + 1);
                pos += 3;
                const g = f.gidOfKey(sid);
                if (g != 0) f.enc[code] = @intCast(g);
            }
        }
    }

    /// Avance horizontal en milésimas de em (anchura del charstring o defaultWidthX).
    pub fn advance(f: *const Font, gid: u32) f64 {
        if (gid >= f.widths.len) return 0;
        const raw = @atomicLoad(u32, &f.widths[gid], .monotonic);
        if (raw != unset_width) return @as(f32, @bitCast(raw));
        const fd = f.fdFor(gid);
        var c = Ctx{ .f = f, .gpa = @import("../heap.zig").page, .p = null, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = fd, .width_only = true };
        c.glyph(gid) catch {};
        const w: f32 = @floatCast(c.width * fd.fm[0] * 1000);
        const wf: f32 = if (std.math.isFinite(w)) w else 0;
        @atomicStore(u32, &f.widths[gid], @bitCast(wf), .monotonic);
        return wf;
    }

    /// Añade el glifo a `p` en espacio de glifo PDF (1000 unidades por em: se aplica la
    /// FontMatrix, la del FD en las CID, y se multiplica por 1000) y luego lo transforma
    /// por `m`. Mismo convenio que ttf.Font.outline.
    pub fn outline(f: *const Font, gpa: Allocator, gid: u32, p: *Path, m: [6]f64) Allocator.Error!void {
        if (gid >= f.numGlyphs()) return;
        const fd = f.fdFor(gid);
        const s = fd.fm;
        const gm = mulM(.{ s[0] * 1000, s[1] * 1000, s[2] * 1000, s[3] * 1000, s[4] * 1000, s[5] * 1000 }, m);
        var c = Ctx{ .f = f, .gpa = gpa, .p = p, .m = gm, .fd = fd };
        try c.glyph(gid);
        // seac: glifo acentuado compuesto por base + acento de StandardEncoding
        if (c.seac) |sa| {
            if (f.cid) return;
            const base = f.stdCodeGid(sa[3]);
            const acc = f.stdCodeGid(sa[4]);
            if (base != 0) {
                var cb = Ctx{ .f = f, .gpa = gpa, .p = p, .m = gm, .fd = f.fdFor(base), .allow_seac = false };
                try cb.glyph(base);
            }
            if (acc != 0) {
                const tm = mulM(.{ 1, 0, 0, 1, sa[1] - sa[0], sa[2] }, gm);
                var ca = Ctx{ .f = f, .gpa = gpa, .p = p, .m = tm, .fd = f.fdFor(acc), .allow_seac = false };
                try ca.glyph(acc);
            }
        }
    }

    /// gid del código `code` de StandardEncoding (para seac).
    fn stdCodeGid(f: *const Font, code: f64) u32 {
        if (!std.math.isFinite(code) or code < 0 or code >= 256) return 0;
        const sid = std_encoding[@intFromFloat(code)];
        if (sid == 0) return 0;
        return f.gidOfKey(sid);
    }
};

fn readPrivate(data: []const u8, size: usize, off: usize, fm: [6]f64) FD {
    var fd = FD{ .fm = fm };
    if (off == 0 or off >= data.len) return fd;
    const end = if (size > data.len - off) data.len else off + size;
    var it = DictIter{ .d = data[off..end] };
    var subrs_off: usize = 0;
    while (it.next()) |op| {
        if (it.n == 0) continue;
        const v = it.args[it.n - 1];
        switch (op) {
            19 => subrs_off = toOff(v),
            20 => fd.dwx = v,
            21 => fd.nwx = v,
            else => {},
        }
    }
    if (subrs_off != 0 and subrs_off < data.len - off) {
        fd.subrs = readIndex(data, off + subrs_off);
        fd.bias = subrBias(fd.subrs.count);
    }
    return fd;
}

fn readFdSelect(d: []const u8, off: usize, out: []u8) void {
    if (off == 0 or off >= d.len) return;
    const n = out.len;
    switch (d[off]) {
        0 => {
            for (out, 0..) |*o, g| {
                const pos = off + 1 + g;
                if (pos >= d.len) break;
                o.* = d[pos];
            }
        },
        3 => {
            const nr = rd16(d, off + 1);
            var prev_next: usize = 0;
            var r: usize = 0;
            while (r < nr) : (r += 1) {
                const pos = off + 3 + r * 3;
                if (pos + 5 > d.len) break;
                const first: usize = rd16(d, pos);
                const fdi = d[pos + 2];
                const next: usize = rd16(d, pos + 3); // el siguiente first o el centinela
                if (first < prev_next or next <= first) break;
                prev_next = next;
                var g = first;
                while (g < next and g < n) : (g += 1) out[g] = fdi;
            }
        },
        4 => {
            if (d.len < 5 or off > d.len - 5) return;
            const nr = rd32(d, off + 1);
            var prev_next: usize = 0;
            var r: usize = 0;
            while (r < nr) : (r += 1) {
                const pos = off +| 5 +| r *| 6;
                if (pos > d.len or d.len - pos < 10) break;
                const first: usize = rd32(d, pos);
                const fdi_u16 = rd16(d, pos + 4);
                const next: usize = rd32(d, pos + 6);
                if (first < prev_next or next <= first) break;
                prev_next = next;
                const fdi: u8 = if (fdi_u16 <= 255) @intCast(fdi_u16) else 0;
                var g = first;
                while (g < next and g < n) : (g += 1) out[g] = fdi;
            }
        },
        else => {},
    }
}

fn readCharset(d: []const u8, off: usize, cid: bool, out: []u16) void {
    const n = out.len;
    @memset(out, 0);
    if (off <= 2 or off >= d.len) {
        // predefinidos (o identidad para CID sin charset)
        for (out, 0..) |*o, g| {
            if (cid) {
                o.* = @intCast(@min(g, 0xFFFF));
            } else switch (off) {
                0 => o.* = if (g <= 228) @intCast(g) else 0,
                1 => o.* = if (g < expert_charset.len) expert_charset[g] else 0,
                2 => o.* = if (g < expert_subset_charset.len) expert_subset_charset[g] else 0,
                else => {},
            }
        }
        return;
    }
    const fmt = d[off];
    var pos = off + 1;
    var g: usize = 1;
    switch (fmt) {
        0 => {
            while (g < n and pos + 2 <= d.len) : (g += 1) {
                out[g] = rd16(d, pos);
                pos += 2;
            }
        },
        1, 2 => {
            const step: usize = if (fmt == 1) 3 else 4;
            while (g < n and pos + step <= d.len) {
                const first: usize = rd16(d, pos);
                const left: usize = if (fmt == 1) d[pos + 2] else rd16(d, pos + 2);
                pos += step;
                var k: usize = 0;
                while (k <= left and g < n) : (k += 1) {
                    out[g] = @intCast(@min(first + k, 0xFFFF));
                    g += 1;
                }
            }
        },
        else => {},
    }
}

/// Busca la tabla 'CFF ' en un fichero OpenType/sfnt; null si no está.
pub fn findCffTable(data: []const u8) ?[]const u8 {
    if (data.len < 12) return null;
    const nt = rd16(data, 4);
    var k: usize = 0;
    while (k < nt) : (k += 1) {
        const rec = 12 + k * 16;
        if (rec + 16 > data.len) return null;
        if (std.mem.eql(u8, data[rec .. rec + 4], "CFF ")) {
            const off: usize = rd32(data, rec + 8);
            const len: usize = rd32(data, rec + 12);
            if (off >= data.len) return null;
            const end = if (len > data.len - off) data.len else off + len;
            return data[off..end];
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------
// Intérprete de charstrings

const Ctx = struct {
    f: *const Font,
    gpa: Allocator,
    p: ?*Path,
    /// unidades del charstring -> espacio de salida
    m: [6]f64,
    fd: *const FD,
    st: [max_stack]f64 = undefined,
    sp: usize = 0,
    x: f64 = 0,
    y: f64 = 0,
    nstems: usize = 0,
    have_w: bool = false,
    width: f64 = 0,
    /// hay un contorno con trazos sin cerrar
    open: bool = false,
    done: bool = false,
    /// solo interesa la anchura: se para en cuanto se conoce
    width_only: bool = false,
    allow_seac: bool = true,
    ops: u32 = 0,
    rng: u32 = 0x2545F491,
    trans: [32]f64 = [_]f64{0} ** 32,
    /// (asb, adx, ady, bchar, achar)
    seac: ?[5]f64 = null,
    // estado propio de Type 1
    flex: bool = false,
    flex_pts: [8][2]f64 = undefined,
    nflex: usize = 0,
    ps: [16]f64 = undefined,
    psp: usize = 0,

    fn glyph(c: *Ctx, gid: u32) Allocator.Error!void {
        const cs = c.f.charstrings.get(gid);
        if (c.f.cs_type == 1) try c.runT1(cs, 0) else try c.run(cs, 0);
        if (!c.have_w) c.width = if (c.f.cs_type == 1) 0 else c.fd.dwx;
        try c.closePath();
    }

    fn tx(c: *const Ctx, x: f64, y: f64) [2]f64 {
        const m = c.m;
        return .{ m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5] };
    }

    fn closePath(c: *Ctx) Allocator.Error!void {
        if (!c.open) return;
        c.open = false;
        if (c.p) |p| try p.close(c.gpa);
    }

    fn moveTo(c: *Ctx, x: f64, y: f64) Allocator.Error!void {
        try c.closePath();
        c.x = x;
        c.y = y;
        if (c.p) |p| {
            const q = c.tx(x, y);
            try p.moveTo(c.gpa, q[0], q[1]);
        }
    }

    fn lineTo(c: *Ctx, x: f64, y: f64) Allocator.Error!void {
        c.x = x;
        c.y = y;
        c.open = true;
        if (c.p) |p| {
            const q = c.tx(x, y);
            try p.lineTo(c.gpa, q[0], q[1]);
        }
    }

    fn curveTo(c: *Ctx, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) Allocator.Error!void {
        c.x = x3;
        c.y = y3;
        c.open = true;
        if (c.p) |p| {
            const a = c.tx(x1, y1);
            const b = c.tx(x2, y2);
            const e = c.tx(x3, y3);
            try p.curveTo(c.gpa, a[0], a[1], b[0], b[1], e[0], e[1]);
        }
    }

    /// Curva relativa de 6 deltas.
    fn rcurve(c: *Ctx, a: []const f64) Allocator.Error!void {
        const x1 = c.x + a[0];
        const y1 = c.y + a[1];
        const x2 = x1 + a[2];
        const y2 = y1 + a[3];
        try c.curveTo(x1, y1, x2, y2, x2 + a[4], y2 + a[5]);
    }

    /// El primer operador que vacía la pila puede llevar delante la anchura del glifo.
    fn takeWidth(c: *Ctx, extra: bool) void {
        if (c.have_w) return;
        c.have_w = true;
        if (extra and c.sp > 0) {
            c.width = c.fd.nwx + c.st[0];
            std.mem.copyForwards(f64, c.st[0 .. c.sp - 1], c.st[1..c.sp]);
            c.sp -= 1;
        } else c.width = c.fd.dwx;
        if (c.width_only) c.done = true;
    }

    fn push(c: *Ctx, v: f64) void {
        if (c.sp >= max_stack) {
            c.done = true; // pila desbordada: charstring corrupto
            return;
        }
        c.st[c.sp] = v;
        c.sp += 1;
    }

    /// Lee un operando numérico que empieza en cs[i.*]. Devuelve null si se acaba el dato.
    fn number(cs: []const u8, i: *usize, type1: bool) ?f64 {
        const b0 = cs[i.*];
        const left = cs.len - i.*;
        if (b0 >= 32 and b0 <= 246) {
            i.* += 1;
            return @floatFromInt(@as(i32, b0) - 139);
        } else if (b0 >= 247 and b0 <= 250) {
            if (left < 2) return null;
            const v: i32 = (@as(i32, b0) - 247) * 256 + cs[i.* + 1] + 108;
            i.* += 2;
            return @floatFromInt(v);
        } else if (b0 >= 251 and b0 <= 254) {
            if (left < 2) return null;
            const v: i32 = -(@as(i32, b0) - 251) * 256 - @as(i32, cs[i.* + 1]) - 108;
            i.* += 2;
            return @floatFromInt(v);
        } else if (b0 == 255) {
            if (left < 5) return null;
            const raw: i32 = @bitCast(rd32(cs, i.* + 1));
            i.* += 5;
            // en Type 2 es un 16.16; en Type 1 un entero de 32 bits
            return if (type1) @floatFromInt(raw) else @as(f64, @floatFromInt(raw)) / 65536.0;
        } else { // 28: entero de 16 bits
            if (left < 3) return null;
            const v: i16 = @bitCast(rd16(cs, i.* + 1));
            i.* += 3;
            return @floatFromInt(v);
        }
    }

    fn callSubr(c: *Ctx, idx: Index, b: i32, depth: u32, type1: bool) Allocator.Error!void {
        if (c.sp == 0) return;
        c.sp -= 1;
        const v = c.st[c.sp];
        if (!std.math.isFinite(v) or v < -40000 or v > 70000) return;
        const k: i64 = @as(i64, @intFromFloat(v)) + b;
        if (k < 0 or k >= idx.count) return;
        const sub = idx.get(@intCast(k));
        if (type1) try c.runT1(sub, depth + 1) else try c.run(sub, depth + 1);
    }

    // ---- Type 2 -------------------------------------------------------------------------

    fn run(c: *Ctx, cs: []const u8, depth: u32) Allocator.Error!void {
        if (depth > max_depth) {
            c.done = true;
            return;
        }
        var i: usize = 0;
        while (i < cs.len) {
            if (c.done) return;
            c.ops += 1;
            if (c.ops > max_ops) {
                c.done = true;
                return;
            }
            const b0 = cs[i];
            if (b0 >= 32 or b0 == 28) {
                const v = number(cs, &i, false) orelse return;
                c.push(v);
                continue;
            }
            i += 1;
            const a = c.st[0..c.sp];
            switch (b0) {
                1, 3, 18, 23 => { // hstem vstem hstemhm vstemhm
                    c.takeWidth(c.sp % 2 == 1);
                    c.nstems += c.sp / 2;
                    c.sp = 0;
                },
                19, 20 => { // hintmask cntrmask: los argumentos pendientes son vstem implícitos
                    c.takeWidth(c.sp % 2 == 1);
                    c.nstems += c.sp / 2;
                    c.sp = 0;
                    i += (c.nstems + 7) / 8;
                },
                // (valen los operandos de la cima: hay generadores que repiten la anchura delante de
                // cada moveto, no solo del primero)
                21 => { // rmoveto
                    c.takeWidth(c.sp > 2);
                    if (c.sp >= 2) try c.moveTo(c.x + c.st[c.sp - 2], c.y + c.st[c.sp - 1]);
                    c.sp = 0;
                },
                22 => { // hmoveto
                    c.takeWidth(c.sp > 1);
                    if (c.sp >= 1) try c.moveTo(c.x + c.st[c.sp - 1], c.y);
                    c.sp = 0;
                },
                4 => { // vmoveto
                    c.takeWidth(c.sp > 1);
                    if (c.sp >= 1) try c.moveTo(c.x, c.y + c.st[c.sp - 1]);
                    c.sp = 0;
                },
                5 => { // rlineto
                    var k: usize = 0;
                    while (k + 2 <= a.len) : (k += 2) try c.lineTo(c.x + a[k], c.y + a[k + 1]);
                    c.sp = 0;
                },
                6, 7 => { // hlineto vlineto: alternan horizontal y vertical
                    var horiz = b0 == 6;
                    for (a) |v| {
                        if (horiz) try c.lineTo(c.x + v, c.y) else try c.lineTo(c.x, c.y + v);
                        horiz = !horiz;
                    }
                    c.sp = 0;
                },
                8 => { // rrcurveto
                    var k: usize = 0;
                    while (k + 6 <= a.len) : (k += 6) try c.rcurve(a[k .. k + 6]);
                    c.sp = 0;
                },
                24 => { // rcurveline: curvas y una recta final
                    var k: usize = 0;
                    while (a.len - k >= 8) : (k += 6) try c.rcurve(a[k .. k + 6]);
                    if (a.len - k >= 2) try c.lineTo(c.x + a[k], c.y + a[k + 1]);
                    c.sp = 0;
                },
                25 => { // rlinecurve: rectas y una curva final
                    var k: usize = 0;
                    while (a.len - k >= 8) : (k += 2) try c.lineTo(c.x + a[k], c.y + a[k + 1]);
                    if (a.len - k >= 6) try c.rcurve(a[k .. k + 6]);
                    c.sp = 0;
                },
                26 => { // vvcurveto
                    var k: usize = 0;
                    var dx1: f64 = 0;
                    if (a.len % 2 == 1) {
                        dx1 = a[0];
                        k = 1;
                    }
                    while (k + 4 <= a.len) : (k += 4) {
                        const x1 = c.x + dx1;
                        const y1 = c.y + a[k];
                        const x2 = x1 + a[k + 1];
                        const y2 = y1 + a[k + 2];
                        try c.curveTo(x1, y1, x2, y2, x2, y2 + a[k + 3]);
                        dx1 = 0;
                    }
                    c.sp = 0;
                },
                27 => { // hhcurveto
                    var k: usize = 0;
                    var dy1: f64 = 0;
                    if (a.len % 2 == 1) {
                        dy1 = a[0];
                        k = 1;
                    }
                    while (k + 4 <= a.len) : (k += 4) {
                        const x1 = c.x + a[k];
                        const y1 = c.y + dy1;
                        const x2 = x1 + a[k + 1];
                        const y2 = y1 + a[k + 2];
                        try c.curveTo(x1, y1, x2, y2, x2 + a[k + 3], y2);
                        dy1 = 0;
                    }
                    c.sp = 0;
                },
                30, 31 => { // vhcurveto hvcurveto: tangentes alternas; un quinto valor final
                    var horiz = b0 == 31;
                    var k: usize = 0;
                    while (k + 4 <= a.len) {
                        const last = a.len - k == 5;
                        const extra = if (last) a[k + 4] else 0;
                        if (horiz) {
                            const x1 = c.x + a[k];
                            const y1 = c.y;
                            const x2 = x1 + a[k + 1];
                            const y2 = y1 + a[k + 2];
                            try c.curveTo(x1, y1, x2, y2, x2 + extra, y2 + a[k + 3]);
                        } else {
                            const x1 = c.x;
                            const y1 = c.y + a[k];
                            const x2 = x1 + a[k + 1];
                            const y2 = y1 + a[k + 2];
                            try c.curveTo(x1, y1, x2, y2, x2 + a[k + 3], y2 + extra);
                        }
                        k += if (last) 5 else 4;
                        horiz = !horiz;
                    }
                    c.sp = 0;
                },
                10 => try c.callSubr(c.fd.subrs, c.fd.bias, depth, false),
                29 => try c.callSubr(c.f.gsubrs, c.f.gbias, depth, false),
                11 => return,
                14 => { // endchar (con la forma seac de 4 argumentos)
                    c.takeWidth(c.sp == 1 or c.sp == 5);
                    if (c.sp >= 4 and c.allow_seac and depth <= max_depth) {
                        c.seac = .{ 0, c.st[0], c.st[1], c.st[2], c.st[3] };
                    }
                    try c.closePath();
                    c.sp = 0;
                    c.done = true;
                    return;
                },
                12 => {
                    if (i >= cs.len) return;
                    const b1 = cs[i];
                    i += 1;
                    try c.escape(b1);
                },
                else => c.sp = 0, // reservados
            }
        }
    }

    fn need(c: *Ctx, n: usize) bool {
        if (c.sp >= n) return true;
        c.sp = 0;
        return false;
    }

    fn escape(c: *Ctx, op: u8) Allocator.Error!void {
        switch (op) {
            3 => if (c.need(2)) { // and
                c.sp -= 1;
                c.st[c.sp - 1] = if (c.st[c.sp - 1] != 0 and c.st[c.sp] != 0) 1 else 0;
            },
            4 => if (c.need(2)) { // or
                c.sp -= 1;
                c.st[c.sp - 1] = if (c.st[c.sp - 1] != 0 or c.st[c.sp] != 0) 1 else 0;
            },
            5 => if (c.need(1)) { // not
                c.st[c.sp - 1] = if (c.st[c.sp - 1] == 0) 1 else 0;
            },
            9 => if (c.need(1)) {
                c.st[c.sp - 1] = @abs(c.st[c.sp - 1]);
            },
            10 => if (c.need(2)) {
                c.sp -= 1;
                c.st[c.sp - 1] += c.st[c.sp];
            },
            11 => if (c.need(2)) {
                c.sp -= 1;
                c.st[c.sp - 1] -= c.st[c.sp];
            },
            12 => if (c.need(2)) { // div
                c.sp -= 1;
                const den = c.st[c.sp];
                c.st[c.sp - 1] = if (den != 0) c.st[c.sp - 1] / den else 0;
            },
            14 => if (c.need(1)) {
                c.st[c.sp - 1] = -c.st[c.sp - 1];
            },
            15 => if (c.need(2)) { // eq
                c.sp -= 1;
                c.st[c.sp - 1] = if (c.st[c.sp - 1] == c.st[c.sp]) 1 else 0;
            },
            18 => if (c.need(1)) {
                c.sp -= 1;
            },
            20 => if (c.need(2)) { // put
                const idx = c.st[c.sp - 1];
                if (std.math.isFinite(idx) and idx >= 0 and idx < c.trans.len) c.trans[@intFromFloat(idx)] = c.st[c.sp - 2];
                c.sp -= 2;
            },
            21 => if (c.need(1)) { // get
                const idx = c.st[c.sp - 1];
                c.st[c.sp - 1] = if (std.math.isFinite(idx) and idx >= 0 and idx < c.trans.len) c.trans[@intFromFloat(idx)] else 0;
            },
            22 => if (c.need(4)) { // ifelse
                const s1 = c.st[c.sp - 4];
                const s2 = c.st[c.sp - 3];
                const v1 = c.st[c.sp - 2];
                const v2 = c.st[c.sp - 1];
                c.sp -= 3;
                c.st[c.sp - 1] = if (v1 <= v2) s1 else s2;
            },
            23 => { // random en (0, 1]
                c.rng ^= c.rng << 13;
                c.rng ^= c.rng >> 17;
                c.rng ^= c.rng << 5;
                c.push((@as(f64, @floatFromInt(c.rng >> 8)) + 1) / 16777216.0);
            },
            24 => if (c.need(2)) {
                c.sp -= 1;
                c.st[c.sp - 1] *= c.st[c.sp];
            },
            26 => if (c.need(1)) {
                const v = c.st[c.sp - 1];
                c.st[c.sp - 1] = if (v > 0) @sqrt(v) else 0;
            },
            27 => if (c.need(1)) c.push(c.st[c.sp - 1]), // dup
            28 => if (c.need(2)) { // exch
                std.mem.swap(f64, &c.st[c.sp - 1], &c.st[c.sp - 2]);
            },
            29 => if (c.need(1)) { // index
                const v = c.st[c.sp - 1];
                const below = c.sp - 1;
                var k: usize = 0;
                if (std.math.isFinite(v) and v > 0 and v < @as(f64, @floatFromInt(max_stack))) k = @intFromFloat(v);
                c.st[c.sp - 1] = if (k < below) c.st[below - 1 - k] else 0;
            },
            30 => if (c.need(2)) { // roll
                const nv = c.st[c.sp - 2];
                const jv = c.st[c.sp - 1];
                c.sp -= 2;
                if (std.math.isFinite(nv) and std.math.isFinite(jv) and nv >= 1 and nv <= @as(f64, @floatFromInt(c.sp)) and @abs(jv) < 1e6) {
                    const n: usize = @intFromFloat(nv);
                    const j: i64 = @intFromFloat(jv);
                    const sh: usize = @intCast(@mod(j, @as(i64, @intCast(n))));
                    // rodar j hacia la cima = rotar a la izquierda n - j
                    std.mem.rotate(f64, c.st[c.sp - n .. c.sp], (n - sh) % n);
                }
            },
            35 => { // flex
                if (c.sp >= 12) {
                    const a = c.st[0..12];
                    try c.rcurve(a[0..6]);
                    try c.rcurve(a[6..12]);
                }
                c.sp = 0;
            },
            34 => { // hflex
                if (c.sp >= 7) {
                    const a = c.st[0..7];
                    const y0 = c.y;
                    const x1 = c.x + a[0];
                    const x2 = x1 + a[1];
                    const y2 = y0 + a[2];
                    const x3 = x2 + a[3];
                    try c.curveTo(x1, y0, x2, y2, x3, y2);
                    const x4 = x3 + a[4];
                    const x5 = x4 + a[5];
                    try c.curveTo(x4, y2, x5, y0, x5 + a[6], y0);
                }
                c.sp = 0;
            },
            36 => { // hflex1
                if (c.sp >= 9) {
                    const a = c.st[0..9];
                    const y0 = c.y;
                    const x1 = c.x + a[0];
                    const y1 = y0 + a[1];
                    const x2 = x1 + a[2];
                    const y2 = y1 + a[3];
                    const x3 = x2 + a[4];
                    try c.curveTo(x1, y1, x2, y2, x3, y2);
                    const x4 = x3 + a[5];
                    const x5 = x4 + a[6];
                    const y5 = y2 + a[7];
                    try c.curveTo(x4, y2, x5, y5, x5 + a[8], y0);
                }
                c.sp = 0;
            },
            37 => { // flex1: el último valor va en x o en y según qué desplazamiento domine
                if (c.sp >= 11) {
                    const a = c.st[0..11];
                    const x0 = c.x;
                    const y0 = c.y;
                    var dx: f64 = 0;
                    var dy: f64 = 0;
                    var k: usize = 0;
                    while (k < 10) : (k += 2) {
                        dx += a[k];
                        dy += a[k + 1];
                    }
                    try c.rcurve(a[0..6]);
                    const x4 = c.x + a[6];
                    const y4 = c.y + a[7];
                    const x5 = x4 + a[8];
                    const y5 = y4 + a[9];
                    if (@abs(dx) > @abs(dy)) {
                        try c.curveTo(x4, y4, x5, y5, x5 + a[10], y0);
                    } else {
                        try c.curveTo(x4, y4, x5, y5, x0, y5 + a[10]);
                    }
                }
                c.sp = 0;
            },
            else => c.sp = 0, // dotsection y reservados
        }
    }

    // ---- Type 1 (sin cifrar, dentro de CFF) ---------------------------------------------

    fn runT1(c: *Ctx, cs: []const u8, depth: u32) Allocator.Error!void {
        if (depth > max_depth) {
            c.done = true;
            return;
        }
        var i: usize = 0;
        while (i < cs.len) {
            if (c.done) return;
            c.ops += 1;
            if (c.ops > max_ops) {
                c.done = true;
                return;
            }
            const b0 = cs[i];
            if (b0 >= 32) {
                const v = number(cs, &i, true) orelse return;
                c.push(v);
                continue;
            }
            i += 1;
            const a = c.st[0..c.sp];
            switch (b0) {
                1, 3 => c.sp = 0,
                4 => {
                    if (a.len >= 1) try c.t1Move(0, a[0]);
                    c.sp = 0;
                },
                21 => {
                    if (a.len >= 2) try c.t1Move(a[0], a[1]);
                    c.sp = 0;
                },
                22 => {
                    if (a.len >= 1) try c.t1Move(a[0], 0);
                    c.sp = 0;
                },
                5 => {
                    if (a.len >= 2) try c.lineTo(c.x + a[0], c.y + a[1]);
                    c.sp = 0;
                },
                6 => {
                    if (a.len >= 1) try c.lineTo(c.x + a[0], c.y);
                    c.sp = 0;
                },
                7 => {
                    if (a.len >= 1) try c.lineTo(c.x, c.y + a[0]);
                    c.sp = 0;
                },
                8 => {
                    if (a.len >= 6) try c.rcurve(a[0..6]);
                    c.sp = 0;
                },
                30 => { // vhcurveto
                    if (a.len >= 4) try c.rcurve(&.{ 0, a[0], a[1], a[2], a[3], 0 });
                    c.sp = 0;
                },
                31 => { // hvcurveto
                    if (a.len >= 4) try c.rcurve(&.{ a[0], 0, a[1], a[2], 0, a[3] });
                    c.sp = 0;
                },
                9 => {
                    try c.closePath();
                    c.sp = 0;
                },
                10 => try c.callSubr(c.fd.subrs, 0, depth, true),
                11 => return,
                13 => { // hsbw
                    if (a.len >= 2) c.t1Width(a[0], 0, a[1]);
                    c.sp = 0;
                },
                14 => {
                    try c.closePath();
                    c.done = true;
                    return;
                },
                12 => {
                    if (i >= cs.len) return;
                    const b1 = cs[i];
                    i += 1;
                    try c.escapeT1(b1);
                },
                else => c.sp = 0,
            }
        }
    }

    fn t1Width(c: *Ctx, sbx: f64, sby: f64, wx: f64) void {
        c.x = sbx;
        c.y = sby;
        if (!c.have_w) {
            c.have_w = true;
            c.width = wx;
            if (c.width_only) c.done = true;
        }
    }

    fn t1Move(c: *Ctx, dx: f64, dy: f64) Allocator.Error!void {
        if (c.flex) {
            // durante un flex los rmoveto solo acumulan puntos de control
            c.x += dx;
            c.y += dy;
            if (c.nflex < c.flex_pts.len) {
                c.flex_pts[c.nflex] = .{ c.x, c.y };
                c.nflex += 1;
            }
            return;
        }
        try c.moveTo(c.x + dx, c.y + dy);
    }

    fn escapeT1(c: *Ctx, op: u8) Allocator.Error!void {
        switch (op) {
            6 => { // seac: asb adx ady bchar achar
                if (c.sp >= 5 and c.allow_seac) c.seac = c.st[0..5].*;
                try c.closePath();
                c.done = true;
            },
            7 => { // sbw
                if (c.sp >= 4) c.t1Width(c.st[0], c.st[1], c.st[2]);
                c.sp = 0;
            },
            12 => if (c.need(2)) {
                c.sp -= 1;
                const den = c.st[c.sp];
                c.st[c.sp - 1] = if (den != 0) c.st[c.sp - 1] / den else 0;
            },
            16 => { // callothersubr: solo flex (0, 1, 2) y sustitución de pistas (3)
                if (c.sp < 2) {
                    c.sp = 0;
                    return;
                }
                const num = c.st[c.sp - 1];
                const nv = c.st[c.sp - 2];
                c.sp -= 2;
                var n: usize = 0;
                if (std.math.isFinite(nv) and nv > 0 and nv <= @as(f64, @floatFromInt(c.sp))) n = @intFromFloat(nv);
                const args = c.st[c.sp - n .. c.sp];
                c.psp = 0;
                if (num == 1) {
                    c.flex = true;
                    c.nflex = 0;
                } else if (num == 0 and n >= 3) {
                    if (c.flex) {
                        c.flex = false;
                        if (c.nflex >= 7) {
                            const q = c.flex_pts;
                            try c.curveTo(q[1][0], q[1][1], q[2][0], q[2][1], q[3][0], q[3][1]);
                            try c.curveTo(q[4][0], q[4][1], q[5][0], q[5][1], q[6][0], q[6][1]);
                        }
                    }
                    // quedan endy y endx para los dos pop siguientes
                    c.ps[0] = args[2];
                    c.ps[1] = args[1];
                    c.psp = 2;
                } else if (num == 3) {
                    c.ps[0] = 3;
                    c.psp = 1;
                } else if (num != 2) {
                    for (args) |v| {
                        if (c.psp < c.ps.len) {
                            c.ps[c.psp] = v;
                            c.psp += 1;
                        }
                    }
                }
                c.sp -= n;
            },
            17 => { // pop
                if (c.psp > 0) {
                    c.psp -= 1;
                    c.push(c.ps[c.psp]);
                } else c.push(0);
            },
            33 => { // setcurrentpoint
                if (c.sp >= 2) {
                    c.x = c.st[0];
                    c.y = c.st[1];
                }
                c.sp = 0;
            },
            else => c.sp = 0, // dotsection, vstem3, hstem3
        }
    }
};

// ---------------------------------------------------------------------------------------
// Datos de la especificación: cadenas estándar, codificaciones y charsets predefinidos.

/// Las 391 cadenas estándar de CFF (SID 0 a 390).
pub const std_strings = [391][]const u8{
    ".notdef",            "space",               "exclam",             "quotedbl",           "numbersign",
    "dollar",             "percent",             "ampersand",          "quoteright",         "parenleft",
    "parenright",         "asterisk",            "plus",               "comma",              "hyphen",
    "period",             "slash",               "zero",               "one",                "two",
    "three",              "four",                "five",               "six",                "seven",
    "eight",              "nine",                "colon",              "semicolon",          "less",
    "equal",              "greater",             "question",           "at",                 "A",
    "B",                  "C",                   "D",                  "E",                  "F",
    "G",                  "H",                   "I",                  "J",                  "K",
    "L",                  "M",                   "N",                  "O",                  "P",
    "Q",                  "R",                   "S",                  "T",                  "U",
    "V",                  "W",                   "X",                  "Y",                  "Z",
    "bracketleft",        "backslash",           "bracketright",       "asciicircum",        "underscore",
    "quoteleft",          "a",                   "b",                  "c",                  "d",
    "e",                  "f",                   "g",                  "h",                  "i",
    "j",                  "k",                   "l",                  "m",                  "n",
    "o",                  "p",                   "q",                  "r",                  "s",
    "t",                  "u",                   "v",                  "w",                  "x",
    "y",                  "z",                   "braceleft",          "bar",                "braceright",
    "asciitilde",         "exclamdown",          "cent",               "sterling",           "fraction",
    "yen",                "florin",              "section",            "currency",           "quotesingle",
    "quotedblleft",       "guillemotleft",       "guilsinglleft",      "guilsinglright",     "fi",
    "fl",                 "endash",              "dagger",             "daggerdbl",          "periodcentered",
    "paragraph",          "bullet",              "quotesinglbase",     "quotedblbase",       "quotedblright",
    "guillemotright",     "ellipsis",            "perthousand",        "questiondown",       "grave",
    "acute",              "circumflex",          "tilde",              "macron",             "breve",
    "dotaccent",          "dieresis",            "ring",               "cedilla",            "hungarumlaut",
    "ogonek",             "caron",               "emdash",             "AE",                 "ordfeminine",
    "Lslash",             "Oslash",              "OE",                 "ordmasculine",       "ae",
    "dotlessi",           "lslash",              "oslash",             "oe",                 "germandbls",
    "onesuperior",        "logicalnot",          "mu",                 "trademark",          "Eth",
    "onehalf",            "plusminus",           "Thorn",              "onequarter",         "divide",
    "brokenbar",          "degree",              "thorn",              "threequarters",      "twosuperior",
    "registered",         "minus",               "eth",                "multiply",           "threesuperior",
    "copyright",          "Aacute",              "Acircumflex",        "Adieresis",          "Agrave",
    "Aring",              "Atilde",              "Ccedilla",           "Eacute",             "Ecircumflex",
    "Edieresis",          "Egrave",              "Iacute",             "Icircumflex",        "Idieresis",
    "Igrave",             "Ntilde",              "Oacute",             "Ocircumflex",        "Odieresis",
    "Ograve",             "Otilde",              "Scaron",             "Uacute",             "Ucircumflex",
    "Udieresis",          "Ugrave",              "Yacute",             "Ydieresis",          "Zcaron",
    "aacute",             "acircumflex",         "adieresis",          "agrave",             "aring",
    "atilde",             "ccedilla",            "eacute",             "ecircumflex",        "edieresis",
    "egrave",             "iacute",              "icircumflex",        "idieresis",          "igrave",
    "ntilde",             "oacute",              "ocircumflex",        "odieresis",          "ograve",
    "otilde",             "scaron",              "uacute",             "ucircumflex",        "udieresis",
    "ugrave",             "yacute",              "ydieresis",          "zcaron",             "exclamsmall",
    "Hungarumlautsmall",  "dollaroldstyle",      "dollarsuperior",     "ampersandsmall",     "Acutesmall",
    "parenleftsuperior",  "parenrightsuperior",  "twodotenleader",     "onedotenleader",     "zerooldstyle",
    "oneoldstyle",        "twooldstyle",         "threeoldstyle",      "fouroldstyle",       "fiveoldstyle",
    "sixoldstyle",        "sevenoldstyle",       "eightoldstyle",      "nineoldstyle",       "commasuperior",
    "threequartersemdash", "periodsuperior",     "questionsmall",      "asuperior",          "bsuperior",
    "centsuperior",       "dsuperior",           "esuperior",          "isuperior",          "lsuperior",
    "msuperior",          "nsuperior",           "osuperior",          "rsuperior",          "ssuperior",
    "tsuperior",          "ff",                  "ffi",                "ffl",                "parenleftinferior",
    "parenrightinferior", "Circumflexsmall",     "hyphensuperior",     "Gravesmall",         "Asmall",
    "Bsmall",             "Csmall",              "Dsmall",             "Esmall",             "Fsmall",
    "Gsmall",             "Hsmall",              "Ismall",             "Jsmall",             "Ksmall",
    "Lsmall",             "Msmall",              "Nsmall",             "Osmall",             "Psmall",
    "Qsmall",             "Rsmall",              "Ssmall",             "Tsmall",             "Usmall",
    "Vsmall",             "Wsmall",              "Xsmall",             "Ysmall",             "Zsmall",
    "colonmonetary",      "onefitted",           "rupiah",             "Tildesmall",         "exclamdownsmall",
    "centoldstyle",       "Lslashsmall",         "Scaronsmall",        "Zcaronsmall",        "Dieresissmall",
    "Brevesmall",         "Caronsmall",          "Dotaccentsmall",     "Macronsmall",        "figuredash",
    "hypheninferior",     "Ogoneksmall",         "Ringsmall",          "Cedillasmall",       "questiondownsmall",
    "oneeighth",          "threeeighths",        "fiveeighths",        "seveneighths",       "onethird",
    "twothirds",          "zerosuperior",        "foursuperior",       "fivesuperior",       "sixsuperior",
    "sevensuperior",      "eightsuperior",       "ninesuperior",       "zeroinferior",       "oneinferior",
    "twoinferior",        "threeinferior",       "fourinferior",       "fiveinferior",       "sixinferior",
    "seveninferior",      "eightinferior",       "nineinferior",       "centinferior",       "dollarinferior",
    "periodinferior",     "commainferior",       "Agravesmall",        "Aacutesmall",        "Acircumflexsmall",
    "Atildesmall",        "Adieresissmall",      "Aringsmall",         "AEsmall",            "Ccedillasmall",
    "Egravesmall",        "Eacutesmall",         "Ecircumflexsmall",   "Edieresissmall",     "Igravesmall",
    "Iacutesmall",        "Icircumflexsmall",    "Idieresissmall",     "Ethsmall",           "Ntildesmall",
    "Ogravesmall",        "Oacutesmall",         "Ocircumflexsmall",   "Otildesmall",        "Odieresissmall",
    "OEsmall",            "Oslashsmall",         "Ugravesmall",        "Uacutesmall",        "Ucircumflexsmall",
    "Udieresissmall",     "Yacutesmall",         "Thornsmall",         "Ydieresissmall",     "001.000",
    "001.001",            "001.002",             "001.003",            "Black",              "Bold",
    "Book",               "Light",               "Medium",             "Regular",            "Roman",
    "Semibold",
};

const std_sid_map = blk: {
    @setEvalBranchQuota(100000);
    var kvs: [std_strings.len]struct { []const u8, u16 } = undefined;
    for (std_strings, 0..) |s, k| kvs[k] = .{ s, k };
    break :blk std.StaticStringMap(u16).initComptime(kvs);
};

fn rng(comptime a: u16, comptime b: u16) [b - a + 1]u16 {
    var r: [b - a + 1]u16 = undefined;
    for (&r, 0..) |*v, k| v.* = a + k;
    return r;
}

/// StandardEncoding: código -> SID.
const std_encoding = blk: {
    var t = [_]u16{0} ** 256;
    for (32..127) |code| t[code] = code - 31;
    // (código, SID) de la parte alta
    const hi = [_][2]u16{
        .{ 161, 96 },  .{ 162, 97 },  .{ 163, 98 },  .{ 164, 99 },  .{ 165, 100 }, .{ 166, 101 },
        .{ 167, 102 }, .{ 168, 103 }, .{ 169, 104 }, .{ 170, 105 }, .{ 171, 106 }, .{ 172, 107 },
        .{ 173, 108 }, .{ 174, 109 }, .{ 175, 110 }, .{ 177, 111 }, .{ 178, 112 }, .{ 179, 113 },
        .{ 180, 114 }, .{ 182, 115 }, .{ 183, 116 }, .{ 184, 117 }, .{ 185, 118 }, .{ 186, 119 },
        .{ 187, 120 }, .{ 188, 121 }, .{ 189, 122 }, .{ 191, 123 }, .{ 193, 124 }, .{ 194, 125 },
        .{ 195, 126 }, .{ 196, 127 }, .{ 197, 128 }, .{ 198, 129 }, .{ 199, 130 }, .{ 200, 131 },
        .{ 202, 132 }, .{ 203, 133 }, .{ 205, 134 }, .{ 206, 135 }, .{ 207, 136 }, .{ 208, 137 },
        .{ 225, 138 }, .{ 227, 139 }, .{ 232, 140 }, .{ 233, 141 }, .{ 234, 142 }, .{ 235, 143 },
        .{ 241, 144 }, .{ 245, 145 }, .{ 248, 146 }, .{ 249, 147 }, .{ 250, 148 }, .{ 251, 149 },
    };
    for (hi) |e| t[e[0]] = e[1];
    break :blk t;
};

/// ExpertEncoding: código -> SID.
const expert_encoding = blk: {
    var t = [_]u16{0} ** 256;
    const pairs = [_][2]u16{
        .{ 32, 1 },    .{ 33, 229 },  .{ 34, 230 },  .{ 36, 231 },  .{ 37, 232 },  .{ 38, 233 },
        .{ 39, 234 },  .{ 40, 235 },  .{ 41, 236 },  .{ 42, 237 },  .{ 43, 238 },  .{ 44, 13 },
        .{ 45, 14 },   .{ 46, 15 },   .{ 47, 99 },   .{ 58, 27 },   .{ 59, 28 },   .{ 60, 249 },
        .{ 61, 250 },  .{ 62, 251 },  .{ 63, 252 },  .{ 65, 253 },  .{ 66, 254 },  .{ 67, 255 },
        .{ 68, 256 },  .{ 69, 257 },  .{ 73, 258 },  .{ 76, 259 },  .{ 77, 260 },  .{ 78, 261 },
        .{ 79, 262 },  .{ 82, 263 },  .{ 83, 264 },  .{ 84, 265 },  .{ 86, 266 },  .{ 87, 109 },
        .{ 88, 110 },  .{ 89, 267 },  .{ 90, 268 },  .{ 91, 269 },  .{ 93, 270 },  .{ 94, 271 },
        .{ 95, 272 },  .{ 96, 273 },  .{ 123, 300 }, .{ 124, 301 }, .{ 125, 302 }, .{ 126, 303 },
        .{ 161, 304 }, .{ 162, 305 }, .{ 163, 306 }, .{ 166, 307 }, .{ 167, 308 }, .{ 168, 309 },
        .{ 169, 310 }, .{ 170, 311 }, .{ 172, 312 }, .{ 175, 313 }, .{ 178, 314 }, .{ 179, 315 },
        .{ 182, 316 }, .{ 183, 317 }, .{ 184, 318 }, .{ 188, 158 }, .{ 189, 155 }, .{ 190, 163 },
        .{ 191, 319 }, .{ 192, 320 }, .{ 193, 321 }, .{ 194, 322 }, .{ 195, 323 }, .{ 196, 324 },
        .{ 197, 325 }, .{ 200, 326 }, .{ 201, 150 }, .{ 202, 164 }, .{ 203, 169 }, .{ 204, 327 },
        .{ 205, 328 }, .{ 206, 329 }, .{ 207, 330 }, .{ 208, 331 }, .{ 209, 332 }, .{ 220, 343 },
        .{ 221, 344 }, .{ 222, 345 }, .{ 223, 346 },
    };
    for (pairs) |e| t[e[0]] = e[1];
    for (48..58) |code| t[code] = code - 48 + 239; // zerooldstyle..nineoldstyle
    for (97..123) |code| t[code] = code - 97 + 274; // Asmall..Zsmall
    for (210..220) |code| t[code] = code - 210 + 333; // zeroinferior..nineinferior
    for (224..256) |code| t[code] = code - 224 + 347; // Agravesmall..Ydieresissmall
    break :blk t;
};

/// Charset predefinido Expert: gid -> SID.
const expert_charset = [_]u16{ 0, 1, 229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 13, 14, 15, 99 } ++
    rng(239, 248) ++ [_]u16{ 27, 28 } ++ rng(249, 266) ++ [_]u16{ 109, 110 } ++ rng(267, 318) ++
    [_]u16{ 158, 155, 163 } ++ rng(319, 326) ++ [_]u16{ 150, 164, 169 } ++ rng(327, 378);

/// Charset predefinido ExpertSubset: gid -> SID.
const expert_subset_charset = [_]u16{ 0, 1, 231, 232, 235, 236, 237, 238, 13, 14, 15, 99 } ++
    rng(239, 248) ++ [_]u16{ 27, 28, 249, 250, 251 } ++ rng(253, 266) ++ [_]u16{ 109, 110 } ++
    rng(267, 270) ++ [_]u16{ 272, 300, 301, 302, 305, 314, 315, 158, 155, 163 } ++ rng(320, 326) ++
    [_]u16{ 150, 164, 169 } ++ rng(327, 346);

// ---------------------------------------------------------------------------------------
// Pruebas

const testing = std.testing;

/// Codifica un entero como operando de charstring Type 2.
fn tNum(out: *std.ArrayList(u8), gpa: Allocator, v: i32) !void {
    if (v >= -107 and v <= 107) {
        try out.append(gpa, @intCast(v + 139));
    } else if (v >= 108 and v <= 1131) {
        const w = v - 108;
        try out.appendSlice(gpa, &.{ @intCast(247 + @divTrunc(w, 256)), @intCast(@mod(w, 256)) });
    } else if (v <= -108 and v >= -1131) {
        const w = -v - 108;
        try out.appendSlice(gpa, &.{ @intCast(251 + @divTrunc(w, 256)), @intCast(@mod(w, 256)) });
    } else {
        const u: u16 = @bitCast(@as(i16, @intCast(v)));
        try out.appendSlice(gpa, &.{ 28, @intCast(u >> 8), @intCast(u & 0xff) });
    }
}

/// Charstring a partir de una lista de números y operadores (op = 1000 + código; 1200 + x
/// para los de escape).
fn tCs(gpa: Allocator, items: []const i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (items) |v| {
        if (v >= 1200) {
            try out.appendSlice(gpa, &.{ 12, @intCast(v - 1200) });
        } else if (v >= 1000) {
            try out.append(gpa, @intCast(v - 1000));
        } else try tNum(&out, gpa, v);
    }
    return out.toOwnedSlice(gpa);
}

fn tIndex(out: *std.ArrayList(u8), gpa: Allocator, items: []const []const u8) !void {
    try out.appendSlice(gpa, &.{ @intCast(items.len >> 8), @intCast(items.len & 0xff) });
    if (items.len == 0) return;
    try out.append(gpa, 4);
    var o: u32 = 1;
    for (0..items.len + 1) |k| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, o, .big);
        try out.appendSlice(gpa, &b);
        if (k < items.len) o += @intCast(items[k].len);
    }
    for (items) |it| try out.appendSlice(gpa, it);
}

fn tDictInt(out: *std.ArrayList(u8), gpa: Allocator, v: i32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .big);
    try out.append(gpa, 29);
    try out.appendSlice(gpa, &b);
}

const rmoveto = 1021;
const hmoveto = 1022;
const vmoveto = 1004;
const rlineto = 1005;
const hlineto = 1006;
const rrcurveto = 1008;
const callsubr = 1010;
const callgsubr = 1029;
const ret = 1011;
const endchar = 1014;
const hstem = 1001;
const hintmask = 1019;
const hvcurveto = 1031;

/// Construye un CFF mínimo con charset propio:
/// gid 1 'A', 2 'acute', 3 'Aacute' (seac), 4 subrutinas y aritmética, 5 flex, 6 hintmask.
fn buildTestFont(gpa: Allocator) ![]u8 {
    const g0 = try tCs(gpa, &.{endchar});
    defer gpa.free(g0);
    // A: anchura 500 (nominal 0) y un cuadrado 100..300
    const g1 = try tCs(gpa, &.{ 500, 100, 100, rmoveto, 200, 0, rlineto, 0, 200, rlineto, -200, 0, rlineto, endchar });
    defer gpa.free(g1);
    // acute: sin anchura (default 250), triángulo pequeño
    const g2 = try tCs(gpa, &.{ 0, 0, rmoveto, 50, 0, 0, 50, rlineto, endchar });
    defer gpa.free(g2);
    // Aacute: seac A + acute (código 194) desplazado (120, 400)
    const g3 = try tCs(gpa, &.{ 600, 120, 400, 65, 194, endchar });
    defer gpa.free(g3);
    // subrutina local 0 (-107 con sesgo) y global 0; aritmética 3 4 add 2 mul = 14
    const g4 = try tCs(gpa, &.{ 10, 10, rmoveto, -107, callsubr, -107, callgsubr, 3, 4, 1210, 2, 1224, 0, rlineto, 5, 0, 1220, 0, 0, 1221, 0, 1218, rlineto, endchar });
    defer gpa.free(g4);
    // flex y hflex
    const g5 = try tCs(gpa, &.{ 0, 0, rmoveto, 10, 10, 10, 10, 10, 10, 10, -10, 10, -10, 10, -10, 50, 1235, 10, 10, 10, 10, 10, 10, 10, 1234, endchar });
    defer gpa.free(g5);
    // hstem + hintmask con vstem implícito (2 stems -> 1 byte de máscara) y hvcurveto de 5
    var g6l: std.ArrayList(u8) = .empty;
    defer g6l.deinit(gpa);
    const g6a = try tCs(gpa, &.{ 0, 20, hstem, 0, 30, hintmask });
    defer gpa.free(g6a);
    try g6l.appendSlice(gpa, g6a);
    try g6l.append(gpa, 0xC0);
    const g6b = try tCs(gpa, &.{ 0, 0, rmoveto, 100, 50, 50, 100, 7, hvcurveto, endchar });
    defer gpa.free(g6b);
    try g6l.appendSlice(gpa, g6b);
    const lsub = try tCs(gpa, &.{ 0, 50, rlineto, ret });
    defer gpa.free(lsub);
    const gsub = try tCs(gpa, &.{ 50, 0, rlineto, ret });
    defer gpa.free(gsub);

    // Private DICT: defaultWidthX 250, nominalWidthX 0, Subrs justo detrás
    var priv: std.ArrayList(u8) = .empty;
    defer priv.deinit(gpa);
    try tDictInt(&priv, gpa, 250);
    try priv.append(gpa, 20);
    try tDictInt(&priv, gpa, 0);
    try priv.append(gpa, 21);
    try tDictInt(&priv, gpa, 0); // se corrige abajo
    try priv.append(gpa, 19);
    const priv_len: i32 = @intCast(priv.items.len);
    std.mem.writeInt(i32, priv.items[priv.items.len - 5 ..][0..4], priv_len, .big);

    // Cabecera, Name, Top DICT (tamaño fijo con enteros de 5 bytes), String, GSubrs
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 1, 0, 4, 4 });
    try tIndex(&out, gpa, &.{"T"});
    // top dict: charset, CharStrings, Private(size, off): 4 enteros + 3 operadores
    const top_len = 5 * 4 + 3;
    const top_index_len = 2 + 1 + 8 + top_len;
    const after_top = out.items.len + top_index_len;
    var tail: std.ArrayList(u8) = .empty;
    defer tail.deinit(gpa);
    try tIndex(&tail, gpa, &.{}); // String INDEX
    try tIndex(&tail, gpa, &.{gsub});
    const charset_off = after_top + tail.items.len;
    // charset formato 0: A(34) acute(125) Aacute(171) y tres nombres más
    try tail.append(gpa, 0);
    for ([_]u16{ 34, 125, 171, 66, 67, 68 }) |sid| try tail.appendSlice(gpa, &.{ @intCast(sid >> 8), @intCast(sid & 0xff) });
    const cs_off = after_top + tail.items.len;
    try tIndex(&tail, gpa, &.{ g0, g1, g2, g3, g4, g5, g6l.items });
    const priv_off = after_top + tail.items.len;
    try tail.appendSlice(gpa, priv.items);
    try tIndex(&tail, gpa, &.{lsub});

    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(gpa);
    try tDictInt(&top, gpa, @intCast(charset_off));
    try top.append(gpa, 15);
    try tDictInt(&top, gpa, @intCast(cs_off));
    try top.append(gpa, 17);
    try tDictInt(&top, gpa, @intCast(priv.items.len));
    try tDictInt(&top, gpa, @intCast(priv_off));
    try top.append(gpa, 18);
    try testing.expectEqual(@as(usize, top_len), top.items.len);
    try tIndex(&out, gpa, &.{top.items});
    try testing.expectEqual(after_top, out.items.len);
    try out.appendSlice(gpa, tail.items);
    return out.toOwnedSlice(gpa);
}

test "INDEX y DICT" {
    // INDEX con offSize 1: dos elementos "ab", "c"
    const d = [_]u8{ 0, 2, 1, 1, 3, 4, 'a', 'b', 'c', 0xff };
    const ix = readIndex(&d, 0);
    try testing.expectEqual(@as(u32, 2), ix.count);
    try testing.expectEqualStrings("ab", ix.get(0));
    try testing.expectEqualStrings("c", ix.get(1));
    try testing.expectEqual(@as(usize, 9), ix.end);
    try testing.expectEqual(@as(usize, 0), ix.get(2).len);
    // INDEX truncado
    const bad = [_]u8{ 0, 5, 2, 0 };
    try testing.expectEqual(@as(u32, 0), readIndex(&bad, 0).count);

    // DICT: -2.25 (real), 0.140541E-3, 1000 (entero corto) y operador 12 7
    const dd = [_]u8{ 0x1e, 0xe2, 0xa2, 0x5f, 0x1e, 0x0a, 0x14, 0x05, 0x41, 0xc3, 0xff, 28, 0x03, 0xe8, 139, 12, 7, 17 };
    var it = DictIter{ .d = &dd };
    try testing.expectEqual(@as(?u16, 1207), it.next());
    try testing.expectEqual(@as(usize, 4), it.n);
    try testing.expectApproxEqAbs(@as(f64, -2.25), it.args[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.140541e-3), it.args[1], 1e-12);
    try testing.expectEqual(@as(f64, 1000), it.args[2]);
    try testing.expectEqual(@as(f64, 0), it.args[3]);
    try testing.expectEqual(@as(?u16, 17), it.next());
    try testing.expectEqual(@as(?u16, null), it.next());
}

test "tablas estándar" {
    try testing.expectEqualStrings("Semibold", std_strings[390]);
    try testing.expectEqualStrings("zcaron", std_strings[228]);
    try testing.expectEqualStrings("Zsmall", std_strings[299]);
    try testing.expectEqualStrings("Ydieresissmall", std_strings[378]);
    try testing.expectEqual(@as(?u16, 171), std_sid_map.get("Aacute"));
    try testing.expectEqualStrings("A", std_strings[std_encoding['A']]);
    try testing.expectEqualStrings("germandbls", std_strings[std_encoding[251]]);
    try testing.expectEqualStrings("acute", std_strings[std_encoding[194]]);
    try testing.expectEqualStrings("Ydieresissmall", std_strings[expert_encoding[255]]);
    try testing.expectEqualStrings("nineinferior", std_strings[expert_encoding[219]]);
    try testing.expectEqual(@as(usize, 166), expert_charset.len);
    try testing.expectEqual(@as(usize, 87), expert_subset_charset.len);
}

fn pathPts(p: *const Path) []const [2]f64 {
    return p.pts.items;
}

test "fuente mínima: contornos, anchuras, seac, subrutinas, flex" {
    const gpa = testing.allocator;
    const data = try buildTestFont(gpa);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);
    try testing.expectEqual(@as(u32, 7), f.numGlyphs());
    try testing.expect(!f.isCid());
    try testing.expectEqual(@as(u32, 1), f.glyphByName("A"));
    try testing.expectEqual(@as(u32, 3), f.glyphByName("Aacute"));
    try testing.expectEqual(@as(u32, 0), f.glyphByName("Z"));
    try testing.expectEqualStrings("acute", f.glyphName(2));
    // Encoding estándar (offset 0) a través del charset
    try testing.expectEqual(@as(u32, 1), f.encodingGid('A'));
    try testing.expectEqual(@as(u32, 2), f.encodingGid(194));
    try testing.expectEqual(@as(u32, 0), f.encodingGid('B'));
    try testing.expectEqual(@as(u32, 5), f.cidToGid(5));

    try testing.expectEqual(@as(f64, 500), f.advance(1));
    try testing.expectEqual(@as(f64, 250), f.advance(2));
    try testing.expectEqual(@as(f64, 600), f.advance(3));
    try testing.expectEqual(@as(f64, 500), f.advance(1)); // de la caché

    var p: Path = .{};
    defer p.deinit(gpa);
    try f.outline(gpa, 1, &p, .{ 1, 0, 0, 1, 0, 0 });
    try testing.expectEqual(@as(usize, 5), p.verbs.items.len); // move, 3 line, close
    try testing.expectEqual([2]f64{ 100, 100 }, pathPts(&p)[0]);
    try testing.expectEqual([2]f64{ 100, 300 }, pathPts(&p)[3]);

    // la matriz m se aplica después de pasar a 1000/em
    p.reset();
    try f.outline(gpa, 1, &p, .{ 0.01, 0, 0, 0.01, 5, 7 });
    try testing.expectApproxEqAbs(@as(f64, 6), pathPts(&p)[0][0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 8), pathPts(&p)[0][1], 1e-9);

    // seac: cuadrado de A y triángulo del acento desplazado (120, 400)
    p.reset();
    try f.outline(gpa, 3, &p, .{ 1, 0, 0, 1, 0, 0 });
    try testing.expectEqual(@as(usize, 4 + 3), p.pts.items.len);
    try testing.expectEqual([2]f64{ 120, 400 }, pathPts(&p)[4]);
    try testing.expectEqual([2]f64{ 170, 450 }, pathPts(&p)[6]);

    // subrutinas y aritmética: (10,10) -> (10,60) -> (60,60) -> (74,60) -> (74,65)
    p.reset();
    try f.outline(gpa, 4, &p, .{ 1, 0, 0, 1, 0, 0 });
    const q = pathPts(&p);
    try testing.expectEqual(@as(usize, 5), q.len);
    try testing.expectEqual([2]f64{ 10, 60 }, q[1]);
    try testing.expectEqual([2]f64{ 60, 60 }, q[2]);
    try testing.expectEqual([2]f64{ 74, 60 }, q[3]);
    try testing.expectEqual([2]f64{ 74, 65 }, q[4]);

    // flex: termina en (60, 0); hflex suma 60 en x y vuelve a la y inicial
    p.reset();
    try f.outline(gpa, 5, &p, .{ 1, 0, 0, 1, 0, 0 });
    const r = pathPts(&p);
    try testing.expectEqual(@as(usize, 1 + 12), r.len);
    try testing.expectEqual([2]f64{ 60, 0 }, r[6]);
    try testing.expectEqual([2]f64{ 120, 0 }, r[12]);
    try testing.expectEqual([2]f64{ 90, 10 }, r[9]);

    // hintmask con vstem implícito: el byte de máscara no se interpreta como operador
    p.reset();
    try f.outline(gpa, 6, &p, .{ 1, 0, 0, 1, 0, 0 });
    const s = pathPts(&p);
    try testing.expectEqual(@as(usize, 4), s.len);
    try testing.expectEqual([2]f64{ 157, 150 }, s[3]);
}

test "la anchura repetida delante de cada moveto no desplaza los contornos" {
    const gpa = testing.allocator;
    const data = try buildTestFont(gpa);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);
    var p: Path = .{};
    defer p.deinit(gpa);
    var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
    // 14 10 10 rmoveto 5 hlineto 14 20 20 rmoveto 5 hlineto endchar
    try c.run(&.{ 153, 149, 149, 21, 144, 6, 153, 159, 159, 21, 144, 6, 14 }, 0);
    try testing.expectEqual([2]f64{ 10, 10 }, pathPts(&p)[0]);
    try testing.expectEqual([2]f64{ 35, 30 }, pathPts(&p)[2]);
}

test "datos corruptos no revientan" {
    const gpa = testing.allocator;
    const data = try buildTestFont(gpa);
    defer gpa.free(data);
    const buf = try gpa.dupe(u8, data);
    defer gpa.free(buf);
    var prng = std.Random.DefaultPrng.init(1234);
    const rnd = prng.random();
    var p: Path = .{};
    defer p.deinit(gpa);
    var iter: usize = 0;
    while (iter < 3000) : (iter += 1) {
        @memcpy(buf, data);
        const nmut = 1 + rnd.uintLessThan(usize, 8);
        for (0..nmut) |_| buf[rnd.uintLessThan(usize, buf.len)] = rnd.int(u8);
        const len = if (iter % 5 == 0) rnd.uintLessThan(usize, buf.len) else buf.len;
        var f = Font.parse(gpa, buf[0..len]) catch continue;
        defer f.deinit(gpa);
        var g: u32 = 0;
        while (g < f.numGlyphs() + 2) : (g += 1) {
            p.reset();
            try f.outline(gpa, g, &p, .{ 1, 0, 0, 1, 0, 0 });
            _ = f.advance(g);
        }
        _ = f.glyphByName("A");
        _ = f.encodingGid(65);
        _ = f.cidToGid(3);
    }
    // charstrings aleatorios puros contra el intérprete
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);
    var junk: [64]u8 = undefined;
    iter = 0;
    while (iter < 20000) : (iter += 1) {
        rnd.bytes(&junk);
        var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
        p.reset();
        try c.run(&junk, 0);
        var c1 = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
        try c1.runT1(&junk, 0);
    }
}

test "subrutinas recursivas acotadas" {
    const gpa = testing.allocator;
    const data = try buildTestFont(gpa);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);
    // una subrutina que se llama a sí misma vía la pila: termina por profundidad
    const self_call = [_]u8{ 139 - 107, 10, 139 - 107, 10 };
    const idx_data = [_]u8{ 0, 1, 1, 1, 5 } ++ self_call;
    var fd = f.fds[0];
    fd.subrs = readIndex(&idx_data, 0);
    fd.bias = 107;
    var p: Path = .{};
    defer p.deinit(gpa);
    var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &fd };
    try c.run(&self_call, 0);
    try testing.expect(c.done);
}

test "findCffTable" {
    var d = [_]u8{0} ** 40;
    @memcpy(d[0..4], "OTTO");
    d[5] = 1;
    @memcpy(d[12..16], "CFF ");
    d[12 + 11] = 28;
    d[12 + 15] = 4;
    @memcpy(d[28..32], &[_]u8{ 1, 0, 4, 4 });
    const t = findCffTable(&d).?;
    try testing.expectEqual(@as(usize, 4), t.len);
    try testing.expectEqual(@as(u8, 1), t[0]);
    try testing.expect(findCffTable("OTTO") == null);
}

test "charstrings con NaN, Inf y ±1e30 no hacen panic en ReleaseSafe" {
    const gpa = testing.allocator;
    const data = try buildTestFont(gpa);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);

    // toOff y stdCodeGid con valores extremos / no finitos
    const bad_vals = [_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
        1e30,
        -1e30,
        -1.0,
    };
    for (bad_vals) |v| {
        try testing.expectEqual(@as(usize, 0), toOff(v));
        try testing.expectEqual(@as(u32, 0), f.stdCodeGid(v));
    }
    try testing.expectEqual(@as(u32, 0), f.stdCodeGid(256.0));

    // Secuencias Type 2 que producen +1e36, -1e36, +Inf, -Inf y NaN en la pila:
    // 28 0x7f 0xff = 32767; 12 27 = dup; 12 24 = mul; 12 14 = neg; 12 11 = sub
    const mk_big = [_]u8{ 28, 0x7f, 0xff, 12, 27, 12, 24, 12, 27, 12, 24, 12, 27, 12, 24 }; // ~1.15e36
    const mk_neg_big = mk_big ++ [_]u8{ 12, 14 }; // ~-1.15e36
    const mk_inf = mk_big ++ [_]u8{ 12, 27, 12, 24, 12, 27, 12, 24, 12, 27, 12, 24, 12, 27, 12, 24 }; // +Inf
    const mk_ninf = mk_inf ++ [_]u8{ 12, 14 }; // -Inf
    const mk_nan = mk_inf ++ [_]u8{ 12, 27, 12, 11 }; // Inf - Inf = NaN
    const producers = [_][]const u8{ &mk_big, &mk_neg_big, &mk_inf, &mk_ninf, &mk_nan };

    var p: Path = .{};
    defer p.deinit(gpa);
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(gpa);

    for (producers) |prod| {
        // 1) callsubr (10) y callgsubr (29)
        for ([_]u8{ 10, 29 }) |op| {
            cs.clearRetainingCapacity();
            try cs.appendSlice(gpa, prod);
            try cs.appendSlice(gpa, &.{ op, 14 });
            p.reset();
            var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
            try c.run(cs.items, 0);
        }
        // 2) roll (12 30) con j = bad y con n = bad
        cs.clearRetainingCapacity();
        try cs.appendSlice(gpa, &.{ 140, 141, 142, 142 }); // tres valores + n=3
        try cs.appendSlice(gpa, prod); // j = bad
        try cs.appendSlice(gpa, &.{ 12, 30, 14 });
        p.reset();
        {
            var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
            try c.run(cs.items, 0);
        }
        cs.clearRetainingCapacity();
        try cs.appendSlice(gpa, &.{ 140, 141, 142 });
        try cs.appendSlice(gpa, prod); // n = bad
        try cs.appendSlice(gpa, &.{ 140, 12, 30, 14 }); // j = 1
        p.reset();
        {
            var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
            try c.run(cs.items, 0);
        }
        // 3) put (12 20), get (12 21), index (12 29)
        for ([_][2]u8{ .{ 12, 20 }, .{ 12, 21 }, .{ 12, 29 } }) |esc| {
            cs.clearRetainingCapacity();
            try cs.appendSlice(gpa, &.{ 140, 141 });
            try cs.appendSlice(gpa, prod);
            try cs.appendSlice(gpa, &.{ esc[0], esc[1], 14 });
            p.reset();
            var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
            try c.run(cs.items, 0);
        }
        // 4) seac vía endchar de 4 operandos con bchar/achar = bad
        cs.clearRetainingCapacity();
        try cs.appendSlice(gpa, &.{ 139, 139 });
        try cs.appendSlice(gpa, prod);
        try cs.appendSlice(gpa, prod);
        try cs.append(gpa, 14);
        p.reset();
        {
            var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
            try c.run(cs.items, 0);
            if (c.seac) |sa| {
                _ = f.stdCodeGid(sa[3]);
                _ = f.stdCodeGid(sa[4]);
            }
        }
    }

    // 5) Type 1 callothersubr (12 16) con n = NaN / Inf / 1e30
    for (bad_vals) |v| {
        p.reset();
        var c = Ctx{ .f = &f, .gpa = gpa, .p = &p, .m = .{ 1, 0, 0, 1, 0, 0 }, .fd = &f.fds[0] };
        c.push(1);
        c.push(2);
        c.push(v); // nv
        c.push(3); // othersubr#
        try c.escapeT1(16);
    }
}
