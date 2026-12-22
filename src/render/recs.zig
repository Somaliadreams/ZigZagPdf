//! Plantillas de registros: los contenidos enormes (planos, mapas, gráficas) repiten miles de
//! veces la misma secuencia de operadores con otros números. Un registro es lo que va de un
//! operador de pintado al siguiente (o, dentro de un path, un subtrayecto). Del primero se
//! aprende su forma (qué bytes son cifras y cuáles no); los que la repiten se reconocen
//! comparando vectores enteros y sus números, cuyas posiciones ya se saben, se convierten de
//! cuatro en cuatro. Lo que no coincide se vuelve a aprender o va por el lector de siempre.
//! Los valores son los mismos, bit a bit, que los de interp.fastNum.
const std = @import("std");
const syn = @import("../syntax.zig");
const interp = @import("interp.zig");
const Tok = interp.Tok;

/// Tamaño máximo de un registro, números y tokens como mucho.
const MAXB = 1024;
pub const MAXN = 64;
const MAXT = 96;
const VL = 32;
const Vb = @Vector(VL, u8);
/// Números que se convierten a la vez.
const N = 4;

fn K(comptime s: []const u8) u32 {
    var k: u32 = s.len;
    for (s, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
    return k;
}

/// Un operador del registro: sus operandos son toks[a..b].
pub const Op = struct {
    k: u32,
    a: u16,
    b: u16,
    /// TJ con un arreglo de una sola cadena: la cadena (relativa al registro); len en `slen`
    single: bool = false,
    soff: u16 = 0,
    slen: u16 = 0,
};

pub const NO_POLY: u16 = 0xFFFF;

/// Forma de un registro de trazado (sin pintar).
pub const Shape = enum {
    /// hay algo que no es trazado
    none,
    /// solo m, l y h (con sus números en el orden de los puntos)
    lines,
    /// otros operadores de trazado
    path,
};

pub const Templ = struct {
    len: usize = 0,
    /// vectores que comparar (el registro y el byte que lo sigue); 0: vacía
    nv: usize = 0,
    txt: [MAXB]u8 align(64) = undefined,
    /// 0xFF: tiene que ser el mismo byte
    eq: [MAXB]u8 align(64) = undefined,
    /// 0xFF: vale cualquier cifra
    dg: [MAXB]u8 align(64) = undefined,
    // números: parte entera y decimales (posición, desplazamiento, máscara) y escala
    nn: usize = 0,
    off1: [MAXN]u16 = undefined,
    off2: [MAXN]u16 = undefined,
    sh: [2][MAXN]u64 = undefined,
    mk: [2][MAXN]u64 = undefined,
    mul: [MAXN]f64 = undefined,
    div: [MAXN]f64 = undefined,
    /// tokens del registro (los números, sin valor; los demás, con la posición relativa)
    nt: usize = 0,
    toks: [MAXT]Tok = undefined,
    /// posición de cada token (relativa al registro) y cuáles la llevan de valor
    toff: [MAXT]u16 = undefined,
    npos: usize = 0,
    ptok: [MAXT]u16 = undefined,
    /// token de cada número
    ntok: [MAXN]u16 = undefined,
    nops: usize = 0,
    ops: [MAXT]Op = undefined,
    shape: Shape = .none,
    /// operadores de estado y luego un solo subtrayecto (m, después l, c, v, y, h) con f: el
    /// operador del m; 0xFFFF: no es eso
    poly: u16 = NO_POLY,
    /// con shape == .lines: sus verbos
    verbs: [MAXT]@import("geom.zig").Verb = undefined,

    /// ¿Repite `data[p..]` la forma del registro?
    pub inline fn match(t: *const Templ, data: []const u8, p: usize) bool {
        if (t.nv == 0 or p + t.nv * VL + 16 > data.len) return false;
        const d = data[p..][0 .. t.nv * VL];
        const zero: Vb = @splat('0');
        const nine: Vb = @splat(9);
        var i: usize = 0;
        while (i < t.nv * VL) : (i += VL) {
            const v: Vb = d[i..][0..VL].*;
            const x: Vb = t.txt[i..][0..VL].*;
            const e: Vb = t.eq[i..][0..VL].*;
            const g: Vb = t.dg[i..][0..VL].*;
            const err = ((v ^ x) & e) | (((v ^ zero) -| nine) & g);
            if (@reduce(.Or, err) != 0) return false;
        }
        return true;
    }

    /// Valores de los números de un registro que coincide (escribe hasta N - 1 de más).
    pub inline fn numbers(t: *const Templ, data: []const u8, p: usize, out: *[MAXN]f64) void {
        const W = @Vector(2 * N, u64);
        const d = data[p..];
        var i: usize = 0;
        while (i < t.nn) : (i += N) {
            var w: [2 * N]u64 = undefined;
            var sh: [2 * N]u64 = undefined;
            var mk: [2 * N]u64 = undefined;
            inline for (0..N) |k| {
                w[k] = std.mem.readInt(u64, d[t.off1[i + k]..][0..8], .little);
                w[N + k] = std.mem.readInt(u64, d[t.off2[i + k]..][0..8], .little);
            }
            sh[0..N].* = t.sh[0][i..][0..N].*;
            sh[N..][0..N].* = t.sh[1][i..][0..N].*;
            mk[0..N].* = t.mk[0][i..][0..N].*;
            mk[N..][0..N].* = t.mk[1][i..][0..N].*;
            // ocho cifras por carril, las que sobran a cero por delante: de dos en dos, de
            // cuatro en cuatro y las ocho
            const v = (@as(W, w) & @as(W, mk)) << @as(@Vector(2 * N, u6), @truncate(@as(W, sh)));
            const V16 = @Vector(8 * N, u16);
            const a: V16 = @bitCast(v);
            const b: V16 = (a & @as(V16, @splat(255))) *% @as(V16, @splat(10)) +% (a >> @splat(8));
            const V32 = @Vector(4 * N, u32);
            const c: V32 = @bitCast(b);
            const e: V32 = (c & @as(V32, @splat(0xFFFF))) *% @as(V32, @splat(100)) +% (c >> @splat(16));
            const g: W = @bitCast(e);
            const lo: @Vector(2 * N, u32) = @truncate(g);
            const hi: @Vector(2 * N, u32) = @truncate(g >> @splat(32));
            const r: [2 * N]i32 = @as(@Vector(2 * N, i32), @bitCast(lo *% @as(@Vector(2 * N, u32), @splat(10000)) +% hi));
            // la mantisa (15 cifras como mucho) es exacta en f64
            const F = @Vector(N, f64);
            const x: F = @floatFromInt(@as(@Vector(N, i32), r[0..N].*));
            const y: F = @floatFromInt(@as(@Vector(N, i32), r[N..][0..N].*));
            const mu: F = t.mul[i..][0..N].*;
            const di: F = t.div[i..][0..N].*;
            out[i..][0..N].* = (x * mu + y) / di;
        }
    }

    /// Primer byte (relativo) de un operador con sus operandos. Las cadenas y los nombres
    /// apuntan a su contenido: el paréntesis o la barra van justo antes.
    pub fn opStart(t: *const Templ, o: Op) usize {
        const k = (&t.toks)[o.a].kind;
        return (&t.toff)[o.a] - @as(usize, @intFromBool(k == .lit or k == .name));
    }

    /// Pone en `toks` los valores del registro que empieza en `p`: con ellos son los mismos
    /// tokens que daría el lector (salvo la posición de los operadores, que nadie mira).
    pub inline fn fill(t: *Templ, p: usize, v: *const [MAXN]f64) void {
        for (t.ntok[0..t.nn], v[0..t.nn]) |k, x| t.toks[k].val = @bitCast(x);
        for (t.ptok[0..t.npos]) |k| t.toks[k].val = p + t.toff[k];
    }
};

const p10 = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8 };

