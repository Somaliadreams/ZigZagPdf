//! Visor nativo de PDF para Windows (Win32 puro + GDI).
//!
//! - Desplazamiento continuo y suave sobre todas las páginas, zoom anclado al cursor,
//!   ajustar a lo ancho / a la página.
//! - El dibujo va en un hilo de trabajo (src/viewer/engine.zig), que es el único que toca el
//!   Doc; la interfaz nunca se bloquea. Caché LRU de mosaicos limitada por memoria; mientras se
//!   cambia el zoom se enseña lo que haya en caché escalado y luego se redibuja nítido.
//! - Búsqueda, índice y enlaces: enganches en src/viewer/features.zig.
//!
//! Variables de entorno para depurar: ZPDF_VIEW_LOG=fichero (tiempos), ZPDF_VIEW_SHOT=x.png
//! (captura del búfer cuando termina de dibujar), ZPDF_VIEW_AUTO=carpeta (recorrido de prueba
//! automático con capturas, y sale), ZPDF_VIEW_CACHE_MB (presupuesto de la caché).
const std = @import("std");
const zpdf = @import("zpdf");
const w = @import("viewer/win32.zig");
const eng = @import("viewer/engine.zig");
const features = @import("viewer/features.zig");
const L = w.L;

const gpa = std.heap.smp_allocator;

const TILE: i32 = 1024;
const TILED_PX: u64 = 12 << 20; // por encima de esto la página va por mosaicos
const THUMB_PX: f64 = 1.5e6;
const MIN_PCT: f64 = 5;
const MAX_PCT: f64 = 3200;
const ZOOM_STEPS = [_]f64{ 5, 10, 15, 20, 25, 33.33, 50, 66.67, 75, 80, 90, 100, 110, 125, 150, 175, 200, 250, 300, 400, 500, 600, 800, 1000, 1200, 1600, 2400, 3200 };

const BG: u32 = 0xFF525659; // gris de fondo (BGRA en u32 little-endian: 0xAARRGGBB)
const SHADOW: u32 = 0xFF3A3D40;

const TIMER_ANIM = 1;
const TIMER_AUTO = 2;

const ID_OPEN = 101;
const ID_EXIT = 102;
const ID_ZOOM_IN = 201;
const ID_ZOOM_OUT = 202;
const ID_ZOOM_100 = 203;
const ID_FIT_W = 204;
const ID_FIT_P = 205;
const ID_PANEL = 206;
const ID_GOTO = 301;
const ID_FIRST = 302;
const ID_LAST = 303;
const ID_FIND = 304;
const ID_FIND_NEXT = 305;
const ID_ABOUT = 401;
const ID_LIST = 900;
const ID_EDIT = 901;

const ZoomMode = enum { custom, fit_width, fit_page };
const BoxMode = enum { none, search, goto };

const Rect = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

const App = struct {
    hwnd: w.HWND = undefined,
    inst: ?w.HINSTANCE = null,
    menu: ?w.HMENU = null,
    view_menu: ?w.HMENU = null,
    shell: w.Shell = .{},
    engine: eng.Engine = undefined,
    edit: ?w.HWND = null,
    edit_proc: ?w.WNDPROC = null,
    list: ?w.HWND = null,
    font: ?w.HFONT = null,
    font_big: ?w.HFONT = null,
    cur_arrow: ?w.HCURSOR = null,
    cur_hand: ?w.HCURSOR = null,
    cur_drag: ?w.HCURSOR = null,
    dpi: u32 = 96,

    // búfer trasero (DIB de arriba abajo)
    bb_dc: ?w.HDC = null,
    bb_bmp: ?w.HBITMAP = null,
    bb_old: ?w.HGDIOBJ = null,
    bb_bits: [*]u32 = undefined,
    bb_w: i32 = 0,
    bb_h: i32 = 0,
    client_w: i32 = 0,
    client_h: i32 = 0,

    // documento
    gen: u32 = 0,
    pages: []eng.PageGeom = &.{},
    path: []u8 = &.{},
    opening: bool = false,
    open_ms: f64 = 0,

    // disposición (en píxeles de dispositivo)
    zoom_mode: ZoomMode = .fit_width,
    zoom_pct: f64 = 100,
    scale: f64 = 1, // píxeles por punto
    wpx: []u32 = &.{},
    hpx: []u32 = &.{},
    tops: []i64 = &.{},
    doc_w: i64 = 0,
    doc_h: i64 = 0,
    gap: i32 = 12,
    scroll_x: f64 = 0,
    scroll_y: f64 = 0,
    target_x: f64 = 0,
    target_y: f64 = 0,
    animating: bool = false,
    anim_last: i128 = 0,
    restore_page: ?u32 = null,

    // caché de mosaicos (solo la toca el hilo de la interfaz)
    tiles: std.ArrayList(*eng.Tile) = .empty,
    tile_bytes: usize = 0,
    budget: usize = 512 << 20,
    tick: u64 = 0,
    rendered: u32 = 0,
    render_ms_sum: f64 = 0,
    render_ms_max: f64 = 0,

    // caja de búsqueda / ir a página
    box: BoxMode = .none,
    search_id: u32 = 0,
    search_query: []u8 = &.{},
    hits: std.ArrayList(features.Hit) = .empty,
    cur_hit: ?usize = null,
    search_done: bool = false,
    search_unsupported: bool = false,
    search_pages: u32 = 0,
    jump_on_first_hit: bool = false,
    message: [160]u16 = undefined,
    message_len: usize = 0,

    // índice y enlaces
    panel: bool = false,
    panel_w: i32 = 0,
    outline: ?[]features.OutlineItem = null,
    outline_unsupported: bool = false,
    links: std.AutoHashMapUnmanaged(u32, []features.Link) = .empty,
    hover_uri: ?[]const u8 = null,

    // ratón
    dragging: bool = false,
    drag_moved: bool = false,
    drag_x: i32 = 0,
    drag_y: i32 = 0,
    drag_sx: f64 = 0,
    drag_sy: f64 = 0,

    // medidas y depuración
    t0: i128 = 0,
    first_page_logged: bool = false,
    paints: u32 = 0,
    paint_ms_sum: f64 = 0,
    paint_ms_max: f64 = 0,
    log_file: ?std.fs.File = null,
    shot_path: ?[]u8 = null,
    auto_dir: ?[]u8 = null,
    auto_step: u32 = 0,
    auto_sub: u32 = 0,
    auto_t: i128 = 0,
    auto_paint_ms_max: f64 = 0,
    auto_paint_ms_sum: f64 = 0,
    auto_paints: u32 = 0,
    auto_blank: u32 = 0,
};

var app: App = .{};

// ---------------------------------------------------------------------------------------------
// Utilidades

fn logf(comptime fmt: []const u8, args: anytype) void {
    const f = app.log_file orelse return;
    var buf: [1024]u8 = undefined;
    const ms = @as(f64, @floatFromInt(std.time.nanoTimestamp() - app.t0)) / 1e6;
    const head = std.fmt.bufPrint(&buf, "[{d:9.1} ms] ", .{ms}) catch return;
    const body = std.fmt.bufPrint(buf[head.len..], fmt ++ "\n", args) catch return;
    f.writeAll(buf[0 .. head.len + body.len]) catch {};
}

fn sc(v: i32) i32 {
    return @divTrunc(v * @as(i32, @intCast(app.dpi)), 96);
}

fn hasDoc() bool {
    return app.pages.len > 0;
}

/// UTF-8/WTF-8 → UTF-16 terminado en 0 dentro de buf (trunca si no cabe).
fn toW(buf: []u16, s: []const u8) [:0]const u16 {
    const n = std.unicode.wtf8ToWtf16Le(buf[0 .. buf.len - 1], s) catch blk: {
        var k: usize = 0;
        for (s) |c| {
            if (k + 1 >= buf.len) break;
            buf[k] = if (c < 128) c else '?';
            k += 1;
        }
        break :blk k;
    };
    buf[n] = 0;
    return buf[0..n :0];
}

fn setMessage(comptime fmt: []const u8, args: anytype) void {
    var b8: [320]u8 = undefined;
    const s = std.fmt.bufPrint(&b8, fmt, args) catch b8[0..0];
    const ws = toW(&app.message, s);
    app.message_len = ws.len;
}

fn errorBox(comptime fmt: []const u8, args: anytype) void {
    var b8: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&b8, fmt, args) catch "Error";
    if (app.auto_dir != null) {
        // en las pruebas automáticas no hay nadie para cerrar el cuadro
        logf("cuadro de error: {s}", .{s});
        _ = w.PostMessageW(app.hwnd, w.WM_CLOSE, 0, 0);
        return;
    }
    var b16: [1024]u16 = undefined;
    _ = w.MessageBoxW(app.hwnd, toW(&b16, s), L("zpdf"), w.MB_OK | w.MB_ICONERROR);
}

fn baseName(p: []const u8) []const u8 {
    var i = p.len;
    while (i > 0) : (i -= 1) {
        if (p[i - 1] == '\\' or p[i - 1] == '/') break;
    }
    return p[i..];
}

// ---------------------------------------------------------------------------------------------
// Configuración persistente: zoom y última página de cada fichero

const MAX_RECENT = 200;

fn cfgPath(buf: []u8) ?[]const u8 {
    if (app.auto_dir != null) return null; // las pruebas no tocan la configuración del usuario
    const base = std.process.getEnvVarOwned(gpa, "LOCALAPPDATA") catch return null;
    defer gpa.free(base);
    return std.fmt.bufPrint(buf, "{s}\\zpdf\\viewer.cfg", .{base}) catch null;
}

fn readCfg() ?[]u8 {
    var pb: [1024]u8 = undefined;
    const p = cfgPath(&pb) orelse return null;
    return std.fs.cwd().readFileAlloc(gpa, p, 1 << 20) catch null;
}

fn loadSettings() void {
    const data = readCfg() orelse return;
    defer gpa.free(data);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trimRight(u8, line0, "\r");
        if (std.mem.startsWith(u8, line, "zoom ")) {
            var f = std.mem.tokenizeScalar(u8, line[5..], ' ');
            const mode = f.next() orelse continue;
            const pct = std.fmt.parseFloat(f64, f.next() orelse "100") catch 100;
            app.zoom_mode = if (std.mem.eql(u8, mode, "fit_page")) .fit_page else if (std.mem.eql(u8, mode, "custom")) .custom else .fit_width;
            app.zoom_pct = std.math.clamp(pct, MIN_PCT, MAX_PCT);
        }
    }
}

/// Página guardada para un fichero (0-based).
fn savedPage(path: []const u8) ?u32 {
    const data = readCfg() orelse return null;
    defer gpa.free(data);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trimRight(u8, line0, "\r");
        if (!std.mem.startsWith(u8, line, "page ")) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[tab + 1 ..], path)) continue;
        return std.fmt.parseInt(u32, line[5..tab], 10) catch null;
    }
    return null;
}

fn saveSettings() void {
    var pb: [1024]u8 = undefined;
    const p = cfgPath(&pb) orelse return;
    if (std.fs.path.dirname(p)) |dir| std.fs.cwd().makePath(dir) catch {};
    const old = readCfg();
    defer if (old) |o| gpa.free(o);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const mode_name = switch (app.zoom_mode) {
        .custom => "custom",
        .fit_width => "fit_width",
        .fit_page => "fit_page",
    };
    out.print(gpa, "zoom {s} {d:.2}\n", .{ mode_name, app.zoom_pct }) catch return;
    var n: usize = 0;
    if (hasDoc() and app.path.len > 0) {
        out.print(gpa, "page {d}\t{s}\n", .{ currentPage(), app.path }) catch return;
        n += 1;
    }
    if (old) |o| {
        var it = std.mem.splitScalar(u8, o, '\n');
        while (it.next()) |line0| {
            const line = std.mem.trimRight(u8, line0, "\r");
            if (!std.mem.startsWith(u8, line, "page ")) continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            if (hasDoc() and std.ascii.eqlIgnoreCase(line[tab + 1 ..], app.path)) continue;
            if (n >= MAX_RECENT) break;
            out.print(gpa, "{s}\n", .{line}) catch return;
            n += 1;
        }
    }
    std.fs.cwd().writeFile(.{ .sub_path = p, .data = out.items }) catch {};
}

