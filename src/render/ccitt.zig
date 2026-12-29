//! Filtro CCITTFaxDecode: T.4 grupo 3 (1-D "MH" y 2-D "MR") y T.6 grupo 4 ("MMR").
//! Escrito a partir de las recomendaciones ITU-T T.4 y T.6.
//!
//! La salida sigue la convención del filtro PDF: filas empaquetadas a 1 bit,
//! zancada (Columns+7)/8, y 0 = negro salvo que BlackIs1 sea verdadero.
//! Internamente se trabaja con 1 = negro (como JBIG2) y se invierte al final.
//!
//! El decodificador de filas G4 (`G4`) es público para que JBIG2 lo reutilice
//! en las regiones genéricas MMR.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Params = struct {
    /// <0: grupo 4; 0: grupo 3 1-D; >0: grupo 3 2-D mixto.
    k: i32 = 0,
    columns: u32 = 1728,
    /// 0 = desconocido (se decodifica hasta el final de los datos).
    rows: u32 = 0,
    encoded_byte_align: bool = false,
    end_of_line: bool = false,
    end_of_block: bool = true,
    black_is_1: bool = false,
    damaged_rows_before_error: u32 = 0,
};

pub const Error = error{ OutOfMemory, InvalidData, TooLarge };

/// Tope de memoria de salida (bytes) para no reservar barbaridades con datos corruptos.
const max_output: usize = 256 << 20;
const max_columns: u32 = 1 << 20;
/// Tope de columnas de `G4`: el mapa colectivo de un diccionario de símbolos JBIG2 pone en una
/// sola fila todos los símbolos de la misma altura, y pueden ser cientos de miles.
const max_g4_columns: u32 = 1 << 26;

// ---------------------------------------------------------------------------
// Lector de bits (MSB primero)

pub const BitReader = struct {
    data: []const u8,
    pos: usize = 0, // en bits

    pub inline fn nbits(self: *const BitReader) usize {
        return self.data.len * 8;
    }

    pub inline fn atEnd(self: *const BitReader) bool {
        return self.pos >= self.data.len * 8;
    }

    /// Devuelve los siguientes `n` bits (n <= 32) sin consumirlos; más allá del final, ceros.
    pub inline fn peek(self: *const BitReader, comptime n: u6) u32 {
        const byte = self.pos >> 3;
        var v: u64 = undefined;
        if (byte + 8 <= self.data.len) {
            v = std.mem.readInt(u64, self.data[byte..][0..8], .big);
        } else {
            v = 0;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                v <<= 8;
                if (byte + i < self.data.len) v |= self.data[byte + i];
            }
        }
        v <<= @as(u6, @intCast(self.pos & 7));
        return @intCast(v >> (64 - @as(u7, n)));
    }

    pub inline fn skip(self: *BitReader, n: usize) void {
        self.pos += n;
    }

    pub inline fn bit(self: *BitReader) u1 {
        const b: u1 = @intCast(self.peek(1));
        self.pos += 1;
        return b;
    }

    pub inline fn alignByte(self: *BitReader) void {
        self.pos = (self.pos + 7) & ~@as(usize, 7);
    }
};

// ---------------------------------------------------------------------------
// Tablas de códigos de longitud de tramo (T.4, tablas 2 y 3).
// Cada entrada: longitud en bits, código, valor (0..63 terminación, >=64 composición).

