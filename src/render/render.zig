//! Punto de entrada del renderizador.
const std = @import("std");
pub const interp = @import("interp.zig");
const canvas = @import("canvas.zig");

pub const Renderer = interp.Renderer;
pub const Pixmap = canvas.Pixmap;

/// Escribe el pixmap como PPM (P6), compuesto sobre blanco.
pub fn writePPM(gpa: std.mem.Allocator, pix: *const Pixmap, path: []const u8) !void {
    const f = try std.fs.cwd().createFile(path, .{});
    defer f.close();
    const w = pix.r.w();
    const h = pix.r.h();
    var hdr: [64]u8 = undefined;
    try f.writeAll(try std.fmt.bufPrint(&hdr, "P6\n{d} {d}\n255\n", .{ w, h }));
    const rows = @min(h, 256);
    const buf = try gpa.alloc(u8, w * 3 * @max(rows, 1));
    defer gpa.free(buf);
    var y: usize = 0;
    while (y < h) {
        const n = @min(rows, h - y);
        for (0..n * w) |i| {
            const p = pix.data[(y * w) * 4 + i * 4 ..][0..4];
            const k: u32 = 255 - @as(u32, p[3]);
            inline for (0..3) |c| buf[i * 3 + c] = @intCast(@min(255, @as(u32, p[c]) + k));
        }
        try f.writeAll(buf[0 .. n * w * 3]);
        y += n;
    }
}
pub const raster = @import("raster.zig");
pub const jit = @import("jit.zig");
