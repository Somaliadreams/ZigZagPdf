//! Inflate (RFC 1951) propio, sin zlib.
//!
//! - Tablas de Huffman de búsqueda directa (11 bits para literales/longitudes, 8 para distancias)
//!   con subtablas. En la raíz de literales, si dos códigos de literal caben juntos en los 11 bits,
//!   la entrada lleva los dos: una consulta, dos bytes.
//! - Buffer de bits de 64 bits con recarga sin ramas (lee 8 bytes y avanza por bytes enteros).
//! - Bucle rápido sin comprobaciones de límites mientras sobra entrada y salida (hasta 4 entradas
//!   de literal por recarga, la siguiente consulta adelantada); bucle lento, símbolo a símbolo,
//!   cerca de los finales.
//! - Copias de coincidencias por vectores de 16/32 bytes; las distancias cortas (solapadas), con
//!   un patrón repetido en un vector.
//! - Reanudable: se detiene cuando el buffer de salida se llena, al final de un bloque o al llegar
//!   a una posición de bit concreta (lo usa el inflate paralelo).
//! - Genérico en el tipo de salida: u8 normalmente; u16 para la descompresión especulativa, donde
//!   la ventana de 32 KiB anterior al trozo es desconocida y se representa con marcadores >= 256.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    Truncated,
    BadBlockType,
    BadStoredLen,
    BadCodeLengths,
    BadSymbol,
    BadDistance,
    BadZlibHeader,
    OutOfMemory,
};

pub const LIT_ROOT = 11;
pub const DIST_ROOT = 9;
const LIT_TABLE_SIZE = 2400; // ENOUGH(286 símbolos, raíz 11, máx 15) = 2342
const DIST_TABLE_SIZE = 600; // ENOUGH(30, raíz 9, máx 15) = 592

// Entrada de tabla (u32):
//   bits 0..7   bits a consumir en total, exactos: código + extra (longitud/distancia), los dos
//               códigos de un par de literales, o los de la raíz en un puntero a subtabla. El
//               desplazamiento y la cuenta de bits salen tal cual de la entrada.
//   bits 8..11  longitud del código solo (literal: la del primero; subtabla: sus bits de índice);
//               los bits extra son los que van de aquí al total
//   bit 13      par de literales
//   bit 14      excepcional: subtabla (valor >= tamaño de la raíz), fin de bloque (valor 0) o
//               símbolo inválido (valor 1)
//   bit 15      literal (uno o dos)
//   bits 16..31 valor: literal(es) (lit1 | lit2 << 8), base, o desplazamiento de la subtabla
const LITF: u32 = 0x8000;
const EXCF: u32 = 0x4000;
const PAIRF: u32 = 0x2000;
const V_EOB: u32 = 0;
const V_BAD: u32 = 1;

inline fn mk(total: u32, code: u32, value: u32) u32 {
    return total | (code << 8) | (value << 16);
}
/// Bits a consumir en total.
inline fn eBits(e: u32) u6 {
    return @truncate(e);
}
/// Longitud del código solo (sin los bits extra).
inline fn eCode(e: u32) u6 {
    return @truncate((e >> 8) & 15);
}
inline fn eVal(e: u32) u32 {
    return e >> 16;
}
inline fn lowMask(n: u6) u64 {
    return (@as(u64, 1) << n) - 1;
}
/// Base + bits extra de una entrada de longitud o distancia, con los bits de cabeza `bb`: los
/// bits del total menos los del código (sin campos aparte: máscara y desplazamiento directos).
inline fn extraVal(e: u32, bb: u64) u32 {
    const x: u32 = @truncate((bb & lowMask(eBits(e))) >> @as(u6, @truncate(e >> 8)));
    return eVal(e) + x;
}

const len_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const len_extra = [29]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const dist_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const dist_extra = [30]u8{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

const BAD_ENTRY: u32 = mk(1, 1, V_BAD) | EXCF;

/// Entradas de cada símbolo de literal/longitud con su código de `n` bits (la base y los bits
/// extra precalculados en comptime: construir la tabla es solo copiar).
const lit_sym_entry: [288]u32 = blk: {
    var t: [288]u32 = undefined;
    for (0..288) |s| {
        t[s] = if (s < 256)
            mk(0, 0, s) | LITF
        else if (s == 256)
            mk(0, 0, V_EOB) | EXCF
        else if (s <= 285)
            mk(len_extra[s - 257], 0, len_base[s - 257])
        else
            mk(0, 0, V_BAD) | EXCF;
    }
    break :blk t;
};
const dist_sym_entry: [32]u32 = blk: {
    var t: [32]u32 = undefined;
    for (0..32) |s| {
        t[s] = if (s < 30) mk(dist_extra[s], 0, dist_base[s]) else mk(0, 0, V_BAD) | EXCF;
    }
    break :blk t;
};

/// Entrada del símbolo `sym` con un código de `n` bits (n suma al total y va en su campo).
inline fn symEntry(comptime isLit: bool, sym: usize, n: u32) u32 {
    const base = if (isLit) lit_sym_entry[sym] else dist_sym_entry[sym];
    return base + n + (n << 8);
}

/// Inversión de 8 bits por tabla (en x86 no hay instrucción para invertir bits).
const rev8: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (0..256) |i| t[i] = @bitReverse(@as(u8, i));
    break :blk t;
};

/// Los `len` bits bajos de `code` (< 2^15) invertidos.
inline fn reverseBits(code: u32, len: u32) u32 {
    if (builtin.cpu.arch == .aarch64) {
        return @bitReverse(@as(u32, code)) >> @intCast(32 - len);
    }
    const r16 = (@as(u32, rev8[code & 0xFF]) << 8) | rev8[(code >> 8) & 0xFF];
    return r16 >> @intCast(16 - len);
}

