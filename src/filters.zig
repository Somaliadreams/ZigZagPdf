//! Filtros de stream PDF (salvo los de imagen, que decodifica image.zig).
const std = @import("std");
const inflate = @import("inflate.zig");
const pinflate = @import("pinflate.zig");
const heap = @import("heap.zig");

pub const Error = error{ OutOfMemory, BadData, Unsupported };

pub fn ascii85(gpa: std.mem.Allocator, in: []const u8) Error![]u8 {
    return ascii85Limit(gpa, in, std.math.maxInt(usize));
}

pub fn ascii85Limit(gpa: std.mem.Allocator, in: []const u8, max_out: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const est = @min(max_out, (in.len / 5) *| 4 +| 8);
    try out.ensureTotalCapacity(gpa, est);
    var tuple: u32 = 0;
    var n: u32 = 0;
    var i: usize = 0;
    if (in.len >= 2 and in[0] == '<' and in[1] == '~') i = 2;
    while (i < in.len) {
        // Camino rápido: bloque de 5 bytes ASCII85 contiguos sin blancos ni 'z'/'~'.
        if (n == 0 and i + 5 <= in.len) {
            const c0 = in[i];
            const c1 = in[i + 1];
            const c2 = in[i + 2];
            const c3 = in[i + 3];
            const c4 = in[i + 4];
            if (c0 >= '!' and c0 <= 'u' and
                c1 >= '!' and c1 <= 'u' and
                c2 >= '!' and c2 <= 'u' and
                c3 >= '!' and c3 <= 'u' and
                c4 >= '!' and c4 <= 'u')
            {
                if (out.items.len +| 4 > max_out) return error.BadData;
                const t: u32 = ((((@as(u32, c0 - '!') *% 85 +% (c1 - '!')) *% 85 +% (c2 - '!')) *% 85 +% (c3 - '!')) *% 85 +% (c4 - '!'));
                try out.ensureUnusedCapacity(gpa, 4);
                out.appendSliceAssumeCapacity(&[_]u8{ @truncate(t >> 24), @truncate(t >> 16), @truncate(t >> 8), @truncate(t) });
                i += 5;
                continue;
            }
        }
        const c = in[i];
        i += 1;
        if (c == '~') break;
        if (c == 'z' and n == 0) {
            if (out.items.len +| 4 > max_out) return error.BadData;
            try out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0 });
            continue;
        }
        if (c < '!' or c > 'u') continue; // espacios y basura
        tuple = tuple *% 85 +% (c - '!');
        n += 1;
        if (n == 5) {
            if (out.items.len +| 4 > max_out) return error.BadData;
            try out.appendSlice(gpa, &[_]u8{ @truncate(tuple >> 24), @truncate(tuple >> 16), @truncate(tuple >> 8), @truncate(tuple) });
            tuple = 0;
            n = 0;
        }
    }
    if (n > 1) {
        if (out.items.len +| (n - 1) > max_out) return error.BadData;
        var k = n;
        while (k < 5) : (k += 1) tuple = tuple *% 85 +% 84;
        const bytes = [4]u8{ @truncate(tuple >> 24), @truncate(tuple >> 16), @truncate(tuple >> 8), @truncate(tuple) };
        try out.appendSlice(gpa, bytes[0 .. n - 1]);
    }
    return out.toOwnedSlice(gpa);
}

test "ascii85Limit rejects z-bomb" {
    const gpa = std.testing.allocator;
    const z_in = "z" ** 100;
    try std.testing.expectError(error.BadData, ascii85Limit(gpa, z_in, 64));
    const ok = try ascii85Limit(gpa, z_in, 400);
    defer gpa.free(ok);
    try std.testing.expectEqual(@as(usize, 400), ok.len);
}

test "asciiHexLimit corta al superar el tope" {
    const gpa = std.testing.allocator;
    const hex_in = "41" ** 100;
    try std.testing.expectError(error.BadData, asciiHexLimit(gpa, hex_in, 32));
    const ok = try asciiHexLimit(gpa, hex_in, 100);
    defer gpa.free(ok);
    try std.testing.expectEqual(@as(usize, 100), ok.len);
}

pub fn asciiHex(gpa: std.mem.Allocator, in: []const u8) Error![]u8 {
    return asciiHexLimit(gpa, in, std.math.maxInt(usize));
}

