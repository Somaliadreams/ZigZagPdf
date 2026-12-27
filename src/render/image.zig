//! Imágenes: decodificación (en streaming para Flate), reducción por cajas al tamaño que ocupan
//! en el dispositivo, máscaras (stencil, /Mask, /SMask, color-key) y dibujo con muestreo
//! bilineal.
const std = @import("std");
const syn = @import("../syntax.zig");
const inflate = @import("../inflate.zig");
const parallel = @import("../parallel.zig");
const pinflate = @import("../pinflate.zig");
const filters = @import("../filters.zig");
const geom = @import("geom.zig");
const canvas = @import("canvas.zig");
const color = @import("color.zig");
const raster = @import("raster.zig");
const interp = @import("interp.zig");
const jpeg = @import("jpeg.zig");
const jpx = @import("jpx.zig");
const jbig2 = @import("jbig2.zig");
const ccitt = @import("ccitt.zig");

const Obj = syn.Obj;
const Dict = syn.Dict;
const Stream = syn.Stream;
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const CS = color.CS;
const Allocator = std.mem.Allocator;

/// Imagen reducida: RGBA8 premultiplicado (las máscaras solo usan A).
pub const Reduced = struct {
    /// lo que mide de verdad, en cajas: la última de cada fila y columna puede estar a medias
    /// (0: todas enteras)
    fw: f64 = 0,
    fh: f64 = 0,
    w: usize,
    h: usize,
    px: []u8,
    /// los píxeles son de la caché del renderizador (Cache)
    shared: bool = false,
    cache_key: ?Cache.Key = null,
    fn size(r: *const Reduced) [2]f64 {
        return .{ if (r.fw > 0) r.fw else @floatFromInt(r.w), if (r.fh > 0) r.fh else @floatFromInt(r.h) };
    }

    fn deinit(r: *Reduced, cache: *Cache, gpa: Allocator) void {
        if (r.shared) {
            if (r.cache_key) |ck| {
                if (cache.map.getPtr(ck)) |e| {
                    if (e.pins > 0) e.pins -= 1;
                }
            }
            return;
        }
        gpa.free(r.px);
    }
};

/// Imágenes ya reducidas, reutilizadas entre páginas y repeticiones dentro de la misma página.
pub const Cache = struct {
    /// `cs`: el de los recursos al que se refiere la imagen por su nombre (csKey); 0 si va en ella
    const Key = struct { num: u32, kind: Kind, cs: usize, fx: usize, fy: usize, dhash: u64 };
    const Entry = struct { img: Reduced, w: usize, h: usize, last_used: u64, pins: u32 = 0 };
    /// píxeles a partir de los que se guardan, y memoria como mucho
    pub const MIN_PX: usize = 64 << 10;
    pub const MAX_BYTES: usize = 64 << 20;

    const Jbig2Glob = struct { num: u32 = 0, data: []u8 = &.{}, last_used: u64 = 0 };

    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    bytes: usize = 0,
    clock: u64 = 0,
    jbig2_globs: [8]Jbig2Glob = [_]Jbig2Glob{.{}} ** 8,

    pub fn clear(k: *Cache, gpa: Allocator) void {
        var it = k.map.valueIterator();
        while (it.next()) |e| gpa.free(e.img.px);
        k.map.clearRetainingCapacity();
        for (&k.jbig2_globs) |*g| {
            if (g.data.len > 0) gpa.free(g.data);
            g.* = .{};
        }
        k.bytes = 0;
        k.clock = 0;
    }

    pub fn getJbig2Globals(k: *Cache, doc: *@import("../doc.zig").Doc, gpa: Allocator, s: *const Stream) ?[]const u8 {
        const num = s.ref.num;
        if (num == 0) return null;
        for (&k.jbig2_globs) |*g| {
            if (g.num == num and g.data.len > 0) {
                k.clock += 1;
                g.last_used = k.clock;
                return g.data;
            }
        }
        const raw = doc.decodeStreamRaw(s, gpa, 8 << 20) catch return null;
        if (raw.len == 0) {
            gpa.free(raw);
            return null;
        }
        var slot: usize = 0;
        for (k.jbig2_globs, 0..) |g, i| {
            if (g.data.len == 0) {
                slot = i;
                break;
            }
            if (g.last_used < k.jbig2_globs[slot].last_used) slot = i;
        }
        if (k.jbig2_globs[slot].data.len > 0) gpa.free(k.jbig2_globs[slot].data);
        k.clock += 1;
        k.jbig2_globs[slot] = .{ .num = num, .data = raw, .last_used = k.clock };
        return raw;
    }

    pub fn deinit(k: *Cache, gpa: Allocator) void {
        k.clear(gpa);
        k.map.deinit(gpa);
    }

    /// Desaloja las entradas menos usadas recientemente hasta hacer sitio para `need` bytes,
    /// sin tocar entradas fijadas (`pins > 0`) ni la que coincida con `pin`.
    fn evictFor(k: *Cache, gpa: Allocator, need: usize, pin: ?[*]const u8) bool {
        if (need > MAX_BYTES) return false;
        while (k.bytes + need > MAX_BYTES) {
            var victim_key: ?Key = null;
            var victim_t: u64 = std.math.maxInt(u64);
            var it = k.map.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.pins > 0) continue;
                if (pin) |p| {
                    if (kv.value_ptr.img.px.ptr == p) continue;
                }
                if (kv.value_ptr.last_used < victim_t) {
                    victim_t = kv.value_ptr.last_used;
                    victim_key = kv.key_ptr.*;
                }
            }
            const vk = victim_key orelse return false;
            if (k.map.fetchRemove(vk)) |rem| {
                k.bytes -= rem.value.img.px.len;
                gpa.free(rem.value.img.px);
            } else return false;
        }
        return true;
    }
};

fn decodeHash(info: *const Info) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (0..2 * info.nc) |i| {
        const bits: u64 = @bitCast(info.decode[i]);
        h = (h ^ bits) *% 0x100000001b3;
    }
    if (info.key) |kv| {
        for (0..2 * info.nc) |i| {
            const bits: u64 = @bitCast(kv[i]);
            h = (h ^ bits) *% 0x100000001b3;
        }
    }
    return h;
}

/// Qué espacio de color de los recursos usa la imagen, para la clave de la caché. Si va escrito en ella,
/// con su número de objeto basta; un nombre puede ser otro con otros recursos. (El *CS no vale: color.load
/// crea uno nuevo en cada llamada, salvo los de dispositivo.)
fn csKey(c: *interp.Ctx, d: Dict) usize {
    const doc = c.r.doc;
    const n = doc.resolve(d.get("ColorSpace") orelse return 0).getName() orelse return 0;
    const rd = doc.resolve(c.res.get("ColorSpace") orelse return 0).getDict() orelse return 0;
    const v = rd.get(n) orelse return 0;
    return if (v == .ref) v.ref.num else @intFromPtr(rd.entries.ptr);
}

/// decodeReduced, o lo que ya dio con la misma imagen y las mismas cajas.
fn cachedReduced(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, f: [2]usize, codec_reduce: u8, pin: ?[*]const u8) !?Reduced {
    const gpa = c.r.gpa;
    const k = &c.r.img_cache;
    if (s.ref.num == 0 or info.w *| info.h < Cache.MIN_PX) return decodeReduced(c, d, s, info, f[0], f[1], codec_reduce);
    const key = Cache.Key{ .num = s.ref.num, .kind = info.kind, .cs = csKey(c, d), .fx = f[0], .fy = f[1], .dhash = decodeHash(info) ^ (@as(u64, codec_reduce) *% 0x9e3779b97f4a7c15) };
    if (k.map.getPtr(key)) |e| {
        k.clock += 1;
        e.last_used = k.clock;
        e.pins += 1;
        info.w = e.w;
        info.h = e.h;
        return e.img;
    }
    var img = try decodeReduced(c, d, s, info, f[0], f[1], codec_reduce) orelse return null;
    if (k.evictFor(gpa, img.px.len, pin)) {
        k.clock += 1;
        img.shared = true;
        img.cache_key = key;
        k.map.put(gpa, key, .{ .img = img, .w = info.w, .h = info.h, .last_used = k.clock, .pins = 1 }) catch {
            img.shared = false;
            img.cache_key = null;
            return img;
        };
        k.bytes += img.px.len;
    }
    return img;
}

const Kind = enum { color, stencil, alpha };

const Info = struct {
    w: usize,
    h: usize,
    bpc: u32,
    nc: usize,
    cs: ?*const CS,
    decode: [2 * color.MAX_COMPS]f64,
    kind: Kind,
    key: ?[2 * color.MAX_COMPS]i64 = null,
};

/// Dibuja una imagen (XObject o en línea) con la CTM actual.
pub fn draw(c: *interp.Ctx, d: Dict, s: *const Stream, _: ?*const anyopaque) !void {
    const r = c.r;
    const doc = r.doc;
    const ctm = c.gs.ctm;
    if (!ctm.isFinite()) return;
    const unit = geom.Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
    const dev = IRect.fromRect(ctm.transformRect(unit)).intersect(c.gs.clip_box).intersect(c.dst.r);
    if (dev.isEmpty()) return;
    const is_mask = doc.getDictKey(d, "ImageMask").getBool() orelse false;
    var info = try readInfo(c, d, s, if (is_mask) .stencil else .color);
    // factores de reducción: píxeles de imagen por píxel de dispositivo en cada eje
    const lx = vlen(ctm.applyVec(1, 0));
    const ly = vlen(ctm.applyVec(0, 1));
    const f = factors(info.w, info.h, lx, ly);
    const cr = codecReduce(info.w, info.h, lx, ly);
    var img = try cachedReduced(c, d, s, &info, f, cr, null) orelse return;
    defer img.deinit(&r.img_cache, r.gpa);
    const img_pin: ?[*]const u8 = if (img.shared) img.px.ptr else null;
    var alpha: ?Reduced = null;
    defer if (alpha) |*a| a.deinit(&r.img_cache, r.gpa);
    var matte: ?[3]f32 = null;
    if (!is_mask) {
        if (d.get("SMask")) |so| {
            const sm = doc.resolve(so);
            // (dibujando solo la forma, la opacidad de la imagen no cuenta)
            if (sm == .stream and (!r.shape_only or c.gs.ais)) {
                var ai = readInfo(c, sm.stream.dict, sm.stream, .alpha) catch null;
                if (ai) |*aii| {
                    const fa = factors(aii.w, aii.h, lx, ly);
                    const cra = codecReduce(aii.w, aii.h, lx, ly);
                    alpha = cachedReduced(c, sm.stream.dict, sm.stream, aii, fa, cra, img_pin) catch null;
                }
                if (alpha != null and info.cs != null) {
                    if (doc.getDictKey(sm.stream.dict, "Matte").getArray()) |ma| {
                        if (ma.len >= info.nc and info.nc <= color.MAX_COMPS) {
                            var mv: [color.MAX_COMPS]f64 = .{0} ** color.MAX_COMPS;
                            for (0..info.nc) |ki| mv[ki] = doc.resolve(ma[ki]).asNum() orelse 0;
                            const rgb = info.cs.?.toRGB(mv[0..info.nc]);
                            if (std.math.isFinite(rgb[0]) and std.math.isFinite(rgb[1]) and std.math.isFinite(rgb[2])) {
                                matte = .{ std.math.clamp(rgb[0], 0.0, 1.0), std.math.clamp(rgb[1], 0.0, 1.0), std.math.clamp(rgb[2], 0.0, 1.0) };
                            }
                        }
                    }
                }
            }
        } else if (d.get("Mask")) |mo| {
            const mm = doc.resolve(mo);
            if (mm == .stream) {
                // sin /ImageMask pero con espacio de color es una imagen de grises: opacidad, como
                // una /SMask (1 = se pinta; en una máscara de verdad, 1 = no se pinta)
                const md = mm.stream.dict;
                const gray = !(doc.getDictKey(md, "ImageMask").getBool() orelse false) and md.get("ColorSpace") != null;
                var mi = readInfo(c, md, mm.stream, if (gray) .alpha else .stencil) catch null;
                if (mi) |*mii| {
                    const fa = factors(mii.w, mii.h, lx, ly);
                    const crm = codecReduce(mii.w, mii.h, lx, ly);
                    alpha = cachedReduced(c, md, mm.stream, mii, fa, crm, img_pin) catch null;
                }
            }
        }
    }
    const inv = ctm.invert() orelse return;
    const interpolate = (doc.getDictKey(d, "Interpolate").getBool() orelse false) or img.w < info.w or img.h < info.h;
    const pat = is_mask and c.gs.fill.cs.* == .pattern;
    // imagen mayor que su sitio: coger un píxel de cada tantos se come líneas enteras y las tramas, así
    // que cada píxel es la media de lo que cubre. La reducción por cajas enteras de decodeReduced se
    // queda corta a propósito (factors): lo que falta lo hace esta media, con las fracciones de los bordes
    const area = coverBox(inv, &img);
    const sh = ImgShader{
        .img = &img,
        .alpha = if (alpha) |*a| a else null,
        .matte = matte,
        .inv = inv,
        .smooth = interpolate,
        .area = area,
        .alpha_area = if (alpha) |*a| coverBox(inv, a) else null,
        .stencil = if (is_mask and !pat) c.gs.fill.cs.toRGB(c.gs.fill.c[0..]) else null,
    };
    var edges = raster.Edges{};
    defer edges.deinit(r.gpa);
    var p = geom.Path{};
    defer p.deinit(r.gpa);
    try p.rect(r.gpa, 0, 0, 1, 1);
    try raster.flattenPath(r.gpa, &p, ctm, &edges);
    if (pat) return fillStencil(c, &sh, dev, &edges);
    // la máscara propia de la imagen sustituye a la del estado gráfico (ISO 32000-1, 11.6.4.3);
    // la de color no, como hacen los demás lectores
    const sm = .{ c.gs.smask, c.gs.smask_pend };
    const own = alpha != null;
    if (own) {
        c.gs.smask = null;
        c.gs.smask_pend = null;
    }
    defer if (own) {
        c.gs.smask, c.gs.smask_pend = sm;
    };
    try c.fillWith(&edges, .nonzero, .{ .shader = sh.shader() }, c.gs.ca);
}

