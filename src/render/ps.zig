//! Funciones PostScript de tipo 4: análisis y evaluación.
//!
//! El programa se analiza a un árbol de bloques ({...} if / ifelse) y se ejecuta con una pila de
//! f64. Esta es la ruta de referencia, siempre correcta; psc.zig compila los programas a código
//! vectorial (con reconocimiento de pasos repetidos) y la usa como respaldo.
const std = @import("std");

pub const Op = enum(u8) {
    // aritmética
    abs,
    add,
    atan,
    ceiling,
    cos,
    cvi,
    cvr,
    div,
    exp,
    floor,
    idiv,
    ln,
    log,
    mod,
    mul,
    neg,
    round,
    sin,
    sqrt,
    sub,
    truncate,
    // relacionales, booleanos y de bits
    @"and",
    bitshift,
    eq,
    false,
    ge,
    gt,
    le,
    lt,
    ne,
    not,
    @"or",
    true,
    xor,
    // pila
    copy,
    dup,
    exch,
    index,
    pop,
    roll,
    // control (internos)
    push, // inmediato
    @"if", // bloque a, salta si falso
    ifelse,
    jmp,
    jz, // salta si falso (cima)
    not_boolean, // negación lógica (booleana), frente a `not` bit a bit sobre entero
};

pub const Ins = struct {
    op: Op,
    val: f64 = 0, // push: valor; jz/jmp: destino
    end: u32 = 0, // jz de un ifelse: final del bloque else (0 en un if simple)
};

pub const Program = struct {
    code: []Ins,
    max_stack: usize = 100,
    /// Tramos del nivel superior (cada uno acaba tras un if/ifelse): fin en `code` y clase.
    /// Dos tramos de la misma clase tienen el mismo texto, así que el mismo código salvo los
    /// destinos de salto (psc los agrupa sin volver a compararlos).
    segs: []Seg = &.{},

    pub fn deinit(p: *Program, gpa: std.mem.Allocator) void {
        gpa.free(p.code);
        gpa.free(p.segs);
    }
};

pub const Seg = struct { end: u32, id: u32 };

pub const ParseError = error{ Syntax, OutOfMemory };

/// Analiza "{ ... }" a código lineal con saltos: { a } { b } ifelse  ->  jz L1; a; jmp L2; L1: b; L2:
pub fn parse(gpa: std.mem.Allocator, src: []const u8) ParseError!Program {
    var code: std.ArrayList(Ins) = .empty;
    errdefer code.deinit(gpa);
    // como mucho un símbolo por cada dos bytes: se reserva de una vez (sin copias al crecer)
    try code.ensureTotalCapacity(gpa, @min(src.len / 2 + 16, 1 << 24));
    var memo: Memo = .{};
    defer memo.deinit(gpa);
    memo.slot = try gpa.alloc(u32, Memo.NS);
    @memset(memo.slot, Memo.NONE);
    var pos: usize = 0;
    skipWs(src, &pos);
    if (pos >= src.len or src[pos] != '{') return error.Syntax;
    pos += 1;
    try parseBlock(gpa, src, &pos, &code, &memo, 0);
    const segs = try memo.segs.toOwnedSlice(gpa);
    errdefer gpa.free(segs);
    return .{ .code = try code.toOwnedSlice(gpa), .segs = segs };
}

/// Tramos ya leídos del nivel superior, por sus primeros bytes. Los programas largos suelen
/// repetir el mismo texto (un paso de iteración por condicional): un tramo con el mismo texto
/// que otro (y un delimitador detrás) da el mismo código, que se copia moviendo los saltos en
/// vez de volver a leer el texto. Fuera del nivel superior no hace falta: los tramos ya
/// empiezan sin bloques pendientes.
const Memo = struct {
    const NS = 1024;
    const PFX = 32;
    /// candidatos que se prueban por lectura (los textos que empiezan igual se encadenan)
    const TRY = 32;
    const NONE = std.math.maxInt(u32);
    const Ent = struct { t0: u32, t1: u32, c0: u32, c1: u32, id: u32, next: u32 };
    slot: []u32 = &.{}, // NS casillas: índice del último tramo de cada una (sin copiar la tabla)
    ents: std.ArrayList(Ent) = .empty,
    segs: std.ArrayList(Seg) = .empty,

    fn deinit(m: *Memo, gpa: std.mem.Allocator) void {
        gpa.free(m.slot);
        m.ents.deinit(gpa);
        m.segs.deinit(gpa);
    }

    fn key(s: []const u8, pos: usize) usize {
        const pre = s[pos..@min(s.len, pos + PFX)];
        return @intCast(std.hash.Wyhash.hash(0, pre) % NS);
    }
};

