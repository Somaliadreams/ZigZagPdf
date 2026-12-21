//! Herramienta de depuración de fuentes Type 1: carga una fuente (PFA/PFB o el /FontFile de un
//! PDF), dibuja con un rasterizador propio sencillo los glifos de su codificación y los vuelca en
//! un fichero para compararlos con FreeType.
//!   dbg-t1 <fuente> <px_por_em> <salida.bin>
//! Formato de salida: "T1DB", u32 ancho, u32 alto, u32 x_origen, u32 y_origen y, por glifo,
//! u8 código, f32 avance en px y ancho*alto bytes de cobertura (fila 0 arriba).
//!   dbg-t1 <fuente> fuzz [rondas]   (estropea bytes al azar y comprueba que nada revienta)
const std = @import("std");
const type1 = @import("render/type1.zig");
const geom = @import("render/geom.zig");

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    const args = try std.process.argsAlloc(gpa);
    if (args.len < 4) {
        std.debug.print("uso: dbg-t1 <fuente> <px_por_em> <salida.bin>\n", .{});
        return;
    }
    const data = try std.fs.cwd().readFileAlloc(gpa, args[1], 1 << 28);
    if (std.mem.eql(u8, args[2], "fuzz")) return fuzz(gpa, data, if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 2000);
    const size = try std.fmt.parseFloat(f64, args[2]);

    var t0 = std.time.nanoTimestamp();
    var font = type1.Font.parse(gpa, data) catch |e| {
        std.debug.print("error al leer la fuente: {s}\n", .{@errorName(e)});
        return;
    };
    defer font.deinit(gpa);
    var t1 = std.time.nanoTimestamp();
    const fmx = font.fontMatrix();
    std.debug.print("glifos {d}, subrs {d}, lenIV {d}, FontMatrix [{d} {d} {d} {d}], estándar {}, lectura {d} us\n", .{
        font.numGlyphs(), font.subrs.len, font.len_iv, fmx[0], fmx[1], fmx[2], fmx[3], font.std_encoding, @divTrunc(t1 - t0, 1000),
    });

    // Velocidad: todos los contornos 20 veces.
    var path: geom.Path = .{};
    defer path.deinit(gpa);
    var nverbs: usize = 0;
    t0 = std.time.nanoTimestamp();
    for (0..20) |_| {
        for (0..font.numGlyphs()) |g| {
            path.reset();
            try font.outline(gpa, @intCast(g), &path, .{ 1, 0, 0, 1, 0, 0 });
            nverbs += path.verbs.items.len;
        }
    }
    t1 = std.time.nanoTimestamp();
    std.debug.print("contornos: {d} ns/glifo ({d} verbos)\n", .{ @divTrunc(t1 - t0, 20 * @as(i128, font.numGlyphs())), nverbs / 20 });

    const W: u32 = @intFromFloat(@ceil(size * 2.2));
    const H: u32 = @intFromFloat(@ceil(size * 2.2));
    const ox: u32 = @intFromFloat(@round(size * 0.5));
    const oy: u32 = @intFromFloat(@round(size * 1.5));
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "T1DB");
    for ([_]u32{ W, H, ox, oy }) |v| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try out.appendSlice(gpa, &b);
    }
    const img = try gpa.alloc(u8, W * H);
    var count: usize = 0;
    for (0..256) |c| {
        const gid = font.encodingGid(@intCast(c));
        if (gid == 0) continue;
        path.reset();
        const s = size / 1000;
        try font.outline(gpa, gid, &path, .{ s, 0, 0, -s, @floatFromInt(ox), @floatFromInt(oy) });
        try raster(gpa, &path, img, W, H);
        try out.append(gpa, @intCast(c));
        var b: [4]u8 = undefined;
        const adv: f32 = @floatCast(font.advance(gid) * s);
        std.mem.writeInt(u32, &b, @bitCast(adv), .little);
        try out.appendSlice(gpa, &b);
        try out.appendSlice(gpa, img);
        count += 1;
    }
    try std.fs.cwd().writeFile(.{ .sub_path = args[3], .data = out.items });
    std.debug.print("{d} glifos dibujados en {s}\n", .{ count, args[3] });
}

fn fuzz(gpa: std.mem.Allocator, data: []const u8, rounds: u32) !void {
    const copy = try gpa.dupe(u8, data);
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    var path: geom.Path = .{};
    var ok: u32 = 0;
    var verbs: usize = 0;
    for (0..rounds) |r| {
        @memcpy(copy, data);
        const nflip = 1 + rnd.uintLessThan(u32, 16);
        for (0..nflip) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
        const cut = if (r % 4 == 0) rnd.uintLessThan(usize, copy.len) else copy.len;
        var f = type1.Font.parse(gpa, copy[0..cut]) catch continue;
        defer f.deinit(gpa);
        ok += 1;
        for (0..f.numGlyphs() + 2) |g| {
            path.reset();
            try f.outline(gpa, @intCast(g), &path, .{ 1, 0, 0, 1, 0, 0 });
            verbs += path.verbs.items.len;
            _ = f.advance(@intCast(g));
        }
        for (0..256) |c| _ = f.encodingGid(@intCast(c));
    }
    // Charstrings ya descifrados estropeados: ejercita el intérprete.
    for (0..rounds) |_| {
        var f = try type1.Font.parse(gpa, data);
        defer f.deinit(gpa);
        for (0..64) |_| {
            const subr = rnd.boolean() and f.subrs.len > 0;
            const cs = if (subr) f.subrs[rnd.uintLessThan(usize, f.subrs.len)] else f.glyphs.items[rnd.uintLessThan(usize, f.glyphs.items.len)].cs;
            if (cs.len == 0) continue;
            @constCast(cs)[rnd.uintLessThan(usize, cs.len)] = rnd.int(u8);
        }
        for (0..f.numGlyphs()) |g| {
            path.reset();
            try f.outline(gpa, @intCast(g), &path, .{ 1, 0, 0, 1, 0, 0 });
            verbs += path.verbs.items.len;
            _ = f.advance(@intCast(g));
        }
    }
    std.debug.print("fuzz: {d} rondas, {d} fuentes leídas, {d} verbos\n", .{ rounds, ok, verbs });
}

