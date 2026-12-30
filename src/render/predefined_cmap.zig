//! CMaps CJK predefinidos de ISO 32000-1 Tabla 118 (Adobe-GB1, Adobe-CNS1, Adobe-Korea1,
//! Adobe-Japan1, horizontales, verticales y Unicode UTF-16/UCS2).
//!
//! Los datos binarios (`predefined_cmaps.bin`) se generan con `tools/gen_cmaps.py` a partir de
//! los recursos oficiales de Adobe `adobe-type-tools/cmap-resources` (licencia BSD-3-Clause,
//! Copyright 1990-2019 Adobe).
//!
//! Cada CMap se descomprime bajo demanda (raw Deflate) y se cachea en la arena del `Renderer`:
//! si un PDF no usa CMaps predefinidos, el coste de memoria en ejecución es cero.
const std = @import("std");
const inflate = @import("../inflate.zig");

const Allocator = std.mem.Allocator;

const BLOB = @embedFile("predefined_cmaps.bin");

pub const CodeRange = struct {
    lo: u32,
    hi: u32,
    len: u8,
};

pub const CidRange = struct {
    lo: u32,
    hi: u32,
    cid: u32,
    len: u8,
};

pub const CMap = struct {
    vertical: bool = false,
    code_ranges: []const CodeRange = &.{},
    /// Rangos ordenados por `lo` y no solapados, particionados por longitud de código (1..4 bytes).
    cid_by_len: [4][]const CidRange = .{ &.{}, &.{}, &.{}, &.{} },
    parent: ?*const CMap = null,

    /// Siguiente código multibyte según los codespace ranges (ISO 32000-1 §9.7.6.2, comprobación
    /// byte a byte). Devuelve `{código, longitud}` o `null` si no hay codespace aplicable.
    pub fn nextCode(cm: *const CMap, s: []const u8, i: usize) ?[2]u32 {
        if (i >= s.len) return null;
        const rem = s[i..];
        var len: u8 = 1;
        while (len <= 4 and len <= rem.len) : (len += 1) {
            if (cm.inCodespace(rem, len)) {
                var v: u32 = 0;
                for (rem[0..len]) |b| v = (v << 8) | b;
                return .{ v, len };
            }
        }
        return null;
    }

    fn inCodespace(cm: *const CMap, rem: []const u8, len: u8) bool {
        var cur: ?*const CMap = cm;
        while (cur) |c| {
            for (c.code_ranges) |cr| {
                if (cr.len == len and matchBytes(cr, rem)) return true;
            }
            cur = c.parent;
        }
        return false;
    }

    fn matchBytes(cr: CodeRange, s: []const u8) bool {
        const n: usize = cr.len;
        if (n == 0 or n > 4 or s.len < n) return false;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const sh: u5 = @intCast((n - 1 - k) * 8);
            const lo_b: u8 = @truncate(cr.lo >> sh);
            const hi_b: u8 = @truncate(cr.hi >> sh);
            if (s[k] < lo_b or s[k] > hi_b) return false;
        }
        return true;
    }

    /// Traduce `(code, len)` a CID recorriendo la cadena `usecmap` (el hijo prevalece sobre el padre).
    pub fn lookupCid(cm: *const CMap, code: u32, len: u32) ?u32 {
        if (len < 1 or len > 4) return null;
        const idx: usize = @intCast(len - 1);
        var cur: ?*const CMap = cm;
        while (cur) |c| {
            const ranges = c.cid_by_len[idx];
            if (ranges.len > 0) {
                var lo: usize = 0;
                var hi: usize = ranges.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const cr = ranges[mid];
                    if (code < cr.lo) {
                        hi = mid;
                    } else if (code > cr.hi) {
                        lo = mid + 1;
                    } else {
                        return cr.cid +| (code - cr.lo);
                    }
                }
            }
            cur = c.parent;
        }
        return null;
    }
};

const DirEntry = struct {
    name_off: u16,
    name_len: u8,
    flags: u8,
    parent: u16,
    data_off: u32,
    comp_len: u32,
    raw_len: u32,
};

const HEADER_LEN: usize = 6;
const ENTRY_LEN: usize = 20;

fn dirCount() u16 {
    if (BLOB.len < HEADER_LEN) return 0;
    if (!std.mem.eql(u8, BLOB[0..4], "ZCM1")) return 0;
    return std.mem.readInt(u16, BLOB[4..6], .little);
}

