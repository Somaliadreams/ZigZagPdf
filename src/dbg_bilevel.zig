//! Prueba de los filtros binivel (CCITTFaxDecode y JBIG2Decode): decodifica un flujo crudo a PBM.
//!   dbg-bilevel ccitt ENTRADA SALIDA.pbm K COLUMNAS FILAS [opciones]
//!       opciones: a=EncodedByteAlign e=EndOfLine b=BlackIs1 n=sin EndOfBlock
//!   dbg-bilevel jbig2 ENTRADA GLOBALES|- SALIDA.pbm [repeticiones]
//! El PBM lleva 1 = muestra 0 del filtro (negro en la convención PDF).
const std = @import("std");
const ccitt = @import("render/ccitt.zig");
const jbig2 = @import("render/jbig2.zig");
const builtin = @import("builtin");

// Ciclos de CPU del hilo (Windows): mide sin contar el tiempo expulsado de la CPU.
extern "kernel32" fn QueryThreadCycleTime(h: std.os.windows.HANDLE, c: *u64) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) std.os.windows.HANDLE;
fn cycles() u64 {
    if (builtin.os.tag != .windows) return 0;
    var c: u64 = 0;
    _ = QueryThreadCycleTime(GetCurrentThread(), &c);
    return c;
}

fn writePbm(path: []const u8, w: usize, h: usize, stride: usize, data: []const u8) !void {
    var f = try std.fs.cwd().createFile(path, .{});
    defer f.close();
    var hdr: [64]u8 = undefined;
    try f.writeAll(try std.fmt.bufPrint(&hdr, "P4\n{d} {d}\n", .{ w, h }));
    const ps = (w + 7) / 8;
    const row = try std.heap.page_allocator.alloc(u8, ps);
    defer std.heap.page_allocator.free(row);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        for (row, 0..) |*b, i| b.* = ~data[y * stride + i];
        try f.writeAll(row);
    }
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const args = try std.process.argsAlloc(gpa);
    if (args.len < 4) {
        std.debug.print("uso: dbg-bilevel ccitt|jbig2 ...\n", .{});
        return;
    }
    const data = try std.fs.cwd().readFileAlloc(gpa, args[2], 1 << 30);
    if (std.mem.eql(u8, args[1], "ccitt")) {
        var p = ccitt.Params{};
        p.k = try std.fmt.parseInt(i32, args[4], 10);
        p.columns = try std.fmt.parseInt(u32, args[5], 10);
        p.rows = try std.fmt.parseInt(u32, args[6], 10);
        if (args.len > 7) {
            for (args[7]) |c| switch (c) {
                'a' => p.encoded_byte_align = true,
                'e' => p.end_of_line = true,
                'b' => p.black_is_1 = true,
                'n' => p.end_of_block = false,
                else => {},
            };
        }
        const t0 = std.time.nanoTimestamp();
        const out = try ccitt.decode(gpa, data, p);
        const t1 = std.time.nanoTimestamp();
        const stride = (p.columns + 7) / 8;
        const h = out.len / stride;
        std.debug.print("{d}x{d} {d:.3} ms\n", .{ p.columns, h, @as(f64, @floatFromInt(t1 - t0)) / 1e6 });
        try writePbm(args[3], p.columns, h, stride, out);
    } else {
        jbig2.prof = std.process.hasEnvVarConstant("ZPDF_JB2PROF");
        const glob: ?[]const u8 = if (std.mem.eql(u8, args[3], "-")) null else try std.fs.cwd().readFileAlloc(gpa, args[3], 1 << 30);
        const reps: usize = if (args.len > 5) try std.fmt.parseInt(usize, args[5], 10) else 1;
        var best: i128 = std.math.maxInt(i128);
        var bestc: u64 = std.math.maxInt(u64);
        var bm: jbig2.Bitmap = undefined;
        var i: usize = 0;
        while (i < reps) : (i += 1) {
            const c0 = cycles();
            const t0 = std.time.nanoTimestamp();
            bm = try jbig2.decode(gpa, data, glob);
            const t1 = std.time.nanoTimestamp();
            bestc = @min(bestc, cycles() - c0);
            best = @min(best, t1 - t0);
            if (i + 1 < reps) gpa.free(bm.data);
        }
        std.debug.print("{d}x{d} {d:.3} ms {d:.2} Mciclos\n", .{ bm.w, bm.h, @as(f64, @floatFromInt(best)) / 1e6, @as(f64, @floatFromInt(bestc)) / 1e6 });
        try writePbm(args[4], bm.w, bm.h, bm.stride, bm.data);
    }
}
