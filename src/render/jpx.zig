//! Decodificador JPEG 2000 (ISO/IEC 15444-1, UIT-T T.800) para el filtro JPXDecode.
//!
//! Acepta un fichero JP2 (cajas ihdr, colr, pclr, cmap, cdef) o un flujo de código J2K suelto.
//! Las piezas están en jpx/: cs.zig (marcadores, nivel 2 y orquestación), t1.zig (MQ y EBCOT),
//! dwt.zig (ondícula inversa).
//!
//! Salida: muestras de 8 bits entrelazadas, con la paleta ya aplicada, los componentes
//! submuestreados ampliados al tamaño de la imagen y sYCC pasado a RGB. Si `has_alpha`, el
//! último canal es la opacidad (incluido en `nc`). Con 4 canales sin alfa el espacio suele ser
//! CMYK (lo decide quien llama, según el PDF).
//!
//! `reduce` descarta niveles de resolución: la imagen sale 2^reduce veces más pequeña (por
//! arriba) y mucho más deprisa. Se limita a los niveles que tenga el flujo.
const std = @import("std");
const Allocator = std.mem.Allocator;
const parallel = @import("../parallel.zig");
const cs = @import("jpx/cs.zig");

pub const Image = struct {
    w: usize,
    h: usize,
    nc: usize,
    /// del asignador que se pasó a decode
    data: []u8,
    has_alpha: bool = false,
    /// true cuando `want_rgba` emitió directamente RGBA8 (4 bytes/píxel) para una fuente RGB de 3 canales
    rgba: bool = false,
};

pub const Options = struct {
    reduce: u8 = 0,
    /// Las muestras son índices de la paleta de quien llama (/Indexed en el PDF): sin escalar a
    /// 8 bits y sin aplicar la paleta del propio fichero, que ese /ColorSpace sustituye.
    raw_index: bool = false,
    /// Si true y el flujo produce 3 canales sin alfa, emite RGBA8 directamente (alpha = 255).
    want_rgba: bool = false,
};

pub const Error = error{ BadJpx, TooLarge, OutOfMemory };

// ------------------------------------------------------------------ cajas JP2

const Pclr = struct {
    ne: usize,
    npc: usize,
    depth: [256]u8 = undefined,
    /// ne * npc valores
    vals: []u16,
};

const CmapEnt = struct { cmp: u16, mtyp: u8, pcol: u8 };
const CdefEnt = struct { cn: u16, typ: u16, asoc: u16 };

const Jp2 = struct {
    stream: ?[]const u8 = null,
    is_jp2: bool = false,
    colr_enum: ?u32 = null,
    pclr: ?Pclr = null,
    cmap: ?[]CmapEnt = null,
    cdef: ?[]CdefEnt = null,
};

fn be16(d: []const u8) u16 {
    return std.mem.readInt(u16, d[0..2], .big);
}
fn be32(d: []const u8) u32 {
    return std.mem.readInt(u32, d[0..4], .big);
}