/// Construye una tabla de decodificación canónica. Los árboles incompletos solo se admiten con un
/// único código de longitud 1 (como zlib); los vacíos dan una tabla donde todo es inválido.
fn buildTable(table: []u32, lens: []const u8, root: u32, comptime isLit: bool) Error!void {
    // dos contadores alternos: los incrementos seguidos del mismo no esperan unos a otros
    var cnt2 = [_][16]u16{[_]u16{0} ** 16} ** 2;
    {
        var i: usize = 0;
        while (i + 2 <= lens.len) : (i += 2) {
            cnt2[0][lens[i] & 15] += 1;
            cnt2[1][lens[i + 1] & 15] += 1;
        }
        if (i < lens.len) cnt2[0][lens[i] & 15] += 1;
    }
    var count: [16]u16 = undefined;
    for (0..16) |k| count[k] = cnt2[0][k] + cnt2[1][k];
    count[0] = 0;
    var max_len: u32 = 15;
    while (max_len > 0 and count[max_len] == 0) max_len -= 1;
    const root_size: u32 = @as(u32, 1) << @intCast(root);
    if (max_len == 0) {
        // Ningún código: cualquier uso es un error.
        @memset(table[0..root_size], BAD_ENTRY);
        return;
    }
    var min_len: u32 = 1;
    while (count[min_len] == 0) min_len += 1;
    var left: i32 = 1;
    var l: u32 = 1;
    while (l <= 15) : (l += 1) {
        left <<= 1;
        left -= count[l];
        if (left < 0) return Error.BadCodeLengths;
    }
    // Incompleto: solo se admite un único código de longitud 1 (como zlib).
    if (left > 0 and max_len != 1) return Error.BadCodeLengths;
    // orden canónico (longitud, símbolo) sin saltos: los de longitud 0 van a un rincón aparte
    var offs = [_]u16{0} ** 16;
    offs[0] = 320;
    l = 1;
    while (l < 15) : (l += 1) offs[l + 1] = offs[l] + count[l];
    var sorted: [640]u16 = undefined;
    for (lens, 0..) |ln, s| {
        sorted[offs[ln & 15]] = @intCast(s);
        offs[ln & 15] += 1;
    }
    // Raíz por duplicación: los códigos de longitud l se escriben una vez en una tabla de 2^l
    // entradas, que luego se duplica (copia por bloques) hasta 2^root; cada código acaba en
    // todas las posiciones rev + k·2^l sin escrituras sueltas.
    var revs: [320]u16 = undefined;
    var code: u32 = 0;
    var idx: usize = 0;
    l = min_len;
    const lim = @min(max_len, root);
    var size: u32 = @as(u32, 1) << @intCast(@min(min_len, root));
    // huecos: solo en un árbol incompleto (un único código de longitud 1)
    @memset(table[0..size], BAD_ENTRY);
    while (true) {
        var k: u32 = 0;
        while (k < count[l]) : (k += 1) {
            const rev = reverseBits(code, l);
            revs[idx] = @intCast(rev);
            table[rev] = symEntry(isLit, sorted[idx], l);
            idx += 1;
            code += 1;
        }
        if (l >= lim) break;
        code <<= 1;
        l += 1;
        @memcpy(table[size .. 2 * size], table[0..size]);
        size *= 2;
    }
    while (size < root_size) : (size *= 2) @memcpy(table[size .. 2 * size], table[0..size]);
    if (isLit) pairUp(table[0..root_size], root, &count, &sorted, &revs);
    if (max_len > root) {
        code <<= 1;
        l = root + 1;
        var next_free: u32 = root_size;
        var cur_prefix: u32 = 0xFFFF_FFFF;
        var cur_sub: u32 = 0;
        var cur_sub_bits: u32 = 0;
        var remaining = count;
        while (l <= max_len) : (l += 1) {
            var k: u32 = 0;
            while (k < count[l]) : (k += 1) {
                const sym = sorted[idx];
                idx += 1;
                const rev = reverseBits(code, l);
                const prefix = rev & (root_size - 1);
                if (prefix != cur_prefix) {
                    // Tamaño de la subtabla: lo justo para los códigos que quedan con este prefijo.
                    var curr: u32 = l - root;
                    var lft: i32 = @as(i32, 1) << @intCast(curr);
                    while (curr + root < max_len) {
                        lft -= remaining[curr + root];
                        if (lft <= 0) break;
                        curr += 1;
                        lft <<= 1;
                    }
                    const sz = @as(u32, 1) << @intCast(curr);
                    if (next_free + sz > table.len) return Error.BadCodeLengths;
                    @memset(table[next_free .. next_free + sz], BAD_ENTRY);
                    table[prefix] = mk(root, curr, next_free) | EXCF;
                    cur_prefix = prefix;
                    cur_sub = next_free;
                    cur_sub_bits = curr;
                    next_free += sz;
                }
                const sub_len = l - root;
                const e = symEntry(isLit, sym, sub_len);
                var j: u32 = rev >> @intCast(root);
                const sub_size = @as(u32, 1) << @intCast(cur_sub_bits);
                while (j < sub_size) : (j += @as(u32, 1) << @intCast(sub_len)) table[cur_sub + j] = e;
                remaining[l] -= 1;
                code += 1;
            }
            code <<= 1;
        }
    }
}

/// Funde en la raíz dos literales seguidos cuando sus códigos caben juntos. Por cada literal de
/// código corto (l bits, en `rev`) se recorren las 2^(root-l) continuaciones: la de bits j es la
/// entrada t[j]. Si t[j] ya es un par, su primer literal se recupera de sus campos (código y byte
/// bajo del valor), así que el orden da igual. Sin saltos en el bucle interior.
fn pairUp(t: []u32, root: u32, count: *const [16]u16, sorted: *const [640]u16, revs: *const [320]u16) void {
    // longitud mínima de un literal: el primer símbolo de cada longitud es el menor
    var min_lit: u32 = 1;
    var first: usize = 0;
    while (min_lit < root) : (min_lit += 1) {
        if (count[min_lit] != 0 and sorted[first] < 256) break;
        first += count[min_lit];
    }
    if (2 * min_lit > root) return;
    var idx: usize = 0;
    var l: u32 = 1;
    while (l + min_lit <= root) : (l += 1) {
        const n = @as(u32, 1) << @intCast(root - l);
        var k: u32 = 0;
        while (k < count[l]) : (k += 1) {
            const sym = sorted[idx];
            const rev = revs[idx];
            idx += 1;
            if (sym >= 256) continue;
            const single = mk(l, l, @as(u32, sym)) | LITF;
            const pre = (l << 8) | (@as(u32, sym) << 16) | LITF | PAIRF;
            var j: u32 = 0;
            while (j < n) : (j += 1) {
                const e2 = t[j];
                const c2 = (e2 >> 8) & 15;
                const pair = pre | (l + c2) | ((e2 & 0xFF_0000) << 8);
                const ok = (e2 & LITF != 0) and (l + c2 <= root);
                t[rev | (j << @intCast(l))] = if (ok) pair else single;
            }
        }
    }
}

/// Recarga sin ramas del camino rápido: 8 bytes leídos, avance por bytes enteros; deja entre 56
/// y 63 bits. Solo los 6 bits bajos de `bc` cuentan.
inline fn fastRefill(in: []const u8, ip: *usize, bb: *u64, bc: *u64) void {
    bb.* |= std.mem.readInt(u64, in[ip.*..][0..8], .little) << @as(u6, @truncate(bc.*));
    ip.* += 7 - ((bc.* >> 3) & 7);
    bc.* |= 56;
}
/// Consume los bits de una entrada (sus 6 bits bajos).
inline fn consume(bb: *u64, bc: *u64, e: u32) void {
    bb.* >>= @as(u6, @truncate(e));
    bc.* -%= e;
}

pub const Status = enum { done, out_full, block_end, stop_reached };

pub const Tables = struct {
    lit: [LIT_TABLE_SIZE]u32 = undefined,
    dist: [DIST_TABLE_SIZE]u32 = undefined,
};

/// Tablas del bloque fijo, construidas en comptime: nada que inicializar al vuelo.
const fixed_tables: Tables = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: Tables = .{};
    var lens: [288]u8 = undefined;
    for (0..144) |i| lens[i] = 8;
    for (144..256) |i| lens[i] = 9;
    for (256..280) |i| lens[i] = 7;
    for (280..288) |i| lens[i] = 8;
    buildTable(&t.lit, &lens, LIT_ROOT, true) catch unreachable;
    var dl: [32]u8 = undefined;
    @memset(&dl, 5);
    buildTable(&t.dist, &dl, DIST_ROOT, false) catch unreachable;
    break :blk t;
};

