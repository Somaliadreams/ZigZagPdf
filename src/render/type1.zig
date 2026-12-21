//! Fuentes Type 1 incrustadas (/FontFile): parte en claro, parte cifrada con eexec y
//! charstrings Type 1. Escrito a partir de la especificación de Adobe ("Adobe Type 1 Font
//! Format"). Admite PFA (binario o hexadecimal tras eexec) y PFB (segmentos 0x80).
//!
//! Los glifos se numeran por su orden en /CharStrings, con .notdef siempre en el 0 (si la
//! fuente no lo trae se añade uno vacío). Los contornos salen en espacio de glifo PDF
//! (1000 unidades por em: FontMatrix por 1000) igual que ttf.Font.outline.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = @import("geom.zig").Path;
const encodings = @import("encodings.zig");

// Límites de seguridad para datos corruptos.
const max_stack = 48; // la especificación pide 24
const max_ps = 32; // pila de PostScript para las OtherSubrs
const max_depth = 16; // anidamiento de callsubr (la especificación pide 10)
const max_ops = 200_000; // operaciones por glifo
const max_subrs = 1 << 16;

const eexec_r: u16 = 55665;
const charstring_r: u16 = 4330;

pub const Error = error{ InvalidFont, OutOfMemory };

const Glyph = struct {
    name: []const u8,
    cs: []const u8, // ya descifrado y sin los lenIV bytes iniciales
};