fn parseBoxes(a: Allocator, data: []const u8, j: *Jp2, depth: u32) Error!void {
    var pos: usize = 0;
    while (pos + 8 <= data.len) {
        var len: u64 = be32(data[pos..]);
        const typ = data[pos + 4 .. pos + 8];
        var hdr: usize = 8;
        if (len == 1) {
            if (pos + 16 > data.len) return;
            len = std.mem.readInt(u64, data[pos + 8 ..][0..8], .big);
            hdr = 16;
        } else if (len == 0) {
            len = data.len - pos;
        }
        if (len < hdr) return;
        const end: usize = if (len > data.len - pos) data.len else pos + @as(usize, @intCast(len));
        const body = data[pos + hdr .. end];
        pos = end;
        if (std.mem.eql(u8, typ, "jp2c")) {
            if (j.stream == null) j.stream = body;
        } else if (std.mem.eql(u8, typ, "jp2h") or std.mem.eql(u8, typ, "jpch") or std.mem.eql(u8, typ, "jplh")) {
            if (depth < 4) try parseBoxes(a, body, j, depth + 1);
        } else if (std.mem.eql(u8, typ, "colr")) {
            if (j.colr_enum == null and body.len >= 7 and body[0] == 1) j.colr_enum = be32(body[3..]);
        } else if (std.mem.eql(u8, typ, "pclr")) {
            if (body.len < 3 or j.pclr != null) continue;
            const ne: usize = be16(body);
            const npc: usize = body[2];
            if (npc == 0 or npc > 64 or ne == 0 or ne > 1024 or body.len < 3 + npc) continue;
            var depths: [64]u8 = undefined;
            var row_bytes: usize = 0;
            var ok = true;
            for (0..npc) |k| {
                const dep: u8 = (body[3 + k] & 0x7F) + 1;
                if (dep > 38) {
                    ok = false;
                    break;
                }
                depths[k] = dep;
                row_bytes += (@as(usize, dep) + 7) / 8;
            }
            if (!ok or body.len - (3 + npc) < ne * row_bytes) continue;
            var p = Pclr{ .ne = ne, .npc = npc, .vals = try a.alloc(u16, ne * npc) };
            @memcpy(p.depth[0..npc], depths[0..npc]);
            var q: usize = 3 + npc;
            for (0..ne) |e| {
                for (0..npc) |k| {
                    const nb: usize = (@as(usize, p.depth[k]) + 7) / 8;
                    var v: u64 = 0;
                    for (0..nb) |b| v = (v << 8) | body[q + b];
                    q += nb;
                    p.vals[e * npc + k] = @intCast(@min(v, 0xFFFF));
                }
            }
            j.pclr = p;
        } else if (std.mem.eql(u8, typ, "cmap")) {
            const n = body.len / 4;
            if (n == 0 or n > 64) continue;
            const m = try a.alloc(CmapEnt, n);
            for (m, 0..) |*e, k| e.* = .{ .cmp = be16(body[4 * k ..]), .mtyp = body[4 * k + 2], .pcol = body[4 * k + 3] };
            j.cmap = m;
        } else if (std.mem.eql(u8, typ, "cdef")) {
            if (body.len < 2) continue;
            const n = @min(be16(body), (body.len - 2) / 6);
            const m = try a.alloc(CdefEnt, n);
            for (m, 0..) |*e, k| {
                const b = body[2 + 6 * k ..];
                e.* = .{ .cn = be16(b), .typ = be16(b[2..]), .asoc = be16(b[4..]) };
            }
            j.cdef = m;
        }
    }
}

// ------------------------------------------------------------------ composición

const Chan = struct {
    plane: *const cs.Plane,
    /// valor del plano -> 8 bits (incluye la paleta)
    lut: []const u8,
    xmap: []const u32,
    ymap: []const u32,
};

const Compose = struct {
    chans: []const Chan,
    out: []u8,
    w: usize,
    h: usize,
    sycc: bool,
    emit_rgba: bool = false,
    const ROWS = 16;

    fn run(c: *const Compose, i: usize) void {
        const nc = c.chans.len;
        const stride: usize = if (c.emit_rgba) 4 else nc;
        const y0 = i * ROWS;
        const y1 = @min(y0 + ROWS, c.h);
        for (y0..y1) |y| {
            const orow = c.out[y * c.w * stride ..][0 .. c.w * stride];
            for (c.chans, 0..) |ch, k| {
                const pl = ch.plane;
                const prow = pl.data[@as(usize, ch.ymap[y]) * pl.w ..][0..pl.w];
                if (pl.w == c.w and ch.xmap[0] == 0) {
                    for (prow, 0..) |v, x| orow[x * stride + k] = ch.lut[v];
                } else {
                    for (0..c.w) |x| orow[x * stride + k] = ch.lut[prow[ch.xmap[x]]];
                }
            }
            if (c.sycc) {
                var x: usize = 0;
                while (x < c.w) : (x += 1) {
                    const px = orow[x * stride ..][0..3];
                    const yy: f32 = @floatFromInt(px[0]);
                    const cb: f32 = @as(f32, @floatFromInt(px[1])) - 128.0;
                    const cr: f32 = @as(f32, @floatFromInt(px[2])) - 128.0;
                    px[0] = clamp8(yy + 1.402 * cr);
                    px[1] = clamp8(yy - 0.344136 * cb - 0.714136 * cr);
                    px[2] = clamp8(yy + 1.772 * cb);
                }
            }
            if (c.emit_rgba) {
                for (0..c.w) |x| orow[x * 4 + 3] = 255;
            }
        }
    }

    fn clamp8(v: f32) u8 {
        return @intFromFloat(std.math.clamp(@round(v), 0.0, 255.0));
    }
};

