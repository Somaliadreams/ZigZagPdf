//! dbg-cff: herramienta de depuración del lector CFF (src/render/cff.zig).
//!
//!   dbg-cff info   fuente.cff|.otf             -> glifos, nombres y avances
//!   dbg-cff render fuente tam dir nombre...     -> un PGM por glifo (nombre o #gid)
//!   dbg-cff stress fuente [vueltas]             -> contornos de todos los glifos, con tiempo
//!   dbg-cff fuzz   fuente [vueltas]             -> mutaciones aleatorias: no debe reventar
//!
//! El PGM mide 2*tam x 2*tam píxeles con el origen del glifo en (0.5*tam, 1.4*tam), igual
//! que el guion de comparación con FreeType (anchor "ls" de PIL).
const std = @import("std");
const cff = @import("render/cff.zig");
const geom = @import("render/geom.zig");
const Path = geom.Path;

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len < 3) {
        std.debug.print("uso: dbg-cff info|render|stress|fuzz fuente ...\n", .{});
        return;
    }
    const data = try std.fs.cwd().readFileAlloc(gpa, args[2], 64 << 20);
    defer gpa.free(data);
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "fuzz")) {
        const n = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 200;
        return fuzz(gpa, data, n);
    }
    var f = try cff.Font.parse(gpa, data);
    defer f.deinit(gpa);
    if (std.mem.eql(u8, cmd, "info")) {
        std.debug.print("glifos {d} cid {} matriz {any}\n", .{ f.numGlyphs(), f.isCid(), f.fontMatrix(0) });
        var g: u32 = 0;
        while (g < f.numGlyphs()) : (g += 1) {
            std.debug.print("{d}\t{s}\t{d:.3}\n", .{ g, f.glyphName(g), f.advance(g) });
        }
        var code: u32 = 0;
        while (code < 256) : (code += 1) {
            const eg = f.encodingGid(@intCast(code));
            if (eg != 0) std.debug.print("enc {d} -> {d}\n", .{ code, eg });
        }
    } else if (std.mem.eql(u8, cmd, "render")) {
        if (args.len < 5) return error.FaltanArgumentos;
        const size = try std.fmt.parseFloat(f64, args[3]);
        const dir = args[4];
        for (args[5..], 0..) |name, k| {
            const gid: u32 = if (name.len > 1 and name[0] == '#')
                try std.fmt.parseInt(u32, name[1..], 10)
            else
                f.glyphByName(name);
            var p: Path = .{};
            defer p.deinit(gpa);
            const s = size / 1000;
            try f.outline(gpa, gid, &p, .{ s, 0, 0, -s, 0.5 * size, 1.4 * size });
            const dim: usize = @intFromFloat(2 * size);
            const img = try raster(gpa, &p, dim, dim);
            defer gpa.free(img);
            var nbuf: [512]u8 = undefined;
            const fname = try std.fmt.bufPrint(&nbuf, "{s}/{d}.pgm", .{ dir, k });
            var file = try std.fs.cwd().createFile(fname, .{});
            defer file.close();
            var hbuf: [64]u8 = undefined;
            try file.writeAll(try std.fmt.bufPrint(&hbuf, "P5\n{d} {d}\n255\n", .{ dim, dim }));
            try file.writeAll(img);
            std.debug.print("{s}\t{d}\t{d:.3}\n", .{ name, gid, f.advance(gid) });
        }
    } else if (std.mem.eql(u8, cmd, "stress")) {
        const n = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 10;
        var p: Path = .{};
        defer p.deinit(gpa);
        var timer = try std.time.Timer.start();
        var pts: usize = 0;
        for (0..n) |_| {
            var g: u32 = 0;
            while (g < f.numGlyphs()) : (g += 1) {
                p.reset();
                try f.outline(gpa, g, &p, .{ 1, 0, 0, 1, 0, 0 });
                pts += p.pts.items.len;
            }
        }
        const ns = timer.read();
        const total = n * f.numGlyphs();
        std.debug.print("{d} glifos x {d}: {d:.1} ns/glifo, {d} puntos\n", .{ f.numGlyphs(), n, @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(total)), pts / n });
    } else return error.OrdenDesconocida;
}

fn fuzz(gpa: std.mem.Allocator, data: []const u8, n: usize) !void {
    const buf = try gpa.dupe(u8, data);
    defer gpa.free(buf);
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rnd = prng.random();
    var p: Path = .{};
    defer p.deinit(gpa);
    var parsed: usize = 0;
    var glyphs: usize = 0;
    for (0..n) |it| {
        @memcpy(buf, data);
        const nmut = 1 + rnd.uintLessThan(usize, 20);
        for (0..nmut) |_| buf[rnd.uintLessThan(usize, buf.len)] = rnd.int(u8);
        const len = if (it % 4 == 0) rnd.uintLessThan(usize, buf.len) else buf.len;
        var f = cff.Font.parse(gpa, buf[0..len]) catch continue;
        defer f.deinit(gpa);
        parsed += 1;
        var g: u32 = 0;
        while (g < f.numGlyphs()) : (g += 1) {
            p.reset();
            try f.outline(gpa, g, &p, .{ 1, 0, 0, 1, 0, 0 });
            _ = f.advance(g);
            glyphs += 1;
        }
        _ = f.glyphByName("a");
        for (0..256) |code| _ = f.encodingGid(@intCast(code));
    }
    std.debug.print("fuzz: {d} vueltas, {d} analizadas, {d} glifos sin fallos\n", .{ n, parsed, glyphs });
}