pub const Font = struct {
    /// Memoria propia (texto descifrado, PFB recompuesto, hexadecimal decodificado).
    bufs: std.ArrayList([]u8) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    subrs: [][]const u8 = &.{},
    names: std.StringHashMapUnmanaged(u32) = .empty,
    enc: [256]u32 = @splat(0),
    /// FontMatrix multiplicada por 1000 (de unidades de charstring a espacio de glifo PDF).
    fm: [6]f64 = .{ 1, 0, 0, 1, 0, 0 },
    len_iv: i32 = 4,
    /// true si la fuente declara /Encoding StandardEncoding (o no declara ninguna).
    std_encoding: bool = true,
    /// Multiple Master: pesos de /WeightVector (0 maestros = fuente normal).
    weights: [16]f64 = @splat(0),
    nmasters: usize = 0,

    pub fn parse(gpa: Allocator, data: []const u8) Error!Font {
        var f = Font{};
        errdefer f.deinit(gpa);

        // 1. Separar la parte en claro y la cifrada.
        var clear: []const u8 = data;
        var priv: []u8 = undefined;
        if (data.len >= 6 and data[0] == 0x80) {
            // PFB: segmentos 0x80 tipo longitud(LE32). Tipo 1 = texto, 2 = binario, 3 = fin.
            var txt: std.ArrayList(u8) = .empty;
            defer txt.deinit(gpa);
            var bin: std.ArrayList(u8) = .empty;
            defer bin.deinit(gpa);
            var pos: usize = 0;
            while (pos + 2 <= data.len and data[pos] == 0x80) {
                const ty = data[pos + 1];
                if (ty == 3 or pos + 6 > data.len) break;
                const n = std.mem.readInt(u32, data[pos + 2 ..][0..4], .little);
                pos += 6;
                const end = @min(data.len, pos +| n);
                if (ty == 1) {
                    // El texto que sigue a eexec (el remate de ceros) no interesa.
                    if (bin.items.len == 0) try txt.appendSlice(gpa, data[pos..end]);
                } else if (ty == 2) {
                    try bin.appendSlice(gpa, data[pos..end]);
                } else break;
                pos = end;
            }
            if (bin.items.len < 4) {
                // PFB sin segmento binario: quizá todo va en texto (PFA envuelto).
                const t = try gpa.dupe(u8, txt.items);
                try f.own(gpa, t);
                clear = t;
                priv = try decryptAfterEexec(&f, gpa, t, &clear);
            } else {
                const t = try gpa.dupe(u8, txt.items);
                try f.own(gpa, t);
                clear = t;
                priv = try gpa.alloc(u8, bin.items.len);
                try f.own(gpa, priv);
                decrypt(bin.items, priv, eexec_r);
                priv = priv[4..];
            }
        } else {
            priv = try decryptAfterEexec(&f, gpa, data, &clear);
        }

        // 2. Parte en claro: FontMatrix y Encoding.
        var enc_names: [256]?[]const u8 = @splat(null);
        var have_matrix = parseClear(&f, clear, &enc_names);

        // 3. Parte privada: lenIV, Subrs y CharStrings.
        try f.parsePrivate(gpa, priv);
        if (!have_matrix) {
            // Algunas fuentes la ponen tras eexec; se busca solo en el texto previo a /CharStrings.
            const lim = std.mem.indexOf(u8, priv, "/CharStrings") orelse @min(priv.len, 4096);
            var dummy: [256]?[]const u8 = @splat(null);
            const save = f.std_encoding;
            have_matrix = parseClear(&f, priv[0..lim], &dummy);
            f.std_encoding = save;
        }
        if (f.glyphs.items.len == 0) return error.InvalidFont;

        // 4. .notdef en el 0.
        var nd: ?usize = null;
        for (f.glyphs.items, 0..) |g, i| {
            if (std.mem.eql(u8, g.name, ".notdef")) {
                nd = i;
                break;
            }
        }
        if (nd) |k| {
            if (k != 0) std.mem.swap(Glyph, &f.glyphs.items[0], &f.glyphs.items[k]);
        } else {
            try f.glyphs.insert(gpa, 0, .{ .name = ".notdef", .cs = &.{} });
        }
        try f.names.ensureTotalCapacity(gpa, @intCast(f.glyphs.items.len));
        for (f.glyphs.items, 0..) |g, i| {
            const gop = f.names.getOrPutAssumeCapacity(g.name);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
        }

        // 5. Codificación propia: código -> gid.
        for (0..256) |c| {
            const nm = if (f.std_encoding) encodings.standard[c] else enc_names[c];
            if (nm) |n| f.enc[c] = f.glyphByName(n);
        }
        return f;
    }

    pub fn deinit(f: *Font, gpa: Allocator) void {
        for (f.bufs.items) |b| gpa.free(b);
        f.bufs.deinit(gpa);
        f.glyphs.deinit(gpa);
        if (f.subrs.len > 0) gpa.free(f.subrs);
        f.names.deinit(gpa);
        f.* = undefined;
    }

    fn own(f: *Font, gpa: Allocator, b: []u8) Allocator.Error!void {
        f.bufs.append(gpa, b) catch |e| {
            gpa.free(b);
            return e;
        };
    }

    pub fn numGlyphs(f: *const Font) u32 {
        return @intCast(f.glyphs.items.len);
    }

    pub fn glyphName(f: *const Font, gid: u32) []const u8 {
        if (gid >= f.glyphs.items.len) return "";
        return f.glyphs.items[gid].name;
    }

    pub fn glyphByName(f: *const Font, name: []const u8) u32 {
        return f.names.get(name) orelse 0;
    }

    pub fn encodingGid(f: *const Font, code: u8) u32 {
        return f.enc[code];
    }

    /// FontMatrix tal como viene en la fuente.
    pub fn fontMatrix(f: *const Font) [6]f64 {
        var r = f.fm;
        for (&r) |*v| v.* /= 1000;
        return r;
    }

    /// Avance horizontal (hsbw/sbw) en espacio de glifo PDF.
    pub fn advance(f: *const Font, gid: u32) f64 {
        if (gid >= f.glyphs.items.len) return 0;
        var it = Interp{ .f = f, .gpa = undefined, .path = null, .t = .{ 1, 0, 0, 1, 0, 0 }, .width_only = true };
        _ = it.exec(f.glyphs.items[gid].cs, 0) catch {};
        return it.wx * f.fm[0] + it.wy * f.fm[2];
    }

    /// Añade el glifo `gid` a `p` en espacio de glifo PDF (FontMatrix x 1000) transformado por `m`.
    pub fn outline(f: *const Font, gpa: Allocator, gid: u32, p: *Path, m: [6]f64) Allocator.Error!void {
        if (gid >= f.glyphs.items.len) return;
        const t = mulM(f.fm, m);
        var it = Interp{ .f = f, .gpa = gpa, .path = p, .t = t };
        try it.runGlyph(gid);
        const s = it.seac orelse return;
        // seac: carácter base y acento, ambos de StandardEncoding.
        const bgid = f.stdGid(s[3]);
        const agid = f.stdGid(s[4]);
        if (bgid != 0) {
            var ib = Interp{ .f = f, .gpa = gpa, .path = p, .t = t, .no_seac = true };
            try ib.runGlyph(bgid);
        }
        if (agid != 0) {
            // El acento se desplaza para que su punto de sidebearing (asb) caiga en adx
            // medido desde el sidebearing del compuesto.
            var ia = Interp{ .f = f, .gpa = gpa, .path = p, .t = t, .no_seac = true };
            ia.ox = s[1] - s[0] + it.sbx;
            ia.oy = s[2];
            try ia.runGlyph(agid);
        }
    }

    fn stdGid(f: *const Font, code: f64) u32 {
        if (!(code >= 0 and code < 256)) return 0;
        const c: usize = @intFromFloat(code);
        const n = encodings.standard[c] orelse return 0;
        return f.glyphByName(n);
    }

    // ---------------------------------------------------------------- parte privada

    fn parsePrivate(f: *Font, gpa: Allocator, buf: []u8) Error!void {
        var lx = Lexer{ .buf = buf };
        var have_subrs = false;
        var have_cs = false;
        while (lx.next()) |tok| {
            if (eq(tok, "/lenIV")) {
                if (lx.next()) |t| {
                    if (tokInt(t)) |v| f.len_iv = @intCast(std.math.clamp(v, -1, 64));
                }
            } else if (eq(tok, "/Subrs") and !have_subrs) {
                have_subrs = true;
                try f.parseSubrs(gpa, &lx);
            } else if (eq(tok, "/CharStrings") and !have_cs) {
                have_cs = true;
                try f.parseCharStrings(gpa, &lx);
                if (have_subrs) break;
            } else if (eq(tok, "closefile")) break;
        }
    }

    /// Lee el cuerpo de un charstring tras su longitud: `RD <n bytes>` o `<hex>`.
    /// Devuelve el charstring descifrado (in situ en `buf`) o null si está roto.
    fn readCharString(f: *Font, lx: *Lexer, first: []const u8) ?[]const u8 {
        var raw: []u8 = undefined;
        if (first.len >= 2 and first[0] == '<' and first[1] != '<') {
            // variante hexadecimal: se decodifica sobre el propio texto
            const s0 = lx.offsetOf(first);
            const n = hexDecode(lx.buf[s0 + 1 .. s0 + first.len], lx.buf[s0..]);
            raw = lx.buf[s0 .. s0 + n];
        } else {
            const len = tokInt(first) orelse return null;
            if (len < 0) return null;
            const rd = lx.next() orelse return null;
            _ = rd; // RD, -| o lo que la fuente haya definido
            // un único byte de separación tras el nombre del procedimiento
            const start = lx.pos + 1;
            const ulen: usize = @intCast(len);
            if (start > lx.buf.len or ulen > lx.buf.len - start) return null;
            raw = lx.buf[start .. start + ulen];
            lx.pos = start + ulen;
        }
        if (f.len_iv < 0) return raw;
        decryptInPlace(raw, charstring_r);
        const skip: usize = @intCast(f.len_iv);
        if (skip >= raw.len) return &.{};
        return raw[skip..];
    }

    fn parseSubrs(f: *Font, gpa: Allocator, lx: *Lexer) Error!void {
        const ct = lx.next() orelse return;
        const n0 = tokInt(ct) orelse return;
        const n: usize = @intCast(std.math.clamp(n0, 0, max_subrs));
        if (f.subrs.len > 0) gpa.free(f.subrs);
        f.subrs = &.{};
        const subrs = try gpa.alloc([]const u8, n);
        @memset(subrs, &.{});
        f.subrs = subrs;
        // "array" y lo que haya hasta el primer dup
        var guard: u32 = 0;
        while (guard < 8) : (guard += 1) {
            const save = lx.pos;
            const t = lx.next() orelse return;
            if (eq(t, "dup")) {
                lx.pos = save;
                break;
            }
            if (t[0] == '/') {
                lx.pos = save;
                return;
            }
        }
        while (true) {
            const save = lx.pos;
            const t = lx.next() orelse return;
            if (!eq(t, "dup")) {
                if (isTerminator(t)) continue;
                lx.pos = save;
                return;
            }
            const it = lx.next() orelse return;
            const idx = tokInt(it) orelse {
                lx.pos = save;
                return;
            };
            const lt = lx.next() orelse return;
            const cs = f.readCharString(lx, lt) orelse return;
            if (idx >= 0 and idx < n) subrs[@intCast(idx)] = cs;
        }
    }

    fn parseCharStrings(f: *Font, gpa: Allocator, lx: *Lexer) Error!void {
        // "<n> dict dup begin"
        var guard: u32 = 0;
        while (guard < 8) : (guard += 1) {
            const save = lx.pos;
            const t = lx.next() orelse return;
            if (eq(t, "begin")) break;
            if (t[0] == '/') {
                lx.pos = save;
                break;
            }
        }
        while (true) {
            const save = lx.pos;
            const t = lx.next() orelse return;
            if (t[0] == '/' and t.len >= 1) {
                const name = t[1..];
                const lt = lx.next() orelse return;
                const cs = f.readCharString(lx, lt) orelse return;
                try f.glyphs.append(gpa, .{ .name = name, .cs = cs });
            } else if (isTerminator(t)) {
                continue;
            } else {
                // "end" u otra cosa: fin del diccionario
                lx.pos = save;
                return;
            }
        }
    }
};

