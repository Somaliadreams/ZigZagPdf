//! Sintaxis PDF: modelo de objetos, analizador léxico y analizador de objetos.
const std = @import("std");

pub const Ref = struct {
    num: u32,
    gen: u16 = 0,
    pub fn eql(a: Ref, b: Ref) bool {
        return a.num == b.num and a.gen == b.gen;
    }
};

pub const Entry = struct { key: []const u8, val: Obj };

pub const Dict = struct {
    entries: []const Entry = &.{},

    pub fn get(self: Dict, key: []const u8) ?Obj {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.val;
        }
        return null;
    }
    pub fn has(self: Dict, key: []const u8) bool {
        return self.get(key) != null;
    }
};

pub const Stream = struct {
    dict: Dict,
    /// Datos codificados tal como están en el fichero (o dentro de un object stream).
    raw: []const u8,
    /// Objeto al que pertenece (para descifrar y para cachés).
    ref: Ref = .{ .num = 0 },
};

pub const Obj = union(enum) {
    null,
    boolean: bool,
    int: i64,
    real: f64,
    name: []const u8,
    string: []const u8,
    array: []const Obj,
    dict: Dict,
    ref: Ref,
    stream: *const Stream,

    pub fn asNum(self: Obj) ?f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .real => |r| r,
            else => null,
        };
    }
    pub fn asInt(self: Obj) ?i64 {
        return switch (self) {
            .int => |i| i,
            .real => |r| if (std.math.isFinite(r) and @abs(r) < 9e18) @intFromFloat(@round(r)) else null,
            else => null,
        };
    }
    pub fn isName(self: Obj, n: []const u8) bool {
        return switch (self) {
            .name => |x| std.mem.eql(u8, x, n),
            else => false,
        };
    }
    pub fn getName(self: Obj) ?[]const u8 {
        return switch (self) {
            .name => |x| x,
            else => null,
        };
    }
    pub fn getDict(self: Obj) ?Dict {
        return switch (self) {
            .dict => |d| d,
            .stream => |s| s.dict,
            else => null,
        };
    }
    pub fn getArray(self: Obj) ?[]const Obj {
        return switch (self) {
            .array => |a| a,
            else => null,
        };
    }
    pub fn getString(self: Obj) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }
    pub fn getBool(self: Obj) ?bool {
        return switch (self) {
            .boolean => |b| b,
            else => null,
        };
    }
};

// ---------------------------------------------------------------- clases de caracteres

pub const C_WS: u8 = 1;
pub const C_DELIM: u8 = 2;
pub const C_REG: u8 = 0;

pub const char_class: [256]u8 = blk: {
    var t = [_]u8{C_REG} ** 256;
    for ([_]u8{ 0, 9, 10, 12, 13, 32 }) |c| t[c] = C_WS;
    for ("()<>[]{}/%") |c| t[c] = C_DELIM;
    break :blk t;
};

pub inline fn isWs(c: u8) bool {
    return char_class[c] == C_WS;
}
pub inline fn isDelim(c: u8) bool {
    return char_class[c] == C_DELIM;
}
pub inline fn isRegular(c: u8) bool {
    return char_class[c] == C_REG;
}

// ---------------------------------------------------------------- números

const pow10 = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22 };

pub const Number = union(enum) { int: i64, real: f64 };

/// Analiza un número PDF (entero o real, con signo, sin exponente). Devuelve null si `s` no lo es.
/// Rápido y exacto: mantisa entera y una sola división por potencia de 10 exacta; si no se puede,
/// redondeo correcto con std.fmt.parseFloat.
pub fn parseNumber(s: []const u8) ?Number {
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    // signos (tolerante: "+-5", "--5" se ven en ficheros reales)
    while (i < s.len and (s[i] == '+' or s[i] == '-')) : (i += 1) {
        if (s[i] == '-') neg = !neg;
    }
    var mant: u64 = 0;
    var digits: u32 = 0;
    var frac: u32 = 0;
    var seen_dot = false;
    var overflow = false;
    var any = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c >= '0' and c <= '9') {
            any = true;
            if (digits < 19) {
                mant = mant * 10 + (c - '0');
                if (mant != 0) digits += 1;
                if (seen_dot) frac += 1;
            } else {
                overflow = true; // demasiados dígitos: camino lento
            }
        } else if (c == '.' and !seen_dot) {
            seen_dot = true;
        } else if (c == '-' and any) {
            // "0-1" aparece en ficheros dañados: se ignora el resto
            break;
        } else return null;
    }
    if (!any) {
        if (seen_dot) return .{ .real = 0 };
        // un signo suelto ("(v)-(e)" en un TJ) vale 0
        if (i > 0) return .{ .int = 0 };
        return null;
    }
    if (!seen_dot and !overflow and mant <= std.math.maxInt(i64)) {
        const v: i64 = @intCast(mant);
        return .{ .int = if (neg) -v else v };
    }
    var r: f64 = undefined;
    if (!overflow and mant < (1 << 53) and frac <= 22) {
        r = @as(f64, @floatFromInt(mant)) / pow10[frac];
    } else {
        // Caso largo: construir una cadena limpia y usar el analizador correcto de std.
        var buf: [400]u8 = undefined;
        var n: usize = 0;
        for (s[0..i]) |c| {
            if ((c >= '0' and c <= '9') or c == '.') {
                if (n < buf.len) {
                    buf[n] = c;
                    n += 1;
                }
            }
        }
        r = std.fmt.parseFloat(f64, buf[0..n]) catch 0;
    }
    return .{ .real = if (neg) -r else r };
}

