//! Navegación del documento: índice (/Outlines) y enlaces de página (anotaciones /Link).
//! Los destinos se resuelven a {índice de página, y en espacio de usuario}: arrays de destino
//! (XYZ, Fit, FitH, FitR...), nombres en /Dests del catálogo y en el árbol /Names /Dests, y
//! acciones GoTo. Todo en serie: Doc no admite hilos.
const std = @import("std");
const docm = @import("../doc.zig");
const syn = @import("../syntax.zig");

const Doc = docm.Doc;
const Obj = syn.Obj;
const Dict = syn.Dict;
const Ref = syn.Ref;
const Allocator = std.mem.Allocator;

pub const OutlineItem = struct { title: []u8, level: u32, page_index: ?usize, y: ?f64 };

pub const Link = struct {
    /// x0, y0, x1, y1 normalizado, espacio de usuario de la página
    rect: [4]f64,
    page_index: ?usize = null,
    y: ?f64 = null,
    uri: ?[]u8 = null,
};

// Límites contra ficheros dañados o maliciosos
const MAX_ITEMS: usize = 200_000;
const MAX_LEVEL: u32 = 64;
const MAX_TREE_DEPTH: u32 = 40;

const Target = struct { page: ?usize = null, y: ?f64 = null };

/// Estado común de una llamada: mapa nº de objeto de página → índice y nombres ya aplanados.
const Ctx = struct {
    gpa: Allocator,
    doc: *Doc,
    pages: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    pages_loaded: bool = false,
    names: std.StringHashMapUnmanaged(Obj) = .empty,
    names_loaded: bool = false,
    dests_tree_broken: bool = false,

    fn init(gpa: Allocator, doc: *Doc) Ctx {
        return .{ .gpa = gpa, .doc = doc };
    }

    fn deinit(c: *Ctx) void {
        c.pages.deinit(c.gpa);
        c.names.deinit(c.gpa);
    }

    fn loadPages(c: *Ctx) !void {
        if (c.pages_loaded) return;
        c.pages_loaded = true;
        if (c.doc.page_index == null) try c.doc.buildPageIndex();
        const pi = c.doc.page_index orelse return;
        try c.pages.ensureTotalCapacity(c.gpa, @intCast(pi.pages.len));
        for (pi.pages, 0..) |num, i| {
            const gop = c.pages.getOrPutAssumeCapacity(num);
            if (!gop.found_existing) gop.value_ptr.* = i;
        }
    }

    /// Búsqueda O(log N) en el árbol /Names /Dests aprovechando /Limits y hojas ordenadas.
    /// Detecta ciclos (`seen`), `/Limits` invertidos y hojas pequeñas/desordenadas; ante cualquier
    /// anomalía devuelve `.fallback` para aplanar el árbol completo con `loadNames()`.
    const TreeLookup = union(enum) { found: Obj, miss, fallback };
    fn lookupNameTree(c: *Ctx, node_o: Obj, key: []const u8, depth: u32, seen: *std.AutoHashMapUnmanaged(u32, void)) TreeLookup {
        if (depth > MAX_TREE_DEPTH) return .miss;
        if (node_o == .ref) {
            const gop = seen.getOrPut(c.gpa, node_o.ref.num) catch return .fallback;
            if (gop.found_existing) return .miss;
        }
        const doc = c.doc;
        const node = doc.resolve(node_o).getDict() orelse return .miss;
        if (doc.getDictKey(node, "Limits").getArray()) |lim| {
            if (lim.len >= 2) {
                const lo_o = doc.resolve(lim[0]);
                const hi_o = doc.resolve(lim[1]);
                const lo = lo_o.getString() orelse lo_o.getName();
                const hi = hi_o.getString() orelse hi_o.getName();
                if (lo != null and hi != null) {
                    if (std.mem.order(u8, lo.?, hi.?) == .gt) return .fallback;
                    if (std.mem.order(u8, key, lo.?) == .lt or std.mem.order(u8, key, hi.?) == .gt) return .miss;
                }
            }
        }
        if (doc.getDictKey(node, "Names").getArray()) |arr| {
            const npairs = arr.len / 2;
            if (npairs > 0) {
                if (npairs <= 16) {
                    // Hoja pequeña: escaneo lineal (primera aparición gana e inmune a desorden)
                    for (0..npairs) |i| {
                        const k = doc.resolve(arr[i * 2]);
                        const ks = k.getString() orelse k.getName() orelse continue;
                        if (std.mem.eql(u8, ks, key)) return .{ .found = arr[i * 2 + 1] };
                    }
                } else {
                    const k0 = doc.resolve(arr[0]);
                    const kn = doc.resolve(arr[(npairs - 1) * 2]);
                    const s0 = k0.getString() orelse k0.getName() orelse return .fallback;
                    const sn = kn.getString() orelse kn.getName() orelse return .fallback;
                    if (std.mem.order(u8, s0, sn) == .gt) return .fallback;
                    // Lower-bound: con claves duplicadas, devuelve siempre la primera aparición
                    var lo: usize = 0;
                    var hi: usize = npairs;
                    while (lo < hi) {
                        const mid = lo + ((hi - lo) >> 1);
                        const k = doc.resolve(arr[mid * 2]);
                        const ks = k.getString() orelse k.getName() orelse return .fallback;
                        if (std.mem.order(u8, ks, key) == .lt) lo = mid + 1 else hi = mid;
                    }
                    if (lo < npairs) {
                        const kl = doc.resolve(arr[lo * 2]);
                        const sl = kl.getString() orelse kl.getName() orelse return .fallback;
                        if (std.mem.eql(u8, sl, key)) return .{ .found = arr[lo * 2 + 1] };
                        if (lo > 0) {
                            const kp = doc.resolve(arr[(lo - 1) * 2]);
                            const sp = kp.getString() orelse kp.getName() orelse return .fallback;
                            if (std.mem.order(u8, sp, sl) == .gt) return .fallback;
                        }
                    }
                }
            }
        }
        if (doc.getDictKey(node, "Kids").getArray()) |kids| {
            for (kids) |k| {
                const kd = doc.resolve(k).getDict() orelse continue;
                const lim = doc.getDictKey(kd, "Limits").getArray() orelse return .fallback;
                if (lim.len < 2) return .fallback;
                const lo_o = doc.resolve(lim[0]);
                const hi_o = doc.resolve(lim[1]);
                const lo = lo_o.getString() orelse lo_o.getName() orelse return .fallback;
                const hi = hi_o.getString() orelse hi_o.getName() orelse return .fallback;
                if (std.mem.order(u8, lo, hi) == .gt) return .fallback;
                if (std.mem.order(u8, key, lo) == .lt) continue;
                if (std.mem.order(u8, key, hi) == .gt) continue;
                const r = c.lookupNameTree(k, key, depth + 1, seen);
                if (r != .miss) return r;
            }
            return .miss;
        }
        return .miss;
    }

    fn lookupDestName(c: *Ctx, key: []const u8) ?Obj {
        if (c.names_loaded) return c.names.get(key);
        const doc = c.doc;
        const cat = doc.catalog();
        if (doc.getDictKey(cat, "Dests").getDict()) |d| {
            if (d.get(key)) |v| return v;
        }
        if (!c.dests_tree_broken) {
            if (doc.getDictKey(cat, "Names").getDict()) |nd| {
                if (nd.get("Dests")) |root| {
                    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
                    defer seen.deinit(c.gpa);
                    switch (c.lookupNameTree(root, key, 0, &seen)) {
                        .found => |v| return v,
                        .miss => return null,
                        .fallback => c.dests_tree_broken = true,
                    }
                } else return null;
            } else return null;
        }
        c.loadNames();
        return c.names.get(key);
    }

    /// Aplana una sola vez /Dests del catálogo y el árbol /Names /Dests.
    fn loadNames(c: *Ctx) void {
        if (c.names_loaded) return;
        c.names_loaded = true;
        const doc = c.doc;
        const cat = doc.catalog();
        if (doc.getDictKey(cat, "Dests").getDict()) |d| {
            for (d.entries) |e| c.names.put(c.gpa, e.key, e.val) catch return;
        }
        if (doc.getDictKey(cat, "Names").getDict()) |nd| {
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(c.gpa);
            const root = nd.get("Dests") orelse return;
            c.walkNameTree(root, 0, &seen);
        }
    }

    fn walkNameTree(c: *Ctx, node_o: Obj, depth: u32, seen: *std.AutoHashMapUnmanaged(u32, void)) void {
        if (depth > MAX_TREE_DEPTH) return;
        if (node_o == .ref) {
            const gop = seen.getOrPut(c.gpa, node_o.ref.num) catch return;
            if (gop.found_existing) return;
        }
        const doc = c.doc;
        const node = doc.resolve(node_o).getDict() orelse return;
        if (doc.getDictKey(node, "Names").getArray()) |arr| {
            var i: usize = 0;
            while (i + 1 < arr.len) : (i += 2) {
                const k = doc.resolve(arr[i]);
                const key = k.getString() orelse k.getName() orelse continue;
                // la primera aparición gana
                const gop = c.names.getOrPut(c.gpa, key) catch return;
                if (!gop.found_existing) gop.value_ptr.* = arr[i + 1];
            }
        }
        if (doc.getDictKey(node, "Kids").getArray()) |kids| {
            for (kids) |k| c.walkNameTree(k, depth + 1, seen);
        }
    }

    fn pageOf(c: *Ctx, o: Obj) ?usize {
        switch (o) {
            .ref => |r| {
                if (!c.pages_loaded) c.loadPages() catch {};
                if (c.pages.get(r.num)) |i| return i;
                return null;
            },
            .int => |i| {
                // algunos generadores ponen un número de página (desde 0) en destinos locales
                if (i >= 0 and @as(usize, @intCast(i)) < c.doc.page_count) return @intCast(i);
                return null;
            },
            else => return null,
        }
    }

    /// Destino: array, nombre, cadena o diccionario con /D.
    fn dest(c: *Ctx, o_in: Obj, depth: u32) ?Target {
        if (depth > 8) return null;
        const doc = c.doc;
        const o = doc.resolve(o_in);
        switch (o) {
            .array => |a| return c.destArray(a),
            .name, .string => |key| {
                const v = c.lookupDestName(key) orelse return null;
                return c.dest(v, depth + 1);
            },
            .dict => |d| {
                const dd = d.get("D") orelse return null;
                return c.dest(dd, depth + 1);
            },
            else => return null,
        }
    }

    fn destArray(c: *Ctx, a: []const Obj) ?Target {
        if (a.len == 0) return null;
        const doc = c.doc;
        var t = Target{ .page = c.pageOf(a[0]) };
        if (t.page == null) {
            const r = doc.resolve(a[0]);
            if (r == .int) t.page = c.pageOf(r);
        }
        if (t.page == null) return null;
        const kind = if (a.len > 1) (doc.resolve(a[1]).getName() orelse "") else "";
        const idx: ?usize = if (eq(kind, "XYZ")) 3 else if (eq(kind, "FitH") or eq(kind, "FitBH")) 2 else if (eq(kind, "FitR")) 5 else null;
        if (idx) |k| {
            if (k < a.len) t.y = doc.resolve(a[k]).asNum();
        }
        if (t.y) |y| {
            if (!std.math.isFinite(y)) t.y = null;
        }
        return t;
    }

    /// Acción: solo GoTo local (las demás no llevan destino en este documento).
    fn action(c: *Ctx, o: Obj) ?Target {
        const doc = c.doc;
        const a = doc.resolve(o).getDict() orelse return null;
        const s = doc.getDictKey(a, "S").getName() orelse return null;
        if (!eq(s, "GoTo")) return null;
        return c.dest(a.get("D") orelse return null, 0);
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ------------------------------------------------------------ cadenas de texto

/// PDFDocEncoding: 0x18..0x1F y 0x80..0xA0 difieren de Latin-1 (0 = sin definir).
const pdfdoc_lo = [8]u21{ 0x02D8, 0x02C7, 0x02C6, 0x02D9, 0x02DD, 0x02DB, 0x02DA, 0x02DC };
const pdfdoc_hi = [33]u21{
    0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044,
    0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018,
    0x2019, 0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160,
    0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0,
    0x20AC,
};

fn pdfDocChar(b: u8) u21 {
    if (b >= 0x18 and b <= 0x1F) return pdfdoc_lo[b - 0x18];
    if (b >= 0x80 and b <= 0xA0) return pdfdoc_hi[b - 0x80];
    if (b == 0xAD) return 0;
    return b;
}

fn putCp(gpa: Allocator, out: *std.ArrayList(u8), cp_in: u21) !void {
    var cp = cp_in;
    if (cp == 0) return;
    // controles → espacio (se compactan después)
    if (cp < 0x20 or cp == 0x7F) cp = ' ';
    if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(gpa, buf[0..n]);
}

/// Cadena de texto PDF (UTF-16BE con BOM, UTF-8 con BOM o PDFDocEncoding) → UTF-8 propio,
/// con controles cambiados por espacios, espacios repetidos compactados y extremos recortados.
pub fn textString(gpa: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (s.len >= 2 and ((s[0] == 0xFE and s[1] == 0xFF) or (s[0] == 0xFF and s[1] == 0xFE))) {
        const le = s[0] == 0xFF;
        var i: usize = 2;
        while (i + 1 < s.len) : (i += 2) {
            const w: u21 = if (le) (@as(u21, s[i + 1]) << 8) | s[i] else (@as(u21, s[i]) << 8) | s[i + 1];
            if (w >= 0xD800 and w <= 0xDBFF and i + 3 < s.len) {
                const w2: u21 = if (le) (@as(u21, s[i + 3]) << 8) | s[i + 2] else (@as(u21, s[i + 2]) << 8) | s[i + 3];
                if (w2 >= 0xDC00 and w2 <= 0xDFFF) {
                    try putCp(gpa, &out, 0x10000 + ((w - 0xD800) << 10) + (w2 - 0xDC00));
                    i += 2;
                    continue;
                }
            }
            try putCp(gpa, &out, w);
        }
    } else if (s.len >= 3 and s[0] == 0xEF and s[1] == 0xBB and s[2] == 0xBF) {
        const view = std.unicode.Utf8View.init(s[3..]) catch {
            for (s[3..]) |b| try putCp(gpa, &out, pdfDocChar(b));
            return finishText(gpa, &out);
        };
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try putCp(gpa, &out, cp);
    } else {
        for (s) |b| try putCp(gpa, &out, pdfDocChar(b));
    }
    return finishText(gpa, &out);
}

fn finishText(gpa: Allocator, out: *std.ArrayList(u8)) ![]u8 {
    // compactar espacios y recortar
    var w: usize = 0;
    var prev_space = true;
    for (out.items) |b| {
        if (b == ' ') {
            if (prev_space) continue;
            prev_space = true;
        } else prev_space = false;
        out.items[w] = b;
        w += 1;
    }
    while (w > 0 and out.items[w - 1] == ' ') w -= 1;
    out.shrinkRetainingCapacity(w);
    return out.toOwnedSlice(gpa);
}

// ------------------------------------------------------------ índice

/// Índice del documento en orden de lectura (primero en profundidad); nivel 0 = raíz.
pub fn outline(gpa: Allocator, doc: *Doc) ![]OutlineItem {
    var c = Ctx.init(gpa, doc);
    defer c.deinit();
    var items: std.ArrayList(OutlineItem) = .empty;
    errdefer {
        for (items.items) |it| gpa.free(it.title);
        items.deinit(gpa);
    }
    const root = doc.getDictKey(doc.catalog(), "Outlines").getDict() orelse return items.toOwnedSlice(gpa);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    // Pila explícita: siguiente hermano por visitar en cada nivel.
    const Frame = struct { node: Obj, level: u32 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);
    if (root.get("First")) |f| try stack.append(gpa, .{ .node = f, .level = 0 });
    while (stack.items.len > 0 and items.items.len < MAX_ITEMS) {
        const fr = stack.pop().?;
        const node_o = fr.node;
        if (node_o == .ref) {
            const gop = try seen.getOrPut(gpa, node_o.ref.num);
            if (gop.found_existing) continue;
        }
        const node = doc.resolve(node_o).getDict() orelse continue;
        // hermano siguiente primero en la pila (se visita tras los hijos)
        if (node.get("Next")) |nx| try stack.append(gpa, .{ .node = nx, .level = fr.level });
        if (fr.level < MAX_LEVEL) {
            if (node.get("First")) |fc| try stack.append(gpa, .{ .node = fc, .level = fr.level + 1 });
        }
        const title_o = doc.getDictKey(node, "Title");
        const title = try textString(gpa, title_o.getString() orelse "");
        errdefer gpa.free(title);
        var t: ?Target = null;
        if (node.get("Dest")) |d| t = c.dest(d, 0);
        if (t == null) {
            if (node.get("A")) |a| t = c.action(a);
        }
        try items.append(gpa, .{
            .title = title,
            .level = fr.level,
            .page_index = if (t) |x| x.page else null,
            .y = if (t) |x| x.y else null,
        });
    }
    return items.toOwnedSlice(gpa);
}

pub fn freeOutline(gpa: Allocator, items: []OutlineItem) void {
    for (items) |it| gpa.free(it.title);
    gpa.free(items);
}

// ------------------------------------------------------------ enlaces

/// Anotaciones /Link de la página: rectángulo y destino interno o URI.
pub fn links(gpa: Allocator, doc: *Doc, page_index: usize) ![]Link {
    const page = try doc.getPage(page_index);
    var out: std.ArrayList(Link) = .empty;
    errdefer {
        for (out.items) |l| if (l.uri) |u| gpa.free(u);
        out.deinit(gpa);
    }
    const annots = doc.getDictKey(page.dict, "Annots").getArray() orelse return out.toOwnedSlice(gpa);
    var c = Ctx.init(gpa, doc);
    defer c.deinit();
    for (annots) |ao| {
        const a = doc.resolve(ao).getDict() orelse continue;
        if (!doc.getDictKey(a, "Subtype").isName("Link")) continue;
        const ra = doc.getDictKey(a, "Rect").getArray() orelse continue;
        if (ra.len < 4) continue;
        var r: [4]f64 = undefined;
        var ok = true;
        for (0..4) |k| {
            const v = doc.resolve(ra[k]).asNum() orelse {
                ok = false;
                break;
            };
            if (!std.math.isFinite(v)) ok = false;
            r[k] = v;
        }
        if (!ok) continue;
        var l = Link{ .rect = .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) } };
        var t: ?Target = null;
        if (a.get("Dest")) |d| t = c.dest(d, 0);
        if (t == null) {
            if (doc.getDictKey(a, "A").getDict()) |act| {
                const s = doc.getDictKey(act, "S").getName() orelse "";
                if (eq(s, "URI")) {
                    const u = doc.getDictKey(act, "URI");
                    if (u.getString()) |us| {
                        // URI: ASCII de 7 bits según la norma; se limpia como texto por si acaso
                        l.uri = try textString(gpa, us);
                    }
                } else if (eq(s, "GoTo")) {
                    if (act.get("D")) |d| t = c.dest(d, 0);
                }
            }
        }
        if (t) |x| {
            l.page_index = x.page;
            l.y = x.y;
        }
        if (l.page_index == null and l.uri == null) continue;
        try out.append(gpa, l);
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeLinks(gpa: Allocator, items: []Link) void {
    for (items) |l| if (l.uri) |u| gpa.free(u);
    gpa.free(items);
}