fn isTerminator(t: []const u8) bool {
    const list = [_][]const u8{ "NP", "|", "noaccess", "put", "readonly", "def", "ND", "|-", "executeonly" };
    for (list) |s| if (eq(t, s)) return true;
    return false;
}

/// Lee FontMatrix y Encoding de un texto PostScript. Devuelve si encontró FontMatrix.
fn parseClear(f: *Font, text: []const u8, enc_names: *[256]?[]const u8) bool {
    var lx = Lexer{ .buf = @constCast(text) };
    var have_matrix = false;
    var have_enc = false;
    while (lx.next()) |tok| {
        if (eq(tok, "/FontMatrix") and !have_matrix) {
            const open = lx.next() orelse break;
            if (!eq(open, "[") and !eq(open, "{")) continue;
            var v: [6]f64 = undefined;
            var ok = true;
            for (&v) |*x| {
                const t = lx.next() orelse {
                    ok = false;
                    break;
                };
                x.* = tokNum(t) orelse {
                    ok = false;
                    break;
                };
            }
            if (!ok) continue;
            const det = v[0] * v[3] - v[1] * v[2];
            if (det == 0 or !std.math.isFinite(det)) continue;
            for (&v) |*x| x.* *= 1000;
            f.fm = v;
            have_matrix = true;
        } else if (eq(tok, "/WeightVector") and f.nmasters == 0) {
            const open = lx.next() orelse break;
            if (!eq(open, "[") and !eq(open, "{")) continue;
            var k: usize = 0;
            while (lx.next()) |t| {
                const v = tokNum(t) orelse break;
                if (k < f.weights.len) f.weights[k] = v;
                k += 1;
            }
            if (k >= 2 and k <= f.weights.len) f.nmasters = k else f.weights = @splat(0);
        } else if (eq(tok, "/Encoding") and !have_enc) {
            have_enc = true;
            const t = lx.next() orelse break;
            if (eq(t, "StandardEncoding")) {
                f.std_encoding = true;
                continue;
            }
            if (tokInt(t) == null) continue; // otra cosa: se queda la estándar
            f.std_encoding = false;
            // "dup <código> /<nombre> put" hasta "def"
            var p2: []const u8 = "";
            var p1: []const u8 = "";
            var guard: u32 = 0;
            while (lx.next()) |e| {
                guard += 1;
                if (guard > 100_000) break;
                if (eq(e, "def")) break;
                if (eq(e, "put") and p1.len > 1 and p1[0] == '/') {
                    if (tokInt(p2)) |c| {
                        if (c >= 0 and c < 256) enc_names[@intCast(c)] = p1[1..];
                    }
                }
                p2 = p1;
                p1 = e;
            }
        } else if (eq(tok, "eexec")) break;
    }
    return have_matrix;
}

/// Localiza "eexec" en un PFA y descifra lo que sigue (binario o hexadecimal).
/// Deja en `clear` el texto previo. El resultado ya no lleva los 4 bytes aleatorios.
fn decryptAfterEexec(f: *Font, gpa: Allocator, data: []const u8, clear: *[]const u8) Error![]u8 {
    const k = std.mem.indexOf(u8, data, "currentfile eexec") orelse
        (std.mem.indexOf(u8, data, "eexec") orelse return error.InvalidFont);
    const e = std.mem.indexOfPos(u8, data, k, "eexec").? + 5;
    clear.* = data[0..e];
    if (e >= data.len) return error.InvalidFont;

    // Candidatos: hexadecimal, o binario saltando 0..4 blancos. Gana el que descifra a texto.
    var best_start: usize = e;
    var best_score: i32 = -1;
    var ws: usize = 0;
    while (ws <= 4 and e + ws < data.len) : (ws += 1) {
        if (ws > 0 and !isWs(data[e + ws - 1])) break;
        const sc = plainScore(data[e + ws ..], false);
        if (sc > best_score) {
            best_score = sc;
            best_start = e + ws;
        }
    }
    var h = e;
    while (h < data.len and isWs(data[h])) h += 1;
    var hex = false;
    if (h + 4 <= data.len and hexVal(data[h]) != null and hexVal(data[h + 1]) != null and
        hexVal(data[h + 2]) != null and hexVal(data[h + 3]) != null)
    {
        const sc = plainScore(data[h..], true);
        if (sc >= best_score) {
            hex = true;
            best_start = h;
        }
    }

    var out: []u8 = undefined;
    if (hex) {
        out = try gpa.alloc(u8, (data.len - best_start) / 2 + 1);
        try f.own(gpa, out);
        const n = hexDecode(data[best_start..], out);
        decryptInPlace(out[0..n], eexec_r);
        if (n < 4) return error.InvalidFont;
        return out[4..n];
    }
    const src = data[best_start..];
    if (src.len < 4) return error.InvalidFont;
    out = try gpa.alloc(u8, src.len);
    try f.own(gpa, out);
    decrypt(src, out, eexec_r);
    return out[4..];
}