// ---------------------------------------------------------------------------------------------
// Geometría de la vista

fn statusH() i32 {
    return sc(24);
}
fn viewX0() i32 {
    return if (app.panel) app.panel_w else 0;
}
fn viewW() i32 {
    return @max(1, app.client_w - viewX0());
}
fn viewH() i32 {
    return @max(1, app.client_h - statusH());
}

fn computeScale() f64 {
    const dpi_k = @as(f64, @floatFromInt(app.dpi)) / 72.0;
    if (!hasDoc()) return app.zoom_pct / 100 * dpi_k;
    const cp = if (app.tops.len == app.pages.len) currentPage() else 0;
    const g = app.pages[@min(cp, app.pages.len - 1)];
    const avail_w = @as(f64, @floatFromInt(viewW() - 2 * app.gap));
    const avail_h = @as(f64, @floatFromInt(viewH() - 2 * app.gap));
    var s = switch (app.zoom_mode) {
        .custom => app.zoom_pct / 100 * dpi_k,
        .fit_width => avail_w / g.w,
        .fit_page => @min(avail_w / g.w, avail_h / g.h),
    };
    s = std.math.clamp(s, MIN_PCT / 100 * dpi_k, MAX_PCT / 100 * dpi_k);
    if (app.zoom_mode != .custom) app.zoom_pct = s / dpi_k * 100;
    return s;
}

fn relayout() void {
    app.gap = sc(10);
    if (!hasDoc()) return;
    const n = app.pages.len;
    if (app.tops.len != n) {
        gpa.free(app.tops);
        gpa.free(app.wpx);
        gpa.free(app.hpx);
        app.tops = gpa.alloc(i64, n) catch @panic("memoria");
        app.wpx = gpa.alloc(u32, n) catch @panic("memoria");
        app.hpx = gpa.alloc(u32, n) catch @panic("memoria");
        @memset(app.tops, 0);
        @memset(app.wpx, 1);
        @memset(app.hpx, 1);
    }
    app.scale = computeScale();
    var y: i64 = app.gap;
    var maxw: i64 = 0;
    for (app.pages, 0..) |g, i| {
        const pw: u32 = @intFromFloat(@max(1, @round(g.w * app.scale)));
        const ph: u32 = @intFromFloat(@max(1, @round(g.h * app.scale)));
        app.wpx[i] = pw;
        app.hpx[i] = ph;
        app.tops[i] = y;
        y += @as(i64, ph) + app.gap;
        maxw = @max(maxw, pw);
    }
    app.doc_h = y;
    app.doc_w = maxw + 2 * app.gap;
}

fn maxScrollX() f64 {
    return @floatFromInt(@max(0, app.doc_w - viewW()));
}
fn maxScrollY() f64 {
    return @floatFromInt(@max(0, app.doc_h - viewH()));
}

fn clampScroll() void {
    app.scroll_x = std.math.clamp(app.scroll_x, 0, maxScrollX());
    app.scroll_y = std.math.clamp(app.scroll_y, 0, maxScrollY());
    app.target_x = std.math.clamp(app.target_x, 0, maxScrollX());
    app.target_y = std.math.clamp(app.target_y, 0, maxScrollY());
}

/// x de la página i en coordenadas del documento (centrada).
fn pageLeft(i: usize) i64 {
    const area = @max(@as(i64, viewW()), app.doc_w);
    return @divFloor(area - app.wpx[i], 2);
}

/// Primera página cuyo borde inferior pasa de y (búsqueda binaria).
fn pageAtY(y: f64) usize {
    var lo: usize = 0;
    var hi: usize = app.tops.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const bottom = @as(f64, @floatFromInt(app.tops[mid] + app.hpx[mid] + app.gap));
        if (bottom <= y) lo = mid + 1 else hi = mid;
    }
    return @min(lo, app.tops.len -| 1);
}

fn currentPage() usize {
    if (!hasDoc() or app.tops.len == 0) return 0;
    if (app.scroll_y >= maxScrollY() - 1 and maxScrollY() > 0) {
        // al final del todo: la última página que se ve
        return pageAtY(app.scroll_y + @as(f64, @floatFromInt(viewH())) - 1);
    }
    return pageAtY(app.scroll_y + @as(f64, @floatFromInt(viewH())) * 0.3);
}

fn pageRectView(i: usize) Rect {
    const x0: i32 = @intCast(pageLeft(i) - @as(i64, @intFromFloat(@round(app.scroll_x))) + viewX0());
    const y0: i32 = @intCast(std.math.clamp(app.tops[i] - @as(i64, @intFromFloat(@round(app.scroll_y))), -(1 << 30), 1 << 30));
    return .{ .x0 = x0, .y0 = y0, .x1 = x0 + @as(i32, @intCast(app.wpx[i])), .y1 = y0 +| @as(i32, @intCast(app.hpx[i])) };
}

const VisRange = struct { first: usize, last: usize };
fn visiblePages() ?VisRange {
    if (!hasDoc() or app.tops.len == 0) return null;
    const first = pageAtY(app.scroll_y);
    var last = first;
    const bottom = app.scroll_y + @as(f64, @floatFromInt(viewH()));
    while (last + 1 < app.tops.len and @as(f64, @floatFromInt(app.tops[last + 1])) < bottom) last += 1;
    return .{ .first = first, .last = last };
}

// ---------------------------------------------------------------------------------------------
// Zoom y movimiento

const Anchor = struct { page: usize, fx: f64, fy: f64, ax: f64, ay: f64 };

fn captureAnchor(ax: f64, ay: f64) ?Anchor {
    if (!hasDoc() or app.tops.len == 0) return null;
    const dy = app.scroll_y + ay;
    const dx = app.scroll_x + ax;
    const i = pageAtY(dy);
    const fy = (dy - @as(f64, @floatFromInt(app.tops[i]))) / @as(f64, @floatFromInt(app.hpx[i]));
    const fx = (dx - @as(f64, @floatFromInt(pageLeft(i)))) / @as(f64, @floatFromInt(app.wpx[i]));
    return .{ .page = i, .fx = fx, .fy = fy, .ax = ax, .ay = ay };
}

fn restoreAnchor(a: Anchor) void {
    const i = a.page;
    app.scroll_y = @as(f64, @floatFromInt(app.tops[i])) + a.fy * @as(f64, @floatFromInt(app.hpx[i])) - a.ay;
    app.scroll_x = @as(f64, @floatFromInt(pageLeft(i))) + a.fx * @as(f64, @floatFromInt(app.wpx[i])) - a.ax;
    app.target_x = app.scroll_x;
    app.target_y = app.scroll_y;
    clampScroll();
    app.scroll_x = app.target_x;
    app.scroll_y = app.target_y;
}

/// Cambia el zoom manteniendo fijo el punto (ax, ay) de la vista.
fn setZoom(mode: ZoomMode, pct: f64, ax: f64, ay: f64) void {
    const anchor = captureAnchor(ax, ay);
    // si había animación, se termina de golpe para que el ancla sea estable
    app.animating = false;
    app.zoom_mode = mode;
    app.zoom_pct = std.math.clamp(pct, MIN_PCT, MAX_PCT);
    relayout();
    if (anchor) |a| restoreAnchor(a) else clampScroll();
    viewChanged();
    updateMenuChecks();
}

fn zoomAtCenter(mode: ZoomMode, pct: f64) void {
    setZoom(mode, pct, @as(f64, @floatFromInt(viewW())) / 2, @as(f64, @floatFromInt(viewH())) / 2);
}

fn zoomStep(dir: i32) void {
    const cur = app.zoom_pct;
    var next = cur;
    if (dir > 0) {
        for (ZOOM_STEPS) |s| if (s > cur * 1.01) {
            next = s;
            break;
        };
        if (next == cur) next = MAX_PCT;
    } else {
        var i: usize = ZOOM_STEPS.len;
        while (i > 0) : (i -= 1) if (ZOOM_STEPS[i - 1] < cur * 0.99) {
            next = ZOOM_STEPS[i - 1];
            break;
        };
        if (next == cur) next = MIN_PCT;
    }
    zoomAtCenter(.custom, next);
}

fn scrollBy(dx: f64, dy: f64, smooth: bool) void {
    app.target_x += dx;
    app.target_y += dy;
    clampScroll();
    if (smooth) {
        startAnim();
    } else {
        app.scroll_x = app.target_x;
        app.scroll_y = app.target_y;
        viewChanged();
    }
}

fn scrollTo(x: f64, y: f64) void {
    app.target_x = x;
    app.target_y = y;
    app.animating = false;
    clampScroll();
    app.scroll_x = app.target_x;
    app.scroll_y = app.target_y;
    viewChanged();
}

fn goToPage(i: usize, frac_y: f64) void {
    if (!hasDoc()) return;
    const p = @min(i, app.pages.len - 1);
    const y = @as(f64, @floatFromInt(app.tops[p] - app.gap)) + frac_y * @as(f64, @floatFromInt(app.hpx[p]));
    scrollTo(app.target_x, y);
}

fn startAnim() void {
    if (!app.animating) {
        app.animating = true;
        app.anim_last = std.time.nanoTimestamp();
        _ = w.SetTimer(app.hwnd, TIMER_ANIM, 8, null);
    }
}

fn animTick() void {
    if (!app.animating) {
        _ = w.KillTimer(app.hwnd, TIMER_ANIM);
        return;
    }
    const now = std.time.nanoTimestamp();
    const dt = std.math.clamp(@as(f64, @floatFromInt(now - app.anim_last)) / 1e9, 0.001, 0.05);
    app.anim_last = now;
    const k = 1 - @exp(-dt * 16);
    app.scroll_x += (app.target_x - app.scroll_x) * k;
    app.scroll_y += (app.target_y - app.scroll_y) * k;
    if (@abs(app.target_x - app.scroll_x) < 0.5 and @abs(app.target_y - app.scroll_y) < 0.5) {
        app.scroll_x = app.target_x;
        app.scroll_y = app.target_y;
        app.animating = false;
        _ = w.KillTimer(app.hwnd, TIMER_ANIM);
    }
    viewChanged();
}