/// Aprende en `t` el registro que empieza en `p0` (justo tras un operador). Con `path`, un
/// subtrayecto suelto: de un m o un re hasta el siguiente. Devuelve dónde acaba; null: no se
/// sabe (o está cortado al final de los datos).
pub fn learnIn(t: *Templ, data: []const u8, p0: usize, path: bool) ?usize {
    const end = @min(data.len, p0 + MAXB - VL);
    var p = p0;
    t.nv = 0;
    t.nn = 0;
    t.nt = 0;
    t.nops = 0;
    t.npos = 0;
    var lines = true;
    var last_end = p0; // fin del último operador
    var last_t: usize = 0;
    var last_n: usize = 0;
    const e: usize = while (true) {
        while (p < end and syn.isWs(data[p])) p += 1;
        if (p >= end or t.nt == MAXT) return null;
        const ch = data[p];
        if ((ch >= '0' and ch <= '9') or ch == '-' or ch == '.' or ch == '+') {
            const f = interp.fastNum(data, p) orelse return null;
            const i = t.nn;
            if (i == MAXN or f.end + 8 > data.len) return null;
            const neg = ch == '-';
            const a = if (neg or ch == '+') p + 1 else p;
            var q = a;
            while (data[q] >= '0' and data[q] <= '9') q += 1;
            const dot = data[q] == '.';
            const n1 = q - a;
            const b = if (dot) q + 1 else q;
            const n2 = f.end - b;
            // (-0 entero es +0: por el camino de siempre)
            if (n1 > 7 or n2 > 7 or (neg and !dot)) return null;
            const all: u64 = 0x0F0F0F0F0F0F0F0F;
            t.off1[i] = @intCast(a - p0);
            t.off2[i] = @intCast(b - p0);
            t.sh[0][i] = if (n1 == 0) 0 else 8 * (8 - n1);
            t.sh[1][i] = if (n2 == 0) 0 else 8 * (8 - n2);
            t.mk[0][i] = if (n1 == 0) 0 else all;
            t.mk[1][i] = if (n2 == 0) 0 else all;
            t.mul[i] = p10[n2];
            t.div[i] = if (neg) -p10[n2] else p10[n2];
            t.ntok[i] = @intCast(t.nt);
            t.nn += 1;
            t.toff[t.nt] = @intCast(p - p0);
            t.toks[t.nt] = .{ .kind = .num, .len = 0, .val = 0 };
            t.nt += 1;
            p = f.end;
            continue;
        }
        if (ch == '/' and !path) {
            const a = p + 1;
            p = a;
            while (p < end and syn.isRegular(data[p])) p += 1;
            t.toks[t.nt] = .{ .kind = .name, .len = @intCast(p - a), .val = a - p0 };
            t.nt += 1;
            continue;
        }
        if (ch == '(' and !path) {
            const q = litEnd(data, p, end) orelse return null;
            t.toks[t.nt] = .{ .kind = .lit, .len = @intCast(q - p - 1), .val = p + 1 - p0 };
            t.nt += 1;
            p = q + 1;
            continue;
        }
        if (ch == '[' and !path) {
            // arreglo de TJ: cadenas y números cortos
            const a = p;
            p += 1;
            while (true) {
                while (p < end and syn.isWs(data[p])) p += 1;
                if (p >= end) return null;
                if (data[p] == ']') break;
                if (data[p] == '(') {
                    p = (litEnd(data, p, end) orelse return null) + 1;
                } else {
                    const x = data[p];
                    if (!((x >= '0' and x <= '9') or x == '-' or x == '.')) return null;
                    const f = interp.fastNum(data, p) orelse return null;
                    p = f.end;
                }
            }
            p += 1;
            t.toks[t.nt] = .{ .kind = .complex, .len = @intCast(p - a), .val = a - p0 };
            t.nt += 1;
            continue;
        }
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '\'' or ch == '"')) return null;
        const a = p;
        while (p < end and syn.isRegular(data[p])) p += 1;
        if (p >= end or p - a > 3) return null;
        const key = interp.opKey(data[a..p]);
        const nops_n = t.nt - last_t;
        if (path) {
            if ((key == K("m") or key == K("re")) and t.nops > 0) {
                // empieza otro subtrayecto: el registro acababa en el operador anterior
                t.nt = last_t;
                t.nn = last_n;
                break last_end;
            }
            if (t.nops == 0 and key != K("m") and key != K("re")) return null;
            if (!interp.isPathOp(key, nops_n)) return null;
            switch (key) {
                K("m") => t.verbs[t.nops] = .move,
                K("l") => t.verbs[t.nops] = .line,
                // (h tras h no hace nada)
                K("h") => {
                    if ((&t.ops)[t.nops - 1].k == K("h")) return null;
                    t.verbs[t.nops] = .close;
                },
                else => lines = false,
            }
        } else if (key == K("BI")) return null;
        t.ops[t.nops] = .{ .k = key, .a = @intCast(last_t), .b = @intCast(t.nt) };
        if (key == K("TJ") and nops_n == 1 and (&t.toks)[t.nt - 1].kind == .complex) {
            const x = (&t.toks)[t.nt - 1];
            const s = data[p0 + @as(usize, @intCast(x.val)) ..][0..x.len];
            // [(...)]: lo mismo que Tj con esa cadena
            if (s[1] == '(' and s[s.len - 2] == ')' and std.mem.indexOfScalar(u8, s[2..], '(') == null) {
                const o = &t.ops[t.nops];
                o.single = true;
                o.soff = @intCast(x.val + 2);
                o.slen = @intCast(s.len - 4);
            }
        }
        t.nops += 1;
        t.toks[t.nt] = .{ .kind = .op, .len = key, .val = a - p0 };
        t.nt += 1;
        last_end = p;
        last_t = t.nt;
        last_n = t.nn;
        if (!path) switch (key) {
            K("f"), K("F"), K("f*"), K("n"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("ET") => break p,
            else => {},
        };
    };
    t.poly = if (path) NO_POLY else findPoly(t);
    t.shape = if (!path) .none else if (lines) .lines else .path;
    t.len = e - p0;
    const n = t.len + 1;
    const nb = (n + VL - 1) / VL * VL;
    @memcpy(t.txt[0..n], data[p0..][0..n]);
    @memset(t.txt[n..nb], 0);
    @memset(t.eq[0..n], 0xFF);
    @memset(t.eq[n..nb], 0);
    @memset(t.dg[0..nb], 0);
    // cifras que pueden cambiar: las de los números y las de las cadenas
    for (t.off1[0..t.nn], t.off2[0..t.nn], t.sh[1][0..t.nn], t.mk[1][0..t.nn]) |o1, o2, s2, m2| {
        var i: usize = o1;
        const stop = if (m2 == 0) o2 else o2 + 8 - s2 / 8;
        while (i < stop) : (i += 1) freeDigit(t, i);
    }
    for (t.toks[0..t.nt], 0..) |k, ti| {
        if (k.kind != .num and k.kind != .op) {
            t.toff[ti] = @intCast(k.val);
            t.ptok[t.npos] = @intCast(ti);
            t.npos += 1;
        }
        if (k.kind == .op) t.toff[ti] = @intCast(k.val);
        if (k.kind != .lit and k.kind != .complex) continue;
        for (@intCast(k.val)..@as(usize, @intCast(k.val)) + k.len) |i| freeDigit(t, i);
    }
    // relleno hasta el múltiplo de N
    var i = t.nn;
    while (i % N != 0) : (i += 1) {
        t.off1[i] = 0;
        t.off2[i] = 0;
        t.sh[0][i] = 0;
        t.sh[1][i] = 0;
        t.mk[0][i] = 0;
        t.mk[1][i] = 0;
        t.mul[i] = 0;
        t.div[i] = 1;
    }
    t.nv = nb / VL;
    return e;
}