/// Cuántos de los primeros bytes descifrados parecen texto PostScript.
fn plainScore(src: []const u8, hex: bool) i32 {
    var tmp: [68]u8 = undefined;
    var n: usize = 0;
    if (hex) {
        n = hexDecode(src[0..@min(src.len, 400)], &tmp);
    } else {
        n = @min(src.len, tmp.len);
        @memcpy(tmp[0..n], src[0..n]);
    }
    decryptInPlace(tmp[0..n], eexec_r);
    if (n <= 4) return 0;
    var s: i32 = 0;
    for (tmp[4..n]) |c| {
        if ((c >= 0x20 and c < 0x7f) or c == '\r' or c == '\n' or c == '\t') s += 1;
    }
    return s;
}

fn decrypt(src: []const u8, dst: []u8, r0: u16) void {
    var r = r0;
    for (src, 0..) |c, i| {
        dst[i] = c ^ @as(u8, @truncate(r >> 8));
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

fn decryptInPlace(b: []u8, r0: u16) void {
    var r = r0;
    for (b) |*p| {
        const c = p.*;
        p.* = c ^ @as(u8, @truncate(r >> 8));
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Decodifica hexadecimal ignorando blancos; para en el primer carácter extraño.
/// `dst` puede solaparse con `src` si empieza en la misma posición o antes.
fn hexDecode(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    var hi: ?u8 = null;
    for (src) |c| {
        const v = hexVal(c) orelse {
            if (isWs(c)) continue;
            break;
        };
        if (hi) |h| {
            if (n >= dst.len) break;
            dst[n] = h * 16 + v;
            n += 1;
            hi = null;
        } else hi = v;
    }
    return n;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0c or c == 0;
}

fn isDelim(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn tokNum(t: []const u8) ?f64 {
    if (t.len == 0) return null;
    if (std.fmt.parseInt(i64, t, 10)) |v| return @floatFromInt(v) else |_| {}
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(v)) return null;
    return v;
}

fn tokInt(t: []const u8) ?i64 {
    if (t.len == 0 or t.len > 18) return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

/// Troceador PostScript mínimo. Los tokens son porciones de `buf`; `pos` queda justo tras el
/// token (sobre el blanco que lo separa), que es lo que necesita RD.
const Lexer = struct {
    buf: []u8,
    pos: usize = 0,

    fn offsetOf(lx: *const Lexer, t: []const u8) usize {
        return @intFromPtr(t.ptr) - @intFromPtr(lx.buf.ptr);
    }

    fn next(lx: *Lexer) ?[]const u8 {
        const b = lx.buf;
        while (lx.pos < b.len) {
            const c = b[lx.pos];
            if (isWs(c)) {
                lx.pos += 1;
            } else if (c == '%') {
                while (lx.pos < b.len and b[lx.pos] != '\n' and b[lx.pos] != '\r') lx.pos += 1;
            } else break;
        }
        if (lx.pos >= b.len) return null;
        const s = lx.pos;
        const c = b[s];
        switch (c) {
            '[', ']', '{', '}' => {
                lx.pos += 1;
            },
            '(' => {
                var depth: u32 = 0;
                while (lx.pos < b.len) {
                    const d = b[lx.pos];
                    lx.pos += 1;
                    if (d == '\\') {
                        lx.pos += 1;
                    } else if (d == '(') {
                        depth += 1;
                    } else if (d == ')') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                lx.pos = @min(lx.pos, b.len);
            },
            '<' => {
                if (s + 1 < b.len and b[s + 1] == '<') {
                    lx.pos += 2;
                } else {
                    while (lx.pos < b.len and b[lx.pos] != '>') lx.pos += 1;
                    if (lx.pos < b.len) lx.pos += 1;
                }
            },
            '>' => {
                lx.pos += if (s + 1 < b.len and b[s + 1] == '>') 2 else 1;
            },
            ')' => lx.pos += 1,
            else => {
                lx.pos += 1; // incluye la '/' inicial de los nombres
                while (lx.pos < b.len and !isWs(b[lx.pos]) and !isDelim(b[lx.pos])) lx.pos += 1;
            },
        }
        return b[s..lx.pos];
    }
};

pub fn mulM(a: [6]f64, b: [6]f64) [6]f64 {
    return .{
        a[0] * b[0] + a[1] * b[2],
        a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2],
        a[2] * b[1] + a[3] * b[3],
        a[4] * b[0] + a[5] * b[2] + b[4],
        a[4] * b[1] + a[5] * b[3] + b[5],
    };
}

// ---------------------------------------------------------------- intérprete

const Flow = enum { ret, end };

const Interp = struct {
    f: *const Font,
    gpa: Allocator,
    path: ?*Path,
    t: [6]f64,
    st: [max_stack]f64 = undefined,
    sp: usize = 0,
    ps: [max_ps]f64 = undefined,
    psp: usize = 0,
    // punto actual en unidades de charstring
    x: f64 = 0,
    y: f64 = 0,
    // desplazamiento extra (acento de seac)
    ox: f64 = 0,
    oy: f64 = 0,
    open: bool = false,
    flex: bool = false,
    fpts: [7][2]f64 = undefined,
    nflex: usize = 0,
    sbx: f64 = 0,
    wx: f64 = 0,
    wy: f64 = 0,
    width_only: bool = false,
    no_seac: bool = false,
    seac: ?[5]f64 = null,
    budget: u32 = max_ops,

    fn runGlyph(it: *Interp, gid: u32) Allocator.Error!void {
        if (gid >= it.f.glyphs.items.len) return;
        _ = try it.exec(it.f.glyphs.items[gid].cs, 0);
        try it.closeContour();
    }

    fn pt(it: *const Interp, x: f64, y: f64) [2]f64 {
        const X = x + it.ox;
        const Y = y + it.oy;
        const t = it.t;
        return .{ t[0] * X + t[2] * Y + t[4], t[1] * X + t[3] * Y + t[5] };
    }

    fn ensureOpen(it: *Interp) Allocator.Error!void {
        if (it.open) return;
        it.open = true;
        const p = it.path orelse return;
        const q = it.pt(it.x, it.y);
        try p.moveTo(it.gpa, q[0], q[1]);
    }

    fn closeContour(it: *Interp) Allocator.Error!void {
        if (!it.open) return;
        it.open = false;
        const p = it.path orelse return;
        try p.close(it.gpa);
    }

    fn lineRel(it: *Interp, dx: f64, dy: f64) Allocator.Error!void {
        try it.ensureOpen();
        it.x += dx;
        it.y += dy;
        const p = it.path orelse return;
        const q = it.pt(it.x, it.y);
        try p.lineTo(it.gpa, q[0], q[1]);
    }

    fn curveRel(it: *Interp, dx1: f64, dy1: f64, dx2: f64, dy2: f64, dx3: f64, dy3: f64) Allocator.Error!void {
        try it.ensureOpen();
        const x1 = it.x + dx1;
        const y1 = it.y + dy1;
        const x2 = x1 + dx2;
        const y2 = y1 + dy2;
        it.x = x2 + dx3;
        it.y = y2 + dy3;
        try it.curveAbs(x1, y1, x2, y2, it.x, it.y);
    }

    fn curveAbs(it: *Interp, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) Allocator.Error!void {
        const p = it.path orelse return;
        const a = it.pt(x1, y1);
        const b = it.pt(x2, y2);
        const c = it.pt(x3, y3);
        try p.curveTo(it.gpa, a[0], a[1], b[0], b[1], c[0], c[1]);
    }

    fn moveRel(it: *Interp, dx: f64, dy: f64) Allocator.Error!void {
        it.x += dx;
        it.y += dy;
        // Dentro de un flex los movimientos solo marcan puntos; no abren subtrayecto.
        if (it.flex) return;
        try it.closeContour();
    }

    fn push(it: *Interp, v: f64) bool {
        if (it.sp >= max_stack) return false;
        it.st[it.sp] = v;
        it.sp += 1;
        return true;
    }

    fn exec(it: *Interp, cs: []const u8, depth: u32) Allocator.Error!Flow {
        if (depth > max_depth) return .end;
        var i: usize = 0;
        while (i < cs.len) {
            if (it.budget == 0) return .end;
            it.budget -= 1;
            const v = cs[i];
            i += 1;
            if (v >= 32) {
                var num: f64 = undefined;
                if (v <= 246) {
                    num = @floatFromInt(@as(i32, v) - 139);
                } else if (v <= 254) {
                    if (i >= cs.len) return .end;
                    const w: i32 = cs[i];
                    i += 1;
                    num = if (v <= 250)
                        @floatFromInt((@as(i32, v) - 247) * 256 + w + 108)
                    else
                        @floatFromInt(-(@as(i32, v) - 251) * 256 - w - 108);
                } else {
                    if (i + 4 > cs.len) return .end;
                    num = @floatFromInt(std.mem.readInt(i32, cs[i..][0..4], .big));
                    i += 4;
                }
                if (!it.push(num)) return .end;
                continue;
            }
            var op: u16 = v;
            if (v == 12) {
                if (i >= cs.len) return .end;
                op = 100 + @as(u16, cs[i]);
                i += 1;
            }
            const need: usize = switch (op) {
                4, 6, 7, 10, 22 => 1,
                5, 13, 21, 112, 116, 133 => 2,
                30, 31, 107 => 4,
                106 => 5,
                8 => 6,
                else => 0,
            };
            if (it.sp < need) return .end;
            const a = it.st[it.sp - need .. it.sp];
            switch (op) {
                // pistas: se ignoran
                1, 3, 100, 101, 102 => it.sp = 0,
                4 => {
                    try it.moveRel(0, a[0]);
                    it.sp = 0;
                },
                22 => {
                    try it.moveRel(a[0], 0);
                    it.sp = 0;
                },
                21 => {
                    try it.moveRel(a[0], a[1]);
                    it.sp = 0;
                },
                5 => {
                    try it.lineRel(a[0], a[1]);
                    it.sp = 0;
                },
                6 => {
                    try it.lineRel(a[0], 0);
                    it.sp = 0;
                },
                7 => {
                    try it.lineRel(0, a[0]);
                    it.sp = 0;
                },
                8 => {
                    try it.curveRel(a[0], a[1], a[2], a[3], a[4], a[5]);
                    it.sp = 0;
                },
                30 => {
                    try it.curveRel(0, a[0], a[1], a[2], a[3], 0);
                    it.sp = 0;
                },
                31 => {
                    try it.curveRel(a[0], 0, a[1], a[2], 0, a[3]);
                    it.sp = 0;
                },
                9 => {
                    // closepath no mueve el punto actual
                    try it.closeContour();
                    it.sp = 0;
                },
                10 => {
                    const idx = a[0];
                    it.sp -= 1;
                    if (idx >= 0 and idx < @as(f64, @floatFromInt(it.f.subrs.len))) {
                        const sub = it.f.subrs[@intFromFloat(idx)];
                        if (try it.exec(sub, depth + 1) == .end) return .end;
                    }
                },
                11 => return .ret,
                13 => {
                    it.sbx = a[0];
                    it.x = a[0];
                    it.y = 0;
                    it.wx = a[1];
                    it.wy = 0;
                    it.sp = 0;
                    if (it.width_only) return .end;
                },
                107 => {
                    it.sbx = a[0];
                    it.x = a[0];
                    it.y = a[1];
                    it.wx = a[2];
                    it.wy = a[3];
                    it.sp = 0;
                    if (it.width_only) return .end;
                },
                14 => {
                    try it.closeContour();
                    it.sp = 0;
                    return .end;
                },
                106 => {
                    if (!it.no_seac) it.seac = a[0..5].*;
                    it.sp = 0;
                    return .end;
                },
                112 => {
                    const r = if (a[1] != 0) a[0] / a[1] else 0;
                    it.sp -= 2;
                    _ = it.push(r);
                },
                116 => try it.otherSubr(),
                117 => {
                    var r: f64 = 0;
                    if (it.psp > 0) {
                        it.psp -= 1;
                        r = it.ps[it.psp];
                    }
                    if (!it.push(r)) return .end;
                },
                133 => {
                    it.x = a[0];
                    it.y = a[1];
                    it.sp = 0;
                },
                else => it.sp = 0,
            }
        }
        return .ret;
    }

    /// callothersubr: `arg1 .. argn n othersubr#`. Las estándar 0-3 se emulan; el resto se
    /// limita a dejar sus argumentos en la pila de PostScript para los `pop` que sigan.
    fn otherSubr(it: *Interp) Allocator.Error!void {
        const num = it.st[it.sp - 1];
        const nf = it.st[it.sp - 2];
        it.sp -= 2;
        var n: usize = 0;
        if (nf > 0) n = @intFromFloat(@min(nf, @as(f64, @floatFromInt(it.sp))));
        n = @min(n, max_ps);
        const args = it.st[it.sp - n .. it.sp];
        it.sp -= n;
        @memcpy(it.ps[0..n], args);
        it.psp = n;
        const which: i64 = if (num >= 0 and num < 1e6) @intFromFloat(num) else -1;
        switch (which) {
            0 => {
                // fin de flex: dos curvas con los puntos 1..6 (el 0 es el de referencia)
                if (it.flex and it.nflex == 7) {
                    try it.ensureOpen();
                    const q = it.fpts;
                    try it.curveAbs(q[1][0], q[1][1], q[2][0], q[2][1], q[3][0], q[3][1]);
                    try it.curveAbs(q[4][0], q[4][1], q[5][0], q[5][1], q[6][0], q[6][1]);
                    it.x = q[6][0];
                    it.y = q[6][1];
                } else if (it.flex) {
                    // flex incompleto: una recta hasta el último punto conocido
                    const ex = it.x;
                    const ey = it.y;
                    it.flex = false;
                    if (it.path) |p| {
                        try it.ensureOpen();
                        const q = it.pt(ex, ey);
                        try p.lineTo(it.gpa, q[0], q[1]);
                    }
                }
                it.flex = false;
                // los dos pop siguientes devuelven x y luego y (para setcurrentpoint)
                it.ps[0] = it.y;
                it.ps[1] = it.x;
                it.psp = 2;
            },
            1 => {
                // inicio de flex: el subtrayecto debe existir antes de los movimientos
                try it.ensureOpen();
                it.flex = true;
                it.nflex = 0;
                it.psp = 0;
            },
            2 => {
                if (it.flex and it.nflex < 7) {
                    it.fpts[it.nflex] = .{ it.x, it.y };
                    it.nflex += 1;
                }
                it.psp = 0;
            },
            14...18 => {
                // Multiple Master: mezcla con /WeightVector. Llegan r valores del maestro 0
                // y después, para cada valor, los k-1 incrementos de los demás maestros.
                const r: usize = switch (which) {
                    14 => 1,
                    15 => 2,
                    16 => 3,
                    17 => 4,
                    else => 6,
                };
                const k = it.f.nmasters;
                if (k < 2 or n != r * k) return; // sin pesos: se queda como estaba
                var res: [6]f64 = undefined;
                for (0..r) |vi| {
                    var v = it.ps[vi];
                    for (1..k) |mj| v += it.f.weights[mj] * it.ps[r + vi * (k - 1) + (mj - 1)];
                    res[vi] = v;
                }
                // el primer pop debe devolver el primer valor
                for (0..r) |vi| it.ps[vi] = res[r - 1 - vi];
                it.psp = r;
            },
            // 3 (sustitución de pistas): el número de subr vuelve con pop y luego callsubr.
            else => {},
        }
    }
};

// ---------------------------------------------------------------- pruebas

const testing = std.testing;

fn encryptInto(out: *std.ArrayList(u8), gpa: Allocator, plain: []const u8, r0: u16) !void {
    var r = r0;
    for (plain) |p| {
        const c = p ^ @as(u8, @truncate(r >> 8));
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
        try out.append(gpa, c);
    }
}

/// Codifica un charstring de prueba: números como i32 y operadores como bytes.
const Op = union(enum) { n: i32, o: u8, e: u8 };

fn csBytes(gpa: Allocator, ops: []const Op) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    for (ops) |x| switch (x) {
        .n => |v| {
            if (v >= -107 and v <= 107) {
                try o.append(gpa, @intCast(v + 139));
            } else {
                try o.append(gpa, 255);
                var b: [4]u8 = undefined;
                std.mem.writeInt(i32, &b, v, .big);
                try o.appendSlice(gpa, &b);
            }
        },
        .o => |c| try o.append(gpa, c),
        .e => |c| try o.appendSlice(gpa, &.{ 12, c }),
    };
    return o.toOwnedSlice(gpa);
}

/// Monta una fuente PFA de prueba (binaria o hexadecimal).
fn buildFont(gpa: Allocator, subrs: []const []const Op, glyphs: []const struct { []const u8, []const Op }, hex: bool, enc: []const u8, len_iv: i32) ![]u8 {
    var priv: std.ArrayList(u8) = .empty;
    defer priv.deinit(gpa);
    try priv.appendSlice(gpa, "dup /Private 8 dict dup begin\n/RD{string currentfile exch readstring pop}executeonly def\n/ND{noaccess def}executeonly def\n/NP{noaccess put}executeonly def\n");
    var buf: [64]u8 = undefined;
    try priv.appendSlice(gpa, try std.fmt.bufPrint(&buf, "/lenIV {d} def\n", .{len_iv}));
    try priv.appendSlice(gpa, try std.fmt.bufPrint(&buf, "/Subrs {d} array\n", .{subrs.len}));
    for (subrs, 0..) |s, i| {
        const raw = try csBytes(gpa, s);
        defer gpa.free(raw);
        var enc_cs: std.ArrayList(u8) = .empty;
        defer enc_cs.deinit(gpa);
        if (len_iv >= 0) {
            var plain: std.ArrayList(u8) = .empty;
            defer plain.deinit(gpa);
            try plain.appendNTimes(gpa, 0, @intCast(len_iv));
            try plain.appendSlice(gpa, raw);
            try encryptInto(&enc_cs, gpa, plain.items, charstring_r);
        } else try enc_cs.appendSlice(gpa, raw);
        try priv.appendSlice(gpa, try std.fmt.bufPrint(&buf, "dup {d} {d} RD ", .{ i, enc_cs.items.len }));
        try priv.appendSlice(gpa, enc_cs.items);
        try priv.appendSlice(gpa, " NP\n");
    }
    try priv.appendSlice(gpa, "ND\n2 index /CharStrings ");
    try priv.appendSlice(gpa, try std.fmt.bufPrint(&buf, "{d} dict dup begin\n", .{glyphs.len}));
    for (glyphs) |g| {
        const raw = try csBytes(gpa, g[1]);
        defer gpa.free(raw);
        var enc_cs: std.ArrayList(u8) = .empty;
        defer enc_cs.deinit(gpa);
        if (len_iv >= 0) {
            var plain: std.ArrayList(u8) = .empty;
            defer plain.deinit(gpa);
            try plain.appendNTimes(gpa, 7, @intCast(len_iv));
            try plain.appendSlice(gpa, raw);
            try encryptInto(&enc_cs, gpa, plain.items, charstring_r);
        } else try enc_cs.appendSlice(gpa, raw);
        try priv.appendSlice(gpa, try std.fmt.bufPrint(&buf, "/{s} {d} -| ", .{ g[0], enc_cs.items.len }));
        try priv.appendSlice(gpa, enc_cs.items);
        try priv.appendSlice(gpa, " |-\n");
    }
    try priv.appendSlice(gpa, "end\nend\nreadonly put\nnoaccess put\ndup/FontName get exch definefont pop\nmark currentfile closefile\n");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "%!PS-AdobeFont-1.0: Prueba 001\n11 dict begin\n/FontType 1 def\n/FontMatrix [0.002 0 0 0.002 0 0 ]readonly def\n/FontName /Prueba def\n");
    try out.appendSlice(gpa, enc);
    try out.appendSlice(gpa, "currentdict end\ncurrentfile eexec\n");
    var ee: std.ArrayList(u8) = .empty;
    defer ee.deinit(gpa);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(gpa);
    try plain.appendSlice(gpa, "\x0d\x0d\x0d\x0d");
    try plain.appendSlice(gpa, priv.items);
    try encryptInto(&ee, gpa, plain.items, eexec_r);
    if (hex) {
        for (ee.items, 0..) |c, i| {
            try out.appendSlice(gpa, &std.fmt.bytesToHex([1]u8{c}, .lower));
            if (i % 32 == 31) try out.append(gpa, '\n');
        }
    } else try out.appendSlice(gpa, ee.items);
    try out.appendSlice(gpa, "\n0000000000000000000000000000000000000000000000000000000000000000\ncleartomark\n");
    return out.toOwnedSlice(gpa);
}

const sq_glyph = [_]Op{
    .{ .n = 10 }, .{ .n = 500 }, .{ .o = 13 }, // hsbw
    .{ .n = 0 }, .{ .n = 0 }, .{ .o = 21 }, // rmoveto (al sb: 10,0)
    .{ .n = 100 }, .{ .o = 6 }, // hlineto
    .{ .n = 100 },  .{ .o = 7 }, // vlineto
    .{ .n = -100 }, .{ .o = 6 },
    .{ .o = 9 },    .{ .o = 14 },
};

fn testFont(gpa: Allocator, hex: bool, len_iv: i32) ![]u8 {
    const subr0 = [_]Op{ .{ .n = 3 }, .{ .n = 0 }, .{ .e = 16 }, .{ .e = 17 }, .{ .e = 17 }, .{ .e = 33 }, .{ .o = 11 } };
    const subr1 = [_]Op{ .{ .n = 0 }, .{ .n = 1 }, .{ .e = 16 }, .{ .o = 11 } };
    const subr2 = [_]Op{ .{ .n = 0 }, .{ .n = 2 }, .{ .e = 16 }, .{ .o = 11 } };
    const subr3 = [_]Op{.{ .o = 11 }};
    const subr4 = [_]Op{ .{ .n = 5 }, .{ .n = 50 }, .{ .o = 1 }, .{ .o = 11 } }; // hstem de sustitución
    const flex = [_]Op{
        .{ .n = 0 }, .{ .n = 600 }, .{ .o = 13 },
        .{ .n = 0 }, .{ .n = 0 },   .{ .o = 21 },
        .{ .n = 1 }, .{ .o = 10 }, // inicio flex
        .{ .n = 50 },  .{ .n = 0 },   .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 }, // referencia
        .{ .n = -40 }, .{ .n = 0 },   .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 20 },  .{ .n = 10 },  .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 20 },  .{ .n = 0 },   .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 20 },  .{ .n = 0 },   .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 20 },  .{ .n = -10 }, .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 20 },  .{ .n = 0 },   .{ .o = 21 }, .{ .n = 2 }, .{ .o = 10 },
        .{ .n = 50 }, .{ .n = 100 }, .{ .n = 0 }, .{ .n = 0 }, .{ .o = 10 }, // fin flex
        .{ .n = 4 }, .{ .n = 1 },   .{ .n = 3 }, .{ .e = 16 }, .{ .e = 17 }, .{ .o = 10 }, // sustitución de pistas
        .{ .n = 0 }, .{ .n = 100 }, .{ .o = 5 },
        .{ .n = 3000 }, .{ .n = 10 }, .{ .e = 12 }, .{ .n = 0 }, .{ .o = 5 }, // div: 300 en x
        .{ .o = 9 },    .{ .o = 14 },
    };
    const acc = [_]Op{ .{ .n = 20 }, .{ .n = 300 }, .{ .o = 13 }, .{ .n = 0 }, .{ .n = 0 }, .{ .o = 21 }, .{ .n = 10 }, .{ .o = 6 }, .{ .n = 10 }, .{ .o = 7 }, .{ .o = 9 }, .{ .o = 14 } };
    // Aacute = A + acute desplazado: asb=20 adx=200 ady=300
    const comp = [_]Op{ .{ .n = 10 }, .{ .n = 500 }, .{ .o = 13 }, .{ .n = 20 }, .{ .n = 200 }, .{ .n = 300 }, .{ .n = 65 }, .{ .n = 194 }, .{ .e = 6 } };
    const nd = [_]Op{ .{ .n = 0 }, .{ .n = 250 }, .{ .o = 13 }, .{ .o = 14 } };
    return buildFont(gpa, &.{ &subr0, &subr1, &subr2, &subr3, &subr4 }, &.{
        .{ "A", &sq_glyph },
        .{ ".notdef", &nd },
        .{ "F", &flex },
        .{ "acute", &acc },
        .{ "Aacute", &comp },
    }, hex, "/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 65 /A put\ndup 70 /F put\ndup 200 /Aacute put\nreadonly def\n", len_iv);
}

