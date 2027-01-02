//! Grupos de transparencia con /K true (ISO 32000, 11.4.6): cada elemento se compone con el fondo
//! inicial del grupo, no con lo que ya han pintado los anteriores.
//!
//! El lienzo del grupo guarda color premultiplicado y alfa, así que tras el elemento i queda
//!     C_i = (1 - fs)·C_{i-1} + as·Cs + (fs - as)·C_0
//! con fs la forma del elemento (su cobertura), as su opacidad (forma por ca, máscara suave y la
//! transparencia de dentro) y C_0 el fondo inicial (transparente en un grupo aislado).
//!
//! Un elemento opaco tiene as = fs y sobre fondo transparente la fórmula es la composición Normal
//! de siempre: se pinta directamente. Los demás se dibujan aparte, opacos, y se componen después;
//! los que llevan transparencia dentro (grupos, mosaicos, Type3, imágenes con /SMask) se dibujan
//! otra vez sin ninguna opacidad (Renderer.shape_only) para conocer su forma.
//!
//! Grupos no aislados: el fondo inicial es lo que hay debajo del grupo. Con modo Normal en los
//! elementos el resultado es el mismo que aislado. Con otro modo (Ko.back) C_0 es ese fondo, píxel
//! a píxel, y as·Cs pasa a ser as·((1 - α0)·Cs + α0·B(c0, Cs)). Un grupo no aislado con mezclas
//! dentro de otro de knockout se funde solo con lo suyo, no con el fondo del de fuera.
//!
//! Rellenar y trazar a la vez (B, B*, b, b* y los modos de texto 2 y 6) con transparencia es también
//! un grupo de knockout no aislado con esos dos elementos (11.7.4.4): fillStroke y glyph.
const std = @import("std");
const interp = @import("interp.zig");
const canvas = @import("canvas.zig");
const raster = @import("raster.zig");
const geom = @import("geom.zig");
const parallel = @import("../parallel.zig");
const syn = @import("../syntax.zig");
const text = @import("text.zig");
const docm = @import("../doc.zig");
const Ctx = interp.Ctx;
const Pixmap = canvas.Pixmap;
const IRect = geom.IRect;
const Path = geom.Path;

/// Estado de un grupo de knockout mientras se dibuja su contenido (compartido con los formularios
/// sin grupo de dentro, cuyos elementos lo son también de este).
pub const Ko = struct {
    /// fondo inicial, uniforme y premultiplicado (0..255)
    bg: [4]f32 = .{ 0, 0, 0, 0 },
    /// fondo inicial por píxel de un grupo no aislado (en vez de `bg`); cubre el lienzo del grupo
    back: ?*const Pixmap = null,
    /// lienzos de paso, a cero entre elementos: el elemento opaco y su forma
    elem: ?Pixmap = null,
    shape: ?Pixmap = null,
    elem_dirty: []u8 = &.{},
    shape_dirty: []u8 = &.{},
    /// un solo operador (fillStroke): los lienzos de paso cubren solo la región del elemento
    tight: bool = false,

    pub fn deinit(ko: *Ko, gpa: std.mem.Allocator) void {
        if (ko.elem) |*p| p.deinit(gpa);
        if (ko.shape) |*p| p.deinit(gpa);
        if (ko.elem_dirty.len > 0) gpa.free(ko.elem_dirty);
        if (ko.shape_dirty.len > 0) gpa.free(ko.shape_dirty);
    }
};

/// ¿Es el formulario `d` un grupo de transparencia con /K true?
pub fn isKnockout(doc: *docm.Doc, d: syn.Dict) bool {
    const g = doc.getDictKey(d, "Group").getDict() orelse return false;
    return doc.getDictKey(g, "K").getBool() orelse false;
}

const What = union(enum) {
    op: u32,
    inline_image: struct { data: []const u8, lex: *syn.Lexer },
    glyph: Glyph,
    t3: T3Glyph,
};

const Glyph = struct { f: *text.Font, gid: u32, trm: geom.Matrix };
const T3Glyph = struct { f: *text.Font, code: u32, trm: geom.Matrix };

const K = Ctx.K;