// ---------------------------------------------------------------- analizador léxico

pub const Tok = union(enum) {
    eof,
    int: i64,
    real: f64,
    name: []const u8, // en bruto, sin decodificar #xx
    lit_string: []const u8, // contenido en bruto entre paréntesis
    hex_string: []const u8, // contenido en bruto entre < >
    array_open,
    array_close,
    dict_open,
    dict_close,
    brace_open,
    brace_close,
    keyword: []const u8,
};

pub const Lexer = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Lexer {
        return .{ .buf = buf };
    }

    pub fn skipWs(self: *Lexer) void {
        const b = self.buf;
        var p = self.pos;
        while (p < b.len) {
            const c = b[p];
            if (char_class[c] == C_WS) {
                p += 1;
            } else if (c == '%') {
                while (p < b.len and b[p] != '\n' and b[p] != '\r') p += 1;
            } else break;
        }
        self.pos = p;
    }

    pub fn next(self: *Lexer) Tok {
        self.skipWs();
        const b = self.buf;
        var p = self.pos;
        if (p >= b.len) return .eof;
        const c = b[p];
        switch (c) {
            '[' => {
                self.pos = p + 1;
                return .array_open;
            },
            ']' => {
                self.pos = p + 1;
                return .array_close;
            },
            '{' => {
                self.pos = p + 1;
                return .brace_open;
            },
            '}' => {
                self.pos = p + 1;
                return .brace_close;
            },
            '/' => {
                p += 1;
                const s = p;
                while (p < b.len and char_class[b[p]] == C_REG) p += 1;
                self.pos = p;
                return .{ .name = b[s..p] };
            },
            '(' => {
                p += 1;
                const s = p;
                var depth: u32 = 1;
                while (p < b.len) {
                    const ch = b[p];
                    if (ch == '\\') {
                        p += 2;
                        continue;
                    }
                    if (ch == '(') depth += 1;
                    if (ch == ')') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                    p += 1;
                }
                const e = @min(p, b.len);
                self.pos = @min(p + 1, b.len);
                return .{ .lit_string = b[s..e] };
            },
            '<' => {
                if (p + 1 < b.len and b[p + 1] == '<') {
                    self.pos = p + 2;
                    return .dict_open;
                }
                p += 1;
                const s = p;
                while (p < b.len and b[p] != '>') p += 1;
                self.pos = @min(p + 1, b.len);
                return .{ .hex_string = b[s..@min(p, b.len)] };
            },
            '>' => {
                if (p + 1 < b.len and b[p + 1] == '>') {
                    self.pos = p + 2;
                    return .dict_close;
                }
                self.pos = p + 1;
                return .{ .keyword = b[p .. p + 1] };
            },
            ')' => {
                self.pos = p + 1;
                return .{ .keyword = b[p .. p + 1] };
            },
            else => {
                const s = p;
                while (p < b.len and char_class[b[p]] == C_REG) p += 1;
                if (p == s) p += 1; // delimitador suelto
                self.pos = p;
                const t = b[s..p];
                const c0 = t[0];
                if ((c0 >= '0' and c0 <= '9') or c0 == '-' or c0 == '+' or c0 == '.') {
                    if (parseNumber(t)) |n| {
                        return switch (n) {
                            .int => |i| .{ .int = i },
                            .real => |r| .{ .real = r },
                        };
                    }
                }
                return .{ .keyword = t };
            },
        }
    }

    pub fn peek(self: *Lexer) Tok {
        const save = self.pos;
        const t = self.next();
        self.pos = save;
        return t;
    }
};