test "parse y operadores básicos" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |hex| {
        for ([_]i32{ 4, -1, 0 }) |liv| {
            const data = try testFont(gpa, hex, liv);
            defer gpa.free(data);
            var f = try Font.parse(gpa, data);
            defer f.deinit(gpa);
            try testing.expectEqual(@as(u32, 5), f.numGlyphs());
            try testing.expectEqualStrings(".notdef", f.glyphName(0));
            const a = f.glyphByName("A");
            try testing.expect(a != 0);
            try testing.expectEqual(a, f.encodingGid('A'));
            try testing.expectEqual(f.glyphByName("Aacute"), f.encodingGid(200));
            try testing.expectEqual(@as(u32, 0), f.encodingGid('B'));
            try testing.expectEqual(@as(u32, 0), f.glyphByName("nada"));
            // FontMatrix 0.002: 500 unidades -> 1000
            try testing.expectApproxEqAbs(@as(f64, 1000), f.advance(a), 1e-9);
            var p: Path = .{};
            defer p.deinit(gpa);
            try f.outline(gpa, a, &p, .{ 1, 0, 0, 1, 0, 0 });
            try testing.expectEqual(@as(usize, 5), p.verbs.items.len);
            try testing.expectEqual(@as(f64, 20), p.pts.items[0][0]);
            try testing.expectEqual(@as(f64, 220), p.pts.items[1][0]);
            try testing.expectEqual(@as(f64, 200), p.pts.items[2][1]);
        }
    }
}