const white_codes = [_][3]u16{
    .{ 8, 0b00110101, 0 },   .{ 6, 0b000111, 1 },     .{ 4, 0b0111, 2 },       .{ 4, 0b1000, 3 },
    .{ 4, 0b1011, 4 },       .{ 4, 0b1100, 5 },       .{ 4, 0b1110, 6 },       .{ 4, 0b1111, 7 },
    .{ 5, 0b10011, 8 },      .{ 5, 0b10100, 9 },      .{ 5, 0b00111, 10 },     .{ 5, 0b01000, 11 },
    .{ 6, 0b001000, 12 },    .{ 6, 0b000011, 13 },    .{ 6, 0b110100, 14 },    .{ 6, 0b110101, 15 },
    .{ 6, 0b101010, 16 },    .{ 6, 0b101011, 17 },    .{ 7, 0b0100111, 18 },   .{ 7, 0b0001100, 19 },
    .{ 7, 0b0001000, 20 },   .{ 7, 0b0010111, 21 },   .{ 7, 0b0000011, 22 },   .{ 7, 0b0000100, 23 },
    .{ 7, 0b0101000, 24 },   .{ 7, 0b0101011, 25 },   .{ 7, 0b0010011, 26 },   .{ 7, 0b0100100, 27 },
    .{ 7, 0b0011000, 28 },   .{ 8, 0b00000010, 29 },  .{ 8, 0b00000011, 30 },  .{ 8, 0b00011010, 31 },
    .{ 8, 0b00011011, 32 },  .{ 8, 0b00010010, 33 },  .{ 8, 0b00010011, 34 },  .{ 8, 0b00010100, 35 },
    .{ 8, 0b00010101, 36 },  .{ 8, 0b00010110, 37 },  .{ 8, 0b00010111, 38 },  .{ 8, 0b00101000, 39 },
    .{ 8, 0b00101001, 40 },  .{ 8, 0b00101010, 41 },  .{ 8, 0b00101011, 42 },  .{ 8, 0b00101100, 43 },
    .{ 8, 0b00101101, 44 },  .{ 8, 0b00000100, 45 },  .{ 8, 0b00000101, 46 },  .{ 8, 0b00001010, 47 },
    .{ 8, 0b00001011, 48 },  .{ 8, 0b01010010, 49 },  .{ 8, 0b01010011, 50 },  .{ 8, 0b01010100, 51 },
    .{ 8, 0b01010101, 52 },  .{ 8, 0b00100100, 53 },  .{ 8, 0b00100101, 54 },  .{ 8, 0b01011000, 55 },
    .{ 8, 0b01011001, 56 },  .{ 8, 0b01011010, 57 },  .{ 8, 0b01011011, 58 },  .{ 8, 0b01001010, 59 },
    .{ 8, 0b01001011, 60 },  .{ 8, 0b00110010, 61 },  .{ 8, 0b00110011, 62 },  .{ 8, 0b00110100, 63 },
    // composición
    .{ 5, 0b11011, 64 },     .{ 5, 0b10010, 128 },    .{ 6, 0b010111, 192 },   .{ 7, 0b0110111, 256 },
    .{ 8, 0b00110110, 320 }, .{ 8, 0b00110111, 384 }, .{ 8, 0b01100100, 448 }, .{ 8, 0b01100101, 512 },
    .{ 8, 0b01101000, 576 }, .{ 8, 0b01100111, 640 }, .{ 9, 0b011001100, 704 }, .{ 9, 0b011001101, 768 },
    .{ 9, 0b011010010, 832 }, .{ 9, 0b011010011, 896 }, .{ 9, 0b011010100, 960 }, .{ 9, 0b011010101, 1024 },
    .{ 9, 0b011010110, 1088 }, .{ 9, 0b011010111, 1152 }, .{ 9, 0b011011000, 1216 }, .{ 9, 0b011011001, 1280 },
    .{ 9, 0b011011010, 1344 }, .{ 9, 0b011011011, 1408 }, .{ 9, 0b010011000, 1472 }, .{ 9, 0b010011001, 1536 },
    .{ 9, 0b010011010, 1600 }, .{ 6, 0b011000, 1664 },  .{ 9, 0b010011011, 1728 },
};

const black_codes = [_][3]u16{
    .{ 10, 0b0000110111, 0 },    .{ 3, 0b010, 1 },            .{ 2, 0b11, 2 },             .{ 2, 0b10, 3 },
    .{ 3, 0b011, 4 },            .{ 4, 0b0011, 5 },           .{ 4, 0b0010, 6 },           .{ 5, 0b00011, 7 },
    .{ 6, 0b000101, 8 },         .{ 6, 0b000100, 9 },         .{ 7, 0b0000100, 10 },       .{ 7, 0b0000101, 11 },
    .{ 7, 0b0000111, 12 },       .{ 8, 0b00000100, 13 },      .{ 8, 0b00000111, 14 },      .{ 9, 0b000011000, 15 },
    .{ 10, 0b0000010111, 16 },   .{ 10, 0b0000011000, 17 },   .{ 10, 0b0000001000, 18 },   .{ 11, 0b00001100111, 19 },
    .{ 11, 0b00001101000, 20 },  .{ 11, 0b00001101100, 21 },  .{ 11, 0b00000110111, 22 },  .{ 11, 0b00000101000, 23 },
    .{ 11, 0b00000010111, 24 },  .{ 11, 0b00000011000, 25 },  .{ 12, 0b000011001010, 26 }, .{ 12, 0b000011001011, 27 },
    .{ 12, 0b000011001100, 28 }, .{ 12, 0b000011001101, 29 }, .{ 12, 0b000001101000, 30 }, .{ 12, 0b000001101001, 31 },
    .{ 12, 0b000001101010, 32 }, .{ 12, 0b000001101011, 33 }, .{ 12, 0b000011010010, 34 }, .{ 12, 0b000011010011, 35 },
    .{ 12, 0b000011010100, 36 }, .{ 12, 0b000011010101, 37 }, .{ 12, 0b000011010110, 38 }, .{ 12, 0b000011010111, 39 },
    .{ 12, 0b000001101100, 40 }, .{ 12, 0b000001101101, 41 }, .{ 12, 0b000011011010, 42 }, .{ 12, 0b000011011011, 43 },
    .{ 12, 0b000001010100, 44 }, .{ 12, 0b000001010101, 45 }, .{ 12, 0b000001010110, 46 }, .{ 12, 0b000001010111, 47 },
    .{ 12, 0b000001100100, 48 }, .{ 12, 0b000001100101, 49 }, .{ 12, 0b000001010010, 50 }, .{ 12, 0b000001010011, 51 },
    .{ 12, 0b000000100100, 52 }, .{ 12, 0b000000110111, 53 }, .{ 12, 0b000000111000, 54 }, .{ 12, 0b000000100111, 55 },
    .{ 12, 0b000000101000, 56 }, .{ 12, 0b000001011000, 57 }, .{ 12, 0b000001011001, 58 }, .{ 12, 0b000000101011, 59 },
    .{ 12, 0b000000101100, 60 }, .{ 12, 0b000001011010, 61 }, .{ 12, 0b000001100110, 62 }, .{ 12, 0b000001100111, 63 },
    // composición
    .{ 10, 0b0000001111, 64 },     .{ 12, 0b000011001000, 128 },  .{ 12, 0b000011001001, 192 },  .{ 12, 0b000001011011, 256 },
    .{ 12, 0b000000110011, 320 },  .{ 12, 0b000000110100, 384 },  .{ 12, 0b000000110101, 448 },  .{ 13, 0b0000001101100, 512 },
    .{ 13, 0b0000001101101, 576 }, .{ 13, 0b0000001001010, 640 }, .{ 13, 0b0000001001011, 704 }, .{ 13, 0b0000001001100, 768 },
    .{ 13, 0b0000001001101, 832 }, .{ 13, 0b0000001110010, 896 }, .{ 13, 0b0000001110011, 960 }, .{ 13, 0b0000001110100, 1024 },
    .{ 13, 0b0000001110101, 1088 }, .{ 13, 0b0000001110110, 1152 }, .{ 13, 0b0000001110111, 1216 }, .{ 13, 0b0000001010010, 1280 },
    .{ 13, 0b0000001010011, 1344 }, .{ 13, 0b0000001010100, 1408 }, .{ 13, 0b0000001010101, 1472 }, .{ 13, 0b0000001011010, 1536 },
    .{ 13, 0b0000001011011, 1600 }, .{ 13, 0b0000001100100, 1664 }, .{ 13, 0b0000001100101, 1728 },
};

