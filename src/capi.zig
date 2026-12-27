//! API en C de zpdf (include/zpdf.h). Raíz de la biblioteca estática (`zig build lib`).
//!
//! Sin estado global por documento: cada zpdf_doc lleva su propio Doc. El pool de hilos y las
//! cachés de fuentes del sistema son comunes y seguras entre hilos. Un mismo documento admite una
//! llamada a la vez; documentos distintos, a la vez desde hilos distintos.
const std = @import("std");
const zpdf = @import("zpdf.zig");
const platform = zpdf.platform;
const parallel = zpdf.parallel;
const Renderer = zpdf.render.Renderer;
const Pixmap = zpdf.render.Pixmap;

const gpa = zpdf.heap.gpa;

// códigos de zpdf.h
const OK: c_int = 0;
const ERR_ARG: c_int = -1;
const ERR_PAGE: c_int = -2;
const ERR_MEM: c_int = -3;
const ERR_RENDER: c_int = -4;

pub const FMT_RGB: c_int = 3;
const FMT_RGBA: c_int = 4;

/// Pila libre mínima para dibujar en el hilo de quien llama (las pruebas de la arena caben en 1 MB).
const inline_stack: usize = 4 << 20;

/// Lado máximo del lienzo (como el adaptador de la arena) y límite de memoria del lienzo.
const MAX_SIDE = 1 << 16;

const CDoc = struct {
    doc: *zpdf.Doc,
    renderer: ?Renderer = null,
};

export fn zpdf_version() [*:0]const u8 {
    return zpdf.version;
}

fn setErr(err: ?[*]u8, err_size: usize, msg: []const u8) void {
    const e = err orelse return;
    if (err_size == 0) return;
    const n = @min(msg.len, err_size - 1);
    @memcpy(e[0..n], msg[0..n]);
    e[n] = 0;
}

export fn zpdf_open_file(path: ?[*:0]const u8, err: ?[*]u8, err_size: usize) ?*CDoc {
    const p = path orelse {
        setErr(err, err_size, "ruta nula");
        return null;
    };
    var conv: ?[]u8 = null;
    defer if (conv) |c| gpa.free(c);
    var ruta: []const u8 = std.mem.span(p);
    // Windows: las rutas de char* de un programa en C suelen venir en la página de códigos ANSI
    if (platform.is_windows and !std.unicode.wtf8ValidateSlice(ruta)) {
        conv = ansiToWtf8(ruta) orelse {
            setErr(err, err_size, "ruta no válida");
            return null;
        };
        ruta = conv.?;
    }
    const doc = zpdf.Doc.openFile(gpa, ruta) catch |e| {
        setErr(err, err_size, @errorName(e));
        return null;
    };
    const cd = gpa.create(CDoc) catch {
        doc.close();
        setErr(err, err_size, "OutOfMemory");
        return null;
    };
    cd.* = .{ .doc = doc };
    setErr(err, err_size, "");
    return cd;
}

extern "kernel32" fn MultiByteToWideChar(cp: c_uint, flags: u32, s: [*]const u8, n: c_int, w: ?[*]u16, wn: c_int) callconv(.winapi) c_int;

fn ansiToWtf8(s: []const u8) ?[]u8 {
    if (!platform.is_windows or s.len > std.math.maxInt(c_int) / 2) return null;
    const n = MultiByteToWideChar(0, 0, s.ptr, @intCast(s.len), null, 0); // CP_ACP
    if (n <= 0) return null;
    const w = gpa.alloc(u16, @intCast(n)) catch return null;
    defer gpa.free(w);
    if (MultiByteToWideChar(0, 0, s.ptr, @intCast(s.len), w.ptr, n) != n) return null;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, w) catch null;
}