/// Tras cualquier cambio de posición o zoom: barras, peticiones y repintado.
fn viewChanged() void {
    updateScrollbars();
    updateWants();
    updateTitle();
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn updateScrollbars() void {
    var si = w.SCROLLINFO{ .fMask = w.SIF_ALL | w.SIF_DISABLENOSCROLL };
    si.nMin = 0;
    si.nMax = @intCast(@max(0, @min(app.doc_h, std.math.maxInt(i32)) - 1));
    si.nPage = @intCast(viewH());
    si.nPos = @intFromFloat(@round(app.scroll_y));
    _ = w.SetScrollInfo(app.hwnd, w.SB_VERT, &si, 1);
    var sh = w.SCROLLINFO{ .fMask = w.SIF_ALL };
    if (app.doc_w > viewW()) {
        sh.nMax = @intCast(@min(app.doc_w, std.math.maxInt(i32)) - 1);
        sh.nPage = @intCast(viewW());
        sh.nPos = @intFromFloat(@round(app.scroll_x));
    }
    _ = w.SetScrollInfo(app.hwnd, w.SB_HORZ, &sh, 1);
}

var title_last: [256]u16 = undefined;
var title_last_len: usize = 0;
fn updateTitle() void {
    var b8: [600]u8 = undefined;
    const s = if (hasDoc())
        std.fmt.bufPrint(&b8, "{s} — {d}/{d} — {d:.0} % — zpdf", .{ baseName(app.path), currentPage() + 1, app.pages.len, app.zoom_pct }) catch "zpdf"
    else
        "zpdf";
    var b16: [256]u16 = undefined;
    const ws = toW(&b16, s);
    if (ws.len == title_last_len and std.mem.eql(u16, ws, title_last[0..ws.len])) return;
    @memcpy(title_last[0..ws.len], ws);
    title_last_len = ws.len;
    _ = w.SetWindowTextW(app.hwnd, ws);
}

// ---------------------------------------------------------------------------------------------
// Caché de mosaicos y peticiones al hilo de trabajo

fn findTile(j: eng.Job) ?*eng.Tile {
    for (app.tiles.items) |t| if (t.job.eql(j)) return t;
    return null;
}

fn pageHasAny(page: u32) bool {
    for (app.tiles.items) |t| if (t.job.page == page and t.job.gen == app.gen) return true;
    return false;
}

fn hasFullExact(page: usize) bool {
    const j = fullJob(page);
    return findTile(j) != null;
}

fn fullJob(i: usize) eng.Job {
    return .{ .gen = app.gen, .page = @intCast(i), .wpx = app.wpx[i], .hpx = app.hpx[i], .x0 = 0, .y0 = 0, .x1 = @intCast(app.wpx[i]), .y1 = @intCast(app.hpx[i]) };
}

fn isTiled(i: usize) bool {
    return @as(u64, app.wpx[i]) * app.hpx[i] > TILED_PX;
}

fn thumbJob(i: usize) eng.Job {
    const g = app.pages[i];
    const f = @sqrt(THUMB_PX / (g.w * g.h));
    const tw: u32 = @intFromFloat(@max(1, @round(g.w * f)));
    const th: u32 = @intFromFloat(@max(1, @round(g.h * f)));
    return .{ .gen = app.gen, .page = @intCast(i), .wpx = tw, .hpx = th, .x0 = 0, .y0 = 0, .x1 = @intCast(tw), .y1 = @intCast(th) };
}

/// Recorre los mosaicos de la página i (por mosaicos) que tocan la vista.
fn visibleTiles(i: usize, ctx: anytype, comptime f: fn (@TypeOf(ctx), eng.Job, Rect) void) void {
    const r = pageRectView(i);
    const vx0 = @max(0, viewX0() - r.x0);
    const vy0 = @max(0, 0 - r.y0);
    const vx1 = @min(@as(i32, @intCast(app.wpx[i])), viewX0() + viewW() - r.x0);
    const vy1 = @min(@as(i32, @intCast(app.hpx[i])), viewH() - r.y0);
    if (vx1 <= vx0 or vy1 <= vy0) return;
    var ty = @divFloor(vy0, TILE);
    while (ty * TILE < vy1) : (ty += 1) {
        var tx = @divFloor(vx0, TILE);
        while (tx * TILE < vx1) : (tx += 1) {
            const j = eng.Job{ .gen = app.gen, .page = @intCast(i), .wpx = app.wpx[i], .hpx = app.hpx[i], .x0 = tx * TILE, .y0 = ty * TILE, .x1 = @min((tx + 1) * TILE, @as(i32, @intCast(app.wpx[i]))), .y1 = @min((ty + 1) * TILE, @as(i32, @intCast(app.hpx[i]))) };
            f(ctx, j, r);
        }
    }
}

fn countMissing(n: *usize, j: eng.Job, _: Rect) void {
    if (findTile(j) == null) n.* += 1;
}

const Cand = struct { job: eng.Job, prio: f64 };

const TileCands = struct {
    list: *std.ArrayList(Cand),
    cx: f64,
    cy: f64,
    fn add(c: TileCands, j: eng.Job, r: Rect) void {
        if (findTile(j) != null) return;
        const mx = @as(f64, @floatFromInt(r.x0 + @divTrunc(j.x0 + j.x1, 2))) - c.cx;
        const my = @as(f64, @floatFromInt(r.y0 + @divTrunc(j.y0 + j.y1, 2))) - c.cy;
        c.list.append(gpa, .{ .job = j, .prio = mx * mx + my * my }) catch {};
    }
};

fn candLess(_: void, a: Cand, b: Cand) bool {
    return a.prio < b.prio;
}

/// Decide qué hay que dibujar (lo visible primero, por cercanía al centro; luego vecinas) y
/// se lo pasa al hilo de trabajo, que descarta lo que ya no se pida.
fn updateWants() void {
    if (!hasDoc()) return;
    const vr = visiblePages() orelse return;
    var cands: std.ArrayList(Cand) = .empty;
    defer cands.deinit(gpa);
    const vw = viewW();
    const vh = viewH();
    const cx = @as(f64, @floatFromInt(viewX0())) + @as(f64, @floatFromInt(vw)) / 2;
    const cy = @as(f64, @floatFromInt(vh)) / 2;
    var i = vr.first;
    while (i <= vr.last) : (i += 1) {
        const r = pageRectView(i);
        if (isTiled(i)) {
            const thumb = thumbJob(i);
            if (findTile(thumb) == null and !pageHasAny(@intCast(i)))
                cands.append(gpa, .{ .job = thumb, .prio = -1e12 }) catch {};
            visibleTiles(i, TileCands{ .list = &cands, .cx = cx, .cy = cy }, TileCands.add);
        } else {
            const j = fullJob(i);
            if (findTile(j) != null) continue;
            const my = @as(f64, @floatFromInt(@divTrunc(@max(r.y0, 0) + @min(r.y1, vh), 2))) - cy;
            cands.append(gpa, .{ .job = j, .prio = my * my }) catch {};
        }
    }
    std.mem.sort(Cand, cands.items, {}, candLess);
    // vecinas: dos por delante y una por detrás (en miniatura si van por mosaicos)
    const pre = [_]i64{ 1, 2, -1, 3 };
    for (pre) |d| {
        const k = @as(i64, @intCast(if (d > 0) vr.last else vr.first)) + d;
        if (k < 0 or k >= app.pages.len) continue;
        const ku: usize = @intCast(k);
        const j = if (isTiled(ku)) thumbJob(ku) else fullJob(ku);
        if (isTiled(ku) and pageHasAny(@intCast(ku))) continue;
        if (findTile(j) != null) continue;
        // no precargar páginas enormes ni si la caché ya va llena
        const bytes = j.tw() * j.th() * 4;
        if (bytes > 24 << 20 or app.tile_bytes + bytes > app.budget * 3 / 4) break;
        cands.append(gpa, .{ .job = j, .prio = 1e18 }) catch {};
    }
    var jobs: [256]eng.Job = undefined;
    var n: usize = 0;
    for (cands.items) |c| {
        if (n == jobs.len) break;
        jobs[n] = c.job;
        n += 1;
    }
    app.engine.setWants(jobs[0..n]);
}

fn addTile(t: *eng.Tile) void {
    if (t.job.gen != app.gen or findTile(t.job) != null) {
        freeTile(t);
        return;
    }
    t.last_use = app.tick;
    app.tiles.append(gpa, t) catch {
        freeTile(t);
        return;
    };
    app.tile_bytes += t.bgra.len;
    app.rendered += 1;
    app.render_ms_sum += t.ms;
    app.render_ms_max = @max(app.render_ms_max, t.ms);
    logf("mosaico p{d} {d}x{d} [{d},{d}-{d},{d}] {d:.1} ms{s}", .{ t.job.page + 1, t.job.wpx, t.job.hpx, t.job.x0, t.job.y0, t.job.x1, t.job.y1, t.ms, if (t.failed) " (fallo)" else "" });
    evict();
}

fn freeTile(t: *eng.Tile) void {
    gpa.free(t.bgra);
    gpa.destroy(t);
}

/// Echa lo menos usado hasta caber en el presupuesto (nunca lo pintado en el último cuadro).
fn evict() void {
    while (app.tile_bytes > app.budget) {
        var best: ?usize = null;
        for (app.tiles.items, 0..) |t, k| {
            if (t.last_use >= app.tick) continue;
            if (best == null or t.last_use < app.tiles.items[best.?].last_use) best = k;
        }
        const k = best orelse break;
        const t = app.tiles.swapRemove(k);
        app.tile_bytes -= t.bgra.len;
        freeTile(t);
    }
}

fn clearTiles() void {
    for (app.tiles.items) |t| freeTile(t);
    app.tiles.clearRetainingCapacity();
    app.tile_bytes = 0;
}

// ---------------------------------------------------------------------------------------------
// Pintado

fn ensureBackBuffer(cw: i32, ch: i32) void {
    if (app.bb_dc != null and app.bb_w >= cw and app.bb_h >= ch) return;
    const nw: i32 = @max(cw, app.bb_w, 16);
    const nh: i32 = @max(ch, app.bb_h, 16);
    if (app.bb_dc) |dc| {
        _ = w.SelectObject(dc, app.bb_old.?);
        _ = w.DeleteObject(app.bb_bmp.?);
        _ = w.DeleteDC(dc);
    }
    const sdc = w.GetDC(app.hwnd);
    defer if (sdc) |d| {
        _ = w.ReleaseDC(app.hwnd, d);
    };
    const dc = w.CreateCompatibleDC(sdc) orelse return;
    var bi = w.BITMAPINFO{};
    bi.bmiHeader.biWidth = nw;
    bi.bmiHeader.biHeight = -nh;
    var bits: ?*anyopaque = null;
    const bmp = w.CreateDIBSection(dc, &bi, w.DIB_RGB_COLORS, &bits, null, 0) orelse {
        _ = w.DeleteDC(dc);
        return;
    };
    app.bb_old = w.SelectObject(dc, bmp);
    app.bb_dc = dc;
    app.bb_bmp = bmp;
    app.bb_bits = @ptrCast(@alignCast(bits.?));
    app.bb_w = nw;
    app.bb_h = nh;
}

/// Relleno sólido recortado a `clip`.
fn fillRect(r: Rect, clip: Rect, color: u32) void {
    const x0 = @max(r.x0, clip.x0);
    const y0 = @max(r.y0, clip.y0);
    const x1 = @min(r.x1, clip.x1);
    const y1 = @min(r.y1, clip.y1);
    if (x1 <= x0 or y1 <= y0) return;
    var y = y0;
    while (y < y1) : (y += 1) {
        const row = app.bb_bits + @as(usize, @intCast(y)) * @as(usize, @intCast(app.bb_w));
        @memset(row[@intCast(x0)..@intCast(x1)], color);
    }
}

/// Mezcla un color con alfa (0..255) sobre el búfer.
fn blendRect(r: Rect, clip: Rect, color: u32, alpha: u32) void {
    const x0 = @max(r.x0, clip.x0);
    const y0 = @max(r.y0, clip.y0);
    const x1 = @min(r.x1, clip.x1);
    const y1 = @min(r.y1, clip.y1);
    if (x1 <= x0 or y1 <= y0) return;
    const cr = (color >> 16) & 255;
    const cg = (color >> 8) & 255;
    const cb = color & 255;
    const ia = 255 - alpha;
    var y = y0;
    while (y < y1) : (y += 1) {
        const row = app.bb_bits + @as(usize, @intCast(y)) * @as(usize, @intCast(app.bb_w));
        for (row[@intCast(x0)..@intCast(x1)]) |*p| {
            const v = p.*;
            // multiplicar: así el texto negro sigue negro (como un rotulador)
            const r8 = (((v >> 16) & 255) * (ia + alpha * cr / 255)) / 255;
            const g8 = (((v >> 8) & 255) * (ia + alpha * cg / 255)) / 255;
            const b8 = ((v & 255) * (ia + alpha * cb / 255)) / 255;
            p.* = 0xFF000000 | (r8 << 16) | (g8 << 8) | b8;
        }
    }
}

/// Copia un mosaico a su escala exacta (memcpy por filas).
fn blitTile(t: *const eng.Tile, dx: i32, dy: i32, clip: Rect) void {
    const tw: i32 = @intCast(t.job.tw());
    const th: i32 = @intCast(t.job.th());
    const x0 = @max(dx, clip.x0);
    const y0 = @max(dy, clip.y0);
    const x1 = @min(dx + tw, clip.x1);
    const y1 = @min(dy + th, clip.y1);
    if (x1 <= x0 or y1 <= y0) return;
    const src: [*]const u32 = @ptrCast(@alignCast(t.bgra.ptr));
    const n: usize = @intCast(x1 - x0);
    var y = y0;
    while (y < y1) : (y += 1) {
        const srow = src + @as(usize, @intCast(y - dy)) * @as(usize, @intCast(tw)) + @as(usize, @intCast(x0 - dx));
        const drow = app.bb_bits + @as(usize, @intCast(y)) * @as(usize, @intCast(app.bb_w)) + @as(usize, @intCast(x0));
        @memcpy(drow[0..n], srow[0..n]);
    }
}

/// Dibuja un mosaico de otra escala estirado a la actual (GDI, solo la parte visible).
fn stretchTile(t: *const eng.Tile, page: usize, pr: Rect, clip: Rect) void {
    const fx = @as(f64, @floatFromInt(app.wpx[page])) / @as(f64, @floatFromInt(t.job.wpx));
    const fy = @as(f64, @floatFromInt(app.hpx[page])) / @as(f64, @floatFromInt(t.job.hpx));
    // destino completo del mosaico
    const ox = @as(f64, @floatFromInt(pr.x0));
    const oy = @as(f64, @floatFromInt(pr.y0));
    const dx0 = ox + @as(f64, @floatFromInt(t.job.x0)) * fx;
    const dy0 = oy + @as(f64, @floatFromInt(t.job.y0)) * fy;
    const dx1 = ox + @as(f64, @floatFromInt(t.job.x1)) * fx;
    const dy1 = oy + @as(f64, @floatFromInt(t.job.y1)) * fy;
    const cx0 = @max(dx0, @as(f64, @floatFromInt(clip.x0)));
    const cy0 = @max(dy0, @as(f64, @floatFromInt(clip.y0)));
    const cx1 = @min(dx1, @as(f64, @floatFromInt(clip.x1)));
    const cy1 = @min(dy1, @as(f64, @floatFromInt(clip.y1)));
    if (cx1 <= cx0 or cy1 <= cy0) return;
    const tw: i32 = @intCast(t.job.tw());
    const th: i32 = @intCast(t.job.th());
    // parte del origen que cae en la vista (en píxeles enteros del mosaico)
    const sx0: i32 = std.math.clamp(@as(i32, @intFromFloat(@floor((cx0 - dx0) / fx))), 0, tw - 1);
    const sy0: i32 = std.math.clamp(@as(i32, @intFromFloat(@floor((cy0 - dy0) / fy))), 0, th - 1);
    const sx1: i32 = std.math.clamp(@as(i32, @intFromFloat(@ceil((cx1 - dx0) / fx))), sx0 + 1, tw);
    const sy1: i32 = std.math.clamp(@as(i32, @intFromFloat(@ceil((cy1 - dy0) / fy))), sy0 + 1, th);
    const ex0: i32 = @intFromFloat(@round(dx0 + @as(f64, @floatFromInt(sx0)) * fx));
    const ey0: i32 = @intFromFloat(@round(dy0 + @as(f64, @floatFromInt(sy0)) * fy));
    const ex1: i32 = @intFromFloat(@round(dx0 + @as(f64, @floatFromInt(sx1)) * fx));
    const ey1: i32 = @intFromFloat(@round(dy0 + @as(f64, @floatFromInt(sy1)) * fy));
    if (ex1 <= ex0 or ey1 <= ey0) return;
    // las filas que hacen falta, como un DIB de arriba abajo que empieza en sy0
    var bi = w.BITMAPINFO{};
    bi.bmiHeader.biWidth = tw;
    bi.bmiHeader.biHeight = -(sy1 - sy0);
    const bits = t.bgra.ptr + @as(usize, @intCast(sy0)) * @as(usize, @intCast(tw)) * 4;
    const dc = app.bb_dc.?;
    _ = w.SetStretchBltMode(dc, if (fx < 1) w.HALFTONE else w.COLORONCOLOR);
    _ = w.SetBrushOrgEx(dc, 0, 0, null);
    _ = w.StretchDIBits(dc, ex0, ey0, ex1 - ex0, ey1 - ey0, sx0, 0, sx1 - sx0, sy1 - sy0, bits, &bi, w.DIB_RGB_COLORS, w.SRCCOPY);
}

fn tileLessWpx(_: void, a: *eng.Tile, b: *eng.Tile) bool {
    return a.job.wpx < b.job.wpx;
}

fn drawText(s: []const u16, r: w.RECT, color: u32, flags: u32, font: ?w.HFONT) void {
    const dc = app.bb_dc.?;
    if (font) |f| _ = w.SelectObject(dc, f);
    _ = w.SetBkMode(dc, w.TRANSPARENT);
    _ = w.SetTextColor(dc, color);
    var rr = r;
    _ = w.DrawTextW(dc, s.ptr, @intCast(s.len), &rr, flags | w.DT_NOPREFIX | w.DT_SINGLELINE);
}

fn paint(hdc: w.HDC) void {
    var timer = std.time.Timer.start() catch unreachable;
    const cw = app.client_w;
    const ch = app.client_h;
    if (cw <= 0 or ch <= 0) return;
    ensureBackBuffer(cw, ch);
    const dc = app.bb_dc orelse return;
    app.tick += 1;
    const vx0 = viewX0();
    const view = Rect{ .x0 = vx0, .y0 = 0, .x1 = cw, .y1 = viewH() };
    _ = w.GdiFlush();
    fillRect(view, view, BG);

    var all_sharp = true;
    if (visiblePages()) |vr| {
        // 1) sombras y papel en blanco
        var i = vr.first;
        while (i <= vr.last) : (i += 1) {
            const r = pageRectView(i);
            const sh = sc(2);
            fillRect(.{ .x0 = r.x0 + sh, .y0 = r.y0 + sh, .x1 = r.x1 + sh, .y1 = r.y1 + sh }, view, SHADOW);
            fillRect(r, view, 0xFFFFFFFF);
        }
        // 2) versiones de otra escala, estiradas (de menos a más detalle)
        var stale: std.ArrayList(*eng.Tile) = .empty;
        defer stale.deinit(gpa);
        i = vr.first;
        while (i <= vr.last) : (i += 1) {
            if (hasFullExact(i)) continue;
            const r = pageRectView(i);
            stale.clearRetainingCapacity();
            for (app.tiles.items) |t| {
                if (t.job.page != i or t.job.gen != app.gen) continue;
                if (t.job.wpx == app.wpx[i] and t.job.hpx == app.hpx[i]) continue;
                stale.append(gpa, t) catch {};
            }
            if (stale.items.len == 0) continue;
            std.mem.sort(*eng.Tile, stale.items, {}, tileLessWpx);
            for (stale.items) |t| {
                stretchTile(t, i, r, view);
                t.last_use = app.tick;
            }
        }
        _ = w.GdiFlush();
        // 3) lo nítido, a su escala
        var any_blank = false;
        i = vr.first;
        while (i <= vr.last) : (i += 1) {
            if (!pageHasAny(@intCast(i))) any_blank = true;
            const r = pageRectView(i);
            var covered = false;
            for (app.tiles.items) |t| {
                if (t.job.page != i or t.job.gen != app.gen) continue;
                if (t.job.wpx != app.wpx[i] or t.job.hpx != app.hpx[i]) continue;
                blitTile(t, r.x0 + t.job.x0, r.y0 + t.job.y0, view);
                t.last_use = app.tick;
                if (t.job.isFull()) covered = true;
            }
            if (isTiled(i)) {
                var missing: usize = 0;
                visibleTiles(i, &missing, countMissing);
                covered = missing == 0;
            }
            if (!covered) all_sharp = false;
        }
        if (any_blank) app.auto_blank += 1;
        // 4) coincidencias de búsqueda
        for (app.hits.items, 0..) |h, k| {
            if (h.page < vr.first or h.page > vr.last) continue;
            const r = pageRectView(h.page);
            const vrr = app.pages[h.page].rectToView(h.rect);
            const hr = Rect{
                .x0 = r.x0 + @as(i32, @intFromFloat(@floor(vrr.x0 * app.scale))),
                .y0 = r.y0 + @as(i32, @intFromFloat(@floor(vrr.y0 * app.scale))),
                .x1 = r.x0 + @as(i32, @intFromFloat(@ceil(vrr.x1 * app.scale))),
                .y1 = r.y0 + @as(i32, @intFromFloat(@ceil(vrr.y1 * app.scale))),
            };
            const is_cur = app.cur_hit != null and app.cur_hit.? == k;
            blendRect(hr, view, if (is_cur) 0xFFFF8C00 else 0xFFFFE000, if (is_cur) 150 else 110);
        }
    } else if (!hasDoc()) {
        const msg = if (app.opening) L("Abriendo…") else L("Abre un PDF con Ctrl+O o arrástralo a la ventana");
        drawText(msg, .{ .left = vx0, .top = 0, .right = cw, .bottom = viewH() }, w.rgb(230, 230, 230), w.DT_CENTER | w.DT_VCENTER, app.font_big);
    }

    // 5) barra de la caja de búsqueda / ir a
    if (app.box != .none) {
        const er = editRect();
        const label = if (app.box == .search) L("Buscar:") else L("Ir a la página:");
        const lw = sc(if (app.box == .search) 60 else 100);
        const bar = Rect{ .x0 = er.left - lw - sc(10), .y0 = er.top - sc(6), .x1 = er.right + sc(6), .y1 = er.bottom + sc(6) };
        fillRect(bar, view, 0xFF2B2D30);
        drawText(label, .{ .left = bar.x0 + sc(8), .top = er.top, .right = er.left - sc(4), .bottom = er.bottom }, w.rgb(235, 235, 235), w.DT_LEFT | w.DT_VCENTER, app.font);
    }

    // 6) barra de estado
    {
        const sr = Rect{ .x0 = 0, .y0 = ch - statusH(), .x1 = cw, .y1 = ch };
        fillRect(sr, .{ .x0 = 0, .y0 = 0, .x1 = cw, .y1 = ch }, 0xFF202124);
        var b8: [400]u8 = undefined;
        var b16: [400]u16 = undefined;
        const left = if (hasDoc())
            std.fmt.bufPrint(&b8, "  Página {d} / {d}      {d:.0} %{s}      {s}", .{
                currentPage() + 1,
                app.pages.len,
                app.zoom_pct,
                switch (app.zoom_mode) {
                    .custom => "",
                    .fit_width => " (ancho)",
                    .fit_page => " (página)",
                },
                if (all_sharp) "" else "dibujando…",
            }) catch ""
        else
            "  zpdf";
        const r0 = w.RECT{ .left = 0, .top = sr.y0, .right = cw - sc(8), .bottom = ch };
        drawText(toW(&b16, left), r0, w.rgb(220, 220, 220), w.DT_LEFT | w.DT_VCENTER, app.font);
        if (app.hover_uri) |u| {
            drawText(toW(&b16, u), r0, w.rgb(140, 190, 255), w.DT_RIGHT | w.DT_VCENTER | w.DT_END_ELLIPSIS, app.font);
        } else if (app.message_len > 0) {
            drawText(app.message[0..app.message_len], r0, w.rgb(255, 210, 120), w.DT_RIGHT | w.DT_VCENTER, app.font);
        }
    }
    _ = w.GdiFlush();
    _ = w.BitBlt(hdc, 0, 0, cw, ch, dc, 0, 0, w.SRCCOPY);

    const ms = @as(f64, @floatFromInt(timer.read())) / 1e6;
    app.paints += 1;
    app.paint_ms_sum += ms;
    app.paint_ms_max = @max(app.paint_ms_max, ms);
    if (ms > 12) logf("cuadro lento: {d:.1} ms ({d} mosaicos en caché)", .{ ms, app.tiles.items.len });
    app.auto_paints += 1;
    app.auto_paint_ms_sum += ms;
    app.auto_paint_ms_max = @max(app.auto_paint_ms_max, ms);
    if (hasDoc() and all_sharp and !app.first_page_logged) {
        app.first_page_logged = true;
        logf("primera vista nítida: {d:.1} ms desde el arranque (abrir {d:.1} ms)", .{ @as(f64, @floatFromInt(std.time.nanoTimestamp() - app.t0)) / 1e6, app.open_ms });
    }
}

// ---------------------------------------------------------------------------------------------
// Capturas PNG del búfer (para pruebas)

fn writePng(path: []const u8, px: [*]const u32, stride: usize, wu: usize, hu: usize) !void {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    try raw.ensureTotalCapacity(gpa, (wu * 3 + 1) * hu);
    for (0..hu) |y| {
        raw.appendAssumeCapacity(0);
        const row = px + y * stride;
        for (0..wu) |x| {
            const v = row[x];
            raw.appendAssumeCapacity(@truncate(v >> 16));
            raw.appendAssumeCapacity(@truncate(v >> 8));
            raw.appendAssumeCapacity(@truncate(v));
        }
    }
    // zlib con bloques sin comprimir
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (true) {
        const n = @min(raw.items.len - off, 65535);
        const last = off + n == raw.items.len;
        try z.append(gpa, if (last) 1 else 0);
        const n16: u16 = @intCast(n);
        try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, n16)));
        try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~n16)));
        try z.appendSlice(gpa, raw.items[off .. off + n]);
        off += n;
        if (last) break;
    }
    const ad = std.hash.Adler32.hash(raw.items);
    try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, ad)));

    const f = try std.fs.cwd().createFile(path, .{});
    defer f.close();
    try f.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(wu), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(hu), .big);
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try pngChunk(f, "IHDR", &ihdr);
    try pngChunk(f, "IDAT", z.items);
    try pngChunk(f, "IEND", "");
}

