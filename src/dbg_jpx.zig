//! Prueba del decodificador JPEG 2000:
//!   dbg-jpx ENTRADA.jp2|.j2k|.jpx SALIDA [--reduce N] [--bench K]
//! Escribe PGM (1 canal), PPM (3) o PAM (2 y 4 canales) y muestra el tiempo de decodificación
//! (con --bench, el mejor de K repeticiones).
const std = @import("std");
const jpx = @import("render/jpx.zig");

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const args = try std.process.argsAlloc(gpa);
    if (args.len < 3) {
        std.debug.print("uso: dbg-jpx ENTRADA SALIDA [--reduce N] [--bench K]\n", .{});
        std.process.exit(2);
    }
    var reduce: u8 = 0;
    var bench: usize = 1;
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--reduce")) reduce = try std.fmt.parseInt(u8, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--bench")) bench = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    const data = try std.fs.cwd().readFileAlloc(gpa, args[1], 1 << 30);
    var best: i128 = std.math.maxInt(i128);
    var img: jpx.Image = undefined;
    for (0..@max(bench, 1)) |k| {
        if (k > 0) gpa.free(img.data);
        const t0 = std.time.nanoTimestamp();
        img = jpx.decode(gpa, data, .{ .reduce = reduce }) catch |e| {
            std.debug.print("error: {s}\n", .{@errorName(e)});
            std.process.exit(1);
        };
        const t1 = std.time.nanoTimestamp();
        best = @min(best, t1 - t0);
    }
    std.debug.print("{d}x{d} nc {d} alpha {} {d:.2} ms\n", .{ img.w, img.h, img.nc, img.has_alpha, @as(f64, @floatFromInt(best)) / 1e6 });
    var hdr_buf: [160]u8 = undefined;
    const hdr = switch (img.nc) {
        1 => try std.fmt.bufPrint(&hdr_buf, "P5\n{d} {d}\n255\n", .{ img.w, img.h }),
        3 => try std.fmt.bufPrint(&hdr_buf, "P6\n{d} {d}\n255\n", .{ img.w, img.h }),
        else => try std.fmt.bufPrint(&hdr_buf, "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH {d}\nMAXVAL 255\nTUPLTYPE {s}\nENDHDR\n", .{
            img.w, img.h, img.nc, switch (img.nc) {
                2 => "GRAYSCALE_ALPHA",
                4 => if (img.has_alpha) "RGB_ALPHA" else "CMYK",
                else => "UNKNOWN",
            },
        }),
    };
    var f = try std.fs.cwd().createFile(args[2], .{});
    defer f.close();
    try f.writeAll(hdr);
    try f.writeAll(img.data);
}

test {
    _ = jpx;
}