/// Tabla de conversión de `prec` bits a 8 bits.
fn scaleLut(a: Allocator, prec: u8) Error![]u8 {
    const p: u5 = @intCast(@min(@max(prec, 1), 16));
    const n: usize = @as(usize, 1) << p;
    const lut = try a.alloc(u8, n);
    const maxv: u64 = n - 1;
    for (lut, 0..) |*e, v| e.* = if (p == 8) @intCast(v) else @intCast((@as(u64, v) * 255 + maxv / 2) / maxv);
    return lut;
}

/// Decodifica un JPX/JP2/J2K. `opts.reduce`: niveles de resolución que se descartan.
pub fn decode(gpa: Allocator, data: []const u8, opts: Options) Error!Image {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var j = Jp2{};
    if (data.len >= 2 and data[0] == 0xFF and data[1] == 0x4F) {
        j.stream = data;
    } else {
        try parseBoxes(a, data, &j, 0);
        j.is_jp2 = true;
        if (j.stream == null) {
            // algún productor mete el flujo sin caja reconocible: buscar SOC+SIZ
            const k = std.mem.indexOf(u8, data, &.{ 0xFF, 0x4F, 0xFF, 0x51 }) orelse return error.BadJpx;
            j.stream = data[k..];
        }
    }
    const pl = try cs.decode(a, j.stream.?, opts.reduce);
    const w: usize = pl.x1 - pl.x0;
    const h: usize = pl.y1 - pl.y0;
    if (w == 0 or h == 0) return error.BadJpx;

    const raw = opts.raw_index and pl.comps.len <= 2;
    if (raw) j.pclr = null;

    // canales: (componente, columna de paleta o ninguna)
    const Src = struct { comp: usize, pcol: ?usize };
    var srcs: std.ArrayList(Src) = .empty;
    if (j.pclr) |p| {
        if (j.cmap) |m| {
            for (m) |e| {
                if (e.cmp >= pl.comps.len) continue;
                try srcs.append(a, .{ .comp = e.cmp, .pcol = if (e.mtyp == 1 and e.pcol < p.npc) e.pcol else null });
            }
        } else {
            for (0..p.npc) |k| try srcs.append(a, .{ .comp = 0, .pcol = k });
        }
    } else {
        for (0..pl.comps.len) |k| try srcs.append(a, .{ .comp = k, .pcol = null });
    }
    if (srcs.items.len == 0) return error.BadJpx;

    // orden y tipo de canal (cdef): colores por asociación y la opacidad al final
    var order: std.ArrayList(usize) = .empty;
    var alpha: ?usize = null;
    if (j.cdef) |cd| {
        var colors: [16]?usize = [_]?usize{null} ** 16;
        for (cd) |e| {
            if (e.cn >= srcs.items.len) continue;
            if (e.typ == 1 or e.typ == 2) {
                if (alpha == null) alpha = e.cn;
            } else if (e.typ == 0 and e.asoc >= 1 and e.asoc <= 16) {
                colors[e.asoc - 1] = e.cn;
            }
        }
        for (colors) |cc| if (cc) |v| try order.append(a, v);
        if (order.items.len == 0) {
            for (0..srcs.items.len) |k| if (alpha == null or k != alpha.?) try order.append(a, k);
        }
    } else {
        for (0..srcs.items.len) |k| try order.append(a, k);
        const n = srcs.items.len;
        const enm = j.colr_enum orelse 0;
        // sin cdef: 2 canales = gris + alfa; 4 canales con espacio RGB o gris = alfa al final
        if (n == 2 or (n == 4 and (enm == 16 or enm == 18 or enm == 17))) {
            alpha = n - 1;
            _ = order.pop();
        }
        if (n > 4 and !j.is_jp2) {
            // flujo suelto con muchos componentes: nos quedamos con los tres primeros
            order.shrinkRetainingCapacity(3);
        }
    }
    if (alpha) |al| try order.append(a, al);
    const nc = order.items.len;
    if (nc == 0 or nc > 64) return error.BadJpx;
    const out_bytes = @as(u64, w) *| @as(u64, h) *| @as(u64, nc);
    if (out_bytes == 0 or out_bytes > (256 << 20)) return error.TooLarge;

    // mapas de muestreo y tablas por canal
    const chans = try a.alloc(Chan, nc);
    for (chans, order.items) |*ch, si| {
        const s = srcs.items[si];
        const p = &pl.comps[s.comp];
        ch.plane = p;
        if (p.w == 0 or p.h == 0) return error.BadJpx;
        if (s.pcol) |col| {
            const pc = j.pclr.?;
            const prec: u5 = @intCast(@min(@max(p.info.prec, 1), 16));
            const lut = try a.alloc(u8, @as(usize, 1) << prec);
            const dl = try scaleLut(a, pc.depth[col]);
            for (lut, 0..) |*e, v| {
                const idx = @min(v, pc.ne - 1);
                const pv = pc.vals[idx * pc.npc + col];
                e.* = dl[@min(pv, dl.len - 1)];
            }
            ch.lut = lut;
        } else {
            const lut = try scaleLut(a, p.info.prec);
            if (raw and si == 0) {
                for (lut, 0..) |*e, v| e.* = @intCast(@min(v, 255));
            }
            ch.lut = lut;
        }
        const xm = try a.alloc(u32, w);
        const ym = try a.alloc(u32, h);
        const dx = p.info.dx;
        const dy = p.info.dy;
        for (xm, 0..) |*e, x| {
            const gx: u64 = pl.x0 + x;
            const cxx: u64 = gx / dx;
            e.* = @intCast(std.math.clamp(cxx, p.x0, p.x0 + p.w - 1) - p.x0);
        }
        for (ym, 0..) |*e, y| {
            const gy: u64 = pl.y0 + y;
            const cyy: u64 = gy / dy;
            e.* = @intCast(std.math.clamp(cyy, p.y0, p.y0 + p.h - 1) - p.y0);
        }
        // si el plano coincide con la imagen, mapa identidad
        if (p.w == w and p.h == h) {
            for (xm, 0..) |*e, x| e.* = @intCast(x);
            for (ym, 0..) |*e, y| e.* = @intCast(y);
        }
        ch.xmap = xm;
        ch.ymap = ym;
    }
    const ncolor = if (alpha != null) nc - 1 else nc;
    const emit_rgba = opts.want_rgba and alpha == null and nc == 3;
    const out_stride: usize = if (emit_rgba) 4 else nc;
    const out = try gpa.alloc(u8, w * h * out_stride);
    errdefer gpa.free(out);
    const job = Compose{ .chans = chans, .out = out, .w = w, .h = h, .sycc = j.colr_enum == @as(u32, 18) and ncolor == 3, .emit_rgba = emit_rgba };
    parallel.forEach((h + Compose.ROWS - 1) / Compose.ROWS, &job, Compose.run);
    return .{ .w = w, .h = h, .nc = nc, .data = out, .has_alpha = alpha != null, .rgba = emit_rgba };
}