fn pngChunk(f: std.fs.File, kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try f.writeAll(&len);
    try f.writeAll(kind);
    try f.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try f.writeAll(&c);
}

/// Captura la ventana tal como se ve (con la caja de texto y el panel, que son ventanas hijas).
fn screenshot(path: []const u8) void {
    const hdc = w.GetDC(app.hwnd) orelse return;
    paint(hdc);
    defer _ = w.ReleaseDC(app.hwnd, hdc);
    const cw = app.client_w;
    const ch = app.client_h;
    const dc = w.CreateCompatibleDC(hdc) orelse return;
    defer _ = w.DeleteDC(dc);
    var bi = w.BITMAPINFO{};
    bi.bmiHeader.biWidth = cw;
    bi.bmiHeader.biHeight = -ch;
    var bits: ?*anyopaque = null;
    const bmp = w.CreateDIBSection(dc, &bi, w.DIB_RGB_COLORS, &bits, null, 0) orelse return;
    defer _ = w.DeleteObject(bmp);
    const old = w.SelectObject(dc, bmp);
    // PW_CLIENTONLY | PW_RENDERFULLCONTENT
    if (w.PrintWindow(app.hwnd, dc, 3) == 0) _ = w.BitBlt(dc, 0, 0, cw, ch, hdc, 0, 0, w.SRCCOPY);
    _ = w.GdiFlush();
    writePng(path, @ptrCast(@alignCast(bits.?)), @intCast(cw), @intCast(cw), @intCast(ch)) catch |e| logf("captura {s}: {s}", .{ path, @errorName(e) });
    if (old) |o| _ = w.SelectObject(dc, o);
    logf("captura {s}", .{path});
}