fn readEntry(idx: usize) DirEntry {
    const off = HEADER_LEN + idx * ENTRY_LEN;
    return .{
        .name_off = std.mem.readInt(u16, BLOB[off..][0..2], .little),
        .name_len = BLOB[off + 2],
        .flags = BLOB[off + 3],
        .parent = std.mem.readInt(u16, BLOB[off + 4 ..][0..2], .little),
        .data_off = std.mem.readInt(u32, BLOB[off + 8 ..][0..4], .little),
        .comp_len = std.mem.readInt(u32, BLOB[off + 12 ..][0..4], .little),
        .raw_len = std.mem.readInt(u32, BLOB[off + 16 ..][0..4], .little),
    };
}

fn entryName(count: usize, e: DirEntry) []const u8 {
    const names_base = HEADER_LEN + count * ENTRY_LEN;
    const s = names_base + e.name_off;
    return BLOB[s .. s + e.name_len];
}

/// Busca el índice de un CMap predefinido por nombre (búsqueda binaria sobre el directorio ordenado).
pub fn findIndex(name: []const u8) ?u16 {
    const count: usize = dirCount();
    if (count == 0) return null;
    var lo: usize = 0;
    var hi: usize = count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const nm = entryName(count, readEntry(mid));
        switch (std.mem.order(u8, name, nm)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return @intCast(mid),
        }
    }
    return null;
}

pub fn has(name: []const u8) bool {
    return findIndex(name) != null;
}

/// Caché de CMaps predefinidos descomprimidos, por índice de directorio (vida ligada a `arena`).
pub const Cache = struct {
    loaded: []?*const CMap = &.{},

    pub fn deinit(self: *Cache, gpa: Allocator) void {
        if (self.loaded.len > 0) gpa.free(self.loaded);
        self.loaded = &.{};
    }

    pub fn get(self: *Cache, gpa: Allocator, arena: Allocator, name: []const u8) ?*const CMap {
        const idx = findIndex(name) orelse return null;
        return self.getByIndex(gpa, arena, idx, 0);
    }

    fn getByIndex(self: *Cache, gpa: Allocator, arena: Allocator, idx: u16, depth: u8) ?*const CMap {
        if (depth >= 8) return null;
        const count: usize = dirCount();
        if (idx >= count) return null;
        if (self.loaded.len == 0) {
            const arr = gpa.alloc(?*const CMap, count) catch return null;
            @memset(arr, null);
            self.loaded = arr;
        }
        if (self.loaded[idx]) |cm| return cm;
        const e = readEntry(idx);
        const parent: ?*const CMap = if (e.parent != 0xFFFF and e.parent < count)
            self.getByIndex(gpa, arena, e.parent, depth + 1)
        else
            null;
        const cm = decodeEntry(gpa, arena, e, parent) catch return null;
        self.loaded[idx] = cm;
        return cm;
    }
};

fn readUleb(buf: []const u8, pos: *usize) !u32 {
    var val: u32 = 0;
    var sh: u5 = 0;
    while (true) {
        if (pos.* >= buf.len) return error.InvalidData;
        const b = buf[pos.*];
        pos.* += 1;
        val |= @as(u32, b & 0x7F) << sh;
        if ((b & 0x80) == 0) return val;
        if (sh >= 28) return error.InvalidData;
        sh += 7;
    }
}