pub export fn zpdf_open_memory(data: ?*const anyopaque, len: usize, err: ?[*]u8, err_size: usize) ?*CDoc {
    const d = data orelse {
        setErr(err, err_size, "datos nulos");
        return null;
    };
    const bytes = @as([*]const u8, @ptrCast(d))[0..len];
    const doc = zpdf.Doc.openMemory(gpa, bytes) catch |e| {
        setErr(err, err_size, @errorName(e));
        return null;
    };
    const cd = gpa.create(CDoc) catch {
        doc.close();
        setErr(err, err_size, "OutOfMemory");
        return null;
    };
    cd.* = .{ .doc = doc };
    setErr(err, err_size, "");
    return cd;
}

pub export fn zpdf_close(cd: ?*CDoc) void {
    const d = cd orelse return;
    if (d.renderer) |*r| r.deinit();
    d.doc.close();
    gpa.destroy(d);
}

export fn zpdf_page_count(cd: ?*const CDoc) c_int {
    const d = cd orelse return 0;
    return @intCast(@min(d.doc.page_count, std.math.maxInt(c_int)));
}

/// Igual que el struct zpdf_page_info de zpdf.h (mismo orden de campos).
const PageInfo = extern struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
    user_unit: f64,
    rotate: c_int,
    width: f64,
    height: f64,
};

/// Geometría de la página: la misma que usa el adaptador de la arena (arena.zig).
fn pageGeom(page: zpdf.doc.PageInfo) PageInfo {
    var w = page.width();
    var h = page.height();
    const rot = @mod(page.rotate, 360);
    if (rot == 90 or rot == 270) std.mem.swap(f64, &w, &h);
    if (!(w > 0) or !std.math.isFinite(w)) w = 612;
    if (!(h > 0) or !std.math.isFinite(h)) h = 792;
    return .{
        .x0 = page.crop[0],
        .y0 = page.crop[1],
        .x1 = page.crop[2],
        .y1 = page.crop[3],
        .user_unit = page.user_unit,
        .rotate = @intCast(rot),
        .width = w,
        .height = h,
    };
}

export fn zpdf_get_page_info(cd: ?*CDoc, index: c_int, out: ?*PageInfo) c_int {
    const d = cd orelse return ERR_ARG;
    const o = out orelse return ERR_ARG;
    if (index < 0 or @as(usize, @intCast(index)) >= d.doc.page_count) return ERR_PAGE;
    const page = d.doc.getPage(@intCast(index)) catch |e| return if (e == error.OutOfMemory) ERR_MEM else ERR_PAGE;
    o.* = pageGeom(page);
    return OK;
}

const Job = struct {
    cd: *CDoc,
    index: usize,
    w: u32,
    h: u32,
    format: c_int,
    buf: [*]u8,
    stride: usize,
    rc: c_int = ERR_RENDER,
};

fn renderJob(job: *Job) void {
    job.rc = renderNow(job);
}