fn findPoly(t: *const Templ) u16 {
    const O = t.ops[0..t.nops];
    if (O.len < 3 or (O[O.len - 1].k != K("f") and O[O.len - 1].k != K("F")) or O[O.len - 1].a != O[O.len - 1].b) return NO_POLY;
    var i: usize = 0;
    while (i < O.len and !interp.isPathOp(O[i].k, O[i].b - O[i].a)) : (i += 1) {
        if (interp.cleanOp(O[i].k)) return NO_POLY;
    }
    if (O[i].k != K("m")) return NO_POLY;
    var npts: usize = 1;
    for (O[i + 1 .. O.len - 1], i + 1..) |o, j| {
        if (!interp.isPathOp(o.k, o.b - o.a) or o.k == K("m") or o.k == K("re")) return NO_POLY;
        // (h, solo al final)
        if (o.k == K("h") and j + 2 != O.len) return NO_POLY;
        npts += 1;
    }
    for (t.toks[O[i].a..O[O.len - 1].b]) |k| if (k.kind != .num and k.kind != .op) return NO_POLY;
    return if (npts >= 3 and npts <= 48) @intCast(i) else NO_POLY;
}

inline fn freeDigit(t: *Templ, i: usize) void {
    // (por rebanada: indexar el arreglo de `t.*` lo copiaba entero)
    const txt: []const u8 = &t.txt;
    if (txt[i] >= '0' and txt[i] <= '9') {
        t.eq[i] = 0;
        t.dg[i] = 0xFF;
    }
}