/// Estado del descompresor. `T` es el tipo de la salida (u8 o u16).
pub fn Inflater(comptime T: type) type {
    return struct {
        const Self = @This();

        in: []const u8,
        pos: usize = 0, // próximo byte a cargar
        bitbuf: u64 = 0,
        bitcnt: u32 = 0,
        overrun: u32 = 0, // bytes "leídos" más allá del final (ceros)
        state: enum { header, stored, huffman, done } = .header,
        final: bool = false,
        stored_left: u32 = 0,
        tables: Tables = .{},
        use_fixed: bool = false,
        /// Si `run` da error: hasta dónde es buena la salida.
        valid: usize = 0,
        /// Límite inferior para las distancias: la salida válida empieza en out[0] (con ventana
        /// de marcadores incluida si la hay).
        pub fn init(in: []const u8) Self {
            return .{ .in = in };
        }

        /// El mismo descompresor (mismo punto del flujo, también a mitad de bloque) con otro tipo
        /// de salida: entre llamadas a `run` no queda ninguna copia a medias.
        pub fn retype(self: *const Self, comptime U: type) Inflater(U) {
            var r = Inflater(U).init(self.in);
            r.pos = self.pos;
            r.bitbuf = self.bitbuf;
            r.bitcnt = self.bitcnt;
            r.overrun = self.overrun;
            r.state = @enumFromInt(@intFromEnum(self.state));
            r.final = self.final;
            r.stored_left = self.stored_left;
            // las tablas del bloque fijo no se copian: están en la constante
            if (!self.use_fixed or self.state != .huffman) r.tables = self.tables;
            r.use_fixed = self.use_fixed;
            return r;
        }

        /// Posición actual en bits desde el principio de `in`. `pos` cuenta también los bytes
        /// virtuales del final (overrun), que siguen en el buffer de bits sin consumir: restarlos
        /// aparte (como antes) daba una posición de menos o se desbordaba cerca del final.
        pub fn bitPos(self: *const Self) u64 {
            return @as(u64, self.pos) * 8 - self.bitcnt;
        }

        /// Coloca el lector en una posición de bit arbitraria (al principio de un bloque).
        pub fn seekBit(self: *Self, bit: u64) void {
            self.pos = @intCast(bit >> 3);
            self.bitbuf = 0;
            self.bitcnt = 0;
            self.overrun = 0;
            self.state = .header;
            self.final = false;
            const r: u6 = @intCast(bit & 7);
            if (r != 0) {
                self.refillSlow();
                self.drop(r);
            }
        }

        inline fn refillFast(self: *Self) void {
            const w = std.mem.readInt(u64, self.in[self.pos..][0..8], .little);
            self.bitbuf |= w << @intCast(self.bitcnt);
            const add = (63 - self.bitcnt) >> 3;
            self.pos += add;
            self.bitcnt += add * 8;
        }

        fn refillSlow(self: *Self) void {
            while (self.bitcnt <= 56) {
                var b: u64 = 0;
                if (self.pos < self.in.len) {
                    b = self.in[self.pos];
                } else {
                    self.overrun += 1;
                }
                self.pos += 1;
                self.bitbuf |= b << @intCast(self.bitcnt);
                self.bitcnt += 8;
            }
        }

        inline fn refill(self: *Self) void {
            if (self.pos + 8 <= self.in.len) self.refillFast() else self.refillSlow();
        }

        inline fn peek(self: *const Self, n: u6) u64 {
            return self.bitbuf & ((@as(u64, 1) << n) - 1);
        }
        inline fn drop(self: *Self, n: u6) void {
            self.bitbuf >>= n;
            self.bitcnt -= n;
        }
        inline fn take(self: *Self, n: u6) u32 {
            const v: u32 = @intCast(self.peek(n));
            self.drop(n);
            return v;
        }

        fn checkOverrun(self: *const Self) Error!void {
            // Se permiten unos pocos bytes de relleno virtual al final (el último símbolo puede
            // pedir más bits de los que existen al hacer la búsqueda en la tabla).
            if (self.overrun > 0 and self.bitcnt < self.overrun * 8) return Error.Truncated;
        }

        fn readHeader(self: *Self) Error!void {
            self.refill();
            self.final = self.take(1) == 1;
            const bt = self.take(2);
            switch (bt) {
                0 => {
                    // Bloque sin comprimir: alinear a byte.
                    const r: u6 = @intCast(self.bitcnt & 7);
                    self.drop(r);
                    self.refill();
                    const len = self.take(16);
                    const nlen = self.take(16);
                    if ((len ^ 0xFFFF) != nlen) return Error.BadStoredLen;
                    self.stored_left = len;
                    self.state = .stored;
                },
                1 => {
                    self.use_fixed = true;
                    self.state = .huffman;
                },
                2 => {
                    try self.readDynamic();
                    self.use_fixed = false;
                    self.state = .huffman;
                },
                else => return Error.BadBlockType,
            }
            try self.checkOverrun();
        }

        fn readDynamic(self: *Self) Error!void {
            self.refill();
            const hlit = self.take(5) + 257;
            const hdist = self.take(5) + 1;
            const hclen = self.take(4) + 4;
            if (hlit > 286 or hdist > 30) return Error.BadCodeLengths;
            const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
            var cl_lens = [_]u8{0} ** 19;
            var i: u32 = 0;
            while (i < hclen) : (i += 1) {
                if (self.bitcnt < 3) self.refill();
                cl_lens[order[i]] = @intCast(self.take(3));
            }
            // Tabla de 7 bits para las longitudes de código (completa o error).
            var cl_table: [128]u32 = undefined;
            try buildClTable(&cl_table, &cl_lens);
            // por puntero: indexar el arreglo local con un índice variable lo copiaba entero en
            // cada vuelta
            const clt: *const [128]u32 = &cl_table;
            // Cada símbolo da (valor, repeticiones) sin saltos y se escribe en bloques de 16
            // (margen al final del buffer); solo las tiradas largas del símbolo 18 dan más vueltas.
            var lens: [320 + 32]u8 = undefined;
            const total = hlit + hdist;
            i = 0;
            var prev: u8 = 0;
            while (i < total) {
                if (self.bitcnt < 14) self.refill();
                const e = clt[@intCast(self.peek(7))];
                if (e == 0) return Error.BadCodeLengths;
                const n: u6 = @truncate(e & 7);
                const x: u6 = @truncate((e >> 3) & 7);
                const rep: u32 = ((e >> 8) & 0xFF) + @as(u32, @truncate((self.bitbuf >> n) & lowMask(x)));
                self.drop(n + x);
                if (e & CL_PREV != 0 and i == 0) return Error.BadCodeLengths;
                const val: u8 = if (e & CL_PREV != 0) prev else @truncate(e >> 16);
                if (i + rep > total) return Error.BadCodeLengths;
                const v16: @Vector(16, u8) = @splat(val);
                lens[i..][0..16].* = v16;
                var k: u32 = 16;
                while (k < rep) : (k += 16) lens[i + k ..][0..16].* = v16;
                i += rep;
                prev = val;
            }
            try self.checkOverrun();
            if (lens[256] == 0) return Error.BadCodeLengths; // sin fin de bloque
            // Comprobar antes los códigos de distancia (<=30 símbolos, sin pairUp): en cabeceras
            // falsas de pinflate.findStart rechaza rápido sin construir la tabla de literales.
            try buildTable(&self.tables.dist, lens[hlit..total], DIST_ROOT, false);
            try buildTable(&self.tables.lit, lens[0..hlit], LIT_ROOT, true);
        }

        /// Decodifica en out[o..]. out[0..o] es el historial (incluida la ventana si la hay).
        /// `stop_bit`: si se llega a un inicio de bloque exactamente en ese bit, se para con
        /// .stop_reached; si se pasa de él, sigue (el llamador lo detecta con bitPos()).
        /// `one_block`: devuelve .block_end al terminar cada bloque.
        pub fn run(self: *Self, out: []T, o_in: usize, stop_bit: ?u64, one_block: bool) Error!struct { o: usize, status: Status } {
            var o = o_in;
            self.valid = 0;
            errdefer self.valid = @max(self.valid, o);
            while (true) {
                switch (self.state) {
                    .done => return .{ .o = o, .status = .done },
                    .header => {
                        if (stop_bit) |sb| {
                            if (self.bitPos() == sb) return .{ .o = o, .status = .stop_reached };
                        }
                        try self.readHeader();
                    },
                    .stored => {
                        // Volcar bits del buffer y luego bytes directos.
                        while (self.stored_left > 0) {
                            if (o >= out.len) return .{ .o = o, .status = .out_full };
                            if (self.bitcnt >= 8) {
                                out[o] = @intCast(self.take(8));
                                o += 1;
                                self.stored_left -= 1;
                                continue;
                            }
                            // buffer de bits vacío (alineado): copia directa
                            std.debug.assert(self.bitcnt == 0);
                            self.bitbuf = 0;
                            const avail = self.in.len -| self.pos;
                            if (avail == 0) return Error.Truncated;
                            const n = @min(@min(avail, self.stored_left), out.len - o);
                            if (T == u8) {
                                @memcpy(out[o..][0..n], self.in[self.pos..][0..n]);
                            } else {
                                for (self.in[self.pos .. self.pos + n], 0..) |b, k| out[o + k] = b;
                            }
                            o += n;
                            self.pos += n;
                            self.stored_left -= @intCast(n);
                        }
                        self.endBlock();
                        if (one_block or self.state == .done) return .{ .o = o, .status = if (self.state == .done) .done else .block_end };
                    },
                    .huffman => {
                        const r = try self.decodeHuffman(out, o);
                        o = r.o;
                        if (!r.ended) return .{ .o = o, .status = .out_full };
                        self.endBlock();
                        if (one_block or self.state == .done) return .{ .o = o, .status = if (self.state == .done) .done else .block_end };
                    },
                }
            }
        }

        fn endBlock(self: *Self) void {
            self.state = if (self.final) .done else .header;
        }

        /// Elementos por vector de 16 bytes.
        const E = 16 / @sizeOf(T);
        /// Margen de salida del camino rápido: la coincidencia más larga y lo que una copia por
        /// vectores escribe de más.
        const OUT_SLACK = 258 + 2 * E;

        /// Copia de una coincidencia en el camino rápido: puede escribir hasta 2·E elementos de
        /// más tras o + len (el llamador deja margen).
        inline fn copyMatch(out: []T, o: usize, dist: usize, len: usize) void {
            if (dist >= E and len <= E) {
                out[o..][0..E].* = out[o - dist ..][0..E].*;
                return;
            }
            const end = o + len;
            if (dist >= 2 * E) {
                // trozos de 32 bytes: cada lectura acaba antes de donde se escribe
                var s = o - dist;
                var d = o;
                while (true) {
                    const v: @Vector(2 * E, T) = out[s..][0 .. 2 * E].*;
                    out[d..][0 .. 2 * E].* = v;
                    d += 2 * E;
                    s += 2 * E;
                    if (d >= end) break;
                }
            } else if (dist >= E) {
                var s = o - dist;
                var d = o;
                while (true) {
                    const v: @Vector(E, T) = out[s..][0..E].*;
                    out[d..][0..E].* = v;
                    d += E;
                    s += E;
                    if (d >= end) break;
                }
            } else {
                switch (dist) {
                    inline 1...E - 1 => |dd| {
                        const src: @Vector(E, T) = out[o - dd ..][0..E].*;
                        const mask = comptime blk: {
                            var m: [E]i32 = undefined;
                            for (0..E) |k| m[k] = @intCast(k % dd);
                            break :blk m;
                        };
                        const pat = @shuffle(T, src, undefined, mask);
                        const step = E - E % dd;
                        var d = o;
                        while (true) {
                            out[d..][0..E].* = pat;
                            d += step;
                            if (d >= end) break;
                        }
                    },
                    else => unreachable,
                }
            }
        }

        fn decodeHuffman(self: *Self, out: []T, o_in: usize) Error!struct { o: usize, ended: bool } {
            var o = o_in;
            errdefer self.valid = o;
            const lit: *const [LIT_TABLE_SIZE]u32 = if (self.use_fixed) &fixed_tables.lit else &self.tables.lit;
            const dst: *const [DIST_TABLE_SIZE]u32 = if (self.use_fixed) &fixed_tables.dist else &self.tables.dist;
            const lmask: u64 = (1 << LIT_ROOT) - 1;
            const dmask: u64 = (1 << DIST_ROOT) - 1;
            // Camino rápido: margen de entrada (8 bytes de lectura adelantada) y de salida.
            // El lector va en variables locales: así escribir en `out` no obliga a releerlo de
            // memoria (el compilador no sabe que `out` y `self` no se solapan).
            const out_fast_end: usize = if (out.len > OUT_SLACK) out.len - OUT_SLACK else 0;
            const in_fast_end: usize = if (self.in.len > 8) self.in.len - 8 else 0;
            if (self.pos < in_fast_end and o < out_fast_end) fast: {
                // slices: con seguridad activada (ReleaseSafe) cada acceso se comprueba
                const in = self.in;
                const op = out;
                var bb = self.bitbuf;
                // bits en el buffer: solo cuentan los 6 bits bajos (se resta la entrada entera,
                // cuyos 6 bits bajos son los bits a consumir; lo demás cae en los bits altos)
                var bc: u64 = self.bitcnt;
                var ip = self.pos;
                defer {
                    self.bitbuf = bb;
                    self.bitcnt = @intCast(bc & 63);
                    self.pos = ip;
                }
                // Invariante al principio de cada vuelta: recién recargado (>= 56 bits), `ip`
                // dentro del margen y `e` es la entrada de la raíz para los bits de cabeza.
                fastRefill(in, &ip, &bb, &bc);
                var e = lit[bb & lmask];
                // cada vuelta recarga una vez más: `ip` tiene que seguir dentro del margen
                if (!(ip < in_fast_end)) break :fast;
                while (true) {
                    if (e & LITF != 0) {
                        // Hasta 4 entradas de literal (cada una <= 11 bits) con lo recargado; la
                        // consulta siguiente se adelanta antes de escribir.
                        inline for (0..4) |k| {
                            const v = eVal(e);
                            const adv = 1 + ((e >> 13) & 1);
                            consume(&bb, &bc, e);
                            e = lit[bb & lmask];
                            if (T == u8) {
                                std.mem.writeInt(u16, op[o..][0..2], @truncate(v), .little);
                            } else {
                                std.mem.writeInt(u32, std.mem.asBytes(op[o..][0..2]), (v & 0xFF) | ((v & 0xFF00) << 8), .little);
                            }
                            o += adv;
                            if (k < 3 and e & LITF == 0) break;
                        }
                        fastRefill(in, &ip, &bb, &bc);
                        if (!(ip < in_fast_end and o < out_fast_end)) break :fast;
                        continue;
                    }
                    if (e & EXCF != 0) {
                        const v = eVal(e);
                        if (v < (1 << LIT_ROOT)) {
                            if (v != V_EOB) return Error.BadSymbol;
                            consume(&bb, &bc, e);
                            return .{ .o = o, .ended = true };
                        }
                        // subtabla: códigos de más de 11 bits
                        bb >>= LIT_ROOT;
                        bc -%= LIT_ROOT;
                        e = lit[v + (bb & lowMask(eCode(e)))];
                        if (e & LITF != 0) {
                            consume(&bb, &bc, e);
                            op[o] = @truncate(eVal(e));
                            o += 1;
                            fastRefill(in, &ip, &bb, &bc);
                            e = lit[bb & lmask];
                            if (!(ip < in_fast_end and o < out_fast_end)) break :fast;
                            continue;
                        }
                        if (e & EXCF != 0) {
                            if (eVal(e) != V_EOB) return Error.BadSymbol;
                            consume(&bb, &bc, e);
                            return .{ .o = o, .ended = true };
                        }
                    }
                    // Longitud: código + bits extra de una vez (<= 20 bits con la subtabla). Con
                    // >= 56 bits recargados quedan >= 36, y la distancia gasta <= 15 + 13.
                    const len: usize = extraVal(e, bb);
                    consume(&bb, &bc, e);
                    var d = dst[bb & dmask];
                    if (d & EXCF != 0) {
                        if (eVal(d) < (1 << DIST_ROOT)) return Error.BadSymbol;
                        bb >>= DIST_ROOT;
                        bc -%= DIST_ROOT;
                        d = dst[eVal(d) + (bb & lowMask(eCode(d)))];
                        if (d & EXCF != 0) return Error.BadSymbol;
                    }
                    const dist: usize = extraVal(d, bb);
                    consume(&bb, &bc, d);
                    if (dist > o) return Error.BadDistance;
                    // la consulta siguiente antes de la copia: su latencia se solapa con ella
                    fastRefill(in, &ip, &bb, &bc);
                    e = lit[bb & lmask];
                    copyMatch(op, o, dist, len);
                    o += len;
                    if (!(ip < in_fast_end and o < out_fast_end)) break :fast;
                }
            }
            // Camino lento, símbolo a símbolo y con comprobaciones (los pares de literales se
            // toman de uno en uno).
            while (true) {
                self.refill();
                // estado del lector antes del símbolo: si no cabe en la salida se restaura
                const sv_buf = self.bitbuf;
                const sv_cnt = self.bitcnt;
                var e = lit[@intCast(self.bitbuf & lmask)];
                if (e & EXCF != 0 and eVal(e) >= (1 << LIT_ROOT)) {
                    self.drop(LIT_ROOT);
                    e = lit[eVal(e) + @as(usize, @intCast(self.peek(eCode(e))))];
                }
                if (e & LITF != 0) {
                    if (o >= out.len) {
                        self.bitbuf = sv_buf;
                        self.bitcnt = sv_cnt;
                        return .{ .o = o, .ended = false };
                    }
                    self.drop(eCode(e));
                    try self.checkOverrun();
                    out[o] = @truncate(eVal(e) & 0xFF);
                    o += 1;
                } else if (e & EXCF != 0) {
                    if (eVal(e) != V_EOB) return Error.BadSymbol;
                    self.drop(eBits(e));
                    try self.checkOverrun();
                    return .{ .o = o, .ended = true };
                } else {
                    // longitud (código + extra caben en lo recargado)
                    const len: usize = extraVal(e, self.bitbuf);
                    if (o + len > out.len) {
                        // no cabe: deshacer también el paso por la subtabla
                        self.bitbuf = sv_buf;
                        self.bitcnt = sv_cnt;
                        return .{ .o = o, .ended = false };
                    }
                    self.drop(eBits(e));
                    self.refill();
                    var d = dst[@intCast(self.bitbuf & dmask)];
                    if (d & EXCF != 0) {
                        if (eVal(d) < (1 << DIST_ROOT)) return Error.BadSymbol;
                        self.drop(DIST_ROOT);
                        d = dst[eVal(d) + @as(usize, @intCast(self.peek(eCode(d))))];
                        if (d & EXCF != 0) return Error.BadSymbol;
                    }
                    const dist: usize = extraVal(d, self.bitbuf);
                    self.drop(eBits(d));
                    try self.checkOverrun();
                    if (dist > o) return Error.BadDistance;
                    var k: usize = 0;
                    while (k < len) : (k += 1) out[o + k] = out[o - dist + k];
                    o += len;
                }
            }
        }
    };
}