fn renderNow(job: *Job) c_int {
    const page = job.cd.doc.getPage(job.index) catch |e| return if (e == error.OutOfMemory) ERR_MEM else ERR_PAGE;
    if (job.cd.renderer == null) job.cd.renderer = Renderer.init(gpa, job.cd.doc);
    const r = &job.cd.renderer.?;
    const bpp: usize = @intCast(job.format);
    const row_bytes = @as(usize, job.w) * bpp;
    // RGBA sin relleno entre filas: se dibuja directamente en el búfer de quien llama
    const direct = job.format == FMT_RGBA and job.stride == row_bytes;
    r.target = if (direct) job.buf[0 .. row_bytes * job.h] else null;
    defer r.target = null;
    var pix = r.renderPage(page, job.w, job.h) catch |e| return if (e == error.OutOfMemory) ERR_MEM else ERR_RENDER;
    const in_place = direct and pix.data.ptr == job.buf;
    defer if (!in_place) pix.deinit(gpa);
    // renderPage parte siempre de papel blanco opaco (alpha=255) y todas las composiciones
    // preservan alpha=255: en modo RGBA directo no hace falta recorrer los 48 MB del lienzo.
    if (in_place) return OK;
    // composición sobre blanco (el lienzo es RGBA premultiplicado), por bandas en paralelo
    const Conv = struct {
        src: []const u8,
        dst: [*]u8,
        w: usize,
        h: usize,
        stride: usize,
        rgb: bool,
        const BAND = 32;
        fn band(c: *const @This(), bi: usize) void {
            const y0 = bi * BAND;
            const y1 = @min(c.h, y0 + BAND);
            for (y0..y1) |y| {
                const s = c.src[y * c.w * 4 ..][0 .. c.w * 4];
                const d = c.dst + y * c.stride;
                if (c.rgb) {
                    var x: usize = 0;
                    if (comptime @import("builtin").cpu.arch.endian() == .little) {
                        while (x + 16 <= c.w) : (x += 16) {
                            const v: @Vector(16, u32) = @bitCast(s[x * 4 ..][0..64].*);
                            if (@reduce(.And, (v >> @splat(24)) == @as(@Vector(16, u32), @splat(255)))) {
                                inline for (0..16) |q| {
                                    d[(x + q) * 3] = s[(x + q) * 4];
                                    d[(x + q) * 3 + 1] = s[(x + q) * 4 + 1];
                                    d[(x + q) * 3 + 2] = s[(x + q) * 4 + 2];
                                }
                            } else {
                                for (x .. x + 16) |p| {
                                    const k: u32 = 255 - @as(u32, s[p * 4 + 3]);
                                    inline for (0..3) |ch| d[p * 3 + ch] = @intCast(@min(255, @as(u32, s[p * 4 + ch]) + k));
                                }
                            }
                        }
                    }
                    while (x < c.w) : (x += 1) {
                        const k: u32 = 255 - @as(u32, s[x * 4 + 3]);
                        inline for (0..3) |ch| d[x * 3 + ch] = @intCast(@min(255, @as(u32, s[x * 4 + ch]) + k));
                    }
                } else if (@intFromPtr(s.ptr) == @intFromPtr(d)) {
                    flattenRow(d[0 .. c.w * 4]);
                } else {
                    @memcpy(d[0 .. c.w * 4], s);
                    flattenRow(d[0 .. c.w * 4]);
                }
            }
        }
    };
    const conv = Conv{ .src = pix.data, .dst = job.buf, .w = job.w, .h = job.h, .stride = job.stride, .rgb = job.format == FMT_RGB };
    parallel.forEach((conv.h + Conv.BAND - 1) / Conv.BAND, &conv, Conv.band);
    return OK;
}

/// RGBA premultiplicado → RGBA opaco sobre blanco, en su sitio. Casi siempre ya es opaco: se
/// comprueba de 16 en 16 píxeles.
fn flattenRow(row: []u8) void {
    const n = row.len / 4;
    var x: usize = 0;
    while (x + 16 <= n) : (x += 16) {
        const v: @Vector(16, u32) = @bitCast(row[x * 4 ..][0..64].*);
        if (@reduce(.And, (v >> @splat(24)) == @as(@Vector(16, u32), @splat(255)))) continue;
        flattenPx(row[x * 4 .. (x + 16) * 4]);
    }
    flattenPx(row[x * 4 .. n * 4]);
}

fn flattenPx(px: []u8) void {
    var i: usize = 0;
    while (i + 4 <= px.len) : (i += 4) {
        const a = px[i + 3];
        if (a == 255) continue;
        const k: u32 = 255 - @as(u32, a);
        inline for (0..3) |ch| px[i + ch] = @intCast(@min(255, @as(u32, px[i + ch]) + k));
        px[i + 3] = 255;
    }
}