pub fn asciiHexLimit(gpa: std.mem.Allocator, in: []const u8, max_out: usize) Error![]u8 {
    const cap = @min(max_out, in.len / 2 + 1);
    var out = try gpa.alloc(u8, cap);
    errdefer gpa.free(out);
    var o: usize = 0;
    var hi: ?u8 = null;
    for (in) |c| {
        if (c == '>') break;
        const v: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => continue,
        };
        if (hi) |h| {
            if (o >= max_out) return error.BadData;
            out[o] = h * 16 + v;
            o += 1;
            hi = null;
        } else hi = v;
    }
    if (hi) |h| {
        if (o >= max_out) return error.BadData;
        out[o] = h * 16;
        o += 1;
    }
    return shrink(gpa, out, o);
}

/// Como `flate`, la salida se corta al llegar a `max_out`.
pub fn runLength(gpa: std.mem.Allocator, in: []const u8, max_out: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < in.len and out.items.len < max_out) {
        const l = in[i];
        i += 1;
        if (l == 128) break;
        const rem = max_out - out.items.len;
        if (l < 128) {
            const avail = @min(@as(usize, l) + 1, in.len - i);
            const n = @min(avail, rem);
            if (out.items.len + n > out.capacity) {
                const grow = @min(max_out, @max(out.items.len + n, @max(@as(usize, 64), out.capacity *| 2)));
                try out.ensureTotalCapacityPrecise(gpa, grow);
            }
            out.appendSliceAssumeCapacity(in[i .. i + n]);
            i += avail;
        } else {
            if (i >= in.len) break;
            const n = @min(257 - @as(usize, l), rem);
            if (out.items.len + n > out.capacity) {
                const grow = @min(max_out, @max(out.items.len + n, @max(@as(usize, 64), out.capacity *| 2)));
                try out.ensureTotalCapacityPrecise(gpa, grow);
            }
            out.appendNTimesAssumeCapacity(in[i], n);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Como `flate`, la salida se corta al llegar a `max_out`.
pub fn lzw(gpa: std.mem.Allocator, in: []const u8, early_change: bool, max_out: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, @min(in.len * 3, max_out));
    // Tabla: prefijo (índice) + último byte + longitud, para reconstruir sin recursión.
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var length: [4096]u16 = undefined;
    var first: [4096]u8 = undefined;
    for (0..256) |k| {
        prefix[k] = 0xFFFF;
        suffix[k] = @intCast(k);
        length[k] = 1;
        first[k] = @intCast(k);
    }
    var next_code: u32 = 258;
    var code_len: u5 = 9;
    var bitbuf: u32 = 0;
    var bitcnt: u5 = 0;
    var i: usize = 0;
    var prev: ?u16 = null;
    var tmp: [4096]u8 = undefined;
    const early: u32 = if (early_change) 1 else 0;
    while (out.items.len < max_out) {
        while (bitcnt < code_len) {
            if (i >= in.len) return out.toOwnedSlice(gpa);
            bitbuf = (bitbuf << 8) | in[i];
            i += 1;
            bitcnt += 8;
        }
        const code: u16 = @intCast((bitbuf >> (bitcnt - code_len)) & ((@as(u32, 1) << code_len) - 1));
        bitcnt -= code_len;
        if (code == 256) {
            next_code = 258;
            code_len = 9;
            prev = null;
            continue;
        }
        if (code == 257) break;
        var cur: u16 = code;
        if (prev) |p| {
            if (code > next_code or next_code >= 4096) {
                if (code > next_code) return out.toOwnedSlice(gpa); // dañado
            }
            if (next_code < 4096) {
                const fbyte = if (code < next_code) first[code] else first[p];
                prefix[next_code] = p;
                suffix[next_code] = fbyte;
                length[next_code] = length[p] + 1;
                first[next_code] = first[p];
                next_code += 1;
            }
        } else if (code >= 258) {
            return out.toOwnedSlice(gpa);
        }
        // emitir cur
        const n = length[cur];
        var k: usize = n;
        while (k > 0) {
            k -= 1;
            tmp[k] = suffix[cur];
            cur = prefix[cur];
            if (cur == 0xFFFF) break;
        }
        try out.appendSlice(gpa, tmp[0..n]);
        prev = code;
        if (next_code + early >= 512 and code_len == 9) code_len = 10 else if (next_code + early >= 1024 and code_len == 10) code_len = 11 else if (next_code + early >= 2048 and code_len == 11) code_len = 12;
    }
    return out.toOwnedSlice(gpa);
}

/// Predictores TIFF (2) y PNG (10..15). Devuelve los datos sin predictor (nuevo buffer).
pub fn unpredict(gpa: std.mem.Allocator, data: []const u8, predictor: i64, colors_in: i64, bpc_in: i64, columns_in: i64) Error![]u8 {
    if (predictor <= 1) return error.Unsupported;
    const colors: usize = @intCast(std.math.clamp(colors_in, 1, 32));
    const bpc: usize = @intCast(std.math.clamp(bpc_in, 1, 16));
    const columns: usize = @intCast(std.math.clamp(columns_in, 1, 1 << 24));
    const bpp = @max(1, (colors * bpc + 7) / 8);
    const row = (colors * bpc * columns + 7) / 8;
    if (predictor == 2) {
        var out = try gpa.dupe(u8, data);
        if (bpc == 8) {
            var r: usize = 0;
            while (r + row <= out.len) : (r += row) {
                var k: usize = bpp;
                while (k < row) : (k += 1) out[r + k] +%= out[r + k - bpp];
            }
        } else if (bpc == 16) {
            var r: usize = 0;
            while (r + row <= out.len) : (r += row) {
                var k: usize = colors * 2;
                while (k + 1 < row) : (k += 2) {
                    const a = (@as(u16, out[r + k]) << 8) | out[r + k + 1];
                    const b = (@as(u16, out[r + k - colors * 2]) << 8) | out[r + k - colors * 2 + 1];
                    const s = a +% b;
                    out[r + k] = @truncate(s >> 8);
                    out[r + k + 1] = @truncate(s);
                }
            }
        } else {
            // bpc < 8: por componente en bits
            var r: usize = 0;
            while (r + row <= out.len) : (r += row) {
                const line = out[r .. r + row];
                const mask: u32 = (@as(u32, 1) << @intCast(bpc)) - 1;
                var prev = [_]u32{0} ** 32;
                var x: usize = 0;
                while (x < columns) : (x += 1) {
                    for (0..colors) |c| {
                        const bit = (x * colors + c) * bpc;
                        const v = getBits(line, bit, bpc);
                        const nv = (v + prev[c]) & mask;
                        prev[c] = nv;
                        setBits(line, bit, bpc, nv);
                    }
                }
            }
        }
        return out;
    }
    // PNG: cada fila lleva un byte de tipo de filtro.
    const nrows = data.len / (row + 1);
    if (nrows == 0) return gpa.alloc(u8, 0);
    var out = try gpa.alloc(u8, nrows * row);
    errdefer gpa.free(out);
    const zero = try gpa.alloc(u8, row);
    defer gpa.free(zero);
    @memset(zero, 0);
    var r: usize = 0;
    while (r < nrows) : (r += 1) {
        const src = data[r * (row + 1) ..][0 .. row + 1];
        const ft = src[0];
        const cur = out[r * row ..][0..row];
        const up = if (r > 0) out[(r - 1) * row ..][0..row] else zero;
        const s = src[1..];
        switch (ft) {
            0 => @memcpy(cur, s),
            1 => {
                for (0..row) |k| cur[k] = s[k] +% (if (k >= bpp) cur[k - bpp] else 0);
            },
            2 => {
                for (0..row) |k| cur[k] = s[k] +% up[k];
            },
            3 => {
                for (0..row) |k| {
                    const a: u16 = if (k >= bpp) cur[k - bpp] else 0;
                    cur[k] = s[k] +% @as(u8, @intCast((a + up[k]) / 2));
                }
            },
            4 => {
                for (0..row) |k| {
                    const a: i16 = if (k >= bpp) cur[k - bpp] else 0;
                    const b: i16 = up[k];
                    const c: i16 = if (k >= bpp) up[k - bpp] else 0;
                    const p = a + b - c;
                    const pa = @abs(p - a);
                    const pb = @abs(p - b);
                    const pc = @abs(p - c);
                    const pred: i16 = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                    cur[k] = s[k] +% @as(u8, @intCast(pred));
                }
            },
            else => @memcpy(cur, s),
        }
    }
    return out;
}

fn getBits(line: []const u8, bit: usize, n: usize) u32 {
    var v: u32 = 0;
    for (0..n) |k| {
        const b = bit + k;
        v = (v << 1) | ((line[b >> 3] >> @intCast(7 - (b & 7))) & 1);
    }
    return v;
}
fn setBits(line: []u8, bit: usize, n: usize, v: u32) void {
    for (0..n) |k| {
        const b = bit + k;
        const bitv: u8 = @intCast((v >> @intCast(n - 1 - k)) & 1);
        const sh: u3 = @intCast(7 - (b & 7));
        line[b >> 3] = (line[b >> 3] & ~(@as(u8, 1) << sh)) | (bitv << sh);
    }
}

pub fn shrink(gpa: std.mem.Allocator, buf: []u8, n: usize) Error![]u8 {
    if (n == buf.len) return buf;
    if (gpa.resize(buf, n)) return buf[0..n];
    const e = try gpa.alloc(u8, n);
    @memcpy(e, buf[0..n]);
    gpa.free(buf);
    return e;
}

pub fn flate(gpa: std.mem.Allocator, in: []const u8, hint: usize, max_out: usize) Error![]u8 {
    // flujos grandes: en paralelo (si algo falla, el camino secuencial, más tolerante)
    if (in.len >= (4 << 20)) {
        if (flateParallel(gpa, in, hint, max_out)) |out| return out else |e| switch (e) {
            error.OutOfMemory => return Error.OutOfMemory,
            error.TooBig => return Error.BadData,
            else => {},
        }
    }
    return inflate.inflateAlloc(gpa, in, hint, max_out) catch |e| switch (e) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.BadData,
    };
}