/// Ejecuta el operador `k` en un grupo de knockout (c.ko != null).
pub fn op(c: *Ctx, k: u32) !void {
    c.r.first_clip.valid = false;
    if (c.ocHidden()) return c.opPlain(k);
    switch (k) {
        K("f"), K("F"), K("f*") => return element(c, .{ .op = k }, c.gs.ca, isTiling(c, &c.gs.fill), pathRegion(c, false)),
        K("S"), K("s") => return element(c, .{ .op = k }, c.gs.CA, isTiling(c, &c.gs.stroke), pathRegion(c, true)),
        K("B"), K("B*"), K("b"), K("b*") => {
            // relleno y trazo son dos elementos: el trazo quita el relleno que tapa
            const eo = k == K("B*") or k == K("b*");
            const close = k == K("b") or k == K("b*");
            const r = c.r;
            var keep = try clonePath(c);
            const pend = c.pending_clip;
            c.pending_clip = null;
            const e = op(c, if (eo) K("f*") else K("f"));
            r.path.deinit(r.gpa);
            r.path = keep;
            keep = .{};
            c.pending_clip = pend;
            try e;
            return op(c, if (close) K("s") else K("S"));
        },
        K("Tj"), K("TJ"), K("'"), K("\"") => return textOp(c, k),
        K("sh") => return element(c, .{ .op = k }, c.gs.ca, false, box(c)),
        K("Do") => {
            const nm = c.lastName() orelse return;
            const doc = c.r.doc;
            const s = switch (doc.resolve(c.resource("XObject", nm) orelse return)) {
                .stream => |s| s,
                else => return,
            };
            if (doc.getDictKey(s.dict, "Subtype").isName("Image")) {
                const unit = geom.Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
                const reg = if (c.gs.ctm.isFinite()) grow(c.gs.ctm.transformRect(unit), 3).intersect(box(c)) else box(c);
                return element(c, .{ .op = k }, c.gs.ca, s.dict.get("SMask") != null, reg);
            }
            if (doc.getDictKey(s.dict, "Group").getDict()) |g| {
                if (doc.getDictKey(g, "S").isName("Transparency")) {
                    const iso = doc.getDictKey(g, "I").getBool() orelse false;
                    return elementEx(c, .{ .op = k }, c.gs.ca, true, !iso, box(c));
                }
            }
            // formulario sin grupo: sus elementos son elementos de este grupo (drawForm pasa c.ko)
            return c.opPlain(k);
        },
        else => return c.opPlain(k),
    }
}

/// ¿Se nota si el relleno y el trazo de un mismo operador se pintan por separado? Un trazo opaco en
/// modo Normal ya tapa el relleno, y con /AIS true la opacidad es forma: no quita lo que no cubre.
/// (Un trazo con /CA 0 se deja sin efecto, como los demás lectores: al pie de la letra dejaría un hueco.)
pub inline fn oneObject(c: *const Ctx) bool {
    const gs = &c.gs;
    if (gs.CA >= 1 and gs.blend == .normal and !c.hasSmask()) return false;
    return gs.CA > 0 and c.ko == null and !c.r.shape_only and (gs.blend != .normal or !gs.ais);
}

/// B, B*, b o b* (`k`) como un solo objeto: donde se solapan solo se ve el trazo sobre el fondo.
pub fn fillStroke(c: *Ctx, k: u32) anyerror!void {
    const eo = k == K("B*") or k == K("b*");
    const close = k == K("b") or k == K("b*");
    return both(c, .{ .op = k }, .{ .op = if (eo) K("f*") else K("f") }, .{ .op = if (close) K("s") else K("S") }, pathRegion(c, true));
}

/// Lo mismo con un glifo en modo de texto 2 o 6 (el recorte del modo 6 va aparte, en text.show).
pub fn glyph(c: *Ctx, f: *text.Font, gid: u32, path: *const Path, m: geom.Matrix, trm: geom.Matrix) anyerror!void {
    const w = What{ .glyph = .{ .f = f, .gid = gid, .trm = trm } };
    return both(c, w, w, w, ptsRegion(c, path.pts.items, m, true));
}