// ---------------------------------------------------------------- símbolos sin aplicar

/// Símbolos descodificados sin aplicar: los literales, seguidos, y las secuencias (tantos
/// literales y luego una copia). Descodificar los códigos de Huffman no necesita la salida
/// anterior; aplicarlos (applySyms), sí, pero cuesta mucho menos.
pub const Syms = struct {
    lits: []u8 = &.{},
    seqs: []u32 = &.{},
    nl: usize = 0,
    ns: usize = 0,
    /// literales desde la última secuencia
    run: usize = 0,

    /// Sitio libre que hace falta al final de cada lista.
    pub const SLACK = 64;

    pub fn clear(s: *Syms) void {
        s.nl = 0;
        s.ns = 0;
        s.run = 0;
    }
};

/// Secuencia: literales (9 bits), longitud - 3 (8) y distancia - 1 (15). Con RUN_MAX literales
/// no hay copia.
const RUN_MAX: usize = 511;

inline fn packSeq(run: usize, len: usize, dist: usize) u32 {
    return @as(u32, @intCast(run)) | (@as(u32, @intCast(len - 3)) << 9) | (@as(u32, @intCast(dist - 1)) << 17);
}

pub const SymStatus = enum {
    /// acabó un bloque en `limit` o después
    limit,
    /// no cabe más: se sigue llamando otra vez (con sitio)
    full,
    /// acabó el flujo
    done,
};

