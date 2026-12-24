//! Patrones de mosaico (PatternType 1).
//!
//! Ruta general: se dibuja un periodo del patrón en una textura alineada con el espacio del
//! patrón, a la resolución del dispositivo, y se muestrea con repetición.
const std = @import("std");
const syn = @import("../syntax.zig");
const geom = @import("geom.zig");
const canvas = @import("canvas.zig");
const interp = @import("interp.zig");

const Obj = syn.Obj;
const Dict = syn.Dict;
const Matrix = geom.Matrix;
const Rect = geom.Rect;
const IRect = geom.IRect;
const Pixmap = canvas.Pixmap;
const Allocator = std.mem.Allocator;

pub const Tiling = struct {
    bbox: Rect,
    xstep: f64,
    ystep: f64,
    colored: bool,
    res: Dict,
    content: []const u8,

    pub fn load(r: *interp.Renderer, o: Obj) !*Tiling {
        const doc = r.doc;
        const so = doc.resolve(o);
        const s = switch (so) {
            .stream => |s| s,
            else => return error.Bad,
        };
        const d = s.dict;
        const t = try r.arena().create(Tiling);
        t.* = .{
            .bbox = interp.Ctx.readRect(doc, d.get("BBox") orelse return error.Bad) orelse return error.Bad,
            .xstep = doc.getNum(d, "XStep", 0),
            .ystep = doc.getNum(d, "YStep", 0),
            .colored = doc.getInt(d, "PaintType", 1) != 2,
            .res = if (d.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse .{}) else .{},
            .content = r.getContent(s),
        };
        if (t.xstep == 0 or t.ystep == 0 or !std.math.isFinite(t.xstep) or !std.math.isFinite(t.ystep)) return error.Bad;
        return t;
    }

    /// A cuántas copias de distancia, en cada eje, puede llegar al periodo lo de una celda (una /BBox
    /// mayor que el paso). Con celdas tan solapadas que serían más de MAX_REACH, solo las cercanas.
    pub fn reach(t: *const Tiling) [2]i64 {
        const nx = @max(1, @ceil((t.bbox.x1 - t.bbox.x0) / @abs(t.xstep)) + 1);
        const ny = @max(1, @ceil((t.bbox.y1 - t.bbox.y0) / @abs(t.ystep)) + 1);
        if (nx * ny <= MAX_REACH) return .{ @intFromFloat(nx), @intFromFloat(ny) };
        return .{ @intFromFloat(@min(nx, 8)), @intFromFloat(@min(ny, 8)) };
    }
};

/// Clave de la caché de texturas de celda: el contenido de la textura solo depende del patrón,
/// de su tamaño en píxeles y del modo de dibujo.
pub const TexKey = struct { tl: usize, tw: u32, th: u32, ss: u32, avg: bool };

/// Copias que como mucho se dibujan en un periodo.
const MAX_REACH: f64 = 2048;