fn flateParallel(gpa: std.mem.Allocator, in: []const u8, hint: usize, max_out: usize) ![]u8 {
    const Sink = struct {
        gpa: std.mem.Allocator,
        out: std.ArrayList(u8) = .empty,
        max: usize,
        pub fn consume(sk: *@This(), bytes: []const u8) !void {
            if (sk.out.items.len + bytes.len > sk.max) return error.TooBig;
            try sk.out.appendSlice(sk.gpa, bytes);
        }
    };
    var sk = Sink{ .gpa = gpa, .max = max_out };
    errdefer sk.out.deinit(gpa);
    try sk.out.ensureTotalCapacity(gpa, @min(if (hint > 0) hint else in.len * 4, max_out));
    const start = inflate.skipZlibHeader(in);
    // (`gpa` puede ser una arena, que no admite varios hilos: solo para la salida, que se entrega
    // de uno en uno; los bloques, que piden todos a la vez, del asignador general)
    _ = try pinflate.runOpts(heap.gpa, in[start..], &sk, .{ .expect = hint, .max_out = max_out });
    return sk.out.toOwnedSlice(gpa);
}

test "a85" {
    const gpa = std.testing.allocator;
    const r = try ascii85(gpa, "87cURD]i,\"Ebo80~>");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("Hello World!", r);
}