/// `all` pinta los dos; `fill` y `stroke`, uno (los glifos lo saben por el modo de texto).
fn both(c: *Ctx, all: What, fill: What, stroke: What, region: IRect) anyerror!void {
    const r = c.r;
    // (nada que pintar: solo queda aplicar el recorte pendiente y acabar el path)
    if (region.isEmpty()) return if (all == .op) c.opPlain(K("n"));
    // se lee y se escribe el lienzo directamente: nada puede quedar aplazado
    try c.preDirect();
    c.recBad();
    c.dst.fbad = true;
    var ko = Ko{ .tight = true };
    defer ko.deinit(r.gpa);
    defer c.ko = null;
    const tr = c.gs.tr;
    defer c.gs.tr = tr;
    const tf = isTiling(c, &c.gs.fill);
    const ts = isTiling(c, &c.gs.stroke);
    if (c.gs.ca == c.gs.CA and !tf and !ts) {
        // la misma opacidad: los dos juntos, opacos, y se compone el resultado
        ko.back = c.dst;
        c.ko = &ko;
        return element(c, all, c.gs.ca, false, region);
    }
    // el relleno va directamente al lienzo; el trazo lo quita y vuelve al fondo de antes
    var back = try Pixmap.initUndef(r.gpa, region);
    defer back.deinit(r.gpa);
    const x0: usize = @intCast((region.x0 - c.dst.r.x0) * 4);
    var y = region.y0;
    while (y < region.y1) : (y += 1) @memcpy(back.row(y), c.dst.row(y)[x0..][0 .. region.w() * 4]);
    if (all == .op) {
        var keep = try clonePath(c);
        const pend = c.pending_clip;
        c.pending_clip = null;
        const e = exec(c, fill);
        r.path.deinit(r.gpa);
        r.path = keep;
        keep = .{};
        c.pending_clip = pend;
        try e;
    } else {
        c.gs.tr = 0;
        try exec(c, fill);
        c.gs.tr = 1;
    }
    try c.preDirect();
    ko.back = &back;
    c.ko = &ko;
    return element(c, stroke, c.gs.CA, ts, region);
}

/// Imagen en línea en un grupo de knockout.
pub fn inlineImage(c: *Ctx, data: []const u8, lex: *syn.Lexer) !void {
    c.r.first_clip.valid = false;
    return element(c, .{ .inline_image = .{ .data = data, .lex = lex } }, c.gs.ca, false, box(c));
}

/// Un glifo Type 3 individual dentro de un grupo de knockout (p. ej. /K true o /TK true).
pub fn type3Glyph(c: *Ctx, f: *text.Font, code: u32, trm: geom.Matrix) anyerror!void {
    // ISO 32000-1 §9.6.5: el CharProc hereda el estado gráfico (incluida su opacidad) y puede
    // cambiarlo con `gs` (p. ej. `/ca 1` dentro de un `/ca .5` exterior).
    return element(c, .{ .t3 = .{ .f = f, .code = code, .trm = trm } }, 1.0, true, box(c));
}

fn textOp(c: *Ctx, k: u32) !void {
    const f = c.gs.font orelse return c.opPlain(k);
    const w = What{ .op = k };
    // Cada glifo Type 3 es un elemento independiente en knockout (ISO 32000-1 §9.3.8 / §11.4.6):
    // text.show despacha cada código a través de `type3Glyph` mientras `c.ko != null`.
    if (f.kind == .type3) return c.opPlain(k);
    const tf = isTiling(c, &c.gs.fill);
    const ts = isTiling(c, &c.gs.stroke);
    switch (c.gs.tr) {
        0, 4 => return element(c, w, c.gs.ca, tf, box(c)),
        1, 5 => return element(c, w, c.gs.CA, ts, box(c)),
        2, 6 => {
            if (c.gs.ca == c.gs.CA and !tf and !ts) return element(c, w, c.gs.ca, false, box(c));
            const tr = c.gs.tr;
            defer c.gs.tr = tr;
            const t0 = c.t;
            c.gs.tr = if (tr == 6) 4 else 0;
            try element(c, w, c.gs.ca, tf, box(c));
            c.t = t0;
            c.gs.tr = 1;
            return element(c, w, c.gs.CA, ts, box(c));
        },
        else => return c.opPlain(k),
    }
}

fn box(c: *const Ctx) IRect {
    return c.gs.clip_box.intersect(c.dst.r);
}

fn grow(r: geom.Rect, by: f64) IRect {
    return IRect.fromRect(.{ .x0 = r.x0 - by, .y0 = r.y0 - by, .x1 = r.x1 + by, .y1 = r.y1 + by });
}

/// Región donde puede pintar el path en curso (con holgura).
fn pathRegion(c: *const Ctx, stroke: bool) IRect {
    return ptsRegion(c, c.r.path.pts.items, c.gs.ctm, stroke);
}