pub export fn zpdf_render_page(cd: ?*CDoc, index: c_int, width: c_int, height: c_int, format: c_int, buf: ?[*]u8, stride: usize) c_int {
    const d = cd orelse return ERR_ARG;
    const b = buf orelse return ERR_ARG;
    if (format != FMT_RGB and format != FMT_RGBA) return ERR_ARG;
    if (width < 1 or height < 1 or width > MAX_SIDE or height > MAX_SIDE) return ERR_ARG;
    const row_bytes = @as(usize, @intCast(width)) * @as(usize, @intCast(format));
    const st = if (stride == 0) row_bytes else stride;
    if (st < row_bytes) return ERR_ARG;
    if (index < 0 or @as(usize, @intCast(index)) >= d.doc.page_count) return ERR_PAGE;
    var job = Job{
        .cd = d,
        .index = @intCast(index),
        .w = @intCast(width),
        .h = @intCast(height),
        .format = format,
        .buf = b,
        .stride = st,
    };
    // Con pila de sobra, en el hilo de quien llama (sus cachés por hilo ya están calientes: un
    // hilo nuevo cuesta ~0,5 ms por página). Si no, en un hilo con pila propia de 16 MB (los
    // secundarios de macOS tienen 512 KB y abrir un PDF ya pide más).
    const left = platform.stackLeft() orelse 0;
    if (left >= inline_stack) {
        renderJob(&job);
    } else if (!platform.runWithStack(platform.render_stack, &job, renderJob)) renderJob(&job);
    return job.rc;
}

export fn zpdf_error_string(code: c_int) [*:0]const u8 {
    return switch (code) {
        OK => "sin error",
        ERR_ARG => "argumento no válido",
        ERR_PAGE => "la página no existe o no se puede leer",
        ERR_MEM => "sin memoria",
        ERR_RENDER => "error al dibujar la página",
        else => "error desconocido",
    };
}

test {
    _ = @import("test_contenido.zig");
}

test "API en C: abrir, contar, dibujar" {
    // una página de 200x100 pt con la mitad izquierda roja
    const pdf =
        \\%PDF-1.4
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << >> >>
        \\endobj
        \\4 0 obj
        \\<< /Length 26 >>
        \\stream
        \\1 0 0 rg 0 0 100 100 re f
        \\endstream
        \\endobj
        \\xref
        \\0 5
        \\0000000000 65535 f 
        \\0000000009 00000 n 
        \\0000000058 00000 n 
        \\0000000115 00000 n 
        \\0000000219 00000 n 
        \\trailer
        \\<< /Size 5 /Root 1 0 R >>
        \\startxref
        \\294
        \\%%EOF
        \\
    ;
    var err: [128]u8 = undefined;
    const d = zpdf_open_memory(pdf.ptr, pdf.len, &err, err.len) orelse return error.OpenFailed;
    defer zpdf_close(d);
    try std.testing.expectEqual(@as(c_int, 1), zpdf_page_count(d));
    var info: PageInfo = undefined;
    try std.testing.expectEqual(OK, zpdf_get_page_info(d, 0, &info));
    try std.testing.expectEqual(@as(f64, 200), info.width);
    try std.testing.expectEqual(@as(f64, 100), info.height);
    var rgba: [20 * 10 * 4]u8 = undefined;
    try std.testing.expectEqual(OK, zpdf_render_page(d, 0, 20, 10, FMT_RGBA, &rgba, 0));
    // mitad izquierda roja, derecha blanca
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, rgba[(5 * 20 + 2) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, rgba[(5 * 20 + 17) * 4 ..][0..4]);
    var rgb: [20 * 10 * 3 + 7 * 10]u8 = undefined;
    try std.testing.expectEqual(OK, zpdf_render_page(d, 0, 20, 10, FMT_RGB, &rgb, 20 * 3 + 7));
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, rgb[5 * 67 + 2 * 3 ..][0..3]);
    try std.testing.expectEqual(ERR_PAGE, zpdf_render_page(d, 1, 20, 10, FMT_RGB, &rgb, 0));
}