/// Composición extendida, común a ambos colores.
const ext_codes = [_][3]u16{
    .{ 11, 0b00000001000, 1792 },  .{ 11, 0b00000001100, 1856 },  .{ 11, 0b00000001101, 1920 },
    .{ 12, 0b000000010010, 1984 }, .{ 12, 0b000000010011, 2048 }, .{ 12, 0b000000010100, 2112 },
    .{ 12, 0b000000010101, 2176 }, .{ 12, 0b000000010110, 2240 }, .{ 12, 0b000000010111, 2304 },
    .{ 12, 0b000000011100, 2368 }, .{ 12, 0b000000011101, 2432 }, .{ 12, 0b000000011110, 2496 },
    .{ 12, 0b000000011111, 2560 },
};

const Ent = struct { len: u8 = 0, val: u16 = 0 };
const eol_val: u16 = 0xffff;

fn buildRunTable(comptime a: []const [3]u16) [8192]Ent {
    @setEvalBranchQuota(2_000_000);
    var t = [_]Ent{.{}} ** 8192;
    const all = a ++ ext_codes ++ [_][3]u16{.{ 12, 1, eol_val }};
    for (all) |c| {
        const len = c[0];
        const shift = 13 - len;
        const base: usize = @as(usize, c[1]) << shift;
        var i: usize = 0;
        while (i < (@as(usize, 1) << shift)) : (i += 1) {
            if (t[base | i].len != 0) @compileError("códigos CCITT solapados");
            t[base | i] = .{ .len = @intCast(len), .val = c[2] };
        }
    }
    return t;
}

const white_table = buildRunTable(&white_codes);
const black_table = buildRunTable(&black_codes);

// Modos de codificación bidimensional (T.4 tabla 4).
const Mode = enum(u8) { invalid, pass, horiz, v0, vr1, vr2, vr3, vl1, vl2, vl3, ext, eol };
const ModeEnt = struct { mode: Mode = .invalid, len: u8 = 0 };

const mode_table: [128]ModeEnt = blk: {
    var t = [_]ModeEnt{.{}} ** 128;
    const codes = [_]struct { u8, u8, Mode }{
        .{ 1, 0b1, .v0 },        .{ 3, 0b011, .vr1 },      .{ 3, 0b010, .vl1 },
        .{ 3, 0b001, .horiz },   .{ 4, 0b0001, .pass },    .{ 6, 0b000011, .vr2 },
        .{ 6, 0b000010, .vl2 },  .{ 7, 0b0000011, .vr3 },  .{ 7, 0b0000010, .vl3 },
        .{ 7, 0b0000001, .ext },
    };
    for (codes) |c| {
        const shift = 7 - c[0];
        const base: usize = @as(usize, c[1]) << shift;
        var i: usize = 0;
        while (i < (@as(usize, 1) << shift)) : (i += 1) t[base | i] = .{ .mode = c[2], .len = c[0] };
    }
    t[0] = .{ .mode = .eol, .len = 0 }; // 0000000: posible EOL, se comprueba aparte
    break :blk t;
};