test {
    _ = @import("jpx/t1.zig");
    _ = @import("jpx/dwt.zig");
    _ = @import("jpx/cs.zig");
}

const tv = @import("jpx/testdata.zig");

fn checkVector(comptime V: type) !void {
    const gpa = std.testing.allocator;
    const img = try decode(gpa, &V.data, .{});
    defer gpa.free(img.data);
    try std.testing.expectEqual(@as(usize, V.w), img.w);
    try std.testing.expectEqual(@as(usize, V.h), img.h);
    try std.testing.expectEqual(@as(usize, V.nc), img.nc);
    var maxd: u32 = 0;
    for (img.data, V.pixels) |x, y| maxd = @max(maxd, if (x > y) x - y else y - x);
    try std.testing.expect(maxd <= if (V.lossless) 0 else 2);
}

test "vectores: reversible, irreversible, teselas" {
    try checkVector(tv.rgb_ll);
    try checkVector(tv.gray_lossy);
    try checkVector(tv.rgb_tiles);
}

test "reducción de resolución" {
    const gpa = std.testing.allocator;
    const img = try decode(gpa, &tv.rgb_ll.data, .{ .reduce = 1 });
    defer gpa.free(img.data);
    try std.testing.expectEqual(@as(usize, (tv.rgb_ll.w + 1) / 2), img.w);
    try std.testing.expectEqual(@as(usize, (tv.rgb_ll.h + 1) / 2), img.h);
    // más reducción de la que hay: se queda en la resolución más baja
    const img2 = try decode(gpa, &tv.rgb_ll.data, .{ .reduce = 9 });
    defer gpa.free(img2.data);
    try std.testing.expectEqual(@as(usize, (tv.rgb_ll.w + 3) / 4), img2.w);
}

