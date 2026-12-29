//! Recortes que solo encogen, con rellenos lisos opacos de toda la zona entre uno y otro
//! (`W n ... re f` miles de veces sin q/Q).
//!
//! En vez de multiplicar máscaras escalares `u8` (que colapsa exponencialmente los bordes con
//! cobertura parcial) y componer cada relleno sobre la máscara entera, cada píxel guarda una
//! máscara exacta de 4×4 subpíxeles (`u16`, bit `sr*4 + sc` vivo si el subpíxel
//! `(x + (sc + 0.5)/4, y + (sr + 0.5)/4)` sigue dentro de la intersección de todos los recortes)
//! y el color premultiplicado, con su alfa, de los subpíxeles ya fijados (`acc: [4]u16`, máx. `16·255 = 4080`).
//!
//! - Un relleno opaco entre recortes solo actualiza el color vigente (`cur_rgb, has_fill`) en dos
//!   instrucciones, sin recorrer ningún píxel.
//! - Al aplicar un recorte nuevo solo se recorren los tramos de subfila que quedan FUERA del
//!   recorte nuevo dentro del rango vivo `[nl, nr)`. Cada subpíxel muere a lo sumo una vez,
//!   sumando su color vigente a `acc`. El interior no se toca.
//! - Las operaciones se agrupan por lotes y se aplican por bandas de filas en paralelo mientras el
//!   intérprete prepara el lote siguiente. Al terminar (`destroy`) se vuelca la media de los 16
//!   subpíxeles a `dst` y la nueva cobertura a `mask`.
const std = @import("std");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const canvas = @import("canvas.zig");
const parallel = @import("../parallel.zig");
const IRect = geom.IRect;
const Mask = canvas.Mask;
const Pixmap = canvas.Pixmap;

const NONE = std.math.maxInt(u32);
/// filas por tarea, como mucho
const BAND: usize = 64;
/// operaciones por lote (y aristas / verbos sin aplanar como mucho, para no guardar demasiado)
const BATCH_OPS = 1024;
const BATCH_LINES = 1 << 16;
const BATCH_VERBS: usize = 1 << 16;
/// máximo de bandas para reparto por bandas de aristas
const MAX_BINS: usize = 128;
/// lotes más pequeños: en un solo hilo
const PAR_MIN_OPS = 32;
/// cruces en pila (L1) por subfila antes de desbordar a ArrayList
const MAX_CROSS: usize = 8;
/// tolerancia de aplanado para recortes 16×16 (error de sagita < 1/6 de subpíxel)
pub const ONION_FLAT_TOL: f64 = 0.01;
/// tope de aristas por recorte incremental (mismo que raster.fill en interp.zig)
pub const MAX_CLIP_EDGES: usize = 20_000;

/// Máscara de 16×16 subpíxeles vivos por píxel (sub[sr] = 16 bits de la subfila sr).
const SubMask = [16]u16;
const SUB_ZERO: SubMask = .{0} ** 16;
const SUB_FULL: SubMask = .{0xFFFF} ** 16;

inline fn subEmpty(m: SubMask) bool {
    return @reduce(.Or, @as(@Vector(16, u16), m)) == 0;
}

inline fn subCount(m: SubMask) u16 {
    return @reduce(.Add, @as(@Vector(16, u16), @popCount(@as(@Vector(16, u16), m))));
}

/// Primer recorte (sin máscara previa) capturado antes de activar `Onion`, junto con el primer
/// relleno opaco opcional que lo cubrió. Permite reconstruir la máscara 4×4 exacta y recuperar el
/// fondo previo en los píxeles parciales del borde.
pub const InitClip = struct {
    verbs: []const geom.Verb,
    pts: []const [2]f64,
    m: geom.Matrix,
    rule: raster.FillRule,
    filled: bool,
    fill_rgb: [3]f32,
};

/// Tabla de 257 máscaras 16×16 ordenadas según Bayer 16×16 para el respaldo sin `InitClip`.
const MASK256: [257]SubMask = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [257]SubMask = undefined;
    for (0..257) |k| {
        var m: SubMask = SUB_ZERO;
        for (0..16) |sr| {
            var row_bits: u16 = 0;
            for (0..16) |sc| {
                const x = sc;
                const y = sr ^ sc;
                var idx: usize = 0;
                for (0..4) |bit| {
                    idx = (idx << 2) | (((y >> bit) & 1) << 1) | ((x >> bit) & 1);
                }
                if (idx < k) {
                    row_bits |= @as(u16, 1) << @intCast(sc);
                }
            }
            m[sr] = row_bits;
        }
        t[k] = m;
    }
    break :blk t;
};

const Op = struct {
    /// recorte: el clip_box nuevo; relleno: el recorte en el que se pinta
    region: IRect,
    /// aristas del recorte en `lines`
    l0: u32 = 0,
    l1: u32 = 0,
    /// trazado sin aplanar (cuando `raw_idx != NONE`)
    raw_idx: u32 = NONE,
    v0: u32 = 0,
    v1: u32 = 0,
    p0: u32 = 0,
    p1: u32 = 0,
    m: geom.Matrix = .identity,
    rule: raster.FillRule = .nonzero,
    fill: bool,
    rgb8: [3]u8 = .{ 0, 0, 0 },
};

const Cross = struct { x: f32, d: i8 };

/// Memoria de trabajo de cada hilo: cruces de una banda de hasta `BAND * 16` subfilas.
const Work = struct {
    cn: [BAND * 16]u8 = undefined,
    cx: [BAND * 16][MAX_CROSS]f32 = undefined,
    cd: [BAND * 16][MAX_CROSS]i8 = undefined,
    ov: [BAND * 16]std.ArrayList(Cross) = [_]std.ArrayList(Cross){.empty} ** (BAND * 16),
    ov_any: bool = false,

    fn deinit(w: *Work, gpa: std.mem.Allocator) void {
        for (&w.ov) |*l| l.deinit(gpa);
    }
};

const RawSlot = struct {
    edges: raster.Edges = .{},
    bin_off: [MAX_BINS + 1]u32 = undefined,
    bin_idx: std.ArrayList(u16) = .empty,
    binned: bool = false,
    fn deinit(s: *RawSlot, gpa: std.mem.Allocator) void {
        s.edges.deinit(gpa);
        s.bin_idx.deinit(gpa);
    }
};

const BandState = struct {
    nl: [BAND]i32 = undefined,
    nr: [BAND]i32 = undefined,
    by0: i32,
    bn: usize,
    ly0: usize = 0,
    ly1: usize = 0,
    live_cnt: u32,
};

inline fn shrinkLive(bs: *BandState) void {
    if (bs.live_cnt == 0) {
        bs.ly0 = 0;
        bs.ly1 = 0;
        return;
    }
    while (bs.ly0 < bs.ly1 and bs.nl[bs.ly0] >= bs.nr[bs.ly0]) bs.ly0 += 1;
    while (bs.ly1 > bs.ly0 and bs.nl[bs.ly1 - 1] >= bs.nr[bs.ly1 - 1]) bs.ly1 -= 1;
}

inline fn subCol(x: f32, rx0: f32, max_g: i32) i32 {
    const t = (x - rx0) * 16.0 - 0.5;
    if (!(t > 0.0)) return 0;
    const max_f: f32 = @floatFromInt(max_g);
    if (t >= max_f) return max_g;
    return @intFromFloat(@ceil(t));
}

inline fn maskRange16(c0: u5, c1: u5) u16 {
    const hi: u32 = (@as(u32, 1) << c1) - 1;
    const lo: u32 = (@as(u32, 1) << c0) - 1;
    return @truncate(hi & ~lo);
}

