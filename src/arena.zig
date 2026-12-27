//! Adaptador para pdf-arena (protocolo de medir/adaptadores/comun.h):
//!
//!   zpdf-arena FICHERO.pdf LADO_PX PREFIJO PAGINA [PAGINA...]
//!
//! Abre el PDF una vez, dibuja cada página con el lado mayor a LADO_PX en PREFIJO_pN.ppm y emite
//! una línea JSON por paso. Escribir el PPM queda fuera del tiempo medido.
const std = @import("std");
const zpdf = @import("zpdf");

const MAX_LADO = 16384;

fn now() f64 {
    return @as(f64, @floatFromInt(std.time.nanoTimestamp())) / 1e9;
}

fn jsonStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        if (c == '"' or c == '\\') {
            try w.writeByte('\\');
            try w.writeByte(c);
        } else if (c < 0x20) {
            try w.print("\\u{x:0>4}", .{c});
        } else try w.writeByte(c);
    }
    try w.writeByte('"');
}

var debug_alloc: std.heap.DebugAllocator(.{ .never_unmap = false, .retain_metadata = true }) = .init;

pub fn main() !u8 {
    const builtin = @import("builtin");
    const gpa = if (builtin.mode == .Debug) debug_alloc.allocator() else zpdf.heap.gpa;
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    var obuf: [4096]u8 = undefined;
    var ow = std.fs.File.stdout().writerStreaming(&obuf);
    const out = &ow.interface;
    if (args.len < 5) {
        var ebuf: [256]u8 = undefined;
        var ew = std.fs.File.stderr().writerStreaming(&ebuf);
        try ew.interface.print("uso: {s} FICHERO LADO_PX PREFIJO PAGINA [PAGINA...]\n", .{args[0]});
        try ew.interface.flush();
        return 2;
    }
    const lado = std.fmt.parseInt(i64, args[2], 10) catch 0;
    if (lado <= 0 or lado > MAX_LADO) {
        var ebuf: [256]u8 = undefined;
        var ew = std.fs.File.stderr().writerStreaming(&ebuf);
        try ew.interface.print("zpdf: el lado debe estar entre 1 y {d}\n", .{MAX_LADO});
        try ew.interface.flush();
        return 2;
    }
    try out.writeAll("{\"paso\":\"motor\",\"nombre\":\"zpdf\",\"version\":");
    try jsonStr(out, zpdf.version);
    try out.writeAll("}\n");
    try out.flush();

    const t0 = now();
    const doc = zpdf.Doc.openFile(gpa, args[1]) catch |e| {
        try out.writeAll("{\"paso\":\"abrir\",\"error\":");
        try jsonStr(out, @errorName(e));
        try out.writeAll("}\n");
        try out.flush();
        return 1;
    };
    const t_open = now() - t0;
    const npages = doc.page_count;
    try out.print("{{\"paso\":\"abrir\",\"s\":{d:.6},\"paginas\":{d}}}\n", .{ t_open, npages });
    try out.flush();

    var errores: usize = 0;
    {
        var r = zpdf.render.Renderer.init(gpa, doc);
        defer r.deinit();
        var page_buf: []u8 = &.{};
        defer if (page_buf.len > 0) gpa.free(page_buf);
        for (args[4..]) |a| {
        const n = std.fmt.parseInt(i64, a, 10) catch 0;
        if (n < 1 or n > npages) {
            try out.print("{{\"paso\":\"pagina\",\"n\":{d},\"error\":\"la página no existe\"}}\n", .{@max(n, 0)});
            try out.flush();
            errores += 1;
            continue;
        }
        const tp = now();
        const page = doc.getPage(@intCast(n - 1)) catch |e| {
            try out.print("{{\"paso\":\"pagina\",\"n\":{d},\"error\":", .{n});
            try jsonStr(out, @errorName(e));
            try out.writeAll("}\n");
            try out.flush();
            errores += 1;
            continue;
        };
        var w = page.width();
        var h = page.height();
        const rot = @mod(page.rotate, 360);
        if (rot == 90 or rot == 270) std.mem.swap(f64, &w, &h);
        if (!(w > 0) or !std.math.isFinite(w)) w = 612;
        if (!(h > 0) or !std.math.isFinite(h)) h = 792;
        var wpx: i64 = undefined;
        var hpx: i64 = undefined;
        const lf: f64 = @floatFromInt(lado);
        if (w >= h) {
            wpx = lado;
            hpx = @intFromFloat(lf * h / w + 0.5);
        } else {
            hpx = lado;
            wpx = @intFromFloat(lf * w / h + 0.5);
        }
        wpx = @max(wpx, 1);
        hpx = @max(hpx, 1);
        const need_bytes: usize = @as(usize, @intCast(wpx)) * @as(usize, @intCast(hpx)) * 4;
        if (need_bytes > page_buf.len) {
            if (gpa.alloc(u8, need_bytes)) |nb| {
                if (page_buf.len > 0) gpa.free(page_buf);
                page_buf = nb;
            } else |_| {}
        }
        r.target = if (page_buf.len >= need_bytes) page_buf[0..need_bytes] else null;
        defer r.target = null;
        var pix = r.renderPage(page, @intCast(wpx), @intCast(hpx)) catch |e| {
            try out.print("{{\"paso\":\"pagina\",\"n\":{d},\"error\":", .{n});
            try jsonStr(out, @errorName(e));
            try out.writeAll("}\n");
            try out.flush();
            errores += 1;
            continue;
        };
        const in_target = r.target != null and pix.data.ptr == page_buf.ptr;
        const dt = now() - tp;
        if (std.process.hasEnvVarConstant("ZPDF_PROF")) {
            const I = zpdf.render.interp;
            for (&I.prof_ns, I.PROF_NAMES) |*ns, nm| std.debug.print("prof {s}: {d} ms\n", .{ nm, @divTrunc(ns.load(.monotonic), 1000000) });
            std.debug.print("copias dibujadas: {d}\n", .{I.copies_drawn.load(.monotonic)});
            std.debug.print("cola de tinta: entradas {d}, en bandas {d}, rellenos {d}, lotes {d}\n", .{ I.qstat[0].load(.monotonic), I.qstat[1].load(.monotonic), I.qstat[2].load(.monotonic), I.qstat[3].load(.monotonic) });
            std.debug.print("cola de tinta: espera al pool {d} ms, vaciados síncronos {d} ms\n", .{ I.qstat[4].load(.monotonic) / 1000000, I.qstat[5].load(.monotonic) / 1000000 });
            const R = zpdf.render.raster;
            std.debug.print("rellenos centro: {d}, filas {d}, px {d}\n", .{ R.stat_fills.load(.monotonic), R.stat_rows.load(.monotonic), R.stat_px.load(.monotonic) });
        }
        try out.print("{{\"paso\":\"pagina\",\"n\":{d},\"s\":{d:.6},\"pt\":[{d:.3},{d:.3}],\"px\":[{d},{d}]}}\n", .{ n, dt, w, h, wpx, hpx });
        try out.flush();
        // PPM (fuera del tiempo)
        var path_buf: [4096]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}_p{d}.ppm", .{ args[3], n });
        zpdf.render.writePPM(gpa, &pix, path) catch {};
        if (!in_target) pix.deinit(gpa);
        }
    }
    if (zpdf.heap.tracking and std.process.hasEnvVarConstant("ZPDF_MEMREP")) zpdf.heap.memtrack.report();
    return if (errores > 0) 1 else 0;
}
