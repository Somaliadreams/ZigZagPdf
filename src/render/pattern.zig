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
        if (nx >= ny) {
            const ny_c = @min(ny, 32);
            const nx_c = @min(nx, @max(8, @floor(MAX_REACH / ny_c)));
            return .{ @intFromFloat(nx_c), @intFromFloat(ny_c) };
        }
        const nx_c = @min(nx, 32);
        const ny_c = @min(ny, @max(8, @floor(MAX_REACH / nx_c)));
        return .{ @intFromFloat(nx_c), @intFromFloat(ny_c) };
    }
};

/// Clave de la caché de texturas de celda: el contenido de la textura solo depende del patrón,
/// de su tamaño en píxeles y del modo de dibujo.
pub const TexKey = struct { tl: usize, tw: u32, th: u32, ss: u32, avg: bool, alpha_only: bool };

/// Copias que como mucho se dibujan en un periodo sin plegado de celda única.
const MAX_REACH: f64 = 16_384;

pub const Inst = struct {
    pix: *const Pixmap,
    owned: ?*Pixmap = null,
    map: Matrix, // dispositivo -> píxeles de la textura (sin envolver)
    tw: f64,
    th: f64,
    under: ?[3]f32,

    pub fn init(c: *interp.Ctx, tl: *const Tiling, m: Matrix, under: ?[3]f32) !Inst {
        const r = c.r;
        if (r.depth > 256) return error.TooDeep;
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
        const key = TexKey{ .tl = @intFromPtr(tl), .tw = @intFromFloat(tw), .th = @intFromFloat(th), .ss = @intFromFloat(@min(r.ss, 64)), .avg = r.avg_all, .alpha_only = r.alpha_only };
        if (r.tile_tex.get(key)) |p| return .{ .pix = p, .map = map, .tw = tw, .th = th, .under = und };
        if (r.patterns_left == 0) return error.TooDeep;
        r.patterns_left -= 1;
        const tw_i: i64 = @intFromFloat(tw);
        const th_i: i64 = @intFromFloat(th);
        const pix = try r.gpa.create(Pixmap);
        errdefer r.gpa.destroy(pix);
        pix.* = try Pixmap.init(r.gpa, .{ .x1 = @intCast(tw_i), .y1 = @intCast(th_i) });
        errdefer pix.deinit(r.gpa);
        r.depth += 1;
        defer r.depth -= 1;
        const bw_u = tl.bbox.x1 - tl.bbox.x0;
        const bh_u = tl.bbox.y1 - tl.bbox.y0;
        const cell_wf = @ceil(@max(0.0, bw_u) * sx);
        const cell_hf = @ceil(@max(0.0, bh_u) * sy);
        const span_x: i64 = if (std.math.isFinite(bw_u) and bw_u > 0) @intFromFloat(@min(@ceil(bw_u / ax), 1e7)) else 1;
        const span_y: i64 = if (std.math.isFinite(bh_u) and bh_u > 0) @intFromFloat(@min(@ceil(bh_u / ay), 1e7)) else 1;
        const ix0: i64 = if (tl.xstep > 0) -(span_x - 1) else 0;
        const ix1: i64 = if (tl.xstep > 0) 0 else (span_x - 1);
        const jy0: i64 = if (tl.ystep > 0) -(span_y - 1) else 0;
        const jy1: i64 = if (tl.ystep > 0) 0 else (span_y - 1);
        const n_ex = @as(u128, @intCast(@max(0, ix1 - ix0 + 1))) * @as(u128, @intCast(@max(0, jy1 - jy0 + 1)));
        // Si hay muchas copias solapadas (> 16) de la misma celda y la celda cabe en memoria sin
        // modos de mezcla internos, renderizar la copia (0, 0) una sola vez y plegar todos los
        // bloques (tw × th) en orden ascendente (j, i) es exacto y O(área_celda).
        if (n_ex > 16 and std.math.isFinite(cell_wf) and std.math.isFinite(cell_hf) and
            cell_wf >= 1 and cell_hf >= 1 and cell_wf <= 4096 and cell_hf <= 4096 and
            cell_wf * cell_hf <= @as(f64, 16 << 20) and !interp.Ctx.resMayHaveBlend(r, tl.res))
        {
            const cw: i32 = @intFromFloat(cell_wf);
            const ch: i32 = @intFromFloat(cell_hf);
            var cell_pix = try Pixmap.init(r.gpa, .{ .x1 = cw, .y1 = ch });
            defer cell_pix.deinit(r.gpa);
            const sub = try r.gpa.create(interp.Ctx);
            defer r.gpa.destroy(sub);
            sub.* = interp.Ctx.init(r, &cell_pix, tl.res, to_tex);
            defer sub.finish();
            sub.gs.clip_box = cell_pix.r;
            try sub.clipRect(tl.bbox);
            try sub.runCached(tl.content);
            try sub.onionEnd();
            sub.flushSplats();
            const sx_sign: i64 = if (tl.xstep > 0) 1 else -1;
            const sy_sign: i64 = if (tl.ystep > 0) 1 else -1;
            const tw_u: usize = @intCast(tw_i);
            const cw_u: usize = @intCast(cw);
            var j: i64 = jy0;
            while (j <= jy1) : (j += 1) {
                const off_y = -j * sy_sign * th_i;
                if (off_y >= ch or off_y + th_i <= 0) continue;
                const dy0: usize = @intCast(@max(@as(i64, 0), -off_y));
                const dy1: usize = @intCast(@min(th_i, ch - off_y));
                var i: i64 = ix0;
                while (i <= ix1) : (i += 1) {
                    const off_x = -i * sx_sign * tw_i;
                    if (off_x >= cw or off_x + tw_i <= 0) continue;
                    const dx0: usize = @intCast(@max(@as(i64, 0), -off_x));
                    const dx1: usize = @intCast(@min(tw_i, cw - off_x));
                    var dy = dy0;
                    while (dy < dy1) : (dy += 1) {
                        const sy_u: usize = @intCast(@as(i64, @intCast(dy)) + off_y);
                        const srow = cell_pix.data[sy_u * cw_u * 4 ..];
                        const drow = pix.data[dy * tw_u * 4 ..];
                        var dx = dx0;
                        while (dx < dx1) : (dx += 1) {
                            const sx_u: usize = @intCast(@as(i64, @intCast(dx)) + off_x);
                            const sp = srow[sx_u * 4 ..][0..4];
                            const sa: u32 = sp[3];
                            if (sa == 0) continue;
                            const dp = drow[dx * 4 ..][0..4];
                            if (sa == 255) {
                                dp.* = sp.*;
                            } else {
                                const inv_a = 255 - sa;
                                inline for (0..4) |q| {
                                    dp[q] = @intCast(@min(255, @as(u32, sp[q]) + (@as(u32, dp[q]) * inv_a + 127) / 255));
                                }
                            }
                        }
                    }
                }
            }
        } else {
            // copias vecinas que caen en el periodo (rango exacto de un lado acotado por reach)
            const nx, const ny = tl.reach();
            const ii0 = @max(ix0, -nx);
            const ii1 = @min(ix1, nx);
            const jj0 = @max(jy0, -ny);
            const jj1 = @min(jy1, ny);
            var j: i64 = jj0;
            while (j <= jj1) : (j += 1) {
                var i: i64 = ii0;
                while (i <= ii1) : (i += 1) {
                    const off = Matrix.translate(@as(f64, @floatFromInt(i)) * tl.xstep, @as(f64, @floatFromInt(j)) * tl.ystep);
                    const ctm = off.mul(to_tex);
                    // ¿la copia toca el periodo?
                    const br = ctm.transformRect(tl.bbox);
                    if (br.x1 <= 0 or br.y1 <= 0 or br.x0 >= tw or br.y0 >= th) continue;
                    const sub = try r.gpa.create(interp.Ctx);
                    defer r.gpa.destroy(sub);
                    sub.* = interp.Ctx.init(r, pix, tl.res, ctm);
                    defer sub.finish();
                    sub.gs.clip_box = pix.r;
                    try sub.clipRect(tl.bbox);
                    try sub.runCached(tl.content);
                    try sub.onionEnd();
                    sub.flushSplats();
                }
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
        const V = @Vector(4, f32);
        const inst: *const Inst = @ptrCast(@alignCast(ctx));
        const pix = inst.pix;
        const w = pix.r.w();
        const h = pix.r.h();
        if (w == 0 or h == 0) {
            @memset(out, .{ 0, 0, 0, 0 });
            return;
        }
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        const px0 = @as(f64, @floatFromInt(x0)) + 0.5;
        const p0 = inst.map.apply(px0, py);
        if (!std.math.isFinite(p0[0]) or !std.math.isFinite(p0[1]) or !std.math.isFinite(inst.map.a) or !std.math.isFinite(inst.map.b)) {
            @memset(out, .{ 0, 0, 0, 0 });
            return;
        }
        const inv255: V = @splat(1.0 / 255.0);
        const stride = w * 4;
        const dx = inst.map.a;
        const dy = inst.map.b;
        const W = struct {
            inline fn wrap(v: f64, lim: f64) f64 {
                var r_ = @mod(v, lim);
                if (!(r_ >= 0 and r_ < lim)) r_ = 0;
                return r_;
            }
            inline fn step(v: f64, s: f64, lim: f64) f64 {
                var r_ = v + s;
                if (r_ >= lim) r_ -= lim;
                if (!(r_ >= 0 and r_ < lim)) r_ = 0;
                return r_;
            }
        };
        const fx_step = W.wrap(dx, wf);
        var fx = W.wrap(p0[0] - 0.5, wf);
        // Vía rápida alineada con el eje (dy == 0): y0, y1 y filas de textura fijas en toda la fila
        if (dy == 0) {
            const fy = W.wrap(p0[1] - 0.5, hf);
            const y0f = @floor(fy);
            const ty: f32 = @floatCast(fy - y0f);
            const omy: V = @splat(1.0 - ty);
            const vty: V = @splat(ty);
            const y0: usize = @min(h - 1, @as(usize, @intFromFloat(y0f)));
            const y1: usize = if (y0 + 1 >= h) 0 else y0 + 1;
            const row0 = pix.data[y0 * stride ..][0..stride];
            const row1 = pix.data[y1 * stride ..][0..stride];
            // Camino rápido 1:1 alineado con la rejilla de texeles (p. ej. patrones de página entera)
            if (ty < 1e-4 and @abs(dx - 1.0) * @as(f64, @floatFromInt(out.len)) < 1e-3 and @abs(fx - @round(fx)) < 1e-4) {
                var xi: usize = @as(usize, @intFromFloat(@round(fx))) % w;
                for (out) |*o| {
                    const sp = row0[xi * 4 ..][0..4];
                    xi += 1;
                    if (xi >= w) xi = 0;
                    const a_u = sp[3];
                    if (a_u == 0) {
                        o.* = .{ 0, 0, 0, 0 };
                    } else if (inst.under) |u| {
                        o.* = .{ u[0], u[1], u[2], @as(f32, @floatFromInt(a_u)) * (1.0 / 255.0) };
                    } else if (a_u == 255) {
                        o.* = .{
                            @as(f32, @floatFromInt(sp[0])) * (1.0 / 255.0),
                            @as(f32, @floatFromInt(sp[1])) * (1.0 / 255.0),
                            @as(f32, @floatFromInt(sp[2])) * (1.0 / 255.0),
                            1.0,
                        };
                    } else {
                        const a = @as(f32, @floatFromInt(a_u)) * (1.0 / 255.0);
                        const k = 1.0 / @as(f32, @floatFromInt(a_u));
                        o.* = .{
                            @min(1.0, @as(f32, @floatFromInt(sp[0])) * k),
                            @min(1.0, @as(f32, @floatFromInt(sp[1])) * k),
                            @min(1.0, @as(f32, @floatFromInt(sp[2])) * k),
                            a,
                        };
                    }
                }
                return;
            }
            for (out) |*o| {
                const x0f = @floor(fx);
                const tx: f32 = @floatCast(fx - x0f);
                const xi0: usize = @min(w - 1, @as(usize, @intFromFloat(x0f)));
                const xi1: usize = if (xi0 + 1 >= w) 0 else xi0 + 1;
                fx = W.step(fx, fx_step, wf);
                const p00: V = @floatFromInt(@as(@Vector(4, u8), row0[xi0 * 4 ..][0..4].*));
                const p10: V = @floatFromInt(@as(@Vector(4, u8), row0[xi1 * 4 ..][0..4].*));
                const p01: V = @floatFromInt(@as(@Vector(4, u8), row1[xi0 * 4 ..][0..4].*));
                const p11: V = @floatFromInt(@as(@Vector(4, u8), row1[xi1 * 4 ..][0..4].*));
                const top = p00 * @as(V, @splat(1.0 - tx)) + p10 * @as(V, @splat(tx));
                const bot = p01 * @as(V, @splat(1.0 - tx)) + p11 * @as(V, @splat(tx));
                const s = (top * omy + bot * vty) * inv255;
                if (s[3] <= 0) {
                    o.* = .{ 0, 0, 0, 0 };
                } else if (inst.under) |u| {
                    o.* = .{ u[0], u[1], u[2], s[3] };
                } else if (s[3] >= 1.0) {
                    o.* = .{ @min(1.0, s[0]), @min(1.0, s[1]), @min(1.0, s[2]), 1.0 };
                } else {
                    const k = 1.0 / s[3];
                    o.* = .{ s[0] * k, s[1] * k, s[2] * k, s[3] };
                }
            }
            return;
        }
        // General (con giro/inclinación): paso incremental en [0, wf) × [0, hf) sin fmod ni @mod por píxel
        const fy_step = W.wrap(dy, hf);
        var fy = W.wrap(p0[1] - 0.5, hf);
        for (out) |*o| {
            const x0f = @floor(fx);
            const y0f = @floor(fy);
            const tx: f32 = @floatCast(fx - x0f);
            const ty: f32 = @floatCast(fy - y0f);
            const xi0: usize = @min(w - 1, @as(usize, @intFromFloat(x0f)));
            const yi0: usize = @min(h - 1, @as(usize, @intFromFloat(y0f)));
            const xi1: usize = if (xi0 + 1 >= w) 0 else xi0 + 1;
            const yi1: usize = if (yi0 + 1 >= h) 0 else yi0 + 1;
            fx = W.step(fx, fx_step, wf);
            fy = W.step(fy, fy_step, hf);
            const r0 = yi0 * stride;
            const r1 = yi1 * stride;
            const p00: V = @floatFromInt(@as(@Vector(4, u8), pix.data[r0 + xi0 * 4 ..][0..4].*));
            const p10: V = @floatFromInt(@as(@Vector(4, u8), pix.data[r0 + xi1 * 4 ..][0..4].*));
            const p01: V = @floatFromInt(@as(@Vector(4, u8), pix.data[r1 + xi0 * 4 ..][0..4].*));
            const p11: V = @floatFromInt(@as(@Vector(4, u8), pix.data[r1 + xi1 * 4 ..][0..4].*));
            const top = p00 * @as(V, @splat(1.0 - tx)) + p10 * @as(V, @splat(tx));
            const bot = p01 * @as(V, @splat(1.0 - tx)) + p11 * @as(V, @splat(tx));
            const s = (top * @as(V, @splat(1.0 - ty)) + bot * @as(V, @splat(ty))) * inv255;
            if (s[3] <= 0) {
                o.* = .{ 0, 0, 0, 0 };
            } else if (inst.under) |u| {
                o.* = .{ u[0], u[1], u[2], s[3] };
            } else if (s[3] >= 1.0) {
                o.* = .{ @min(1.0, s[0]), @min(1.0, s[1]), @min(1.0, s[2]), 1.0 };
            } else {
                const k = 1.0 / s[3];
                o.* = .{ s[0] * k, s[1] * k, s[2] * k, s[3] };
            }
        }
    }
};