test "flex, sustitución de pistas, div y seac" {
    const gpa = testing.allocator;
    const data = try testFont(gpa, false, 4);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit(gpa);
    var p: Path = .{};
    defer p.deinit(gpa);
    try f.outline(gpa, f.glyphByName("F"), &p, .{ 0.5, 0, 0, 0.5, 0, 0 });
    // move, curva, curva, línea, línea, close
    const want = [_]@import("geom.zig").Verb{ .move, .curve, .curve, .line, .line, .close };
    try testing.expectEqualSlices(@import("geom.zig").Verb, &want, p.verbs.items);
    // fin del flex en x = 50-40+20*5 = 110 -> *2*0.5 = 110
    try testing.expectApproxEqAbs(@as(f64, 110), p.pts.items[6][0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 410), p.pts.items[8][0], 1e-9);

    p.reset();
    try f.outline(gpa, f.encodingGid(200), &p, .{ 1, 0, 0, 1, 0, 0 });
    // A (cuadrado) + acento
    try testing.expectEqual(@as(usize, 9), p.verbs.items.len);
    // el acento: sb en 20 -> desplazado adx-asb+sbx = 200-20+10 = 190 -> x = 210 -> *2
    try testing.expectApproxEqAbs(@as(f64, 420), p.pts.items[4][0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 600), p.pts.items[4][1], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1000), f.advance(f.encodingGid(200)), 1e-9);
}