fn ptsRegion(c: *const Ctx, pts: []const [2]f64, m: geom.Matrix, stroke: bool) IRect {
    if (pts.len == 0 or !m.isFinite()) return box(c);
    var b = geom.Rect{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };
    for (pts) |q| {
        const p = m.apply(q[0], q[1]);
        if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return box(c);
        b.x0 = @min(b.x0, p[0]);
        b.y0 = @min(b.y0, p[1]);
        b.x1 = @max(b.x1, p[0]);
        b.y1 = @max(b.y1, p[1]);
    }
    var by: f64 = 3;
    if (stroke) by += c.strokeWidth() * c.gs.ctm.maxScale() * (if (c.gs.join == .miter) @max(1.5, c.gs.miter) else 1.5) + 2 * c.r.os;
    if (!std.math.isFinite(by)) return box(c);
    return grow(b, by).intersect(box(c));
}

fn isTiling(c: *Ctx, ps: *const interp.PaintState) bool {
    if (ps.cs.* != .pattern) return false;
    const doc = c.r.doc;
    const pd = doc.resolve(ps.pat).getDict() orelse return false;
    return doc.getInt(pd, "PatternType", 1) == 1;
}

fn clonePath(c: *Ctx) !Path {
    const gpa = c.r.gpa;
    var p = c.r.path;
    p.verbs = try c.r.path.verbs.clone(gpa);
    errdefer p.verbs.deinit(gpa);
    p.pts = try c.r.path.pts.clone(gpa);
    return p;
}

fn exec(c: *Ctx, w: What) anyerror!void {
    switch (w) {
        .op => |k| try c.opPlain(k),
        .inline_image => |i| try c.inlineImage(i.data, i.lex),
        .glyph => |g| try text.drawGlyph(c, g.f, g.gid, g.trm),
        .t3 => |g| try text.drawType3(c, g.f, g.code, g.trm),
    }
}

/// Pinta un elemento con opacidad constante `alpha`. `inner`: puede llevar transparencia propia
/// y hay que dibujar aparte su forma. `region`: dónde puede pintar.
fn element(c: *Ctx, w: What, alpha: f64, inner: bool, region: IRect) anyerror!void {
    return elementEx(c, w, alpha, inner, false, region);
}

fn elementEx(c: *Ctx, w: What, alpha: f64, inner: bool, non_iso_group: bool, region: IRect) anyerror!void {
    const r = c.r;
    const ko = c.ko.?;
    const gs = &c.gs;
    c.ko = null;
    defer c.ko = ko;
    // la fusión, si hay con qué, la hace Merge
    const blend = gs.blend;
    gs.blend = .normal;
    defer c.gs.blend = blend;
    // (con /AIS true, ca y la máscara son forma: as = fs)
    const mix = ko.back != null and blend != .normal;
    if (region.isEmpty() or r.shape_only or (!mix and !inner and (gs.ais or (alpha >= 1 and !c.hasSmask())))) return exec(c, w);

    const dst = c.dst;
    const er = if (ko.tight) region else dst.r;
    if (ko.elem == null) {
        ko.elem = try Pixmap.init(r.gpa, er);
        ko.elem_dirty = try r.gpa.alloc(u8, er.h());
        @memset(ko.elem_dirty, 0);
        ko.elem.?.dirty = ko.elem_dirty;
    }
    if (inner and ko.shape == null) {
        ko.shape = try Pixmap.init(r.gpa, er);
        ko.shape_dirty = try r.gpa.alloc(u8, er.h());
        @memset(ko.shape_dirty, 0);
        ko.shape.?.dirty = ko.shape_dirty;
    }
    const old = .{ .ca = gs.ca, .CA = gs.CA, .smask = gs.smask, .pend = gs.smask_pend };
    if (w != .t3 or !gs.ais) {
        gs.ca = 1;
        gs.CA = 1;
    }
    gs.smask = null;
    gs.smask_pend = null;
    if (inner) {
        // la forma primero: la segunda pasada deja el estado (recorte, matriz de texto) como toca
        var keep = clonePath(c) catch |e| {
            gs.ca = old.ca;
            gs.CA = old.CA;
            gs.smask = old.smask;
            gs.smask_pend = old.pend;
            return e;
        };
        const pend = c.pending_clip;
        const t0 = c.t;
        c.pending_clip = null;
        c.dst = &ko.shape.?;
        execShape(c, w);
        c.pending_clip = pend;
        c.t = t0;
        r.path.deinit(r.gpa);
        r.path = keep;
        keep = .{};
    }
    // ISO 32000-1 §11.4.6: un grupo hijo no aislado dentro de un grupo /K true toma como fondo
    // inicial el fondo inicial del grupo padre (`ko.back`), no lo ya pintado en el grupo padre.
    const from_back = non_iso_group and ko.back != null;
    if (from_back) {
        const b = ko.back.?;
        const bx0: usize = @intCast((region.x0 - b.r.x0) * 4);
        const ex0: usize = @intCast((region.x0 - ko.elem.?.r.x0) * 4);
        const wb = region.w() * 4;
        var y = region.y0;
        while (y < region.y1) : (y += 1) {
            @memcpy(ko.elem.?.row(y)[ex0..][0..wb], b.row(y)[bx0..][0..wb]);
        }
        // Con `from_back`, el grupo hijo se compone directamente sobre `ko.back` con el modo de
        // fusión externo `blend`, y `Merge` interpola con `o` entre `bv` y `ev` (ISO §11.4.6).
        c.gs.blend = blend;
    }
    c.dst = &ko.elem.?;
    if (w == .t3) {
        gs.ca = old.ca;
        gs.CA = old.CA;
    }
    const res = exec(c, w);
    c.gs.blend = .normal;
    c.dst = dst;
    c.gs.ca = old.ca;
    c.gs.CA = old.CA;
    c.gs.smask = old.smask;
    c.gs.smask_pend = old.pend;
    c.recBad();
    const job = Merge{
        .dst = dst,
        .elem = &ko.elem.?,
        .shape = if (inner) &ko.shape.? else null,
        .bg = ko.bg,
        .back = ko.back,
        .blend = blend,
        .alpha = @floatCast(alpha),
        .ais = c.gs.ais,
        .from_back = from_back,
        .smask = c.smaskFor(region),
        .reg = region,
    };
    const nb = (region.h() + Merge.BH - 1) / Merge.BH;
    if (region.area() > 32768 and parallel.threadCount() > 1) {
        parallel.forEach(nb, &job, Merge.band);
    } else for (0..nb) |i| job.band(i);
    return res;
}