/// Paréntesis final de una cadena sin escapes ni paréntesis dentro (que empieza en `p`).
fn litEnd(data: []const u8, p: usize, end: usize) ?usize {
    var q = p + 1;
    while (q < end) : (q += 1) switch (data[q]) {
        ')' => return q,
        '\\', '(', '\r' => return null,
        else => {},
    };
    return null;
}

/// Las últimas plantillas aprendidas, la más reciente primero.
pub const Cache = struct {
    const WAYS = 4;
    t: [WAYS]Templ = [_]Templ{.{}} ** WAYS,
    ord: [WAYS]u8 = .{ 0, 1, 2, 3 },
    /// aciertos y aprendizajes: si casi nada se repite, se deja de intentar
    hits: usize = 0,
    learned: usize = 0,

    pub fn reset(c: *Cache) void {
        for (&c.t) |*t| t.nv = 0;
        c.hits = 0;
        c.learned = 0;
    }

    /// Plantilla del registro que empieza en `p` (aprendida ahora si hace falta). null: por el
    /// lector de siempre.
    pub inline fn get(c: *Cache, data: []const u8, p: usize, path: bool) ?*Templ {
        const t = &c.t[(&c.ord)[0]];
        if (t.match(data, p) and (t.shape != .none) == path) {
            c.hits += 1;
            return t;
        }
        return c.getSlow(data, p, path);
    }

    noinline fn getSlow(c: *Cache, data: []const u8, p: usize, path: bool) ?*Templ {
        for (1..WAYS) |k| {
            const o = c.ord[k];
            const t = &c.t[o];
            if (!t.match(data, p) or (t.shape != .none) != path) continue;
            c.hits += 1;
            c.front(k);
            return t;
        }
        if (c.learned > 64 + 2 * c.hits) return null;
        c.learned += 1;
        const o = c.ord[WAYS - 1];
        const t = &c.t[o];
        if (learnIn(t, data, p, path) == null) {
            t.nv = 0;
            return null;
        }
        // (cerca del final de los datos no se puede comparar ni convertir)
        if (!t.match(data, p)) return null;
        c.front(WAYS - 1);
        return t;
    }

    fn front(c: *Cache, k: usize) void {
        const o = c.ord[k];
        var j = k;
        while (j > 0) : (j -= 1) c.ord[j] = c.ord[j - 1];
        c.ord[0] = o;
    }
};