const Seg = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

/// Relleno no nulo con 16 subfilas por píxel y cobertura horizontal exacta.
fn raster(gpa: std.mem.Allocator, p: *const geom.Path, img: []u8, W: u32, H: u32) !void {
    var segs: std.ArrayList(Seg) = .empty;
    defer segs.deinit(gpa);
    var k: usize = 0;
    var cx: f64 = 0;
    var cy: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    for (p.verbs.items) |v| {
        switch (v) {
            .move => {
                if (cx != sx or cy != sy) try segs.append(gpa, .{ .x0 = cx, .y0 = cy, .x1 = sx, .y1 = sy });
                cx = p.pts.items[k][0];
                cy = p.pts.items[k][1];
                sx = cx;
                sy = cy;
                k += 1;
            },
            .line => {
                const q = p.pts.items[k];
                try segs.append(gpa, .{ .x0 = cx, .y0 = cy, .x1 = q[0], .y1 = q[1] });
                cx = q[0];
                cy = q[1];
                k += 1;
            },
            .curve => {
                const a = p.pts.items[k];
                const b = p.pts.items[k + 1];
                const c = p.pts.items[k + 2];
                const n = 24;
                var px = cx;
                var py = cy;
                for (1..n + 1) |i| {
                    const t: f64 = @as(f64, @floatFromInt(i)) / n;
                    const u = 1 - t;
                    const x = u * u * u * cx + 3 * u * u * t * a[0] + 3 * u * t * t * b[0] + t * t * t * c[0];
                    const y = u * u * u * cy + 3 * u * u * t * a[1] + 3 * u * t * t * b[1] + t * t * t * c[1];
                    try segs.append(gpa, .{ .x0 = px, .y0 = py, .x1 = x, .y1 = y });
                    px = x;
                    py = y;
                }
                cx = c[0];
                cy = c[1];
                k += 3;
            },
            .close => {
                if (cx != sx or cy != sy) try segs.append(gpa, .{ .x0 = cx, .y0 = cy, .x1 = sx, .y1 = sy });
                cx = sx;
                cy = sy;
            },
        }
    }
    if (cx != sx or cy != sy) try segs.append(gpa, .{ .x0 = cx, .y0 = cy, .x1 = sx, .y1 = sy });

    const acc = try gpa.alloc(f64, W + 1);
    defer gpa.free(acc);
    const Cross = struct { x: f64, d: i32 };
    var xs: std.ArrayList(Cross) = .empty;
    defer xs.deinit(gpa);
    const S = 16;
    const w: f64 = 1.0 / @as(f64, S);
    const fw: f64 = @floatFromInt(W);
    for (0..H) |row| {
        @memset(acc, 0);
        for (0..S) |sub| {
            const yy = @as(f64, @floatFromInt(row)) + (@as(f64, @floatFromInt(sub)) + 0.5) / S;
            xs.clearRetainingCapacity();
            for (segs.items) |s| {
                if (s.y0 == s.y1) continue;
                const lo = @min(s.y0, s.y1);
                const hi = @max(s.y0, s.y1);
                if (yy < lo or yy >= hi) continue;
                const x = s.x0 + (yy - s.y0) * (s.x1 - s.x0) / (s.y1 - s.y0);
                try xs.append(gpa, .{ .x = x, .d = if (s.y1 > s.y0) 1 else -1 });
            }
            std.mem.sort(Cross, xs.items, {}, struct {
                fn lt(_: void, a: Cross, b: Cross) bool {
                    return a.x < b.x;
                }
            }.lt);
            var wind: i32 = 0;
            var x0: f64 = 0;
            for (xs.items) |c| {
                const before = wind;
                wind += c.d;
                if (before == 0 and wind != 0) {
                    x0 = c.x;
                } else if (before != 0 and wind == 0) {
                    span(acc, std.math.clamp(x0, 0, fw), std.math.clamp(c.x, 0, fw), w);
                }
            }
        }
        for (0..W) |i| {
            const v = @min(1.0, acc[i]);
            img[row * W + i] = @intFromFloat(@round(v * 255));
        }
    }
}

fn span(acc: []f64, xa: f64, xb: f64, w: f64) void {
    if (xb <= xa) return;
    const ia: usize = @intFromFloat(@floor(xa));
    const ib: usize = @intFromFloat(@floor(xb));
    if (ia == ib) {
        acc[ia] += (xb - xa) * w;
        return;
    }
    acc[ia] += (@as(f64, @floatFromInt(ia + 1)) - xa) * w;
    for (ia + 1..ib) |i| acc[i] += w;
    acc[ib] += (xb - @as(f64, @floatFromInt(ib))) * w;
}