// ---------------------------------------------------------------------------------------------
// Abrir documentos

fn openPath(path: []const u8) void {
    if (hasDoc()) saveSettings();
    app.opening = true;
    setMessage("Abriendo {s}…", .{baseName(path)});
    app.engine.requestOpen(path);
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn onOpened(o: *eng.Opened) void {
    defer gpa.destroy(o);
    app.opening = false;
    if (o.err) |err| {
        defer gpa.free(o.path);
        app.message_len = 0;
        logf("error al abrir {s}: {s}", .{ o.path, @errorName(err) });
        const why: []const u8 = switch (err) {
            error.FileNotFound => "no existe el fichero",
            error.AccessDenied => "sin permiso para leerlo",
            error.SinPaginas => "el documento no tiene páginas",
            else => "no es un PDF válido o está dañado",
        };
        errorBox("No se pudo abrir «{s}»: {s} ({s}).", .{ baseName(o.path), why, @errorName(err) });
        _ = w.InvalidateRect(app.hwnd, null, 0);
        return;
    }
    // fuera lo del documento anterior
    clearTiles();
    gpa.free(app.pages);
    gpa.free(app.path);
    clearDocExtras();
    app.pages = o.pages;
    app.path = o.path;
    app.gen = o.gen;
    app.open_ms = o.ms;
    app.message_len = 0;
    logf("abierto {s}: {d} páginas en {d:.1} ms", .{ o.path, o.pages.len, o.ms });
    app.scroll_x = 0;
    app.scroll_y = 0;
    app.target_x = 0;
    app.target_y = 0;
    // primero se coloca con la página 0 como "actual" para las vistas que se ajustan
    gpa.free(app.tops);
    app.tops = &.{};
    relayout();
    if (savedPage(app.path)) |p| {
        if (p > 0 and p < app.pages.len) {
            goToPage(p, 0);
            relayout(); // el ajuste depende de la página actual
            goToPage(p, 0);
        }
    }
    clampScroll();
    app.scroll_x = app.target_x;
    // centrado horizontal si la página es más ancha que la vista
    if (app.doc_w > viewW()) {
        app.scroll_x = maxScrollX() / 2;
        app.target_x = app.scroll_x;
    }
    viewChanged();
}

fn clearDocExtras() void {
    app.hits.clearRetainingCapacity();
    app.cur_hit = null;
    app.search_done = false;
    app.search_unsupported = false;
    gpa.free(app.search_query);
    app.search_query = &.{};
    app.engine.cancelSearch();
    if (app.outline) |o| features.freeOutline(gpa, o);
    app.outline = null;
    app.outline_unsupported = false;
    var it = app.links.valueIterator();
    while (it.next()) |l| features.freeLinks(gpa, l.*);
    app.links.clearRetainingCapacity();
    app.hover_uri = null;
    if (app.list) |lb| _ = w.SendMessageW(lb, w.LB_RESETCONTENT, 0, 0);
}

fn openDialog() void {
    var buf: [4096]u16 = [_]u16{0} ** 4096;
    const filter = L("Documentos PDF (*.pdf)\x00*.pdf\x00Todos los ficheros\x00*.*\x00");
    var ofn = w.OPENFILENAMEW{ .lpstrFile = &buf, .nMaxFile = buf.len, .hwndOwner = app.hwnd, .lpstrFilter = filter.ptr, .nFilterIndex = 1, .Flags = w.OFN_FILEMUSTEXIST | w.OFN_PATHMUSTEXIST | w.OFN_EXPLORER };
    if (w.GetOpenFileNameW(&ofn) == 0) return;
    const n = std.mem.indexOfScalar(u16, &buf, 0) orelse buf.len;
    openWide(buf[0..n]);
}

fn openWide(p: []const u16) void {
    var b8: [8192]u8 = undefined;
    const n = std.unicode.wtf16LeToWtf8(&b8, p);
    openPath(b8[0..n]);
}

fn onDrop(hdrop: w.HANDLE) void {
    const q = app.shell.DragQueryFileW orelse return;
    var buf: [4096]u16 = undefined;
    const n = q(hdrop, 0, &buf, buf.len);
    if (app.shell.DragFinish) |f| f(hdrop);
    if (n > 0 and n < buf.len) openWide(buf[0..n]);
}

// ---------------------------------------------------------------------------------------------
// Búsqueda, ir a página, índice, enlaces

fn editRect() w.RECT {
    const ew = sc(260);
    const eh = sc(24);
    const right = app.client_w - sc(16);
    const top = sc(10);
    return .{ .left = right - ew, .top = top, .right = right, .bottom = top + eh };
}

fn openBox(mode: BoxMode) void {
    const e = app.edit orelse return;
    app.box = mode;
    const r = editRect();
    _ = w.MoveWindow(e, r.left, r.top, r.right - r.left, r.bottom - r.top, 1);
    if (mode == .goto) {
        var b16: [32]u16 = undefined;
        var b8: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&b8, "{d}", .{currentPage() + 1}) catch "";
        _ = w.SetWindowTextW(e, toW(&b16, s));
    } else if (app.search_query.len > 0) {
        var b16: [512]u16 = undefined;
        _ = w.SetWindowTextW(e, toW(&b16, app.search_query));
    }
    _ = w.ShowWindow(e, w.SW_SHOW);
    _ = w.SetFocus(e);
    _ = w.SendMessageW(e, w.EM_SETSEL, 0, -1);
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn closeBox() void {
    if (app.edit) |e| _ = w.ShowWindow(e, w.SW_HIDE);
    app.box = .none;
    _ = w.SetFocus(app.hwnd);
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn boxText(buf: []u8) []const u8 {
    const e = app.edit orelse return "";
    var b16: [512]u16 = undefined;
    const n: usize = @intCast(@max(0, w.GetWindowTextW(e, &b16, b16.len)));
    const k = std.unicode.wtf16LeToWtf8(buf, b16[0..@min(n, buf.len / 3)]);
    return std.mem.trim(u8, buf[0..k], " \t");
}

fn onBoxEnter(shift: bool) void {
    var b8: [1600]u8 = undefined;
    const text = boxText(&b8);
    switch (app.box) {
        .goto => {
            const n = std.fmt.parseInt(usize, text, 10) catch 0;
            if (n >= 1 and hasDoc()) {
                goToPage(@min(n, app.pages.len) - 1, 0);
                closeBox();
            } else {
                setMessage("Número de página no válido (1–{d})", .{app.pages.len});
                _ = w.InvalidateRect(app.hwnd, null, 0);
            }
        },
        .search => {
            if (!hasDoc() or text.len == 0) return;
            if (std.mem.eql(u8, text, app.search_query) and app.hits.items.len > 0) {
                nextHit(if (shift) -1 else 1);
                return;
            }
            startSearch(text);
        },
        .none => {},
    }
}

fn startSearch(q: []const u8) void {
    gpa.free(app.search_query);
    app.search_query = gpa.dupe(u8, q) catch &.{};
    app.hits.clearRetainingCapacity();
    app.cur_hit = null;
    app.search_done = false;
    app.search_unsupported = false;
    app.search_pages = 0;
    app.search_id +%= 1;
    app.jump_on_first_hit = true;
    setMessage("Buscando «{s}»…", .{q});
    app.engine.startSearch(app.search_id, q, @intCast(currentPage()), @intCast(app.pages.len), false);
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn showHit(k: usize) void {
    app.cur_hit = k;
    const h = app.hits.items[k];
    const vr = app.pages[h.page].rectToView(h.rect);
    const y = @as(f64, @floatFromInt(app.tops[h.page])) + vr.y0 * app.scale - @as(f64, @floatFromInt(viewH())) / 3;
    const x = @as(f64, @floatFromInt(pageLeft(h.page))) + (vr.x0 + vr.x1) / 2 * app.scale - @as(f64, @floatFromInt(viewW())) / 2;
    scrollTo(if (app.doc_w > viewW()) x else app.target_x, y);
    setMessage("Coincidencia {d} de {d}{s}", .{ k + 1, app.hits.items.len, if (app.search_done) "" else "+" });
}

fn nextHit(dir: i32) void {
    const n = app.hits.items.len;
    if (n == 0) return;
    const k: usize = if (app.cur_hit) |c|
        (if (dir > 0) (c + 1) % n else (c + n - 1) % n)
    else
        0;
    showHit(k);
}

fn onHits(b: *eng.HitBatch) void {
    defer {
        gpa.free(b.hits);
        gpa.destroy(b);
    }
    if (b.gen != app.gen or b.search_id != app.search_id) return;
    app.search_pages = b.pages_done;
    if (b.unsupported) {
        app.search_unsupported = true;
        app.search_done = true;
        setMessage("La búsqueda de texto aún no está disponible en este motor", .{});
        _ = w.InvalidateRect(app.hwnd, null, 0);
        return;
    }
    app.hits.appendSlice(gpa, b.hits) catch {};
    if (b.done) app.search_done = true;
    if (app.jump_on_first_hit and app.hits.items.len > 0) {
        app.jump_on_first_hit = false;
        showHit(0);
    } else if (app.hits.items.len == 0) {
        if (app.search_done) setMessage("Sin coincidencias para «{s}»", .{app.search_query}) else setMessage("Buscando… {d}/{d} páginas", .{ b.pages_done, app.pages.len });
    } else if (app.cur_hit) |c| {
        setMessage("Coincidencia {d} de {d}{s}", .{ c + 1, app.hits.items.len, if (app.search_done) "" else "+" });
    }
    _ = w.InvalidateRect(app.hwnd, null, 0);
}

fn onOutline(m: *eng.OutlineMsg) void {
    defer gpa.destroy(m);
    if (m.gen != app.gen) {
        if (m.items) |it| features.freeOutline(gpa, it);
        return;
    }
    if (app.outline) |o| features.freeOutline(gpa, o);
    app.outline = m.items;
    app.outline_unsupported = m.items == null;
    fillOutlineList();
}

fn fillOutlineList() void {
    const lb = app.list orelse return;
    _ = w.SendMessageW(lb, w.LB_RESETCONTENT, 0, 0);
    if (app.outline) |items| {
        if (items.len == 0) {
            _ = w.SendMessageW(lb, w.LB_ADDSTRING, 0, @bitCast(@intFromPtr(L("(el documento no tiene índice)").ptr)));
        }
        for (items) |it| {
            var b8: [600]u8 = undefined;
            var pad: usize = @min(@as(usize, it.depth) * 3, 60);
            @memset(b8[0..pad], ' ');
            const n = @min(it.title.len, b8.len - pad - 1);
            @memcpy(b8[pad .. pad + n], it.title[0..n]);
            pad += n;
            var b16: [600]u16 = undefined;
            const ws = toW(&b16, b8[0..pad]);
            _ = w.SendMessageW(lb, w.LB_ADDSTRING, 0, @bitCast(@intFromPtr(ws.ptr)));
        }
    } else if (hasDoc()) {
        _ = w.SendMessageW(lb, w.LB_ADDSTRING, 0, @bitCast(@intFromPtr(L("(índice aún no disponible)").ptr)));
    }
}

fn onOutlineSelect() void {
    const lb = app.list orelse return;
    const items = app.outline orelse return;
    const sel = w.SendMessageW(lb, w.LB_GETCURSEL, 0, 0);
    if (sel < 0 or sel >= items.len) return;
    const it = items[@intCast(sel)];
    const p = it.page orelse return;
    if (p >= app.pages.len) return;
    var frac: f64 = 0;
    if (it.y) |y| {
        const v = app.pages[p].toView(0, y);
        frac = std.math.clamp(v[1] / app.pages[p].h, 0, 1);
    }
    goToPage(p, frac);
}

fn togglePanel() void {
    app.panel = !app.panel;
    layoutChildren();
    const a = captureAnchor(0, 0);
    relayout();
    if (a) |x| restoreAnchor(x);
    viewChanged();
    updateMenuChecks();
}

fn layoutChildren() void {
    app.panel_w = sc(280);
    if (app.list) |lb| {
        if (app.panel) {
            _ = w.MoveWindow(lb, 0, 0, app.panel_w, app.client_h - statusH(), 1);
            _ = w.ShowWindow(lb, w.SW_SHOW);
        } else _ = w.ShowWindow(lb, w.SW_HIDE);
    }
    if (app.box != .none) {
        if (app.edit) |e| {
            const r = editRect();
            _ = w.MoveWindow(e, r.left, r.top, r.right - r.left, r.bottom - r.top, 1);
        }
    }
}

fn onLinks(m: *eng.LinksMsg) void {
    defer gpa.destroy(m);
    if (m.gen != app.gen) {
        features.freeLinks(gpa, m.links);
        return;
    }
    const gop = app.links.getOrPut(gpa, m.page) catch {
        features.freeLinks(gpa, m.links);
        return;
    };
    if (gop.found_existing) features.freeLinks(gpa, gop.value_ptr.*);
    gop.value_ptr.* = m.links;
}

fn linkAt(x: i32, y: i32) ?features.Link {
    if (!hasDoc() or app.links.count() == 0) return null;
    const vr = visiblePages() orelse return null;
    var i = vr.first;
    while (i <= vr.last) : (i += 1) {
        const links = app.links.get(@intCast(i)) orelse continue;
        const r = pageRectView(i);
        const px = @as(f64, @floatFromInt(x - r.x0)) / app.scale;
        const py = @as(f64, @floatFromInt(y - r.y0)) / app.scale;
        for (links) |l| {
            const lr = app.pages[i].rectToView(l.rect);
            if (px >= lr.x0 and px <= lr.x1 and py >= lr.y0 and py <= lr.y1) return l;
        }
    }
    return null;
}

fn followLink(l: features.Link) void {
    if (l.page) |p| {
        if (p < app.pages.len) {
            var frac: f64 = 0;
            if (l.dest_y) |y| frac = std.math.clamp(app.pages[p].toView(0, y)[1] / app.pages[p].h, 0, 1);
            goToPage(p, frac);
        }
    } else if (l.uri) |u| {
        // solo esquemas web y correo; nada de ejecutar ficheros desde un documento
        const ok = std.ascii.startsWithIgnoreCase(u, "http://") or std.ascii.startsWithIgnoreCase(u, "https://") or std.ascii.startsWithIgnoreCase(u, "mailto:");
        if (!ok) return;
        const exec = app.shell.ShellExecuteW orelse return;
        var b16: [2048]u16 = undefined;
        _ = exec(app.hwnd, L("open"), toW(&b16, u), null, null, 1);
    }
}

// ---------------------------------------------------------------------------------------------
// Menú

fn buildMenu() void {
    const bar = w.CreateMenu() orelse return;
    const file = w.CreatePopupMenu().?;
    _ = w.AppendMenuW(file, w.MF_STRING, ID_OPEN, L("&Abrir…\tCtrl+O"));
    _ = w.AppendMenuW(file, w.MF_SEPARATOR, 0, null);
    _ = w.AppendMenuW(file, w.MF_STRING, ID_EXIT, L("&Salir\tCtrl+Q"));
    const view = w.CreatePopupMenu().?;
    _ = w.AppendMenuW(view, w.MF_STRING, ID_ZOOM_IN, L("A&mpliar\tCtrl++"));
    _ = w.AppendMenuW(view, w.MF_STRING, ID_ZOOM_OUT, L("&Reducir\tCtrl+-"));
    _ = w.AppendMenuW(view, w.MF_STRING, ID_ZOOM_100, L("Tamaño &real\tCtrl+0"));
    _ = w.AppendMenuW(view, w.MF_SEPARATOR, 0, null);
    _ = w.AppendMenuW(view, w.MF_STRING, ID_FIT_W, L("Ajustar al &ancho\tW"));
    _ = w.AppendMenuW(view, w.MF_STRING, ID_FIT_P, L("Ajustar a la &página\tP"));
    _ = w.AppendMenuW(view, w.MF_SEPARATOR, 0, null);
    _ = w.AppendMenuW(view, w.MF_STRING, ID_PANEL, L("Í&ndice\tF9"));
    const go = w.CreatePopupMenu().?;
    _ = w.AppendMenuW(go, w.MF_STRING, ID_GOTO, L("&Ir a la página…\tCtrl+G"));
    _ = w.AppendMenuW(go, w.MF_STRING, ID_FIRST, L("&Primera\tInicio"));
    _ = w.AppendMenuW(go, w.MF_STRING, ID_LAST, L("Ú&ltima\tFin"));
    _ = w.AppendMenuW(go, w.MF_SEPARATOR, 0, null);
    _ = w.AppendMenuW(go, w.MF_STRING, ID_FIND, L("&Buscar…\tCtrl+F"));
    _ = w.AppendMenuW(go, w.MF_STRING, ID_FIND_NEXT, L("Buscar &siguiente\tF3"));
    const help = w.CreatePopupMenu().?;
    _ = w.AppendMenuW(help, w.MF_STRING, ID_ABOUT, L("&Atajos de teclado"));
    _ = w.AppendMenuW(bar, w.MF_POPUP, @intFromPtr(file), L("&Archivo"));
    _ = w.AppendMenuW(bar, w.MF_POPUP, @intFromPtr(view), L("&Ver"));
    _ = w.AppendMenuW(bar, w.MF_POPUP, @intFromPtr(go), L("&Ir"));
    _ = w.AppendMenuW(bar, w.MF_POPUP, @intFromPtr(help), L("Ay&uda"));
    _ = w.SetMenu(app.hwnd, bar);
    app.menu = bar;
    app.view_menu = view;
}

fn updateMenuChecks() void {
    const m = app.view_menu orelse return;
    _ = w.CheckMenuItem(m, ID_FIT_W, if (app.zoom_mode == .fit_width) w.MF_CHECKED else w.MF_UNCHECKED);
    _ = w.CheckMenuItem(m, ID_FIT_P, if (app.zoom_mode == .fit_page) w.MF_CHECKED else w.MF_UNCHECKED);
    _ = w.CheckMenuItem(m, ID_PANEL, if (app.panel) w.MF_CHECKED else w.MF_UNCHECKED);
}

fn command(id: usize) void {
    switch (id) {
        ID_OPEN => openDialog(),
        ID_EXIT => _ = w.PostMessageW(app.hwnd, w.WM_CLOSE, 0, 0),
        ID_ZOOM_IN => zoomStep(1),
        ID_ZOOM_OUT => zoomStep(-1),
        ID_ZOOM_100 => zoomAtCenter(.custom, 100),
        ID_FIT_W => zoomAtCenter(.fit_width, app.zoom_pct),
        ID_FIT_P => {
            zoomAtCenter(.fit_page, app.zoom_pct);
            goToPage(currentPage(), 0);
        },
        ID_PANEL => togglePanel(),
        ID_GOTO => if (hasDoc()) openBox(.goto),
        ID_FIRST => scrollTo(app.target_x, 0),
        ID_LAST => scrollTo(app.target_x, maxScrollY()),
        ID_FIND => if (hasDoc()) openBox(.search),
        ID_FIND_NEXT => nextHit(1),
        ID_ABOUT => _ = w.MessageBoxW(app.hwnd, L(
            \\Abrir: Ctrl+O (o arrastrar un PDF a la ventana)
            \\Desplazar: rueda, flechas, AvPág/RePág, Espacio, Inicio/Fin, arrastrar con el ratón
            \\Zoom: Ctrl+rueda, Ctrl++ / Ctrl+- / Ctrl+0, W (ancho), P (página)
            \\Ir a página: Ctrl+G     Buscar: Ctrl+F, F3 / Mayús+F3
            \\Índice: F9
        ), L("zpdf — atajos"), w.MB_OK | w.MB_ICONINFORMATION),
        else => {},
    }
}

// ---------------------------------------------------------------------------------------------
// Teclado y ratón

fn onKey(vk: usize) bool {
    const ctrl = w.keyDown(w.VK_CONTROL);
    const shift = w.keyDown(w.VK_SHIFT);
    const line = @as(f64, @floatFromInt(sc(60)));
    const page = @as(f64, @floatFromInt(viewH() - sc(40)));
    switch (vk) {
        w.VK_DOWN => scrollBy(0, line, true),
        w.VK_UP => scrollBy(0, -line, true),
        w.VK_NEXT => scrollBy(0, page, true),
        w.VK_PRIOR => scrollBy(0, -page, true),
        w.VK_SPACE => scrollBy(0, if (shift) -page else page, true),
        w.VK_HOME => scrollTo(app.target_x, 0),
        w.VK_END => scrollTo(app.target_x, maxScrollY()),
        w.VK_LEFT, w.VK_RIGHT => {
            const d: f64 = if (vk == w.VK_LEFT) -1 else 1;
            if (app.doc_w > viewW() and !ctrl) {
                scrollBy(d * line, 0, true);
            } else if (hasDoc()) {
                const cp = @as(i64, @intCast(currentPage())) + @as(i64, @intFromFloat(d));
                goToPage(@intCast(std.math.clamp(cp, 0, @as(i64, @intCast(app.pages.len)) - 1)), 0);
            }
        },
        w.VK_ADD, w.VK_OEM_PLUS => zoomStep(1),
        w.VK_SUBTRACT, w.VK_OEM_MINUS => zoomStep(-1),
        '0', w.VK_NUMPAD0 => if (ctrl) zoomAtCenter(.custom, 100) else return false,
        'W' => if (!ctrl) command(ID_FIT_W) else return false,
        'P' => if (!ctrl) command(ID_FIT_P) else return false,
        'O' => if (ctrl) openDialog() else return false,
        'G' => if (ctrl) command(ID_GOTO) else return false,
        'F' => if (ctrl) command(ID_FIND) else return false,
        'Q' => if (ctrl) command(ID_EXIT) else return false,
        w.VK_F3 => nextHit(if (shift) -1 else 1),
        w.VK_F9 => togglePanel(),
        w.VK_ESCAPE => {
            if (app.hits.items.len > 0) {
                app.hits.clearRetainingCapacity();
                app.cur_hit = null;
                app.message_len = 0;
                _ = w.InvalidateRect(app.hwnd, null, 0);
            }
        },
        else => return false,
    }
    return true;
}

fn onWheel(delta: i32, horizontal: bool, sx: i32, sy: i32) void {
    const d = @as(f64, @floatFromInt(delta)) / 120.0;
    if (!horizontal and (ctrl_override or w.keyDown(w.VK_CONTROL))) {
        var pt = w.POINT{ .x = sx, .y = sy };
        _ = w.ScreenToClient(app.hwnd, &pt);
        const ax = @as(f64, @floatFromInt(pt.x - viewX0()));
        const ay = @as(f64, @floatFromInt(pt.y));
        // se cancela el desplazamiento pendiente para que el ancla no se mueva
        app.target_x = app.scroll_x;
        app.target_y = app.scroll_y;
        setZoom(.custom, app.zoom_pct * std.math.pow(f64, 1.15, d), ax, ay);
        return;
    }
    const step = @as(f64, @floatFromInt(sc(110)));
    if (horizontal or w.keyDown(w.VK_SHIFT)) {
        scrollBy(if (horizontal) d * step else -d * step, 0, true);
    } else {
        scrollBy(0, -d * step, true);
    }
}

fn onScrollBar(bar: i32, code: u16) void {
    const line = @as(f64, @floatFromInt(sc(60)));
    const vert = bar == w.SB_VERT;
    const pagesz = @as(f64, @floatFromInt(if (vert) viewH() else viewW()));
    var d: f64 = 0;
    switch (code) {
        w.SB_LINEUP => d = -line,
        w.SB_LINEDOWN => d = line,
        w.SB_PAGEUP => d = -pagesz,
        w.SB_PAGEDOWN => d = pagesz,
        w.SB_TOP => {
            if (vert) scrollTo(app.target_x, 0) else scrollTo(0, app.target_y);
            return;
        },
        w.SB_BOTTOM => {
            if (vert) scrollTo(app.target_x, maxScrollY()) else scrollTo(maxScrollX(), app.target_y);
            return;
        },
        w.SB_THUMBTRACK, w.SB_THUMBPOSITION => {
            var si = w.SCROLLINFO{ .fMask = w.SIF_TRACKPOS };
            _ = w.GetScrollInfo(app.hwnd, bar, &si);
            const pos = @as(f64, @floatFromInt(si.nTrackPos));
            if (vert) scrollTo(app.target_x, pos) else scrollTo(pos, app.target_y);
            return;
        },
        else => return,
    }
    if (vert) scrollBy(0, d, true) else scrollBy(d, 0, true);
}

// ---------------------------------------------------------------------------------------------
// Recorrido automático de prueba (ZPDF_VIEW_AUTO=carpeta)

fn autoShot(name: []const u8) void {
    const dir = app.auto_dir orelse return;
    var b: [1024]u8 = undefined;
    const p = std.fmt.bufPrint(&b, "{s}\\{s}.png", .{ dir, name }) catch return;
    screenshot(p);
}

fn autoResetPaintStats() void {
    app.auto_paints = 0;
    app.auto_blank = 0;
    app.auto_paint_ms_sum = 0;
    app.auto_paint_ms_max = 0;
}

fn autoPaintStats(what: []const u8) void {
    const avg = if (app.auto_paints > 0) app.auto_paint_ms_sum / @as(f64, @floatFromInt(app.auto_paints)) else 0;
    logf("{s}: {d} cuadros ({d} con alguna página aún en blanco), pintar media {d:.2} ms, máx {d:.2} ms", .{ what, app.auto_paints, app.auto_blank, avg, app.auto_paint_ms_max });
}

fn autoIdle() bool {
    return hasDoc() and !app.animating and !app.opening and app.engine.idle();
}

/// Un paso cada vez que el visor está en reposo; algunos pasos se reparten en varios tics.
fn autoTick() void {
    if (app.auto_dir == null) return;
    const cx = @divTrunc(app.client_w, 2);
    const cy = @divTrunc(viewH(), 2);
    var center = w.POINT{ .x = cx, .y = cy };
    _ = w.ClientToScreen(app.hwnd, &center);
    switch (app.auto_step) {
        0 => {
            if (!autoIdle()) return;
            autoShot("00_abierto");
            autoResetPaintStats();
            app.auto_step = 1;
        },
        1 => { // 40 golpes de rueda, uno cada tic (≈ 30 ms), como un usuario que baja rápido
            if (app.auto_sub < 40) {
                onWheel(-120, false, center.x, center.y);
                app.auto_sub += 1;
                return;
            }
            if (!autoIdle()) return;
            autoPaintStats("rueda x40");
            autoShot("01_rueda");
            app.auto_sub = 0;
            app.auto_step = 2;
        },
        2 => {
            _ = onKey(w.VK_NEXT);
            _ = onKey(w.VK_NEXT);
            app.auto_step = 3;
        },
        3 => {
            if (!autoIdle()) return;
            autoShot("02_avpag");
            autoResetPaintStats();
            app.auto_step = 4;
        },
        4 => { // zoom con la rueda: captura inmediata (vista previa escalada) y luego nítida
            if (app.auto_sub < 4) {
                ctrl_override = true;
                onWheel(120, false, center.x - sc(150), center.y - sc(100));
                ctrl_override = false;
                app.auto_sub += 1;
                return;
            }
            autoShot("03_zoom_previa");
            app.auto_sub = 0;
            app.auto_step = 5;
            app.auto_t = std.time.nanoTimestamp();
        },
        5 => {
            if (!autoIdle()) return;
            logf("zoom: nítido {d:.1} ms tras el último golpe de rueda", .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - app.auto_t)) / 1e6});
            autoPaintStats("zoom con rueda");
            autoShot("04_zoom_nitido");
            command(ID_FIT_P);
            app.auto_step = 6;
        },
        6 => {
            if (!autoIdle()) return;
            autoShot("05_ajustar_pagina");
            goToPage(app.pages.len / 2, 0);
            command(ID_FIT_W);
            app.auto_t = std.time.nanoTimestamp();
            app.auto_step = 7;
        },
        7 => {
            if (!autoIdle()) return;
            logf("saltar a la mitad: nítido en {d:.1} ms", .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - app.auto_t)) / 1e6});
            autoShot("06_mitad_ancho");
            zoomAtCenter(.custom, 400);
            app.auto_t = std.time.nanoTimestamp();
            app.auto_step = 8;
        },
        8 => {
            if (!autoIdle()) return;
            logf("400 %: nítido en {d:.1} ms", .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - app.auto_t)) / 1e6});
            autoShot("07_zoom400");
            zoomAtCenter(.custom, 1600);
            app.auto_t = std.time.nanoTimestamp();
            app.auto_step = 20;
        },
        20 => {
            if (!autoIdle()) return;
            logf("1600 %: nítido en {d:.1} ms", .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - app.auto_t)) / 1e6});
            autoShot("07b_zoom1600");
            scrollBy(@floatFromInt(sc(300)), @floatFromInt(sc(500)), false);
            app.auto_t = std.time.nanoTimestamp();
            app.auto_step = 21;
        },
        21 => {
            if (!autoIdle()) return;
            logf("1600 % desplazado: nítido en {d:.1} ms", .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - app.auto_t)) / 1e6});
            autoShot("07c_zoom1600_mov");
            zoomAtCenter(.fit_width, 100);
            _ = onKey(w.VK_END);
            app.auto_step = 9;
        },
        9 => {
            if (!autoIdle()) return;
            autoShot("08_final");
            openBox(.search);
            if (app.edit) |e| _ = w.SetWindowTextW(e, L("the"));
            onBoxEnter(false);
            app.auto_step = 10;
        },
        10 => {
            if (!autoIdle() or !app.search_done) return;
            autoShot("09_buscar");
            closeBox();
            togglePanel();
            openBox(.goto);
            app.auto_step = 11;
        },
        11 => {
            if (!autoIdle()) return;
            autoShot("10_indice_ir_a");
            closeBox();
            togglePanel();
            const avg = if (app.paints > 0) app.paint_ms_sum / @as(f64, @floatFromInt(app.paints)) else 0;
            const ravg = if (app.rendered > 0) app.render_ms_sum / @as(f64, @floatFromInt(app.rendered)) else 0;
            logf("total: {d} cuadros (media {d:.2} ms, máx {d:.2} ms); {d} mosaicos (media {d:.1} ms, máx {d:.1} ms); caché {d} MB en {d} mosaicos", .{ app.paints, avg, app.paint_ms_max, app.rendered, ravg, app.render_ms_max, app.tile_bytes >> 20, app.tiles.items.len });
            app.auto_step = 12;
            _ = w.PostMessageW(app.hwnd, w.WM_CLOSE, 0, 0);
        },
        else => {},
    }
}