test "índices de paleta: muestras sin escalar" {
    const gpa = std.testing.allocator;
    const a = try decode(gpa, &tv.gray_lossy.data, .{});
    defer gpa.free(a.data);
    const b = try decode(gpa, &tv.gray_lossy.data, .{ .raw_index = true });
    defer gpa.free(b.data);
    // (a 8 bits, escalar no cambia nada)
    try std.testing.expectEqualSlices(u8, a.data, b.data);
}

test "datos cortados o dañados no fallan" {
    const gpa = std.testing.allocator;
    inline for (.{ tv.rgb_ll, tv.gray_lossy, tv.rgb_tiles }) |V| {
        // todos los cortes
        for (0..V.data.len) |n| {
            if (decode(gpa, V.data[0..n], .{})) |img| gpa.free(img.data) else |_| {}
        }
        // bytes cambiados al azar
        var prng = std.Random.DefaultPrng.init(3);
        var buf: [V.data.len]u8 = V.data;
        for (0..300) |_| {
            buf = V.data;
            for (0..3) |_| {
                const k = prng.random().uintLessThan(usize, buf.len);
                buf[k] = prng.random().int(u8);
            }
            if (decode(gpa, &buf, .{})) |img| gpa.free(img.data) else |_| {}
        }
    }
}

test "datos basura no fallan" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(1);
    var buf: [600]u8 = undefined;
    for (0..200) |_| {
        prng.random().bytes(&buf);
        buf[0] = 0xFF;
        buf[1] = 0x4F;
        buf[2] = 0xFF;
        buf[3] = 0x51;
        if (decode(gpa, &buf, .{})) |img| gpa.free(img.data) else |_| {}
    }
}

test "jp2 con pclr de profundidad extrema y cmap enorme no falla ni reserva de más" {
    const gpa = std.testing.allocator;
    // Caja jp2h con pclr de 1 entrada y profundidad 128 bits (inválida > 38) + cmap de 100 entradas (> 64)
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    // pclr: len=16, 'pclr', ne=1, npc=1, depth=127 (128 bits), 4 bytes
    try buf.appendSlice(gpa, &.{ 0, 0, 0, 16, 'p', 'c', 'l', 'r', 0, 1, 1, 0x7F, 0, 0, 0, 0 });
    // cmap: 8 + 100*4 = 408 bytes
    try buf.appendSlice(gpa, &.{ 0, 0, 1, 0x98, 'c', 'm', 'a', 'p' });
    try buf.appendNTimes(gpa, 0, 400);
    // jp2c con flujo J2K puro válido (rgb_ll: 3 canales)
    const clen: u32 = @intCast(8 + tv.rgb_ll.data.len);
    try buf.appendSlice(gpa, &.{
        @truncate(clen >> 24), @truncate(clen >> 16), @truncate(clen >> 8), @truncate(clen),
        'j', 'p', '2', 'c',
    });
    try buf.appendSlice(gpa, &tv.rgb_ll.data);
    const img = try decode(gpa, buf.items, .{});
    defer gpa.free(img.data);
    try std.testing.expectEqual(@as(usize, 3), img.nc);
}

test "jp2: repetición de pclr inválidos no amplifica arena" {
    const gpa = std.testing.allocator;
    // 200 cajas pclr inválidas (ne=1024, npc=64, dep=128 > 38): antes reservaba 200*128 KiB = 25.6 MiB en la arena
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..200) |_| {
        // len = 8 (cabecera) + 3 + 64 = 75 bytes
        try buf.appendSlice(gpa, &.{ 0, 0, 0, 75, 'p', 'c', 'l', 'r', 0x04, 0x00, 64 });
        try buf.appendNTimes(gpa, 0x7F, 64);
    }
    var fba_mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_mem);
    var j = Jp2{};
    try parseBoxes(fba.allocator(), buf.items, &j, 0);
    try std.testing.expect(j.pclr == null);
    try std.testing.expectEqual(@as(usize, 0), fba.end_index);
}