/// Lee un tramo completo (composiciones + terminación) del color dado (0 blanco, 1 negro).
fn readRun(br: *BitReader, color: u1) Error!u32 {
    var total: u32 = 0;
    const t = if (color == 0) &white_table else &black_table;
    while (true) {
        const e = t[br.peek(13)];
        if (e.len == 0 or e.val == eol_val) return error.InvalidData;
        br.skip(e.len);
        total += e.val;
        if (e.val < 64) return total;
        if (total > max_g4_columns * 2) return error.InvalidData;
    }
}

// ---------------------------------------------------------------------------
// Utilidades de fila

/// Pone a 1 los bits [a, b) de la fila (MSB primero).
pub fn setRun(row: []u8, a: u32, b: u32) void {
    if (a >= b) return;
    var x0: usize = a;
    const x1: usize = b;
    const first = x0 >> 3;
    const last = (x1 - 1) >> 3;
    if (first == last) {
        const m: u8 = @truncate((@as(u16, 0xff) >> @intCast(x0 & 7)) & ~(@as(u16, 0xff) >> @intCast(((x1 - 1) & 7) + 1)));
        row[first] |= m;
        return;
    }
    row[first] |= @as(u8, 0xff) >> @intCast(x0 & 7);
    x0 = first + 1;
    if (last > x0) @memset(row[x0..last], 0xff);
    const sh: u4 = @intCast(((x1 - 1) & 7) + 1);
    row[last] |= @truncate(@as(u16, 0xff00) >> sh);
}

/// Pinta en `row` (borrada antes) los tramos negros descritos por los elementos de cambio.
fn fillRow(row: []u8, ch: []const u32, cols: u32) void {
    @memset(row, 0);
    var i: usize = 0;
    while (i < ch.len) : (i += 2) {
        const a = @min(ch[i], cols);
        const b = if (i + 1 < ch.len) @min(ch[i + 1], cols) else cols;
        setRun(row, a, b);
    }
}

// ---------------------------------------------------------------------------
// Decodificación de una línea

/// Línea unidimensional (MH). Escribe elementos de cambio en `cur`; devuelve cuántos.
fn line1D(br: *BitReader, cur: []u32, cols: u32) Error!usize {
    var n: usize = 0;
    var a: u32 = 0;
    var color: u1 = 0;
    while (a < cols) {
        const r = try readRun(br, color);
        a = @min(a +| r, cols);
        if (n >= cur.len) return error.InvalidData;
        cur[n] = a;
        n += 1;
        color ^= 1;
    }
    return n;
}