var ctrl_override = false;

// ---------------------------------------------------------------------------------------------
// Ventana

fn editProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    switch (msg) {
        w.WM_KEYDOWN => {
            if (wp == w.VK_RETURN) {
                onBoxEnter(w.keyDown(w.VK_SHIFT));
                return 0;
            }
            if (wp == w.VK_ESCAPE) {
                closeBox();
                return 0;
            }
            if (wp == w.VK_F3) {
                nextHit(if (w.keyDown(w.VK_SHIFT)) -1 else 1);
                return 0;
            }
        },
        w.WM_CHAR => if (wp == '\r' or wp == 27) return 0,
        else => {},
    }
    return w.CallWindowProcW(app.edit_proc.?, h, msg, wp, lp);
}

fn createFonts() void {
    if (app.font) |f| _ = w.DeleteObject(f);
    if (app.font_big) |f| _ = w.DeleteObject(f);
    app.font = w.CreateFontW(-sc(13), 0, 0, 0, w.FW_NORMAL, 0, 0, 0, w.DEFAULT_CHARSET, 0, 0, w.CLEARTYPE_QUALITY, 0, L("Segoe UI"));
    app.font_big = w.CreateFontW(-sc(18), 0, 0, 0, w.FW_NORMAL, 0, 0, 0, w.DEFAULT_CHARSET, 0, 0, w.CLEARTYPE_QUALITY, 0, L("Segoe UI"));
    if (app.edit) |e| _ = w.SendMessageW(e, w.WM_SETFONT, @intFromPtr(app.font), 1);
    if (app.list) |lb| _ = w.SendMessageW(lb, w.WM_SETFONT, @intFromPtr(app.font), 1);
}

