//! Hilo de trabajo del visor: es el único dueño del `Doc` y del `Renderer` (Doc no es seguro
//! entre hilos). La interfaz le pasa peticiones (abrir, lista de mosaicos que quiere, buscar) y
//! él contesta con PostMessage a la ventana; los resultados viajan como punteros en lParam y
//! pasan a ser de la interfaz.
const std = @import("std");
const zpdf = @import("zpdf");
const w = @import("win32.zig");
const features = @import("features.zig");

const Renderer = zpdf.render.Renderer;
const Pixmap = zpdf.render.Pixmap;
const Ctx = zpdf.render.interp.Ctx;

pub const WM_OPENED = w.WM_APP + 1;
pub const WM_TILE = w.WM_APP + 2;
pub const WM_HITS = w.WM_APP + 3;
pub const WM_OUTLINE = w.WM_APP + 4;
pub const WM_LINKS = w.WM_APP + 5;

/// Geometría de una página, sacada una sola vez al abrir.
pub const PageGeom = struct {
    /// tamaño mostrado en puntos (ya girada, con /UserUnit)
    w: f64,
    h: f64,
    crop: [4]f64,
    rotate: i32,
    uu: f64,

    /// Punto del espacio de usuario PDF → puntos de la página tal como se ve (origen arriba a
    /// la izquierda, y hacia abajo). Misma convención que Renderer.pageMatrix.
    pub fn toView(g: PageGeom, x: f64, y: f64) [2]f64 {
        const x0 = @min(g.crop[0], g.crop[2]);
        const y0 = @min(g.crop[1], g.crop[3]);
        const pw = @abs(g.crop[2] - g.crop[0]);
        const ph = @abs(g.crop[3] - g.crop[1]);
        const u = x - x0;
        const v = y - y0;
        const r: [2]f64 = switch (@mod(g.rotate, 360)) {
            90 => .{ v, u },
            180 => .{ pw - u, v },
            270 => .{ ph - v, pw - u },
            else => .{ u, ph - v },
        };
        return .{ r[0] * g.uu, r[1] * g.uu };
    }

    /// Rectángulo en espacio de usuario → rectángulo en puntos de la vista.
    pub fn rectToView(g: PageGeom, r: features.Rect) features.Rect {
        const a = g.toView(r.x0, r.y0);
        const b = g.toView(r.x1, r.y1);
        return .{ .x0 = @min(a[0], b[0]), .y0 = @min(a[1], b[1]), .x1 = @max(a[0], b[0]), .y1 = @max(a[1], b[1]) };
    }
};

/// Petición de dibujo: el rectángulo [x0,x1)×[y0,y1) de la página dibujada a wpx×hpx.
pub const Job = struct {
    gen: u32,
    page: u32,
    wpx: u32,
    hpx: u32,
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn eql(a: Job, b: Job) bool {
        return std.meta.eql(a, b);
    }
    pub fn isFull(j: Job) bool {
        return j.x0 == 0 and j.y0 == 0 and j.x1 == @as(i32, @intCast(j.wpx)) and j.y1 == @as(i32, @intCast(j.hpx));
    }
    pub fn tw(j: Job) usize {
        return @intCast(j.x1 - j.x0);
    }
    pub fn th(j: Job) usize {
        return @intCast(j.y1 - j.y0);
    }
};

/// Mosaico ya dibujado, en BGRA opaco (filas de tw*4 bytes, de arriba abajo).
pub const Tile = struct {
    job: Job,
    bgra: []u8,
    last_use: u64 = 0,
    ms: f32 = 0,
    failed: bool = false,
};

pub const Opened = struct {
    gen: u32 = 0,
    err: ?anyerror = null,
    pages: []PageGeom = &.{},
    /// ruta en WTF-8
    path: []u8,
    ms: f64 = 0,
};

pub const HitBatch = struct {
    gen: u32,
    search_id: u32,
    hits: []features.Hit,
    done: bool,
    unsupported: bool = false,
    pages_done: u32,
};

pub const OutlineMsg = struct {
    gen: u32,
    items: ?[]features.OutlineItem,
};

pub const LinksMsg = struct {
    gen: u32,
    page: u32,
    links: []features.Link,
};