/// Máscara de imagen pintada con un patrón: la máscara hace de recorte y el cuadrado de la
/// imagen (`edges`) se rellena con el mosaico o el degradado, como cualquier otro path.
fn fillStencil(c: *interp.Ctx, sh: *const ImgShader, dev: IRect, edges: *raster.Edges) !void {
    try c.materializeClips();
    const gpa = c.r.gpa;
    const m = try canvas.Mask.init(gpa, dev, 0);
    const k = gpa.create(interp.Clip) catch |e| {
        m.deinit(gpa);
        return e;
    };
    k.* = .{ .mask = m };
    const w = dev.w();
    const h = dev.h();
    const old = c.gs.clip;
    const BH: usize = 32;
    const nb = (h + BH - 1) / BH;
    const Job = struct {
        sh: *const ImgShader,
        m: *canvas.Mask,
        old: ?*const canvas.Mask,
        dev: IRect,
        fn run(j: *const @This(), bi: usize) void {
            const wm = j.dev.w();
            const ya = bi * BH;
            const yb = @min(j.dev.h(), ya + BH);
            var buf: [256][4]f32 = undefined;
            for (ya..yb) |yi| {
                const y = j.dev.y0 + @as(i32, @intCast(yi));
                const row = j.m.data[yi * wm ..][0..wm];
                var i: usize = 0;
                while (i < wm) {
                    const n = @min(buf.len, wm - i);
                    const x0 = j.dev.x0 + @as(i32, @intCast(i));
                    j.sh.shader().row(y, x0, buf[0..n]);
                    if (j.old) |ok| {
                        for (row[i..][0..n], buf[0..n], 0..) |*v, px, q| {
                            const o: f32 = @floatFromInt(ok.at(x0 + @as(i32, @intCast(q)), y));
                            v.* = @intFromFloat(std.math.clamp(px[3] * o + 0.5, 0, 255));
                        }
                    } else {
                        for (row[i..][0..n], buf[0..n]) |*v, px| {
                            v.* = @intFromFloat(std.math.clamp(px[3] * 255.0 + 0.5, 0, 255));
                        }
                    }
                    i += n;
                }
            }
        }
    };
    const job = Job{ .sh = sh, .m = m, .old = if (old) |ok| ok.mask else null, .dev = dev };
    if (w * h >= (1 << 16) and nb > 1 and parallel.threadCount() > 1) {
        parallel.forEach(nb, &job, Job.run);
    } else {
        for (0..nb) |bi| job.run(bi);
    }
    const box = c.gs.clip_box;
    c.gs.clip = k;
    c.gs.clip_box = dev;
    defer {
        c.releaseClip(c.gs.clip);
        c.gs.clip = old;
        c.gs.clip_box = box;
    }
    try c.fillEdges(edges, .nonzero, &c.gs.fill, c.gs.ca);
}

fn vlen(v: [2]f64) f64 {
    return @sqrt(v[0] * v[0] + v[1] * v[1]);
}

/// Lo que cubre un píxel de dispositivo, en píxeles de la imagen, si es más de uno en algún eje.
fn coverBox(inv: Matrix, img: *const Reduced) ?[2]f64 {
    const sz = img.size();
    const du = vlen(.{ inv.a, inv.c }) * sz[0];
    const dv = vlen(.{ inv.b, inv.d }) * sz[1];
    return if (@max(du, dv) > 1.01) .{ du, dv } else null;
}

/// Píxeles de la imagen reducida como mucho (salvo que ya con una caja por píxel sean más).
const MAX_REDUCED: usize = 1 << 25;

/// Cajas de la primera reducción: que queden al menos 4 por píxel de dispositivo y eje (los bordes de
/// los píxeles no caen entre cajas), o menos si serían demasiadas.
fn codecReduce(w: usize, h: usize, lx: f64, ly: f64) u8 {
    // Reducción nativa en frecuencia/wavelet (JPEG IDCT 1/2, 1/4, 1/8; JPX):
    // siempre conserva >= 1,0 texel por píxel de dispositivo (sin pérdida de detalle).
    if (!(lx >= 1 and ly >= 1) or w *| h < (256 * 256)) return 0;
    const ratio = @min(@as(f64, @floatFromInt(w)) / lx, @as(f64, @floatFromInt(h)) / ly);
    if (!(ratio >= 2.0)) return 0;
    var r: u8 = 0;
    while (r < 3 and (@as(f64, @floatFromInt(@as(usize, 2) << @intCast(r))) <= ratio)) r += 1;
    return r;
}

fn factors(w: usize, h: usize, lx: f64, ly: f64) [2]usize {
    var k: f64 = 4;
    while (true) : (k -= 1) {
        const f = [2]usize{ factor(w, lx, k), factor(h, ly, k) };
        if (k == 1 or (w / f[0] + 1) *| (h / f[1] + 1) <= MAX_REDUCED) return f;
    }
}

fn factor(n: usize, dev_len: f64, k: f64) usize {
    if (!(dev_len >= 1)) return @max(1, n);
    const f = @floor(@as(f64, @floatFromInt(n)) / (dev_len * k));
    if (!(f >= 1)) return 1;
    return @intFromFloat(@min(f, @as(f64, @floatFromInt(n))));
}

fn readInfo(c: *interp.Ctx, d: Dict, s: *const Stream, kind: Kind) !Info {
    const doc = c.r.doc;
    _ = s;
    const w = doc.getInt(d, "Width", 0);
    const h = doc.getInt(d, "Height", 0);
    if (w <= 0 or h <= 0 or w > 1 << 24 or h > 1 << 24) return error.Bad;
    var info = Info{ .w = @intCast(w), .h = @intCast(h), .bpc = 8, .nc = 1, .cs = null, .decode = undefined, .kind = kind };
    if (kind == .stencil) {
        info.bpc = 1;
        info.decode[0] = 0;
        info.decode[1] = 1;
        if (doc.getDictKey(d, "Decode").getArray()) |a| {
            if (a.len >= 2) {
                info.decode[0] = doc.resolve(a[0]).asNum() orelse 0;
                info.decode[1] = doc.resolve(a[1]).asNum() orelse 1;
            }
        }
        // una /Mask que no es ImageMask puede tener más bits
        if (!(doc.getDictKey(d, "ImageMask").getBool() orelse false)) {
            info.bpc = @intCast(std.math.clamp(doc.getInt(d, "BitsPerComponent", 1), 1, 16));
        }
        return info;
    }
    info.bpc = @intCast(std.math.clamp(doc.getInt(d, "BitsPerComponent", 8), 1, 16));
    if (kind == .alpha) {
        info.cs = &color.gray_cs;
    } else {
        const cso = d.get("ColorSpace") orelse Obj{ .name = "DeviceGray" };
        const res_cs = if (c.res.get("ColorSpace")) |o| doc.resolve(o).getDict() else null;
        info.cs = c.r.loadColorSpace(cso, res_cs);
    }
    info.nc = info.cs.?.ncomps();
    if (info.nc == 0) return error.Bad;
    info.cs.?.defaultDecode(info.bpc, &info.decode);
    if (doc.getDictKey(d, "Decode").getArray()) |a| {
        if (a.len >= 2 * info.nc) {
            for (0..2 * info.nc) |i| info.decode[i] = doc.resolve(a[i]).asNum() orelse info.decode[i];
        }
    }
    if (kind == .color) {
        if (doc.getDictKey(d, "Mask").getArray()) |a| {
            if (a.len >= 2 * info.nc) {
                var k: [2 * color.MAX_COMPS]i64 = undefined;
                for (0..2 * info.nc) |i| k[i] = doc.resolve(a[i]).asInt() orelse 0;
                info.key = k;
            }
        }
    }
    return info;
}

// ------------------------------------------------------------------ fuentes de filas

const RowSource = struct {
    gpa: Allocator,
    row_bytes: usize,
    // modo completo
    full: []const u8 = &.{},
    full_owned: ?[]u8 = null,
    pos: usize = 0,
    // modo flate en streaming
    streaming: bool = false,
    inf: inflate.Inflater(u8) = undefined,
    buf: []u8 = &.{},
    bstart: usize = 0,
    bend: usize = 0,
    done: bool = false,
    // predictores
    pred: i64 = 1,
    colors: usize = 1,
    bpc: usize = 8,
    row: []u8 = &.{},
    prev: []u8 = &.{},
    praw: []u8 = &.{},

    const WIN = 32768;
    const CHUNK = 4 << 20;

    fn deinit(rs: *RowSource) void {
        if (rs.full_owned) |b| rs.gpa.free(b);
        if (rs.buf.len > 0) rs.gpa.free(rs.buf);
        if (rs.row.len > 0) rs.gpa.free(rs.row);
        if (rs.prev.len > 0) rs.gpa.free(rs.prev);
        if (rs.praw.len > 0) rs.gpa.free(rs.praw);
    }

    /// Lee n bytes del flujo descomprimido en dst; devuelve los leídos.
    fn readBytes(rs: *RowSource, dst: []u8) usize {
        if (!rs.streaming) {
            const n = @min(dst.len, rs.full.len -| rs.pos);
            @memcpy(dst[0..n], rs.full[rs.pos .. rs.pos + n]);
            rs.pos += n;
            return n;
        }
        var got: usize = 0;
        while (got < dst.len) {
            if (rs.bstart < rs.bend) {
                const n = @min(dst.len - got, rs.bend - rs.bstart);
                @memcpy(dst[got .. got + n], rs.buf[rs.bstart .. rs.bstart + n]);
                rs.bstart += n;
                got += n;
                continue;
            }
            if (rs.done) break;
            // conservar la ventana y seguir descomprimiendo
            var o = rs.bend;
            if (o > WIN) {
                std.mem.copyForwards(u8, rs.buf[0..WIN], rs.buf[o - WIN .. o]);
                o = WIN;
            }
            const res = rs.inf.run(rs.buf, o, null, false) catch {
                rs.done = true;
                rs.bstart = o;
                rs.bend = o;
                break;
            };
            rs.bstart = o;
            rs.bend = res.o;
            if (res.status == .done) rs.done = true;
            if (rs.bend == rs.bstart and rs.done) break;
        }
        return got;
    }

    /// Siguiente fila (ya sin predictor), o null.
    fn next(rs: *RowSource) ?[]const u8 {
        if (rs.pred >= 10) {
            const n = rs.readBytes(rs.praw[0 .. rs.row_bytes + 1]);
            if (n == 0) return null;
            if (n < rs.row_bytes + 1) @memset(rs.praw[n..], 0);
            const bpp = @max(1, (rs.colors * rs.bpc + 7) / 8);
            const tag = rs.praw[0];
            const cur = rs.praw[1..];
            const row = rs.row;
            const prev = rs.prev;
            const rb = rs.row_bytes;
            switch (tag) {
                0 => @memcpy(row, cur[0..rb]),
                1 => {
                    const m = @min(bpp, rb);
                    @memcpy(row[0..m], cur[0..m]);
                    var i: usize = m;
                    while (i < rb) : (i += 1) row[i] = cur[i] +% row[i - bpp];
                },
                2 => {
                    var i: usize = 0;
                    while (i + 32 <= rb) : (i += 32) {
                        const a: @Vector(32, u8) = cur[i..][0..32].*;
                        const b: @Vector(32, u8) = prev[i..][0..32].*;
                        row[i..][0..32].* = a +% b;
                    }
                    while (i < rb) : (i += 1) row[i] = cur[i] +% prev[i];
                },
                3 => {
                    const m = @min(bpp, rb);
                    for (0..m) |i| row[i] = cur[i] +% (prev[i] >> 1);
                    var i: usize = m;
                    while (i < rb) : (i += 1) {
                        row[i] = cur[i] +% @as(u8, @truncate((@as(u16, row[i - bpp]) + @as(u16, prev[i])) >> 1));
                    }
                },
                4 => {
                    const m = @min(bpp, rb);
                    for (0..m) |i| row[i] = cur[i] +% prev[i];
                    var i: usize = m;
                    while (i < rb) : (i += 1) {
                        row[i] = cur[i] +% @as(u8, @truncate(paeth(row[i - bpp], prev[i], prev[i - bpp])));
                    }
                },
                else => @memcpy(row, cur[0..rb]),
            }
            @memcpy(prev, row);
            return row;
        }
        const n = rs.readBytes(rs.row);
        if (n == 0) return null;
        if (n < rs.row.len) @memset(rs.row[n..], 0);
        if (rs.pred == 2) {
            // TIFF: diferencias horizontales (8 bits)
            // (/Colors no tiene por qué cuadrar con la imagen: puede pasar de la fila entera)
            if (rs.bpc == 8 and rs.colors < rs.row_bytes) {
                for (rs.colors..rs.row_bytes) |i| rs.row[i] +%= rs.row[i - rs.colors];
            }
        }
        return rs.row;
    }
};