fn onCreate(h: w.HWND) void {
    app.hwnd = h;
    app.dpi = w.dpiOf(h);
    buildMenu();
    app.edit = w.CreateWindowExW(w.WS_EX_CLIENTEDGE, L("EDIT"), L(""), w.WS_CHILD | w.ES_AUTOHSCROLL, 0, 0, 10, 10, h, @ptrFromInt(ID_EDIT), app.inst, null);
    if (app.edit) |e| app.edit_proc = @ptrFromInt(@as(usize, @bitCast(w.SetWindowLongPtrW(e, w.GWLP_WNDPROC, @bitCast(@intFromPtr(&editProc))))));
    app.list = w.CreateWindowExW(0, L("LISTBOX"), L(""), w.WS_CHILD | w.WS_VSCROLL | w.LBS_NOTIFY | w.LBS_NOINTEGRALHEIGHT, 0, 0, 10, 10, h, @ptrFromInt(ID_LIST), app.inst, null);
    createFonts();
    if (app.shell.DragAcceptFiles) |f| f(h, 1);
    updateMenuChecks();
}

fn onSize() void {
    var rc: w.RECT = .{};
    _ = w.GetClientRect(app.hwnd, &rc);
    // minimizada: no se toca la disposición (el ajuste al ancho daría un zoom absurdo)
    if (rc.right - rc.left <= 0 or rc.bottom - rc.top <= statusH()) return;
    app.client_w = rc.right - rc.left;
    app.client_h = rc.bottom - rc.top;
    layoutChildren();
    if (hasDoc()) {
        const a = captureAnchor(0, 0);
        relayout();
        if (a) |x| restoreAnchor(x);
    }
    viewChanged();
}