/// Descodifica símbolos desde donde está `inf` hasta el primer final de bloque en el bit `limit`
/// o después. Con error, `sy` tiene los símbolos anteriores a él.
pub fn decodeSyms(inf: *Inflater(u8), sy: *Syms, limit: u64) Error!SymStatus {
    while (true) {
        switch (inf.state) {
            .done => return .done,
            .header => {
                if (inf.bitPos() >= limit) return .limit;
                try inf.readHeader();
            },
            .stored => {
                while (inf.stored_left > 0) {
                    if (sy.nl + Syms.SLACK > sy.lits.len or sy.ns + Syms.SLACK > sy.seqs.len) return .full;
                    var n: usize = 1;
                    if (inf.bitcnt >= 8) {
                        sy.lits[sy.nl] = @intCast(inf.take(8));
                    } else {
                        std.debug.assert(inf.bitcnt == 0);
                        inf.bitbuf = 0;
                        const avail = inf.in.len -| inf.pos;
                        if (avail == 0) return Error.Truncated;
                        n = @min(avail, inf.stored_left, sy.lits.len - Syms.SLACK - sy.nl + 1, RUN_MAX);
                        @memcpy(sy.lits[sy.nl..][0..n], inf.in[inf.pos..][0..n]);
                        inf.pos += n;
                    }
                    inf.stored_left -= @intCast(n);
                    sy.nl += n;
                    sy.run += n;
                    flushRun(sy);
                }
                inf.endBlock();
            },
            .huffman => {
                if (!try huffSyms(inf, sy)) return .full;
                inf.endBlock();
            },
        }
    }
}

/// Deja `run` por debajo de RUN_MAX con secuencias sin copia.
inline fn flushRun(sy: *Syms) void {
    while (sy.run >= RUN_MAX) {
        @branchHint(.unlikely);
        sy.seqs[sy.ns] = RUN_MAX;
        sy.ns += 1;
        sy.run -= RUN_MAX;
    }
}