/// Línea bidimensional (MR/MMR) respecto a la línea de referencia `ref`
/// (elementos de cambio seguidos de al menos 3 centinelas iguales a `cols`).
fn line2D(br: *BitReader, ref: []const u32, cur: []u32, cols: u32) Error!usize {
    var n: usize = 0;
    var a0: i64 = -1;
    var color: u1 = 0;
    var ri: usize = 0;
    const c64: i64 = cols;
    while (a0 < c64) {
        // ri: primer índice con la paridad del color de a0 cuyo valor supera a0
        while (ri + 1 < ref.len and ref[ri] <= a0) ri += 2;
        if (ri + 1 >= ref.len) return error.InvalidData;
        const b1: i64 = ref[ri];
        const b2: i64 = ref[ri + 1];
        const me = mode_table[br.peek(7)];
        switch (me.mode) {
            .pass => {
                br.skip(4);
                a0 = b2;
                ri += 2;
            },
            .horiz => {
                br.skip(3);
                const start: i64 = @max(a0, 0);
                const r1 = try readRun(br, color);
                const r2 = try readRun(br, color ^ 1);
                const a1 = @min(start + r1, c64);
                const a2 = @min(a1 + r2, c64);
                if (n + 2 > cur.len) return error.InvalidData;
                cur[n] = @intCast(a1);
                cur[n + 1] = @intCast(a2);
                n += 2;
                a0 = a2;
            },
            .v0, .vr1, .vr2, .vr3, .vl1, .vl2, .vl3 => {
                br.skip(me.len);
                const d: i64 = switch (me.mode) {
                    .v0 => 0,
                    .vr1 => 1,
                    .vr2 => 2,
                    .vr3 => 3,
                    .vl1 => -1,
                    .vl2 => -2,
                    else => -3,
                };
                const a1 = b1 + d;
                if (a1 < 0 or a1 > c64 or a1 < a0) return error.InvalidData;
                if (n >= cur.len) return error.InvalidData;
                cur[n] = @intCast(a1);
                n += 1;
                a0 = a1;
                color ^= 1;
                ri = if (ri > 0) ri - 1 else ri + 1;
            },
            .ext, .invalid, .eol => return error.InvalidData,
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// Decodificador de filas G4 (MMR), reutilizable por JBIG2.

pub const G4 = struct {
    gpa: Allocator,
    br: BitReader,
    cols: u32,
    ref: []u32,
    cur: []u32,
    nref: usize,
    done: bool = false,

    pub fn init(gpa: Allocator, data: []const u8, cols: u32) Error!G4 {
        if (cols == 0 or cols > max_g4_columns) return error.InvalidData;
        // cada elemento de cambio gasta al menos un bit: con pocos datos no hace falta más sitio
        const cap = @min(@as(usize, cols), data.len *| 8) + 8;
        const ref = try gpa.alloc(u32, cap);
        errdefer gpa.free(ref);
        const cur = try gpa.alloc(u32, cap);
        @memset(ref, cols);
        return .{ .gpa = gpa, .br = .{ .data = data }, .cols = cols, .ref = ref, .cur = cur, .nref = 0 };
    }

    pub fn deinit(self: *G4) void {
        self.gpa.free(self.ref);
        self.gpa.free(self.cur);
    }

    /// Decodifica una fila en `out` (1 = negro, al menos (cols+7)/8 bytes).
    /// Devuelve false (y deja la fila en blanco) al llegar a EOFB, al final de
    /// los datos o ante datos corruptos; a partir de ahí todas las filas son blancas.
    pub fn row(self: *G4, out: []u8) bool {
        const stride = (self.cols + 7) / 8;
        if (self.done or self.br.atEnd() or self.br.peek(12) == 1) {
            self.done = true;
            @memset(out[0..stride], 0);
            return false;
        }
        const n = line2D(&self.br, self.ref[0 .. self.nref + 3], self.cur[0 .. self.cur.len - 4], self.cols) catch {
            self.done = true;
            @memset(out[0..stride], 0);
            return false;
        };
        fillRow(out[0..stride], self.cur[0..n], self.cols);
        std.mem.swap([]u32, &self.ref, &self.cur);
        self.nref = n;
        @memset(self.ref[n .. n + 4], self.cols);
        return true;
    }

    /// Alinea la lectura al siguiente byte (EncodedByteAlign).
    pub fn alignByte(self: *G4) void {
        self.br.alignByte();
    }

    /// Bytes consumidos (redondeando hacia arriba).
    pub fn consumedBytes(self: *const G4) usize {
        return @min((self.br.pos + 7) / 8, self.br.data.len);
    }

    /// Si lo siguiente es EOFB (dos EOL), lo consume.
    pub fn skipEofb(self: *G4) void {
        if (self.br.peek(24) == 0x001001) self.br.skip(24);
    }
};

// ---------------------------------------------------------------------------
// Grupo 3

/// Si a continuación hay un EOL (>= 11 ceros y un 1, admitiendo relleno), lo salta.
fn skipEol(br: *BitReader) bool {
    const save = br.pos;
    var zeros: usize = 0;
    const end = br.nbits();
    while (br.pos < end) {
        const v = br.peek(16);
        if (v == 0) {
            zeros += 16;
            br.pos += 16;
            continue;
        }
        const lz = @clz(v) - 16;
        zeros += lz;
        br.pos += lz;
        break;
    }
    if (zeros >= 11 and br.pos < end) {
        br.pos += 1; // el 1 final del EOL
        return true;
    }
    br.pos = save;
    return false;
}

/// Busca hacia delante el siguiente EOL (para resincronizar tras una línea dañada).
fn seekEol(br: *BitReader) bool {
    const end = br.nbits();
    while (br.pos + 12 <= end) {
        if (br.peek(12) == 1) {
            br.pos += 12;
            return true;
        }
        br.pos += 1;
    }
    return false;
}

/// Recorre los datos CCITT (sin reservar la imagen) y devuelve cuántos bytes consume el flujo
/// (para localizar el final real de una imagen en línea `/F /CCF` que contiene `" EI "` dentro).
pub fn scanEnd(gpa: Allocator, data: []const u8, p: Params) ?usize {
    const max_scan_columns: u32 = 65536;
    const max_scan_rows: usize = 65536;
    const cols = p.columns;
    if (cols == 0 or cols > max_scan_columns) return null;
    const max_rows: usize = if (p.rows > 0) @min(@as(usize, p.rows), max_scan_rows) else @min(data.len * 8 + 1, max_scan_rows);
    const cap = @as(usize, cols) + 8;
    var ref = gpa.alloc(u32, cap) catch return null;
    defer gpa.free(ref);
    var cur = gpa.alloc(u32, cap) catch return null;
    defer gpa.free(cur);
    @memset(ref, cols);
    var nref: usize = 0;

    var br = BitReader{ .data = data };
    var rows: usize = 0;
    while (rows < max_rows) {
        var two_d = false;
        if (p.k < 0) {
            if (p.encoded_byte_align) br.alignByte();
            if (br.atEnd()) break;
            if (br.peek(12) == 1) {
                br.skip(12);
                if (br.peek(12) == 1) br.skip(12); // EOFB (2 × EOL)
                break;
            }
            two_d = true;
        } else {
            if (p.encoded_byte_align and !p.end_of_line) br.alignByte();
            var eol = skipEol(&br);
            if (!eol and p.encoded_byte_align) {
                br.alignByte();
                eol = skipEol(&br);
            }
            if (br.atEnd()) break;
            if (p.k > 0) {
                // EOL + EOL sin bit de etiqueta, o RTC estándar ITU-T T.4 (EOL+1 repetido).
                if (eol and br.peek(12) == 1) {
                    br.skip(12);
                    break;
                }
                two_d = br.bit() == 0;
                if (eol and skipEol(&br)) {
                    if (!br.atEnd()) _ = br.bit();
                    break;
                }
            } else if (eol and skipEol(&br)) break;
            if (br.atEnd()) break;
        }
        const res = if (two_d)
            line2D(&br, ref[0 .. nref + 3], cur[0 .. cap - 4], cols)
        else
            line1D(&br, cur[0 .. cap - 4], cols);
        if (res) |n| {
            std.mem.swap([]u32, &ref, &cur);
            nref = n;
            @memset(ref[n .. n + 4], cols);
            rows += 1;
        } else |_| {
            if (p.k < 0) break;
            rows += 1;
            if (!seekEol(&br)) break;
            br.pos -= 12;
        }
    }
    if (rows == 0) return null;
    if (p.end_of_block) {
        if (p.k < 0) {
            if (p.encoded_byte_align) br.alignByte();
            if (br.peek(12) == 1) {
                br.skip(12);
                if (br.peek(12) == 1) br.skip(12);
            }
        } else {
            // Saltar posible RTC (secuencia de EOLs al final)
            var eols: usize = 0;
            while (eols < 6 and skipEol(&br)) : (eols += 1) {
                if (p.k > 0 and !br.atEnd()) _ = br.bit();
            }
        }
    }
    return @min((br.pos + 7) / 8, data.len);
}

// ---------------------------------------------------------------------------
// Entrada principal

pub fn decode(gpa: Allocator, data: []const u8, p: Params) Error![]u8 {
    const cols = p.columns;
    if (cols == 0 or cols > max_columns) return error.InvalidData;
    const stride: usize = (@as(usize, cols) + 7) / 8;
    // Cada fila consume al menos un bit: tope de filas cuando Rows es desconocido.
    const max_rows: usize = @min(max_output / stride, if (p.rows > 0) @as(usize, p.rows) else data.len * 8 + 1);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (p.rows > 0) {
        if (@as(usize, p.rows) > max_output / stride) return error.TooLarge;
        // Reserva limitada: con datos corruptos no se reserva de golpe una barbaridad.
        try out.ensureTotalCapacityPrecise(gpa, @min(stride * p.rows, 16 << 20));
    }

    const cap = @as(usize, cols) + 8;
    var ref = try gpa.alloc(u32, cap);
    defer gpa.free(ref);
    var cur = try gpa.alloc(u32, cap);
    defer gpa.free(cur);
    @memset(ref, cols);
    var nref: usize = 0;

    var br = BitReader{ .data = data };
    var rows: usize = 0;
    var damaged: u32 = 0;
    var last_ok: ?usize = null; // índice de la última fila buena (para repetirla si hay daños)

    while (rows < max_rows) {
        var two_d = false;
        if (p.k < 0) {
            if (p.encoded_byte_align) br.alignByte();
            if (br.atEnd()) break;
            if (br.peek(12) == 1) break; // EOFB
            two_d = true;
        } else {
            if (p.encoded_byte_align and !p.end_of_line) br.alignByte();
            var eol = skipEol(&br);
            if (!eol and p.encoded_byte_align) {
                br.alignByte();
                eol = skipEol(&br);
            }
            if (br.atEnd()) break;
            if (p.k > 0) {
                two_d = br.bit() == 0;
                // RTC: EOL+1 repetido
                if (eol and skipEol(&br)) break;
            } else if (eol and skipEol(&br)) break; // RTC
            if (br.atEnd()) break;
        }

        const res = if (two_d)
            line2D(&br, ref[0 .. nref + 3], cur[0 .. cap - 4], cols)
        else
            line1D(&br, cur[0 .. cap - 4], cols);

        const row_start = out.items.len;
        try out.appendNTimes(gpa, 0, stride);
        const rowbuf = out.items[row_start..][0..stride];
        if (res) |n| {
            fillRow(rowbuf, cur[0..n], cols);
            std.mem.swap([]u32, &ref, &cur);
            nref = n;
            @memset(ref[n .. n + 4], cols);
            last_ok = row_start;
            rows += 1;
        } else |_| {
            // Línea dañada: solo podemos resincronizar en grupo 3 con EOL.
            // (DamagedRowsBeforeError se interpreta con tolerancia: se resincroniza siempre que se pueda)
            if (p.k < 0) {
                out.shrinkRetainingCapacity(row_start);
                break;
            }
            damaged += 1;
            if (last_ok) |lo| @memcpy(rowbuf, out.items[lo..][0..stride]);
            rows += 1;
            // la línea de referencia se queda como estaba (la fila repetida)
            if (!seekEol(&br)) break;
            br.pos -= 12; // dejar el EOL para la siguiente vuelta
        }
    }

    // Filas que falten (Rows conocido): en blanco.
    if (p.rows > 0) {
        const want = stride * @as(usize, p.rows);
        if (out.items.len < want) try out.appendNTimes(gpa, 0, want - out.items.len);
        out.shrinkRetainingCapacity(want);
    }
    if (!p.black_is_1) {
        for (out.items) |*b| b.* = ~b.*;
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Pruebas

test "tablas sin solapes y tramos básicos" {
    // blanco 2 (0111), negro 3 (10), blanco 64+0 (11011 00110101)
    const data = [_]u8{ 0b0111_10_11, 0b011_00110, 0b101_00000 };
    var br = BitReader{ .data = &data };
    try std.testing.expectEqual(@as(u32, 2), try readRun(&br, 0));
    try std.testing.expectEqual(@as(u32, 3), try readRun(&br, 1));
    try std.testing.expectEqual(@as(u32, 64), try readRun(&br, 0));
}

test "setRun" {
    var row = [_]u8{0} ** 4;
    setRun(&row, 3, 5);
    try std.testing.expectEqual(@as(u8, 0b00011000), row[0]);
    setRun(&row, 6, 20);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0b00011011, 0xff, 0xf0, 0 }, &row);
}

test "G4 trivial: líneas blancas con V0" {
    // columna 8; dos filas blancas: cada una es un V0 (b1 = 8 = columnas). Luego EOFB.
    const data = [_]u8{ 0b11_000000, 0b00000100, 0b00000000, 0b01000000 };
    const out = try decode(std.testing.allocator, &data, .{ .k = -1, .columns = 8 });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0xff }, out);
}

fn expectDecode(data: []const u8, p: Params, want: []const u8) !void {
    const out = try decode(std.testing.allocator, data, p);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(want.len, out.len);
    const stride = (p.columns + 7) / 8;
    const rem = p.columns & 7;
    const last: u8 = if (rem == 0) 0xff else @truncate(@as(u16, 0xff00) >> @intCast(rem));
    for (out, want, 0..) |o, w, i| {
        const m: u8 = if (i % stride == stride - 1) last else 0xff;
        try std.testing.expectEqual(w & m, o & m);
    }
}

// Imagen sintética codificada con libtiff (a través de PIL): los bits 1 de PIL salen
// como tramos negros, que el filtro devuelve como 0.
test "libtiff G4" {
    try expectDecode("\x30\xcc\x33\x0c\xc3\x84\x82\x41\x20\x91\x71\x50\x41\x04\x10\x41\x04\x11\xbe\x12\x09\x04\x82\x44\x29\xac\x44\x44\xbf\x64\xdc\x9b\x93\x70\x45\xc5\x41\x20\x90\x48\x24\x7f\xa0\x90\x48\x24\x11\x0a\x6b\x08\x20\x82\x08\x20\x82\x27\x30\x01\x00\x10", .{ .k = -1, .columns = 37, .rows = 9, .end_of_line = false, .encoded_byte_align = false }, "\xe1\xc3\x87\x0f\xf8\x83\x06\x0c\x18\x00\x0c\x18\x30\x63\xf8\x38\x70\xe1\xc0\x00\x00\x00\x00\x03\xf8\x83\x06\x0c\x18\x00\x0e\x1c\x38\x73\xf8\x18\x30\x60\xc0\x00\x60\xc1\x83\x07\xf8");
}

test "libtiff G3 2-D con EOL" {
    try expectDecode("\x00\x1c\x38\x70\xe1\xd0\x00\x41\x20\x90\x48\x24\x5c\x50\x01\x9a\xb7\x37\x37\x37\xbc\x00\x50\x90\x48\x24\x12\x21\x4d\x40\x06\x6a\x0d\x1e\x00\x26\x4d\xc9\xb9\x37\x04\x5c\x50\x01\x9a\xb8\x70\xe1\xc7\xe0\x02\xa0\x90\x48\x24\x11\x0a\x6a\x00\x33\x54\xe6\xe6\xe6\xe7\x30", .{ .k = 1, .columns = 37, .rows = 9, .end_of_line = true, .encoded_byte_align = false }, "\xe1\xc3\x87\x0f\xf8\x83\x06\x0c\x18\x00\x0c\x18\x30\x63\xf8\x38\x70\xe1\xc0\x00\x00\x00\x00\x03\xf8\x83\x06\x0c\x18\x00\x0e\x1c\x38\x73\xf8\x18\x30\x60\xc0\x00\x60\xc1\x83\x07\xf8");
}

test "libtiff G3 1-D con EOL alineados" {
    try expectDecode("\x00\x01\x87\x0e\x1c\x3a\x00\x01\x1c\xdc\xdc\xdc\xdc\x50\x01\x35\x6e\x6e\x6e\x6f\x78\x00\x01\x35\xe1\xc3\x87\x01\x40\x01\x35\x06\x8f\x00\x01\x1c\xdc\xdc\xdc\xdc\x50\x01\x35\x70\xe1\xc3\x8f\xc0\x01\x35\x9c\xdc\xdc\xdc\x28\x00\x01\x35\x4e\x6e\x6e\x6e\x73", .{ .k = 0, .columns = 37, .rows = 9, .end_of_line = true, .encoded_byte_align = true }, "\xe1\xc3\x87\x0f\xf8\x83\x06\x0c\x18\x00\x0c\x18\x30\x63\xf8\x38\x70\xe1\xc0\x00\x00\x00\x00\x03\xf8\x83\x06\x0c\x18\x00\x0e\x1c\x38\x73\xf8\x18\x30\x60\xc0\x00\x60\xc1\x83\x07\xf8");
}

test "datos basura no revientan" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    var buf: [2000]u8 = undefined;
    var it: usize = 0;
    while (it < 200) : (it += 1) {
        r.bytes(&buf);
        const k: i32 = @as(i32, @intCast(it % 3)) - 1;
        const out = decode(std.testing.allocator, buf[0 .. it * 9 % 2000], .{ .k = k, .columns = 1 + @as(u32, @intCast(it * 37 % 3000)), .end_of_line = it % 2 == 0, .encoded_byte_align = it % 5 == 0 }) catch continue;
        std.testing.allocator.free(out);
    }
}

