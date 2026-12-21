//! Prueba del decodificador JPEG: dbg-jpeg ENTRADA.jpg SALIDA.raw (escribe w, h, nc y las muestras)
const std = @import("std");
const jpeg = @import("render/jpeg.zig");

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const args = try std.process.argsAlloc(gpa);
    const data = try std.fs.cwd().readFileAlloc(gpa, args[1], 1 << 30);
    const t0 = std.time.nanoTimestamp();
    const img = try jpeg.decode(gpa, data);
    const t1 = std.time.nanoTimestamp();
    std.debug.print("{d}x{d} nc {d} adobe {} {d} ms\n", .{ img.w, img.h, img.nc, img.adobe_inverted, @divTrunc(t1 - t0, 1000000) });
    var f = try std.fs.cwd().createFile(args[2], .{});
    defer f.close();
    var hdr: [12]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(img.w), .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(img.h), .little);
    std.mem.writeInt(u32, hdr[8..12], @intCast(img.nc), .little);
    try f.writeAll(&hdr);
    try f.writeAll(img.data);
}