// ---------------------------------------------------------------- decodificación de cadenas y nombres

pub fn decodeLiteral(out: []u8, raw: []const u8) usize {
    var o: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        var c = raw[i];
        i += 1;
        if (c == '\\') {
            if (i >= raw.len) break;
            c = raw[i];
            i += 1;
            switch (c) {
                'n' => out[o] = '\n',
                'r' => out[o] = '\r',
                't' => out[o] = '\t',
                'b' => out[o] = 8,
                'f' => out[o] = 12,
                '\r' => {
                    if (i < raw.len and raw[i] == '\n') i += 1;
                    continue;
                },
                '\n' => continue,
                '0'...'7' => {
                    var v: u32 = c - '0';
                    var k: u32 = 0;
                    while (k < 2 and i < raw.len and raw[i] >= '0' and raw[i] <= '7') : (k += 1) {
                        v = v * 8 + (raw[i] - '0');
                        i += 1;
                    }
                    out[o] = @truncate(v);
                },
                else => out[o] = c,
            }
            o += 1;
        } else if (c == '\r') {
            out[o] = '\n';
            o += 1;
            if (i < raw.len and raw[i] == '\n') i += 1;
        } else {
            out[o] = c;
            o += 1;
        }
    }
    return o;
}

inline fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn decodeHex(out: []u8, raw: []const u8) usize {
    var o: usize = 0;
    var hi: ?u8 = null;
    for (raw) |c| {
        const v = hexVal(c) orelse continue;
        if (hi) |h| {
            out[o] = h * 16 + v;
            o += 1;
            hi = null;
        } else hi = v;
    }
    if (hi) |h| {
        out[o] = h * 16;
        o += 1;
    }
    return o;
}

/// Decodifica #xx en nombres. Devuelve el mismo slice si no hay escapes.
pub fn decodeName(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
    var out = try arena.alloc(u8, raw.len);
    var o: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '#' and i + 2 < raw.len + 0 and i + 2 <= raw.len - 1 + 0) {
            if (hexVal(raw[i + 1])) |h| {
                if (hexVal(raw[i + 2])) |l| {
                    out[o] = h * 16 + l;
                    o += 1;
                    i += 3;
                    continue;
                }
            }
        }
        out[o] = raw[i];
        o += 1;
        i += 1;
    }
    return out[0..o];
}

// ---------------------------------------------------------------- analizador de objetos

pub const ParseError = error{ Syntax, TooDeep, OutOfMemory };

