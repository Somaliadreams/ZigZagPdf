//! Texto de las páginas: extracción con posiciones, búsqueda, índice (outline) y enlaces.
//! API pensada para el visor: todas las coordenadas van en el espacio de usuario por defecto
//! de la página (antes de /Rotate y sin /UserUnit), y = 0 abajo.
//!
//! Doc no es seguro entre hilos: todo esto debe llamarse desde el mismo hilo que use el Doc
//! (o con el Doc protegido por el llamante).
const std = @import("std");
const docm = @import("doc.zig");
pub const nav = @import("textx/nav.zig");
pub const extract = @import("textx/extract.zig");
pub const searchm = @import("textx/search.zig");

const Doc = docm.Doc;
const Allocator = std.mem.Allocator;

pub const Rect = extract.Rect;
pub const Char = extract.Char;
pub const Word = extract.Word;
pub const Line = extract.Line;
pub const PageText = extract.PageText;
pub const SearchOptions = searchm.Options;
pub const Hit = searchm.Hit;
pub const freeHits = searchm.freeHits;

pub const OutlineItem = nav.OutlineItem;
pub const Link = nav.Link;
pub const outline = nav.outline;
pub const freeOutline = nav.freeOutline;
pub const links = nav.links;
pub const freeLinks = nav.freeLinks;

/// Extrae el texto de una página (índice desde 0). Liberar con `PageText.deinit`.
pub fn extractPage(gpa: Allocator, doc: *Doc, page_index: usize) !PageText {
    var cache = extract.Cache.init(gpa);
    defer cache.deinit();
    return extract.extractWith(gpa, doc, &cache, page_index);
}

/// Busca `query` (UTF-8) en una página. Liberar con `freeHits`.
pub fn search(gpa: Allocator, doc: *Doc, page_index: usize, query: []const u8, opts: SearchOptions) ![]Hit {
    var pt = try extractPage(gpa, doc, page_index);
    defer pt.deinit();
    const q = try searchm.foldQuery(gpa, query, opts.case_insensitive);
    defer gpa.free(q);
    var hits: std.ArrayList(Hit) = .empty;
    errdefer {
        for (hits.items) |h| gpa.free(h.rects);
        hits.deinit(gpa);
    }
    try searchm.searchFolded(gpa, &pt, page_index, q, opts, &hits);
    return hits.toOwnedSlice(gpa);
}

/// Sesión de texto de un documento: guarda fuentes, formularios y el texto de cada página ya
/// extraída, de modo que buscar otra vez (o pintar selecciones) no repite trabajo.
/// Crear con `Session.create` y destruir con `destroy`.
pub const Session = struct {
    gpa: Allocator,
    doc: *Doc,
    cache: extract.Cache,
    pages: []?*PageText,

    pub fn create(gpa: Allocator, doc: *Doc) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const pages = try gpa.alloc(?*PageText, doc.page_count);
        @memset(pages, null);
        s.* = .{ .gpa = gpa, .doc = doc, .cache = extract.Cache.init(gpa), .pages = pages };
        return s;
    }

    pub fn destroy(s: *Session) void {
        for (s.pages) |p| {
            if (p) |pt| {
                pt.deinit();
                s.gpa.destroy(pt);
            }
        }
        s.gpa.free(s.pages);
        s.cache.deinit();
        s.gpa.destroy(s);
    }

    /// Texto de la página (extraído la primera vez y guardado). Lo posee la sesión.
    pub fn page(s: *Session, page_index: usize) !*PageText {
        if (page_index >= s.pages.len) return error.PageNotFound;
        if (s.pages[page_index]) |p| return p;
        const pt = try s.gpa.create(PageText);
        errdefer s.gpa.destroy(pt);
        pt.* = try extract.extractWith(s.gpa, s.doc, &s.cache, page_index);
        s.pages[page_index] = pt;
        return pt;
    }

    /// Busca en una página. Liberar con `freeHits`.
    pub fn searchPage(s: *Session, page_index: usize, query: []const u8, opts: SearchOptions) ![]Hit {
        const q = try searchm.foldQuery(s.gpa, query, opts.case_insensitive);
        defer s.gpa.free(q);
        var hits: std.ArrayList(Hit) = .empty;
        errdefer {
            for (hits.items) |h| s.gpa.free(h.rects);
            hits.deinit(s.gpa);
        }
        const pt = try s.page(page_index);
        try searchm.searchFolded(s.gpa, pt, page_index, q, opts, &hits);
        return hits.toOwnedSlice(s.gpa);
    }

    /// Busca en las páginas [first, end) (end = null: hasta el final), en orden. `max_hits` = 0:
    /// sin límite. Las páginas que fallan se saltan. Liberar con `freeHits`.
    pub fn searchRange(s: *Session, query: []const u8, opts: SearchOptions, first: usize, end: ?usize, max_hits: usize) ![]Hit {
        const q = try searchm.foldQuery(s.gpa, query, opts.case_insensitive);
        defer s.gpa.free(q);
        var hits: std.ArrayList(Hit) = .empty;
        errdefer {
            for (hits.items) |h| s.gpa.free(h.rects);
            hits.deinit(s.gpa);
        }
        const last = @min(end orelse s.pages.len, s.pages.len);
        var i = first;
        while (i < last) : (i += 1) {
            const pt = s.page(i) catch continue;
            try searchm.searchFolded(s.gpa, pt, i, q, opts, &hits);
            if (max_hits != 0 and hits.items.len >= max_hits) break;
        }
        return hits.toOwnedSlice(s.gpa);
    }

    /// Busca en todo el documento.
    pub fn searchAll(s: *Session, query: []const u8, opts: SearchOptions) ![]Hit {
        return s.searchRange(query, opts, 0, null, 0);
    }
};

test {
    _ = nav;
    _ = extract;
    _ = searchm;
}