inline fn killPixelSubrow(
    sub_row: []SubMask,
    acc_row: [][4]u16,
    drow: []const u8,
    x_off: i32,
    px: usize,
    sr: usize,
    kill_mask: u16,
    cur_rgb: [4]u16,
    has_fill: bool,
) void {
    const dead = sub_row[px][sr] & kill_mask;
    if (dead == 0) return;
    sub_row[px][sr] &= ~dead;
    const cnt: u16 = @popCount(dead);
    const col: [4]u16 = if (has_fill) cur_rgb else blk: {
        const off: usize = @intCast(x_off + @as(i32, @intCast(px)));
        const d = drow[off * 4 ..][0..4];
        break :blk .{ d[0], d[1], d[2], d[3] };
    };
    const ap = &acc_row[px];
    ap[0] += cnt * col[0];
    ap[1] += cnt * col[1];
    ap[2] += cnt * col[2];
    ap[3] += cnt * col[3];
}

inline fn killPixelAll(
    sub_row: []SubMask,
    acc_row: [][4]u16,
    drow: []const u8,
    x_off: i32,
    px: usize,
    cur_rgb: [4]u16,
    has_fill: bool,
) void {
    const cnt = subCount(sub_row[px]);
    if (cnt == 0) return;
    sub_row[px] = SUB_ZERO;
    const col: [4]u16 = if (has_fill) cur_rgb else blk: {
        const off: usize = @intCast(x_off + @as(i32, @intCast(px)));
        const d = drow[off * 4 ..][0..4];
        break :blk .{ d[0], d[1], d[2], d[3] };
    };
    const ap = &acc_row[px];
    ap[0] += cnt * col[0];
    ap[1] += cnt * col[1];
    ap[2] += cnt * col[2];
    ap[3] += cnt * col[3];
}

inline fn killSpan(
    sub_row: []SubMask,
    acc_row: [][4]u16,
    drow: []const u8,
    x_off: i32,
    a: i32,
    b: i32,
    sr: usize,
    cur_rgb: [4]u16,
    has_fill: bool,
) void {
    if (b <= a) return;
    const p0: usize = @intCast(a >> 4);
    const p1: usize = @intCast((b - 1) >> 4);
    if (p0 == p1) {
        const c0: u5 = @intCast(a & 15);
        const c1: u5 = @intCast(((b - 1) & 15) + 1);
        killPixelSubrow(sub_row, acc_row, drow, x_off, p0, sr, maskRange16(c0, c1), cur_rgb, has_fill);
        return;
    }
    const c0: u5 = @intCast(a & 15);
    killPixelSubrow(sub_row, acc_row, drow, x_off, p0, sr, maskRange16(c0, 16), cur_rgb, has_fill);
    var px = p0 + 1;
    while (px < p1) : (px += 1) {
        killPixelSubrow(sub_row, acc_row, drow, x_off, px, sr, 0xFFFF, cur_rgb, has_fill);
    }
    const c1: u5 = @intCast(((b - 1) & 15) + 1);
    killPixelSubrow(sub_row, acc_row, drow, x_off, p1, sr, maskRange16(0, c1), cur_rgb, has_fill);
}

inline fn setSpan(sub_row: []SubMask, a: i32, b: i32, sr: usize) void {
    if (b <= a) return;
    const p0: usize = @intCast(a >> 4);
    const p1: usize = @intCast((b - 1) >> 4);
    if (p0 == p1) {
        const c0: u5 = @intCast(a & 15);
        const c1: u5 = @intCast(((b - 1) & 15) + 1);
        sub_row[p0][sr] |= maskRange16(c0, c1);
        return;
    }
    const c0: u5 = @intCast(a & 15);
    sub_row[p0][sr] |= maskRange16(c0, 16);
    var px = p0 + 1;
    while (px < p1) : (px += 1) {
        sub_row[px][sr] = 0xFFFF;
    }
    const c1: u5 = @intCast(((b - 1) & 15) + 1);
    sub_row[p1][sr] |= maskRange16(0, c1);
}

inline fn addCrossing(gpa: std.mem.Allocator, w: *Work, s: usize, x: f32, d: i8, oom: *std.atomic.Value(bool)) void {
    const n = w.cn[s];
    if (n < MAX_CROSS) {
        w.cx[s][n] = x;
        w.cd[s][n] = d;
        w.cn[s] = n + 1;
    } else {
        w.ov[s].append(gpa, .{ .x = x, .d = d }) catch {
            oom.store(true, .release);
            return;
        };
        w.ov_any = true;
    }
}

fn accEdges(
    gpa: std.mem.Allocator,
    w: *Work,
    lines: []const raster.Line,
    y_base: f32,
    nsub: usize,
    oom: *std.atomic.Value(bool),
) void {
    const nsub_f: f32 = @floatFromInt(nsub);
    const nsub_i: i32 = @intCast(nsub);
    for (lines) |l| accOneEdge(gpa, w, l, y_base, nsub_f, nsub_i, oom);
}

inline fn accOneEdge(
    gpa: std.mem.Allocator,
    w: *Work,
    l: raster.Line,
    y_base: f32,
    nsub_f: f32,
    nsub_i: i32,
    oom: *std.atomic.Value(bool),
) void {
    if (l.y0 == l.y1) return;
    if (!std.math.isFinite(l.x0) or !std.math.isFinite(l.y0) or !std.math.isFinite(l.x1) or !std.math.isFinite(l.y1)) return;
    const up = l.y1 > l.y0;
    const ya = if (up) l.y0 else l.y1;
    const yb = if (up) l.y1 else l.y0;
    const xa = if (up) l.x0 else l.x1;
    const xb = if (up) l.x1 else l.x0;
    const dir: i8 = if (up) 1 else -1;
    const ya0 = ya - y_base;
    const yb0 = yb - y_base;
    const f0 = ya0 * 16.0 - 0.5;
    const f1 = yb0 * 16.0 - 0.5;
    if (!(f1 > 0.0) or !(f0 < nsub_f)) return;
    const s0: i32 = if (f0 <= 0.0) 0 else @intFromFloat(@ceil(f0));
    const s1: i32 = if (f1 >= nsub_f) nsub_i else @intFromFloat(@ceil(f1));
    if (s0 >= s1) return;
    const dy = yb - ya;
    const dxdy = (xb - xa) / dy;
    if (!std.math.isFinite(dxdy)) return;
    const ys0 = y_base + (@as(f32, @floatFromInt(s0)) + 0.5) * 0.0625;
    var x = xa + (ys0 - ya) * dxdy;
    const xstep = dxdy * 0.0625;
    var s = s0;
    while (s < s1) : (s += 1) {
        addCrossing(gpa, w, @intCast(s), x, dir, oom);
        x += xstep;
    }
}

inline fn accClipEdge(
    gpa: std.mem.Allocator,
    w: *Work,
    l: raster.Line,
    y_base: f32,
    nsub_f: f32,
    nsub_i: i32,
    band_nl_f: f32,
    band_nr_f: f32,
    w_diff: *[BAND * 16 + 1]i32,
    any_mid: *bool,
    nsub: usize,
    oom: *std.atomic.Value(bool),
) void {
    if (l.y0 == l.y1) return;
    if (!std.math.isFinite(l.x0) or !std.math.isFinite(l.y0) or !std.math.isFinite(l.x1) or !std.math.isFinite(l.y1)) return;
    // estrictamente a la derecha de todo subpíxel vivo de la banda
    if (@min(l.x0, l.x1) > band_nr_f) return;
    const up = l.y1 > l.y0;
    const ya = if (up) l.y0 else l.y1;
    const yb = if (up) l.y1 else l.y0;
    const xa = if (up) l.x0 else l.x1;
    const xb = if (up) l.x1 else l.x0;
    const dir: i8 = if (up) 1 else -1;
    const ya0 = ya - y_base;
    const yb0 = yb - y_base;
    const f0 = ya0 * 16.0 - 0.5;
    const f1 = yb0 * 16.0 - 0.5;
    if (!(f1 > 0.0) or !(f0 < nsub_f)) return;
    const s0: i32 = if (f0 <= 0.0) 0 else @intFromFloat(@ceil(f0));
    const s1: i32 = if (f1 >= nsub_f) nsub_i else @intFromFloat(@ceil(f1));
    if (s0 >= s1) return;
    // estrictamente a la izquierda: solo aporta winding inicial en O(1)
    if (@max(xa, xb) <= band_nl_f) {
        w_diff[@intCast(s0)] += dir;
        w_diff[@intCast(s1)] -= dir;
        return;
    }
    if (!any_mid.*) {
        @memset(w.cn[0..nsub], 0);
        w.ov_any = false;
        any_mid.* = true;
    }
    const dy = yb - ya;
    const dxdy = (xb - xa) / dy;
    if (!std.math.isFinite(dxdy)) return;
    const ys0 = y_base + (@as(f32, @floatFromInt(s0)) + 0.5) * 0.0625;
    var x = xa + (ys0 - ya) * dxdy;
    const xstep = dxdy * 0.0625;
    var s = s0;
    while (s < s1) : (s += 1) {
        addCrossing(gpa, w, @intCast(s), x, dir, oom);
        x += xstep;
    }
}