/// Rasterizador sencillo de comprobación: regla de bobinado no nulo con 16x16 muestras por
/// píxel; las curvas se aplanan en 24 segmentos.
fn raster(gpa: std.mem.Allocator, p: *const Path, w: usize, h: usize) ![]u8 {
    const Edge = struct { x0: f64, y0: f64, x1: f64, y1: f64 };
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(gpa);
    var cur = [2]f64{ 0, 0 };
    var start = cur;
    var pi: usize = 0;
    for (p.verbs.items) |v| {
        switch (v) {
            .move => {
                if (cur[0] != start[0] or cur[1] != start[1]) try edges.append(gpa, .{ .x0 = cur[0], .y0 = cur[1], .x1 = start[0], .y1 = start[1] });
                cur = p.pts.items[pi];
                start = cur;
                pi += 1;
            },
            .line => {
                const q = p.pts.items[pi];
                pi += 1;
                try edges.append(gpa, .{ .x0 = cur[0], .y0 = cur[1], .x1 = q[0], .y1 = q[1] });
                cur = q;
            },
            .curve => {
                const c1 = p.pts.items[pi];
                const c2 = p.pts.items[pi + 1];
                const e = p.pts.items[pi + 2];
                pi += 3;
                var prev = cur;
                for (1..25) |k| {
                    const t = @as(f64, @floatFromInt(k)) / 24;
                    const u = 1 - t;
                    const nx = u * u * u * cur[0] + 3 * u * u * t * c1[0] + 3 * u * t * t * c2[0] + t * t * t * e[0];
                    const ny = u * u * u * cur[1] + 3 * u * u * t * c1[1] + 3 * u * t * t * c2[1] + t * t * t * e[1];
                    try edges.append(gpa, .{ .x0 = prev[0], .y0 = prev[1], .x1 = nx, .y1 = ny });
                    prev = .{ nx, ny };
                }
                cur = e;
            },
            .close => {
                if (cur[0] != start[0] or cur[1] != start[1]) try edges.append(gpa, .{ .x0 = cur[0], .y0 = cur[1], .x1 = start[0], .y1 = start[1] });
                cur = start;
            },
        }
    }
    if (cur[0] != start[0] or cur[1] != start[1]) try edges.append(gpa, .{ .x0 = cur[0], .y0 = cur[1], .x1 = start[0], .y1 = start[1] });

    const ss = 16;
    const cov = try gpa.alloc(u32, w * h);
    defer gpa.free(cov);
    @memset(cov, 0);
    const Cross = struct { x: f64, d: i32 };
    var xs: std.ArrayList(Cross) = .empty;
    defer xs.deinit(gpa);
    for (0..h * ss) |sy| {
        const y = (@as(f64, @floatFromInt(sy)) + 0.5) / ss;
        xs.clearRetainingCapacity();
        for (edges.items) |e| {
            if (e.y0 == e.y1) continue;
            const up = e.y1 > e.y0;
            const ya = if (up) e.y0 else e.y1;
            const yb = if (up) e.y1 else e.y0;
            if (y < ya or y >= yb) continue;
            const t = (y - e.y0) / (e.y1 - e.y0);
            try xs.append(gpa, .{ .x = e.x0 + t * (e.x1 - e.x0), .d = if (up) 1 else -1 });
        }
        std.mem.sort(Cross, xs.items, {}, struct {
            fn lt(_: void, a: Cross, b: Cross) bool {
                return a.x < b.x;
            }
        }.lt);
        var wind: i32 = 0;
        const row = (sy / ss) * w;
        for (xs.items, 0..) |cx, k| {
            wind += cx.d;
            if (wind != 0 and k + 1 < xs.items.len) {
                const xa = std.math.clamp(@round(cx.x * ss), 0, @as(f64, @floatFromInt(w * ss)));
                const xb = std.math.clamp(@round(xs.items[k + 1].x * ss), 0, @as(f64, @floatFromInt(w * ss)));
                var sx: usize = @intFromFloat(xa);
                const end: usize = @intFromFloat(xb);
                while (sx < end) : (sx += 1) cov[row + sx / ss] += 1;
            }
        }
    }
    const img = try gpa.alloc(u8, w * h);
    for (img, cov) |*o, cv| o.* = @intCast(@min(255, (cv * 255 + 128) / (ss * ss)));
    return img;
}
