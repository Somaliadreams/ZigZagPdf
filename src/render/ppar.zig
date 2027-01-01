//! Contenidos enormes de operadores sencillos (abismo: millones de polígonos y textos por debajo
//! del píxel), interpretados por trozos en paralelo con el mismo resultado que en serie.
//!
//! Cada ventana de tokens (las listas de lexWindowPar) se parte en trozos que empiezan justo
//! después de un operador de pintado o de un ET (path vacío, fuera de BT). Por trozo:
//!   1. (en paralelo) un resumen de los operadores de estado: los últimos de cada grupo
//!      (color de relleno y de trazo, fuente, grosor, parámetros de texto...);
//!   2. (hilo principal) el estado al empezar cada trozo, aplicando al del anterior su resumen;
//!   3. (en paralelo) cada trozo se ejecuta con ese estado en un intérprete reducido que solo
//!      sabe hacer lo que no toca el lienzo ni nada compartido: construir paths, cambiar el
//!      estado y poner tinta en la cola de splats (polígonos y textos diminutos). Ante cualquier
//!      otra cosa se para;
//!   4. (hilo principal, en orden) se comprueba que el estado real al empezar el trozo es el
//!      previsto (si no, el trozo se ejecuta en serie), se pasa su tinta a la cola tal cual la
//!      habría puesto el intérprete y se sigue en serie desde donde se paró.
//! El primer trozo lo ejecuta el hilo principal mientras tanto, como siempre.
//! Las cuentas de cada operador son las mismas funciones que usa el intérprete (tinyPoly,
//! tinyText, splatGeom, splatAlphas), así que la tinta es la misma bit a bit.
const std = @import("std");
const interp = @import("interp.zig");
const text = @import("text.zig");
const color = @import("color.zig");
const geom = @import("geom.zig");
const syn = @import("../syntax.zig");
const parallel = @import("../parallel.zig");
const bigpath = @import("bigpath.zig");
const canvas = @import("canvas.zig");
const recs = @import("recs.zig");

const Allocator = std.mem.Allocator;
const Tok = interp.Tok;
const Ctx = interp.Ctx;
const GState = interp.GState;
const Matrix = geom.Matrix;
const Path = geom.Path;
const Obj = syn.Obj;
const TextObj = @FieldType(Ctx, "t");

/// Trozos como máximo por ventana.
const MAXC = 16;
/// Tokens como mínimo en la ventana para repartirla.
const MIN_TOKS: usize = 1024;
inline fn noppar() bool {
    return interp.env_noppar;
}

