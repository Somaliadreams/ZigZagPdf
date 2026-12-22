const std = @import("std");
const inflate = @import("inflate.zig");
const interp = @import("render/interp.zig");
const gpa = @import("heap.zig").gpa;
const WIN = 32768;
fn rd(p: []const u8) ![]u8 {
    return std.fs.cwd().readFileAlloc(std.heap.page_allocator, p, 1 << 31);
}
fn ms(t: *std.time.Timer) f64 {
    return @as(f64, @floatFromInt(t.lap())) / 1e6;
}
pub fn main() !void {
    const a = try std.process.argsAlloc(std.heap.page_allocator);
    const z = (try rd(a[1]))[2..];
    const pg = std.heap.page_allocator;
    var inf = inflate.Inflater(u8).init(z);
    const out = try pg.alloc(u8, 540 << 20);
    var o: usize = 0;
    var st: std.ArrayList(u64) = .empty;
    while (true) {
        try st.append(gpa, inf.bitPos());
        const r = try inf.run(out, o, null, true);
        o = r.o;
        if (r.status == .done) break;
    }
    var sy: [2]inflate.Syms = undefined;
    for (&sy) |*x| {
        x.* = .{ .lits = try pg.alloc(u8, 4 << 20), .seqs = try pg.alloc(u32, 1 << 20) };
        @memset(x.lits, 0);
        @memset(x.seqs, 0);
    }
    const S = st.items;
    const D = 10;
    for (0..3) |_| {
        var t = try std.time.Timer.start();
        var i: usize = 0;
        var n1: usize = 0;
        var h1: u64 = 0;
        while (i + D < S.len) : (i += D) {
            var f = inflate.Inflater(u8).init(z);
            f.seekBit(S[i]);
            sy[0].clear();
            _ = try inflate.decodeSyms(&f, &sy[0], S[i + D]);
            n1 += sy[0].ns;
            h1 +%= sy[0].seqs[sy[0].ns / 2] +% sy[0].seqs[sy[0].ns - 1] +% sy[0].nl;
        }
        const t1 = ms(&t);
        i = 0;
        var n2: usize = 0;
        var h2: u64 = 0;
        while (i + D < S.len) : (i += 2 * D) {
            var f: [2]inflate.Inflater(u8) = undefined;
            var lim: [2]u64 = undefined;
            for (0..2) |k| {
                f[k] = inflate.Inflater(u8).init(z);
                const q = @min(i + k * D, S.len - 1 - D);
                f[k].seekBit(S[q]);
                lim[k] = S[q + D];
                sy[k].clear();
            }
            const r = inflate.decodeSyms2(.{ &f[0], &f[1] }, .{ &sy[0], &sy[1] }, lim);
            _ = try r.r;
            const w = 1 - r.k;
            _ = try inflate.decodeSyms(&f[w], &sy[w], lim[w]);
            for (&sy) |*x| {
                n2 += x.ns;
                h2 +%= x.seqs[x.ns / 2] +% x.seqs[x.ns - 1] +% x.nl;
            }
        }
        std.debug.print("uno {d:.0} ms ({d} {x}), dos {d:.0} ms ({d} {x})\n", .{ t1, n1, h1, ms(&t), n2, h2 });
    }
}