/// Dibuja el elemento sin ninguna opacidad: el alfa que queda es su forma.
fn execShape(c: *Ctx, w: What) void {
    const r = c.r;
    // las cachés con dibujos hechos (grupos, celdas de mosaico) son de la versión con opacidad
    const old = .{ .gc = r.group_cache, .avg = r.tile_avg, .tex = r.tile_tex, .bytes = r.tile_tex_bytes };
    r.group_cache = false;
    r.tile_avg = .empty;
    r.tile_tex = .empty;
    r.tile_tex_bytes = 0;
    r.shape_only = true;
    exec(c, w) catch |e| interp.dbg("forma de un elemento: {s}", .{@errorName(e)});
    r.shape_only = false;
    r.tile_avg.deinit(r.gpa);
    r.freeTileTex();
    r.group_cache = old.gc;
    r.tile_avg = old.avg;
    r.tile_tex = old.tex;
    r.tile_tex_bytes = old.bytes;
}

const V4 = @Vector(4, f32);

const Merge = struct {
    dst: *Pixmap,
    elem: *Pixmap,
    shape: ?*Pixmap,
    bg: [4]f32,
    back: ?*const Pixmap,
    blend: canvas.Blend,
    alpha: f32,
    ais: bool,
    from_back: bool = false,
    smask: ?*const canvas.Mask,
    reg: IRect,

    const BH: usize = 16;

    inline fn blank(p: *const [64]u8) bool {
        return @reduce(.Or, @as(@Vector(8, u64), @bitCast(p.*))) == 0;
    }

    fn band(j: *const Merge, bi: usize) void {
        const y0 = j.reg.y0 + @as(i32, @intCast(bi * BH));
        const y1 = @min(j.reg.y1, y0 + @as(i32, @intCast(BH)));
        const off = @as(usize, @intCast(j.reg.x0 - j.dst.r.x0)) * 4;
        const eoff = @as(usize, @intCast(j.reg.x0 - j.elem.r.x0)) * 4;
        const n = j.reg.w();
        var bg: V4 = j.bg;
        var y = y0;
        while (y < y1) : (y += 1) {
            const eyi: usize = @intCast(y - j.elem.r.y0);
            if (j.elem.dirty) |ed| {
                const sd_zero = if (j.shape) |s| (if (s.dirty) |sd| sd[eyi] == 0 else false) else true;
                if (ed[eyi] == 0 and sd_zero) continue;
            }
            const er = j.elem.row(y)[eoff..][0 .. n * 4];
            const dr = j.dst.row(y)[off..][0 .. n * 4];
            const sr = if (j.shape) |s| s.row(y)[eoff..][0 .. n * 4] else er;
            const br: ?[]const u8 = if (j.back) |b| b.row(y)[@as(usize, @intCast(j.reg.x0 - b.r.x0)) * 4 ..][0 .. n * 4] else null;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                // lo que no toca el elemento (casi todo, si es pequeño o fino), de 16 en 16
                if (!j.from_back) {
                    while (i + 16 <= n and blank(er[i * 4 ..][0..64]) and (j.shape == null or blank(sr[i * 4 ..][0..64]))) i += 16;
                    if (i >= n) break;
                } else if (j.shape != null) {
                    while (i + 16 <= n and blank(sr[i * 4 ..][0..64])) i += 16;
                    if (i >= n) break;
                }
                const e = er[i * 4 ..][0..4];
                const sa = sr[i * 4 + 3];
                if (j.from_back) {
                    if (sa == 0) continue;
                    var o = j.alpha;
                    if (j.smask) |sm| o *= @as(f32, @floatFromInt(sm.at(j.reg.x0 + @as(i32, @intCast(i)), y))) * (1.0 / 255.0);
                    const fs = @min(1.0, @as(f32, @floatFromInt(sa)) * (1.0 / 255.0) * (if (j.ais) o else 1.0));
                    const ev: V4 = @floatFromInt(@as(@Vector(4, u8), e.*));
                    const bv: V4 = @floatFromInt(@as(@Vector(4, u8), br.?[i * 4 ..][0..4].*));
                    const d = dr[i * 4 ..][0..4];
                    const dv: V4 = @floatFromInt(@as(@Vector(4, u8), d.*));
                    // `ev` ya es el resultado compuesto del subgrupo no aislado sobre `bv` (fondo inicial).
                    const out = dv * @as(V4, @splat(1.0 - fs)) + bv * @as(V4, @splat(fs)) + (ev - bv) * @as(V4, @splat(o));
                    const cl = @max(@as(V4, @splat(0)), @min(out + @as(V4, @splat(0.5)), @as(V4, @splat(255))));
                    d.* = @as(@Vector(4, u8), @intFromFloat(cl));
                    continue;
                }
                if (sa == 0 and e[3] == 0) continue;
                var o = j.alpha;
                if (j.smask) |sm| o *= @as(f32, @floatFromInt(sm.at(j.reg.x0 + @as(i32, @intCast(i)), y))) * (1.0 / 255.0);
                var src = @as(V4, @floatFromInt(@as(@Vector(4, u8), e.*))) * @as(V4, @splat(o));
                const as = src[3] * (1.0 / 255.0);
                const fs = @min(1, @max(as, @as(f32, @floatFromInt(sa)) * (1.0 / 255.0) * (if (j.ais) o else 1)));
                if (br) |b| {
                    bg = @floatFromInt(@as(@Vector(4, u8), b[i * 4 ..][0..4].*));
                    if (j.blend != .normal and as > 0 and bg[3] > 0) {
                        const a0 = bg[3] * (1.0 / 255.0);
                        var c0: [3]f32 = undefined;
                        var cs: [3]f32 = undefined;
                        for (0..3) |q| {
                            c0[q] = @min(1, bg[q] / bg[3]);
                            cs[q] = @min(1, src[q] / src[3]);
                        }
                        const m = canvas.blendColor(j.blend, c0, cs);
                        src = src * @as(V4, @splat(1 - a0)) + V4{ m[0], m[1], m[2], 1 } * @as(V4, @splat(a0 * src[3]));
                    }
                }
                const d = dr[i * 4 ..][0..4];
                const dv: V4 = @floatFromInt(@as(@Vector(4, u8), d.*));
                const out = dv * @as(V4, @splat(1 - fs)) + src + bg * @as(V4, @splat(fs - as));
                const cl = @max(@as(V4, @splat(0)), @min(out + @as(V4, @splat(0.5)), @as(V4, @splat(255))));
                d.* = @as(@Vector(4, u8), @intFromFloat(cl));
            }
            @memset(er, 0);
            if (j.elem.dirty) |ed| ed[eyi] = 0;
            if (j.shape) |s| {
                @memset(sr, 0);
                if (s.dirty) |sd| sd[eyi] = 0;
            }
        }
    }
};
