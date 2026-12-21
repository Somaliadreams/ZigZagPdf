//! Medición de memoria (solo con `zig build -Dmemtrack=true`; ver heap.zig).
//! Envuelve los asignadores del motor: cuenta bytes vivos y, para bloques >= BIG, guarda la pila
//! de quien los pidió. Cuando el total vivo marca un pico nuevo (+2 MB), fotografía los bloques
//! grandes agrupados por pila. `report` imprime esa foto (zpdf-arena lo llama con ZPDF_MEMREP).
const std = @import("std");

const BIG: usize = 32 << 10;
const NF = 10;
const CAP = 1 << 16;

const Ent = struct { ptr: usize = 0, len: usize = 0, st: [NF]usize = .{0} ** NF };
var table: [CAP]Ent = [_]Ent{.{}} ** CAP;
var lock: std.Thread.Mutex = .{};
var live = std.atomic.Value(isize).init(0);
var live_small = std.atomic.Value(isize).init(0);
var peak: isize = 0;
var snap_at: isize = 0;

const Agg = struct { st: [NF]usize, bytes: usize, n: usize };
var snap: [512]Agg = undefined;
var snap_n: usize = 0;
var snap_total: isize = 0;
var snap_small: isize = 0;

fn slot(p: usize) usize {
    return (p >> 4) *% 0x9E3779B97F4A7C15 >> 48 & (CAP - 1);
}

fn put(p: usize, n: usize, st: [NF]usize) void {
    var i = slot(p);
    while (table[i].ptr != 0 and table[i].ptr != 1) i = (i + 1) & (CAP - 1);
    table[i] = .{ .ptr = p, .len = n, .st = st };
}

fn del(p: usize) ?usize {
    var i = slot(p);
    while (table[i].ptr != 0) : (i = (i + 1) & (CAP - 1)) {
        if (table[i].ptr == p) {
            const n = table[i].len;
            table[i].ptr = 1; // lápida
            return n;
        }
    }
    return null;
}

fn unrec(m: []u8) void {
    if (m.len >= BIG) {
        _ = del(@intFromPtr(m.ptr));
    } else _ = live_small.fetchSub(@intCast(m.len), .monotonic);
}

fn takeSnap(total: isize) void {
    snap_n = 0;
    for (table) |e| {
        if (e.ptr <= 1) continue;
        var k: usize = 0;
        while (k < snap_n) : (k += 1) if (std.mem.eql(usize, &snap[k].st, &e.st)) break;
        if (k == snap_n) {
            if (snap_n == snap.len) continue;
            snap[k] = .{ .st = e.st, .bytes = 0, .n = 0 };
            snap_n += 1;
        }
        snap[k].bytes += e.len;
        snap[k].n += 1;
    }
    snap_total = total;
    snap_small = live_small.load(.monotonic);
}

fn stack(ra: usize) [NF]usize {
    var st: [NF]usize = .{0} ** NF;
    if (@import("builtin").os.tag != .windows) {
        // fuera de Windows, solo quien llamó
        st[0] = ra;
        return st;
    }
    var raw: [NF + 3]usize = .{0} ** (NF + 3);
    const n = std.os.windows.ntdll.RtlCaptureStackBackTrace(2, NF + 3, @ptrCast(&raw), null);
    _ = n;
    @memcpy(&st, raw[0..NF]);
    return st;
}

fn after(delta: isize) void {
    const t = live.fetchAdd(delta, .monotonic) + delta;
    if (t > peak) {
        peak = t;
        if (t > snap_at + (2 << 20)) {
            snap_at = t;
            takeSnap(t);
        }
    }
}

fn backing(ctx: *anyopaque) std.mem.Allocator {
    return @as(*const std.mem.Allocator, @ptrCast(@alignCast(ctx))).*;
}

fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
    const p = backing(ctx).rawAlloc(n, a, ra) orelse return null;
    if (n >= BIG) {
        const st = stack(@returnAddress());
        lock.lock();
        defer lock.unlock();
        put(@intFromPtr(p), n, st);
        after(@intCast(n));
    } else {
        _ = live_small.fetchAdd(@intCast(n), .monotonic);
        lock.lock();
        defer lock.unlock();
        after(@intCast(n));
    }
    return p;
}

fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
    if (!backing(ctx).rawResize(m, a, n, ra)) return false;
    track(m, n, @returnAddress());
    return true;
}

fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
    const p = backing(ctx).rawRemap(m, a, n, ra) orelse return null;
    lock.lock();
    unrec(m);
    after(-@as(isize, @intCast(m.len)));
    lock.unlock();
    lock.lock();
    defer lock.unlock();
    if (n >= BIG) put(@intFromPtr(p), n, stack(@returnAddress())) else _ = live_small.fetchAdd(@intCast(n), .monotonic);
    after(@intCast(n));
    return p;
}

fn track(m: []u8, n: usize, ra0: usize) void {
    lock.lock();
    defer lock.unlock();
    unrec(m);
    if (n >= BIG) put(@intFromPtr(m.ptr), n, stack(ra0)) else _ = live_small.fetchAdd(@intCast(n), .monotonic);
    after(@as(isize, @intCast(n)) - @as(isize, @intCast(m.len)));
}

fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
    lock.lock();
    unrec(m);
    after(-@as(isize, @intCast(m.len)));
    lock.unlock();
    backing(ctx).rawFree(m, a, ra);
}

const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
const smp_backing: std.mem.Allocator = std.heap.smp_allocator;
const page_backing: std.mem.Allocator = std.heap.page_allocator;
pub const smp: std.mem.Allocator = .{ .ptr = @constCast(@ptrCast(&smp_backing)), .vtable = &vtable };
pub const page: std.mem.Allocator = .{ .ptr = @constCast(@ptrCast(&page_backing)), .vtable = &vtable };

pub fn report() void {
    lock.lock();
    defer lock.unlock();
    // ordena por bytes
    std.mem.sort(Agg, snap[0..snap_n], {}, struct {
        fn lt(_: void, x: Agg, y: Agg) bool {
            return x.bytes > y.bytes;
        }
    }.lt);
    std.debug.print("\n=== pico de memoria del asignador: {d} MB (pequeños <32K: {d} MB) ===\n", .{ snap_total >> 20, snap_small >> 20 });
    const di = std.debug.getSelfDebugInfo() catch null;
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stderr().writerStreaming(&buf);
    for (snap[0..@min(snap_n, 14)]) |s| {
        if (s.bytes < (1 << 20)) break;
        w.interface.print("--- {d} MB en {d} bloques\n", .{ s.bytes >> 20, s.n }) catch {};
        if (di) |d| {
            for (s.st) |a| {
                if (a == 0) break;
                std.debug.printSourceAtAddress(d, &w.interface, a -| 1, .no_color) catch {};
            }
        }
        w.interface.flush() catch {};
    }
}