/// Clase de cada byte: 0 parte de un símbolo, 1 espacio, 2 delimitador ({ } %).
const char_class = blk: {
    var t = [_]u8{0} ** 256;
    for ([_]u8{ ' ', '\n', '\r', '\t', 12, 0 }) |c| t[c] = 1;
    for ([_]u8{ '{', '}', '%' }) |c| t[c] = 2;
    break :blk t;
};

fn skipWs(s: []const u8, pos: *usize) void {
    var i = pos.*;
    while (i < s.len) {
        const c = s[i];
        if (char_class[c] == 1) {
            i += 1;
        } else if (c == '%') {
            while (i < s.len and s[i] != '\n' and s[i] != '\r') i += 1;
        } else break;
    }
    pos.* = i;
}

/// Bloque {...} ya emitido en `out` a la espera de if/ifelse: `ph` es la casilla reservada
/// delante de su código (será el jz o el jmp).
const Pend = struct { ph: usize };

/// Bloques {} anidados como mucho. psc.zig recorre el código con la misma recursión, así que
/// también es su tope.
const MAX_DEPTH = 256;

/// Analiza hasta la '}' de cierre y emite el código del bloque en `out`. Los bloques se
/// escriben directamente en su sitio (con los destinos de salto absolutos); los que no acaban
/// en if/ifelse se quitan.
fn parseBlock(gpa: std.mem.Allocator, s: []const u8, pos: *usize, out: *std.ArrayList(Ins), memo: ?*Memo, depth: u32) ParseError!void {
    if (depth > MAX_DEPTH) return error.Syntax;
    var pending: std.ArrayList(Pend) = .empty;
    defer pending.deinit(gpa);
    // nivel superior: comienzo del tramo actual en el texto y en el código
    var seg: ?[2]usize = null;
    var at_start = memo != null;
    while (true) {
        skipWs(s, pos);
        if (pos.* >= s.len) return error.Syntax;
        if (at_start) {
            const m = memo.?;
            at_start = false;
            seg = .{ pos.*, out.items.len };
            var ei = m.slot[Memo.key(s, pos.*)];
            var tries: usize = 0;
            while (ei != Memo.NONE and tries < Memo.TRY) : (tries += 1) {
                const e = m.ents.items[ei];
                ei = e.next;
                const len = e.t1 - e.t0;
                const end = pos.* + len;
                if (end <= s.len and (end == s.len or char_class[s[end]] != 0) and
                    std.mem.eql(u8, s[e.t0..e.t1], s[pos.*..end]))
                {
                    // mismo texto: el mismo código, con los saltos movidos
                    const base = out.items.len;
                    const delta = @as(f64, @floatFromInt(base)) - @as(f64, @floatFromInt(e.c0));
                    const n = e.c1 - e.c0;
                    try out.ensureUnusedCapacity(gpa, n);
                    for (out.items[e.c0..e.c1]) |ins| {
                        var r = ins;
                        if (ins.op == .jz or ins.op == .jmp) r.val += delta;
                        if (ins.op == .jz and ins.end != 0) r.end = @intCast(ins.end - e.c0 + base);
                        out.appendAssumeCapacity(r);
                    }
                    try m.segs.append(gpa, .{ .end = @intCast(out.items.len), .id = e.id });
                    pos.* = end;
                    at_start = true;
                    break;
                }
            }
            if (at_start) continue;
        }
        const c = s[pos.*];
        if (c == '}') {
            pos.* += 1;
            dropPending(&pending, out);
            return;
        }
        if (c == '{') {
            pos.* += 1;
            const ph = out.items.len;
            try out.append(gpa, .{ .op = .jz, .val = 0 });
            try parseBlock(gpa, s, pos, out, null, depth + 1);
            try pending.append(gpa, .{ .ph = ph });
            continue;
        }
        const st = pos.*;
        var e = st;
        while (e < s.len and char_class[s[e]] == 0) e += 1;
        pos.* = e;
        const tok = s[st..e];
        if (tok.len == 0) {
            pos.* += 1;
            continue;
        }
        const c0 = tok[0];
        if ((c0 >= '0' and c0 <= '9') or c0 == '-' or c0 == '+' or c0 == '.') {
            // ningún operador empieza así
            dropPending(&pending, out);
            const v = parseNum(tok) orelse return error.Syntax;
            try out.append(gpa, .{ .op = .push, .val = v });
            continue;
        }
        // el nombre en un entero: lectura de 8 bytes con máscara si caben (sin memcpy)
        const op = blk: {
            if (tok.len >= 2 and tok.len <= 8 and st + 8 <= s.len) {
                const raw = std.mem.readInt(u64, s[st..][0..8], .little);
                const w = raw & (~@as(u64, 0) >> @intCast(64 - 8 * tok.len));
                const slot = opSlot(w, op_tab.mul);
                break :blk if (op_tab.keys[slot] == w) op_tab.ops[slot] else null;
            }
            break :blk opByName(tok);
        } orelse return error.Syntax;
        switch (op) {
            .@"if" => {
                if (pending.items.len < 1) return error.Syntax;
                keepLast(&pending, out, 1);
                const ph = pending.items[0].ph;
                pending.clearRetainingCapacity();
                out.items[ph] = .{ .op = .jz, .val = @floatFromInt(out.items.len) };
                if (memo) |m| try endSeg(gpa, m, s, seg.?, pos.*, out.items.len);
                at_start = memo != null;
            },
            .ifelse => {
                if (pending.items.len < 2) return error.Syntax;
                keepLast(&pending, out, 2);
                const pa = pending.items[0].ph;
                const pb = pending.items[1].ph;
                pending.clearRetainingCapacity();
                const end = out.items.len;
                out.items[pa] = .{ .op = .jz, .val = @floatFromInt(pb + 1), .end = @intCast(end) };
                out.items[pb] = .{ .op = .jmp, .val = @floatFromInt(end) };
                if (memo) |m| try endSeg(gpa, m, s, seg.?, pos.*, out.items.len);
                at_start = memo != null;
            },
            .push, .jmp, .jz, .not_boolean => return error.Syntax,
            else => {
                dropPending(&pending, out);
                try out.append(gpa, .{ .op = op });
            },
        }
    }
}