test "G4: fila más ancha que el tope del filtro de fax" {
    const gpa = std.testing.allocator;
    const cols: u32 = 2_200_000;
    // horizontal: 800 composiciones de 2560 blancos + 0, y 5 negros; lo demás, blanco (V0)
    var bits: std.ArrayList(u8) = .empty;
    defer bits.deinit(gpa);
    var n: usize = 0;
    const put = struct {
        fn f(g: Allocator, b: *std.ArrayList(u8), k: *usize, len: u4, v: u16) !void {
            var i: u4 = len;
            while (i > 0) {
                i -= 1;
                if (k.* % 8 == 0) try b.append(g, 0);
                b.items[k.* / 8] |= @as(u8, @intCast((v >> i) & 1)) << @intCast(7 - k.* % 8);
                k.* += 1;
            }
        }
    }.f;
    try put(gpa, &bits, &n, 3, 0b001);
    for (0..800) |_| try put(gpa, &bits, &n, 12, 0b000000011111);
    try put(gpa, &bits, &n, 8, 0b00110101);
    try put(gpa, &bits, &n, 4, 0b0011);
    try put(gpa, &bits, &n, 1, 1);
    var g4 = try G4.init(gpa, bits.items, cols);
    defer g4.deinit();
    const out = try gpa.alloc(u8, (cols + 7) / 8);
    defer gpa.free(out);
    try std.testing.expect(g4.row(out));
    try std.testing.expectEqual(@as(u8, 0xf8), out[2560 * 800 / 8]);
    try std.testing.expect(std.mem.allEqual(u8, out[0 .. 2560 * 800 / 8], 0));
    try std.testing.expect(std.mem.allEqual(u8, out[2560 * 800 / 8 + 1 ..], 0));
}