test "datos corruptos" {
    const gpa = testing.allocator;
    const data = try testFont(gpa, false, 4);
    defer gpa.free(data);
    const copy = try gpa.dupe(u8, data);
    defer gpa.free(copy);
    var prng = std.Random.DefaultPrng.init(1234);
    const rnd = prng.random();
    var p: Path = .{};
    defer p.deinit(gpa);
    var round: u32 = 0;
    while (round < 400) : (round += 1) {
        @memcpy(copy, data);
        const nflip = 1 + rnd.uintLessThan(u32, 8);
        for (0..nflip) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
        const cut = if (round % 3 == 0) rnd.uintLessThan(usize, copy.len) else copy.len;
        var f = Font.parse(gpa, copy[0..cut]) catch continue;
        defer f.deinit(gpa);
        for (0..f.numGlyphs() + 1) |g| {
            p.reset();
            try f.outline(gpa, @intCast(g), &p, .{ 1, 0, 0, 1, 0, 0 });
            _ = f.advance(@intCast(g));
        }
    }
    // Subr recursiva: no debe colgarse
    const rec = [_]Op{ .{ .n = 0 }, .{ .o = 10 }, .{ .n = 0 }, .{ .o = 10 }, .{ .o = 11 } };
    const g = [_]Op{ .{ .n = 0 }, .{ .n = 500 }, .{ .o = 13 }, .{ .n = 0 }, .{ .o = 10 }, .{ .o = 14 } };
    const d2 = try buildFont(gpa, &.{&rec}, &.{.{ "a", &g }}, false, "/Encoding StandardEncoding def\n", 4);
    defer gpa.free(d2);
    var f2 = try Font.parse(gpa, d2);
    defer f2.deinit(gpa);
    try testing.expectEqual(@as(u32, 2), f2.numGlyphs());
    try testing.expectEqual(f2.glyphByName("a"), f2.encodingGid('a'));
    p.reset();
    try f2.outline(gpa, 1, &p, .{ 1, 0, 0, 1, 0, 0 });
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "%!PS sin nada"));
}

test "PFB" {
    const gpa = testing.allocator;
    const data = try testFont(gpa, false, 4);
    defer gpa.free(data);
    const k = std.mem.indexOf(u8, data, "eexec").? + 6;
    const z = std.mem.lastIndexOf(u8, data, "\n0000").?;
    var pfb: std.ArrayList(u8) = .empty;
    defer pfb.deinit(gpa);
    const segs = [_]struct { u8, []const u8 }{ .{ 1, data[0..k] }, .{ 2, data[k..z] }, .{ 1, data[z..] } };
    for (segs) |s| {
        try pfb.appendSlice(gpa, &.{ 0x80, s[0] });
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @intCast(s[1].len), .little);
        try pfb.appendSlice(gpa, &b);
        try pfb.appendSlice(gpa, s[1]);
    }
    try pfb.appendSlice(gpa, &.{ 0x80, 3 });
    var f = try Font.parse(gpa, pfb.items);
    defer f.deinit(gpa);
    try testing.expectEqual(@as(u32, 5), f.numGlyphs());
    try testing.expectApproxEqAbs(@as(f64, 1000), f.advance(f.encodingGid('A')), 1e-9);
}
