//! Puntos de enganche del visor para lo que depende de extraer texto y estructura del documento:
//! búsqueda (con rectángulos de cada coincidencia), índice (marcadores) y enlaces.
//!
//! Conectados con src/textx.zig (zpdf.textx): la búsqueda guarda el texto de cada página en una
//! sesión, así que buscar otra vez el mismo libro es casi instantáneo.
//!
//! Reglas del contrato:
//! - Se llaman SIEMPRE desde el hilo de trabajo del visor, que es el único que toca el `Doc`
//!   (Doc no es seguro entre hilos). No hace falta ningún cerrojo dentro.
//! - Los rectángulos van en el espacio de usuario por defecto de la página PDF (puntos, y hacia
//!   arriba, sin aplicar /Rotate ni el recorte): el visor los lleva a pantalla con el CropBox,
//!   /Rotate y /UserUnit de la página.
//! - Lo que se devuelve se reserva con `gpa` y pasa a ser del visor (lo libera con `freeX`).
const std = @import("std");
const zpdf = @import("zpdf");

pub const Rect = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

/// Una coincidencia de la búsqueda; una palabra partida en varias líneas puede dar varios rects
/// con el mismo `group`.
pub const Hit = struct {
    page: u32,
    rect: Rect,
    group: u32 = 0,
};

pub const OutlineItem = struct {
    /// UTF-8, reservado con gpa
    title: []u8,
    /// página de destino (0-based) o null si no se resolvió
    page: ?u32,
    /// coordenada y de destino en espacio de usuario (null: arriba de la página)
    y: ?f64 = null,
    depth: u16,
};

pub const Link = struct {
    rect: Rect,
    /// destino interno (0-based)
    page: ?u32 = null,
    dest_y: ?f64 = null,
    /// URI externa (UTF-8, reservada con gpa)
    uri: ?[]u8 = null,
};

const textx = zpdf.textx;

/// Sesión de texto del documento abierto (solo la usa el hilo de trabajo).
var session: ?*textx.Session = null;
var session_doc: ?*zpdf.Doc = null;

/// El hilo de trabajo la llama antes de cerrar el documento.
pub fn closeDoc() void {
    if (session) |s| s.destroy();
    session = null;
    session_doc = null;
}

fn sessionFor(gpa: std.mem.Allocator, doc: *zpdf.Doc) !*textx.Session {
    if (session) |s| {
        if (session_doc == doc) return s;
        closeDoc();
    }
    const s = try textx.Session.create(gpa, doc);
    session = s;
    session_doc = doc;
    return s;
}

fn rectOf(r: textx.Rect) Rect {
    return .{ .x0 = @min(r.x0, r.x1), .y0 = @min(r.y0, r.y1), .x1 = @max(r.x0, r.x1), .y1 = @max(r.y0, r.y1) };
}

/// Busca `query` (UTF-8, tal como la escribe el usuario) en una página y añade las
/// coincidencias a `out`. `match_case` false: sin distinguir mayúsculas.
pub fn searchPage(gpa: std.mem.Allocator, doc: *zpdf.Doc, page: u32, query: []const u8, match_case: bool, out: *std.ArrayList(Hit)) !void {
    const s = try sessionFor(gpa, doc);
    const hits = try s.searchPage(page, query, .{ .case_insensitive = !match_case });
    defer textx.freeHits(s.gpa, hits);
    for (hits, 0..) |h, gi| {
        for (h.rects) |r| try out.append(gpa, .{ .page = page, .rect = rectOf(r), .group = @intCast(gi) });
    }
}

/// Índice del documento aplanado en orden de lectura (depth da la sangría).
pub fn outline(gpa: std.mem.Allocator, doc: *zpdf.Doc) ![]OutlineItem {
    const items = try textx.outline(gpa, doc);
    defer textx.freeOutline(gpa, items);
    var out = try gpa.alloc(OutlineItem, items.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |it| gpa.free(it.title);
        gpa.free(out);
    }
    for (items) |it| {
        out[n] = .{
            .title = try gpa.dupe(u8, it.title),
            .page = if (it.page_index) |pi| @intCast(pi) else null,
            .y = it.y,
            .depth = @intCast(@min(it.level, 64)),
        };
        n += 1;
    }
    return out;
}

/// Enlaces (anotaciones /Link) de una página.
pub fn pageLinks(gpa: std.mem.Allocator, doc: *zpdf.Doc, page: u32) ![]Link {
    const ls = try textx.links(gpa, doc, page);
    defer textx.freeLinks(gpa, ls);
    var out = try gpa.alloc(Link, ls.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |l| if (l.uri) |u| gpa.free(u);
        gpa.free(out);
    }
    for (ls) |l| {
        out[n] = .{
            .rect = rectOf(.{ .x0 = l.rect[0], .y0 = l.rect[1], .x1 = l.rect[2], .y1 = l.rect[3] }),
            .page = if (l.page_index) |pi| @intCast(pi) else null,
            .dest_y = l.y,
            .uri = if (l.uri) |u| try gpa.dupe(u8, u) else null,
        };
        n += 1;
    }
    return out;
}

pub fn freeOutline(gpa: std.mem.Allocator, items: []OutlineItem) void {
    for (items) |it| gpa.free(it.title);
    gpa.free(items);
}

pub fn freeLinks(gpa: std.mem.Allocator, links: []Link) void {
    for (links) |l| if (l.uri) |u| gpa.free(u);
    gpa.free(links);
}