test "scanEnd: G3 2-D (K>0) consume RTC completo y rechaza columnas excesivas" {
    const gpa = std.testing.allocator;
    // Columnas desmesuradas (DoS) se rechazan sin reservar 8 MiB
    try std.testing.expectEqual(@as(?usize, null), scanEnd(gpa, "\x00\x01", .{ .k = -1, .columns = 1_000_000, .rows = 1 }));

    // 1 fila 1-D (EOL + tag=1 + blanco 8 = 10011) seguida de RTC (6 × EOL+1) + " EI " basura
    var bits: std.ArrayList(u8) = .empty;
    defer bits.deinit(gpa);
    var n: usize = 0;
    const put = struct {
        fn f(g: Allocator, b: *std.ArrayList(u8), k: *usize, len: u4, v: u16) !void {
            var i: u4 = len;
            while (i > 0) {
                i -= 1;
                if (k.* % 8 == 0) try b.append(g, 0);
                b.items[k.* / 8] |= @as(u8, @intCast((v >> i) & 1)) << @intCast(7 - k.* % 8);
                k.* += 1;
            }
        }
    }.f;
    // EOL + 1 (1D) + 8 blancos (10011)
    try put(gpa, &bits, &n, 12, 0b000000000001);
    try put(gpa, &bits, &n, 1, 1);
    try put(gpa, &bits, &n, 5, 0b10011);
    // RTC: 6 × (EOL + 1)
    for (0..6) |_| {
        try put(gpa, &bits, &n, 12, 0b000000000001);
        try put(gpa, &bits, &n, 1, 1);
    }
    const expected_bytes = (n + 7) / 8;
    try bits.appendSlice(gpa, " EI extra");
    const got = scanEnd(gpa, bits.items, .{ .k = 2, .columns = 8, .rows = 0, .end_of_line = true, .end_of_block = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected_bytes, got);
}