/// Símbolos del bloque en curso. false: falta sitio en `sy`.
fn huffSyms(inf: *Inflater(u8), sy: *Syms) Error!bool {
    const lit: *const [LIT_TABLE_SIZE]u32 = if (inf.use_fixed) &fixed_tables.lit else &inf.tables.lit;
    const dst: *const [DIST_TABLE_SIZE]u32 = if (inf.use_fixed) &fixed_tables.dist else &inf.tables.dist;
    const lmask: u64 = (1 << LIT_ROOT) - 1;
    const dmask: u64 = (1 << DIST_ROOT) - 1;
    while (true) {
        flushRun(sy);
        // Vueltas que caben seguro: cada una lee 8 bytes como mucho, y deja hasta 8 literales y
        // una secuencia (o dos, si la racha de literales pasa de RUN_MAX).
        const sl = (sy.lits.len -| (sy.nl + 16)) / 8;
        const sq = (sy.seqs.len -| (sy.ns + 16)) / 2;
        if (sl == 0 or sq == 0) return false;
        const room = @min(sl, sq, (inf.in.len -| (inf.pos + 16)) / 8);
        if (room > 0) fast: {
            const in = inf.in;
            const L = sy.lits;
            const S = sy.seqs;
            var bb = inf.bitbuf;
            var bc: u64 = inf.bitcnt;
            var ip = inf.pos;
            var nl = sy.nl;
            var l0 = sy.nl - sy.run;
            var ns = sy.ns;
            defer {
                inf.bitbuf = bb;
                inf.bitcnt = @intCast(bc & 63);
                inf.pos = ip;
                sy.nl = nl;
                sy.ns = ns;
                sy.run = nl - l0;
            }
            fastRefill(in, &ip, &bb, &bc);
            var e = lit[bb & lmask];
            for (0..room) |_| {
                if (e & LITF != 0) {
                    inline for (0..4) |k| {
                        const v = eVal(e);
                        const adv = 1 + ((e >> 13) & 1);
                        consume(&bb, &bc, e);
                        e = lit[bb & lmask];
                        std.mem.writeInt(u16, L[nl..][0..2], @truncate(v), .little);
                        nl += adv;
                        if (k < 3 and e & LITF == 0) break;
                    }
                    fastRefill(in, &ip, &bb, &bc);
                    continue;
                }
                if (e & EXCF != 0) {
                    const v = eVal(e);
                    if (v < (1 << LIT_ROOT)) {
                        if (v != V_EOB) return Error.BadSymbol;
                        consume(&bb, &bc, e);
                        return true;
                    }
                    bb >>= LIT_ROOT;
                    bc -%= LIT_ROOT;
                    e = lit[v + (bb & lowMask(eCode(e)))];
                    if (e & LITF != 0) {
                        consume(&bb, &bc, e);
                        L[nl] = @truncate(eVal(e));
                        nl += 1;
                        fastRefill(in, &ip, &bb, &bc);
                        e = lit[bb & lmask];
                        continue;
                    }
                    if (e & EXCF != 0) {
                        if (eVal(e) != V_EOB) return Error.BadSymbol;
                        consume(&bb, &bc, e);
                        return true;
                    }
                }
                const len: usize = extraVal(e, bb);
                consume(&bb, &bc, e);
                var d = dst[bb & dmask];
                if (d & EXCF != 0) {
                    if (eVal(d) < (1 << DIST_ROOT)) return Error.BadSymbol;
                    bb >>= DIST_ROOT;
                    bc -%= DIST_ROOT;
                    d = dst[eVal(d) + (bb & lowMask(eCode(d)))];
                    if (d & EXCF != 0) return Error.BadSymbol;
                }
                const dist: usize = extraVal(d, bb);
                consume(&bb, &bc, d);
                fastRefill(in, &ip, &bb, &bc);
                e = lit[bb & lmask];
                const run = nl - l0;
                if (run >= RUN_MAX) {
                    @branchHint(.unlikely);
                    // racha larga: se parte fuera (y esta copia, detrás)
                    sy.nl = nl;
                    sy.ns = ns;
                    sy.run = run;
                    flushRunIn(S, &ns, &l0, nl);
                }
                S[ns] = packSeq(nl - l0, len, dist);
                ns += 1;
                l0 = nl;
            }
            break :fast;
        }
        if (room > 0) continue;
        // final de la entrada: símbolo a símbolo, con comprobaciones
        switch (try oneSym(inf, sy)) {
            .more => {},
            .end => return true,
            .full => return false,
        }
    }
}

/// Lector y salida de un flujo dentro de huffLanes.
const Lane = struct {
    bb: u64,
    bc: u64,
    ip: usize,
    nl: usize,
    ns: usize,
    run: u32,
};

/// Símbolos de varios flujos independientes a la vez, todos a mitad de un bloque de Huffman. Cada
/// paso de un flujo es (literales o copia) sin saltos que dependan de los datos, y su
/// tiempo es casi todo espera de unas consultas a las tablas: mientras, avanzan los demás.
/// Se para cuando a alguno le falta entrada o sitio, o ante algo poco frecuente (fin de bloque,
/// códigos largos, rachas largas): devuelve cuál, sin tocar ese símbolo.
fn huffLanes(comptime NL: usize, infs: [NL]*Inflater(u8), sys: [NL]*Syms) usize {
    const lmask: u64 = (1 << LIT_ROOT) - 1;
    const dmask: u64 = (1 << DIST_ROOT) - 1;
    var room: usize = std.math.maxInt(usize);
    var who: usize = 0;
    var st: [NL]Lane = undefined;
    var lits: [NL]*const [LIT_TABLE_SIZE]u32 = undefined;
    var dists: [NL]*const [DIST_TABLE_SIZE]u32 = undefined;
    var ins: [NL][*]const u8 = undefined;
    var Ls: [NL][*]u8 = undefined;
    var Ss: [NL][*]u32 = undefined;
    inline for (0..NL) |k| {
        const inf = infs[k];
        const sy = sys[k];
        // cada paso lee 8 bytes como mucho (avanza 7), y deja hasta 2 literales o una secuencia
        const r = @min((sy.lits.len -| (sy.nl + 16)) / 2, sy.seqs.len -| (sy.ns + 16), (inf.in.len -| (inf.pos + 16)) / 8);
        if (r < room) {
            room = r;
            who = k;
        }
        lits[k] = if (inf.use_fixed) &fixed_tables.lit else &inf.tables.lit;
        dists[k] = if (inf.use_fixed) &fixed_tables.dist else &inf.tables.dist;
        ins[k] = inf.in.ptr;
        Ls[k] = sy.lits.ptr;
        Ss[k] = sy.seqs.ptr;
        st[k] = .{ .bb = inf.bitbuf, .bc = inf.bitcnt, .ip = inf.pos, .nl = sy.nl, .ns = sy.ns, .run = @intCast(sy.run) };
    }
    const stop: usize = loop: for (0..room) |_| {
        inline for (0..NL) |k| {
            const c = &st[k];
            // 56 bits: (11 + 5) + (DIST_ROOT + 13) como mucho por paso
            const bb = c.bb | (std.mem.readInt(u64, ins[k][c.ip..][0..8], .little) << @as(u6, @truncate(c.bc)));
            const e = lits[k][bb & lmask];
            const b2 = bb >> eBits(e);
            const d = dists[k][b2 & dmask];
            // todo unos: literal (la distancia no cuenta)
            const lm = @as(u32, 0) -% ((e >> 15) & 1);
            const bad = (e & EXCF) | (d & EXCF & ~lm) | ((c.run + 1) & 512);
            if (bad != 0) {
                @branchHint(.unlikely);
                break :loop k;
            }
            std.mem.writeInt(u16, Ls[k][c.nl..][0..2], @truncate(e >> 16), .little);
            const len = extraVal(e, bb);
            const dist = extraVal(d, b2);
            Ss[k][c.ns] = c.run +% (len << 9) +% (dist << 17) -% ((3 << 9) + (1 << 17));
            const adv = (e >> 13) & 5;
            const nlit = (adv >> 2) + (adv & 1);
            const db = d & 63 & ~lm;
            // (campo a campo: un literal de estructura leería los ya escritos)
            c.ip += 7 - ((c.bc >> 3) & 7);
            c.bc = (c.bc | 56) -% (e & 63) -% db;
            c.bb = b2 >> @truncate(db);
            c.nl += nlit;
            c.run = (c.run + nlit) & lm;
            c.ns += 1 - (lm & 1);
        }
    } else who;
    inline for (0..NL) |k| {
        const c = &st[k];
        infs[k].bitbuf = c.bb;
        infs[k].bitcnt = @intCast(c.bc & 63);
        infs[k].pos = c.ip;
        sys[k].nl = c.nl;
        sys[k].ns = c.ns;
        sys[k].run = c.run;
    }
    return stop;
}