/// Fin de un tramo del nivel superior que empezó en `seg` (texto, código): se apunta con una
/// clase nueva y se recuerda por sus primeros bytes.
fn endSeg(gpa: std.mem.Allocator, m: *Memo, s: []const u8, seg: [2]usize, pos: usize, cend: usize) ParseError!void {
    if (pos > std.math.maxInt(u32) or cend > std.math.maxInt(u32)) return error.Syntax;
    const id: u32 = @intCast(m.ents.items.len);
    const k = Memo.key(s, seg[0]);
    try m.ents.append(gpa, .{ .t0 = @intCast(seg[0]), .t1 = @intCast(pos), .c0 = @intCast(seg[1]), .c1 = @intCast(cend), .id = id, .next = m.slot[k] });
    try m.segs.append(gpa, .{ .end = @intCast(cend), .id = id });
    m.slot[k] = id;
}

/// Un bloque sin if/ifelse no es válido en tipo 4; se ignora (está al final de `out`).
fn dropPending(pending: *std.ArrayList(Pend), out: *std.ArrayList(Ins)) void {
    if (pending.items.len == 0) return;
    out.shrinkRetainingCapacity(pending.items[0].ph);
    pending.clearRetainingCapacity();
}

/// Deja solo los `n` últimos bloques pendientes: el código de los anteriores se quita y el de
/// los que quedan se baja, corrigiendo sus destinos de salto.
fn keepLast(pending: *std.ArrayList(Pend), out: *std.ArrayList(Ins), n: usize) void {
    const np = pending.items.len;
    if (np == n) return;
    const from = pending.items[np - n].ph;
    const to = pending.items[0].ph;
    const delta = from - to;
    const tail = out.items[from..];
    for (tail) |*ins| {
        if (ins.op == .jz or ins.op == .jmp) ins.val -= @floatFromInt(delta);
        if (ins.op == .jz and ins.end != 0) ins.end -= @intCast(delta);
    }
    std.mem.copyForwards(Ins, out.items[to..], tail);
    out.shrinkRetainingCapacity(out.items.len - delta);
    for (pending.items[np - n ..], 0..) |p, i| pending.items[i] = .{ .ph = p.ph - delta };
    pending.shrinkRetainingCapacity(n);
}