const SearchReq = struct {
    id: u32,
    query: []u8,
    start: u32,
    count: u32,
    done: u32 = 0,
    match_case: bool = false,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    hwnd: w.HWND,
    thread: ?std.Thread = null,

    // --- compartido (bajo mu) ---
    mu: std.Thread.Mutex = .{},
    cv: std.Thread.Condition = .{},
    quit: bool = false,
    open_req: ?[]u8 = null,
    want: std.ArrayList(Job) = .empty,
    current: ?Job = null,
    /// corta el dibujo en curso (el motor lo mira cada 1024 operadores)
    cancel_flag: std.atomic.Value(bool) = .init(false),
    search: ?SearchReq = null,
    outline_pending: bool = false,

    // --- solo del hilo de trabajo ---
    doc: ?*zpdf.Doc = null,
    rend: Renderer = undefined,
    gen: u32 = 0,
    links_done: std.AutoHashMapUnmanaged(u32, void) = .empty,
    links_supported: bool = true,
    rendered_since_reset: u32 = 0,

    pub fn start(e: *Engine) !void {
        e.thread = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, run, .{e});
    }

    pub fn stop(e: *Engine) void {
        e.mu.lock();
        e.quit = true;
        e.cancel_flag.store(true, .monotonic);
        e.cv.signal();
        e.mu.unlock();
        if (e.thread) |t| t.join();
        e.thread = null;
        e.want.deinit(e.gpa);
        if (e.open_req) |p| e.gpa.free(p);
        if (e.search) |s| e.gpa.free(s.query);
    }

    /// Pide abrir un fichero (ruta WTF-8; se copia).
    pub fn requestOpen(e: *Engine, path: []const u8) void {
        const p = e.gpa.dupe(u8, path) catch return;
        e.mu.lock();
        defer e.mu.unlock();
        if (e.open_req) |old| e.gpa.free(old);
        e.open_req = p;
        e.want.clearRetainingCapacity();
        e.cancel_flag.store(true, .monotonic);
        e.cv.signal();
    }

    /// Sustituye la lista de trabajo (las peticiones viejas que no repita quedan canceladas).
    /// No vuelve a pedir lo que ya se está dibujando.
    pub fn setWants(e: *Engine, jobs: []const Job) void {
        e.mu.lock();
        defer e.mu.unlock();
        e.want.clearRetainingCapacity();
        var still_wanted = false;
        for (jobs) |j| {
            if (e.current) |c| if (c.eql(j)) {
                still_wanted = true;
                continue;
            };
            e.want.append(e.gpa, j) catch break;
        }
        // lo que se está dibujando ya no hace falta: que pare
        if (e.current != null and !still_wanted) e.cancel_flag.store(true, .monotonic);
        if (e.want.items.len > 0) e.cv.signal();
    }

    pub fn idle(e: *Engine) bool {
        e.mu.lock();
        defer e.mu.unlock();
        return e.want.items.len == 0 and e.current == null and e.open_req == null;
    }

    pub fn startSearch(e: *Engine, id: u32, query: []const u8, start_page: u32, count: u32, match_case: bool) void {
        const q = e.gpa.dupe(u8, query) catch return;
        e.mu.lock();
        defer e.mu.unlock();
        if (e.search) |s| e.gpa.free(s.query);
        e.search = .{ .id = id, .query = q, .start = start_page, .count = count, .match_case = match_case };
        e.cv.signal();
    }

    pub fn cancelSearch(e: *Engine) void {
        e.mu.lock();
        defer e.mu.unlock();
        if (e.search) |s| e.gpa.free(s.query);
        e.search = null;
    }

    fn post(e: *Engine, msg: u32, ptr: anytype) bool {
        return w.PostMessageW(e.hwnd, msg, 0, @bitCast(@intFromPtr(ptr))) != 0;
    }

    fn run(e: *Engine) void {
        e.mu.lock();
        while (true) {
            if (e.quit) break;
            if (e.open_req) |p| {
                e.open_req = null;
                e.mu.unlock();
                e.doOpen(p);
                e.gpa.free(p);
                e.mu.lock();
                continue;
            }
            if (e.want.items.len > 0) {
                const j = e.want.orderedRemove(0);
                if (j.gen != e.gen or e.doc == null) continue;
                e.current = j;
                e.cancel_flag.store(false, .monotonic);
                e.mu.unlock();
                e.doRender(j);
                e.mu.lock();
                e.current = null;
                continue;
            }
            if (e.outline_pending) {
                e.outline_pending = false;
                e.mu.unlock();
                e.doOutline();
                e.mu.lock();
                continue;
            }
            if (e.search) |*s| {
                if (s.done >= s.count or e.doc == null) {
                    e.gpa.free(s.query);
                    e.search = null;
                    continue;
                }
                // se copia lo necesario: la interfaz puede cambiar la búsqueda mientras tanto
                const id = s.id;
                const page = (s.start + s.done) % s.count;
                const q = e.gpa.dupe(u8, s.query) catch break;
                const mc = s.match_case;
                const n_done = s.done + 1;
                const last = n_done >= s.count;
                e.mu.unlock();
                const keep = e.doSearchPage(id, page, q, mc, n_done, last);
                e.gpa.free(q);
                e.mu.lock();
                if (e.search) |*s2| {
                    if (s2.id == id) {
                        s2.done = n_done;
                        if (!keep) s2.done = s2.count;
                    }
                }
                continue;
            }
            e.cv.wait(&e.mu);
        }
        e.mu.unlock();
        e.closeDoc();
    }

    fn closeDoc(e: *Engine) void {
        if (e.doc) |d| {
            features.closeDoc();
            e.rend.deinit();
            d.close();
            e.doc = null;
        }
        e.links_done.clearAndFree(e.gpa);
    }

    fn doOpen(e: *Engine, path: []const u8) void {
        var t = std.time.Timer.start() catch unreachable;
        const res = e.gpa.create(Opened) catch return;
        res.* = .{ .path = e.gpa.dupe(u8, path) catch {
            e.gpa.destroy(res);
            return;
        } };
        const d = zpdf.Doc.openFile(e.gpa, path) catch |err| {
            res.err = err;
            if (!e.post(WM_OPENED, res)) {
                e.gpa.free(res.path);
                e.gpa.destroy(res);
            }
            return;
        };
        if (d.page_count == 0) {
            d.close();
            res.err = error.SinPaginas;
            if (!e.post(WM_OPENED, res)) {
                e.gpa.free(res.path);
                e.gpa.destroy(res);
            }
            return;
        }
        const pages = e.gpa.alloc(PageGeom, d.page_count) catch {
            d.close();
            e.gpa.free(res.path);
            e.gpa.destroy(res);
            return;
        };
        for (pages, 0..) |*g, i| {
            const p = d.getPage(i) catch {
                g.* = .{ .w = 612, .h = 792, .crop = .{ 0, 0, 612, 792 }, .rotate = 0, .uu = 1 };
                continue;
            };
            var pw = p.width();
            var ph = p.height();
            const rot = @mod(p.rotate, 360);
            if (rot == 90 or rot == 270) std.mem.swap(f64, &pw, &ph);
            if (!(pw >= 1) or !(ph >= 1) or pw > 1e6 or ph > 1e6) {
                pw = 612;
                ph = 792;
            }
            g.* = .{ .w = pw, .h = ph, .crop = p.crop, .rotate = rot, .uu = if (p.user_unit > 0) p.user_unit else 1 };
        }
        // el documento nuevo abrió bien: ahora sí se cierra el anterior
        e.closeDoc();
        e.doc = d;
        e.rend = Renderer.init(e.gpa, d);
        e.rendered_since_reset = 0;
        e.links_supported = true;
        e.gen +%= 1;
        res.gen = e.gen;
        res.pages = pages;
        res.ms = @as(f64, @floatFromInt(t.read())) / 1e6;
        e.mu.lock();
        e.outline_pending = true;
        if (e.search) |s| e.gpa.free(s.query);
        e.search = null;
        e.mu.unlock();
        if (!e.post(WM_OPENED, res)) {
            e.gpa.free(pages);
            e.gpa.free(res.path);
            e.gpa.destroy(res);
        }
    }

    fn doRender(e: *Engine, j: Job) void {
        const d = e.doc orelse return;
        var t = std.time.Timer.start() catch unreachable;
        var failed = false;
        var pix: Pixmap = blk: {
            const page = d.getPage(j.page) catch {
                failed = true;
                break :blk blankPixmap(e.gpa, j) catch return;
            };
            e.rend.cancel = &e.cancel_flag;
            const rect: zpdf.geom.IRect = .{ .x0 = j.x0, .y0 = j.y0, .x1 = j.x1, .y1 = j.y1 };
            if (e.rend.renderRect(page, j.wpx, j.hpx, rect)) |p| break :blk p else |err| {
                if (err == error.Cancelled) return;
            }
            // trozo de página (o reintento tolerante si renderPage falló)
            break :blk renderRegion(&e.rend, page, j) catch {
                failed = true;
                break :blk blankPixmap(e.gpa, j) catch return;
            };
        };
        toBgra(pix.data);
        const tile = e.gpa.create(Tile) catch {
            pix.deinit(e.gpa);
            return;
        };
        tile.* = .{ .job = j, .bgra = pix.data, .ms = @floatCast(@as(f64, @floatFromInt(t.read())) / 1e6), .failed = failed };
        if (!e.post(WM_TILE, tile)) {
            e.gpa.free(tile.bgra);
            e.gpa.destroy(tile);
        }
        // las cachés del Renderer (contenidos decodificados, etc.) crecen sin límite al leer
        // un libro entero: se recicla cuando pasan de cierto tamaño
        e.rendered_since_reset += 1;
        if (e.rend.arena_state.queryCapacity() > (256 << 20) or e.rendered_since_reset > 400) {
            e.rend.deinit();
            e.rend = Renderer.init(e.gpa, d);
            e.rendered_since_reset = 0;
        }
        if (e.links_supported and !e.links_done.contains(j.page)) {
            e.links_done.put(e.gpa, j.page, {}) catch return;
            const links = features.pageLinks(e.gpa, d, j.page) catch |err| {
                if (err == error.NotImplemented) e.links_supported = false;
                return;
            };
            const m = e.gpa.create(LinksMsg) catch {
                features.freeLinks(e.gpa, links);
                return;
            };
            m.* = .{ .gen = e.gen, .page = j.page, .links = links };
            if (!e.post(WM_LINKS, m)) {
                features.freeLinks(e.gpa, links);
                e.gpa.destroy(m);
            }
        }
    }

    fn doOutline(e: *Engine) void {
        const d = e.doc orelse return;
        const m = e.gpa.create(OutlineMsg) catch return;
        m.* = .{ .gen = e.gen, .items = features.outline(e.gpa, d) catch null };
        if (!e.post(WM_OUTLINE, m)) {
            if (m.items) |it| features.freeOutline(e.gpa, it);
            e.gpa.destroy(m);
        }
    }

    /// Busca en una página y manda lo encontrado. false: no hay que seguir (no implementado).
    fn doSearchPage(e: *Engine, id: u32, page: u32, q: []const u8, mc: bool, pages_done: u32, last: bool) bool {
        const d = e.doc orelse return false;
        var hits: std.ArrayList(features.Hit) = .empty;
        var unsupported = false;
        features.searchPage(e.gpa, d, page, q, mc, &hits) catch |err| {
            if (err == error.NotImplemented) unsupported = true;
        };
        if (hits.items.len == 0 and !last and !unsupported and pages_done % 16 != 0) {
            hits.deinit(e.gpa);
            return true;
        }
        const b = e.gpa.create(HitBatch) catch {
            hits.deinit(e.gpa);
            return !unsupported;
        };
        b.* = .{ .gen = e.gen, .search_id = id, .hits = hits.toOwnedSlice(e.gpa) catch &.{}, .done = last or unsupported, .unsupported = unsupported, .pages_done = pages_done };
        if (!e.post(WM_HITS, b)) {
            e.gpa.free(b.hits);
            e.gpa.destroy(b);
        }
        return !unsupported;
    }
};