/// decodeSyms de dos flujos a la vez, hasta que uno acaba. Devuelve cuál (el otro se sigue con
/// decodeSyms) y cómo.
pub fn decodeSyms2(infs: [2]*Inflater(u8), sys: [2]*Syms, limits: [2]u64) struct { k: usize, r: Error!SymStatus } {
    while (true) {
        for (0..2) |k| {
            const inf = infs[k];
            // cabeceras y bloques sin comprimir, cada uno por su cuenta
            while (inf.state != .huffman) {
                switch (inf.state) {
                    .done => return .{ .k = k, .r = .done },
                    .header => {
                        if (inf.bitPos() >= limits[k]) return .{ .k = k, .r = .limit };
                        inf.readHeader() catch |e| return .{ .k = k, .r = e };
                    },
                    // (hasta el final de su trozo por el camino de uno)
                    .stored => return .{ .k = k, .r = decodeSyms(inf, sys[k], limits[k]) },
                    .huffman => unreachable,
                }
            }
        }
        const k = huffLanes(2, infs, sys);
        flushRun(sys[k]);
        const r = oneSym(infs[k], sys[k]) catch |e| return .{ .k = k, .r = e };
        switch (r) {
            .full => return .{ .k = k, .r = .full },
            .end => infs[k].endBlock(),
            .more => {},
        }
    }
}

/// Un símbolo, con todas las comprobaciones.
fn oneSym(inf: *Inflater(u8), sy: *Syms) Error!enum { more, end, full } {
    if (sy.nl + 20 > sy.lits.len or sy.ns + 20 > sy.seqs.len) return .full;
    const lit: *const [LIT_TABLE_SIZE]u32 = if (inf.use_fixed) &fixed_tables.lit else &inf.tables.lit;
    const dst: *const [DIST_TABLE_SIZE]u32 = if (inf.use_fixed) &fixed_tables.dist else &inf.tables.dist;
    const lmask: u64 = (1 << LIT_ROOT) - 1;
    const dmask: u64 = (1 << DIST_ROOT) - 1;
    inf.refill();
    var e = lit[@intCast(inf.bitbuf & lmask)];
    if (e & EXCF != 0 and eVal(e) >= (1 << LIT_ROOT)) {
        inf.drop(LIT_ROOT);
        e = lit[eVal(e) + @as(usize, @intCast(inf.peek(eCode(e))))];
    }
    if (e & LITF != 0) {
        inf.drop(eCode(e));
        try inf.checkOverrun();
        sy.lits[sy.nl] = @truncate(eVal(e) & 0xFF);
        sy.nl += 1;
        sy.run += 1;
        return .more;
    }
    if (e & EXCF != 0) {
        if (eVal(e) != V_EOB) return Error.BadSymbol;
        inf.drop(eBits(e));
        try inf.checkOverrun();
        return .end;
    }
    const len: usize = extraVal(e, inf.bitbuf);
    inf.drop(eBits(e));
    inf.refill();
    var d = dst[@intCast(inf.bitbuf & dmask)];
    if (d & EXCF != 0) {
        if (eVal(d) < (1 << DIST_ROOT)) return Error.BadSymbol;
        inf.drop(DIST_ROOT);
        d = dst[eVal(d) + @as(usize, @intCast(inf.peek(eCode(d))))];
        if (d & EXCF != 0) return Error.BadSymbol;
    }
    const dist: usize = extraVal(d, inf.bitbuf);
    inf.drop(eBits(d));
    try inf.checkOverrun();
    flushRun(sy);
    sy.seqs[sy.ns] = packSeq(sy.run, len, dist);
    sy.ns += 1;
    sy.run = 0;
    return .more;
}

fn flushRunIn(S: []u32, ns: *usize, l0: *usize, nl: usize) void {
    while (nl - l0.* >= RUN_MAX) {
        S[ns.*] = RUN_MAX;
        ns.* += 1;
        l0.* += RUN_MAX;
    }
}

/// Símbolos a medio aplicar: lo ya usado de cada lista.
pub const SymPos = struct { l: usize = 0, s: usize = 0 };

/// Lo que applySyms escribe como mucho a partir de `target`.
pub const APPLY_SLACK = RUN_MAX + 258 + 64;

/// Aplica símbolos a `out` desde `o`, con su historia delante, hasta pasar de `target` o acabar
/// (entonces at.l == sy.nl). `first`: salida anterior del flujo si es menos de 32 KiB (las
/// distancias se comprueban); null: no hace falta.
pub fn applySyms(out: []u8, o0: usize, target: usize, sy: *const Syms, at: *SymPos, first: ?usize) Error!usize {
    if (first) |have| return applyIn(true, out, o0, target, sy, at, have);
    return applyIn(false, out, o0, target, sy, at, 0);
}

fn applyIn(comptime check: bool, out: []u8, o0: usize, target: usize, sy: *const Syms, at: *SymPos, have: usize) Error!usize {
    std.debug.assert(target + APPLY_SLACK <= out.len);
    var o = o0;
    var l = at.l;
    var i = at.s;
    defer at.* = .{ .l = l, .s = i };
    const L = sy.lits;
    const S = sy.seqs[0..sy.ns];
    while (i < S.len and o < target) {
        const s = S[i];
        const run: usize = s & RUN_MAX;
        // pocos literales casi siempre: 16 de golpe (sy.lits tiene margen)
        out[o..][0..16].* = L[l..][0..16].*;
        if (run > 16) {
            @branchHint(.unlikely);
            @memcpy(out[o..][0..run], L[l..][0..run]);
        }
        i += 1;
        o += run;
        l += run;
        if (run == RUN_MAX) {
            @branchHint(.unlikely);
            continue;
        }
        const len: usize = ((s >> 9) & 255) + 3;
        const dist: usize = (s >> 17) + 1;
        if (check and dist > have + (o - o0)) return Error.BadDistance;
        Inflater(u8).copyMatch(out, o, dist, len);
        o += len;
    }
    if (i == S.len and o < target) {
        // literales del final
        const n = @min(sy.nl - l, target - o);
        @memcpy(out[o..][0..n], L[l..][0..n]);
        o += n;
        l += n;
    }
    return o;
}