/// Nombre de operador -> Op (por longitud y comparación directa; más rápido que stringToEnum
/// en programas de millones de símbolos).
fn opByName(tok: []const u8) ?Op {
    if (tok.len < 2 or tok.len > 8) return null;
    // el nombre en un entero (relleno con ceros: un símbolo nunca lleva el byte 0) y una tabla
    // con hash perfecto calculada al compilar
    var w: u64 = 0;
    @memcpy(std.mem.asBytes(&w)[0..tok.len], tok);
    const slot = opSlot(w, op_tab.mul);
    return if (op_tab.keys[slot] == w) op_tab.ops[slot] else null;
}

inline fn opSlot(w: u64, mul: u64) u8 {
    return @truncate((w *% mul) >> 56);
}

const op_tab = blk: {
    @setEvalBranchQuota(2_000_000);
    const fields = @typeInfo(Op).@"enum".fields;
    var mul: u64 = 0x9E3779B97F4A7C15;
    while (true) : (mul = mul *% 0x5851F42D4C957F2D +% 0x14057B7EF767814F) {
        var keys = [_]u64{0} ** 256;
        var ops: [256]Op = undefined;
        var ok = true;
        for (fields) |f| {
            if (f.name.len < 2 or f.name.len > 8) continue;
            const k = packName(f.name);
            const sl = opSlot(k, mul | 1);
            if (keys[sl] != 0) {
                ok = false;
                break;
            }
            keys[sl] = k;
            ops[sl] = @enumFromInt(f.value);
        }
        if (ok) break :blk .{ .mul = mul | 1, .keys = keys, .ops = ops };
    }
};

fn packName(comptime name: []const u8) u64 {
    var k: u64 = 0;
    for (name, 0..) |c, i| k |= @as(u64, c) << @intCast(8 * i);
    return k;
}

fn parseNum(t: []const u8) ?f64 {
    const c = t[0];
    if (!((c >= '0' and c <= '9') or c == '-' or c == '+' or c == '.')) return null;
    if (t.len == 1 and (c == '-' or c == '+' or c == '.')) return null;
    // vía rápida: enteros cortos (exactos en f64, el mismo valor que parseFloat)
    if (t.len <= 15) {
        const neg = c == '-';
        const ds = if (c == '-' or c == '+') t[1..] else t;
        var v: u64 = 0;
        var ok = ds.len > 0;
        for (ds) |d| {
            if (d < '0' or d > '9') {
                ok = false;
                break;
            }
            v = v * 10 + (d - '0');
        }
        if (ok) {
            const f: f64 = @floatFromInt(v);
            return if (neg) -f else f;
        }
    }
    // radix 16#FF no se admite (no aparece en tipo 4 real)
    return std.fmt.parseFloat(f64, if (c == '+') t[1..] else t) catch null;
}

// ------------------------------------------------------------------ evaluación

const trig = @import("trig.zig");
const DEG = trig.DEG;

