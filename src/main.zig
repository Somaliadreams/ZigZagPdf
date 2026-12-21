const std = @import("std");
const zpdf = @import("zpdf");

fn usage() noreturn {
    std.debug.print(
        \\zpdf {s}
        \\uso:
        \\  zpdf info FICHERO.pdf [PAGINA]
        \\  zpdf render FICHERO.pdf PAGINA SALIDA.ppm [LADO_PX]
        \\  zpdf text FICHERO.pdf [PAGINA|all]     (texto UTF-8; páginas separadas por FF)
        \\  zpdf search FICHERO.pdf "consulta" [-c]  (-c: distinguir mayúsculas)
        \\  zpdf outline FICHERO.pdf
        \\  zpdf links FICHERO.pdf PAGINA
        \\
    , .{zpdf.version});
    std.process.exit(2);
}

pub fn main() !void {
    const gpa = zpdf.heap.gpa;
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len < 3) usage();
    const cmd = args[1];
    var obuf: [4096]u8 = undefined;
    var ow = std.fs.File.stdout().writerStreaming(&obuf);
    const out = &ow.interface;
    defer out.flush() catch {};
    if (std.mem.eql(u8, cmd, "info")) {
        const t0 = zpdf.platform.now();
        const d = zpdf.Doc.openFile(gpa, args[2]) catch |e| {
            std.debug.print("error al abrir: {s}\n", .{@errorName(e)});
            std.process.exit(1);
        };
        defer d.close();
        const t1 = zpdf.platform.now();
        try out.print("PDF {s}  objetos {d}  páginas {d}  cifrado {}  reconstruido {}  abrir {d:.4}s\n", .{ d.version, d.xref.len, d.page_count, d.crypt != null, d.reconstructed, t1 - t0 });
        const pn: usize = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 1;
        const t2 = zpdf.platform.now();
        const p = d.getPage(pn - 1) catch |e| {
            try out.print("página {d}: {s}\n", .{ pn, @errorName(e) });
            return;
        };
        const t3 = zpdf.platform.now();
        try out.print("página {d}: obj {d}  media [{d} {d} {d} {d}]  rotate {d}  userunit {d}  recursos {d}  ({d:.4}s)\n", .{ pn, p.ref.num, p.media[0], p.media[1], p.media[2], p.media[3], p.rotate, p.user_unit, p.resources.entries.len, t3 - t2 });
    } else if (std.mem.eql(u8, cmd, "render")) {
        if (args.len < 5) usage();
        const d = zpdf.Doc.openFile(gpa, args[2]) catch |e| {
            std.debug.print("error al abrir: {s}\n", .{@errorName(e)});
            std.process.exit(1);
        };
        defer d.close();
        const pn = try std.fmt.parseInt(usize, args[3], 10);
        const lado: f64 = if (args.len > 5) @floatFromInt(try std.fmt.parseInt(u32, args[5], 10)) else 1000;
        const p = try d.getPage(pn - 1);
        var w = p.width();
        var h = p.height();
        const rot = @mod(p.rotate, 360);
        if (rot == 90 or rot == 270) std.mem.swap(f64, &w, &h);
        const wpx: u32 = @intFromFloat(@max(1, if (w >= h) lado else @floor(lado * w / h + 0.5)));
        const hpx: u32 = @intFromFloat(@max(1, if (w >= h) @floor(lado * h / w + 0.5) else lado));
        const t0 = zpdf.platform.now();
        var r = zpdf.render.Renderer.init(gpa, d);
        defer r.deinit();
        var pix = try r.renderPage(p, wpx, hpx);
        defer pix.deinit(gpa);
        const t1 = zpdf.platform.now();
        try zpdf.render.writePPM(gpa, &pix, args[4]);
        try out.print("página {d}: {d}x{d} px en {d:.4}s\n", .{ pn, wpx, hpx, t1 - t0 });
    } else if (std.mem.eql(u8, cmd, "text")) {
        try cmdText(gpa, args, out);
    } else if (std.mem.eql(u8, cmd, "search")) {
        try cmdSearch(gpa, args, out);
    } else if (std.mem.eql(u8, cmd, "outline")) {
        try cmdOutline(gpa, args, out);
    } else if (std.mem.eql(u8, cmd, "links")) {
        try cmdLinks(gpa, args, out);
    } else usage();
}

fn openDoc(gpa: std.mem.Allocator, path: []const u8) *zpdf.Doc {
    return zpdf.Doc.openFile(gpa, path) catch |e| {
        std.debug.print("error al abrir: {s}\n", .{@errorName(e)});
        std.process.exit(1);
    };
}

fn parsePage(d: *zpdf.Doc, s: []const u8) usize {
    const pn = std.fmt.parseInt(usize, s, 10) catch {
        std.debug.print("página no válida: {s}\n", .{s});
        std.process.exit(2);
    };
    if (pn < 1 or pn > d.page_count) {
        std.debug.print("página fuera de rango: {d} (el documento tiene {d})\n", .{ pn, d.page_count });
        std.process.exit(2);
    }
    return pn - 1;
}