test "recs: los mismos tokens y posiciones que el lector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const txt =
        \\BT /F1 12.50 Tf 1 0 0 1 10.25 -7.50 Tm (ab-12) Tj ET
        \\BT /F1 13.50 Tf 1 0 0 1 20.75 -8.25 Tm (ab-34) Tj ET
        \\0.5 .25 1 rg 10 20.5 m 11.125 20.5 l 11.125 21 11.125 21 v h f
        \\0.1 .75 0 rg 12 21.5 m 13.375 21.5 l 13.375 22 13.375 22 v h f
        \\BT /F1 0.50 Tf 5.0 6.0 Td [(x1) -20 (y2)] TJ ET
        \\BT /F1 0.75 Tf 7.0 8.0 Td [(x3) -40 (y4)] TJ ET
        \\BT /F1 0.75 Tf 7.0 8.0 Td [(x3)] TJ ET
    ++ "\n" ++ " " ** 80;
    var list: std.ArrayList(Tok) = .empty;
    defer list.deinit(gpa);
    _ = try interp.lexWindow(gpa, txt, true, &list, gpa);
    const c = try gpa.create(Cache);
    defer gpa.destroy(c);
    c.* = .{};
    var v: [MAXN]f64 = undefined;
    var p: usize = 0;
    var i: usize = 0;
    var n: usize = 0;
    while (i < list.items.len) : (n += 1) {
        const t = c.get(txt, p, false) orelse return error.SinPlantilla;
        t.numbers(txt, p, &v);
        t.fill(p, &v);
        for (t.toks[0..t.nt], 0..) |k, j| {
            const w = list.items[i + j];
            try std.testing.expectEqual(w.kind, k.kind);
            // (la posición de los operadores no se usa: queda relativa)
            if (k.kind != .op) try std.testing.expectEqual(w.val, k.val);
            if (k.kind != .complex) try std.testing.expectEqual(w.len, k.len);
        }
        // seguir leyendo desde cualquier operador da los tokens que quedan
        for (t.ops[0..t.nops]) |o| {
            var rest: std.ArrayList(Tok) = .empty;
            defer rest.deinit(gpa);
            const at = p + t.opStart(o);
            _ = try interp.lexFrom(gpa, txt, at, null, true, &rest, gpa, null);
            try std.testing.expectEqual(list.items.len - i - o.a, rest.items.len);
            try std.testing.expectEqual(list.items[i + o.a].kind, rest.items[0].kind);
            try std.testing.expectEqual(list.items[i + o.a].val, rest.items[0].val);
        }
        i += t.nt;
        p += t.len;
    }
    try std.testing.expectEqual(@as(usize, 7), n);
    // (el primero no lleva delante el salto de línea de los demás: es otra forma)
    try std.testing.expectEqual(@as(usize, 2), c.hits);
}