test "RunLength y LZW paran al llegar al tope" {
    const gpa = std.testing.allocator;
    const rl = try runLength(gpa, &([_]u8{ 129, 7 } ** 1000), 1000);
    defer gpa.free(rl);
    try std.testing.expect(rl.len >= 1000 and rl.len < 1000 + 128);
    // (códigos de 9 bits a cero: un byte cada uno)
    const lz = try lzw(gpa, &([_]u8{0} ** 9000), true, 100);
    defer gpa.free(lz);
    try std.testing.expect(lz.len >= 100 and lz.len < 100 + 4096);
}

test "flate en paralelo no usa el asignador de quien llama desde dos hilos a la vez" {
    // (con una arena, dos hilos recibían la misma memoria: fuentes incrustadas de más de 4 MB)
    const Solo = struct {
        busy: std.atomic.Value(bool) = .init(false),
        bad: std.atomic.Value(bool) = .init(false),
        const vt = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
        fn in(ctx: *anyopaque) *@This() {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (s.busy.swap(true, .acq_rel)) s.bad.store(true, .release);
            std.Thread.sleep(std.time.ns_per_ms); // que dos a la vez coincidan
            return s;
        }
        fn alloc(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
            const s = in(ctx);
            defer s.busy.store(false, .release);
            return std.heap.smp_allocator.rawAlloc(n, al, ra);
        }
        fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
            const s = in(ctx);
            defer s.busy.store(false, .release);
            return std.heap.smp_allocator.rawResize(m, al, n, ra);
        }
        fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
            const s = in(ctx);
            defer s.busy.store(false, .release);
            return std.heap.smp_allocator.rawRemap(m, al, n, ra);
        }
        fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
            const s = in(ctx);
            defer s.busy.store(false, .release);
            std.heap.smp_allocator.rawFree(m, al, ra);
        }
    };
    const z = @embedFile("testdata/chunks.z");
    const want = @embedFile("testdata/chunks.bin");
    var solo = Solo{};
    const a = std.mem.Allocator{ .ptr = &solo, .vtable = &Solo.vt };
    // (dando por grande la salida, los trozos son de los más pequeños: aquí, cuatro)
    for (0..4) |_| {
        const out = try flateParallel(a, z, 16 << 20, 1 << 30);
        defer a.free(out);
        try std.testing.expectEqualSlices(u8, want, out);
    }
    try std.testing.expect(!solo.bad.load(.acquire));
}