fn cmdText(gpa: std.mem.Allocator, args: []const [:0]u8, out: *std.Io.Writer) !void {
    const d = openDoc(gpa, args[2]);
    defer d.close();
    const tx = zpdf.textx;
    const t0 = zpdf.platform.now();
    var first: usize = 0;
    var end: usize = d.page_count;
    if (args.len > 3 and !std.mem.eql(u8, args[3], "all")) {
        first = parsePage(d, args[3]);
        end = first + 1;
    }
    const ses = try tx.Session.create(gpa, d);
    defer ses.destroy();
    var nchars: usize = 0;
    var i = first;
    while (i < end) : (i += 1) {
        if (i != first) try out.writeAll("\x0c");
        const pt = ses.page(i) catch |e| {
            std.debug.print("página {d}: {s}\n", .{ i + 1, @errorName(e) });
            continue;
        };
        nchars += pt.chars.len;
        try out.writeAll(pt.text);
        try out.writeAll("\n");
        // liberar sobre la marcha (el texto ya está escrito)
        pt.deinit();
        gpa.destroy(pt);
        ses.pages[i] = null;
    }
    const t1 = zpdf.platform.now();
    if (std.process.hasEnvVarConstant("ZPDF_TPROF")) std.debug.print("{d} páginas, {d} caracteres en {d:.3}s ({d:.0} pág/s)\n", .{ end - first, nchars, t1 - t0, @as(f64, @floatFromInt(end - first)) / @max(1e-9, t1 - t0) });
}

fn cmdSearch(gpa: std.mem.Allocator, args: []const [:0]u8, out: *std.Io.Writer) !void {
    if (args.len < 4) usage();
    const d = openDoc(gpa, args[2]);
    defer d.close();
    const tx = zpdf.textx;
    const ci = !(args.len > 4 and std.mem.eql(u8, args[4], "-c"));
    const t0 = zpdf.platform.now();
    const ses = try tx.Session.create(gpa, d);
    defer ses.destroy();
    const hits = ses.searchAll(args[3], .{ .case_insensitive = ci }) catch |e| {
        std.debug.print("error al buscar: {s}\n", .{@errorName(e)});
        std.process.exit(1);
    };
    defer tx.freeHits(gpa, hits);
    const t1 = zpdf.platform.now();
    for (hits) |h| {
        const pt = try ses.page(h.page_index);
        try out.print("página {d}:", .{h.page_index + 1});
        for (h.rects) |r| try out.print(" [{d:.2} {d:.2} {d:.2} {d:.2}]", .{ r.x0, r.y0, r.x1, r.y1 });
        try out.print("  {s}\n", .{pt.textRange(h.first_char, h.last_char)});
    }
    // segunda búsqueda (todo en caché) para medir
    const t2 = zpdf.platform.now();
    const again = try ses.searchAll(args[3], .{ .case_insensitive = ci });
    tx.freeHits(gpa, again);
    const t3 = zpdf.platform.now();
    std.debug.print("{d} resultados en {d} páginas: {d:.3}s (repetida con caché: {d:.4}s)\n", .{ hits.len, d.page_count, t1 - t0, t3 - t2 });
}

fn cmdOutline(gpa: std.mem.Allocator, args: []const [:0]u8, out: *std.Io.Writer) !void {
    const d = openDoc(gpa, args[2]);
    defer d.close();
    const items = try zpdf.textx.outline(gpa, d);
    defer zpdf.textx.freeOutline(gpa, items);
    for (items) |it| {
        var k: u32 = 0;
        while (k < it.level) : (k += 1) try out.writeAll("  ");
        try out.writeAll(it.title);
        if (it.page_index) |p| try out.print("  -> página {d}", .{p + 1});
        if (it.y) |y| try out.print(" y={d:.1}", .{y});
        try out.writeAll("\n");
    }
}

fn cmdLinks(gpa: std.mem.Allocator, args: []const [:0]u8, out: *std.Io.Writer) !void {
    if (args.len < 4) usage();
    const d = openDoc(gpa, args[2]);
    defer d.close();
    const pi = parsePage(d, args[3]);
    const ls = try zpdf.textx.links(gpa, d, pi);
    defer zpdf.textx.freeLinks(gpa, ls);
    for (ls) |l| {
        try out.print("[{d:.2} {d:.2} {d:.2} {d:.2}]", .{ l.rect[0], l.rect[1], l.rect[2], l.rect[3] });
        if (l.uri) |u| try out.print(" uri {s}", .{u});
        if (l.page_index) |p| try out.print(" -> página {d}", .{p + 1});
        if (l.y) |y| try out.print(" y={d:.1}", .{y});
        try out.writeAll("\n");
    }
}