fn wndProc(h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    switch (msg) {
        w.WM_CREATE => {
            onCreate(h);
            return 0;
        },
        w.WM_SIZE => {
            if (app.hwnd == h) onSize();
            return 0;
        },
        w.WM_ERASEBKGND => return 1,
        w.WM_PAINT => {
            var ps: w.PAINTSTRUCT = .{};
            const hdc = w.BeginPaint(h, &ps) orelse return 0;
            paint(hdc);
            _ = w.EndPaint(h, &ps);
            if (app.shot_path) |p| {
                if (autoIdle() and app.first_page_logged) {
                    screenshot(p);
                    gpa.free(p);
                    app.shot_path = null;
                }
            }
            return 0;
        },
        w.WM_TIMER => {
            if (wp == TIMER_ANIM) animTick() else if (wp == TIMER_AUTO) autoTick();
            return 0;
        },
        w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
            const delta: i16 = @bitCast(w.hiword(wp));
            onWheel(delta, msg == w.WM_MOUSEHWHEEL, w.xParam(lp), w.yParam(lp));
            return 0;
        },
        w.WM_VSCROLL, w.WM_HSCROLL => {
            onScrollBar(if (msg == w.WM_VSCROLL) w.SB_VERT else w.SB_HORZ, w.loword(wp));
            return 0;
        },
        w.WM_KEYDOWN => {
            if (onKey(wp)) return 0;
        },
        w.WM_COMMAND => {
            const id = w.loword(wp);
            const code = w.hiword(wp);
            if (id == ID_LIST and code == w.LBN_SELCHANGE) {
                onOutlineSelect();
                return 0;
            }
            if (lp == 0) command(id);
            return 0;
        },
        w.WM_LBUTTONDOWN => {
            _ = w.SetFocus(h);
            app.dragging = true;
            app.drag_moved = false;
            app.drag_x = w.xParam(lp);
            app.drag_y = w.yParam(lp);
            app.drag_sx = app.scroll_x;
            app.drag_sy = app.scroll_y;
            app.animating = false;
            app.target_x = app.scroll_x;
            app.target_y = app.scroll_y;
            _ = w.SetCapture(h);
            return 0;
        },
        w.WM_MOUSEMOVE => {
            const x = w.xParam(lp);
            const y = w.yParam(lp);
            if (app.dragging) {
                const dx = x - app.drag_x;
                const dy = y - app.drag_y;
                if (@abs(dx) + @abs(dy) > sc(3)) app.drag_moved = true;
                if (app.drag_moved) {
                    _ = w.SetCursor(app.cur_drag);
                    scrollTo(app.drag_sx - @as(f64, @floatFromInt(dx)), app.drag_sy - @as(f64, @floatFromInt(dy)));
                }
            } else {
                const l = linkAt(x, y);
                const uri: ?[]const u8 = if (l) |k| k.uri else null;
                if ((uri == null) != (app.hover_uri == null)) _ = w.InvalidateRect(h, null, 0);
                app.hover_uri = uri;
                _ = w.SetCursor(if (l != null) app.cur_hand else app.cur_arrow);
            }
            return 0;
        },
        w.WM_LBUTTONUP => {
            if (app.dragging) {
                app.dragging = false;
                _ = w.ReleaseCapture();
                if (!app.drag_moved) {
                    if (linkAt(w.xParam(lp), w.yParam(lp))) |l| followLink(l);
                }
            }
            return 0;
        },
        w.WM_CAPTURECHANGED => {
            app.dragging = false;
            return 0;
        },
        w.WM_SETCURSOR => {
            if (w.loword(lp) == w.HTCLIENT) {
                _ = w.SetCursor(if (app.dragging and app.drag_moved) app.cur_drag else app.cur_arrow);
                return 1;
            }
        },
        w.WM_DROPFILES => {
            onDrop(@ptrFromInt(wp));
            return 0;
        },
        w.WM_DPICHANGED => {
            app.dpi = w.loword(wp);
            createFonts();
            const r: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = w.SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
            onSize();
            return 0;
        },
        eng.WM_OPENED => {
            onOpened(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        eng.WM_TILE => {
            addTile(@ptrFromInt(@as(usize, @bitCast(lp))));
            _ = w.InvalidateRect(h, null, 0);
            return 0;
        },
        eng.WM_HITS => {
            onHits(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        eng.WM_OUTLINE => {
            onOutline(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        eng.WM_LINKS => {
            onLinks(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        w.WM_CLOSE => {
            saveSettings();
            _ = w.DestroyWindow(h);
            return 0;
        },
        w.WM_DESTROY => {
            w.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return w.DefWindowProcW(h, msg, wp, lp);
}

pub fn main() !void {
    app.t0 = std.time.nanoTimestamp();
    w.enableDpiAwareness();
    app.inst = w.GetModuleHandleW(null);
    app.shell = w.Shell.load();
    app.cur_arrow = w.LoadCursorW(null, w.IDC_ARROW);
    app.cur_hand = w.LoadCursorW(null, w.IDC_HAND);
    app.cur_drag = w.LoadCursorW(null, w.IDC_SIZEALL);

    if (std.process.getEnvVarOwned(gpa, "ZPDF_VIEW_LOG")) |p| {
        defer gpa.free(p);
        app.log_file = std.fs.cwd().createFile(p, .{ .truncate = false }) catch null;
        if (app.log_file) |f| f.seekFromEnd(0) catch {};
    } else |_| {}
    app.shot_path = std.process.getEnvVarOwned(gpa, "ZPDF_VIEW_SHOT") catch null;
    app.auto_dir = std.process.getEnvVarOwned(gpa, "ZPDF_VIEW_AUTO") catch null;
    if (std.process.getEnvVarOwned(gpa, "ZPDF_VIEW_CACHE_MB")) |s| {
        defer gpa.free(s);
        if (std.fmt.parseInt(usize, s, 10)) |mb| app.budget = @max(mb, 32) << 20 else |_| {}
    } else |_| {}
    loadSettings();
    logf("shell32: arrastrar {}, abrir enlaces {}", .{ app.shell.DragQueryFileW != null, app.shell.ShellExecuteW != null });

    const cls = L("zpdf-view");
    const wc = w.WNDCLASSEXW{
        .style = w.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = app.inst,
        .hCursor = app.cur_arrow,
        .hIcon = w.LoadIconW(null, w.IDI_APPLICATION),
        .lpszClassName = cls,
    };
    if (w.RegisterClassExW(&wc) == 0) return error.RegisterClass;
    const h = w.CreateWindowExW(w.WS_EX_ACCEPTFILES, cls, L("zpdf"), w.WS_OVERLAPPEDWINDOW | w.WS_VSCROLL | w.WS_HSCROLL | w.WS_CLIPCHILDREN, w.CW_USEDEFAULT, w.CW_USEDEFAULT, 900, 1000, null, null, app.inst, null) orelse return error.CreateWindow;

    // tamaño inicial según el DPI y el área de trabajo
    {
        var wa: w.RECT = .{};
        _ = w.SystemParametersInfoW(w.SPI_GETWORKAREA, 0, &wa, 0);
        const ww = @min(sc(1000), wa.right - wa.left);
        const wh = @min(sc(1150), wa.bottom - wa.top);
        _ = w.SetWindowPos(h, null, wa.left + @divTrunc(wa.right - wa.left - ww, 2), wa.top + @divTrunc(wa.bottom - wa.top - wh, 2), ww, wh, w.SWP_NOZORDER);
    }

    app.engine = .{ .gpa = gpa, .hwnd = h };
    try app.engine.start();
    defer app.engine.stop();

    _ = w.ShowWindow(h, w.SW_SHOW);
    _ = w.UpdateWindow(h);

    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len > 1) openPath(args[1]);
    if (app.auto_dir != null) _ = w.SetTimer(h, TIMER_AUTO, 30, null);

    var msg: w.MSG = .{};
    while (w.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = w.TranslateMessage(&msg);
        _ = w.DispatchMessageW(&msg);
    }
}