// Entrada de la tabla de longitudes de código (u32; 0 = código inválido):
//   bits 0..2 bits del código, 3..5 bits extra, 8..15 repeticiones base, 16..23 valor,
//   bit 24 repetir el valor anterior (símbolo 16)
const CL_PREV: u32 = 1 << 24;
const cl_sym_entry: [19]u32 = blk: {
    var t: [19]u32 = undefined;
    for (0..16) |s| t[s] = (1 << 8) | (s << 16);
    t[16] = (2 << 3) | (3 << 8) | CL_PREV;
    t[17] = (3 << 3) | (3 << 8);
    t[18] = (7 << 3) | (11 << 8);
    break :blk t;
};

fn buildClTable(t: *[128]u32, lens: *const [19]u8) Error!void {
    var count = [_]u16{0} ** 8;
    for (lens) |l| count[l] += 1;
    count[0] = 0;
    var left: i32 = 1;
    var l: u32 = 1;
    while (l <= 7) : (l += 1) {
        left <<= 1;
        left -= count[l];
        if (left < 0) return Error.BadCodeLengths;
    }
    var max_len: u32 = 7;
    while (max_len > 0 and count[max_len] == 0) max_len -= 1;
    if (max_len == 0) return Error.BadCodeLengths;
    if (left > 0 and max_len != 1) return Error.BadCodeLengths;
    // orden canónico sin saltos (los de longitud 0 a un rincón aparte)
    var offs = [_]u16{0} ** 8;
    offs[0] = 19;
    l = 1;
    while (l < 7) : (l += 1) offs[l + 1] = offs[l] + count[l];
    var sorted: [38]u8 = undefined;
    for (lens, 0..) |ln, s| {
        sorted[offs[ln]] = @intCast(s);
        offs[ln] += 1;
    }
    @memset(t, 0);
    var code: u32 = 0;
    var idx: usize = 0;
    l = 1;
    while (l <= max_len) : (l += 1) {
        var k: u32 = 0;
        while (k < count[l]) : (k += 1) {
            const s = sorted[idx];
            idx += 1;
            const e = cl_sym_entry[s] | l;
            var j: u32 = reverseBits(code, l);
            while (j < 128) : (j += @as(u32, 1) << @intCast(l)) t[j] = e;
            code += 1;
        }
        code <<= 1;
    }
}
// ---------------------------------------------------------------- API de alto nivel

/// Salta la cabecera zlib si la hay (CMF/FLG válidos); si no, asume deflate crudo.
pub fn skipZlibHeader(data: []const u8) usize {
    if (data.len >= 2) {
        const cmf = data[0];
        const flg = data[1];
        if ((cmf & 0x0F) == 8 and (cmf >> 4) <= 7 and ((@as(u16, cmf) << 8) | flg) % 31 == 0) {
            if ((flg & 0x20) != 0) return if (data.len >= 6) 6 else 0; // diccionario preestablecido (raro)
            return 2;
        }
    }
    return 0;
}

/// Descomprime un stream zlib/deflate completo. `hint` = tamaño esperado (0 si se desconoce).
/// Tolerante: si el stream está cortado o dañado, devuelve lo decodificado hasta ahí.
pub fn inflateAlloc(gpa: std.mem.Allocator, data: []const u8, hint: usize, max_out: usize) Error![]u8 {
    const start = skipZlibHeader(data);
    var inf = Inflater(u8).init(data[start..]);
    const max_cap = max_out +| 300;
    var cap: usize = if (hint > 0) hint +| 300 else @max(data.len *| 4, 4096);
    if (cap > max_cap) cap = max_cap;
    var buf = try gpa.alloc(u8, cap);
    var o: usize = 0;
    while (true) {
        const r = inf.run(buf, o, null, false) catch |err| {
            // cortado o dañado: vale lo que salió antes (hay quien acaba en un vaciado de
            // sincronización, 00 00 FF FF, sin bloque final)
            o = @max(o, inf.valid);
            if (o == 0) {
                gpa.free(buf);
                return err;
            }
            break; // datos parciales
        };
        o = r.o;
        if (r.status == .done) break;
        if (r.status == .out_full) {
            if (buf.len >= max_out) break;
            const ncap = @min(buf.len *| 2, max_cap);
            buf = gpa.realloc(buf, ncap) catch {
                gpa.free(buf);
                return Error.OutOfMemory;
            };
        }
    }
    if (gpa.resize(buf, o)) return buf[0..o];
    const exact = gpa.alloc(u8, o) catch {
        gpa.free(buf);
        return Error.OutOfMemory;
    };
    @memcpy(exact, buf[0..o]);
    gpa.free(buf);
    return exact;
}

test "inflate fixed + dynamic + stored" {
    const gpa = std.testing.allocator;
    // "hello hello hello" comprimido con zlib (nivel 9)
    const z = [_]u8{ 0x78, 0xda, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x90, 0x00, 0x3a, 0x2e, 0x06, 0x7d };
    const out = try inflateAlloc(gpa, &z, 0, 1 << 20);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("hello hello hello", out);
}

test "inflate sin bloque final: vale lo leído" {
    const gpa = std.testing.allocator;
    // "hola " con código fijo y vaciado de sincronización, sin más
    const z = [_]u8{ 0x78, 0x9c, 0xca, 0xc8, 0xcf, 0x49, 0x54, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff };
    const out = try inflateAlloc(gpa, &z, 0, 1 << 20);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("hola ", out);
    try std.testing.expectError(Error.BadStoredLen, inflateAlloc(gpa, z[0..2], 0, 1 << 20));
}

test "inflate por trozos (salida llena a mitad de símbolo)" {
    const gpa = std.testing.allocator;
    const z = @embedFile("testdata/chunks.z");
    const want = @embedFile("testdata/chunks.bin");
    for ([_]usize{ 777, 4096, 65537 }) |chunk| {
        var inf = Inflater(u8).init(z[skipZlibHeader(z)..]);
        const WIN = 32768;
        const buf = try gpa.alloc(u8, WIN + chunk);
        defer gpa.free(buf);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var o: usize = 0;
        while (true) {
            if (o > WIN) {
                std.mem.copyForwards(u8, buf[0..WIN], buf[o - WIN .. o]);
                o = WIN;
            }
            const r = try inf.run(buf, o, null, false);
            try got.appendSlice(gpa, buf[o..r.o]);
            o = r.o;
            if (r.status == .done) break;
        }
        try std.testing.expectEqualSlices(u8, want, got.items);
    }
}

test "inflateAlloc con max_out cercano a maxInt no desborda ni fuga en OOM" {
    const gpa = std.testing.allocator;
    const z = [_]u8{ 0x78, 0xda, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x90, 0x00, 0x3a, 0x2e, 0x06, 0x7d };
    const out = try inflateAlloc(gpa, &z, 0, std.math.maxInt(usize));
    defer gpa.free(out);
    try std.testing.expectEqualStrings("hello hello hello", out);
    // OOM en el último alloc (exact) tras descomprimir: no debe fugar buf
    var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    try std.testing.expectError(Error.OutOfMemory, inflateAlloc(fa.allocator(), &z, 0, 1 << 20));
}