fn paeth(a: u32, b: u32, c: u32) u32 {
    const p: i32 = @as(i32, @intCast(a)) + @as(i32, @intCast(b)) - @as(i32, @intCast(c));
    const pa = @abs(p - @as(i32, @intCast(a)));
    const pb = @abs(p - @as(i32, @intCast(b)));
    const pc = @abs(p - @as(i32, @intCast(c)));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn openSource(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, reduce_hint: u8) !?RowSource {
    const r = c.r;
    const doc = r.doc;
    const gpa = r.gpa;
    const row_bytes = (info.w * info.nc * info.bpc + 7) / 8;
    var rs = RowSource{ .gpa = gpa, .row_bytes = row_bytes };
    errdefer rs.deinit();
    rs.row = try gpa.alloc(u8, row_bytes);
    // ¿un único FlateDecode? -> streaming (con predictor fila a fila)
    const fo = doc.resolve(d.get("Filter") orelse .null);
    var flate_only = false;
    var parms: ?Dict = null;
    if (fo.getName()) |n| {
        flate_only = std.mem.eql(u8, n, "FlateDecode") or std.mem.eql(u8, n, "Fl");
        parms = doc.resolve(d.get("DecodeParms") orelse .null).getDict();
    } else if (fo.getArray()) |a| {
        if (a.len == 1) {
            const n = doc.resolve(a[0]).getName() orelse "";
            flate_only = std.mem.eql(u8, n, "FlateDecode") or std.mem.eql(u8, n, "Fl");
            const pa = doc.resolve(d.get("DecodeParms") orelse .null);
            parms = if (pa.getArray()) |pp| (if (pp.len > 0) doc.resolve(pp[0]).getDict() else null) else pa.getDict();
        }
    }
    if (flate_only and doc.crypt == null) {
        // Si /DecodeParms indica un predictor con ancho de fila distinto al de la imagen
        // (p. ej. BPC=1 en DecodeParms sobre una imagen de 8 bits), no sirve el streaming fila a fila.
        var stream_ok = true;
        if (parms) |p| {
            const pred = doc.getInt(p, "Predictor", 1);
            if (pred > 1) {
                const pcols: usize = @intCast(@max(1, doc.getInt(p, "Columns", 1)));
                const pcolors: usize = @intCast(@max(1, doc.getInt(p, "Colors", 1)));
                const pbpc: usize = @intCast(@max(1, doc.getInt(p, "BitsPerComponent", 8)));
                const pred_rb = (pcols *| pcolors *| pbpc +| 7) / 8;
                if (pred_rb != row_bytes) stream_ok = false;
            }
        }
        if (stream_ok) {
            rs.streaming = true;
            const start = inflate.skipZlibHeader(s.raw);
            rs.inf = inflate.Inflater(u8).init(s.raw[start..]);
            const est = (row_bytes +| 1) *| info.h +| 1024;
            const chunk = @min(RowSource.CHUNK, @max(@as(usize, 4096), est));
            rs.buf = try gpa.alloc(u8, RowSource.WIN + chunk);
            if (parms) |p| {
                rs.pred = doc.getInt(p, "Predictor", 1);
                rs.colors = @intCast(std.math.clamp(doc.getInt(p, "Colors", 1), 1, 32));
                rs.bpc = @intCast(std.math.clamp(doc.getInt(p, "BitsPerComponent", 8), 1, 16));
            }
            if (rs.pred >= 10) {
                rs.prev = try gpa.alloc(u8, row_bytes);
                @memset(rs.prev, 0);
                rs.praw = try gpa.alloc(u8, row_bytes + 1);
            }
            return rs;
        }
    }
    // con holgura para el predictor y para los datos de los filtros de imagen
    const max_out = @min(@max(2 * row_bytes * info.h, 64 << 20), 1 << 33);
    const dec = doc.decodeStream(s, gpa, max_out) catch return null;
    if (dec.image_filter) |f| {
        defer gpa.free(dec.data);
        if (std.mem.eql(u8, f, "DCTDecode") or std.mem.eql(u8, f, "DCT")) {
            const indexed = info.kind == .color and info.cs.?.* == .indexed;
            var jinfo = jpeg.decodeScaled(gpa, dec.data, if (indexed) 0 else reduce_hint) catch return null;
            errdefer gpa.free(jinfo.data);
            // la imagen JPEG manda en tamaño y componentes
            info.w = jinfo.w;
            info.h = jinfo.h;
            info.bpc = 8;
            if (jinfo.nc != info.nc and info.kind == .color) {
                info.cs = switch (jinfo.nc) {
                    1 => &color.gray_cs,
                    4 => &color.cmyk_cs,
                    else => &color.rgb_cs,
                };
                info.nc = jinfo.nc;
                info.cs.?.defaultDecode(8, &info.decode);
            }
            // CMYK con marcador Adobe: en PDF no se invierte (como PDFium y pdf.js); quien
            // escribe un CMYK invertido lo indica con /Decode [1 0 1 0 1 0 1 0]
            const new_rb = info.w * info.nc;
            const new_row = try gpa.alloc(u8, new_rb);
            gpa.free(rs.row);
            rs.row_bytes = new_rb;
            rs.row = new_row;
            rs.full_owned = jinfo.data;
            rs.full = jinfo.data;
            jinfo.data = &.{};
            return rs;
        }
        if (std.mem.eql(u8, f, "JPXDecode")) {
            // JPEG 2000: se descartan los niveles de resolución que no se verían
            // (los índices de una paleta no se pueden promediar: a resolución completa)
            const indexed = info.kind == .color and info.cs.?.* == .indexed;
            var img = jpx.decode(gpa, dec.data, .{ .reduce = if (indexed) 0 else reduce_hint, .raw_index = indexed }) catch return null;
            defer gpa.free(img.data);
            info.w = img.w;
            info.h = img.h;
            info.bpc = 8;
            // canales de color (el alfa propio, si lo hay, se descarta)
            var cn = if (img.has_alpha and img.nc > 1) img.nc - 1 else img.nc;
            if (info.kind == .color) {
                const pdf_cs = d.get("ColorSpace") != null;
                if (!pdf_cs or info.nc != cn) {
                    info.cs = switch (cn) {
                        1, 2 => &color.gray_cs,
                        4 => &color.cmyk_cs,
                        else => &color.rgb_cs,
                    };
                    if (cn == 2) cn = 1;
                    if (cn > 4) cn = 3;
                    info.nc = cn;
                    info.cs.?.defaultDecode(8, &info.decode);
                } else if (indexed) info.cs.?.defaultDecode(8, &info.decode);
            } else {
                info.nc = 1;
                // (una máscara no tiene espacio de color: se queda con su /Decode)
                if (info.cs) |cs| cs.defaultDecode(8, &info.decode);
            }
            const tn = info.nc;
            const out = if (tn == img.nc) blk: {
                const buf = img.data;
                img.data = &.{};
                break :blk buf;
            } else blk: {
                const buf = try gpa.alloc(u8, img.w * img.h * tn);
                for (0..img.w * img.h) |i| {
                    for (0..tn) |k| buf[i * tn + k] = img.data[i * img.nc + @min(k, img.nc - 1)];
                }
                break :blk buf;
            };
            errdefer gpa.free(out);
            const new_rb = info.w * tn;
            const new_row = try gpa.alloc(u8, new_rb);
            gpa.free(rs.row);
            rs.row_bytes = new_rb;
            rs.row = new_row;
            rs.full_owned = out;
            rs.full = out[0 .. info.w * info.h * tn];
            return rs;
        }
        // bitonales (JBIG2, fax): filas de 1 bit, 0 = negro, como las daría el filtro PDF
        var bits: []u8 = &.{};
        var bw: usize = info.w;
        var bh: usize = info.h;
        if (std.mem.eql(u8, f, "JBIG2Decode")) {
            var globals_owned: ?[]u8 = null;
            defer if (globals_owned) |g| gpa.free(g);
            var globals: ?[]const u8 = null;
            if (dec.image_parms) |pp| {
                const go = doc.getDictKey(pp, "JBIG2Globals");
                if (go == .stream) {
                    globals = r.img_cache.getJbig2Globals(doc, gpa, go.stream);
                    if (globals == null) {
                        globals_owned = doc.decodeStreamRaw(go.stream, gpa, 64 << 20) catch null;
                        globals = globals_owned;
                    }
                }
            }
            const bm = jbig2.decode(gpa, dec.data, globals) catch return null;
            bits = bm.data;
            bw = bm.w;
            bh = bm.h;
        } else if (std.mem.eql(u8, f, "CCITTFaxDecode") or std.mem.eql(u8, f, "CCF")) {
            var cp = ccitt.Params{ .columns = 1728 };
            if (dec.image_parms) |pp| {
                cp.k = @intCast(std.math.clamp(doc.getInt(pp, "K", 0), -1, 1 << 20));
                cp.columns = @intCast(std.math.clamp(doc.getInt(pp, "Columns", 1728), 1, 1 << 20));
                cp.rows = @intCast(std.math.clamp(doc.getInt(pp, "Rows", 0), 0, 1 << 24));
                cp.encoded_byte_align = doc.getDictKey(pp, "EncodedByteAlign").getBool() orelse false;
                cp.end_of_line = doc.getDictKey(pp, "EndOfLine").getBool() orelse false;
                cp.end_of_block = doc.getDictKey(pp, "EndOfBlock").getBool() orelse true;
                cp.black_is_1 = doc.getDictKey(pp, "BlackIs1").getBool() orelse false;
                cp.damaged_rows_before_error = @intCast(std.math.clamp(doc.getInt(pp, "DamagedRowsBeforeError", 0), 0, 1 << 20));
            }
            if (cp.rows == 0) cp.rows = @intCast(@min(info.h, 1 << 24));
            bits = ccitt.decode(gpa, dec.data, cp) catch return null;
            bw = cp.columns;
            bh = @min(info.h, bits.len / ((bw + 7) / 8));
        } else return null;
        errdefer gpa.free(bits);
        if (bw == 0 or bh == 0) {
            gpa.free(bits);
            return null;
        }
        info.w = bw;
        info.h = bh;
        info.bpc = 1;
        if (info.kind == .color and info.nc != 1) {
            info.cs = &color.gray_cs;
            info.nc = 1;
            info.cs.?.defaultDecode(1, &info.decode);
        }
        const new_rb = (bw + 7) / 8;
        const new_row = try gpa.alloc(u8, new_rb);
        gpa.free(rs.row);
        rs.row_bytes = new_rb;
        rs.row = new_row;
        rs.full_owned = bits;
        rs.full = bits[0 .. rs.row_bytes * bh];
        return rs;
    }
    rs.full_owned = dec.data;
    rs.full = dec.data;
    return rs;
}

/// Columnas que se convierten de una vez en la pila.
const SPAN = 4096;

/// Filas por caja de `fx` columnas sin que la suma de sus muestras se salga de 32 bits.
fn boxRows(fx: usize, fy: usize) usize {
    return @max(1, @min(fy, (1 << 24) / fx));
}

/// Decodifica la imagen y la reduce por cajas de fx×fy píxeles.
fn decodeReduced(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, fx_in: usize, fy_in: usize, codec_reduce: u8) !?Reduced {
    const gpa = c.r.gpa;
    if (try decodeReducedParallel(c, d, s, info, fx_in, fy_in)) |red| return red;
    // reducción que puede hacer el propio códec (JPEG/JPX: potencias de 2)
    var reduce: u8 = codec_reduce;
    while (reduce < 8 and (@as(usize, 2) << @intCast(reduce)) <= @min(fx_in, fy_in)) reduce += 1;
    const w_old = info.w;
    const h_old = info.h;
    var src = (try openSource(c, d, s, info, reduce)) orelse return null;
    defer src.deinit();
    const w = info.w;
    const h = info.h;
    // si el códec cambió el tamaño, los factores se escalan en proporción
    const fx = @max(1, @min(if (w != w_old) fx_in *| w / @max(w_old, 1) else fx_in, w));
    const fy = boxRows(fx, @max(1, @min(if (h != h_old) fy_in *| h / @max(h_old, 1) else fy_in, h)));
    const w2 = (w + fx - 1) / fx;
    const h2 = (h + fy - 1) / fy;
    const out = try gpa.alloc(u8, w2 * h2 * 4);
    errdefer gpa.free(out);
    // imagen entera en memoria (JPEG, otros filtros) y grande: conversión y reducción en
    // paralelo por filas de salida
    // (las cajas de más columnas que el búfer de la pila, por el camino de abajo)
    if (!src.streaming and src.pred < 10 and fx <= SPAN and w * h >= (1 << 18) and parallel.threadCount() > 1 and
        src.full.len >= h * src.row_bytes)
    {
        var conv = try Converter.init(gpa, info);
        defer conv.deinit(gpa);
        const Job = struct {
            conv: *const Converter,
            full: []const u8,
            row_bytes: usize,
            w: usize,
            h: usize,
            fx: usize,
            fy: usize,
            w2: usize,
            out: []u8,
            fn run(j: *const @This(), oy: usize) void {
                if (j.fx == 1 and j.fy == 1) {
                    const row = j.full[oy * j.row_bytes ..][0..j.row_bytes];
                    j.conv.convertRange(row, 0, j.w, j.out[oy * j.w2 * 4 ..][0 .. j.w * 4]);
                    return;
                }
                var acc_buf: [SPAN * 4]u32 = undefined;
                var rgba_buf: [SPAN * 4]u8 = undefined;
                const ya = oy * j.fy;
                const yb = @min(j.h, ya + j.fy);
                // por tramos de columnas que quepan en la pila
                const span = SPAN - (SPAN % j.fx);
                var x0: usize = 0;
                while (x0 < j.w) : (x0 += span) {
                    const x1 = @min(j.w, x0 + span);
                    const ox0 = x0 / j.fx;
                    const nox = (x1 - x0 + j.fx - 1) / j.fx;
                    const acc = acc_buf[0 .. nox * 4];
                    @memset(acc, 0);
                    for (ya..yb) |y| {
                        const row = j.full[y * j.row_bytes ..][0..j.row_bytes];
                        const rgba = rgba_buf[0 .. (x1 - x0) * 4];
                        j.conv.convertRange(row, x0, x1, rgba);
                        for (0..x1 - x0) |k| {
                            const o = (k / j.fx) * 4;
                            inline for (0..4) |q| acc[o + q] += rgba[k * 4 + q];
                        }
                    }
                    const cnt_y = yb - ya;
                    for (0..nox) |k| {
                        const cx = @min(j.fx, x1 - (x0 + k * j.fx));
                        const n: u32 = @intCast(cx * cnt_y);
                        const o = j.out[(oy * j.w2 + ox0 + k) * 4 ..][0..4];
                        inline for (0..4) |q| o[q] = @intCast((acc[k * 4 + q] + n / 2) / n);
                    }
                }
            }
        };
        const job = Job{ .conv = &conv, .full = src.full, .row_bytes = src.row_bytes, .w = w, .h = h, .fx = fx, .fy = fy, .w2 = w2, .out = out };
        parallel.forEach(h2, &job, Job.run);
        return .{ .w = w2, .h = h2, .px = out, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
    }
    // Imagen en streaming (Flate con/sin predictor): decodificar en bloques de filas y convertir/reducir
    // cada bloque en paralelo para no saturar un solo hilo en CMYK/Lab/RGB grandes.
    const raw_per_oy = src.row_bytes *| fy;
    if (fx <= SPAN and fy <= 64 and w * h >= (1 << 18) and raw_per_oy <= (2 << 20) and parallel.threadCount() > 1) {
        var conv = try Converter.init(gpa, info);
        defer conv.deinit(gpa);
        const batch_oy: usize = @min(h2, @max(@as(usize, 1), (2 << 20) / @max(raw_per_oy, 1)));
        const chunk_buf = try gpa.alloc(u8, batch_oy * fy * src.row_bytes);
        defer gpa.free(chunk_buf);
        const CJob = struct {
            conv: *const Converter,
            buf: []const u8,
            row_bytes: usize,
            w: usize,
            fx: usize,
            fy: usize,
            w2: usize,
            oy_base: usize,
            rows_total: usize,
            out: []u8,
            fn run(j: *const @This(), bi: usize) void {
                const oy = j.oy_base + bi;
                const ya = bi * j.fy;
                const yb = @min(j.rows_total, ya + j.fy);
                if (yb <= ya) {
                    @memset(j.out[oy * j.w2 * 4 ..][0 .. j.w2 * 4], 0);
                    return;
                }
                if (j.fx == 1 and j.fy == 1) {
                    const row = j.buf[ya * j.row_bytes ..][0..j.row_bytes];
                    j.conv.convertRange(row, 0, j.w, j.out[oy * j.w2 * 4 ..][0 .. j.w * 4]);
                    return;
                }
                var acc_buf: [SPAN * 4]u32 = undefined;
                var rgba_buf: [SPAN * 4]u8 = undefined;
                const span = SPAN - (SPAN % j.fx);
                var x0: usize = 0;
                while (x0 < j.w) : (x0 += span) {
                    const x1 = @min(j.w, x0 + span);
                    const ox0 = x0 / j.fx;
                    const nox = (x1 - x0 + j.fx - 1) / j.fx;
                    const acc = acc_buf[0 .. nox * 4];
                    @memset(acc, 0);
                    for (ya..yb) |y| {
                        const row = j.buf[y * j.row_bytes ..][0..j.row_bytes];
                        const rgba = rgba_buf[0 .. (x1 - x0) * 4];
                        j.conv.convertRange(row, x0, x1, rgba);
                        if (j.fx == 1) {
                            for (0..(x1 - x0) * 4) |q| acc[q] += rgba[q];
                        } else {
                            for (0..x1 - x0) |k| {
                                const o = (k / j.fx) * 4;
                                inline for (0..4) |q| acc[o + q] += rgba[k * 4 + q];
                            }
                        }
                    }
                    const cnt_y = yb - ya;
                    for (0..nox) |k| {
                        const cx = @min(j.fx, x1 - (x0 + k * j.fx));
                        const n: u32 = @intCast(cx * cnt_y);
                        const o = j.out[(oy * j.w2 + ox0 + k) * 4 ..][0..4];
                        inline for (0..4) |q| o[q] = @intCast((acc[k * 4 + q] + n / 2) / n);
                    }
                }
            }
        };
        var oy_cur: usize = 0;
        var y_cur: usize = 0;
        while (oy_cur < h2 and y_cur < h) {
            const want_oy = @min(batch_oy, h2 - oy_cur);
            const want_rows = @min(want_oy * fy, h - y_cur);
            var got: usize = 0;
            while (got < want_rows) : (got += 1) {
                const rrow = src.next() orelse break;
                @memcpy(chunk_buf[got * src.row_bytes ..][0..src.row_bytes], rrow[0..src.row_bytes]);
            }
            if (got == 0) break;
            const n_oy = (got + fy - 1) / fy;
            const cjob = CJob{
                .conv = &conv,
                .buf = chunk_buf,
                .row_bytes = src.row_bytes,
                .w = w,
                .fx = fx,
                .fy = fy,
                .w2 = w2,
                .oy_base = oy_cur,
                .rows_total = got,
                .out = out,
            };
            parallel.forEach(n_oy, &cjob, CJob.run);
            oy_cur += n_oy;
            y_cur += got;
            if (got < want_rows) break;
        }
        if (oy_cur < h2) @memset(out[oy_cur * w2 * 4 ..], 0);
        return .{ .w = w2, .h = h2, .px = out, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
    }
    @memset(out, 0);
    const acc = try gpa.alloc(u32, w2 * 4);
    defer gpa.free(acc);
    @memset(acc, 0);
    const rgba = try gpa.alloc(u8, w * 4);
    defer gpa.free(rgba);
    var conv = try Converter.init(gpa, info);
    defer conv.deinit(gpa);
    var rows_in: usize = 0;
    var oy: usize = 0;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = src.next() orelse break;
        conv.convert(row, rgba);
        if (fx == 1) {
            for (0..w * 4) |i| acc[i] += rgba[i];
        } else {
            var x: usize = 0;
            var ox: usize = 0;
            while (x < w) : (ox += 1) {
                const e = @min(w, x + fx);
                var s0: u32 = 0;
                var s1: u32 = 0;
                var s2: u32 = 0;
                var s3: u32 = 0;
                for (x..e) |xx| {
                    const p = rgba[xx * 4 ..][0..4];
                    s0 += p[0];
                    s1 += p[1];
                    s2 += p[2];
                    s3 += p[3];
                }
                acc[ox * 4 + 0] += s0;
                acc[ox * 4 + 1] += s1;
                acc[ox * 4 + 2] += s2;
                acc[ox * 4 + 3] += s3;
                x = e;
            }
        }
        rows_in += 1;
        if (rows_in == fy or y + 1 == h) {
            flushRow(acc, out[oy * w2 * 4 ..][0 .. w2 * 4], w, fx, rows_in);
            @memset(acc, 0);
            rows_in = 0;
            oy += 1;
        }
    }
    if (rows_in > 0 and oy < h2) flushRow(acc, out[oy * w2 * 4 ..][0 .. w2 * 4], w, fx, rows_in);
    return .{ .w = w2, .h = h2, .px = out, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
}

/// Flate grande sin predictor: inflate paralelo y reducción en paralelo por bandas de filas.
fn decodeReducedParallel(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, fx_in: usize, fy_in: usize) !?Reduced {
    const r = c.r;
    const doc = r.doc;
    const gpa = r.gpa;
    if (doc.crypt != null or s.raw.len < (16 << 20) or parallel.threadCount() < 2) return null;
    if (info.kind == .stencil or info.bpc > 8) return null;
    const fo = doc.resolve(d.get("Filter") orelse .null);
    const fname = fo.getName() orelse blk: {
        const a = fo.getArray() orelse return null;
        if (a.len != 1) return null;
        break :blk doc.resolve(a[0]).getName() orelse return null;
    };
    if (!std.mem.eql(u8, fname, "FlateDecode") and !std.mem.eql(u8, fname, "Fl")) return null;
    const pa = doc.resolve(d.get("DecodeParms") orelse .null);
    const parms = if (pa.getArray()) |pp| (if (pp.len > 0) doc.resolve(pp[0]).getDict() else null) else pa.getDict();
    if (parms) |p| {
        if (doc.getInt(p, "Predictor", 1) > 1) return null;
    }
    const w = info.w;
    const h = info.h;
    const fx = @max(1, @min(fx_in, w));
    const fy = boxRows(fx, @max(1, @min(fy_in, h)));
    const w2 = (w + fx - 1) / fx;
    const h2 = (h + fy - 1) / fy;
    const row_bytes = (w * info.nc * info.bpc + 7) / 8;
    const total_bytes = h *| row_bytes;
    if (total_bytes < (16 << 20)) return null;
    var conv = try Converter.init(gpa, info);
    defer conv.deinit(gpa);
    const acc = try gpa.alloc(u32, w2 * h2 * 4);
    defer gpa.free(acc);
    @memset(acc, 0);
    // El inflate paralelo entrega trozos desordenados y desde varios hilos. Cada hilo suma lo
    // suyo en su propio estado y lo vuelca con un cerrojo al cambiar de fila reducida. En RGB8 se
    // suma byte a byte en columnas u16 (sirve cualquier trozo de fila, también los partidos entre
    // dos trozos) y el alfa sale al final de los bytes recibidos; en el resto, las filas partidas
    // se recomponen aparte para convertirlas enteras. Las sumas son enteras: el orden no cambia
    // el resultado.
    const Worker = struct {
        col: []u16 = &.{}, // RGB8: sumas por byte de lo pendiente
        local: []u32 = &.{}, // acumulador de una fila reducida
        oy: usize = 0,
        nr: usize = 0, // tramos sumados en col (en u16 caben 257)
        nbytes: usize = 0, // bytes RGB8 sumados en esta fila reducida
        any: bool = false, // hay algo en local/col
    };
    const Sink = struct {
        gpa: Allocator,
        conv: *const Converter,
        acc: []u32,
        oy_bytes: []usize, // RGB8: bytes recibidos por fila reducida
        w: usize,
        h: usize,
        fx: usize,
        fy: usize,
        w2: usize,
        row_bytes: usize,
        workers: []Worker,
        mu: std.Thread.Mutex = .{},
        partials: std.ArrayList(Partial) = .empty,
        received: std.atomic.Value(usize) = .init(0),
        failed: bool = false,

        const Partial = struct { y: usize, buf: []u8, filled: usize };

        pub fn consumeAt(sk: *@This(), wi: usize, offset: usize, bytes_in: []const u8) void {
            const rb = sk.row_bytes;
            const total = sk.h * rb;
            if (offset >= total) return;
            var b = bytes_in[0..@min(bytes_in.len, total - offset)];
            _ = sk.received.fetchAdd(b.len, .monotonic);
            var off = offset;
            if (sk.conv.fast == .rgb8) {
                const st = sk.state(wi) orelse return;
                while (b.len > 0) {
                    const at = off % rb;
                    const n = @min(rb - at, b.len);
                    sk.addSeg(st, off / rb, at, b[0..n]);
                    off += n;
                    b = b[n..];
                }
                return;
            }
            const r0 = off % rb;
            if (r0 != 0) {
                const n = @min(rb - r0, b.len);
                sk.partial(wi, off / rb, r0, b[0..n]);
                off += n;
                b = b[n..];
            }
            const nfull = b.len / rb;
            if (nfull > 0) sk.rows(wi, off / rb, b[0 .. nfull * rb], nfull);
            const rest = b[nfull * rb ..];
            if (rest.len > 0) sk.partial(wi, off / rb + nfull, 0, rest);
        }

        fn state(sk: *@This(), wi: usize) ?*Worker {
            const st = &sk.workers[wi];
            if (st.local.len == 0) {
                st.local = sk.gpa.alloc(u32, sk.w2 * 4) catch {
                    sk.failed = true;
                    return null;
                };
                @memset(st.local, 0);
                if (sk.conv.fast == .rgb8) {
                    st.col = sk.gpa.alloc(u16, sk.row_bytes) catch {
                        sk.failed = true;
                        return null;
                    };
                    @memset(st.col, 0);
                }
            }
            return st;
        }

        /// RGB8: bytes [at, at+seg.len) de la fila y.
        fn addSeg(sk: *@This(), st: *Worker, y: usize, at: usize, seg: []const u8) void {
            const oy = y / sk.fy;
            if (st.any and oy != st.oy) sk.flushWorker(st);
            st.oy = oy;
            st.any = true;
            if (st.nr == 257) {
                colsRgb8(st.local, st.col, sk.w, sk.fx);
                @memset(st.col, 0);
                st.nr = 0;
            }
            addRow(st.col[at .. at + seg.len], seg);
            st.nr += 1;
            st.nbytes += seg.len;
        }

        /// Parte de una fila: se guarda hasta tenerla entera.
        fn partial(sk: *@This(), wi: usize, y: usize, at: usize, bytes: []const u8) void {
            var done: ?[]u8 = null;
            {
                sk.mu.lock();
                defer sk.mu.unlock();
                var idx: ?usize = null;
                for (sk.partials.items, 0..) |pp, i| {
                    if (pp.y == y) idx = i;
                }
                if (idx == null) {
                    const buf = sk.gpa.alloc(u8, sk.row_bytes) catch {
                        sk.failed = true;
                        return;
                    };
                    sk.partials.append(sk.gpa, .{ .y = y, .buf = buf, .filled = 0 }) catch {
                        sk.gpa.free(buf);
                        sk.failed = true;
                        return;
                    };
                    idx = sk.partials.items.len - 1;
                }
                const pp = &sk.partials.items[idx.?];
                @memcpy(pp.buf[at .. at + bytes.len], bytes);
                pp.filled += bytes.len;
                if (pp.filled == sk.row_bytes) {
                    done = pp.buf;
                    _ = sk.partials.swapRemove(idx.?);
                }
            }
            if (done) |buf| {
                sk.rows(wi, y, buf, 1);
                sk.gpa.free(buf);
            }
        }

        /// Vuelca lo pendiente del hilo en el acumulador global.
        fn flushWorker(sk: *@This(), st: *Worker) void {
            if (!st.any) return;
            if (st.nr > 0) {
                colsRgb8(st.local, st.col, sk.w, sk.fx);
                @memset(st.col, 0);
                st.nr = 0;
            }
            {
                sk.mu.lock();
                defer sk.mu.unlock();
                const dst = sk.acc[st.oy * sk.w2 * 4 ..][0 .. sk.w2 * 4];
                for (dst, st.local) |*dv, l| dv.* += l;
                sk.oy_bytes[st.oy] += st.nbytes;
            }
            @memset(st.local, 0);
            st.nbytes = 0;
            st.any = false;
        }

        /// n filas completas a partir de y0 (salvo RGB8).
        fn rows(sk: *@This(), wi: usize, y0: usize, data: []const u8, n: usize) void {
            const st = sk.state(wi) orelse return;
            var rgba: [4096 * 4]u8 = undefined;
            for (0..n) |i| {
                const y = y0 + i;
                if (st.any and y / sk.fy != st.oy) sk.flushWorker(st);
                st.oy = y / sk.fy;
                st.any = true;
                const row = data[i * sk.row_bytes ..][0..sk.row_bytes];
                // conversión por tramos de 4096 píxeles
                var x: usize = 0;
                while (x < sk.w) {
                    const xe = @min(sk.w, x + 4096 - (4096 % sk.fx));
                    sk.conv.convertRange(row, x, xe, rgba[0 .. (xe - x) * 4]);
                    accRgba(st.local, rgba[0 .. (xe - x) * 4], x, sk.fx);
                    x = xe;
                }
            }
        }
    };
    const workers = try gpa.alloc(Worker, parallel.threadCount());
    for (workers) |*wk| wk.* = .{};
    defer {
        for (workers) |wk| {
            gpa.free(wk.col);
            gpa.free(wk.local);
        }
        gpa.free(workers);
    }
    const oy_bytes = try gpa.alloc(usize, h2);
    defer gpa.free(oy_bytes);
    @memset(oy_bytes, 0);
    var sink = Sink{ .gpa = gpa, .conv = &conv, .acc = acc, .oy_bytes = oy_bytes, .w = w, .h = h, .fx = fx, .fy = fy, .w2 = w2, .row_bytes = row_bytes, .workers = workers };
    defer {
        for (sink.partials.items) |pp| gpa.free(pp.buf);
        sink.partials.deinit(gpa);
    }
    const start = inflate.skipZlibHeader(s.raw);
    const max_out = @min(@max(total_bytes *| 2, 64 << 20), 1 << 33);
    _ = pinflate.runUnorderedOpts(gpa, s.raw[start..], &sink, row_bytes, .{ .expect = total_bytes, .max_out = max_out }) catch |e| {
        if (e != error.TooBig or sink.received.load(.monotonic) < total_bytes) return e;
    };
    for (workers) |*wk| sink.flushWorker(wk);
    if (sink.failed) return error.OutOfMemory;
    if (conv.fast == .rgb8) {
        // alfa: 255 por píxel de las filas recibidas
        for (0..h2) |oy| {
            const nrows = oy_bytes[oy] / row_bytes;
            for (0..w2) |ox| {
                const cols = @min(fx, w - ox * fx);
                acc[(oy * w2 + ox) * 4 + 3] = @intCast(255 * cols * nrows);
            }
        }
    }
    // medias
    const out = try gpa.alloc(u8, w2 * h2 * 4);
    errdefer gpa.free(out);
    for (0..h2) |oy| {
        const rows_n = @min(fy, h - oy * fy);
        for (0..w2) |ox| {
            const cols = @min(fx, w - ox * fx);
            const nn: u32 = @intCast(cols * rows_n);
            const a = acc[(oy * w2 + ox) * 4 ..][0..4];
            const o = out[(oy * w2 + ox) * 4 ..][0..4];
            inline for (0..4) |k| o[k] = @intCast(@min(255, (a[k] + nn / 2) / nn));
        }
    }
    return .{ .w = w2, .h = h2, .px = out, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
}

/// col[i] += row[i] (bytes a u16).
fn addRow(col: []u16, row: []const u8) void {
    const L = 32;
    var i: usize = 0;
    while (i + L <= row.len) : (i += L) {
        const r: @Vector(L, u8) = row[i..][0..L].*;
        const c: @Vector(L, u16) = col[i..][0..L].*;
        col[i..][0..L].* = c + @as(@Vector(L, u16), r);
    }
    while (i < row.len) : (i += 1) col[i] += row[i];
}

/// Agrupa las sumas por columna de filas RGB8 en el acumulador (RGB, sin alfa), de fx en fx.
fn colsRgb8(acc: []u32, col: []const u16, w: usize, fx: usize) void {
    var x: usize = 0;
    var ox: usize = 0;
    while (x < w) : (ox += 1) {
        const e = @min(w, x + fx);
        var s0: u32 = 0;
        var s1: u32 = 0;
        var s2: u32 = 0;
        const p = col[x * 3 .. e * 3];
        var i: usize = 0;
        while (i < p.len) : (i += 3) {
            s0 += p[i];
            s1 += p[i + 1];
            s2 += p[i + 2];
        }
        acc[ox * 4 + 0] += s0;
        acc[ox * 4 + 1] += s1;
        acc[ox * 4 + 2] += s2;
        x = e;
    }
}

/// Suma píxeles RGBA (de la columna x0 en adelante; x0 múltiplo de fx) en el acumulador.
fn accRgba(acc: []u32, rgba: []const u8, x0: usize, fx: usize) void {
    const n = rgba.len / 4;
    var i: usize = 0;
    while (i < n) {
        const x = x0 + i;
        const ox = x / fx;
        const e = @min(n, (ox + 1) * fx - x0);
        var sm = [4]u32{ 0, 0, 0, 0 };
        for (i..e) |k| {
            inline for (0..4) |q| sm[q] += rgba[k * 4 + q];
        }
        inline for (0..4) |q| acc[ox * 4 + q] += sm[q];
        i = e;
    }
}

fn flushRow(acc: []const u32, out: []u8, w: usize, fx: usize, rows: usize) void {
    const w2 = out.len / 4;
    for (0..w2) |ox| {
        const cols = @min(fx, w - ox * fx);
        const n: u32 = @intCast(cols * rows);
        const half = n / 2;
        inline for (0..4) |k| out[ox * 4 + k] = @intCast((acc[ox * 4 + k] + half) / n);
    }
}

/// CalRGB con muestras de 8 bits: la gamma de cada componente y la codificación de sRGB, en tablas.
const CalTab = struct {
    const N = 4096;
    col: [3][256]@Vector(4, f32), // lo que aporta cada componente a R, G y B lineales, en 0..N-1
    enc: [N]u8,

    fn create(gpa: Allocator, k: *const color.CalRGB) !*CalTab {
        const t = try gpa.create(CalTab);
        for (0..3) |i| for (&t.col[i], 0..) |*o, v| {
            const p = std.math.pow(f64, @as(f64, @floatFromInt(v)) / 255, k.g[i]) * (N - 1);
            o.* = .{ @floatCast(k.m[i] * p), @floatCast(k.m[3 + i] * p), @floatCast(k.m[6 + i] * p), 0 };
        };
        for (&t.enc, 0..) |*o, v| o.* = @intFromFloat(color.gamma(@as(f64, @floatFromInt(v)) / (N - 1)) * 255 + 0.5);
        return t;
    }

    inline fn get(t: *const CalTab, s: [3]u8) [4]u8 {
        const V = @Vector(4, f32);
        const v = t.col[0][s[0]] + t.col[1][s[1]] + t.col[2][s[2]] + @as(V, @splat(0.5));
        const q: @Vector(4, u32) = @intFromFloat(@max(@as(V, @splat(0)), @min(v, @as(V, @splat(N - 1)))));
        return .{ t.enc[q[0]], t.enc[q[1]], t.enc[q[2]], 255 };
    }
};

/// Lab con muestras de 8 bits: sustituye los 3 `pow(c, 1/2.4)` por píxel por la tabla sRGB `enc`.
const LabTab = struct {
    const N = 4096;
    wp: [3]f32,
    m: [9]f32,
    l_fy: [256]f32,
    a_off: [256]f32,
    b_off: [256]f32,
    enc: [N]u8,

    fn create(gpa: Allocator, wp: [3]f64, m: [9]f64, range: [4]f64, decode: *const [2 * color.MAX_COMPS]f64) !*LabTab {
        const t = try gpa.create(LabTab);
        for (0..3) |i| t.wp[i] = @floatCast(wp[i]);
        for (0..9) |i| t.m[i] = @floatCast(m[i]);
        const d0 = decode[0];
        const s0 = (decode[1] - decode[0]) / 255.0;
        const d1 = decode[2];
        const s1 = (decode[3] - decode[2]) / 255.0;
        const d2 = decode[4];
        const s2 = (decode[5] - decode[4]) / 255.0;
        const a_lo = @min(range[0], range[1]);
        const a_hi = @max(range[0], range[1]);
        const b_lo = @min(range[2], range[3]);
        const b_hi = @max(range[2], range[3]);
        for (0..256) |v| {
            const fv: f64 = @floatFromInt(v);
            const l = std.math.clamp(d0 + fv * s0, 0.0, 100.0);
            const a = std.math.clamp(d1 + fv * s1, a_lo, a_hi);
            const b = std.math.clamp(d2 + fv * s2, b_lo, b_hi);
            t.l_fy[v] = @floatCast((l + 16.0) / 116.0);
            t.a_off[v] = @floatCast(a / 500.0);
            t.b_off[v] = @floatCast(b / 200.0);
        }
        for (&t.enc, 0..) |*o, v| o.* = @intFromFloat(color.gamma(@as(f64, @floatFromInt(v)) / (N - 1)) * 255.0 + 0.5);
        return t;
    }

    inline fn f3(x: f32) f32 {
        return if (x >= 6.0 / 29.0) x * x * x else (108.0 / 841.0) * (x - 4.0 / 29.0);
    }

    inline fn get(t: *const LabTab, s: [3]u8) [4]u8 {
        const fy = t.l_fy[s[0]];
        const x = t.wp[0] * f3(fy + t.a_off[s[1]]);
        const y = t.wp[1] * f3(fy);
        const z = t.wp[2] * f3(fy - t.b_off[s[2]]);
        const scale: f32 = @floatFromInt(N - 1);
        const r = (t.m[0] * x + t.m[1] * y + t.m[2] * z) * scale + 0.5;
        const g = (t.m[3] * x + t.m[4] * y + t.m[5] * z) * scale + 0.5;
        const b = (t.m[6] * x + t.m[7] * y + t.m[8] * z) * scale + 0.5;
        const ir: usize = @intFromFloat(std.math.clamp(r, 0.0, scale));
        const ig: usize = @intFromFloat(std.math.clamp(g, 0.0, scale));
        const ib: usize = @intFromFloat(std.math.clamp(b, 0.0, scale));
        return .{ t.enc[ir], t.enc[ig], t.enc[ib], 255 };
    }
};

/// Convierte filas de muestras a RGBA8 premultiplicado.
const Converter = struct {
    info: *const Info,
    lut: ?[]u8 = null, // 1 componente de <= 8 bits: valor de muestra -> rgb
    fast: enum { none, gray8, rgb8, cmyk8, cmyk8_inv, cal8, lab8 } = .none,
    cal: ?*CalTab = null, // CalRGB de 8 bits por componente
    lab: ?*LabTab = null, // Lab de 8 bits por componente
    maxv: f64,

    fn init(gpa: Allocator, info: *const Info) !Converter {
        var cv = Converter{ .info = info, .maxv = @floatFromInt((@as(u64, 1) << @intCast(info.bpc)) - 1) };
        const dflt = blk: {
            for (0..info.nc) |k| {
                if (info.decode[2 * k] != 0 or info.decode[2 * k + 1] != 1) break :blk false;
            }
            break :blk true;
        };
        if (info.kind == .color and info.bpc == 8 and info.key == null) {
            if (dflt) {
                switch (info.cs.?.*) {
                    .gray => cv.fast = .gray8,
                    .rgb => cv.fast = .rgb8,
                    .cmyk => {
                        color.ensureCmykLut();
                        cv.fast = .cmyk8;
                    },
                    .calrgb => |*k| {
                        cv.cal = try CalTab.create(gpa, k);
                        cv.fast = .cal8;
                    },
                    else => {},
                }
            } else if (info.cs.?.* == .cmyk) {
                // JPEG CMYK de Adobe con /Decode [1 0 1 0 1 0 1 0]
                if (info.decode[0] == 1 and info.decode[1] == 0 and info.decode[2] == 1 and info.decode[3] == 0 and
                    info.decode[4] == 1 and info.decode[5] == 0 and info.decode[6] == 1 and info.decode[7] == 0)
                {
                    color.ensureCmykLut();
                    cv.fast = .cmyk8_inv;
                }
            }
            if (cv.fast == .none and info.cs.?.* == .lab) {
                const lb = info.cs.?.lab;
                cv.lab = try LabTab.create(gpa, lb.wp, lb.rgb, lb.range, &info.decode);
                cv.fast = .lab8;
            }
        }
        if (cv.fast == .none and info.kind != .stencil and info.nc == 1 and info.bpc <= 8) {
            const n = @as(usize, 1) << @intCast(info.bpc);
            const lut = try gpa.alloc(u8, n * 3);
            for (0..n) |v| {
                const val = info.decode[0] + @as(f64, @floatFromInt(v)) * (info.decode[1] - info.decode[0]) / cv.maxv;
                const rgb = if (info.kind == .alpha) [3]f32{ @floatCast(val), @floatCast(val), @floatCast(val) } else info.cs.?.toRGB(&.{val});
                for (0..3) |k| lut[v * 3 + k] = @intFromFloat(std.math.clamp(rgb[k] * 255 + 0.5, 0, 255));
            }
            cv.lut = lut;
        }
        return cv;
    }

    fn deinit(cv: *Converter, gpa: Allocator) void {
        if (cv.lut) |l| gpa.free(l);
        if (cv.cal) |t| gpa.destroy(t);
        if (cv.lab) |t| gpa.destroy(t);
    }

    inline fn sample(row: []const u8, idx: usize, bpc: u32) u32 {
        switch (bpc) {
            8 => return row[idx],
            16 => return (@as(u32, row[idx * 2]) << 8) | row[idx * 2 + 1],
            else => {
                const bit = idx * bpc;
                if (bpc == 1) return (row[bit >> 3] >> @intCast(7 - (bit & 7))) & 1;
                if (bpc == 2) return (row[bit >> 3] >> @intCast(6 - (bit & 7))) & 3;
                if (bpc == 4) return (row[bit >> 3] >> @intCast(4 - (bit & 7))) & 15;
                var v: u32 = 0;
                var k: u32 = 0;
                while (k < bpc) : (k += 1) {
                    const b = bit + k;
                    v = (v << 1) | ((row[b >> 3] >> @intCast(7 - (b & 7))) & 1);
                }
                return v;
            },
        }
    }

    fn convert(cv: *const Converter, row: []const u8, out: []u8) void {
        cv.convertRange(row, 0, cv.info.w, out);
    }

    /// Convierte las columnas [xa, xb) de la fila; out[0] es la columna xa.
    fn convertRange(cv: *const Converter, row: []const u8, xa: usize, xb: usize, out: []u8) void {
        const info = cv.info;
        switch (cv.fast) {
            .rgb8 => {
                for (xa..xb) |x| {
                    out[(x - xa) * 4 ..][0..4].* = .{ row[x * 3], row[x * 3 + 1], row[x * 3 + 2], 255 };
                }
                return;
            },
            .gray8 => {
                for (xa..xb) |x| out[(x - xa) * 4 ..][0..4].* = .{ row[x], row[x], row[x], 255 };
                return;
            },
            .cmyk8 => {
                var last: [4]u8 = .{ 0, 0, 0, 0 };
                var last_rgb: [4]u8 = color.cmykU8ToRGBA(0, 0, 0, 0);
                for (xa..xb) |x| {
                    const px = row[x * 4 ..][0..4].*;
                    if (!std.mem.eql(u8, &px, &last)) {
                        last = px;
                        last_rgb = color.cmykU8ToRGBA(px[0], px[1], px[2], px[3]);
                    }
                    out[(x - xa) * 4 ..][0..4].* = last_rgb;
                }
                return;
            },
            .cmyk8_inv => {
                var last: [4]u8 = .{ 255, 255, 255, 255 };
                var last_rgb: [4]u8 = color.cmykU8ToRGBA(0, 0, 0, 0);
                for (xa..xb) |x| {
                    const px = row[x * 4 ..][0..4].*;
                    if (!std.mem.eql(u8, &px, &last)) {
                        last = px;
                        last_rgb = color.cmykU8ToRGBA(255 - px[0], 255 - px[1], 255 - px[2], 255 - px[3]);
                    }
                    out[(x - xa) * 4 ..][0..4].* = last_rgb;
                }
                return;
            },
            .cal8 => {
                const t = cv.cal.?;
                for (xa..xb) |x| out[(x - xa) * 4 ..][0..4].* = t.get(row[x * 3 ..][0..3].*);
                return;
            },
            .lab8 => {
                const t = cv.lab.?;
                for (xa..xb) |x| out[(x - xa) * 4 ..][0..4].* = t.get(row[x * 3 ..][0..3].*);
                return;
            },
            .none => {},
        }
        switch (info.kind) {
            .stencil => {
                const paint_on: u32 = if (info.decode[0] < info.decode[1]) 0 else 1;
                for (xa..xb) |x| {
                    const v = sample(row, x, info.bpc);
                    const a: u8 = if (info.bpc == 1) (if (v == paint_on) 255 else 0) else if (v == 0) 255 else 0;
                    out[(x - xa) * 4 ..][0..4].* = .{ a, a, a, a };
                }
            },
            .alpha => {
                for (xa..xb) |x| {
                    const v = sample(row, x, info.bpc);
                    var a: u8 = undefined;
                    if (cv.lut) |l| {
                        a = l[v * 3];
                    } else {
                        const val = info.decode[0] + @as(f64, @floatFromInt(v)) * (info.decode[1] - info.decode[0]) / cv.maxv;
                        a = @intFromFloat(std.math.clamp(val * 255 + 0.5, 0, 255));
                    }
                    out[(x - xa) * 4 ..][0..4].* = .{ a, a, a, a };
                }
            },
            .color => {
                const nc = info.nc;
                var comps: [color.MAX_COMPS]f64 = undefined;
                for (xa..xb) |x| {
                    var masked = info.key != null;
                    var rgb8: [3]u8 = undefined;
                    if (cv.lut) |l| {
                        const v = sample(row, x, info.bpc);
                        if (info.key) |k| masked = @as(i64, v) >= k[0] and @as(i64, v) <= k[1];
                        rgb8 = .{ l[v * 3], l[v * 3 + 1], l[v * 3 + 2] };
                    } else {
                        for (0..nc) |k| {
                            const v = sample(row, x * nc + k, info.bpc);
                            if (info.key) |kk| {
                                if (!(@as(i64, v) >= kk[2 * k] and @as(i64, v) <= kk[2 * k + 1])) masked = false;
                            }
                            comps[k] = info.decode[2 * k] + @as(f64, @floatFromInt(v)) * (info.decode[2 * k + 1] - info.decode[2 * k]) / cv.maxv;
                        }
                        const rgb = info.cs.?.toRGB(comps[0..nc]);
                        for (0..3) |k| rgb8[k] = @intFromFloat(std.math.clamp(rgb[k] * 255 + 0.5, 0, 255));
                    }
                    out[(x - xa) * 4 ..][0..4].* = if (masked) .{ 0, 0, 0, 0 } else .{ rgb8[0], rgb8[1], rgb8[2], 255 };
                }
            },
        }
    }
};

// ------------------------------------------------------------------ muestreo

const ImgShader = struct {
    img: *const Reduced,
    alpha: ?*const Reduced,
    matte: ?[3]f32 = null,
    inv: Matrix,
    smooth: bool,
    /// media de una caja de estos píxeles de imagen, en vez de una muestra
    area: ?[2]f64 = null,
    alpha_area: ?[2]f64 = null,
    stencil: ?[3]f32,

    inline fn applyAlphaMatte(o: *[4]f32, m: f32, matte: ?[3]f32) void {
        const na = o[3] * m;
        if (!(na > 1e-6) or !(m > 1e-6)) {
            o.* = .{ 0, 0, 0, 0 };
            return;
        }
        if (matte) |mt| {
            const inv_m = 1.0 / m;
            o[0] = std.math.clamp(mt[0] + (o[0] - mt[0]) * inv_m, 0.0, 1.0);
            o[1] = std.math.clamp(mt[1] + (o[1] - mt[1]) * inv_m, 0.0, 1.0);
            o[2] = std.math.clamp(mt[2] + (o[2] - mt[2]) * inv_m, 0.0, 1.0);
        }
        o[3] = na;
    }

    fn shader(s: *const ImgShader) canvas.Shader {
        return .{ .ctx = s, .rowFn = rowThunk };
    }

    /// Una fila con `area` y la imagen sin giro: las filas de imagen y sus pesos valen para toda ella.
    fn areaRow(s: *const ImgShader, b: [2]f64, py: f64, x0: i32, out: [][4]f32) void {
        const img = s.img;
        const hf: f64 = @floatFromInt(img.h);
        const v = std.math.clamp(1 - (s.inv.d * py + s.inv.f), 0, 1) * hf;
        const y0 = std.math.clamp(v - b[1] / 2, 0, hf);
        const y1 = std.math.clamp(v + b[1] / 2, 0, hf);
        var rows: [10][]const u8 = undefined;
        var wts: [10]f32 = undefined;
        var n: usize = 0;
        var y: usize = @intFromFloat(@floor(y0));
        while (n < rows.len and y < img.h and @as(f64, @floatFromInt(y)) < y1) : (y += 1) {
            const fy: f64 = @floatFromInt(y);
            rows[n] = img.px[y * img.w * 4 ..][0 .. img.w * 4];
            wts[n] = @floatCast((@min(y1, fy + 1) - @max(y0, fy)) / ((y1 - y0) * 255));
            n += 1;
        }
        const wf: f32 = @floatFromInt(img.w);
        const half: f32 = @floatCast(b[0] / 2);
        const col = s.stencil orelse [3]f32{ 0, 0, 0 };
        for (out, 0..) |*o, i| {
            const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const u: f32 = @as(f32, @floatCast(std.math.clamp(s.inv.a * px + s.inv.e, 0, 1))) * wf;
            const xa = @max(u - half, 0);
            const xb = @min(u + half, wf);
            const ia: usize = @intFromFloat(xa);
            const ib: usize = @min(img.w - 1, @as(usize, @intFromFloat(xb)));
            var sum: f32 = 0;
            var x = @min(ia, ib);
            while (x <= ib) : (x += 1) {
                const fx: f32 = @floatFromInt(x);
                var t: f32 = 0;
                for (rows[0..n], wts[0..n]) |r, w| t += w * @as(f32, @floatFromInt(r[x * 4 + 3]));
                sum += t * @max(0, @min(xb, fx + 1) - @max(xa, fx));
            }
            o.* = .{ col[0], col[1], col[2], if (xb > xa) std.math.clamp(sum / (xb - xa), 0, 1) else 0 };
        }
    }

    /// Una fila de color con `area` y sin giro ni máscara aparte: filas y pesos verticales una vez por fila.
    fn areaRowColor(s: *const ImgShader, b: [2]f64, py: f64, x0: i32, out: [][4]f32) void {
        const V = @Vector(4, f32);
        const img = s.img;
        const wf, const hf = img.size();
        const v_norm = 1.0 - (s.inv.d * py + s.inv.f);
        const ys = boxSpan(v_norm * hf, b[1], hf);
        var rows: [10][]const u8 = undefined;
        var wts: [10]f32 = undefined;
        var n: usize = 0;
        var y: usize = @intFromFloat(@min(ys[0], @ceil(hf) - 1));
        const y1: usize = @min(img.h, @as(usize, @intFromFloat(@ceil(ys[1]))));
        const inv_yh: f64 = 1.0 / ((ys[1] - ys[0]) * 255.0);
        while (n < rows.len and y < y1) : (y += 1) {
            const fy: f64 = @floatFromInt(y);
            rows[n] = img.px[y * img.w * 4 ..][0 .. img.w * 4];
            wts[n] = @floatCast((@min(ys[1], fy + 1.0) - @max(ys[0], fy)) * inv_yh);
            n += 1;
        }
        const half_x = b[0] * 0.5;
        const max_x_idx = @ceil(wf) - 1.0;
        const u_step = s.inv.a * wf;
        var uc = (s.inv.a * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.e) * wf;
        for (out) |*o| {
            const xs = boxSpan(uc, b[0], wf);
            uc += u_step;
            const xi0: usize = @intFromFloat(@min(xs[0], max_x_idx));
            const xi1: usize = @min(img.w, @as(usize, @intFromFloat(@ceil(xs[1]))));
            _ = half_x;
            var sum: V = @splat(0);
            for (xi0..xi1) |x| {
                var wx: f32 = 1.0;
                if (x == xi0 or x + 1 == xi1) {
                    const fx: f64 = @floatFromInt(x);
                    wx = @floatCast(@min(xs[1], fx + 1.0) - @max(xs[0], fx));
                }
                var col_v: V = @splat(0);
                for (rows[0..n], wts[0..n]) |r, wy| {
                    col_v += @as(V, @floatFromInt(@as(@Vector(4, u8), r[x * 4 ..][0..4].*))) * @as(V, @splat(wy));
                }
                sum += col_v * @as(V, @splat(wx));
            }
            const inv_xw: f32 = @floatCast(1.0 / (xs[1] - xs[0]));
            const p = @min(sum * @as(V, @splat(inv_xw)), @as(V, @splat(1.0)));
            if (p[3] > 0) {
                const k = 1.0 / p[3];
                o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
            } else o.* = .{ 0, 0, 0, 0 };
        }
    }

    /// Fila sin giro ni `area` ni máscara aparte: `y` y sus pesos se calculan una sola vez por fila.
    fn sampleRowFast(s: *const ImgShader, py: f64, x0: i32, out: [][4]f32) void {
        const V = @Vector(4, f32);
        const img = s.img;
        const wf, const hf = img.size();
        const v = std.math.clamp(1.0 - (s.inv.d * py + s.inv.f), 0.0, 1.0);
        const inv255: V = @splat(1.0 / 255.0);
        const max_xi = @ceil(wf) - 1.0;
        const u_step = s.inv.a;
        var u_raw = s.inv.a * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.e;
        if (!s.smooth) {
            const yi: usize = @intFromFloat(@min(@ceil(hf) - 1.0, @floor(v * hf)));
            const row = img.px[yi * img.w * 4 ..][0 .. img.w * 4];
            for (out) |*o| {
                const u = std.math.clamp(u_raw, 0.0, 1.0);
                u_raw += u_step;
                const xi: usize = @intFromFloat(@min(max_xi, @floor(u * wf)));
                const p = @as(V, @floatFromInt(@as(@Vector(4, u8), row[xi * 4 ..][0..4].*))) * inv255;
                if (s.stencil) |col| {
                    o.* = .{ col[0], col[1], col[2], p[3] };
                } else if (p[3] > 0) {
                    if (p[3] >= 1.0) {
                        o.* = .{ p[0], p[1], p[2], 1.0 };
                    } else {
                        const k = 1.0 / p[3];
                        o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
                    }
                } else o.* = .{ 0, 0, 0, 0 };
            }
            return;
        }
        const fy = std.math.clamp(v * hf - 0.5, 0.0, @ceil(hf) - 1.0);
        const y0: usize = @intFromFloat(@floor(fy));
        const y1 = @min(y0 + 1, img.h - 1);
        const ty: f32 = @floatCast(fy - @floor(fy));
        const omy = 1.0 - ty;
        const row0 = img.px[y0 * img.w * 4 ..][0 .. img.w * 4];
        const row1 = img.px[y1 * img.w * 4 ..][0 .. img.w * 4];
        for (out) |*o| {
            const u = std.math.clamp(u_raw, 0.0, 1.0);
            u_raw += u_step;
            const fx = std.math.clamp(u * wf - 0.5, 0.0, max_xi);
            const xi0: usize = @intFromFloat(@floor(fx));
            const xi1 = @min(xi0 + 1, img.w - 1);
            const tx: f32 = @floatCast(fx - @floor(fx));
            const omx = 1.0 - tx;
            const p00: V = @floatFromInt(@as(@Vector(4, u8), row0[xi0 * 4 ..][0..4].*));
            const p10: V = @floatFromInt(@as(@Vector(4, u8), row0[xi1 * 4 ..][0..4].*));
            const p01: V = @floatFromInt(@as(@Vector(4, u8), row1[xi0 * 4 ..][0..4].*));
            const p11: V = @floatFromInt(@as(@Vector(4, u8), row1[xi1 * 4 ..][0..4].*));
            const top = p00 * @as(V, @splat(omx)) + p10 * @as(V, @splat(tx));
            const bot = p01 * @as(V, @splat(omx)) + p11 * @as(V, @splat(tx));
            const p = (top * @as(V, @splat(omy)) + bot * @as(V, @splat(ty))) * inv255;
            if (s.stencil) |col| {
                o.* = .{ col[0], col[1], col[2], p[3] };
            } else if (p[3] > 0) {
                if (p[3] >= 1.0) {
                    o.* = .{ p[0], p[1], p[2], 1.0 };
                } else {
                    const k = 1.0 / p[3];
                    o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
                }
            } else o.* = .{ 0, 0, 0, 0 };
        }
    }

    /// Aplica la máscara alpha `a` (eje alineado, sin giro) multiplicando `out[i][3]` in-place.
    fn applyAlphaRowAxis(s: *const ImgShader, a: *const Reduced, py: f64, x0: i32, out: [][4]f32) void {
        const wf, const hf = a.size();
        if (s.alpha_area) |b| {
            const v_norm = 1.0 - (s.inv.d * py + s.inv.f);
            const ys = boxSpan(v_norm * hf, b[1], hf);
            const y0: usize = @intFromFloat(@min(ys[0], @ceil(hf) - 1.0));
            const y1: usize = @min(a.h, @as(usize, @intFromFloat(@ceil(ys[1]))));
            if (y1 - y0 <= 10) {
                var rows: [10][]const u8 = undefined;
                var wts: [10]f32 = undefined;
                var n: usize = 0;
                const inv_yh: f64 = 1.0 / ((ys[1] - ys[0]) * 255.0);
                var y = y0;
                while (y < y1) : (y += 1) {
                    const fy: f64 = @floatFromInt(y);
                    rows[n] = a.px[y * a.w * 4 ..][0 .. a.w * 4];
                    wts[n] = @floatCast((@min(ys[1], fy + 1.0) - @max(ys[0], fy)) * inv_yh);
                    n += 1;
                }
                const max_x_idx = @ceil(wf) - 1.0;
                const u_step = s.inv.a * wf;
                var uc = (s.inv.a * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.e) * wf;
                for (out) |*o| {
                    const xs = boxSpan(uc, b[0], wf);
                    uc += u_step;
                    const xi0: usize = @intFromFloat(@min(xs[0], max_x_idx));
                    const xi1: usize = @min(a.w, @as(usize, @intFromFloat(@ceil(xs[1]))));
                    var sum: f32 = 0;
                    for (xi0..xi1) |x| {
                        var wx: f32 = 1.0;
                        if (x == xi0 or x + 1 == xi1) {
                            const fx: f64 = @floatFromInt(x);
                            wx = @floatCast(@min(xs[1], fx + 1.0) - @max(xs[0], fx));
                        }
                        var col_a: f32 = 0;
                        for (rows[0..n], wts[0..n]) |r, wy| col_a += @as(f32, @floatFromInt(r[x * 4 + 3])) * wy;
                        sum += col_a * wx;
                    }
                    const m: f32 = @min(sum * @as(f32, @floatCast(1.0 / (xs[1] - xs[0]))), 1.0);
                    applyAlphaMatte(o, m, s.matte);
                }
                return;
            }
            const u_step = s.inv.a;
            var u_raw = s.inv.a * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.e;
            for (out) |*o| {
                const m = boxColor(a, u_raw, v_norm, b)[3];
                u_raw += u_step;
                applyAlphaMatte(o, m, s.matte);
            }
            return;
        }
        // Bilineal de 1 canal (alfa) con y fija en toda la fila
        const v = std.math.clamp(1.0 - (s.inv.d * py + s.inv.f), 0.0, 1.0);
        const fy = std.math.clamp(v * hf - 0.5, 0.0, @ceil(hf) - 1.0);
        const y0: usize = @intFromFloat(@floor(fy));
        const y1 = @min(y0 + 1, a.h - 1);
        const ty: f32 = @floatCast(fy - @floor(fy));
        const omy = 1.0 - ty;
        const row0 = a.px[y0 * a.w * 4 ..][0 .. a.w * 4];
        const row1 = a.px[y1 * a.w * 4 ..][0 .. a.w * 4];
        const inv255: f32 = 1.0 / 255.0;
        const max_xi = @ceil(wf) - 1.0;
        const u_step = s.inv.a;
        var u_raw = s.inv.a * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.e;
        for (out) |*o| {
            const u = std.math.clamp(u_raw, 0.0, 1.0);
            u_raw += u_step;
            const fx = std.math.clamp(u * wf - 0.5, 0.0, max_xi);
            const xi0: usize = @intFromFloat(@floor(fx));
            const xi1 = @min(xi0 + 1, a.w - 1);
            const tx: f32 = @floatCast(fx - @floor(fx));
            const omx = 1.0 - tx;
            const a00: f32 = @floatFromInt(row0[xi0 * 4 + 3]);
            const a10: f32 = @floatFromInt(row0[xi1 * 4 + 3]);
            const a01: f32 = @floatFromInt(row1[xi0 * 4 + 3]);
            const a11: f32 = @floatFromInt(row1[xi1 * 4 + 3]);
            const m = ((a00 * omx + a10 * tx) * omy + (a01 * omx + a11 * tx) * ty) * inv255;
            applyAlphaMatte(o, m, s.matte);
        }
    }

    /// Fila rápida para rotación ortogonal 90°/270° (`inv.a == 0 and inv.d == 0`, sin `area`):
    /// `u` es constante en toda la fila y `v` avanza linealmente.
    fn sampleRowRot90(s: *const ImgShader, py: f64, x0: i32, out: [][4]f32) void {
        const V = @Vector(4, f32);
        const img = s.img;
        const wf, const hf = img.size();
        const u = std.math.clamp(s.inv.c * py + s.inv.e, 0.0, 1.0);
        const v_step = -s.inv.b;
        var v_raw = 1.0 - (s.inv.b * (@as(f64, @floatFromInt(x0)) + 0.5) + s.inv.f);
        const inv255: V = @splat(1.0 / 255.0);
        const max_yi = @ceil(hf) - 1.0;
        const stride = img.w * 4;
        if (!s.smooth) {
            const xi: usize = @min(img.w - 1, @as(usize, @intFromFloat(std.math.clamp(@floor(u * wf), 0.0, @ceil(wf) - 1.0))));
            for (out) |*o| {
                const v = std.math.clamp(v_raw, 0.0, 1.0);
                v_raw += v_step;
                const yi: usize = @min(img.h - 1, @as(usize, @intFromFloat(std.math.clamp(@floor(v * hf), 0.0, max_yi))));
                const p = @as(V, @floatFromInt(@as(@Vector(4, u8), img.px[yi * stride + xi * 4 ..][0..4].*))) * inv255;
                if (s.stencil) |col| {
                    o.* = .{ col[0], col[1], col[2], p[3] };
                } else if (p[3] > 0) {
                    if (p[3] >= 1.0) {
                        o.* = .{ p[0], p[1], p[2], 1.0 };
                    } else {
                        const k = 1.0 / p[3];
                        o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
                    }
                } else o.* = .{ 0, 0, 0, 0 };
            }
            return;
        }
        const fx = std.math.clamp(u * wf - 0.5, 0.0, @ceil(wf) - 1.0);
        const xi0: usize = @intFromFloat(@floor(fx));
        const xi1 = @min(xi0 + 1, img.w - 1);
        const tx: f32 = @floatCast(fx - @floor(fx));
        const omx = 1.0 - tx;
        const v_omx: V = @splat(omx);
        const v_tx: V = @splat(tx);
        for (out) |*o| {
            const v = std.math.clamp(v_raw, 0.0, 1.0);
            v_raw += v_step;
            const fy = std.math.clamp(v * hf - 0.5, 0.0, max_yi);
            const yi0: usize = @intFromFloat(@floor(fy));
            const yi1 = @min(yi0 + 1, img.h - 1);
            const ty: f32 = @floatCast(fy - @floor(fy));
            const omy = 1.0 - ty;
            const r0 = yi0 * stride;
            const r1 = yi1 * stride;
            const p00: V = @floatFromInt(@as(@Vector(4, u8), img.px[r0 + xi0 * 4 ..][0..4].*));
            const p10: V = @floatFromInt(@as(@Vector(4, u8), img.px[r0 + xi1 * 4 ..][0..4].*));
            const p01: V = @floatFromInt(@as(@Vector(4, u8), img.px[r1 + xi0 * 4 ..][0..4].*));
            const p11: V = @floatFromInt(@as(@Vector(4, u8), img.px[r1 + xi1 * 4 ..][0..4].*));
            const top = p00 * v_omx + p10 * v_tx;
            const bot = p01 * v_omx + p11 * v_tx;
            const p = (top * @as(V, @splat(omy)) + bot * @as(V, @splat(ty))) * inv255;
            if (s.stencil) |col| {
                o.* = .{ col[0], col[1], col[2], p[3] };
            } else if (p[3] > 0) {
                if (p[3] >= 1.0) {
                    o.* = .{ p[0], p[1], p[2], 1.0 };
                } else {
                    const k = 1.0 / p[3];
                    o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
                }
            } else o.* = .{ 0, 0, 0, 0 };
        }
    }

    fn rowThunk(ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void {
        const s: *const ImgShader = @ptrCast(@alignCast(ctx));
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        if (s.inv.b == 0 and s.inv.c == 0) {
            if (s.area) |b| {
                if (s.stencil != null and s.alpha == null and @max(b[0], b[1]) <= 8.5 and @min(b[0], b[1]) >= 1) return s.areaRow(b, py, x0, out);
                if (s.stencil == null and b[1] <= 8.5) {
                    s.areaRowColor(b, py, x0, out);
                    if (s.alpha) |a| s.applyAlphaRowAxis(a, py, x0, out);
                    return;
                }
            } else {
                s.sampleRowFast(py, x0, out);
                if (s.alpha) |a| s.applyAlphaRowAxis(a, py, x0, out);
                return;
            }
        } else if (s.alpha == null and s.area == null and s.inv.a == 0 and s.inv.d == 0) {
            return s.sampleRowRot90(py, x0, out);
        }
        for (out, 0..) |*o, i| {
            const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const uv = s.inv.apply(px, py);
            const u = std.math.clamp(uv[0], 0, 1);
            const v = std.math.clamp(1 - uv[1], 0, 1);
            const p = if (s.area) |b| boxColor(s.img, uv[0], 1 - uv[1], b) else sampleImg(s.img, u, v, s.smooth);
            if (s.stencil) |col| {
                o.* = .{ col[0], col[1], col[2], p[3] };
            } else if (p[3] > 0) {
                const k = 1 / p[3];
                o.* = .{ p[0] * k, p[1] * k, p[2] * k, p[3] };
            } else o.* = .{ 0, 0, 0, 0 };
            if (s.alpha) |a| {
                const m = if (s.alpha_area) |b| boxColor(a, uv[0], 1 - uv[1], b)[3] else sampleImg(a, u, v, true)[3];
                applyAlphaMatte(o, m, s.matte);
            }
        }
    }
};

test "ImgShader: la fila sin giro, igual que píxel a píxel" {
    var px: [7 * 5 * 4]u8 = undefined;
    for (&px, 0..) |*v, i| v.* = @truncate(i / 4 * 97);
    const img = Reduced{ .w = 7, .h = 5, .px = &px };
    const s = ImgShader{ .img = &img, .alpha = null, .inv = .{ .a = 0.21, .b = 0, .c = 0, .d = -0.3, .e = -0.05, .f = 1.1 }, .smooth = false, .area = .{ 0.21 * 7, 0.3 * 5 }, .stencil = .{ 1, 0, 0 } };
    var out: [6][4]f32 = undefined;
    for (0..4) |y| {
        s.shader().row(@intCast(y), 0, &out);
        for (out, 0..) |o, x| {
            const uv = s.inv.apply(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5);
            const want = boxAlpha(&img, std.math.clamp(uv[0], 0, 1), std.math.clamp(1 - uv[1], 0, 1), s.area.?);
            try std.testing.expectApproxEqAbs(want, o[3], 1e-4);
        }
    }
}

/// Opacidad media (0..1) de la caja de box[0]×box[1] píxeles centrada en (u, v), recortada a la
/// imagen; las cajas miden de 1 a 4 píxeles.
fn boxAlpha(img: *const Reduced, u: f64, v: f64, box: [2]f64) f32 {
    const wf: f64 = @floatFromInt(img.w);
    const hf: f64 = @floatFromInt(img.h);
    const x0 = std.math.clamp(u * wf - box[0] / 2, 0, wf);
    const x1 = std.math.clamp(u * wf + box[0] / 2, 0, wf);
    const y0 = std.math.clamp(v * hf - box[1] / 2, 0, hf);
    const y1 = std.math.clamp(v * hf + box[1] / 2, 0, hf);
    var sum: f64 = 0;
    var y: usize = @intFromFloat(@floor(y0));
    while (y < img.h and @as(f64, @floatFromInt(y)) < y1) : (y += 1) {
        const fy: f64 = @floatFromInt(y);
        const wy = @min(y1, fy + 1) - @max(y0, fy);
        var row: f64 = 0;
        var x: usize = @intFromFloat(@floor(x0));
        while (x < img.w and @as(f64, @floatFromInt(x)) < x1) : (x += 1) {
            const fx: f64 = @floatFromInt(x);
            row += (@min(x1, fx + 1) - @max(x0, fx)) * @as(f64, @floatFromInt(img.px[(y * img.w + x) * 4 + 3]));
        }
        sum += row * wy;
    }
    const a = (x1 - x0) * (y1 - y0);
    return if (a > 0) @floatCast(std.math.clamp(sum / (a * 255), 0, 1)) else 0;
}

test "boxAlpha: media exacta de la caja" {
    var px = [_]u8{0} ** 16;
    px[3] = 255; // solo el píxel de arriba a la izquierda, de 2×2
    const img = Reduced{ .w = 2, .h = 2, .px = &px };
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), boxAlpha(&img, 0.5, 0.5, .{ 2, 2 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), boxAlpha(&img, 0.25, 0.25, .{ 1, 1 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), boxAlpha(&img, 1, 1, .{ 1.5, 1.5 }), 1e-6);
}

/// Tramo [c - l/2, c + l/2) de una fila de n píxeles, recortado a ella; si cae fuera, el del borde.
inline fn boxSpan(c: f64, l: f64, n: f64) [2]f64 {
    const a = std.math.clamp(c - l / 2, 0, n);
    const b = std.math.clamp(c + l / 2, 0, n);
    if (b - a > 1e-9) return .{ a, b };
    const q = std.math.clamp(@floor(c), 0, @ceil(n) - 1);
    return .{ q, q + 1 };
}

/// Media (premultiplicada, 0..1) de la caja de box[0]×box[1] píxeles centrada en (u, v), que pueden
/// quedar fuera: cuenta la parte que cae en la imagen, cada píxel según lo que entra de él.
fn boxColor(img: *const Reduced, u: f64, v: f64, box: [2]f64) [4]f32 {
    const V = @Vector(4, f32);
    const wf, const hf = img.size();
    const xs = boxSpan(u * wf, box[0], wf);
    const ys = boxSpan(v * hf, box[1], hf);
    const x0: usize = @intFromFloat(@min(xs[0], @ceil(wf) - 1));
    const x1: usize = @min(img.w, @as(usize, @intFromFloat(@ceil(xs[1]))));
    var y: usize = @intFromFloat(@min(ys[0], @ceil(hf) - 1));
    const y1: usize = @min(img.h, @as(usize, @intFromFloat(@ceil(ys[1]))));
    var sum: V = @splat(0);
    while (y < y1) : (y += 1) {
        const fy: f64 = @floatFromInt(y);
        const wy: f32 = @floatCast(@min(ys[1], fy + 1) - @max(ys[0], fy));
        const row = img.px[(y * img.w + x0) * 4 ..][0 .. (x1 - x0) * 4];
        var line: V = @splat(0);
        for (0..x1 - x0) |i| {
            var wx: f32 = 1;
            if (i == 0 or i + 1 == x1 - x0) {
                const fx: f64 = @floatFromInt(x0 + i);
                wx = @floatCast(@min(xs[1], fx + 1) - @max(xs[0], fx));
            }
            line += @as(V, @floatFromInt(@as(@Vector(4, u8), row[i * 4 ..][0..4].*))) * @as(V, @splat(wx));
        }
        sum += line * @as(V, @splat(wy));
    }
    const a: f32 = @floatCast((xs[1] - xs[0]) * (ys[1] - ys[0]) * 255);
    return @min(sum / @as(V, @splat(a)), @as(V, @splat(1)));
}

test "boxColor: media exacta, también con la caja a medias fuera" {
    // 4x1: negro, blanco, blanco, rojo
    var px = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 255 };
    const img = Reduced{ .w = 4, .h = 1, .px = &px };
    const eq = std.testing.expectApproxEqAbs;
    // de 0,5 a 3,5: medio negro, dos blancos, medio rojo
    const m = boxColor(&img, 0.5, 0.5, .{ 3, 1 });
    try eq(@as(f32, 2.5 / 3.0), m[0], 1e-6);
    try eq(@as(f32, 2.0 / 3.0), m[1], 1e-6);
    try eq(@as(f32, 1), m[3], 1e-6);
    // centrada en el borde izquierdo: solo la mitad de dentro
    const e = boxColor(&img, 0, 0, .{ 3, 1 });
    try eq(@as(f32, 0.5 / 1.5), e[0], 1e-6);
    // reducida de a dos, de 7 píxeles: la última caja vale media
    var half = img;
    half.fw = 3.5;
    try eq(@as(f32, 2.5 / 3.5), boxColor(&half, 0.5, 0.5, .{ 3.5, 1 })[0], 1e-6);
    // fuera del todo: el píxel del borde
    try eq(@as(f32, 1), boxColor(&img, 1.9, 3, .{ 1.5, 1.5 })[0], 1e-6);
    try eq(@as(f32, 0), boxColor(&img, 1.9, 3, .{ 1.5, 1.5 })[1], 1e-6);
}

/// Muestra (premultiplicada, 0..1) en coordenadas normalizadas (u, v) con v = 0 arriba.
fn sampleImg(img: *const Reduced, u: f64, v: f64, smooth: bool) [4]f32 {
    const wf, const hf = img.size();
    if (!smooth) {
        const x: usize = @intFromFloat(@min(@ceil(wf) - 1, @floor(u * wf)));
        const y: usize = @intFromFloat(@min(@ceil(hf) - 1, @floor(v * hf)));
        const p = img.px[(y * img.w + x) * 4 ..][0..4];
        return .{ @as(f32, @floatFromInt(p[0])) / 255, @as(f32, @floatFromInt(p[1])) / 255, @as(f32, @floatFromInt(p[2])) / 255, @as(f32, @floatFromInt(p[3])) / 255 };
    }
    const fx = std.math.clamp(u * wf - 0.5, 0, @ceil(wf) - 1);
    const fy = std.math.clamp(v * hf - 0.5, 0, @ceil(hf) - 1);
    const x0: usize = @intFromFloat(@floor(fx));
    const y0: usize = @intFromFloat(@floor(fy));
    const x1 = @min(x0 + 1, img.w - 1);
    const y1 = @min(y0 + 1, img.h - 1);
    const tx: f32 = @floatCast(fx - @floor(fx));
    const ty: f32 = @floatCast(fy - @floor(fy));
    var acc = [4]f32{ 0, 0, 0, 0 };
    const idx = [4]usize{ y0 * img.w + x0, y0 * img.w + x1, y1 * img.w + x0, y1 * img.w + x1 };
    const wts = [4]f32{ (1 - tx) * (1 - ty), tx * (1 - ty), (1 - tx) * ty, tx * ty };
    for (idx, wts) |ii, wt| {
        const p = img.px[ii * 4 ..][0..4];
        inline for (0..4) |k| acc[k] += @as(f32, @floatFromInt(p[k])) * wt;
    }
    return .{ acc[0] / 255, acc[1] / 255, acc[2] / 255, acc[3] / 255 };
}