/// Ejecuta el programa. `stack` debe tener al menos `cap` elementos; devuelve la altura final.
pub fn run(code: []const Ins, stack: []f64, n_in: usize) usize {
    var sp: usize = n_in;
    var pc: usize = 0;
    const cap = stack.len;
    var is_b: [1024]bool = [_]bool{false} ** 1024;
    var steps: usize = 0;
    while (pc < code.len) {
        const ins = code[pc];
        pc += 1;
        steps += 1;
        if (steps > 2_000_000) break;
        switch (ins.op) {
            .push => {
                if (sp >= cap) return sp;
                stack[sp] = ins.val;
                if (sp < is_b.len) is_b[sp] = false;
                sp += 1;
            },
            .true => {
                if (sp >= cap) return sp;
                stack[sp] = 1;
                if (sp < is_b.len) is_b[sp] = true;
                sp += 1;
            },
            .false => {
                if (sp >= cap) return sp;
                stack[sp] = 0;
                if (sp < is_b.len) is_b[sp] = true;
                sp += 1;
            },
            .jz => {
                if (sp < 1) return sp;
                sp -= 1;
                if (stack[sp] == 0) pc = @intFromFloat(ins.val);
            },
            .jmp => pc = @intFromFloat(ins.val),
            .dup => {
                if (sp < 1 or sp >= cap) return sp;
                stack[sp] = stack[sp - 1];
                if (sp < is_b.len) is_b[sp] = is_b[sp - 1];
                sp += 1;
            },
            .exch => {
                if (sp < 2) return sp;
                std.mem.swap(f64, &stack[sp - 1], &stack[sp - 2]);
                if (sp - 1 < is_b.len) {
                    std.mem.swap(bool, &is_b[sp - 1], &is_b[sp - 2]);
                } else if (sp - 2 < is_b.len) {
                    is_b[sp - 2] = false;
                }
            },
            .pop => {
                if (sp < 1) return sp;
                sp -= 1;
            },
            .copy => {
                if (sp < 1) return sp;
                sp -= 1;
                const n: usize = @intCast(std.math.clamp(toInt(stack[sp]), 0, 1 << 20));
                if (n > sp or sp + n > cap) return sp;
                for (0..n) |k| {
                    stack[sp + k] = stack[sp - n + k];
                    if (sp + k < is_b.len) is_b[sp + k] = if (sp - n + k < is_b.len) is_b[sp - n + k] else false;
                }
                sp += n;
            },
            .index => {
                if (sp < 1) return sp;
                const n: usize = @intCast(std.math.clamp(toInt(stack[sp - 1]), 0, 1 << 20));
                if (n + 2 > sp) return sp;
                stack[sp - 1] = stack[sp - 2 - n];
                if (sp - 1 < is_b.len) is_b[sp - 1] = if (sp - 2 - n < is_b.len) is_b[sp - 2 - n] else false;
            },
            .roll => {
                if (sp < 2) return sp;
                const j: i64 = std.math.clamp(toInt(stack[sp - 1]), -(1 << 40), 1 << 40);
                const n: usize = @intCast(std.math.clamp(toInt(stack[sp - 2]), 0, 1 << 20));
                sp -= 2;
                if (n > sp or n == 0) continue;
                const s = stack[sp - n .. sp];
                const jj: usize = @intCast(@mod(j, @as(i64, @intCast(n))));
                std.mem.rotate(f64, s, n - jj);
                if (sp <= is_b.len) {
                    std.mem.rotate(bool, is_b[sp - n .. sp], n - jj);
                } else if (sp - n < is_b.len) {
                    @memset(is_b[sp - n .. is_b.len], false);
                }
            },
            .not => {
                if (sp < 1) return sp;
                const b = sp - 1 < is_b.len and is_b[sp - 1];
                stack[sp - 1] = op1(if (b) .not_boolean else .not, stack[sp - 1]);
            },
            else => {
                if (isUnary(ins.op)) {
                    if (sp < 1) return sp;
                    stack[sp - 1] = op1(ins.op, stack[sp - 1]);
                    if (sp - 1 < is_b.len) is_b[sp - 1] = (ins.op == .not_boolean);
                } else if (isBinary(ins.op)) {
                    if (sp < 2) return sp;
                    stack[sp - 2] = op2(ins.op, stack[sp - 2], stack[sp - 1]);
                    if (sp - 2 < is_b.len) {
                        is_b[sp - 2] = switch (ins.op) {
                            .eq, .ne, .gt, .ge, .lt, .le => true,
                            .@"and", .@"or", .xor => is_b[sp - 2] and (sp - 1 < is_b.len and is_b[sp - 1]),
                            else => false,
                        };
                    }
                    sp -= 1;
                } else return sp;
            },
        }
    }
    return sp;
}

