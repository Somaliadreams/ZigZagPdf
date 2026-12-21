const std = @import("std");
const zpdf = @import("zpdf");
pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    const args = try std.process.argsAlloc(gpa);
    const src = try std.fs.cwd().readFileAlloc(gpa, args[1], 1 << 30);
    const prog = try zpdf.ps.parse(gpa, src);
    const code = prog.code;
    var t0 = std.time.nanoTimestamp();
    const c = zpdf.psc.compile(gpa, code, 2, 3) catch |e| {
        std.debug.print("compile error {s}\n", .{@errorName(e)});
        return;
    };
    var t1 = std.time.nanoTimestamp();
    std.debug.print("compile {d} ms, count {d}\n", .{ @divTrunc(t1 - t0, 1000000), c.count });
    const pts = [_][2]f64{ .{ -0.5, 0.0 }, .{ 0.3, 0.5 }, .{ -2.0, 1.0 }, .{ 0.25, 0.0 }, .{-0.75, 0.1} };
    for (pts) |p| {
        var out: [3]f64 = undefined;
        c.evalOne(&p, &out);
        var o2: [3]f64 = undefined;
        _ = &o2;
        std.debug.print("{d} {d} -> {d} {d} {d}\n", .{ p[0], p[1], out[0], out[1], out[2] });
    }
    // lote de 1000x1000
    const n: usize = 1000 * 1000;
    const in = try gpa.alloc(f64, n * 2);
    const out = try gpa.alloc(f64, n * 3);
    for (0..1000) |y| for (0..1000) |x| {
        in[(y * 1000 + x) * 2] = -2.1 + 2.8 * @as(f64, @floatFromInt(x)) / 1000;
        in[(y * 1000 + x) * 2 + 1] = -1.4 + 2.8 * @as(f64, @floatFromInt(y)) / 1000;
    };
    t0 = std.time.nanoTimestamp();
    c.evalBatch(in, out, n);
    t1 = std.time.nanoTimestamp();
    std.debug.print("batch 1M: {d} ms\n", .{@divTrunc(t1 - t0, 1000000)});
}