pub const Parser = struct {
    lex: Lexer,
    arena: std.mem.Allocator,
    depth: u32 = 0,
    /// Si no es null, descifra las cadenas (objetos indirectos de ficheros cifrados).
    decrypt_ctx: ?*const anyopaque = null,
    decrypt_fn: ?*const fn (ctx: *const anyopaque, ref: Ref, data: []u8) []u8 = null,
    cur_ref: Ref = .{ .num = 0 },

    pub fn init(buf: []const u8, arena: std.mem.Allocator) Parser {
        return .{ .lex = Lexer.init(buf), .arena = arena };
    }

    fn finishString(self: *Parser, s: []u8) []const u8 {
        if (self.decrypt_fn) |f| return f(self.decrypt_ctx.?, self.cur_ref, s);
        return s;
    }

    pub fn parseObj(self: *Parser) ParseError!Obj {
        const t = self.lex.next();
        return self.parseFrom(t);
    }

    pub fn parseFrom(self: *Parser, t: Tok) ParseError!Obj {
        switch (t) {
            .eof => return ParseError.Syntax,
            .int => |i| {
                // ¿referencia "n g R"?
                if (i >= 0) {
                    const save = self.lex.pos;
                    const t2 = self.lex.next();
                    if (t2 == .int and t2.int >= 0) {
                        const t3 = self.lex.next();
                        if (t3 == .keyword and t3.keyword.len == 1 and t3.keyword[0] == 'R') {
                            return .{ .ref = .{ .num = @intCast(@min(i, std.math.maxInt(u32))), .gen = @intCast(@min(t2.int, 65535)) } };
                        }
                    }
                    self.lex.pos = save;
                }
                return .{ .int = i };
            },
            .real => |r| return .{ .real = r },
            .name => |n| return .{ .name = try decodeName(self.arena, n) },
            .lit_string => |raw| {
                const buf = try self.arena.alloc(u8, raw.len);
                const n = decodeLiteral(buf, raw);
                return .{ .string = self.finishString(buf[0..n]) };
            },
            .hex_string => |raw| {
                const buf = try self.arena.alloc(u8, raw.len / 2 + 1);
                const n = decodeHex(buf, raw);
                return .{ .string = self.finishString(buf[0..n]) };
            },
            .array_open => {
                if (self.depth > 200) return ParseError.TooDeep;
                self.depth += 1;
                defer self.depth -= 1;
                var items: std.ArrayList(Obj) = .empty;
                while (true) {
                    const tt = self.lex.next();
                    if (tt == .array_close) break;
                    if (tt == .eof) break;
                    if (tt == .dict_close) break; // dañado
                    if (tt == .keyword) {
                        const k = tt.keyword;
                        if (std.mem.eql(u8, k, "endobj") or std.mem.eql(u8, k, "stream") or
                            std.mem.eql(u8, k, "endstream") or std.mem.eql(u8, k, "xref") or std.mem.eql(u8, k, "trailer"))
                        {
                            self.lex.pos -= k.len;
                            break;
                        }
                        // Operador suelto dentro de un array (p. ej. [(txt) 0 Tc -250 (txt)] TJ):
                        // ignorar palabras clave que no son literales válidos en un array.
                        if (!std.mem.eql(u8, k, "true") and !std.mem.eql(u8, k, "false") and !std.mem.eql(u8, k, "null") and !std.mem.eql(u8, k, "R")) {
                            continue;
                        }
                    }
                    const o = try self.parseFrom(tt);
                    try items.append(self.arena, o);
                }
                return .{ .array = try items.toOwnedSlice(self.arena) };
            },
            .dict_open => {
                if (self.depth > 200) return ParseError.TooDeep;
                self.depth += 1;
                defer self.depth -= 1;
                var entries: std.ArrayList(Entry) = .empty;
                while (true) {
                    const tk = self.lex.next();
                    switch (tk) {
                        .dict_close, .eof => break,
                        .name => |n| {
                            const key = try decodeName(self.arena, n);
                            const tv = self.lex.next();
                            if (tv == .dict_close) {
                                try entries.append(self.arena, .{ .key = key, .val = .null });
                                break;
                            }
                            if (tv == .keyword) {
                                const k = tv.keyword;
                                if (std.mem.eql(u8, k, "endobj") or std.mem.eql(u8, k, "stream")) {
                                    self.lex.pos -= k.len;
                                    break;
                                }
                            }
                            const v = try self.parseFrom(tv);
                            if (v != .null) try entries.append(self.arena, .{ .key = key, .val = v });
                        },
                        .keyword => |k| {
                            if (std.mem.eql(u8, k, "endobj") or std.mem.eql(u8, k, "stream")) {
                                self.lex.pos -= k.len;
                                break;
                            }
                            // basura: ignorar
                        },
                        else => {
                            // clave que no es nombre: ignorar el valor
                        },
                    }
                }
                return .{ .dict = .{ .entries = try entries.toOwnedSlice(self.arena) } };
            },
            .keyword => |k| {
                if (std.mem.eql(u8, k, "null")) return .null;
                if (std.mem.eql(u8, k, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, k, "false")) return .{ .boolean = false };
                return ParseError.Syntax;
            },
            .array_close, .dict_close, .brace_open, .brace_close => return ParseError.Syntax,
        }
    }
};

test "numbers" {
    const t = std.testing;
    try t.expectEqual(Number{ .int = 42 }, parseNumber("42").?);
    try t.expectEqual(Number{ .int = -7 }, parseNumber("-7").?);
    try t.expectEqual(Number{ .real = 0.5 }, parseNumber(".5").?);
    try t.expectEqual(Number{ .real = -0.002 }, parseNumber("-.002").?);
    try t.expectEqual(Number{ .real = 5.0 }, parseNumber("5.").?);
    try t.expectEqual(Number{ .real = 0.09563047559630354 }, parseNumber("0.09563047559630354").?);
    try t.expectEqual(Number{ .real = 6e19 }, parseNumber("60000000000000000000.0").?);
    try t.expectEqual(Number{ .real = 1.25 }, parseNumber("+1.2500").?);
    try t.expectEqual(Number{ .int = 0 }, parseNumber("-").?);
    // 19 cifras: caben en un u64, pero no todas en un i64
    try t.expectEqual(Number{ .int = std.math.maxInt(i64) }, parseNumber("9223372036854775807").?);
    try t.expectEqual(Number{ .real = 9223372036854775808 }, parseNumber("9223372036854775808").?);
    try t.expectEqual(Number{ .real = -1e19 }, parseNumber("-9999999999999999999").?);
    try t.expect(parseNumber("-a") == null);
}
