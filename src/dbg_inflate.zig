const std = @import("std");
const zpdf = @import("zpdf");
pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    const args = try std.process.argsAlloc(gpa);
    const mf = try zpdf.platform.MappedFile.open(gpa, args[1]);
    const off = try std.fmt.parseInt(usize, args[2], 10);
    const len = try std.fmt.parseInt(usize, args[3], 10);
    const z = mf.data[off .. off + len];
    if (args.len > 4) {
        const Sink = struct {
            n: usize = 0,
            sum: u64 = 0,
            pub fn consume(sk: *@This(), b: []const u8) !void {
                sk.n += b.len;
                sk.sum +%= b[0];
                if (sk.n > (2 << 30)) return error.Basta;
            }
        };
        var sk = Sink{};
        const t0 = std.time.nanoTimestamp();
        _ = zpdf.pinflate.run(gpa, z[zpdf.inflate.skipZlibHeader(z)..], &sk) catch {};
        const dt = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1e9;
        std.debug.print("paralelo: {d} MB en {d:.2} s = {d:.0} MB/s\n", .{ sk.n >> 20, dt, @as(f64, @floatFromInt(sk.n)) / 1e6 / dt });
        return;
    }
    var inf = zpdf.inflate.Inflater(u8).init(z[zpdf.inflate.skipZlibHeader(z)..]);
    const WIN = 32768;
    const buf = try gpa.alloc(u8, WIN + (4 << 20));
    var o: usize = 0;
    var total: usize = 0;
    var sum: u64 = 0;
    const t0 = std.time.nanoTimestamp();
    while (true) {
        if (o > WIN) {
            std.mem.copyForwards(u8, buf[0..WIN], buf[o - WIN .. o]);
            o = WIN;
        }
        const r = try inf.run(buf, o, null, false);
        total += r.o - o;
        sum +%= buf[o];
        o = r.o;
        if (r.status == .done) break;
        if (total > (2 << 30)) break;
    }
    const dt = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1e9;
    std.debug.print("{d} MB en {d:.2} s = {d:.0} MB/s (entrada {d} MB) {d}\n", .{ total >> 20, dt, @as(f64, @floatFromInt(total)) / 1e6 / dt, inf.pos >> 20, sum });
}