fn K(comptime s: []const u8) u32 {
    var k: u32 = s.len;
    for (s, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
    return k;
}

/// Clave (que no es de ningún operador) de una racha de trazado del lector.
const K_RUN: u32 = 0xFFFF_FFFF;

/// Posición en la secuencia de listas: lista y token.
const Pos = struct { l: u32, i: u32 };

/// Trozo: de `a` (incluida) a `b` (excluida) en las listas de la ventana.
const Range = struct { a: Pos, b: Pos };

/// Operador de estado con sus operandos (copiados).
const Rec = struct {
    k: u32,
    n: u8,
    ops: [6]Tok,
};

const Group = enum(u8) { lw, cap, join, miter, tc, tw, th, tl, rise, tr, font };
const NG = @typeInfo(Group).@"enum".fields.len;
const SEQ_MAX = 6;
const NAMES_MAX = 8;

/// Resumen de los operadores de estado de un trozo.
const Sum = struct {
    /// algo que no se sabe resumir (q, Q, cm, gs, recortes, XObjects...): lo que sigue, en serie
    opaque_: bool = false,
    /// relleno y trazo: el último operador que fija el espacio y los que lo siguen
    fill: [SEQ_MAX]Rec = undefined,
    nfill: u8 = 0,
    stroke: [SEQ_MAX]Rec = undefined,
    nstroke: u8 = 0,
    last: [NG]?Rec = [_]?Rec{null} ** NG,
    /// nombres de fuente (Tf) que aparecen
    names: [NAMES_MAX][]const u8 = undefined,
    nnames: u8 = 0,

    fn addName(s: *Sum, nm: []const u8) void {
        for (s.names[0..s.nnames]) |x| if (std.mem.eql(u8, x, nm)) return;
        if (s.nnames < NAMES_MAX) {
            s.names[s.nnames] = nm;
            s.nnames += 1;
        }
    }
};

/// Resultado de un Tf ya resuelto en el hilo principal.
const FontMemo = struct { name: []const u8, found: bool, font: ?*text.Font };

const Ent = interp.Splat;

/// Lo que comparten los trozos de una ventana (solo lectura mientras trabajan).
const Env = struct {
    data: []const u8,
    lists: []const []const Tok,
    dst_r: geom.IRect,
    memo: []const FontMemo,
    clip_mask: ?*const canvas.Mask = null,
};

/// Intérprete reducido de un trozo.
const W = struct {
    gs: GState,
    t: TextObj = .{},
    t_known: bool = false,
    path: Path = .{},
    out: std.ArrayList(Ent) = .empty,
    cols: std.ArrayList([3]f32) = .empty,
    gpa: Allocator,
    env: *const Env,
    /// entrada de `out` desde la que hay puntos de trazo (van con más precisión)
    first_dot: ?usize = null,
    // Estado inicial solo supuesto (Spec): qué se ha fijado aquí y qué se ha usado del supuesto.
    // Los colores de relleno y trazo heredados llevan su propia entrada en `cols` para parchearlos
    // en `adopt` si el color real difería del supuesto.
    fill_set: bool = true,
    stroke_set: bool = true,
    font_set: bool = true,
    font_read: bool = false,
    inh_fill: ?u32 = null,
    inh_stroke: ?u32 = null,
    // Contenido marcado, respecto al de partida: niveles cerrados de los que había y abiertos aquí.
    mc_drop: u32 = 0,
    mc_rise: u32 = 0,

    fn num(o: Tok) ?f64 {
        if (o.kind != .num) return null;
        return @bitCast(o.val);
    }

    fn nums(comptime n: usize, ops: []const Tok) ?[n]f64 {
        if (ops.len != n) return null;
        var v: [n]f64 = undefined;
        inline for (0..n) |i| v[i] = num(ops[i]) orelse return null;
        return v;
    }

    fn rawName(w: *const W, o: Tok) ?[]const u8 {
        if (o.kind != .name) return null;
        return w.env.data[@intCast(o.val)..][0..o.len];
    }

    fn memoFont(w: *const W, raw: []const u8) ?*const FontMemo {
        for (w.env.memo) |*m| if (std.mem.eql(u8, m.name, raw)) return m;
        return null;
    }

    fn textMove(w: *W, tx: f64, ty: f64) void {
        w.t.tlm = Matrix.translate(tx, ty).mul(w.t.tlm);
        w.t.tm = w.t.tlm;
    }

    const ColorKind = enum { solid, inh_fill, inh_stroke };

    /// Color para la entrada siguiente (los heredados van en ranuras dedicadas sin mezclarse).
    inline fn color3(w: *W, rgb: [3]f32, kind: ColorKind) !u32 {
        switch (kind) {
            .inh_fill => {
                if (w.inh_fill) |idx| return idx;
                const idx: u32 = @intCast(w.cols.items.len);
                try w.cols.append(w.gpa, rgb);
                w.inh_fill = idx;
                return idx;
            },
            .inh_stroke => {
                if (w.inh_stroke) |idx| return idx;
                const idx: u32 = @intCast(w.cols.items.len);
                try w.cols.append(w.gpa, rgb);
                w.inh_stroke = idx;
                return idx;
            },
            .solid => {
                const n = w.cols.items.len;
                const last_inh = n > 0 and ((if (w.inh_fill) |i| i == n - 1 else false) or (if (w.inh_stroke) |i| i == n - 1 else false));
                if (n == 0 or last_inh or !std.mem.eql(f32, &w.cols.items[n - 1], &rgb)) {
                    try w.cols.append(w.gpa, rgb);
                    return @intCast(n);
                }
                return @intCast(n - 1);
            },
        }
    }

    fn emitPoly(w: *W, x: f64, y: f64, area: f64, rgb: [3]f32, alpha: f64) !void {
        const box = w.gs.clip_box.intersect(w.env.dst_r);
        if (!w.gs.clip_rect_center) if (interp.tinyPolySub(x, y, area, alpha, box, w.gs.clip_rect, w.env.clip_mask)) |ps| {
            if (w.first_dot == null) w.first_dot = w.out.items.len;
            const ci = try w.color3(rgb, if (!w.fill_set) .inh_fill else .solid);
            try w.out.append(w.gpa, .{ .x = ps.x, .y = ps.y, .a = ps.a, .col = ci | interp.SPLAT_DOT_BIT });
            return;
        };
        try w.emit(x, y, area, rgb, alpha);
    }

    fn emit(w: *W, x: f64, y: f64, area: f64, rgb: [3]f32, alpha: f64) !void {
        const g = text.splatGeom(x, y, area) orelse return;
        const box = w.gs.clip_box.intersect(w.env.dst_r);
        var aq = text.splatAlphas(g, area, alpha, box) orelse return;
        const yy = g.y0;
        if (w.env.clip_mask) |mk| {
            inline for (0..4) |q| {
                if (aq[q] > 0) aq[q] *= @as(f32, @floatFromInt(mk.at(g.x0 + @as(i32, @intCast(q & 1)), yy + @as(i32, @intCast(q >> 1))))) * (1.0 / 255.0);
            }
        }
        if (w.gs.clip_rect) |cr| {
            inline for (0..4) |q| {
                if (aq[q] > 0) aq[q] *= canvas.rectCovAt(cr, w.gs.clip_rect_center, g.x0 + @as(i32, @intCast(q & 1)), yy + @as(i32, @intCast(q >> 1)));
            }
        }
        // como Renderer.queueSplat: filas dentro del lienzo y con tinta
        const dr = w.env.dst_r;
        const top_ok = yy >= dr.y0 and yy < dr.y1 and (aq[0] > 0 or aq[1] > 0);
        const bot_ok = yy + 1 >= dr.y0 and yy + 1 < dr.y1 and (aq[2] > 0 or aq[3] > 0);
        if (!top_ok and !bot_ok) return;
        const ci = try w.color3(rgb, if (!w.fill_set) .inh_fill else .solid);
        var e = Ent{ .x = g.x0, .y = yy, .a = aq, .col = ci };
        if (!top_ok) e.a = .{ 0, 0, aq[2], aq[3] };
        if (!bot_ok) e.a = .{ aq[0], aq[1], 0, 0 };
        try w.out.append(w.gpa, e);
    }

    fn emitDot(w: *W, x: i32, yy: i32, aq_in: [4]f32, sub_opt: ?[3]f32, rgb: [3]f32) !void {
        if (sub_opt) |sub| {
            const ok_cr = if (w.gs.clip_rect) |cr| blk: {
                if (w.gs.clip_rect_center) break :blk false;
                const cx = @as(f64, @floatFromInt(x)) + sub[0];
                const cy = @as(f64, @floatFromInt(yy)) + sub[1];
                const r64: f64 = sub[2];
                break :blk cx - r64 >= cr.x0 and cx + r64 <= cr.x1 and cy - r64 >= cr.y0 and cy + r64 <= cr.y1;
            } else true;
            if (ok_cr) {
                if (w.first_dot == null) w.first_dot = w.out.items.len;
                const ci = try w.color3(rgb, if (!w.stroke_set) .inh_stroke else .solid);
                try w.out.append(w.gpa, .{ .x = x, .y = yy, .a = .{ sub[0], sub[1], sub[2], 0 }, .col = ci | interp.SPLAT_DOT_BIT });
                return;
            }
        }
        try w.emitRaw(x, yy, aq_in, rgb);
    }

    fn emitRaw(w: *W, x: i32, yy: i32, aq_in: [4]f32, rgb: [3]f32) !void {
        if (w.first_dot == null) w.first_dot = w.out.items.len;
        var aq = aq_in;
        if (w.gs.clip_rect) |cr| {
            inline for (0..4) |q| {
                if (aq[q] > 0) aq[q] *= canvas.rectCovAt(cr, w.gs.clip_rect_center, x + @as(i32, @intCast(q & 1)), yy + @as(i32, @intCast(q >> 1)));
            }
        }
        const dr = w.env.dst_r;
        const top_ok = yy >= dr.y0 and yy < dr.y1 and (aq[0] > 0 or aq[1] > 0);
        const bot_ok = yy + 1 >= dr.y0 and yy + 1 < dr.y1 and (aq[2] > 0 or aq[3] > 0);
        if (!top_ok and !bot_ok) return;
        const ci = try w.color3(rgb, if (!w.stroke_set) .inh_stroke else .solid);
        var e = Ent{ .x = x, .y = yy, .a = aq, .col = ci };
        if (!top_ok) e.a = .{ 0, 0, aq[2], aq[3] };
        if (!bot_ok) e.a = .{ aq[0], aq[1], 0, 0 };
        try w.out.append(w.gpa, e);
    }

    /// Operadores de estado (también para prever el estado de los trozos). false: no se sabe
    /// hacer aquí (nada cambiado).
    fn stateOp(w: *W, k: u32, ops: []const Tok) bool {
        const gs = &w.gs;
        switch (k) {
            K("w") => gs.lw = (nums(1, ops) orelse return false)[0],
            K("J") => {
                const v = (nums(1, ops) orelse return false)[0];
                if (!(@abs(v) < 1e15)) return false;
                gs.cap = @enumFromInt(@as(u8, @intCast(std.math.clamp(@as(i64, @intFromFloat(v)), 0, 2))));
            },
            K("j") => {
                const v = (nums(1, ops) orelse return false)[0];
                if (!(@abs(v) < 1e15)) return false;
                gs.join = @enumFromInt(@as(u8, @intCast(std.math.clamp(@as(i64, @intFromFloat(v)), 0, 2))));
            },
            K("M") => gs.miter = (nums(1, ops) orelse return false)[0],
            K("Tc") => gs.tc = (nums(1, ops) orelse return false)[0],
            K("Tw") => gs.tw = (nums(1, ops) orelse return false)[0],
            K("Tz") => gs.th = (nums(1, ops) orelse return false)[0] / 100,
            K("TL") => gs.tl = (nums(1, ops) orelse return false)[0],
            K("Ts") => gs.rise = (nums(1, ops) orelse return false)[0],
            K("Tr") => {
                const v = (nums(1, ops) orelse return false)[0];
                if (!(@abs(v) < 1e15)) return false;
                gs.tr = @intCast(std.math.clamp(@as(i64, @intFromFloat(v)), 0, 7));
            },
            K("Tf") => {
                if (ops.len != 2) return false;
                const raw = w.rawName(ops[0]) orelse return false;
                const sz = num(ops[1]) orelse return false;
                const m = w.memoFont(raw) orelse return false;
                if (!m.found and !w.font_set) return false;
                gs.fsize = sz;
                if (m.found) gs.font = m.font;
                w.font_set = true;
            },
            K("rg") => {
                const v = nums(3, ops) orelse return false;
                gs.fill.cs = &color.rgb_cs;
                gs.fill.pat = .null;
                gs.fill.c[0..3].* = v;
                w.fill_set = true;
            },
            K("g") => {
                setDevice(&gs.fill, &color.gray_cs, &(nums(1, ops) orelse return false));
                w.fill_set = true;
            },
            K("k") => {
                setDevice(&gs.fill, &color.cmyk_cs, &(nums(4, ops) orelse return false));
                w.fill_set = true;
            },
            K("RG") => {
                setDevice(&gs.stroke, &color.rgb_cs, &(nums(3, ops) orelse return false));
                w.stroke_set = true;
            },
            K("G") => {
                setDevice(&gs.stroke, &color.gray_cs, &(nums(1, ops) orelse return false));
                w.stroke_set = true;
            },
            K("K") => {
                setDevice(&gs.stroke, &color.cmyk_cs, &(nums(4, ops) orelse return false));
                w.stroke_set = true;
            },
            K("sc"), K("scn") => return w.fill_set and setComps(&gs.fill, ops),
            K("SC"), K("SCN") => return w.stroke_set and setComps(&gs.stroke, ops),
            K("cs") => {
                if (!w.setCS(&gs.fill, ops)) return false;
                w.fill_set = true;
            },
            K("CS") => {
                if (!w.setCS(&gs.stroke, ops)) return false;
                w.stroke_set = true;
            },
            K("TD") => {
                // (aquí solo el interlineado; el texto lo mueve exec)
                const v = nums(2, ops) orelse return false;
                gs.tl = -v[1];
            },
            else => return false,
        }
        return true;
    }

    fn setDevice(ps: *interp.PaintState, cs: *const color.CS, v: []const f64) void {
        ps.cs = cs;
        ps.pat = .null;
        @memcpy(ps.c[0..v.len], v);
    }

    fn setComps(ps: *interp.PaintState, ops: []const Tok) bool {
        if (ops.len < 1 or ops.len > 4) return false;
        var v: [4]f64 = undefined;
        for (ops, 0..) |o, i| v[i] = num(o) orelse return false;
        @memcpy(ps.c[0..ops.len], v[0..ops.len]);
        return true;
    }

    fn setCS(w: *const W, ps: *interp.PaintState, ops: []const Tok) bool {
        if (ops.len != 1) return false;
        const nm = w.rawName(ops[0]) orelse return false;
        const cs: *const color.CS = if (std.mem.eql(u8, nm, "DeviceRGB")) &color.rgb_cs else if (std.mem.eql(u8, nm, "DeviceGray")) &color.gray_cs else if (std.mem.eql(u8, nm, "DeviceCMYK")) &color.cmyk_cs else return false;
        ps.cs = cs;
        ps.pat = .null;
        cs.initial(ps.c[0..]);
        return true;
    }

    /// Un operador del trozo. false: se para aquí (sin haber cambiado nada).
    fn exec(w: *W, k: u32, ops: []const Tok) !bool {
        const gpa = w.gpa;
        const p = &w.path;
        switch (k) {
            K("m"), K("l") => {
                const v = nums(2, ops) orelse return false;
                if (p.pts.items.len + 1 >= bigpath.SPILL_PTS) return false;
                if (k == K("m")) try p.moveTo(gpa, v[0], v[1]) else try p.lineTo(gpa, v[0], v[1]);
            },
            K("c") => {
                const v = nums(6, ops) orelse return false;
                if (p.pts.items.len + 3 >= bigpath.SPILL_PTS) return false;
                try p.cubicOrLine(gpa, v[0], v[1], v[2], v[3], v[4], v[5]);
            },
            K("v") => {
                const v = nums(4, ops) orelse return false;
                if (p.pts.items.len + 3 >= bigpath.SPILL_PTS) return false;
                const p0 = p.cur;
                try p.cubicOrLine(gpa, p0[0], p0[1], v[0], v[1], v[2], v[3]);
            },
            K("y") => {
                const v = nums(4, ops) orelse return false;
                if (p.pts.items.len + 3 >= bigpath.SPILL_PTS) return false;
                try p.cubicOrLine(gpa, v[0], v[1], v[2], v[3], v[2], v[3]);
            },
            K("h") => {
                if (ops.len != 0) return false;
                try p.close(gpa);
            },
            K("re") => {
                const v = nums(4, ops) orelse return false;
                if (p.pts.items.len + 4 >= bigpath.SPILL_PTS) return false;
                try p.rect(gpa, v[0], v[1], v[2], v[3]);
            },
            K("f"), K("F") => {
                if (ops.len != 0) return false;
                if (!p.isEmpty()) {
                    const pts = p.pts.items;
                    if (pts.len < 3 or pts.len > 64) return false;
                    if (!isDevice(w.gs.fill.cs)) return false;
                    switch (interp.tinyPoly(p, w.gs.ctm)) {
                        .no => return false,
                        .empty => {},
                        .ok => |t| try w.emitPoly(t.x, t.y, t.area, w.gs.fill.cs.toRGB(w.gs.fill.c[0..]), w.gs.ca),
                    }
                }
                p.reset();
            },
            K("S"), K("s") => {
                if (ops.len != 0) return false;
                if (!p.isEmpty()) {
                    if (w.gs.dash.len != 0 or !isDevice(w.gs.stroke.cs)) return false;
                    const box = w.gs.clip_box.intersect(w.env.dst_r);
                    switch (interp.dotSplat(p, w.gs.ctm, w.gs.lw, w.gs.cap, w.gs.CA, box, w.env.clip_mask)) {
                        .no => {
                            if (k != K("S")) return false;
                            switch (interp.tinySegSplat(p, w.gs.ctm, w.gs.lw, w.gs.cap, w.gs.CA, box, w.env.clip_mask, w.gs.clip_rect)) {
                                .no => return false,
                                .skip => {},
                                .ok => |ds| try w.emitDot(ds.x, ds.y, ds.a, ds.sub, w.gs.stroke.cs.toRGB(w.gs.stroke.c[0..])),
                            }
                        },
                        .skip => {},
                        .ok => |ds| try w.emitDot(ds.x, ds.y, ds.a, ds.sub, w.gs.stroke.cs.toRGB(w.gs.stroke.c[0..])),
                    }
                }
                p.reset();
            },
            K("n") => {
                if (ops.len != 0) return false;
                p.reset();
            },
            K("BT") => {
                if (ops.len != 0) return false;
                w.t = .{};
                w.t_known = true;
            },
            K("ET") => if (ops.len != 0) return false,
            K("Tm") => {
                const v = nums(6, ops) orelse return false;
                w.t.tlm = .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
                w.t.tm = w.t.tlm;
                w.t_known = true;
            },
            K("Td") => {
                const v = nums(2, ops) orelse return false;
                if (!w.t_known) return false;
                w.textMove(v[0], v[1]);
            },
            K("TD") => {
                if (!w.t_known) return false;
                const v = nums(2, ops) orelse return false;
                w.gs.tl = -v[1];
                w.textMove(v[0], v[1]);
            },
            K("T*") => {
                if (ops.len != 0 or !w.t_known) return false;
                w.textMove(0, -w.gs.tl);
            },
            K("Tj") => {
                if (ops.len != 1 or !w.t_known) return false;
                return w.tj(ops[0]);
            },
            K("TJ") => {
                if (ops.len != 1 or !w.t_known) return false;
                return w.tjArray(ops[0]);
            },
            K("BMC") => w.mc_rise += 1,
            K("BDC") => {
                // una capa (/OC) puede estar oculta: la mira el intérprete
                if (ops.len >= 2) if (w.rawName(ops[ops.len - 2])) |tag| {
                    if (std.mem.eql(u8, tag, "OC") or std.mem.indexOfScalar(u8, tag, '#') != null) return false;
                };
                w.mc_rise += 1;
            },
            K("EMC") => if (w.mc_rise > 0) {
                w.mc_rise -= 1;
            } else {
                w.mc_drop += 1;
            },
            K("MP"), K("DP"), K("BX"), K("EX"), K("d0"), K("d1"), K("ri"), K("i") => {},
            else => return w.stateOp(k, ops),
        }
        return true;
    }

    /// Tinta y avance de una cadena (Ctx.showText → text.show → showTiny). false: no es diminuta
    /// (o la fuente no está preparada).
    fn showStr(w: *W, s: []const u8) !bool {
        if (!w.font_set) w.font_read = true;
        const f = w.gs.font orelse return true;
        if (!isDevice(w.gs.fill.cs)) return false;
        switch (text.tinyText(f, &w.gs, w.t.tm, s, false)) {
            .ok => |t| {
                if (t.ink > 0) try w.emit(t.px, t.py, t.area, w.gs.fill.cs.toRGB(w.gs.fill.c[0..]), w.gs.ca);
                w.t.tm = Matrix.translate(t.x, 0).mul(w.t.tm);
                return true;
            },
            else => return w.showGlyphs(f, s),
        }
    }

    /// Texto cuyos glifos son diminutos aunque la cadena no lo sea: la tinta de cada uno, como
    /// text.show y drawGlyph.
    fn showGlyphs(w: *W, f: *const text.Font, s: []const u8) !bool {
        const gs = &w.gs;
        if (f.kind != .simple or f.vertical or gs.tr != 0) return false;
        const tab = f.tiny orelse return false;
        const trm0 = (Matrix{ .a = gs.fsize * gs.th, .d = gs.fsize, .f = gs.rise }).mul(w.t.tm).mul(gs.ctm);
        const em = @sqrt(@abs(trm0.det()));
        const max_axis = @max(std.math.hypot(trm0.a, trm0.b), std.math.hypot(trm0.c, trm0.d));
        if (!(em < 1.25 and max_axis < 1.25 and (em < 0.75 or gs.ca >= 1.0))) return false;
        const rgb = gs.fill.cs.toRGB(gs.fill.c[0..]);
        for (s) |ch| {
            const e = &tab[ch];
            const trm = (Matrix{ .a = gs.fsize * gs.th, .d = gs.fsize, .f = gs.rise }).mul(w.t.tm).mul(gs.ctm);
            if (e[1] > 0) {
                const m = (Matrix{ .a = 0.001, .d = 0.001 }).mul(trm);
                const det = @abs(m.det());
                if (det > 0 and std.math.isFinite(det)) {
                    const p = m.apply(e[2], e[3]);
                    try w.emit(p[0], p[1], e[1] * det, rgb, gs.ca);
                }
            }
            const tx = (e[0] * gs.fsize + gs.tc + (if (ch == 32) gs.tw else 0)) * gs.th;
            w.t.tm = Matrix.translate(tx, 0).mul(w.t.tm);
        }
        return true;
    }

    /// showStr; si no se puede, nada cambia.
    fn showOrUndo(w: *W, s: []const u8) !bool {
        const n0 = w.out.items.len;
        const c0 = w.cols.items.len;
        const t0 = w.t;
        const inh_f = w.inh_fill;
        if (try w.showStr(s)) return true;
        w.out.items.len = n0;
        w.cols.items.len = c0;
        w.t = t0;
        w.inh_fill = inh_f;
        return false;
    }

    /// Relleno diminuto de un registro con forma de polígono (recs.Templ.poly): lo mismo que
    /// construir su path y f. false: no aplica, nada hecho.
    fn poly(w: *W, t: *const recs.Templ) !bool {
        if (!w.path.isEmpty() or !isDevice(w.gs.fill.cs)) return false;
        const m = w.gs.ctm;
        var dp: [48][2]f64 = undefined;
        var n: usize = 0;
        var cur: [2]f64 = undefined;
        const T: [*]const Tok = &t.toks;
        for (t.ops[t.poly .. t.nops - 1]) |o| {
            const a: usize = o.a;
            const at = struct {
                inline fn pt(toks: [*]const Tok, i: usize) [2]f64 {
                    return .{ @bitCast(toks[i].val), @bitCast(toks[i + 1].val) };
                }
            }.pt;
            const q = switch (o.k) {
                K("m"), K("l") => at(T, a),
                K("h") => break,
                // curvas rectas (controles en los extremos), como Path.cubicOrLine
                K("c") => blk: {
                    const c1 = at(T, a);
                    const c2 = at(T, a + 2);
                    const e = at(T, a + 4);
                    if (!eq2(c1, cur) or !eq2(c2, e)) return false;
                    break :blk e;
                },
                K("v") => blk: {
                    const e = at(T, a + 2);
                    if (!eq2(at(T, a), e)) return false;
                    break :blk e;
                },
                K("y") => blk: {
                    const e = at(T, a + 2);
                    if (!eq2(at(T, a), cur)) return false;
                    break :blk e;
                },
                else => return false,
            };
            cur = q;
            dp[n] = m.apply(q[0], q[1]);
            n += 1;
        }
        switch (interp.tinyLoop(dp[0..n])) {
            .no => return false,
            .empty => {},
            .ok => |x| try w.emitPoly(x.x, x.y, x.area, w.gs.fill.cs.toRGB(w.gs.fill.c[0..]), w.gs.ca),
        }
        w.path.reset();
        return true;
    }

    fn tj(w: *W, o: Tok) !bool {
        // como Ctx.textFast
        var buf: [1024]u8 = undefined;
        if ((o.kind != .lit and o.kind != .hex) or o.len >= buf.len) return false;
        const raw = w.env.data[@intCast(o.val)..][0..o.len];
        const s = buf[0..if (o.kind == .lit) syn.decodeLiteral(&buf, raw) else syn.decodeHex(&buf, raw)];
        return w.showOrUndo(s);
    }

    fn tjArray(w: *W, o: Tok) !bool {
        // el mismo análisis que Ctx.textFast
        if (o.kind != .complex) return false;
        var buf: [1024]u8 = undefined;
        var lex = syn.Lexer.init(w.env.data);
        lex.pos = @intCast(o.val);
        if (lex.next() != .array_open) return false;
        var items: [32]Obj = undefined;
        var n: usize = 0;
        var used: usize = 0;
        while (true) {
            const t = lex.next();
            if (t == .array_close) break;
            if (n == items.len) return false;
            switch (t) {
                .lit_string => |raw| {
                    if (used + raw.len > buf.len) return false;
                    const m = syn.decodeLiteral(buf[used..], raw);
                    items[n] = .{ .string = buf[used..][0..m] };
                    used += m;
                },
                .hex_string => |raw| {
                    if (used + raw.len / 2 + 1 > buf.len) return false;
                    const m = syn.decodeHex(buf[used..], raw);
                    items[n] = .{ .string = buf[used..][0..m] };
                    used += m;
                },
                .int => |i| items[n] = .{ .int = i },
                .real => |r| items[n] = .{ .real = r },
                else => return false,
            }
            n += 1;
        }
        const n0 = w.out.items.len;
        const c0 = w.cols.items.len;
        const t0 = w.t;
        const inh_f = w.inh_fill;
        for (items[0..n]) |it| {
            const ok = switch (it) {
                .string => |s| try w.showStr(s),
                .int, .real => blk: {
                    // Ctx.tjItem (el tamaño de la fuente también cuenta como leído)
                    if (!w.font_set) w.font_read = true;
                    const v = it.asNum().?;
                    const tx = -v / 1000 * w.gs.fsize * w.gs.th;
                    if (w.gs.font) |f| {
                        if (f.vertical) break :blk false;
                    }
                    w.t.tm = Matrix.translate(tx, 0).mul(w.t.tm);
                    break :blk true;
                },
                else => true,
            };
            if (!ok) {
                w.out.items.len = n0;
                w.cols.items.len = c0;
                w.t = t0;
                w.inh_fill = inh_f;
                return false;
            }
        }
        return true;
    }
};

inline fn eq2(a: [2]f64, b: [2]f64) bool {
    return a[0] == b[0] and a[1] == b[1];
}

fn isDevice(cs: *const color.CS) bool {
    return switch (cs.*) {
        .gray, .rgb, .cmyk, .calgray, .calrgb => true,
        else => false,
    };
}

/// Recorre los tokens de `r` llamando a `f.op(k, operandos, pos del operador, pos del primer
/// operando)` con cada operador; si devuelve false, para. Devuelve si llegó al final.
fn walk(env: *const Env, r: Range, f: anytype) !bool {
    var buf: [8]Tok = undefined;
    var nb: usize = 0;
    var over = false;
    var a0: Pos = r.a;
    var l = r.a.l;
    while (l <= r.b.l and l < env.lists.len) : (l += 1) {
        const list = env.lists[l];
        const ia: usize = if (l == r.a.l) r.a.i else 0;
        const ib: usize = if (l == r.b.l) r.b.i else list.len;
        var i = ia;
        while (i < ib) : (i += 1) {
            const t = list[i];
            if (t.kind == .path) {
                @branchHint(.unlikely);
                // racha de trazado del lector: como un operador que aquí no se sabe hacer
                const here = Pos{ .l = l, .i = @intCast(i) };
                const at = if (nb == 0 and !over) here else a0;
                if (!try f.op(K_RUN, if (over) null else buf[0..nb], here, at)) return false;
                nb = 0;
                over = false;
                continue;
            }
            if (t.kind != .op) {
                if (nb == 0 and !over) a0 = .{ .l = l, .i = @intCast(i) };
                if (nb < buf.len) {
                    buf[nb] = t;
                    nb += 1;
                } else over = true;
                continue;
            }
            const here = Pos{ .l = l, .i = @intCast(i) };
            const at = if (nb == 0 and !over) here else a0;
            if (!try f.op(t.len, if (over) null else buf[0..nb], here, at)) return false;
            nb = 0;
            over = false;
        }
    }
    if (nb != 0 or over) {
        f.trail(a0);
        return false;
    }
    return true;
}

/// Fase 1: resumen de un trozo.
fn summarize(env: *const Env, r: Range) Sum {
    const S = struct {
        s: Sum = .{},
        env: *const Env,
        fn rec(k: u32, ops: []const Tok) ?Rec {
            if (ops.len > 6) return null;
            var x = Rec{ .k = k, .n = @intCast(ops.len), .ops = undefined };
            @memcpy(x.ops[0..ops.len], ops);
            return x;
        }
        fn setLast(st: *@This(), g: Group, k: u32, ops: []const Tok) void {
            st.s.last[@intFromEnum(g)] = rec(k, ops) orelse {
                st.s.opaque_ = true;
                return;
            };
        }
        fn seq(st: *@This(), list: *[SEQ_MAX]Rec, n: *u8, abs: bool, k: u32, ops: []const Tok) void {
            const x = rec(k, ops) orelse {
                st.s.opaque_ = true;
                return;
            };
            if (abs) n.* = 0;
            if (n.* == SEQ_MAX) {
                st.s.opaque_ = true;
                return;
            }
            list[n.*] = x;
            n.* += 1;
        }
        pub fn trail(_: *@This(), _: Pos) void {}
        pub fn op(st: *@This(), k: u32, ops_o: ?[]const Tok, _: Pos, _: Pos) !bool {
            const ops = ops_o orelse {
                // operandos de más: si es de estado, no se sabe
                switch (k) {
                    K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("f"), K("F"), K("f*"), K("n"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("BT"), K("ET"), K("Tm"), K("Td"), K("T*"), K("Tj"), K("TJ"), K("'"), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX"), K("d0"), K("d1"), K("ri"), K("i") => return true,
                    else => {
                        st.s.opaque_ = true;
                        return false;
                    },
                }
            };
            switch (k) {
                K("rg"), K("g"), K("k"), K("cs") => st.seq(&st.s.fill, &st.s.nfill, true, k, ops),
                K("sc"), K("scn") => st.seq(&st.s.fill, &st.s.nfill, false, k, ops),
                K("RG"), K("G"), K("K"), K("CS") => st.seq(&st.s.stroke, &st.s.nstroke, true, k, ops),
                K("SC"), K("SCN") => st.seq(&st.s.stroke, &st.s.nstroke, false, k, ops),
                K("w") => st.setLast(.lw, k, ops),
                K("J") => st.setLast(.cap, k, ops),
                K("j") => st.setLast(.join, k, ops),
                K("M") => st.setLast(.miter, k, ops),
                K("Tc") => st.setLast(.tc, k, ops),
                K("Tw") => st.setLast(.tw, k, ops),
                K("Tz") => st.setLast(.th, k, ops),
                K("TL"), K("TD") => st.setLast(.tl, k, ops),
                K("Ts") => st.setLast(.rise, k, ops),
                K("Tr") => {
                    if (ops.len != 1 or ops[0].kind != .num) {
                        st.s.opaque_ = true;
                        return false;
                    }
                    const mode: f64 = @bitCast(ops[0].val);
                    if (!(mode >= 0 and mode < 4)) {
                        st.s.opaque_ = true;
                        return false;
                    }
                    st.setLast(.tr, k, ops);
                },
                K("Tf") => {
                    st.setLast(.font, k, ops);
                    if (ops.len == 2 and ops[0].kind == .name) st.s.addName(st.env.data[@intCast(ops[0].val)..][0..ops[0].len]);
                },
                // sin efecto en el estado gráfico (los de pintado pueden cambiar el del
                // intérprete: eso se comprueba al juntar)
                K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("f"), K("F"), K("f*"), K("n"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("BT"), K("ET"), K("Tm"), K("Td"), K("T*"), K("Tj"), K("TJ"), K("'"), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX"), K("d0"), K("d1"), K("ri"), K("i") => {},
                else => {
                    st.s.opaque_ = true;
                    return false;
                },
            }
            return true;
        }
    };
    var st = S{ .env = env };
    // solo los operadores; los operandos, de los de estado (pueden venir de la lista anterior)
    var from = r.a;
    var buf: [8]Tok = undefined;
    var l = r.a.l;
    while (l <= r.b.l and l < env.lists.len) : (l += 1) {
        const list = env.lists[l];
        const ia: usize = if (l == r.a.l) r.a.i else 0;
        const ib: usize = if (l == r.b.l) r.b.i else list.len;
        var i = ia;
        while (i < ib) : (i += 1) {
            const t = list[i];
            if (t.kind != .op) {
                // (una racha de trazado no toca el estado gráfico)
                if (t.kind == .path) from = .{ .l = l, .i = @intCast(i + 1) };
                continue;
            }
            const k = t.len;
            if (!noState(k)) {
                // operandos: de `from` hasta aquí
                var nb: usize = 0;
                var over = false;
                var ll = from.l;
                while (ll <= l) : (ll += 1) {
                    const li = env.lists[ll];
                    const xa: usize = if (ll == from.l) from.i else 0;
                    const xb: usize = if (ll == l) i else li.len;
                    if (xb > xa) {
                        if (nb + (xb - xa) > buf.len) {
                            over = true;
                            break;
                        }
                        @memcpy(buf[nb..][0 .. xb - xa], li[xa..xb]);
                        nb += xb - xa;
                    }
                }
                if (!(st.op(k, if (over) null else buf[0..nb], undefined, undefined) catch false)) return st.s;
            }
            from = .{ .l = l, .i = @intCast(i + 1) };
        }
    }
    return st.s;
}

/// Operadores sin efecto en el estado gráfico (los de pintado pueden cambiar el del intérprete:
/// eso se comprueba al juntar).
inline fn noState(k: u32) bool {
    return switch (k) {
        K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("f"), K("F"), K("f*"), K("n"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("BT"), K("ET"), K("Tm"), K("Td"), K("T*"), K("Tj"), K("TJ"), K("'"), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX"), K("d0"), K("d1"), K("ri"), K("i") => true,
        else => false,
    };
}

/// Aplica un resumen al estado previsto. false: no se pudo (opaco o algo que no se sabe hacer).
fn applySum(w: *W, s: *const Sum) bool {
    if (s.opaque_) return false;
    if (s.last[@intFromEnum(Group.font)]) |x| {
        // un Tf sin fuente deja la de antes, que puede ser de otro Tf del trozo
        if (x.n != 2) return false;
        const raw = w.rawName(x.ops[0]) orelse return false;
        const m = w.memoFont(raw) orelse return false;
        if (!m.found) return false;
    }
    for (s.fill[0..s.nfill]) |*x| if (!w.stateOp(x.k, x.ops[0..x.n])) return false;
    for (s.stroke[0..s.nstroke]) |*x| if (!w.stateOp(x.k, x.ops[0..x.n])) return false;
    for (s.last) |o| {
        const x = o orelse continue;
        if (!w.stateOp(x.k, x.ops[0..x.n])) return false;
    }
    return true;
}

/// Igualdad bit a bit (los punteros, por dirección). Lo que no sabe comparar cuenta como
/// distinto.
fn same(comptime T: type, a: *const T, b: *const T) bool {
    switch (@typeInfo(T)) {
        .float => return @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(a.*)) == @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(b.*)),
        .int, .bool, .@"enum" => return a.* == b.*,
        .pointer => |p| switch (p.size) {
            .slice => return a.*.ptr == b.*.ptr and a.*.len == b.*.len,
            else => return a.* == b.*,
        },
        .optional => |o| {
            if (a.* == null or b.* == null) return a.* == null and b.* == null;
            return same(o.child, &a.*.?, &b.*.?);
        },
        .array => |ar| {
            for (0..ar.len) |i| if (!same(ar.child, &a.*[i], &b.*[i])) return false;
            return true;
        },
        .@"struct" => |st| {
            inline for (st.fields) |f| if (!same(f.type, &@field(a.*, f.name), &@field(b.*, f.name))) return false;
            return true;
        },
        .@"union" => {
            if (T == Obj) return a.* == .null and b.* == .null;
            return false;
        },
        else => return false,
    }
}

/// Trozo en curso (memoria que se reutiliza entre ventanas).
const Slot = struct {
    rng: Range = undefined,
    sum: Sum = .{},
    w: W = undefined,
    /// estado previsto al empezar (válido si `pred`)
    gs0: GState = undefined,
    pred: bool = false,
    /// dónde se paró (operador y su primer operando); null: llegó al final
    stop: ?[2]Pos = null,
    failed: bool = false,
    task: parallel.Async = .{ .func = runSlot },
    out: std.ArrayList(Ent) = .empty,
    cols: std.ArrayList([3]f32) = .empty,
    path: Path = .{},
    env: *const Env = undefined,
};

fn runSlot(a: *parallel.Async) void {
    const sl: *Slot = @alignCast(@fieldParentPtr("task", a));
    sl.stop = null;
    sl.failed = false;
    const E = struct {
        sl: *Slot,
        pub fn trail(e: *@This(), at: Pos) void {
            e.sl.stop = .{ at, at };
        }
        pub fn op(e: *@This(), k: u32, ops: ?[]const Tok, here: Pos, at: Pos) !bool {
            const o = ops orelse {
                e.sl.stop = .{ here, at };
                return false;
            };
            if (!try e.sl.w.exec(k, o)) {
                e.sl.stop = .{ here, at };
                return false;
            }
            return true;
        }
    };
    var e = E{ .sl = sl };
    const done = walk(sl.env, sl.rng, &e) catch {
        sl.failed = true;
        return;
    };
    if (!done and sl.stop == null) sl.failed = true;
}

pub const Par = struct {
    gpa: Allocator,
    slots: [MAXC]Slot = [_]Slot{.{}} ** MAXC,
    memo: std.ArrayList(FontMemo) = .empty,
    lists: [MAXC][]const Tok = undefined,

    /// Resuelve un nombre de fuente (sin decodificar) y lo apunta.
    fn addFont(p: *Par, c: *Ctx, nm: []const u8) !void {
        const r = c.resolveFontRaw(nm);
        if (r.font) |f| {
            // la tabla de tinta, ya hecha (los trozos no la crean)
            if (f.kind == .simple and !text.prepTiny(f)) return;
        }
        try p.memo.append(p.gpa, .{ .name = nm, .found = r.found, .font = r.font });
    }

    pub fn deinit(p: *Par) void {
        for (&p.slots) |*s| {
            s.out.deinit(p.gpa);
            s.cols.deinit(p.gpa);
            s.path.deinit(p.gpa);
        }
        p.memo.deinit(p.gpa);
    }
};

/// ¿Se puede repartir lo que viene con el estado de ahora?
fn eligible(c: *Ctx) bool {
    return c.r.big == null and c.pending_clip == null and c.nargs == 0 and eligibleState(c);
}

/// eligible, sin lo que puede estar a medias (path, operandos).
fn eligibleState(c: *Ctx) bool {
    return eligibleStateNoClipPend(c) and c.gs.clip_pend == null;
}

fn eligibleStateNoClipPend(c: *Ctx) bool {
    const r = c.r;
    return r.cancel == null and !r.lex_only and r.rec == null and r.defer_dst == null and r.splat_dst == c.dst and
        !c.ocHidden() and !c.hasDefaultCS() and c.onion == null and r.ss == 1 and r.os == 1 and !c.center_mode and
        c.gs.cvx == null and c.gs.smask == null and c.gs.smask_pend == null and c.gs.blend == .normal and
        c.t3_depth == 0 and c.text_clip == null;
}

/// Primer punto limpio de una lista desde `from`: justo tras un operador de pintado o ET.
fn cleanPoint(list: []const Tok, from: usize) ?u32 {
    for (list[from..], from..) |t, i| {
        if (t.kind != .op) continue;
        switch (t.len) {
            K("f"), K("F"), K("f*"), K("n"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("ET") => return @intCast(i + 1),
            else => {},
        }
    }
    return null;
}

/// Ejecuta en serie (como execTokens lista a lista) de `a` a `b`.
fn execSerial(c: *Ctx, env: *const Env, a: Pos, b: Pos) !void {
    var l = a.l;
    while (l <= b.l and l < env.lists.len) : (l += 1) {
        const list = env.lists[l];
        const ia: usize = if (l == a.l) a.i else 0;
        const ib: usize = if (l == b.l) b.i else list.len;
        if (ib > ia) try c.execTokens(env.data, list[ia..ib]);
    }
}

/// Las listas de tokens de una ventana (`slices`, en orden), como execTokens una tras otra.
pub fn execSlices(c: *Ctx, p: *Par, data: []const u8, slices: []const []const Tok) !void {
    if (c.ocHidden()) {
        for (slices) |s| {
            if (s.len > 0) try c.execTokens(data, s);
        }
        return;
    }
    var total: usize = 0;
    for (slices) |s| total += s.len;
    if (noppar() or slices.len == 0 or slices.len > MAXC or total < MIN_TOKS or parallel.threadCount() < 2) {
        for (slices) |s| {
            if (s.len > 0) try c.execTokens(data, s);
        }
        return;
    }
    if (c.gs.clip_pend != null and c.r.big == null and c.pending_clip == null and c.nargs == 0 and eligibleStateNoClipPend(c)) {
        try c.materializeClipPend();
    }
    if (!eligible(c)) {
        for (slices) |s| {
            if (s.len > 0) try c.execTokens(data, s);
        }
        return;
    }
    for (slices, 0..) |s, i| p.lists[i] = s;
    const nwant: usize = @min(MAXC, @max(4, parallel.threadCount()));
    const step: usize = @max(512, total / nwant);
    // Primer trozo más corto para que el hilo principal termine pronto y empiece a recoger resultados.
    var next_cut: usize = @max(256, step / 2);
    var cuts: [MAXC + 1]Pos = undefined;
    var nc: usize = 1;
    cuts[0] = .{ .l = 0, .i = 0 };
    var off: usize = 0;
    for (slices, 0..) |s, li| {
        if (s.len == 0) {
            continue;
        }
        while (nc < nwant and next_cut < off + s.len) {
            const rel = if (next_cut > off) next_cut - off else 0;
            const prev = cuts[nc - 1];
            const from = if (prev.l == li) @max(rel, prev.i) else rel;
            if (from >= s.len) break;
            const cp = cleanPoint(s, from) orelse break;
            if (prev.l == li and cp <= prev.i) break;
            if (cp >= s.len) break;
            cuts[nc] = .{ .l = @intCast(li), .i = cp };
            nc += 1;
            next_cut = off + cp + step;
        }
        off += s.len;
    }
    if (nc < 3) {
        for (slices) |s| {
            if (s.len > 0) try c.execTokens(data, s);
        }
        return;
    }
    const last_l: u32 = @intCast(slices.len - 1);
    cuts[nc] = .{ .l = last_l, .i = @intCast(slices[last_l].len) };
    const env = Env{
        .data = data,
        .lists = p.lists[0..slices.len],
        .dst_r = c.dst.r,
        .memo = &.{},
        .clip_mask = if (c.gs.clip) |k| k.mask else null,
    };
    // 1. resúmenes (de todos menos el último)
    const SumJob = struct {
        p: *Par,
        env: *const Env,
        cuts: *const [MAXC + 1]Pos,
        fn run(j: *const @This(), i: usize) void {
            j.p.slots[i].sum = summarize(j.env, .{ .a = j.cuts[i], .b = j.cuts[i + 1] });
        }
    };
    const sj = SumJob{ .p = p, .env = &env, .cuts = &cuts };
    if (total >= 8192) {
        parallel.forEach(nc - 1, &sj, SumJob.run);
    } else {
        for (0..nc - 1) |i| sj.run(i);
    }
    // 2. fuentes de los Tf y estado previsto de cada trozo
    p.memo.clearRetainingCapacity();
    for (p.slots[0 .. nc - 1]) |*sl| {
        for (sl.sum.names[0..sl.sum.nnames]) |nm| {
            var dup = false;
            for (p.memo.items) |m| dup = dup or std.mem.eql(u8, m.name, nm);
            if (dup) continue;
            try p.addFont(c, nm);
        }
    }
    var env2 = env;
    env2.memo = p.memo.items;
    // (sin memoria para la tabla de la fuente no se reparte: la crearía otro hilo a la vez)
    const font_ok = fontReady(c.gs.font);
    c.r.canvasReady(c.dst);
    var pw = W{ .gs = c.gs, .gpa = p.gpa, .env = &env2 };
    for (&p.slots) |*sl| sl.pred = false;
    var batch: [MAXC]*parallel.Async = undefined;
    var nbatch: usize = 0;
    for (1..nc) |i| {
        const sl = &p.slots[i];
        sl.pred = false;
        if (!font_ok or !applySum(&pw, &p.slots[i - 1].sum)) break;
        sl.pred = true;
        sl.gs0 = pw.gs;
        sl.rng = .{ .a = cuts[i], .b = cuts[i + 1] };
        sl.env = &env2;
        sl.out.clearRetainingCapacity();
        sl.cols.clearRetainingCapacity();
        sl.path.reset();
        sl.w = .{ .gs = pw.gs, .gpa = p.gpa, .env = &env2, .out = sl.out, .cols = sl.cols, .path = sl.path };
        sl.task = .{ .func = runSlot };
        batch[nbatch] = &sl.task;
        nbatch += 1;
    }
    // Retener el recorte compartido mientras los hilos de trabajo leen `env2.clip_mask`
    // (impide UAF y carrera si el trozo 0 modifica o libera `c.gs.clip`, p. ej. por `Tr` >= 4).
    const held_clip = c.gs.clip;
    if (held_clip) |cl| cl.rc += 1;
    defer c.releaseClip(held_clip);
    if (nbatch > 0) parallel.Async.startBatch(batch[0..nbatch]);
    // 3. el primero, aquí y en serie
    var err: ?anyerror = null;
    execSerial(c, &env2, cuts[0], cuts[1]) catch |e| {
        err = e;
    };
    // 4. en orden
    for (1..nc) |i| {
        const sl = &p.slots[i];
        const rng = Range{ .a = cuts[i], .b = cuts[i + 1] };
        if (!sl.pred) {
            if (err == null) execSerial(c, &env2, rng.a, rng.b) catch |e| {
                err = e;
            };
            continue;
        }
        // Mientras el trozo i sigue en otro hilo, ayudar con trozos posteriores sin empezar
        if (sl.task.done.load(.acquire) == 0) {
            if (!sl.task.tryRun()) {
                var j: usize = nc;
                while (j > i + 1 and sl.task.done.load(.acquire) == 0) {
                    j -= 1;
                    if (p.slots[j].pred) _ = p.slots[j].task.tryRun();
                }
            }
        }
        sl.task.wait();
        // la memoria de las listas vuelve al trozo (la del intérprete reducido creció)
        sl.out = sl.w.out;
        sl.cols = sl.w.cols;
        sl.path = sl.w.path;
        if (err != null) continue;
        const ok = !sl.failed and eligible(c) and c.r.path.isEmpty() and same(GState, &c.gs, &sl.gs0);
        if (!ok) {
            execSerial(c, &env2, rng.a, rng.b) catch |e| {
                err = e;
            };
            continue;
        }
        deliver(c, &sl.w) catch |e| {
            err = e;
            continue;
        };
        if (sl.stop) |st| {
            execSerial(c, &env2, st[1], rng.b) catch |e| {
                err = e;
            };
        }
    }
    if (err) |e| return e;
}

/// Pasa a la cola la tinta de un trozo (como la habría puesto splat) y al intérprete, su estado
/// al acabar o al pararse.
fn deliver(c: *Ctx, w: *W) !void {
    if (!c.r.queueSplats(w.out.items, w.cols.items, w.first_dot)) {
        c.flushSplats();
        const dst = c.dst;
        for (w.out.items) |e0| {
            const e = if ((e0.col & interp.SPLAT_DOT_BIT) != 0) interp.Renderer.dotToAlphas(e0) else e0;
            const rgb = w.cols.items[e.col];
            for (0..4) |q| {
                if (!(e.a[q] > 0)) continue;
                const px = e.x + @as(i32, @intCast(q % 2));
                const py = e.y + @as(i32, @intCast(q / 2));
                const poff: usize = @intCast((px - dst.r.x0) * 4);
                const a = [1]f32{e.a[q]};
                canvas.compositeSolid(dst.row(py)[poff .. poff + 4], rgb, &a, .normal);
            }
        }
    }
    c.gs = w.gs;
    c.mc_depth = (c.mc_depth -| w.mc_drop) + w.mc_rise;
    if (w.t_known) c.t = w.t;
    const rp = &c.r.path;
    if (!w.path.isEmpty()) {
        rp.reset();
        try rp.verbs.appendSlice(c.r.gpa, w.path.verbs.items);
        try rp.pts.appendSlice(c.r.gpa, w.path.pts.items);
    }
    rp.cur = w.path.cur;
    rp.start = w.path.start;
    rp.has_cur = w.path.has_cur;
}

// ---------------------------------------------------------------- ejecución adelantada

/// Estado gráfico que se supone al empezar un bloque que aún no toca: el último conocido. Lo
/// ponen el intérprete (al acabar cada bloque) y los lectores (al acabar los suyos).
pub const Pred = struct {
    mu: std.Thread.Mutex = .{},
    valid: bool = false,
    /// bloque tras el que vale `gs`
    seq: usize = 0,
    gs: GState = .{},
    dst_r: geom.IRect = .{},
    memo: [8]FontMemo = undefined,
    names: [8][32]u8 = undefined,
    nmemo: usize = 0,
    /// Máscaras de recorte retenidas mientras dure `cstream.run` (liberadas al final en el hilo principal).
    held: [4]*interp.Clip = undefined,
    nheld: usize = 0,

    pub fn deinit(p: *Pred, c: *Ctx) void {
        for (p.held[0..p.nheld]) |cl| c.releaseClip(cl);
        p.nheld = 0;
    }

    /// Antes de empezar un contenido grande: el estado inicial y sus fuentes, ya resueltas.
    pub fn begin(p: *Pred, c: *Ctx, par: *Par) !void {
        if (c.r.doc.resolve(c.res.get("Font") orelse .null).getDict()) |d| {
            for (d.entries) |e| {
                if (par.memo.items.len == p.memo.len) break;
                try par.addFont(c, e.key);
            }
        }
        p.publish(c, par, 0, true);
    }

    /// El intérprete, tras el bloque `seq`: su estado de verdad (si es de los que se saben
    /// suponer) y las fuentes que resolvió.
    pub fn publish(p: *Pred, c: *Ctx, par: *Par, seq: usize, force: bool) void {
        // los nombres de `memo` están en la ventana del bloque, que ahora vuelve al productor
        defer par.memo.clearRetainingCapacity();
        if (!noppar() and c.gs.clip_pend != null and c.r.big == null and c.pending_clip == null and c.nargs == 0 and eligibleStateNoClipPend(c)) {
            c.materializeClipPend() catch {};
        }
        const gs = &c.gs;
        var ok = !noppar() and eligibleState(c) and gs.clip_pend == null and staticCS(gs.fill.cs) and staticCS(gs.stroke.cs) and gs.fill.pat == .null and gs.stroke.pat == .null and fontReady(gs.font);
        if (ok) if (gs.clip) |cl| {
            var found = false;
            for (p.held[0..p.nheld]) |h| {
                if (h == cl) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (p.nheld < p.held.len) {
                    cl.rc += 1;
                    p.held[p.nheld] = cl;
                    p.nheld += 1;
                } else ok = false;
            }
        };
        p.mu.lock();
        defer p.mu.unlock();
        for (par.memo.items) |m| {
            if (p.nmemo == p.memo.len or m.name.len > p.names[0].len) break;
            for (p.memo[0..p.nmemo]) |x| {
                if (std.mem.eql(u8, x.name, m.name)) break;
            } else {
                const nm = p.names[p.nmemo][0..m.name.len];
                @memcpy(nm, m.name);
                p.memo[p.nmemo] = .{ .name = nm, .found = m.found, .font = m.font };
                p.nmemo += 1;
            }
        }
        p.valid = ok;
        if (!ok) return;
        p.dst_r = c.dst.r;
        if (force or seq >= p.seq) {
            p.gs = gs.*;
            p.seq = seq;
        }
    }
};

/// La fuente se puede usar desde otros hilos (una simple, con su tabla de tinta hecha).
fn fontReady(font: ?*text.Font) bool {
    const f = font orelse return true;
    return f.kind != .simple or text.prepTiny(f);
}

fn staticCS(cs: *const color.CS) bool {
    return cs == &color.rgb_cs or cs == &color.gray_cs or cs == &color.cmyk_cs;
}

/// Parte de un bloque ejecutada por su lector antes de que le toque, con el estado de `Pred`: los
/// registros con plantilla que hay desde un punto limpio (tras un operador de pintado o un ET)
/// hasta el primero que no se sabe hacer. Solo vale si al llegar allí el estado era el supuesto.
pub const Spec = struct {
    on: bool = false,
    /// bytes de la ventana
    s0: usize = 0,
    s1: usize = 0,
    gs0: GState = undefined,
    env: Env = undefined,
    memo: [8]FontMemo = undefined,
    w: W = undefined,
    out: std.ArrayList(Ent) = .empty,
    cols: std.ArrayList([3]f32) = .empty,
    path: Path = .{},

    pub fn deinit(sp: *Spec, gpa: Allocator) void {
        sp.out.deinit(gpa);
        sp.cols.deinit(gpa);
        sp.path.deinit(gpa);
    }

    /// Ejecuta desde `s0`; deja en `s1` dónde se paró (ante un operador, con sus operandos).
    pub fn run(sp: *Spec, gpa: Allocator, pred: *Pred, cache: *recs.Cache, data: []const u8, s0: usize, seq: usize) void {
        sp.on = false;
        sp.s0 = s0;
        sp.s1 = s0;
        {
            pred.mu.lock();
            defer pred.mu.unlock();
            if (!pred.valid) return;
            sp.gs0 = pred.gs;
            // (los nombres viven en `pred` y no cambian una vez puestos)
            const n = pred.nmemo;
            @memcpy(sp.memo[0..n], pred.memo[0..n]);
            sp.env = .{
                .data = data,
                .lists = &.{},
                .dst_r = pred.dst_r,
                .memo = sp.memo[0..n],
                .clip_mask = if (sp.gs0.clip) |k| k.mask else null,
            };
        }
        sp.out.clearRetainingCapacity();
        sp.cols.clearRetainingCapacity();
        sp.path.reset();
        sp.w = .{ .gs = sp.gs0, .gpa = gpa, .env = &sp.env, .out = sp.out, .cols = sp.cols, .path = sp.path, .fill_set = false, .stroke_set = false, .font_set = false };
        const at = runRecords(&sp.w, cache, data, s0) catch null;
        sp.out = sp.w.out;
        sp.cols = sp.w.cols;
        sp.path = sp.w.path;
        const e = at orelse return;
        if (e == s0) return;
        sp.s1 = e;
        sp.on = true;
        pred.mu.lock();
        defer pred.mu.unlock();
        if (pred.valid and seq > pred.seq) {
            pred.gs = sp.w.gs;
            pred.seq = seq;
        }
    }

    /// En el hilo del intérprete, llegado a `s0`: si el estado era el supuesto, entrega la tinta
    /// y el estado final. false: no vale (nada cambiado).
    pub fn adopt(sp: *Spec, c: *Ctx) !bool {
        const w = &sp.w;
        if (!eligible(c) or !c.r.path.isEmpty() or c.gs.clip_pend != null) return false;
        if (!std.meta.eql(sp.env.dst_r, c.dst.r)) return false;
        var g0 = sp.gs0;
        g0.fill = c.gs.fill;
        g0.stroke = c.gs.stroke;
        if (!w.font_read) {
            g0.font = c.gs.font;
            g0.fsize = c.gs.fsize;
        }
        if (!same(GState, &c.gs, &g0)) return false;
        if (!staticCS(c.gs.fill.cs) or !staticCS(c.gs.stroke.cs)) return false;
        if (w.inh_fill) |idx| w.cols.items[idx] = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]);
        if (w.inh_stroke) |idx| w.cols.items[idx] = c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]);
        if (!w.fill_set) w.gs.fill = c.gs.fill;
        if (!w.stroke_set) w.gs.stroke = c.gs.stroke;
        if (!w.font_set) {
            w.gs.font = c.gs.font;
            w.gs.fsize = c.gs.fsize;
        }
        c.r.canvasReady(c.dst);
        try deliver(c, w);
        return true;
    }
};