pub fn isUnary(op: Op) bool {
    return switch (op) {
        .abs, .ceiling, .cos, .sin, .cvi, .truncate, .cvr, .floor, .ln, .log, .neg, .round, .sqrt, .not, .not_boolean => true,
        else => false,
    };
}

pub fn isBinary(op: Op) bool {
    return switch (op) {
        .add, .sub, .mul, .div, .idiv, .mod, .atan, .exp, .eq, .ne, .gt, .ge, .lt, .le, .@"and", .@"or", .xor, .bitshift => true,
        else => false,
    };
}

/// Conversión a entero sin comportamiento indefinido (NaN -> 0, satura).
pub fn toInt(x: f64) i64 {
    if (x != x) return 0;
    if (x >= 9.2e18) return std.math.maxInt(i64);
    if (x <= -9.2e18) return std.math.minInt(i64);
    return @intFromFloat(x);
}

/// Semántica escalar de los operadores unarios. La comparten el intérprete, el plegado de
/// constantes y el compilador, para que todas las rutas den exactamente el mismo resultado.
pub fn op1(op: Op, a: f64) f64 {
    return switch (op) {
        .abs => @abs(a),
        .ceiling => @ceil(a),
        .cos => trig.deg(a, true),
        .sin => trig.deg(a, false),
        .cvi, .truncate => @trunc(a),
        .cvr => a,
        .floor => @floor(a),
        .ln => if (a > 0) @log(a) else -std.math.inf(f64),
        .log => if (a > 0) @log10(a) else -std.math.inf(f64),
        .neg => -a,
        .round => @floor(a + 0.5),
        .sqrt => @sqrt(@max(0, a)),
        .not => @floatFromInt(~toInt(a)),
        .not_boolean => if (a == 0) 1 else 0,
        else => a,
    };
}

pub fn op2(op: Op, a: f64, b: f64) f64 {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => if (b != 0) a / b else 0,
        .idiv => if (@trunc(b) != 0) @trunc(@trunc(a) / @trunc(b)) else 0,
        .mod => if (@trunc(b) != 0) @rem(@trunc(a), @trunc(b)) else 0,
        .atan => blk: {
            var r = std.math.atan2(a, b) / DEG;
            if (r < 0) r += 360;
            break :blk r;
        },
        .exp => std.math.pow(f64, a, b),
        .eq => @floatFromInt(@intFromBool(a == b)),
        .ne => @floatFromInt(@intFromBool(a != b)),
        .gt => @floatFromInt(@intFromBool(a > b)),
        .ge => @floatFromInt(@intFromBool(a >= b)),
        .lt => @floatFromInt(@intFromBool(a < b)),
        .le => @floatFromInt(@intFromBool(a <= b)),
        .@"and" => @floatFromInt(toInt(a) & toInt(b)),
        .@"or" => @floatFromInt(toInt(a) | toInt(b)),
        .xor => @floatFromInt(toInt(a) ^ toInt(b)),
        .bitshift => blk: {
            const v: u64 = @bitCast(toInt(a));
            const s = toInt(b);
            if (s >= 0) break :blk @floatFromInt(@as(i64, @bitCast(v << @intCast(@min(s, 63)))));
            const sh: u6 = if (s <= -63) 63 else @intCast(-s);
            break :blk @floatFromInt(@as(i64, @bitCast(v)) >> sh);
        },
        else => a,
    };
}

test "ps basic" {
    const gpa = std.testing.allocator;
    var p = try parse(gpa, "{ 2 copy mul 0.01 mul sin 1 add 2 div 3 1 roll 0.9 mul sin exch 1.3 mul cos add 2 add 4 div dup 1 exch sub }");
    defer p.deinit(gpa);
    var st: [100]f64 = undefined;
    st[0] = 10;
    st[1] = 20;
    const n = run(p.code, &st, 2);
    try std.testing.expectEqual(@as(usize, 3), n);
    var p2 = try parse(gpa, "{ dup 0 gt { 1 } { 2 } ifelse }");
    defer p2.deinit(gpa);
    st[0] = 5;
    _ = run(p2.code, &st, 1);
    try std.testing.expectEqual(@as(f64, 1), st[1]);
    st[0] = -5;
    _ = run(p2.code, &st, 1);
    try std.testing.expectEqual(@as(f64, 2), st[1]);
}