fn decodeEntry(gpa: Allocator, arena: Allocator, e: DirEntry, parent: ?*const CMap) !*const CMap {
    const start: usize = e.data_off;
    const end: usize = start + e.comp_len;
    if (end > BLOB.len) return error.InvalidData;
    const raw = try gpa.alloc(u8, e.raw_len);
    defer gpa.free(raw);
    var inf = inflate.Inflater(u8).init(BLOB[start..end]);
    const ir = try inf.run(raw, 0, null, false);
    if (ir.status != .done or ir.o != e.raw_len) return error.InvalidData;

    var pos: usize = 0;
    if (pos + 2 > raw.len) return error.InvalidData;
    const ncode = std.mem.readInt(u16, raw[pos..][0..2], .little);
    pos += 2;
    var codes: []CodeRange = &.{};
    if (ncode > 0) codes = try arena.alloc(CodeRange, ncode);
    for (codes) |*cr| {
        if (pos + 9 > raw.len) return error.InvalidData;
        const ln = raw[pos];
        const lo = std.mem.readInt(u32, raw[pos + 1 ..][0..4], .little);
        const hi = std.mem.readInt(u32, raw[pos + 5 ..][0..4], .little);
        pos += 9;
        cr.* = .{ .lo = lo, .hi = hi, .len = ln };
    }

    var cid_by_len: [4][]const CidRange = .{ &.{}, &.{}, &.{}, &.{} };
    for (0..4) |li| {
        if (pos + 4 > raw.len) return error.InvalidData;
        const ncid = std.mem.readInt(u32, raw[pos..][0..4], .little);
        pos += 4;
        if (ncid == 0) continue;
        const arr = try arena.alloc(CidRange, ncid);
        var prev_hi: u32 = 0;
        var prev_cid_end: i64 = 0;
        const ln: u8 = @intCast(li + 1);
        for (arr, 0..) |*cr, i| {
            const dlo = try readUleb(raw, &pos);
            const span = try readUleb(raw, &pos);
            const zz = try readUleb(raw, &pos);
            const dc: i64 = if ((zz & 1) == 0) @as(i64, @intCast(zz >> 1)) else -@as(i64, @intCast((zz >> 1) + 1));
            const lo: u32 = if (i == 0) dlo else prev_hi + dlo;
            const hi: u32 = lo + span;
            const cid_i64 = prev_cid_end + dc;
            const cid: u32 = if (cid_i64 >= 0) @intCast(cid_i64) else 0;
            cr.* = .{ .lo = lo, .hi = hi, .cid = cid, .len = ln };
            prev_hi = hi;
            prev_cid_end = @as(i64, cid) + @as(i64, span);
        }
        cid_by_len[li] = arr;
    }

    const cm = try arena.create(CMap);
    cm.* = .{
        .vertical = (e.flags & 1) != 0,
        .code_ranges = codes,
        .cid_by_len = cid_by_len,
        .parent = parent,
    };
    return cm;
}

test "predefined_cmap: GBK, Big5, KSC, Shift-JIS, verticales y UTF-16" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var cache = Cache{};
    defer cache.deinit(gpa);

    // Adobe-GB1 (GBK-EUC-H)
    const gbk = cache.get(gpa, arena_state.allocator(), "GBK-EUC-H") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!gbk.vertical);
    try std.testing.expectEqual(@as(?u32, 4559), gbk.lookupCid(0xd6d0, 2));
    try std.testing.expectEqual(@as(?u32, 3795), gbk.lookupCid(0xcec4, 2));
    try std.testing.expectEqual([2]u32{ 0xd6d0, 2 }, gbk.nextCode("\xd6\xd0", 0).?);

    // Adobe-CNS1 (ETen-B5-H)
    const b5 = cache.get(gpa, arena_state.allocator(), "ETen-B5-H") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 661), b5.lookupCid(0xa4a4, 2));
    try std.testing.expectEqual(@as(?u32, 5911), b5.lookupCid(0xc5e9, 2));

    // Adobe-Korea1 (KSC-EUC-H)
    const ksc = cache.get(gpa, arena_state.allocator(), "KSC-EUC-H") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 1086), ksc.lookupCid(0xb0a1, 2));
    try std.testing.expectEqual(@as(?u32, 3296), ksc.lookupCid(0xc7d1, 2));

    // Adobe-Japan1 (90ms-RKSJ-H y herencia 90ms-RKSJ-V)
    const sjis = cache.get(gpa, arena_state.allocator(), "90ms-RKSJ-H") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 3284), sjis.lookupCid(0x93fa, 2));
    try std.testing.expectEqual(@as(?u32, 3722), sjis.lookupCid(0x967b, 2));

    const sjis_v = cache.get(gpa, arena_state.allocator(), "90ms-RKSJ-V") orelse return error.TestUnexpectedResult;
    try std.testing.expect(sjis_v.vertical);
    // Hereda caracteres no sobrescritos de 90ms-RKSJ-H
    try std.testing.expectEqual(@as(?u32, 3284), sjis_v.lookupCid(0x93fa, 2));

    // Unicode UTF-16 (UniJIS-UTF16-H)
    const unijis = cache.get(gpa, arena_state.allocator(), "UniJIS-UTF16-H") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 3284), unijis.lookupCid(0x65e5, 2)); // U+65E5 '日'

    // Todos los CMaps empaquetados en predefined_cmaps.bin deben descomprimir y cargar sin errores
    const total: usize = dirCount();
    try std.testing.expect(total >= 80);
    for (0..total) |idx| {
        const cm = cache.getByIndex(gpa, arena_state.allocator(), @intCast(idx), 0) orelse return error.TestUnexpectedResult;
        _ = cm.lookupCid(0x20, 1);
    }
}