/// Ejecuta registros seguidos con plantilla desde `s0`. Devuelve dónde se paró.
fn runRecords(w: *W, cache: *recs.Cache, data: []const u8, s0: usize) !usize {
    var v: [recs.MAXN]f64 = undefined;
    var p = s0;
    const lim = data.len - 1;
    while (true) {
        const t = cache.get(data, p, false) orelse return p;
        if (p + t.len >= lim) return p;
        t.numbers(data, p, &v);
        t.fill(p, &v);
        // Atajo directo para `x y w h re f` diminuto: área y centroide exactos sin construir Path
        if (t.nops == 2 and t.ops[0].k == K("re") and t.ops[0].b - t.ops[0].a == 4 and
            (t.ops[1].k == K("f") or t.ops[1].k == K("F")) and t.ops[1].b == t.ops[1].a and
            w.path.isEmpty() and isDevice(w.gs.fill.cs) and
            t.toks[t.ops[0].a].kind == .num and t.toks[t.ops[0].a + 1].kind == .num and
            t.toks[t.ops[0].a + 2].kind == .num and t.toks[t.ops[0].a + 3].kind == .num)
        {
            const a0 = t.ops[0].a;
            const rx: f64 = @bitCast(t.toks[a0].val);
            const ry: f64 = @bitCast(t.toks[a0 + 1].val);
            const rw: f64 = @bitCast(t.toks[a0 + 2].val);
            const rh: f64 = @bitCast(t.toks[a0 + 3].val);
            const m = w.gs.ctm;
            const bw = @abs(m.a * rw) + @abs(m.c * rh);
            const bh = @abs(m.b * rw) + @abs(m.d * rh);
            if (bw < 1.0 and bh < 1.0) {
                const area = @abs(rw * rh * m.det());
                if (area > 0 and std.math.isFinite(area)) {
                    const ctr = m.apply(rx + rw * 0.5, ry + rh * 0.5);
                    try w.emitPoly(ctr[0], ctr[1], area, w.gs.fill.cs.toRGB(w.gs.fill.c[0..]), w.gs.ca);
                }
                p += t.len;
                continue;
            }
        }
        const nops = if (t.poly != recs.NO_POLY) t.poly else t.nops;
        for (t.ops[0..nops]) |o| {
            const ok = if (o.single or (o.k == K("Tj") and o.b - o.a == 1 and t.toks[o.a].kind == .lit)) blk: {
                if (!w.t_known) break :blk false;
                // (en las plantillas las cadenas no llevan escapes: son sus bytes)
                const q = if (o.single) p + o.soff else @as(usize, @intCast(t.toks[o.a].val));
                const n = if (o.single) o.slen else t.toks[o.a].len;
                break :blk try w.showOrUndo(data[q..][0..n]);
            } else try w.exec(o.k, t.toks[o.a..o.b]);
            if (!ok) return p + t.opStart(o);
        }
        if (nops != t.nops and !try w.poly(t)) {
            // (nada hecho: sus operadores, uno a uno)
            for (t.ops[nops..t.nops]) |o| {
                if (!try w.exec(o.k, t.toks[o.a..o.b])) return p + t.opStart(o);
            }
        }
        p += t.len;
    }
}