fn blankPixmap(gpa: std.mem.Allocator, j: Job) !Pixmap {
    var p = try Pixmap.init(gpa, .{ .x0 = j.x0, .y0 = j.y0, .x1 = j.x1, .y1 = j.y1 });
    p.fill(.{ 255, 255, 255, 255 });
    return p;
}

/// Dibuja solo un rectángulo de la página (para zooms grandes, por mosaicos). Mismo camino que
/// Renderer.renderPage pero con el lienzo desplazado; los errores del contenido no tiran lo
/// que ya se dibujó.
fn renderRegion(r: *Renderer, page: zpdf.doc.PageInfo, j: Job) !Pixmap {
    var pix = try Pixmap.init(r.gpa, .{ .x0 = j.x0, .y0 = j.y0, .x1 = j.x1, .y1 = j.y1 });
    errdefer pix.deinit(r.gpa);
    pix.fill(.{ 255, 255, 255, 255 });
    const m = Renderer.pageMatrix(page, j.wpx, j.hpx);
    r.forms_left = zpdf.render.interp.MAX_FORMS;
    var ctx = Ctx.init(r, &pix, page.resources, m);
    defer ctx.finish();
    ctx.gs.clip_box = pix.r;
    const c = r.doc.resolve(page.dict.get("Contents") orelse .null);
    switch (c) {
        .stream => |s| ctx.run(r.getContent(s)) catch {},
        .array => |a| {
            var all: std.ArrayList(u8) = .empty;
            defer all.deinit(r.gpa);
            for (a) |item| {
                const so = r.doc.resolve(item);
                if (so == .stream) {
                    const d = r.doc.decodeStreamRaw(so.stream, r.gpa, 1 << 34) catch continue;
                    defer r.gpa.free(d);
                    try all.appendSlice(r.gpa, d);
                    try all.append(r.gpa, '\n');
                }
            }
            ctx.run(all.items) catch {};
        },
        else => {},
    }
    ctx.preDirect() catch {};
    r.drawAnnots(&pix, page, m);
    return pix;
}

/// RGBA premultiplicado sobre blanco opaco → BGRA para GDI (intercambia R y B).
fn toBgra(data: []u8) void {
    const V = @Vector(16, u8);
    var i: usize = 0;
    const mask = [16]i32{ 2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15 };
    while (i + 16 <= data.len) : (i += 16) {
        const v: V = data[i..][0..16].*;
        data[i..][0..16].* = @shuffle(u8, v, undefined, mask);
    }
    while (i + 4 <= data.len) : (i += 4) std.mem.swap(u8, &data[i], &data[i + 2]);
}