test "ps tramos repetidos" {
    const gpa = std.testing.allocator;
    // el mismo texto da la misma clase y el mismo código (con los saltos movidos); otro
    // espaciado, otra clase pero el mismo resultado
    const t = "{ dup 0 gt { 1 add } { 2 sub } ifelse dup 0 gt { 1 add } { 2 sub } ifelse 3 mul dup 0 gt { 1 add } { 2 sub } ifelse  dup 0 gt {1 add} {2 sub} ifelse dup 0 gt { 1 add } { 2 sub } ifelse}";
    var p = try parse(gpa, t);
    defer p.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), p.segs.len);
    try std.testing.expectEqual(p.segs[0].id, p.segs[1].id);
    try std.testing.expect(p.segs[2].id != p.segs[0].id);
    try std.testing.expectEqual(p.segs[0].id, p.segs[4].id);
    const n0 = p.segs[0].end;
    for (0..n0) |i| {
        const a = p.code[i];
        const b = p.code[n0 + i];
        try std.testing.expectEqual(a.op, b.op);
        if (a.op == .jz or a.op == .jmp) {
            try std.testing.expectEqual(a.val + @as(f64, @floatFromInt(n0)), b.val);
            try std.testing.expectEqual(if (a.end != 0) a.end + n0 else 0, b.end);
        } else try std.testing.expectEqual(a.val, b.val);
    }
    var st: [100]f64 = undefined;
    for ([_]f64{ 5, -5, 0, 0.5 }) |x| {
        st[0] = x;
        _ = run(p.code, &st, 1);
        var v = x;
        for (0..5) |k| {
            if (k == 2) v *= 3;
            v = if (v > 0) v + 1 else v - 2;
        }
        try std.testing.expectEqual(v, st[0]);
    }
}

test "bloques anidados sin fin: error, sin agotar la pila" {
    const gpa = std.testing.allocator;
    const src = try gpa.alloc(u8, 2_000_000);
    defer gpa.free(src);
    @memset(src[0 .. src.len / 2], '{');
    @memset(src[src.len / 2 ..], '}');
    try std.testing.expectError(error.Syntax, parse(gpa, src));
}

test "ps: not niega bits en enteros y niega valor logico en booleanos" {
    const gpa = std.testing.allocator;
    const psc = @import("psc.zig");
    const cases = .{
        .{ "{ pop 1 not }", -2.0 },
        .{ "{ pop 0 not }", -1.0 },
        .{ "{ pop 5 not }", -6.0 },
        .{ "{ pop true not }", 0.0 },
        .{ "{ pop false not }", 1.0 },
        .{ "{ 1 eq not }", 0.0 },
        .{ "{ 0 eq not }", 1.0 },
        .{ "{ 1 eq 1 mul not }", -2.0 },
        .{ "{ 1 eq 0 add not }", -2.0 },
        .{ "{ 1 eq cvr not }", -2.0 },
        .{ "{ 0 gt { true } { 1 } ifelse not }", 0.0 },
        .{ "{ true exch dup 0 gt { 1 add } if dup 0 gt { 1 add } if dup 0 gt { 1 add } if dup 0 gt { 1 add } if pop not }", 0.0 },
    };
    inline for (cases) |tc| {
        var prog = try parse(gpa, tc[0]);
        defer prog.deinit(gpa);
        var st: [32]f64 = undefined;
        st[0] = 1.0;
        const sp = run(prog.code, &st, 1);
        try std.testing.expectEqual(@as(usize, 1), sp);
        try std.testing.expectEqual(tc[1], st[0]);
        const dom = [_]f64{ 0, 1 };
        if (psc.compileSegs(gpa, prog.code, prog.segs, 1, 1, &dom) catch null) |c| {
            defer psc.deinit(c, gpa);
            var out = [_]f64{0};
            c.evalOne(&.{1.0}, &out);
            try std.testing.expectEqual(tc[1], out[0]);
        }
    }
}