pub const Inst = struct {
    pix: *const Pixmap,
    owned: ?*Pixmap = null,
    map: Matrix, // dispositivo -> píxeles de la textura (sin envolver)
    tw: f64,
    th: f64,
    under: ?[3]f32,

    pub fn init(c: *interp.Ctx, tl: *const Tiling, m: Matrix, under: ?[3]f32) !Inst {
        const r = c.r;
        if (r.depth > 40) return error.TooDeep;
        const ax = @abs(tl.xstep);
        const ay = @abs(tl.ystep);
        // escala del dispositivo a lo largo de cada eje del patrón
        const vx = m.applyVec(ax, 0);
        const vy = m.applyVec(0, ay);
        const lx = @sqrt(vx[0] * vx[0] + vx[1] * vx[1]);
        const ly = @sqrt(vy[0] * vy[0] + vy[1] * vy[1]);
        if (!(lx > 0 and ly > 0) or !std.math.isFinite(lx) or !std.math.isFinite(ly)) return error.Bad;
        const tw = std.math.clamp(@ceil(lx), 1, 1024);
        const th = std.math.clamp(@ceil(ly), 1, 1024);
        const sx = tw / ax;
        const sy = th / ay;
        const ox = tl.bbox.x0;
        const oy = tl.bbox.y0;
        const to_tex = Matrix.translate(-ox, -oy).mul(Matrix.scaling(sx, sy));
        const inv = m.invert() orelse return error.Bad;
        const map = inv.mul(to_tex);
        const und: ?[3]f32 = if (tl.colored) null else (under orelse .{ 0, 0, 0 });
        const key = TexKey{ .tl = @intFromPtr(tl), .tw = @intFromFloat(tw), .th = @intFromFloat(th), .ss = @intFromFloat(@min(r.ss, 64)), .avg = r.avg_all };
        if (r.tile_tex.get(key)) |p| return .{ .pix = p, .map = map, .tw = tw, .th = th, .under = und };
        const pix = try r.gpa.create(Pixmap);
        errdefer r.gpa.destroy(pix);
        pix.* = try Pixmap.init(r.gpa, .{ .x1 = @intFromFloat(tw), .y1 = @intFromFloat(th) });
        errdefer pix.deinit(r.gpa);
        // copias vecinas que caen en el periodo
        const nx, const ny = tl.reach();
        r.depth += 1;
        defer r.depth -= 1;
        var j: i64 = -ny;
        while (j <= ny) : (j += 1) {
            var i: i64 = -nx;
            while (i <= nx) : (i += 1) {
                const off = Matrix.translate(@as(f64, @floatFromInt(i)) * tl.xstep, @as(f64, @floatFromInt(j)) * tl.ystep);
                const ctm = off.mul(to_tex);
                // ¿la copia toca el periodo?
                const br = ctm.transformRect(tl.bbox);
                if (br.x1 <= 0 or br.y1 <= 0 or br.x0 >= tw or br.y0 >= th) continue;
                var sub = interp.Ctx.init(r, pix, tl.res, ctm);
                defer sub.finish();
                sub.gs.clip_box = pix.r;
                try sub.clipRect(tl.bbox);
                try sub.runCached(tl.content);
            }
        }
        // a la caché, si no es enorme
        if (r.tile_tex_bytes + pix.data.len <= (256 << 20)) {
            if (r.tile_tex.put(r.gpa, key, pix)) |_| {
                r.tile_tex_bytes += pix.data.len;
                return .{ .pix = pix, .map = map, .tw = tw, .th = th, .under = und };
            } else |_| {}
        }
        return .{ .pix = pix, .owned = pix, .map = map, .tw = tw, .th = th, .under = und };
    }

    pub fn deinit(inst: *Inst, gpa: Allocator) void {
        if (inst.owned) |p| {
            p.deinit(gpa);
            gpa.destroy(p);
        }
    }

    pub fn shader(inst: *const Inst) canvas.Shader {
        return .{ .ctx = inst, .rowFn = rowThunk };
    }

    fn rowThunk(ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void {
        const inst: *const Inst = @ptrCast(@alignCast(ctx));
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const p = inst.map.apply(px, py);
            const s = sampleWrap(inst.pix, p[0], p[1]);
            if (s[3] <= 0) {
                o.* = .{ 0, 0, 0, 0 };
                continue;
            }
            if (inst.under) |u| {
                o.* = .{ u[0], u[1], u[2], s[3] };
            } else {
                const k = 1 / s[3];
                o.* = .{ s[0] * k, s[1] * k, s[2] * k, s[3] };
            }
        }
    }
};

/// Muestra bilineal con repetición (premultiplicada, 0..1).
fn sampleWrap(p: *const Pixmap, x: f64, y: f64) [4]f32 {
    const w: i64 = @intCast(p.r.w());
    const h: i64 = @intCast(p.r.h());
    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return .{ 0, 0, 0, 0 };
    const fx = @mod(x - 0.5, wf);
    const fy = @mod(y - 0.5, hf);
    const x0f = @floor(fx);
    const y0f = @floor(fy);
    const tx: f32 = @floatCast(fx - x0f);
    const ty: f32 = @floatCast(fy - y0f);
    const x0: i64 = @intFromFloat(x0f);
    const y0: i64 = @intFromFloat(y0f);
    var acc = [4]f32{ 0, 0, 0, 0 };
    const ws = [2]f32{ 1 - tx, tx };
    const hs = [2]f32{ 1 - ty, ty };
    for (0..2) |j| {
        const yy: usize = @intCast(@mod(y0 + @as(i64, @intCast(j)), h));
        for (0..2) |i| {
            const xx: usize = @intCast(@mod(x0 + @as(i64, @intCast(i)), w));
            const wt = ws[i] * hs[j] * (1.0 / 255.0);
            const px = p.data[(yy * @as(usize, @intCast(w)) + xx) * 4 ..][0..4];
            inline for (0..4) |k| acc[k] += @as(f32, @floatFromInt(px[k])) * wt;
        }
    }
    return acc;
}