inline fn sortSubrowStack(cx: *[MAX_CROSS]f32, cd: *[MAX_CROSS]i8, cnt: usize) void {
    if (cnt <= 1) return;
    if (cnt == 2) {
        if (cx[0] > cx[1]) {
            const tx = cx[0];
            cx[0] = cx[1];
            cx[1] = tx;
            const td = cd[0];
            cd[0] = cd[1];
            cd[1] = td;
        }
        return;
    }
    var i: usize = 1;
    while (i < cnt) : (i += 1) {
        const vx = cx[i];
        const vd = cd[i];
        var j = i;
        while (j > 0 and cx[j - 1] > vx) : (j -= 1) {
            cx[j] = cx[j - 1];
            cd[j] = cd[j - 1];
        }
        cx[j] = vx;
        cd[j] = vd;
    }
}

fn crossLess(_: void, a: Cross, b: Cross) bool {
    return a.x < b.x;
}

pub const Onion = struct {
    gpa: std.mem.Allocator,
    mask: *Mask,
    dst: *Pixmap,
    /// recorte (clip_box) al que corresponde la máscara cuando se aplique todo lo guardado
    box: IRect,
    /// recorte ajustado con los bbox exactos tras aplanar cada lote
    tight_box: IRect,
    /// máscara exacta 16×16 de subpíxeles vivos por píxel de `mask.r`
    sub: []SubMask,
    /// suma RGBA de los subpíxeles ya muertos por píxel de `mask.r` (máx. 256·255 = 65280)
    acc: [][4]u16,
    /// por fila de mask.r, en x absoluta: fuera de [nl, nr) no queda ningún subpíxel vivo
    nl: []i32,
    nr: []i32,
    /// color vigente heredado del lote anterior (y usado en `destroy()`)
    batch_rgb: [4]u16 = .{ 0, 0, 0, 255 },
    batch_has_fill: bool = false,
    /// dos lotes: uno se llena (`cur`) mientras el otro se aplica (`proc`, en `job`)
    ops: [2]std.ArrayList(Op) = .{ .empty, .empty },
    lines: [2]std.ArrayList(raster.Line) = .{ .empty, .empty },
    raw_verbs: [2]std.ArrayList(geom.Verb) = .{ .empty, .empty },
    raw_pts: [2]std.ArrayList([2]f64) = .{ .empty, .empty },
    raw_ops: [2]std.ArrayList(u32) = .{ .empty, .empty },
    raw_slots: [2]std.ArrayList(RawSlot) = .{ .empty, .empty },
    oom: std.atomic.Value(bool) = .init(false),
    cur: u1 = 0,
    proc: u1 = 0,
    job: parallel.Async = .{ .func = jobRun },
    /// filas por banda
    bh: usize,
    /// una estructura de cruces por hilo
    work: []Work,
    par: bool = false,

    /// Empieza con la máscara `mask` (sin modificarla hasta `destroy`) y el recorte `box`.
    pub fn create(gpa: std.mem.Allocator, mask: *Mask, dst: *Pixmap, box: IRect, init_clip: ?InitClip) !*Onion {
        const R = mask.r;
        const mw = R.w();
        const mh = R.h();
        const npix = mw * mh;
        const o = try gpa.create(Onion);
        errdefer gpa.destroy(o);
        const sub = try gpa.alloc(SubMask, npix);
        errdefer gpa.free(sub);
        const acc = try gpa.alloc([4]u16, npix);
        errdefer gpa.free(acc);
        const ext = try gpa.alloc(i32, mh * 2);
        errdefer gpa.free(ext);
        const nt = @max(1, parallel.threadCount());
        // unas 24 bandas (las filas vivas no se reparten igual), y no menos de 8 filas. No dependen de
        // cuántos hilos hay: la x de cada arista se va sumando desde el principio de la banda, y con
        // otras bandas se redondea distinto
        const bh = std.math.clamp((mh + 23) / 24, 8, BAND);
        const work = try gpa.alloc(Work, nt);
        errdefer gpa.free(work);
        for (work) |*wk| wk.* = .{};
        errdefer for (work) |*wk| wk.deinit(gpa);
        if (nt > 1 and npix >= (1 << 17)) {
            const ZJob = struct {
                sub: []SubMask,
                acc: [][4]u16,
                mw: usize,
                mh: usize,
                bh: usize,
                fn run(j: *const @This(), bi: usize) void {
                    const ya = bi * j.bh;
                    const yb = @min(j.mh, ya + j.bh);
                    @memset(j.sub[ya * j.mw .. yb * j.mw], SUB_ZERO);
                    @memset(j.acc[ya * j.mw .. yb * j.mw], .{ 0, 0, 0, 0 });
                }
            };
            const zjob = ZJob{ .sub = sub, .acc = acc, .mw = mw, .mh = mh, .bh = bh };
            parallel.forEach((mh + bh - 1) / bh, &zjob, ZJob.run);
        } else {
            @memset(sub, SUB_ZERO);
            @memset(acc, .{ 0, 0, 0, 0 });
        }
        o.* = .{
            .gpa = gpa,
            .mask = mask,
            .dst = dst,
            .box = box,
            .tight_box = box,
            .sub = sub,
            .acc = acc,
            .nl = ext[0..mh],
            .nr = ext[mh..],
            .bh = bh,
            .work = work,
            .par = nt > 1,
        };
        if (init_clip) |ic| {
            var edges = raster.Edges{};
            defer edges.deinit(gpa);
            const path = geom.Path{
                .verbs = .{ .items = @constCast(ic.verbs), .capacity = ic.verbs.len },
                .pts = .{ .items = @constCast(ic.pts), .capacity = ic.pts.len },
            };
            try raster.flattenPathTol(gpa, &path, ic.m, &edges, ONION_FLAT_TOL);
            const rx0: f32 = @floatFromInt(R.x0);
            const max_g: i32 = @intCast(mw * 16);
            const w0 = &o.work[0];
            var yi_base: usize = 0;
            while (yi_base < mh) : (yi_base += BAND) {
                const bn: usize = @min(BAND, mh - yi_base);
                const nsub: usize = bn * 16;
                @memset(w0.cn[0..nsub], 0);
                w0.ov_any = false;
                defer if (w0.ov_any) for (0..nsub) |s| w0.ov[s].clearRetainingCapacity();
                const y_base: f32 = @floatFromInt(R.y0 + @as(i32, @intCast(yi_base)));
                accEdges(gpa, w0, edges.lines.items, y_base, nsub, &o.oom);
                var tmp_ov: std.ArrayList(Cross) = .empty;
                defer tmp_ov.deinit(gpa);
                for (0..bn) |k| {
                    const sub_row = o.sub[(yi_base + k) * mw ..][0..mw];
                    for (0..16) |sr| {
                        const s = k * 16 + sr;
                        const cnt: usize = w0.cn[s];
                        const has_ov = w0.ov_any and w0.ov[s].items.len > 0;
                        if (cnt == 0 and !has_ov) continue;
                        var wind: i32 = 0;
                        var in_start: i32 = 0;
                        var was_inside = false;
                        if (!has_ov) {
                            sortSubrowStack(&w0.cx[s], &w0.cd[s], cnt);
                            for (0..cnt) |ci| {
                                const g = subCol(w0.cx[s][ci], rx0, max_g);
                                wind += w0.cd[s][ci];
                                const now_inside = if (ic.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                                if (!was_inside and now_inside) {
                                    in_start = g;
                                } else if (was_inside and !now_inside) {
                                    if (g > in_start) setSpan(sub_row, in_start, g, sr);
                                }
                                was_inside = now_inside;
                            }
                        } else {
                            tmp_ov.clearRetainingCapacity();
                            tmp_ov.ensureTotalCapacity(gpa, cnt + w0.ov[s].items.len) catch {
                                o.oom.store(true, .release);
                                continue;
                            };
                            for (0..cnt) |ci| tmp_ov.appendAssumeCapacity(.{ .x = w0.cx[s][ci], .d = w0.cd[s][ci] });
                            tmp_ov.appendSliceAssumeCapacity(w0.ov[s].items);
                            std.mem.sort(Cross, tmp_ov.items, {}, crossLess);
                            for (tmp_ov.items) |cr| {
                                const g = subCol(cr.x, rx0, max_g);
                                wind += cr.d;
                                const now_inside = if (ic.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                                if (!was_inside and now_inside) {
                                    in_start = g;
                                } else if (was_inside and !now_inside) {
                                    if (g > in_start) setSpan(sub_row, in_start, g, sr);
                                }
                                was_inside = now_inside;
                            }
                        }
                        if (was_inside and max_g > in_start) setSpan(sub_row, in_start, max_g, sr);
                    }
                }
            }
            if (o.oom.load(.acquire)) return error.OutOfMemory;
            var pxb: [4]u8 = .{ 0, 0, 0, 0 };
            canvas.compositeSolid(&pxb, ic.fill_rgb, &[_]f32{1}, .normal);
            o.batch_has_fill = ic.filled;
            o.batch_rgb = .{ pxb[0], pxb[1], pxb[2], 255 };
            const fill1_255 = [4]f32{ ic.fill_rgb[0] * 255.0, ic.fill_rgb[1] * 255.0, ic.fill_rgb[2] * 255.0, 255.0 };
            const x_off = R.x0 - dst.r.x0;
            const InitJob = struct {
                o: *Onion,
                filled: bool,
                fill1_255: [4]f32,
                x_off: i32,
                fn run(j: *const @This(), bi: usize) void {
                    const oo = j.o;
                    const rr = oo.mask.r;
                    const w = rr.w();
                    const ya = bi * oo.bh;
                    const yb = @min(rr.h(), ya + oo.bh);
                    for (ya..yb) |yi| {
                        const mrow = oo.mask.data[yi * w ..][0..w];
                        const srow = oo.sub[yi * w ..][0..w];
                        const arow = oo.acc[yi * w ..][0..w];
                        const drow = oo.dst.row(rr.y0 + @as(i32, @intCast(yi)));
                        for (0..w) |xi| {
                            const m0 = mrow[xi];
                            const live = subCount(srow[xi]);
                            if (m0 == 0 and live == 0) continue;
                            if (live != 0 and m0 == 0) mrow[xi] = 1;
                            const dead_cnt: u16 = 256 - live;
                            if (dead_cnt == 0) continue;
                            const d = drow[@as(usize, @intCast(j.x_off + @as(i32, @intCast(xi)))) * 4 ..][0..4];
                            var bg: [4]u16 = undefined;
                            if (!j.filled or m0 == 0 or m0 == 255) {
                                bg = .{ d[0], d[1], d[2], d[3] };
                            } else {
                                const al: f32 = @as(f32, @floatFromInt(m0)) * (1.0 / 255.0);
                                const inv_k: f32 = 1.0 / (1.0 - al);
                                inline for (0..4) |ch| {
                                    const bg_f = (@as(f32, @floatFromInt(d[ch])) - al * j.fill1_255[ch]) * inv_k;
                                    bg[ch] = @intFromFloat(std.math.clamp(bg_f + 0.5, 0.0, 255.0));
                                }
                            }
                            arow[xi] = .{ dead_cnt * bg[0], dead_cnt * bg[1], dead_cnt * bg[2], dead_cnt * bg[3] };
                        }
                    }
                }
            };
            const ijob = InitJob{ .o = o, .filled = ic.filled, .fill1_255 = fill1_255, .x_off = x_off };
            const nb_i = (mh + bh - 1) / bh;
            if (o.par and npix >= (1 << 17) and nb_i > 1) {
                parallel.forEach(nb_i, &ijob, InitJob.run);
            } else {
                for (0..nb_i) |bi| ijob.run(bi);
            }
        } else {
            const x_off = R.x0 - dst.r.x0;
            const ElseJob = struct {
                o: *Onion,
                x_off: i32,
                fn run(j: *const @This(), bi: usize) void {
                    const oo = j.o;
                    const rr = oo.mask.r;
                    const w = rr.w();
                    const ya = bi * oo.bh;
                    const yb = @min(rr.h(), ya + oo.bh);
                    for (ya..yb) |yi| {
                        const mrow = oo.mask.data[yi * w ..][0..w];
                        const srow = oo.sub[yi * w ..][0..w];
                        const arow = oo.acc[yi * w ..][0..w];
                        const drow = oo.dst.row(rr.y0 + @as(i32, @intCast(yi)));
                        for (0..w) |xi| {
                            const m0 = mrow[xi];
                            if (m0 == 0) continue;
                            if (m0 == 255) {
                                srow[xi] = SUB_FULL;
                            } else {
                                const k: usize = (@as(usize, m0) * 256 + 127) / 255;
                                srow[xi] = MASK256[k];
                                if (k < 256) {
                                    const dead_cnt: u16 = @intCast(256 - k);
                                    const d = drow[@as(usize, @intCast(j.x_off + @as(i32, @intCast(xi)))) * 4 ..][0..4];
                                    arow[xi] = .{ dead_cnt * d[0], dead_cnt * d[1], dead_cnt * d[2], dead_cnt * d[3] };
                                }
                            }
                        }
                    }
                }
            };
            const ejob = ElseJob{ .o = o, .x_off = x_off };
            const nb_e = (mh + bh - 1) / bh;
            if (o.par and npix >= (1 << 17) and nb_e > 1) {
                parallel.forEach(nb_e, &ejob, ElseJob.run);
            } else {
                for (0..nb_e) |bi| ejob.run(bi);
            }
            o.batch_has_fill = false;
        }
        // tramos vivos de partida (en paralelo si el lienzo es grande)
        const SpanJob = struct {
            o: *Onion,
            fn run(j: *const @This(), bi: usize) void {
                const oo = j.o;
                const rr = oo.mask.r;
                const w = rr.w();
                const ya = bi * oo.bh;
                const yb = @min(rr.h(), ya + oo.bh);
                for (ya..yb) |yi| {
                    const srow = oo.sub[yi * w ..][0..w];
                    var a: usize = 0;
                    while (a < w and subEmpty(srow[a])) a += 1;
                    var b: usize = w;
                    while (b > a and subEmpty(srow[b - 1])) b -= 1;
                    if (b <= a) {
                        oo.nl[yi] = 0;
                        oo.nr[yi] = 0;
                    } else {
                        oo.nl[yi] = rr.x0 + @as(i32, @intCast(a));
                        oo.nr[yi] = rr.x0 + @as(i32, @intCast(b));
                    }
                }
            }
        };
        const sjob = SpanJob{ .o = o };
        const nb_s = (mh + bh - 1) / bh;
        if (o.par and npix >= (1 << 17) and nb_s > 1) {
            parallel.forEach(nb_s, &sjob, SpanJob.run);
        } else {
            for (0..nb_s) |bi| sjob.run(bi);
        }
        return o;
    }

    noinline fn freeAll(o: *Onion) void {
        const gpa = o.gpa;
        const mh = o.mask.r.h();
        for (o.work) |*wk| wk.deinit(gpa);
        gpa.free(o.work);
        for (&o.ops) |*l| l.deinit(gpa);
        for (&o.lines) |*l| l.deinit(gpa);
        for (&o.raw_verbs) |*l| l.deinit(gpa);
        for (&o.raw_pts) |*l| l.deinit(gpa);
        for (&o.raw_ops) |*l| l.deinit(gpa);
        for (&o.raw_slots) |*l| {
            for (l.items) |*s| s.deinit(gpa);
            l.deinit(gpa);
        }
        gpa.free(o.nl.ptr[0 .. mh * 2]);
        gpa.free(o.sub);
        gpa.free(o.acc);
        gpa.destroy(o);
    }

    /// Aplica lo guardado, vuelca la media 4×4 a `dst` y actualiza `mask`, y libera.
    pub noinline fn destroy(o: *Onion) error{OutOfMemory}!IRect {
        const mh = o.mask.r.h();
        defer o.freeAll();
        o.kick(true);
        if (o.oom.load(.acquire)) return error.OutOfMemory;
        const tb = o.tight_box;
        const R = o.mask.r;
        const mw = R.w();
        const x_off = R.x0 - o.dst.r.x0;
        const has_fill = o.batch_has_fill;
        const brgb = o.batch_rgb;
        const FlushJob = struct {
            o: *Onion,
            x_off: i32,
            has_fill: bool,
            brgb: [4]u16,
            fn run(j: *const @This(), bi: usize) void {
                const oo = j.o;
                const rr = oo.mask.r;
                const w = rr.w();
                const ya = bi * oo.bh;
                const yb = @min(rr.h(), ya + oo.bh);
                for (ya..yb) |yi| {
                    const mrow = oo.mask.data[yi * w ..][0..w];
                    const srow = oo.sub[yi * w ..][0..w];
                    const arow = oo.acc[yi * w ..][0..w];
                    const drow = oo.dst.row(rr.y0 + @as(i32, @intCast(yi)));
                    var row_wrote = false;
                    for (0..w) |xi| {
                        if (mrow[xi] == 0) continue;
                        row_wrote = true;
                        const live_cnt: u32 = subCount(srow[xi]);
                        var sum = [4]u32{ arow[xi][0], arow[xi][1], arow[xi][2], arow[xi][3] };
                        const d = drow[@as(usize, @intCast(j.x_off + @as(i32, @intCast(xi)))) * 4 ..][0..4];
                        if (live_cnt > 0) {
                            const col: [4]u32 = if (j.has_fill) .{ j.brgb[0], j.brgb[1], j.brgb[2], j.brgb[3] } else .{ d[0], d[1], d[2], d[3] };
                            sum[0] += live_cnt * col[0];
                            sum[1] += live_cnt * col[1];
                            sum[2] += live_cnt * col[2];
                            sum[3] += live_cnt * col[3];
                        }
                        d[0] = @intCast((sum[0] + 128) >> 8);
                        d[1] = @intCast((sum[1] + 128) >> 8);
                        d[2] = @intCast((sum[2] + 128) >> 8);
                        d[3] = @intCast((sum[3] + 128) >> 8);
                        if (oo.dst.fdata) |fd| {
                            const fy: usize = @intCast((rr.y0 + @as(i32, @intCast(yi))) - oo.dst.r.y0);
                            const fx: usize = @intCast(j.x_off + @as(i32, @intCast(xi)));
                            const fpx = fd[(fy * oo.dst.r.w() + fx) * 4 ..][0..4];
                            inline for (0..4) |ch| fpx[ch] = @as(f32, @floatFromInt(sum[ch])) * (1.0 / 256.0);
                        }
                        mrow[xi] = @intCast((live_cnt * 255 + 128) >> 8);
                    }
                    if (row_wrote) {
                        if (oo.dst.dirty) |dr| dr[@intCast((rr.y0 + @as(i32, @intCast(yi))) - oo.dst.r.y0)] = 1;
                    }
                }
            }
        };
        const fjob = FlushJob{ .o = o, .x_off = x_off, .has_fill = has_fill, .brgb = brgb };
        const nb_f = (mh + o.bh - 1) / o.bh;
        if (o.par and mw * mh >= (1 << 17) and nb_f > 1) {
            parallel.forEach(nb_f, &fjob, FlushJob.run);
        } else {
            for (0..nb_f) |bi| fjob.run(bi);
        }
        return tb;
    }

    /// Recorte con `edges` (regla `rule`) en `region` (el clip_box nuevo, dentro del anterior).
    pub fn clip(o: *Onion, edges: *const raster.Edges, rule: raster.FillRule, region: IRect) !void {
        const n = edges.lines.items.len;
        if (o.ops[o.cur].items.len >= BATCH_OPS or o.lines[o.cur].items.len + n > BATCH_LINES) {
            o.kick(false);
            if (o.oom.load(.acquire)) return error.OutOfMemory;
        }
        const lines = &o.lines[o.cur];
        const l0: u32 = @intCast(lines.items.len);
        try lines.appendSlice(o.gpa, edges.lines.items);
        try o.ops[o.cur].append(o.gpa, .{ .region = region, .l0 = l0, .l1 = @intCast(lines.items.len), .rule = rule, .fill = false });
        o.box = region;
    }

    /// Recorte con trazado sin aplanar: se aplana en paralelo en la fase A de `run`.
    pub fn clipRaw(o: *Onion, path: *const geom.Path, m: geom.Matrix, rule: raster.FillRule, region: IRect) !void {
        const nv = path.verbs.items.len;
        const np = path.pts.items.len;
        if (o.ops[o.cur].items.len >= BATCH_OPS or o.raw_verbs[o.cur].items.len + nv > BATCH_VERBS) {
            o.kick(false);
            if (o.oom.load(.acquire)) return error.OutOfMemory;
        }
        const rv = &o.raw_verbs[o.cur];
        const rp = &o.raw_pts[o.cur];
        const raw_idx: u32 = @intCast(o.raw_ops[o.cur].items.len);
        const op_idx: u32 = @intCast(o.ops[o.cur].items.len);
        if (o.raw_slots[o.cur].items.len <= raw_idx) try o.raw_slots[o.cur].append(o.gpa, .{});
        try o.raw_ops[o.cur].ensureUnusedCapacity(o.gpa, 1);
        try o.ops[o.cur].ensureUnusedCapacity(o.gpa, 1);
        const v0: u32 = @intCast(rv.items.len);
        const p0: u32 = @intCast(rp.items.len);
        try rv.appendSlice(o.gpa, path.verbs.items);
        try rp.appendSlice(o.gpa, path.pts.items);
        o.raw_ops[o.cur].appendAssumeCapacity(op_idx);
        o.ops[o.cur].appendAssumeCapacity(.{
            .region = region,
            .rule = rule,
            .fill = false,
            .raw_idx = raw_idx,
            .v0 = v0,
            .v1 = v0 + @as(u32, @intCast(nv)),
            .p0 = p0,
            .p1 = p0 + @as(u32, @intCast(np)),
            .m = m,
        });
        o.box = region;
    }

    /// Relleno liso opaco (alfa 1, Normal) que cubre todo el recorte, con color `rgb`.
    pub fn fill(o: *Onion, rgb: [3]f32) !void {
        if (o.ops[o.cur].items.len >= BATCH_OPS) {
            o.kick(false);
            if (o.oom.load(.acquire)) return error.OutOfMemory;
        }
        var pxb: [4]u8 = .{ 0, 0, 0, 0 };
        canvas.compositeSolid(&pxb, rgb, &[_]f32{1}, .normal);
        try o.ops[o.cur].append(o.gpa, .{ .region = o.box, .fill = true, .rgb8 = .{ pxb[0], pxb[1], pxb[2] } });
    }

    /// Espera al lote anterior y lanza el que se está llenando (con `now`, lo aplica ya aquí).
    fn kick(o: *Onion, now: bool) void {
        o.job.wait();
        const n = o.ops[o.cur].items.len;
        if (n == 0) return;
        o.proc = o.cur;
        o.cur ^= 1;
        if (now) o.run() else o.job.start();
    }

    fn jobRun(a: *parallel.Async) void {
        const o: *Onion = @alignCast(@fieldParentPtr("job", a));
        o.run();
    }

    /// Aplica el lote `proc`, aplanando trazados (fase A) y aplicando por bandas de filas (fase B).
    fn run(o: *Onion) void {
        defer {
            o.ops[o.proc].clearRetainingCapacity();
            o.lines[o.proc].clearRetainingCapacity();
            o.raw_verbs[o.proc].clearRetainingCapacity();
            o.raw_pts[o.proc].clearRetainingCapacity();
            o.raw_ops[o.proc].clearRetainingCapacity();
        }
        if (o.oom.load(.acquire)) return;
        const nraw = o.raw_ops[o.proc].items.len;
        if (nraw > 0) {
            if (o.par and nraw >= 8) {
                parallel.forEach(nraw, o, flattenOne);
            } else for (0..nraw) |ri| o.flattenOne(ri);
        }
        if (o.oom.load(.acquire)) return;
        for (o.ops[o.proc].items) |*op| {
            if (op.fill) {
                op.region = o.tight_box;
            } else {
                op.region = o.tight_box.intersect(op.region);
                o.tight_box = op.region;
            }
        }
        const nb = (o.mask.r.h() + o.bh - 1) / o.bh;
        if (o.par and o.ops[o.proc].items.len >= PAR_MIN_OPS and nb > 1) {
            parallel.forEachWorker(nb, o, band);
        } else for (0..nb) |bi| o.band(0, bi);
        // actualizar el color vigente tras la fase B para el siguiente lote y `destroy()`
        const items = o.ops[o.proc].items;
        var i = items.len;
        while (i > 0) {
            i -= 1;
            if (items[i].fill) {
                o.batch_rgb = .{ items[i].rgb8[0], items[i].rgb8[1], items[i].rgb8[2], 255 };
                o.batch_has_fill = true;
                break;
            }
        }
    }

    fn flattenOne(o: *Onion, ri: usize) void {
        const op = &o.ops[o.proc].items[o.raw_ops[o.proc].items[ri]];
        const slot = &o.raw_slots[o.proc].items[ri];
        const e = &slot.edges;
        e.reset();
        slot.binned = false;
        const verbs = o.raw_verbs[o.proc].items[op.v0..op.v1];
        const pts = o.raw_pts[o.proc].items[op.p0..op.p1];
        const path = geom.Path{
            .verbs = .{ .items = verbs, .capacity = verbs.len },
            .pts = .{ .items = pts, .capacity = pts.len },
        };
        raster.flattenPathTol(o.gpa, &path, op.m, e, ONION_FLAT_TOL) catch {
            e.reset();
            o.oom.store(true, .release);
            op.region = .{};
            return;
        };
        op.region = if (e.lines.items.len == 0) .{} else op.region.intersect(e.bbox());
        const nb = (o.mask.r.h() + o.bh - 1) / o.bh;
        if (nb > 1 and nb <= MAX_BINS and e.lines.items.len >= 32 and e.lines.items.len <= 65535) {
            const R = o.mask.r;
            const ry0: f32 = @floatFromInt(R.y0);
            const ry1: f32 = @floatFromInt(R.y1);
            const bh = o.bh;
            var cnt = [_]u32{0} ** MAX_BINS;
            var ok = true;
            for (e.lines.items) |l| {
                if (!std.math.isFinite(l.y0) or !std.math.isFinite(l.y1)) {
                    ok = false;
                    break;
                }
                const lo = @min(l.y0, l.y1);
                const hi = @max(l.y0, l.y1);
                if (!(hi > ry0 and lo < ry1)) continue;
                const b0: usize = if (lo <= ry0) 0 else @min(nb - 1, @as(usize, @intFromFloat(@floor(lo - ry0))) / bh);
                const b1: usize = if (hi >= ry1) nb - 1 else @min(nb - 1, @as(usize, @intFromFloat(@floor(hi - ry0))) / bh);
                for (b0 .. b1 + 1) |b| cnt[b] += 1;
            }
            if (!ok) return;
            slot.bin_off[0] = 0;
            for (0..nb) |b| slot.bin_off[b + 1] = slot.bin_off[b] + cnt[b];
            const total = slot.bin_off[nb];
            slot.bin_idx.resize(o.gpa, total) catch {
                slot.binned = false;
                return;
            };
            var cur: [MAX_BINS]u32 = undefined;
            @memcpy(cur[0..nb], slot.bin_off[0..nb]);
            for (e.lines.items, 0..) |l, li| {
                const lo = @min(l.y0, l.y1);
                const hi = @max(l.y0, l.y1);
                if (!(hi > ry0 and lo < ry1)) continue;
                const b0: usize = if (lo <= ry0) 0 else @min(nb - 1, @as(usize, @intFromFloat(@floor(lo - ry0))) / bh);
                const b1: usize = if (hi >= ry1) nb - 1 else @min(nb - 1, @as(usize, @intFromFloat(@floor(hi - ry0))) / bh);
                for (b0 .. b1 + 1) |b| {
                    slot.bin_idx.items[cur[b]] = @intCast(li);
                    cur[b] += 1;
                }
            }
            slot.binned = true;
        }
    }

    fn band(o: *Onion, wk: usize, bi: usize) void {
        if (o.oom.load(.acquire)) return;
        const R = o.mask.r;
        const w = &o.work[wk];
        const by0 = R.y0 + @as(i32, @intCast(bi * o.bh));
        const by1 = @min(R.y1, by0 + @as(i32, @intCast(o.bh)));
        const yi0: usize = @intCast(by0 - R.y0);
        const bn: usize = @intCast(by1 - by0);
        var bs = BandState{ .by0 = by0, .bn = bn, .live_cnt = 0 };
        @memcpy(bs.nl[0..bn], o.nl[yi0..][0..bn]);
        @memcpy(bs.nr[0..bn], o.nr[yi0..][0..bn]);
        for (0..bn) |k| {
            if (bs.nl[k] < bs.nr[k]) {
                if (bs.live_cnt == 0) bs.ly0 = k;
                bs.ly1 = k + 1;
                bs.live_cnt += 1;
            }
        }
        if (bs.live_cnt == 0) return;
        var cur_rgb = o.batch_rgb;
        var has_fill = o.batch_has_fill;
        for (o.ops[o.proc].items) |*op| {
            if (bs.live_cnt == 0) break;
            if (op.fill) {
                cur_rgb = .{ op.rgb8[0], op.rgb8[1], op.rgb8[2], 255 };
                has_fill = true;
            } else o.clipRows(w, &bs, op, bi, by0, by1, cur_rgb, has_fill);
        }
        @memcpy(o.nl[yi0..][0..bn], bs.nl[0..bn]);
        @memcpy(o.nr[yi0..][0..bn], bs.nr[0..bn]);
    }

    fn killRow(o: *Onion, bs: *BandState, y: i32, cur_rgb: [4]u16, has_fill: bool) void {
        const R = o.mask.r;
        const mw = R.w();
        const yi: usize = @intCast(y - R.y0);
        const li: usize = @intCast(y - bs.by0);
        const nl = bs.nl[li];
        const nr = bs.nr[li];
        if (nl >= nr) return;
        const sub_row = o.sub[yi * mw ..][0..mw];
        const acc_row = o.acc[yi * mw ..][0..mw];
        const drow = o.dst.row(y);
        const x_off = R.x0 - o.dst.r.x0;
        const p0: usize = @intCast(nl - R.x0);
        const p1: usize = @intCast(nr - R.x0);
        var px = p0;
        while (px < p1) : (px += 1) {
            killPixelAll(sub_row, acc_row, drow, x_off, px, cur_rgb, has_fill);
        }
        bs.nl[li] = 0;
        bs.nr[li] = 0;
        bs.live_cnt -= 1;
    }

    /// Un recorte en las filas [by0, by1).
    fn clipRows(o: *Onion, w: *Work, bs: *BandState, op: *const Op, bi: usize, by0: i32, by1: i32, cur_rgb: [4]u16, has_fill: bool) void {
        const R = o.mask.r;
        const mw = R.w();
        const rx0: f32 = @floatFromInt(R.x0);
        const max_g: i32 = @intCast(mw * 16);
        const x_off = R.x0 - o.dst.r.x0;
        const region = op.region;
        const ry0 = @max(by0, region.y0);
        const ry1 = @min(by1, region.y1);
        if (bs.live_cnt == 0) return;
        const active_lo = by0 + @as(i32, @intCast(bs.ly0));
        const active_hi = by0 + @as(i32, @intCast(bs.ly1));
        // filas vivas de la banda fuera del recorte nuevo: fijar con el color vigente
        if (active_lo < ry0 or active_hi > ry1) {
            var y = active_lo;
            while (y < @min(active_hi, ry0)) : (y += 1) {
                const li: usize = @intCast(y - bs.by0);
                if (bs.nl[li] < bs.nr[li]) o.killRow(bs, y, cur_rgb, has_fill);
            }
            y = @max(active_lo, ry1);
            while (y < active_hi) : (y += 1) {
                const li: usize = @intCast(y - bs.by0);
                if (bs.nl[li] < bs.nr[li]) o.killRow(bs, y, cur_rgb, has_fill);
            }
            shrinkLive(bs);
            if (bs.live_cnt == 0) return;
        }
        const y0 = @max(by0 + @as(i32, @intCast(bs.ly0)), region.y0);
        const y1 = @min(by0 + @as(i32, @intCast(bs.ly1)), region.y1);
        if (y0 >= y1) return;
        const n: usize = @intCast(y1 - y0);
        const li0: usize = @intCast(y0 - bs.by0);
        var band_nl: i32 = std.math.maxInt(i32);
        var band_nr: i32 = std.math.minInt(i32);
        for (0..n) |k| {
            const nl = bs.nl[li0 + k];
            const nr = bs.nr[li0 + k];
            if (nl < nr) {
                band_nl = @min(band_nl, nl);
                band_nr = @max(band_nr, nr);
            }
        }
        if (band_nl >= band_nr) return;
        const band_nl_f: f32 = @as(f32, @floatFromInt(band_nl)) + 0.03125;
        const band_nr_f: f32 = @as(f32, @floatFromInt(band_nr)) - 0.03125;
        const nsub = n * 16;
        var w_diff: [BAND * 16 + 1]i32 = undefined;
        @memset(w_diff[0 .. nsub + 1], 0);
        var any_mid = false;
        defer if (any_mid and w.ov_any) for (0..nsub) |s| w.ov[s].clearRetainingCapacity();
        const y_base: f32 = @floatFromInt(y0);
        const nsub_f: f32 = @floatFromInt(nsub);
        const nsub_i: i32 = @intCast(nsub);
        if (op.raw_idx != NONE and o.raw_slots[o.proc].items[op.raw_idx].binned) {
            const slot = &o.raw_slots[o.proc].items[op.raw_idx];
            const lslice = slot.edges.lines.items;
            for (slot.bin_idx.items[slot.bin_off[bi]..slot.bin_off[bi + 1]]) |idx| {
                accClipEdge(o.gpa, w, lslice[idx], y_base, nsub_f, nsub_i, band_nl_f, band_nr_f, &w_diff, &any_mid, nsub, &o.oom);
            }
        } else {
            const lines = if (op.raw_idx != NONE) o.raw_slots[o.proc].items[op.raw_idx].edges.lines.items else o.lines[o.proc].items[op.l0..op.l1];
            for (lines) |l| accClipEdge(o.gpa, w, l, y_base, nsub_f, nsub_i, band_nl_f, band_nr_f, &w_diff, &any_mid, nsub, &o.oom);
        }
        if (!any_mid) {
            var wind: i32 = 0;
            var all_in = true;
            for (0..nsub) |s| {
                wind += w_diff[s];
                const in = if (op.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                if (!in) {
                    all_in = false;
                    break;
                }
            }
            if (all_in) return;
            wind = 0;
            var row_emptied = false;
            for (0..n) |k| {
                const li = li0 + k;
                const nl = bs.nl[li];
                const nr = bs.nr[li];
                if (nl >= nr) {
                    inline for (0..16) |sr| wind += w_diff[k * 16 + sr];
                    continue;
                }
                const yr = y0 + @as(i32, @intCast(k));
                const yi: usize = @intCast(yr - R.y0);
                const sub_row = o.sub[yi * mw ..][0..mw];
                const acc_row = o.acc[yi * mw ..][0..mw];
                const drow = o.dst.row(yr);
                const live_g0: i32 = (nl - R.x0) * 16;
                const live_g1: i32 = (nr - R.x0) * 16;
                var killed_any = false;
                for (0..16) |sr| {
                    wind += w_diff[k * 16 + sr];
                    const in = if (op.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                    if (!in) {
                        killSpan(sub_row, acc_row, drow, x_off, live_g0, live_g1, sr, cur_rgb, has_fill);
                        killed_any = true;
                    }
                }
                if (killed_any) {
                    var a = nl;
                    var b = nr;
                    while (a < b and subEmpty(sub_row[@intCast(a - R.x0)])) a += 1;
                    while (b > a and subEmpty(sub_row[@intCast(b - 1 - R.x0)])) b -= 1;
                    if (b <= a) {
                        bs.nl[li] = 0;
                        bs.nr[li] = 0;
                        bs.live_cnt -= 1;
                        row_emptied = true;
                    } else {
                        bs.nl[li] = a;
                        bs.nr[li] = b;
                    }
                }
            }
            if (row_emptied) shrinkLive(bs);
            return;
        }
        var tmp_ov: std.ArrayList(Cross) = .empty;
        defer tmp_ov.deinit(o.gpa);
        var wind0: i32 = 0;
        var row_emptied = false;
        for (0..n) |k| {
            const li = li0 + k;
            const nl = bs.nl[li];
            const nr = bs.nr[li];
            if (nl >= nr) {
                inline for (0..16) |sr| wind0 += w_diff[k * 16 + sr];
                continue;
            }
            const yr = y0 + @as(i32, @intCast(k));
            const yi: usize = @intCast(yr - R.y0);
            const sub_row = o.sub[yi * mw ..][0..mw];
            const acc_row = o.acc[yi * mw ..][0..mw];
            const drow = o.dst.row(yr);
            const live_g0: i32 = (nl - R.x0) * 16;
            const live_g1: i32 = (nr - R.x0) * 16;
            var killed_any = false;
            for (0..16) |sr| {
                const s = k * 16 + sr;
                wind0 += w_diff[s];
                const start_in = if (op.rule == .nonzero) wind0 != 0 else (wind0 & 1) != 0;
                const cnt: usize = w.cn[s];
                const has_ov = w.ov_any and w.ov[s].items.len > 0;
                if (cnt == 0 and !has_ov) {
                    if (!start_in) {
                        killSpan(sub_row, acc_row, drow, x_off, live_g0, live_g1, sr, cur_rgb, has_fill);
                        killed_any = true;
                    }
                    continue;
                }
                if (cnt == 1 and !has_ov) {
                    const end_wind = wind0 + w.cd[s][0];
                    const end_in = if (op.rule == .nonzero) end_wind != 0 else (end_wind & 1) != 0;
                    if (start_in and end_in) continue;
                    if (!start_in and !end_in) {
                        killSpan(sub_row, acc_row, drow, x_off, live_g0, live_g1, sr, cur_rgb, has_fill);
                        killed_any = true;
                        continue;
                    }
                    const g = subCol(w.cx[s][0], rx0, max_g);
                    if (!start_in and end_in) {
                        if (g > live_g0) {
                            killSpan(sub_row, acc_row, drow, x_off, live_g0, @min(g, live_g1), sr, cur_rgb, has_fill);
                            killed_any = true;
                        }
                    } else if (g < live_g1) {
                        killSpan(sub_row, acc_row, drow, x_off, @max(g, live_g0), live_g1, sr, cur_rgb, has_fill);
                        killed_any = true;
                    }
                    continue;
                }
                var wind: i32 = wind0;
                var out_start: i32 = live_g0;
                var was_inside = start_in;
                if (!has_ov) {
                    sortSubrowStack(&w.cx[s], &w.cd[s], cnt);
                    for (0..cnt) |ci| {
                        const g = subCol(w.cx[s][ci], rx0, max_g);
                        wind += w.cd[s][ci];
                        const now_inside = if (op.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                        if (!was_inside and now_inside) {
                            const end = @min(g, live_g1);
                            if (end > out_start) {
                                killSpan(sub_row, acc_row, drow, x_off, out_start, end, sr, cur_rgb, has_fill);
                                killed_any = true;
                            }
                        } else if (was_inside and !now_inside) {
                            out_start = @max(g, live_g0);
                        }
                        was_inside = now_inside;
                    }
                } else {
                    tmp_ov.clearRetainingCapacity();
                    tmp_ov.ensureTotalCapacity(o.gpa, cnt + w.ov[s].items.len) catch {
                        o.oom.store(true, .release);
                        continue;
                    };
                    for (0..cnt) |ci| tmp_ov.appendAssumeCapacity(.{ .x = w.cx[s][ci], .d = w.cd[s][ci] });
                    tmp_ov.appendSliceAssumeCapacity(w.ov[s].items);
                    std.mem.sort(Cross, tmp_ov.items, {}, crossLess);
                    for (tmp_ov.items) |cr| {
                        const g = subCol(cr.x, rx0, max_g);
                        wind += cr.d;
                        const now_inside = if (op.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                        if (!was_inside and now_inside) {
                            const end = @min(g, live_g1);
                            if (end > out_start) {
                                killSpan(sub_row, acc_row, drow, x_off, out_start, end, sr, cur_rgb, has_fill);
                                killed_any = true;
                            }
                        } else if (was_inside and !now_inside) {
                            out_start = @max(g, live_g0);
                        }
                        was_inside = now_inside;
                    }
                }
                if (!was_inside and live_g1 > out_start) {
                    killSpan(sub_row, acc_row, drow, x_off, out_start, live_g1, sr, cur_rgb, has_fill);
                    killed_any = true;
                }
            }
            if (killed_any) {
                var a = nl;
                var b = nr;
                while (a < b and subEmpty(sub_row[@intCast(a - R.x0)])) a += 1;
                while (b > a and subEmpty(sub_row[@intCast(b - 1 - R.x0)])) b -= 1;
                if (b <= a) {
                    bs.nl[li] = 0;
                    bs.nr[li] = 0;
                    bs.live_cnt -= 1;
                    row_emptied = true;
                } else {
                    bs.nl[li] = a;
                    bs.nr[li] = b;
                }
            }
        }
        if (row_emptied) shrinkLive(bs);
    }
};

test "onion: propaga OutOfMemory sin fugas" {
    const gpa = std.testing.allocator;
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 };
    var dst = try Pixmap.init(gpa, rect);
    defer dst.deinit(gpa);
    var mask = try Mask.init(gpa, rect, 255);
    defer mask.deinit(gpa);
    @memset(mask.data, 255);

    var path = geom.Path{};
    defer path.deinit(gpa);
    try path.moveTo(gpa, 1, 1);
    try path.lineTo(gpa, 15, 1);
    try path.lineTo(gpa, 15, 15);
    try path.lineTo(gpa, 1, 15);
    try path.close(gpa);

    // Probar que cualquier fallo de reserva en flattenOne se propaga como error.OutOfMemory
    var fail = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
    const o = try Onion.create(fail.allocator(), mask, &dst, rect, null);
    // Forzar OOM en la siguiente reserva (flattenOne dentro de destroy/run).
    fail.fail_index = fail.alloc_index;
    o.clipRaw(&path, .identity, .nonzero, rect) catch |e| {
        try std.testing.expectEqual(error.OutOfMemory, e);
        _ = o.destroy() catch {};
        return;
    };
    const res = o.destroy();
    try std.testing.expectError(error.OutOfMemory, res);
}

test "onion: propaga OOM en run/flattenOne al vaciar" {
    const gpa = std.testing.allocator;
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 };
    var dst = try Pixmap.init(gpa, rect);
    defer dst.deinit(gpa);
    var mask = try Mask.init(gpa, rect, 255);
    defer mask.deinit(gpa);
    @memset(mask.data, 255);

    var path = geom.Path{};
    defer path.deinit(gpa);
    try path.moveTo(gpa, 1, 1);
    try path.lineTo(gpa, 15, 1);
    try path.lineTo(gpa, 15, 15);
    try path.lineTo(gpa, 1, 15);
    try path.close(gpa);

    var fail = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
    const o = try Onion.create(fail.allocator(), mask, &dst, rect, null);
    try o.clipRaw(&path, .identity, .nonzero, rect);
    // Ahora todas las reservas en clipRaw ya terminaron; el próximo malloc ocurre en flattenOne.
    fail.fail_index = fail.alloc_index;
    try std.testing.expectError(error.OutOfMemory, o.destroy());
}

test "onion: actualiza dst.fdata con la media exacta 4x4" {
    const gpa = std.testing.allocator;
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 8, .y1 = 8 };
    var dst = try Pixmap.init(gpa, rect);
    defer dst.deinit(gpa);
    const fbuf = try gpa.alloc(f32, 8 * 8 * 4);
    defer gpa.free(fbuf);
    @memset(fbuf, 0);
    dst.fdata = fbuf;
    var mask = try Mask.init(gpa, rect, 255);
    defer mask.deinit(gpa);
    @memset(mask.data, 255);

    var path = geom.Path{};
    defer path.deinit(gpa);
    try path.moveTo(gpa, 2, 2);
    try path.lineTo(gpa, 6, 2);
    try path.lineTo(gpa, 6, 6);
    try path.lineTo(gpa, 2, 6);
    try path.close(gpa);

    const o = try Onion.create(gpa, mask, &dst, rect, null);
    try o.fill(.{ 1, 0, 0 });
    try o.clipRaw(&path, .identity, .nonzero, rect);
    try o.fill(.{ 0, 0, 1 });
    _ = try o.destroy();

    // Dentro de [2,6)x[2,6): azul (0, 0, 255, 255) tanto en data como en fdata
    const in_idx = (3 * 8 + 3) * 4;
    try std.testing.expectEqual(@as(u8, 0), dst.data[in_idx]);
    try std.testing.expectEqual(@as(u8, 255), dst.data[in_idx + 2]);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fbuf[in_idx], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 255), fbuf[in_idx + 2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 255), fbuf[in_idx + 3], 0.01);
    // Fuera de [2,6)x[2,6): rojo (255, 0, 0, 255) en ambos buffers
    const out_idx = (1 * 8 + 1) * 4;
    try std.testing.expectEqual(@as(u8, 255), dst.data[out_idx]);
    try std.testing.expectApproxEqAbs(@as(f32, 255), fbuf[out_idx], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fbuf[out_idx + 2], 0.01);
}

test "onion: marca dst.dirty en las filas pintadas" {
    const gpa = std.testing.allocator;
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 8, .y1 = 8 };
    var dst = try Pixmap.init(gpa, rect);
    defer dst.deinit(gpa);
    var dirty = [_]u8{0} ** 8;
    dst.dirty = &dirty;
    var mask = try Mask.init(gpa, rect, 255);
    defer mask.deinit(gpa);
    @memset(mask.data, 255);

    var path = geom.Path{};
    defer path.deinit(gpa);
    try path.moveTo(gpa, 2, 2);
    try path.lineTo(gpa, 6, 2);
    try path.lineTo(gpa, 6, 6);
    try path.lineTo(gpa, 2, 6);
    try path.close(gpa);

    const o = try Onion.create(gpa, mask, &dst, rect, null);
    try o.clipRaw(&path, .identity, .nonzero, rect);
    try o.fill(.{ 0, 1, 0 });
    _ = try o.destroy();
    for (dirty) |d| try std.testing.expectEqual(@as(u8, 1), d);
}
