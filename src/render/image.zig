//! Imágenes: decodificación (en streaming para Flate), reducción por cajas al tamaño que ocupan
//! en el dispositivo, máscaras (stencil, /Mask, /SMask, color-key) y dibujo con muestreo
//! bilineal.
const std = @import("std");
const syn = @import("../syntax.zig");
const inflate = @import("../inflate.zig");
const parallel = @import("../parallel.zig");
const pinflate = @import("../pinflate.zig");
const platform = @import("../platform.zig");
const heap = @import("../heap.zig");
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
    /// Opcional: RGB16 (0..65535, opaco) de cajas reducidas por `decodeReducedParallel`, para evitar
    /// doble redondeo a 8 bits al promediar cajas en `coverBox`/`areaRowColor`.
    rgb16: ?[]u16 = null,
    /// los píxeles son de la caché del renderizador (Cache)
    shared: bool = false,
    /// cierto si todos los píxeles tienen alfa 255 (sin máscara, color-key ni flujo truncado)
    opaque_all: bool = false,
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
        if (r.rgb16) |p16| gpa.free(p16);
    }
};

/// Imágenes ya reducidas, reutilizadas entre páginas y repeticiones dentro de la misma página.
pub const Cache = struct {
    /// `cs`: el de los recursos al que se refiere la imagen por su nombre (csKey); 0 si va en ella
    const Key = struct { num: u32, kind: Kind, cs: usize, fx: usize, fy: usize, dhash: u64 };
    const Entry = struct { img: Reduced, w: usize, h: usize, last_used: u64, pins: u32 = 0 };
    /// píxeles a partir de los que se guardan, y memoria/entradas como mucho
    pub const MIN_PX: usize = 1024;
    pub const MAX_BYTES: usize = 64 << 20;
    pub const MAX_ENTRIES: usize = 4096;
    const ENTRY_OVERHEAD: usize = 128;

    const Jbig2Glob = struct { num: u32 = 0, data: []u8 = &.{}, last_used: u64 = 0 };

    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    bytes: usize = 0,
    clock: u64 = 0,
    jbig2_globs: [8]Jbig2Glob = [_]Jbig2Glob{.{}} ** 8,
    /// XObjects de 1 bit ya dibujados con `tryBlit1BitAxisDirect`: si se repiten, pasan por
    /// `cachedReduced` para evitar re-decodificar CCITT/JBIG2/Flate en bucle (sin evasión por ring buffer).
    seen_1bit: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn entryBytes(img: *const Reduced) usize {
        const extra = if (img.rgb16) |p16| p16.len *| @sizeOf(u16) else 0;
        return img.px.len +| extra +| ENTRY_OVERHEAD;
    }

    fn freeEntry(gpa: Allocator, img: *const Reduced) void {
        gpa.free(img.px);
        if (img.rgb16) |p16| gpa.free(p16);
    }

    fn markOrSeen1Bit(k: *Cache, gpa: Allocator, num: u32) bool {
        if (num == 0) return false;
        if (k.seen_1bit.contains(num)) return true;
        if (k.seen_1bit.count() >= MAX_ENTRIES) return true;
        k.seen_1bit.put(gpa, num, {}) catch return true;
        return false;
    }

    pub fn clear(k: *Cache, gpa: Allocator) void {
        var it = k.map.valueIterator();
        while (it.next()) |e| freeEntry(gpa, &e.img);
        k.map.clearRetainingCapacity();
        for (&k.jbig2_globs) |*g| {
            if (g.data.len > 0) gpa.free(g.data);
            g.* = .{};
        }
        k.seen_1bit.clearRetainingCapacity();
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
        k.seen_1bit.deinit(gpa);
    }

    /// Desaloja las entradas menos usadas recientemente hasta hacer sitio para `need` bytes,
    /// sin tocar entradas fijadas (`pins > 0`) ni la que coincida con `pin`.
    fn evictFor(k: *Cache, gpa: Allocator, need: usize, pin: ?[*]const u8) bool {
        const need_tot = need +| ENTRY_OVERHEAD;
        if (need_tot > MAX_BYTES) return false;
        while (k.bytes + need_tot > MAX_BYTES or k.map.count() >= MAX_ENTRIES) {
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
                k.bytes -|= entryBytes(&rem.value.img);
                freeEntry(gpa, &rem.value.img);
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
    const rd = doc.resolve(c.res.get("ColorSpace") orelse return 0).getDict() orelse return 0;
    const n: []const u8 = if (d.get("ColorSpace")) |co| blk: {
        const ro = doc.resolve(co);
        if (ro.getName()) |nm| break :blk nm;
        if (ro.getArray()) |arr| {
            if (arr.len == 1) {
                if (doc.resolve(arr[0]).getName()) |nm| break :blk nm;
            }
        }
        return 0;
    } else "DeviceGray";
    const key_name: []const u8 = if (std.mem.eql(u8, n, "DeviceGray"))
        "DefaultGray"
    else if (std.mem.eql(u8, n, "DeviceRGB"))
        "DefaultRGB"
    else if (std.mem.eql(u8, n, "DeviceCMYK"))
        "DefaultCMYK"
    else
        n;
    const v = rd.get(key_name) orelse return 0;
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
    const img_need = img.px.len +| (if (img.rgb16) |p16| p16.len *| @sizeOf(u16) else 0);
    if (k.evictFor(gpa, img_need, pin)) {
        k.clock += 1;
        img.shared = true;
        img.cache_key = key;
        k.map.put(gpa, key, .{ .img = img, .w = info.w, .h = info.h, .last_used = k.clock, .pins = 1 }) catch {
            img.shared = false;
            img.cache_key = null;
            return img;
        };
        k.bytes +|= Cache.entryBytes(&img);
    }
    return img;
}

/// Lee (w, h, nc) de la cabecera SOF de un JPEG sin decodificarlo (para acotar prefetchPage).
fn peekJpegDim(raw: []const u8) ?[3]usize {
    if (raw.len < 4 or raw[0] != 0xFF or raw[1] != 0xD8) return null;
    var p: usize = 2;
    while (p + 4 <= raw.len) {
        while (p < raw.len and raw[p] != 0xFF) : (p += 1) {}
        while (p < raw.len and raw[p] == 0xFF) : (p += 1) {}
        if (p >= raw.len) break;
        const m = raw[p];
        p += 1;
        if (m == 0xD9 or m == 0xDA) break;
        if (m == 0x01 or (m >= 0xD0 and m <= 0xD7)) continue;
        if (p + 2 > raw.len) break;
        const len: usize = (@as(usize, raw[p]) << 8) | raw[p + 1];
        if (len < 2 or p + len > raw.len) break;
        if ((m >= 0xC0 and m <= 0xC3) or (m >= 0xC5 and m <= 0xC7) or (m >= 0xC9 and m <= 0xCB) or (m >= 0xCD and m <= 0xCF)) {
            if (len < 8) return null;
            const h: usize = (@as(usize, raw[p + 3]) << 8) | raw[p + 4];
            const w: usize = (@as(usize, raw[p + 5]) << 8) | raw[p + 6];
            const nc: usize = raw[p + 7];
            if (w == 0 or h == 0 or nc == 0) return null;
            return .{ w, h, nc };
        }
        p += len;
    }
    return null;
}

/// Lee (w, h, nc) del marcador SIZ de un codestream J2K/JP2 (para acotar prefetchPage).
fn peekJpxDim(raw: []const u8) ?[3]usize {
    const lim = @min(raw.len, @as(usize, 65536));
    var p: usize = 0;
    while (p + 42 <= lim) : (p += 1) {
        if (raw[p] == 0xFF and raw[p + 1] == 0x4F and raw[p + 2] == 0xFF and raw[p + 3] == 0x51) {
            const xsiz: usize = std.mem.readInt(u32, raw[p + 8 ..][0..4], .big);
            const ysiz: usize = std.mem.readInt(u32, raw[p + 12 ..][0..4], .big);
            const xosiz: usize = std.mem.readInt(u32, raw[p + 16 ..][0..4], .big);
            const yosiz: usize = std.mem.readInt(u32, raw[p + 20 ..][0..4], .big);
            const nc: usize = std.mem.readInt(u16, raw[p + 40 ..][0..2], .big);
            if (xsiz <= xosiz or ysiz <= yosiz or nc == 0) return null;
            return .{ xsiz - xosiz, ysiz - yosiz, nc };
        }
    }
    return null;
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

/// Predecodifica en paralelo varias imágenes independientes de una página (y sus `/SMask`) antes
/// de ejecutar su contenido. Toda la resolución de objetos del PDF sucede en el hilo principal;
/// Cuenta imágenes XObject alcanzables en `res` sin descomprimir ningún formulario ni patrón;
/// se detiene en cuanto alcanza `cap` o agota `budget` entradas visitadas.
fn countReachableImages(doc: *@import("../doc.zig").Doc, res: Dict, depth: u32, cap: usize, budget: *usize) usize {
    if (depth > 2 or cap == 0 or budget.* == 0) return 0;
    var count: usize = 0;
    if (doc.getDictKey(res, "XObject").getDict()) |xo| {
        for (xo.entries) |e| {
            if (budget.* == 0) return count;
            budget.* -= 1;
            const so = doc.resolve(e.val);
            if (so != .stream) continue;
            const st = so.stream;
            const sub_nm = doc.getDictKey(st.dict, "Subtype").getName() orelse continue;
            if (std.mem.eql(u8, sub_nm, "Image")) {
                count += 1;
                if (count >= cap) return count;
            } else if (std.mem.eql(u8, sub_nm, "Form") and depth < 2 and st.raw.len < (256 << 10)) {
                if (st.dict.get("Resources")) |ro| {
                    if (doc.resolve(ro).getDict()) |fres| {
                        count += countReachableImages(doc, fres, depth + 1, cap - count, budget);
                        if (count >= cap) return count;
                    }
                }
            }
        }
    }
    if (depth < 2) {
        if (doc.getDictKey(res, "Pattern").getDict()) |pats| {
            for (pats.entries) |e| {
                if (budget.* == 0) return count;
                budget.* -= 1;
                const po = doc.resolve(e.val);
                if (po != .stream) continue;
                const pst = po.stream;
                if (doc.getInt(pst.dict, "PatternType", 0) != 1 or pst.raw.len >= (256 << 10)) continue;
                if (pst.dict.get("Resources")) |ro| {
                    if (doc.resolve(ro).getDict()) |pres| {
                        count += countReachableImages(doc, pres, depth + 1, cap - count, budget);
                        if (count >= cap) return count;
                    }
                }
            }
        }
    }
    return count;
}

/// los hilos de trabajo solo decodifican flujos puros con tope estricto de memoria (16 MiB).
pub fn prefetchPage(r: *interp.Renderer, res: Dict, base_ctm: Matrix, page_box: IRect, data: []const u8) void {
    prefetchRun(r, res, base_ctm, page_box, data, null);
}

/// Variante que consume los trozos de tokens ya producidos por `runParallelLex`, evitando
/// re-escanear byte a byte flujos grandes antes de ejecutarlos.
pub fn prefetchFromTokens(r: *interp.Renderer, res: Dict, base_ctm: Matrix, page_box: IRect, data: []const u8, chunks: []const []const interp.Tok) void {
    prefetchRun(r, res, base_ctm, page_box, data, chunks);
}

fn prefetchRun(r: *interp.Renderer, res: Dict, base_ctm: Matrix, page_box: IRect, data: []const u8, tok_chunks: ?[]const []const interp.Tok) void {
    const t_pf = interp.tnow();
    defer interp.profAdd(13, interp.tnow() - t_pf);
    const doc = r.doc;
    if (doc.crypt != null or parallel.threadCount() < 2 or data.len == 0 or data.len > (4 << 20)) return;
    if (page_box.isEmpty()) return;
    if (doc.getDictKey(res, "XObject").getDict() == null and doc.getDictKey(res, "Pattern").getDict() == null) return;
    if (doc.getDictKey(res, "ColorSpace").getDict()) |rcs| {
        if (rcs.get("DefaultGray") != null or rcs.get("DefaultRGB") != null or rcs.get("DefaultCMYK") != null) return;
    }
    var img_budget: usize = 256;
    if (countReachableImages(doc, res, 0, 2, &img_budget) < 2) return;
    const gpa = r.gpa;

    const FilterKind = enum { none, flate, dct, flate_dct, jpx };
    const Job = struct {
        key: Cache.Key,
        raw: []const u8,
        filter: FilterKind,
        pred: i64 = 1,
        pcolors: usize = 1,
        pbpc: usize = 8,
        info: Info,
        has_pdf_cs: bool = false,
        fx: usize,
        fy: usize,
        reduce: u8,
        dct_ct: ?i32 = null,
        is_cmyk_big: bool = false,
        work_bytes: usize = 0,
        out: ?Reduced = null,
        out_w: usize = 0,
        out_h: usize = 0,
    };

    const Collect = struct {
        r: *interp.Renderer,
        page_box: IRect,
        jobs: std.ArrayList(Job) = .empty,
        seen: std.AutoHashMapUnmanaged(Cache.Key, void) = .empty,
        budget: usize = 64 << 20,
        forms_scanned: usize = 0,
        need_cmyk: bool = false,

        fn csSafe(cs: *const CS) bool {
            return switch (cs.*) {
                .gray, .calgray, .rgb, .cmyk, .calrgb, .lab => true,
                .indexed => |ix| csSafe(ix.base),
                .sep => |sp| sp.n == 1 and csSafe(sp.alt),
                else => false,
            };
        }

        fn csUsesCmyk(cs: *const CS) bool {
            return switch (cs.*) {
                .cmyk => true,
                .indexed => |ix| csUsesCmyk(ix.base),
                .sep => |sp| csUsesCmyk(sp.alt),
                else => false,
            };
        }

        fn csKeyRes(doc_: *@import("../doc.zig").Doc, res_: Dict, d: Dict) usize {
            const n = doc_.resolve(d.get("ColorSpace") orelse return 0).getName() orelse return 0;
            const rd = doc_.resolve(res_.get("ColorSpace") orelse return 0).getDict() orelse return 0;
            const v = rd.get(n) orelse return 0;
            return if (v == .ref) v.ref.num else @intFromPtr(rd.entries.ptr);
        }

        fn readInfoRes(r_: *interp.Renderer, res_: Dict, d: Dict, kind: Kind) ?Info {
            const doc_ = r_.doc;
            const w = doc_.getInt(d, "Width", 0);
            const h = doc_.getInt(d, "Height", 0);
            if (w <= 0 or h <= 0 or w > 1 << 24 or h > 1 << 24) return null;
            var info = Info{ .w = @intCast(w), .h = @intCast(h), .bpc = 8, .nc = 1, .cs = null, .decode = undefined, .kind = kind };
            if (kind == .stencil) {
                info.bpc = 1;
                info.decode[0] = 0;
                info.decode[1] = 1;
                if (doc_.getDictKey(d, "Decode").getArray()) |a| {
                    if (a.len >= 2) {
                        info.decode[0] = doc_.resolve(a[0]).asNum() orelse 0;
                        info.decode[1] = doc_.resolve(a[1]).asNum() orelse 1;
                    }
                }
                if (!(doc_.getDictKey(d, "ImageMask").getBool() orelse false)) {
                    info.bpc = @intCast(std.math.clamp(doc_.getInt(d, "BitsPerComponent", 1), 1, 16));
                }
                return info;
            }
            info.bpc = @intCast(std.math.clamp(doc_.getInt(d, "BitsPerComponent", 8), 1, 16));
            if (kind == .alpha) {
                info.cs = &color.gray_cs;
            } else {
                const cso = d.get("ColorSpace") orelse Obj{ .name = "DeviceGray" };
                const res_cs = if (res_.get("ColorSpace")) |o| doc_.resolve(o).getDict() else null;
                info.cs = r_.loadColorSpace(cso, res_cs);
            }
            info.nc = info.cs.?.ncomps();
            if (info.nc == 0) return null;
            info.cs.?.defaultDecode(info.bpc, &info.decode);
            if (doc_.getDictKey(d, "Decode").getArray()) |a| {
                if (a.len >= 2 * info.nc) {
                    for (0..2 * info.nc) |i| info.decode[i] = doc_.resolve(a[i]).asNum() orelse info.decode[i];
                }
            }
            if (kind == .color and doc_.getDictKey(d, "SMask") != .stream) {
                if (doc_.getDictKey(d, "Mask").getArray()) |a| {
                    if (a.len >= 2 * info.nc) {
                        var k: [2 * color.MAX_COMPS]i64 = .{0} ** (2 * color.MAX_COMPS);
                        for (0..2 * info.nc) |i| k[i] = doc_.resolve(a[i]).asInt() orelse 0;
                        info.key = k;
                    }
                }
            }
            return info;
        }

        fn queueOne(col: *@This(), res_: Dict, s: *const Stream, kind: Kind, lx: f64, ly: f64) void {
            if (col.jobs.items.len >= 128 or col.budget < 4096) return;
            if (s.ref.num == 0 or s.raw.len == 0 or s.raw.len >= (4 << 20)) return;
            const d = s.dict;
            const info = readInfoRes(col.r, res_, d, kind) orelse return;
            if (info.w > 65536 or info.w *| info.h < Cache.MIN_PX or info.w *| info.h > 16_000_000) return;
            const row_bytes = (info.w *| info.nc *| info.bpc +| 7) / 8;
            if (row_bytes == 0 or row_bytes > (2 << 20)) return;
            if (info.cs) |cs| {
                if (!csSafe(cs)) return;
                if (csUsesCmyk(cs)) col.need_cmyk = true;
            }
            const f = factors(info.w, info.h, lx, ly);
            const cr = codecReduce(info.w, info.h, lx, ly);
            const key = Cache.Key{
                .num = s.ref.num,
                .kind = info.kind,
                .cs = csKeyRes(col.r.doc, res_, d),
                .fx = f[0],
                .fy = f[1],
                .dhash = decodeHash(&info) ^ (@as(u64, cr) *% 0x9e3779b97f4a7c15),
            };
            if (col.r.img_cache.map.contains(key) or col.seen.contains(key)) return;
            const est_w = (info.w + f[0] - 1) / f[0];
            const est_h = (info.h + f[1] - 1) / f[1];
            const est_bytes = est_w *| est_h *| 4;
            const is_cmyk_big = info.cs != null and info.cs.?.* == .cmyk and est_bytes > (2 << 20);
            if (est_bytes == 0 or est_bytes > (26 << 20)) return;
            const doc_ = col.r.doc;
            const fo = doc_.resolve(d.get("Filter") orelse .null);
            var fk: FilterKind = .none;
            var parms: ?Dict = null;
            var dct_ct: ?i32 = null;
            if (fo == .null) {
                fk = .none;
            } else if (fo.getName()) |nm| {
                if (std.mem.eql(u8, nm, "FlateDecode") or std.mem.eql(u8, nm, "Fl")) {
                    fk = .flate;
                    parms = doc_.resolve(d.get("DecodeParms") orelse .null).getDict();
                } else if (std.mem.eql(u8, nm, "DCTDecode") or std.mem.eql(u8, nm, "DCT")) {
                    fk = .dct;
                    if (doc_.resolve(d.get("DecodeParms") orelse .null).getDict()) |dp| {
                        if (dp.get("ColorTransform")) |cto| {
                            if (doc_.resolve(cto).asInt()) |iv| dct_ct = @intCast(std.math.clamp(iv, 0, 1));
                        }
                    }
                } else if (std.mem.eql(u8, nm, "JPXDecode")) {
                    fk = .jpx;
                } else return;
            } else if (fo.getArray()) |arr| {
                if (arr.len == 0) {
                    fk = .none;
                } else if (arr.len == 1) {
                    const nm = doc_.resolve(arr[0]).getName() orelse return;
                    if (std.mem.eql(u8, nm, "FlateDecode") or std.mem.eql(u8, nm, "Fl")) {
                        fk = .flate;
                        const pa = doc_.resolve(d.get("DecodeParms") orelse .null);
                        parms = if (pa.getArray()) |pp| (if (pp.len > 0) doc_.resolve(pp[0]).getDict() else null) else pa.getDict();
                    } else if (std.mem.eql(u8, nm, "DCTDecode") or std.mem.eql(u8, nm, "DCT")) {
                        fk = .dct;
                        const pa = doc_.resolve(d.get("DecodeParms") orelse .null);
                        const dp = if (pa.getArray()) |pp| (if (pp.len > 0) doc_.resolve(pp[0]).getDict() else null) else pa.getDict();
                        if (dp) |ddp| {
                            if (ddp.get("ColorTransform")) |cto| {
                                if (doc_.resolve(cto).asInt()) |iv| dct_ct = @intCast(std.math.clamp(iv, 0, 1));
                            }
                        }
                    } else if (std.mem.eql(u8, nm, "JPXDecode")) {
                        fk = .jpx;
                    } else return;
                } else if (arr.len == 2) {
                    const n0 = doc_.resolve(arr[0]).getName() orelse return;
                    const n1 = doc_.resolve(arr[1]).getName() orelse return;
                    if ((std.mem.eql(u8, n0, "FlateDecode") or std.mem.eql(u8, n0, "Fl")) and
                        (std.mem.eql(u8, n1, "DCTDecode") or std.mem.eql(u8, n1, "DCT")))
                    {
                        const pa = doc_.resolve(d.get("DecodeParms") orelse d.get("DP") orelse .null);
                        const fl_p: ?Dict = if (pa.getArray()) |pp| (if (pp.len > 0) doc_.resolve(pp[0]).getDict() else null) else pa.getDict();
                        if (fl_p) |fp| {
                            if (doc_.getInt(fp, "Predictor", 1) > 1) return;
                        }
                        const dct_p: ?Dict = if (pa.getArray()) |pp| (if (pp.len > 1) doc_.resolve(pp[1]).getDict() else null) else null;
                        if (dct_p) |ddp| {
                            if (ddp.get("ColorTransform")) |cto| {
                                if (doc_.resolve(cto).asInt()) |iv| dct_ct = @intCast(std.math.clamp(iv, 0, 1));
                            }
                        }
                        fk = .flate_dct;
                    } else return;
                } else return;
            } else return;

            var pred: i64 = 1;
            var pcolors: usize = 1;
            var pbpc: usize = 8;
            if (fk == .flate) {
                if (parms) |p| {
                    pred = doc_.getInt(p, "Predictor", 1);
                    if (pred > 1) {
                        const pcols: usize = @intCast(@max(1, doc_.getInt(p, "Columns", 1)));
                        pcolors = @intCast(std.math.clamp(doc_.getInt(p, "Colors", 1), 1, 32));
                        pbpc = @intCast(std.math.clamp(doc_.getInt(p, "BitsPerComponent", 8), 1, 16));
                        if (pred == 2 and pbpc != 8) return;
                        const pred_rb = (pcols *| pcolors *| pbpc +| 7) / 8;
                        if (pred_rb != row_bytes) return;
                    }
                }
            }
            var reduce = cr;
            while (reduce < 8 and (@as(usize, 2) << @intCast(reduce)) <= @min(f[0], f[1])) reduce += 1;
            const indexed = info.kind == .color and info.cs.?.* == .indexed;
            var work_bytes: usize = @max(est_bytes, row_bytes *| info.h);
            if (fk == .dct) {
                if (indexed and reduce > 0) return;
                // JPEG grande con marcadores DRI: decodificar en `decodeReduced` usa todos los núcleos.
                if (s.raw.len >= (128 << 10) and est_bytes >= (1 << 20) and
                    std.mem.indexOf(u8, s.raw[0..@min(s.raw.len, 4096)], &.{ 0xFF, 0xDD }) != null) return;
                const dim = peekJpegDim(s.raw) orelse return;
                if (dim[0] > 65536 or dim[0] *| dim[1] > 16_000_000 or dim[2] > 4) return;
                const sh: u6 = @intCast(@min(reduce, 3));
                const dw = (dim[0] + (@as(usize, 1) << sh) - 1) >> sh;
                const dh = (dim[1] + (@as(usize, 1) << sh) - 1) >> sh;
                work_bytes = @max(est_bytes, dw *| dh *| dim[2]);
            } else if (fk == .flate_dct) {
                if (indexed and reduce > 0) return;
                if (s.raw.len > (4 << 20)) return;
                const sh: u6 = @intCast(@min(reduce, 3));
                const dw = (info.w + (@as(usize, 1) << sh) - 1) >> sh;
                const dh = (info.h + (@as(usize, 1) << sh) - 1) >> sh;
                work_bytes = @max(est_bytes, @max(s.raw.len *| 2, dw *| dh *| info.nc));
            } else if (fk == .jpx) {
                if (indexed and reduce > 0) return;
                const dim = peekJpxDim(s.raw) orelse return;
                if (dim[0] > 65536 or dim[0] *| dim[1] > 16_000_000 or dim[2] > 4) return;
                const sh: u6 = @intCast(@min(reduce, 5));
                const dw = (dim[0] + (@as(usize, 1) << sh) - 1) >> sh;
                const dh = (dim[1] + (@as(usize, 1) << sh) - 1) >> sh;
                work_bytes = @max(est_bytes, dw *| dh *| dim[2]);
            }
            if (work_bytes > (26 << 20) or work_bytes > col.budget) return;
            col.seen.put(col.r.gpa, key, {}) catch return;
            col.jobs.append(col.r.gpa, .{
                .key = key,
                .raw = s.raw,
                .filter = fk,
                .pred = pred,
                .pcolors = pcolors,
                .pbpc = pbpc,
                .info = info,
                .has_pdf_cs = d.get("ColorSpace") != null,
                .fx = f[0],
                .fy = f[1],
                .reduce = reduce,
                .dct_ct = dct_ct,
                .is_cmyk_big = is_cmyk_big,
                .work_bytes = work_bytes,
            }) catch return;
            col.budget -= work_bytes;
        }

        fn scan(col: *@This(), res_: Dict, base: Matrix, content: []const u8, depth: u32, in_pattern: bool) void {
            if (depth > 2 or col.jobs.items.len >= 128 or col.budget < 4096) return;
            const doc_ = col.r.doc;
            const xo = doc_.getDictKey(res_, "XObject").getDict();
            const pats = doc_.getDictKey(res_, "Pattern").getDict();
            if (xo == null and pats == null) return;
            var stack: [64]Matrix = undefined;
            var sp: usize = 0;
            var ctm = base;
            // Guardar los últimos 6 tokens numéricos sin parsear: solo se convierten a f64 al ver `cm`,
            // evitando cientos de miles de parseFloat sobre coordenadas de m/l/c/re en flujos grandes.
            var num_toks: [6][]const u8 = undefined;
            var nnum: usize = 0;
            var last_name: ?[]const u8 = null;
            var nbuf: [128]u8 = undefined;
            var pos: usize = 0;
            var toks: usize = 0;
            while (pos < content.len and toks < 524288 and col.jobs.items.len < 128) {
                while (pos < content.len) {
                    const ch = content[pos];
                    if (syn.isWs(ch)) {
                        pos += 1;
                    } else if (ch == '%') {
                        pos = std.mem.indexOfAnyPos(u8, content, pos + 1, "\r\n") orelse content.len;
                    } else break;
                }
                if (pos >= content.len) break;
                toks += 1;
                const b = content[pos];
                if ((b >= '0' and b <= '9') or b == '-' or b == '+' or b == '.') {
                    const s0 = pos;
                    pos += 1;
                    while (pos < content.len and !syn.isWs(content[pos]) and !syn.isDelim(content[pos])) pos += 1;
                    const sl = content[s0..pos];
                    num_toks[nnum % 6] = sl;
                    nnum += 1;
                    last_name = null;
                    continue;
                }
                if (b == '/') {
                    pos += 1;
                    const s0 = pos;
                    while (pos < content.len and !syn.isWs(content[pos]) and !syn.isDelim(content[pos])) pos += 1;
                    last_name = content[s0..pos];
                    nnum = 0;
                    continue;
                }
                if (b == '(') {
                    var par: usize = 1;
                    pos += 1;
                    while (pos < content.len and par > 0) : (pos += 1) {
                        if (content[pos] == '\\' and pos + 1 < content.len) {
                            pos += 1;
                        } else if (content[pos] == '(') {
                            par += 1;
                        } else if (content[pos] == ')') {
                            par -= 1;
                        }
                    }
                    nnum = 0;
                    last_name = null;
                    continue;
                }
                if (b == '<') {
                    if (pos + 1 < content.len and content[pos + 1] == '<') {
                        pos += 2;
                    } else {
                        pos = (std.mem.indexOfScalarPos(u8, content, pos + 1, '>') orelse content.len - 1) + 1;
                    }
                    nnum = 0;
                    last_name = null;
                    continue;
                }
                if (b == '>' or b == '[' or b == ']' or b == '{' or b == '}' or b == ')') {
                    pos += 1;
                    nnum = 0;
                    last_name = null;
                    continue;
                }
                const k0 = pos;
                pos += 1;
                while (pos < content.len and !syn.isWs(content[pos]) and !syn.isDelim(content[pos])) pos += 1;
                const kw = content[k0..pos];
                defer {
                    nnum = 0;
                    last_name = null;
                }
                if (kw.len == 1) {
                    if (kw[0] == 'q') {
                        if (sp < stack.len) {
                            stack[sp] = ctm;
                            sp += 1;
                        }
                    } else if (kw[0] == 'Q') {
                        if (sp > 0) {
                            sp -= 1;
                            ctm = stack[sp];
                        }
                    }
                } else if (kw.len == 2) {
                    if (kw[0] == 'c' and kw[1] == 'm' and nnum >= 6) {
                        var nums: [6]f64 = undefined;
                        var ok = true;
                        const base_n = nnum - 6;
                        for (0..6) |ni| {
                            nums[ni] = std.fmt.parseFloat(f64, num_toks[(base_n + ni) % 6]) catch {
                                ok = false;
                                break;
                            };
                        }
                        if (ok) {
                            const m = Matrix{ .a = nums[0], .b = nums[1], .c = nums[2], .d = nums[3], .e = nums[4], .f = nums[5] };
                            ctm = m.mul(ctm);
                        }
                    } else if (kw[0] == 'I' and kw[1] == 'D') {
                        var i = pos;
                        pos = while (std.mem.indexOfPos(u8, content, i, "EI")) |k| : (i = k + 1) {
                            if (k > 0 and syn.isWs(content[k - 1]) and (k + 2 >= content.len or syn.isWs(content[k + 2]))) break k + 2;
                        } else content.len;
                    } else if (kw[0] == 'D' and kw[1] == 'o') {
                        const xod = xo orelse continue;
                        const raw_nm = last_name orelse continue;
                        var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                        const nm = if (std.mem.indexOfScalar(u8, raw_nm, '#') == null) raw_nm else syn.decodeName(fba.allocator(), raw_nm) catch raw_nm;
                        const so = doc_.resolve(xod.get(nm) orelse continue);
                        if (so != .stream) continue;
                        const st = so.stream;
                        const sub_nm = doc_.getDictKey(st.dict, "Subtype").getName() orelse continue;
                        if (std.mem.eql(u8, sub_nm, "Image")) {
                            if (!ctm.isFinite()) continue;
                            const unit = geom.Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
                            if (!in_pattern and IRect.fromRect(ctm.transformRect(unit)).intersect(col.page_box).isEmpty()) continue;
                            const ilx = vlen(ctm.applyVec(1, 0));
                            const ily = vlen(ctm.applyVec(0, 1));
                            const is_mask = doc_.getDictKey(st.dict, "ImageMask").getBool() orelse false;
                            col.queueOne(res_, st, if (is_mask) .stencil else .color, ilx, ily);
                            if (!is_mask) {
                                if (st.dict.get("SMask")) |smo| {
                                    const sm = doc_.resolve(smo);
                                    if (sm == .stream) col.queueOne(res_, sm.stream, .alpha, ilx, ily);
                                } else if (st.dict.get("Mask")) |mo| {
                                    const mm = doc_.resolve(mo);
                                    if (mm == .stream) {
                                        const md = mm.stream.dict;
                                        const gray = !(doc_.getDictKey(md, "ImageMask").getBool() orelse false) and md.get("ColorSpace") != null;
                                        col.queueOne(res_, mm.stream, if (gray) .alpha else .stencil, ilx, ily);
                                    }
                                }
                            }
                        } else if (std.mem.eql(u8, sub_nm, "Form") and depth < 2 and col.forms_scanned < 24 and st.raw.len < (256 << 10)) {
                            const fres = if (st.dict.get("Resources")) |ro| (doc_.resolve(ro).getDict() orelse res_) else res_;
                            var fb: usize = 128;
                            if (countReachableImages(doc_, fres, depth + 1, 1, &fb) == 0) continue;
                            col.forms_scanned += 1;
                            const fm = if (doc_.getDictKey(st.dict, "Matrix").getArray()) |ma| blk: {
                                if (ma.len < 6) break :blk Matrix{};
                                break :blk Matrix{
                                    .a = doc_.resolve(ma[0]).asNum() orelse 1,
                                    .b = doc_.resolve(ma[1]).asNum() orelse 0,
                                    .c = doc_.resolve(ma[2]).asNum() orelse 0,
                                    .d = doc_.resolve(ma[3]).asNum() orelse 1,
                                    .e = doc_.resolve(ma[4]).asNum() orelse 0,
                                    .f = doc_.resolve(ma[5]).asNum() orelse 0,
                                };
                            } else Matrix{};
                            const fdata = col.r.getContent(st);
                            if (fdata.len <= (256 << 10)) col.scan(fres, fm.mul(ctm), fdata, depth + 1, in_pattern);
                        }
                    }
                } else if (kw.len == 3 and (std.mem.eql(u8, kw, "scn") or std.mem.eql(u8, kw, "SCN")) and depth < 2 and col.forms_scanned < 24) {
                    const pdict = pats orelse continue;
                    const raw_nm = last_name orelse continue;
                    var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                    const nm = if (std.mem.indexOfScalar(u8, raw_nm, '#') == null) raw_nm else syn.decodeName(fba.allocator(), raw_nm) catch raw_nm;
                    const po = doc_.resolve(pdict.get(nm) orelse continue);
                    if (po != .stream) continue;
                    const pst = po.stream;
                    if (doc_.getInt(pst.dict, "PatternType", 0) != 1 or pst.raw.len >= (256 << 10)) continue;
                    const pres = if (pst.dict.get("Resources")) |ro| (doc_.resolve(ro).getDict() orelse res_) else res_;
                    var pb: usize = 128;
                    if (countReachableImages(doc_, pres, depth + 1, 1, &pb) == 0) continue;
                    col.forms_scanned += 1;
                    const pm = if (doc_.getDictKey(pst.dict, "Matrix").getArray()) |ma| blk: {
                        if (ma.len < 6) break :blk Matrix{};
                        break :blk Matrix{
                            .a = doc_.resolve(ma[0]).asNum() orelse 1,
                            .b = doc_.resolve(ma[1]).asNum() orelse 0,
                            .c = doc_.resolve(ma[2]).asNum() orelse 0,
                            .d = doc_.resolve(ma[3]).asNum() orelse 1,
                            .e = doc_.resolve(ma[4]).asNum() orelse 0,
                            .f = doc_.resolve(ma[5]).asNum() orelse 0,
                        };
                    } else Matrix{};
                    const pdata = col.r.getContent(pst);
                    if (pdata.len <= (256 << 10)) col.scan(pres, pm.mul(base), pdata, depth + 1, true);
                }
            }
        }

        fn scanTokens(col: *@This(), res_: Dict, base: Matrix, content: []const u8, chunks: []const []const interp.Tok) void {
            const doc_ = col.r.doc;
            const xo = doc_.getDictKey(res_, "XObject").getDict();
            const pats = doc_.getDictKey(res_, "Pattern").getDict();
            if (xo == null and pats == null) return;
            const K = interp.Ctx.K;
            var stack: [64]Matrix = undefined;
            var sp: usize = 0;
            var ctm = base;
            var nums: [6]f64 = undefined;
            var nnum: usize = 0;
            var last_name: ?[]const u8 = null;
            var nbuf: [128]u8 = undefined;
            for (chunks) |toks| {
                for (toks) |t| {
                    if (col.jobs.items.len >= 128 or col.budget < 4096) return;
                    switch (t.kind) {
                        .num => {
                            nums[nnum % 6] = @bitCast(t.val);
                            nnum += 1;
                            last_name = null;
                        },
                        .name => {
                            const off: usize = @intCast(t.val);
                            const end = off + t.len;
                            last_name = if (end <= content.len) content[off..end] else null;
                            nnum = 0;
                        },
                        .op => {
                            defer {
                                nnum = 0;
                                last_name = null;
                            }
                            switch (t.len) {
                                K("q") => {
                                    if (sp < stack.len) {
                                        stack[sp] = ctm;
                                        sp += 1;
                                    }
                                },
                                K("Q") => {
                                    if (sp > 0) {
                                        sp -= 1;
                                        ctm = stack[sp];
                                    }
                                },
                                K("cm") => {
                                    if (nnum >= 6) {
                                        const bn = nnum - 6;
                                        const m = Matrix{
                                            .a = nums[bn % 6],
                                            .b = nums[(bn + 1) % 6],
                                            .c = nums[(bn + 2) % 6],
                                            .d = nums[(bn + 3) % 6],
                                            .e = nums[(bn + 4) % 6],
                                            .f = nums[(bn + 5) % 6],
                                        };
                                        ctm = m.mul(ctm);
                                    }
                                },
                                K("Do") => {
                                    const xod = xo orelse continue;
                                    const raw_nm = last_name orelse continue;
                                    var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                                    const nm = if (std.mem.indexOfScalar(u8, raw_nm, '#') == null) raw_nm else syn.decodeName(fba.allocator(), raw_nm) catch raw_nm;
                                    const so = doc_.resolve(xod.get(nm) orelse continue);
                                    if (so != .stream) continue;
                                    const st = so.stream;
                                    const sub_nm = doc_.getDictKey(st.dict, "Subtype").getName() orelse continue;
                                    if (std.mem.eql(u8, sub_nm, "Image")) {
                                        if (!ctm.isFinite()) continue;
                                        const unit = geom.Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
                                        if (IRect.fromRect(ctm.transformRect(unit)).intersect(col.page_box).isEmpty()) continue;
                                        const ilx = vlen(ctm.applyVec(1, 0));
                                        const ily = vlen(ctm.applyVec(0, 1));
                                        const is_mask = doc_.getDictKey(st.dict, "ImageMask").getBool() orelse false;
                                        col.queueOne(res_, st, if (is_mask) .stencil else .color, ilx, ily);
                                        if (!is_mask) {
                                            if (st.dict.get("SMask")) |smo| {
                                                const sm = doc_.resolve(smo);
                                                if (sm == .stream) col.queueOne(res_, sm.stream, .alpha, ilx, ily);
                                            } else if (st.dict.get("Mask")) |mo| {
                                                const mm = doc_.resolve(mo);
                                                if (mm == .stream) {
                                                    const md = mm.stream.dict;
                                                    const gray = !(doc_.getDictKey(md, "ImageMask").getBool() orelse false) and md.get("ColorSpace") != null;
                                                    col.queueOne(res_, mm.stream, if (gray) .alpha else .stencil, ilx, ily);
                                                }
                                            }
                                        }
                                    } else if (std.mem.eql(u8, sub_nm, "Form") and col.forms_scanned < 24 and st.raw.len < (256 << 10)) {
                                        const fres = if (st.dict.get("Resources")) |ro| (doc_.resolve(ro).getDict() orelse res_) else res_;
                                        var fb: usize = 128;
                                        if (countReachableImages(doc_, fres, 1, 1, &fb) == 0) continue;
                                        col.forms_scanned += 1;
                                        const fm = if (doc_.getDictKey(st.dict, "Matrix").getArray()) |ma| blk: {
                                            if (ma.len < 6) break :blk Matrix{};
                                            break :blk Matrix{
                                                .a = doc_.resolve(ma[0]).asNum() orelse 1,
                                                .b = doc_.resolve(ma[1]).asNum() orelse 0,
                                                .c = doc_.resolve(ma[2]).asNum() orelse 0,
                                                .d = doc_.resolve(ma[3]).asNum() orelse 1,
                                                .e = doc_.resolve(ma[4]).asNum() orelse 0,
                                                .f = doc_.resolve(ma[5]).asNum() orelse 0,
                                            };
                                        } else Matrix{};
                                        const fdata = col.r.getContent(st);
                                        if (fdata.len <= (256 << 10)) col.scan(fres, fm.mul(ctm), fdata, 1, false);
                                    }
                                },
                                K("scn"), K("SCN") => {
                                    if (col.forms_scanned >= 24) continue;
                                    const pdict = pats orelse continue;
                                    const raw_nm = last_name orelse continue;
                                    var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                                    const nm = if (std.mem.indexOfScalar(u8, raw_nm, '#') == null) raw_nm else syn.decodeName(fba.allocator(), raw_nm) catch raw_nm;
                                    const po = doc_.resolve(pdict.get(nm) orelse continue);
                                    if (po != .stream) continue;
                                    const pst = po.stream;
                                    if (doc_.getInt(pst.dict, "PatternType", 0) != 1 or pst.raw.len >= (256 << 10)) continue;
                                    const pres = if (pst.dict.get("Resources")) |ro| (doc_.resolve(ro).getDict() orelse res_) else res_;
                                    var pb: usize = 128;
                                    if (countReachableImages(doc_, pres, 1, 1, &pb) == 0) continue;
                                    col.forms_scanned += 1;
                                    const pm = if (doc_.getDictKey(pst.dict, "Matrix").getArray()) |ma| blk: {
                                        if (ma.len < 6) break :blk Matrix{};
                                        break :blk Matrix{
                                            .a = doc_.resolve(ma[0]).asNum() orelse 1,
                                            .b = doc_.resolve(ma[1]).asNum() orelse 0,
                                            .c = doc_.resolve(ma[2]).asNum() orelse 0,
                                            .d = doc_.resolve(ma[3]).asNum() orelse 1,
                                            .e = doc_.resolve(ma[4]).asNum() orelse 0,
                                            .f = doc_.resolve(ma[5]).asNum() orelse 0,
                                        };
                                    } else Matrix{};
                                    const pdata = col.r.getContent(pst);
                                    if (pdata.len <= (256 << 10)) col.scan(pres, pm.mul(base), pdata, 1, true);
                                },
                                else => {},
                            }
                        },
                        else => {
                            nnum = 0;
                            last_name = null;
                        },
                    }
                }
            }
        }
    };

    var col = Collect{ .r = r, .page_box = page_box };
    defer col.jobs.deinit(gpa);
    defer col.seen.deinit(gpa);
    if (tok_chunks) |chs| {
        col.scanTokens(res, base_ctm, data, chs);
    } else {
        col.scan(res, base_ctm, data, 0, false);
    }
    if (col.jobs.items.len < 2) return;
    // Planificación LPT (imágenes más pesadas primero) para evitar colas largas en el último hilo.
    std.mem.sort(Job, col.jobs.items, {}, struct {
        fn gt(_: void, a: Job, b: Job) bool {
            return a.work_bytes > b.work_bytes;
        }
    }.gt);
    var total_work: usize = 0;
    for (col.jobs.items) |jb| total_work +|= jb.work_bytes;
    // Si una única imagen CMYK grande domina la página, dejarla para `decodeReduced`
    // donde convierte en paralelo con todos los núcleos en lugar de serializarse en un hilo.
    const top = col.jobs.items[0];
    if (top.is_cmyk_big and top.work_bytes *| 3 > total_work *| 2) {
        _ = col.jobs.orderedRemove(0);
    }
    if (col.jobs.items.len < 2) return;
    if (col.need_cmyk) color.ensureCmykLut();

    const PJob = struct {
        gpa: Allocator,
        jobs: []Job,
        fn run(pj: *const @This(), i: usize) void {
            const jb = &pj.jobs[i];
            const g = pj.gpa;
            var info = jb.info;
            const w_old = info.w;
            const h_old = info.h;
            const row_bytes = (info.w * info.nc * info.bpc + 7) / 8;
            var rs = RowSource{ .gpa = g, .row_bytes = row_bytes };
            defer rs.deinit();
            rs.row = g.alloc(u8, row_bytes) catch return;
            switch (jb.filter) {
                .none => {
                    rs.full = jb.raw;
                },
                .flate => {
                    rs.streaming = true;
                    const start = inflate.skipZlibHeader(jb.raw);
                    rs.inf = inflate.Inflater(u8).init(jb.raw[start..]);
                    const est = (row_bytes +| 1) *| info.h +| 1024;
                    const chunk = @min(RowSource.CHUNK, @max(@as(usize, 4096), est));
                    rs.buf = g.alloc(u8, RowSource.WIN + chunk) catch return;
                    rs.pred = jb.pred;
                    rs.colors = jb.pcolors;
                    rs.bpc = jb.pbpc;
                    if (rs.pred >= 10) {
                        rs.prev = g.alloc(u8, row_bytes) catch return;
                        @memset(rs.prev, 0);
                        rs.praw = g.alloc(u8, row_bytes + 1) catch return;
                    }
                },
                .dct, .flate_dct => {
                    const indexed = info.kind == .color and info.cs.?.* == .indexed;
                    var inf_buf: ?[]u8 = null;
                    defer if (inf_buf) |b| g.free(b);
                    const jraw: []const u8 = if (jb.filter == .flate_dct) blk: {
                        const dec_fl = filters.flate(g, jb.raw, 0, 8 << 20) catch return;
                        inf_buf = dec_fl;
                        const dim = peekJpegDim(dec_fl) orelse return;
                        if (dim[0] > 65536 or dim[0] *| dim[1] > 16_000_000 or dim[2] > 4) return;
                        break :blk dec_fl;
                    } else jb.raw;
                    const j_red: u8 = if (indexed) 0 else jb.reduce;
                    const max_f = @as(usize, 1) << @intCast(@min(j_red, 3));
                    const jd_opt = peekJpegDim(jraw);
                    const ok_jdim = if (jd_opt) |jd|
                        (jd[0] <= w_old and jd[1] <= h_old and jd[2] == 3 and jd[0] >= 16 * max_f and jd[1] >= 16 * max_f)
                    else
                        false;
                    const ok_cmyk_dim = if (jd_opt) |jd|
                        (jd[0] <= w_old and jd[1] <= h_old and jd[2] == 4 and jd[0] >= 16 * max_f and jd[1] >= 16 * max_f)
                    else
                        false;
                    const direct_rgba = ok_jdim and info.kind == .color and info.key == null and info.cs.?.* == .rgb and
                        jb.fx <= max_f and jb.fy <= max_f and
                        info.decode[0] == 0 and info.decode[1] == 1 and
                        info.decode[2] == 0 and info.decode[3] == 1 and
                        info.decode[4] == 0 and info.decode[5] == 1;
                    const cmyk_mode: jpeg.CmykMode = if (ok_cmyk_dim and info.kind == .color and info.key == null and info.cs.?.* == .cmyk and jb.fx <= max_f and jb.fy <= max_f)
                        cmykDecodeMode(&info)
                    else
                        .none;
                    const jinfo = jpeg.decodeScaledOptEx(g, jraw, j_red, direct_rgba, jb.dct_ct, cmyk_mode) catch return;
                    if (info.kind != .color and jinfo.nc != 1) {
                        g.free(jinfo.data);
                        return;
                    }
                    info.w = jinfo.w;
                    info.h = jinfo.h;
                    info.bpc = 8;
                    if (jinfo.rgba) {
                        const fx_j = @max(1, @min(if (info.w != w_old) jb.fx *| info.w / @max(w_old, 1) else jb.fx, info.w));
                        const fy_j = boxRows(fx_j, @max(1, @min(if (info.h != h_old) jb.fy *| info.h / @max(h_old, 1) else jb.fy, info.h)));
                        if (fx_j == 1 and fy_j == 1) {
                            jb.out = .{
                                .w = info.w,
                                .h = info.h,
                                .px = jinfo.data,
                                .opaque_all = true,
                                .fw = @floatFromInt(info.w),
                                .fh = @floatFromInt(info.h),
                            };
                            jb.out_w = info.w;
                            jb.out_h = info.h;
                            return;
                        }
                        g.free(jinfo.data);
                        return;
                    }
                    if (jinfo.nc != info.nc and info.kind == .color) {
                        info.cs = switch (jinfo.nc) {
                            1 => &color.gray_cs,
                            4 => &color.cmyk_cs,
                            else => &color.rgb_cs,
                        };
                        info.nc = jinfo.nc;
                        info.key = null;
                        info.cs.?.defaultDecode(8, &info.decode);
                    }
                    const new_rb = info.w * info.nc;
                    const new_row = g.alloc(u8, new_rb) catch {
                        g.free(jinfo.data);
                        return;
                    };
                    g.free(rs.row);
                    rs.row_bytes = new_rb;
                    rs.row = new_row;
                    rs.full_owned = jinfo.data;
                    rs.full = jinfo.data;
                },
                .jpx => {
                    const indexed = info.kind == .color and info.cs.?.* == .indexed;
                    var jinfo = jpx.decode(g, jb.raw, .{ .reduce = if (indexed) 0 else jb.reduce, .raw_index = indexed }) catch return;
                    defer if (jinfo.data.len > 0) g.free(jinfo.data);
                    if (jinfo.w == 0 or jinfo.h == 0 or jinfo.nc == 0) return;
                    info.w = jinfo.w;
                    info.h = jinfo.h;
                    info.bpc = 8;
                    var cn = if (jinfo.has_alpha and jinfo.nc > 1) jinfo.nc - 1 else jinfo.nc;
                    if (info.kind == .color) {
                        if (!jb.has_pdf_cs or info.nc != cn) {
                            info.cs = switch (cn) {
                                1, 2 => &color.gray_cs,
                                4 => &color.cmyk_cs,
                                else => &color.rgb_cs,
                            };
                            if (cn == 2) cn = 1;
                            if (cn > 4) cn = 3;
                            info.nc = cn;
                            info.key = null;
                            info.cs.?.defaultDecode(8, &info.decode);
                        } else if (indexed) info.cs.?.defaultDecode(8, &info.decode);
                    } else {
                        info.nc = 1;
                        if (info.cs) |cs| cs.defaultDecode(8, &info.decode);
                    }
                    const tn = info.nc;
                    const out_jpx = if (tn == jinfo.nc) blk: {
                        const buf = jinfo.data;
                        jinfo.data = &.{};
                        break :blk buf;
                    } else blk: {
                        const buf = g.alloc(u8, jinfo.w * jinfo.h * tn) catch return;
                        for (0..jinfo.w * jinfo.h) |px_i| {
                            for (0..tn) |ch_k| buf[px_i * tn + ch_k] = jinfo.data[px_i * jinfo.nc + @min(ch_k, jinfo.nc - 1)];
                        }
                        break :blk buf;
                    };
                    const new_rb = info.w * tn;
                    const new_row = g.alloc(u8, new_rb) catch {
                        g.free(out_jpx);
                        return;
                    };
                    g.free(rs.row);
                    rs.row_bytes = new_rb;
                    rs.row = new_row;
                    rs.full_owned = out_jpx;
                    rs.full = out_jpx[0 .. info.w * info.h * tn];
                },
            }
            const w = info.w;
            const h = info.h;
            const fx = @max(1, @min(if (w != w_old) jb.fx *| w / @max(w_old, 1) else jb.fx, w));
            const fy = boxRows(fx, @max(1, @min(if (h != h_old) jb.fy *| h / @max(h_old, 1) else jb.fy, h)));
            const w2 = (w + fx - 1) / fx;
            const h2 = (h + fy - 1) / fy;
            const out = g.alloc(u8, w2 * h2 * 4) catch return;
            var conv = Converter.init(g, &info) catch {
                g.free(out);
                return;
            };
            defer conv.deinit(g);
            var y: usize = 0;
            if (fx == 1 and fy == 1) {
                while (y < h) : (y += 1) {
                    const row = rs.next() orelse break;
                    conv.convert(row, out[y * w * 4 ..][0 .. w * 4]);
                }
                if (y < h) @memset(out[y * w * 4 ..], 0);
            } else {
                @memset(out, 0);
                const acc = g.alloc(u32, w2 * 4) catch {
                    g.free(out);
                    return;
                };
                defer g.free(acc);
                @memset(acc, 0);
                const rgba = g.alloc(u8, w * 4) catch {
                    g.free(out);
                    return;
                };
                defer g.free(rgba);
                var rows_in: usize = 0;
                var oy: usize = 0;
                while (y < h) : (y += 1) {
                    const row = rs.next() orelse break;
                    conv.convert(row, rgba);
                    if (fx == 1) {
                        for (0..w * 4) |k| acc[k] += rgba[k];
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
            }
            jb.out = .{
                .w = w2,
                .h = h2,
                .px = out,
                .opaque_all = info.kind == .color and info.key == null and y == h,
                .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)),
                .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)),
            };
            jb.out_w = w;
            jb.out_h = h;
        }
    };

    const pjob = PJob{ .gpa = gpa, .jobs = col.jobs.items };
    parallel.forEach(col.jobs.items.len, &pjob, PJob.run);

    const k = &r.img_cache;
    for (col.jobs.items) |*jb| {
        if (jb.out) |*img| {
            if (!k.map.contains(jb.key) and k.evictFor(gpa, img.px.len, null)) {
                k.clock += 1;
                img.shared = true;
                img.cache_key = jb.key;
                k.map.put(gpa, jb.key, .{ .img = img.*, .w = jb.out_w, .h = jb.out_h, .last_used = k.clock, .pins = 0 }) catch {
                    gpa.free(img.px);
                    continue;
                };
                k.bytes +|= img.px.len +| Cache.ENTRY_OVERHEAD;
            } else {
                gpa.free(img.px);
            }
        }
    }
}

/// Dibuja una imagen (XObject o en línea) con la CTM actual.
pub fn draw(c: *interp.Ctx, d: Dict, s: *const Stream, _: ?*const anyopaque) !void {
    const t_im = interp.tnow();
    defer interp.profAdd(12, interp.tnow() - t_im);
    const r = c.r;
    const doc = r.doc;
    const ctm = c.gs.ctm;
    if (!ctm.isFinite()) return;
    const unit = geom.Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
    const dev = IRect.fromRect(ctm.transformRect(unit)).intersect(c.gs.clip_box).intersect(c.dst.r);
    if (dev.isEmpty()) return;
    if (r.inNestedFanout()) {
        if (r.nested_px_budget == 0) return;
        r.nested_px_budget -|= dev.area();
    }
    const is_mask = doc.getDictKey(d, "ImageMask").getBool() orelse false;
    if (is_mask and c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none) return;
    var info = try readInfo(c, d, s, if (is_mask) .stencil else .color);
    // factores de reducción: píxeles de imagen por píxel de dispositivo en cada eje
    const lx = vlen(ctm.applyVec(1, 0));
    const ly = vlen(ctm.applyVec(0, 1));
    const f = factors(info.w, info.h, lx, ly);
    const cr = codecReduce(info.w, info.h, lx, ly);
    // Escaneos grandes de 1 bit alineados a ejes sin máscaras (p. ej. CCITT/JBIG2 a 4000 px):
    // componer directamente desde el plano de 1 bit evita reservar y expandir ~46 MiB de RGBA8.
    // Si el mismo XObject se dibuja más de una vez, pasamos por `cachedReduced` para no re-decodificarlo en bucle.
    if (!is_mask and ctm.b == 0 and ctm.c == 0 and f[0] == 1 and f[1] == 1 and info.bpc == 1 and info.nc == 1 and info.key == null and
        info.cs != null and d.get("SMask") == null and d.get("Mask") == null and
        info.w *| info.h >= (2 << 20) and info.w <= 65536 and info.h <= 65536 and
        !r.img_cache.markOrSeen1Bit(r.gpa, s.ref.num))
    {
        if (try tryBlit1BitAxisDirect(c, d, s, &info, dev, ctm)) return;
    }
    // Imágenes gigantes RGB8 alineadas a ejes con fuerte reducción (Flate paralelo):
    // promediar directamente sobre la malla exacta de píxeles de dispositivo evita doble
    // cuantización en cajas rígidas fx×fy y reduce el pico de memoria (~150 MiB -> ~28 MiB).
    if (!is_mask and ctm.b == 0 and ctm.c == 0 and ctm.a != 0 and ctm.d != 0 and
        f[0] >= 4 and f[1] >= 4 and info.kind == .color and info.bpc == 8 and info.nc == 3 and
        info.key == null and info.cs != null and info.cs.?.* == .rgb and
        d.get("SMask") == null and d.get("Mask") == null and
        s.raw.len >= (16 << 20) and parallel.threadCount() >= 2 and
        dev.w() <= 8192 and dev.h() <= 8192 and dev.area() <= (2 << 20) and
        info.decode[0] == 0 and info.decode[1] == 1 and
        info.decode[2] == 0 and info.decode[3] == 1 and
        info.decode[4] == 0 and info.decode[5] == 1 and
        !r.alpha_only and !r.shape_only and c.ko == null and r.rec == null and
        !r.img_cache.markOrSeen1Bit(r.gpa, s.ref.num))
    {
        if (try decodeReducedParallelEx(c, d, s, &info, f[0], f[1], .{ .dev = dev, .ctm = ctm })) |ex_red| {
            var pix = canvas.Pixmap{ .r = dev, .data = ex_red.px };
            defer pix.deinit(r.gpa);
            try c.preDirect();
            c.recBad();
            c.compositeTexture(&pix, Matrix{}, dev, c.gs.ca);
            return;
        }
    }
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
    if (!inv.isFinite()) return;
    const interp_opt = doc.getDictKey(d, "Interpolate").getBool();
    const rot_smooth = interp_opt == null and !is_mask and info.bpc >= 8 and info.key == null and
        img.w >= 16 and img.h >= 16 and (ctm.b != 0 or ctm.c != 0);
    const interpolate = (interp_opt orelse false) or rot_smooth or img.w < info.w or img.h < info.h;
    const pat = is_mask and c.gs.fill.cs.* == .pattern;
    // imagen mayor que su sitio: coger un píxel de cada tantos se come líneas enteras y las tramas, así
    // que cada píxel es la media de lo que cubre. La reducción por cajas enteras de decodeReduced se
    // queda corta a propósito (factors): lo que falta lo hace esta media, con las fracciones de los bordes
    const area = coverBox(inv, &img);
    // Camino rápido directo en enteros para imágenes opacas alineadas con los ejes (o giradas 90°/270°)
    // sin máscaras (típico al ampliar fotos o escaneos a 4000 px): evita Edges, raster.fill, [512][4]f32 y compositeRow.
    const axis_aligned = ctm.b == 0 and ctm.c == 0 and ctm.a != 0 and ctm.d != 0;
    const rot90 = ctm.a == 0 and ctm.d == 0 and ctm.b != 0 and ctm.c != 0;
    const rot90_small_area = rot90 and if (area) |ar| (ar[0] <= 2.0 and ar[1] <= 2.0) else true;
    if (((axis_aligned and area == null and @abs(ctm.a) >= 1.0 and @abs(ctm.d) >= 1.0) or rot90_small_area) and alpha == null and !is_mask and info.key == null and img.opaque_all and
        c.gs.blend == .normal and c.gs.ca >= 1.0 and c.gs.clip == null and c.gs.clip_pend == null and
        !c.hasSmask() and c.gs.cvx == null and r.rec == null and r.defer_dst != c.dst and
        !r.alpha_only and !r.shape_only and r.ss == 1 and
        !c.dst.dither and c.dst.fdata == null and (!c.gs.clip_rect_center or c.clipRectCovers(dev)) and
        img.w > 0 and img.h > 0 and img.w <= (1 << 20) and img.h <= (1 << 20))
    {
        var dr = ctm.transformRect(unit);
        if (c.gs.clip_rect) |cl_r| {
            if (!c.gs.clip_rect_center) dr = dr.intersect(cl_r);
        }
        if (std.math.isFinite(dr.x0 + dr.y0 + dr.x1 + dr.y1) and dr.x1 > dr.x0 and dr.y1 > dr.y0) {
            const dev_eff = dev.intersect(IRect.fromRect(dr));
            const min_area: usize = if (rot90) 256 else 4096;
            if (dev_eff.area() >= min_area) {
                c.flushSplats();
                r.canvasReady(c.dst);
                if (axis_aligned) {
                    blitImageDirect(c.dst, &img, inv, dr, dev_eff, interpolate);
                } else {
                    blitImageRot90(c.dst, &img, inv, dr, dev_eff, interpolate or area != null);
                }
                return;
            }
        }
    }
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
    // Camino rápido alineado a ejes en enteros/SIMD sin raster.fill ni intermedios f32
    if (try tryBlitAxisFast(c, &img, &sh, dev, ctm, is_mask)) return;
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

/// Blit directo desde plano 1-bit en paralelo (sin expandir a RGBA8) para escaneos grandes
/// alineados a ejes sin máscaras (p. ej. fax CCITT G4 2848×4047 a 4000 px).
fn tryBlit1BitAxisDirect(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, dev: IRect, ctm: Matrix) !bool {
    if (ctm.b != 0 or ctm.c != 0 or ctm.a == 0 or ctm.d == 0) return false;
    if (c.gs.blend != .normal or !(c.gs.ca >= 1.0)) return false;
    const r = c.r;
    if (r.rec != null or r.defer_dst == c.dst or r.alpha_only or r.shape_only or r.ss != 1) return false;
    if (c.dst.fdata != null or c.dst.dither or c.gs.cvx != null) return false;
    if (c.gs.clip != null or c.gs.clip_pend != null or c.hasSmask()) return false;
    if (c.gs.clip_rect != null and c.gs.clip_rect_center and !c.clipRectCovers(dev)) return false;
    const inv = ctm.invert() orelse return false;
    if (!inv.isFinite()) return false;
    const dw = dev.w();
    const dh = dev.h();
    if (dw == 0 or dh == 0 or dw > 16384) return false;
    const interp_opt = r.doc.getDictKey(d, "Interpolate").getBool() orelse false;
    const wf0: f64 = @floatFromInt(info.w);
    const hf0: f64 = @floatFromInt(info.h);
    const du0 = @abs(inv.a) * wf0;
    const dv0 = @abs(inv.d) * hf0;
    const use_area0 = @max(du0, dv0) > 1.01;
    if (use_area0 and (du0 > 4.0 or dv0 > 4.0)) return false;
    if (!use_area0 and interp_opt) return false;

    var info_local = info.*;
    var src = (try openSource(c, d, s, &info_local, 0, false)) orelse return false;
    defer src.deinit();
    if (src.streaming or src.pred >= 10 or info_local.bpc != 1 or info_local.nc != 1 or info_local.cs == null) return false;
    const w = info_local.w;
    const h = info_local.h;
    if (w == 0 or h == 0 or src.full.len < h * src.row_bytes) return false;

    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    const du = @abs(inv.a) * wf;
    const dv = @abs(inv.d) * hf;
    const use_area = @max(du, dv) > 1.01;
    if (use_area and (du > 4.0 or dv > 4.0)) return false;
    if (!use_area and interp_opt) return false;

    const rgb0 = info_local.cs.?.toRGB(&.{info_local.decode[0]});
    const rgb1 = info_local.cs.?.toRGB(&.{info_local.decode[1]});
    const c0 = [4]u8{
        if (std.math.isFinite(rgb0[0])) @intFromFloat(std.math.clamp(rgb0[0] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        if (std.math.isFinite(rgb0[1])) @intFromFloat(std.math.clamp(rgb0[1] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        if (std.math.isFinite(rgb0[2])) @intFromFloat(std.math.clamp(rgb0[2] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        255,
    };
    const c1 = [4]u8{
        if (std.math.isFinite(rgb1[0])) @intFromFloat(std.math.clamp(rgb1[0] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        if (std.math.isFinite(rgb1[1])) @intFromFloat(std.math.clamp(rgb1[1] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        if (std.math.isFinite(rgb1[2])) @intFromFloat(std.math.clamp(rgb1[2] * 255.0 + 0.5, 0.0, 255.0)) else 0,
        255,
    };
    const is_gray = c0[0] == c0[1] and c0[0] == c0[2] and c1[0] == c1[1] and c1[0] == c1[2];

    c.flushSplats();
    r.canvasReady(c.dst);

    var rx0 = @min(ctm.e, ctm.e + ctm.a);
    var rx1 = @max(ctm.e, ctm.e + ctm.a);
    var ry0 = @min(ctm.f, ctm.f + ctm.d);
    var ry1 = @max(ctm.f, ctm.f + ctm.d);
    if (c.gs.clip_rect) |cr_rect| {
        if (!c.gs.clip_rect_center) {
            rx0 = @max(rx0, cr_rect.x0);
            rx1 = @min(rx1, cr_rect.x1);
            ry0 = @max(ry0, cr_rect.y0);
            ry1 = @min(ry1, cr_rect.y1);
            if (!(rx1 > rx0 and ry1 > ry0)) return true;
        }
    }

    // ISO 32000-1 §10.6.5: una imagen más fina que un píxel de dispositivo garantiza cobertura
    // completa en el píxel que contiene su centro, evitando engrosar 2 píxeles por roces mínimos.
    const thin_x = @abs(ctm.a) < 1.0;
    const thin_y = @abs(ctm.d) < 1.0;
    const mid_x = (rx0 + rx1) * 0.5;
    const mid_y = (ry0 + ry1) * 0.5;
    const thin_cx: ?i32 = if (thin_x and std.math.isFinite(mid_x) and mid_x >= @as(f64, @floatFromInt(dev.x0)) and mid_x < @as(f64, @floatFromInt(dev.x1)))
        @intFromFloat(@floor(mid_x))
    else
        null;
    const thin_cy: ?i32 = if (thin_y and std.math.isFinite(mid_y) and mid_y >= @as(f64, @floatFromInt(dev.y0)) and mid_y < @as(f64, @floatFromInt(dev.y1)))
        @intFromFloat(@floor(mid_y))
    else
        null;

    const gpa = r.gpa;
    const cov_x = try gpa.alloc(u16, dw);
    defer gpa.free(cov_x);
    for (0..dw) |i| {
        const px_i = dev.x0 + @as(i32, @intCast(i));
        const xf: f64 = @floatFromInt(px_i);
        const cx = std.math.clamp(@min(rx1, xf + 1.0) - @max(rx0, xf), 0.0, 1.0);
        cov_x[i] = if (thin_cx != null and px_i == thin_cx.? and cx > 0.0) 256 else @intFromFloat(cx * 256.0 + 0.5);
    }

    const XTap = struct { x0: u32, cnt: u8, w: [5]u16 };
    const xtabs = try gpa.alloc(XTap, dw);
    defer gpa.free(xtabs);
    const max_xi = wf - 1.0;
    const max_yi = hf - 1.0;
    for (0..dw) |i| {
        const px = @as(f64, @floatFromInt(dev.x0 + @as(i32, @intCast(i)))) + 0.5;
        const uc = (inv.a * px + inv.e) * wf;
        if (use_area) {
            const xs = boxSpan(uc, du, wf);
            const x0_i: usize = @intFromFloat(std.math.clamp(xs[0], 0.0, max_xi));
            const x1_i: usize = @min(w, @as(usize, @intFromFloat(std.math.clamp(@ceil(xs[1]), 0.0, wf))));
            const cnt: usize = @min(@as(usize, 5), @max(@as(usize, 1), x1_i -| x0_i));
            const span = xs[1] - xs[0];
            var ws: [5]u16 = .{ 0, 0, 0, 0, 0 };
            var sum_w: u32 = 0;
            if (span > 0.0) {
                for (0..cnt) |k| {
                    const fx: f64 = @floatFromInt(x0_i + k);
                    const wf_k = @max(0.0, @min(xs[1], fx + 1.0) - @max(xs[0], fx));
                    const q: u16 = @intFromFloat(std.math.clamp(wf_k / span * 256.0 + 0.5, 0.0, 256.0));
                    ws[k] = q;
                    sum_w += q;
                }
            }
            if (sum_w == 0) {
                ws[0] = 256;
            } else if (sum_w != 256) {
                var best: usize = 0;
                for (1..cnt) |k| if (ws[k] > ws[best]) {
                    best = k;
                };
                ws[best] = @intCast(@as(i32, ws[best]) + 256 - @as(i32, @intCast(sum_w)));
            }
            xtabs[i] = .{ .x0 = @intCast(x0_i), .cnt = @intCast(cnt), .w = ws };
        } else {
            const xi: usize = @intFromFloat(std.math.clamp(@floor(uc), 0.0, max_xi));
            xtabs[i] = .{ .x0 = @intCast(xi), .cnt = 1, .w = .{ 256, 0, 0, 0, 0 } };
        }
    }

    if (c.dst.dirty) |drt| {
        const y0i: usize = @intCast(dev.y0 - c.dst.r.y0);
        @memset(drt[y0i .. y0i + dh], 1);
    }

    const BH: usize = 32;
    const nb = (dh + BH - 1) / BH;
    const Job = struct {
        bits: []const u8,
        row_bytes: usize,
        h: usize,
        hf: f64,
        max_yi: f64,
        dv: f64,
        use_area: bool,
        c0: [4]u8,
        c1: [4]u8,
        is_gray: bool,
        dst_data: []u8,
        dst_y0: i32,
        dst_stride: usize,
        dx_off: usize,
        dev: IRect,
        inv: Matrix,
        ry0: f64,
        ry1: f64,
        thin_cy: ?i32,
        cov_x: []const u16,
        xtabs: []const XTap,

        inline fn bitAt(row: []const u8, x: usize) u32 {
            return (row[x >> 3] >> @intCast(7 - (x & 7))) & 1;
        }

        fn run(j: *const @This(), bi: usize) void {
            const ya = bi * BH;
            const yb = @min(j.dev.h(), ya + BH);
            const c0_u32: u32 = @bitCast(j.c0);
            const c1_u32: u32 = @bitCast(j.c1);
            const g0: u32 = j.c0[0];
            const g1: u32 = j.c1[0];
            for (ya..yb) |yi| {
                const y = j.dev.y0 + @as(i32, @intCast(yi));
                const yf: f64 = @floatFromInt(y);
                const cy_f = std.math.clamp(@min(j.ry1, yf + 1.0) - @max(j.ry0, yf), 0.0, 1.0);
                const cov_y: u32 = if (j.thin_cy != null and y == j.thin_cy.? and cy_f > 0.0) 256 else @intFromFloat(cy_f * 256.0 + 0.5);
                if (cov_y == 0) continue;
                const row_full = cov_y == 256;
                const py = yf + 0.5;
                const v_norm = 1.0 - (j.inv.d * py + j.inv.f);
                var yrows: [5][]const u8 = undefined;
                var yw: [5]u32 = .{ 256, 0, 0, 0, 0 };
                var ycnt: usize = 1;
                if (j.use_area) {
                    const ys = boxSpan(v_norm * j.hf, j.dv, j.hf);
                    const y0: usize = @intFromFloat(std.math.clamp(ys[0], 0.0, j.max_yi));
                    const y1: usize = @min(j.h, @as(usize, @intFromFloat(std.math.clamp(@ceil(ys[1]), 0.0, j.hf))));
                    ycnt = @min(@as(usize, 5), @max(@as(usize, 1), y1 -| y0));
                    const yspan = ys[1] - ys[0];
                    var ysum: u32 = 0;
                    for (0..ycnt) |k| {
                        yrows[k] = j.bits[(y0 + k) * j.row_bytes ..][0..j.row_bytes];
                        if (yspan > 0.0) {
                            const fy: f64 = @floatFromInt(y0 + k);
                            const wf_k = @max(0.0, @min(ys[1], fy + 1.0) - @max(ys[0], fy));
                            const q: u32 = @intFromFloat(std.math.clamp(wf_k / yspan * 256.0 + 0.5, 0.0, 256.0));
                            yw[k] = q;
                            ysum += q;
                        } else {
                            yw[k] = 0;
                        }
                    }
                    if (ysum == 0) {
                        yw[0] = 256;
                    } else if (ysum != 256) {
                        var best: usize = 0;
                        for (1..ycnt) |k| if (yw[k] > yw[best]) {
                            best = k;
                        };
                        yw[best] = @intCast(@as(i32, @intCast(yw[best])) + 256 - @as(i32, @intCast(ysum)));
                    }
                } else {
                    const sy: usize = @intFromFloat(std.math.clamp(@floor(v_norm * j.hf), 0.0, j.max_yi));
                    yrows[0] = j.bits[sy * j.row_bytes ..][0..j.row_bytes];
                }
                const drow = j.dst_data[@as(usize, @intCast(y - j.dst_y0)) * j.dst_stride + j.dx_off * 4 ..];
                if (row_full and ycnt == 2 and j.is_gray) {
                    const r0 = yrows[0];
                    const r1 = yrows[1];
                    const wy0 = yw[0];
                    const wy1 = yw[1];
                    for (0..j.dev.w()) |dx| {
                        const cx = j.cov_x[dx];
                        if (cx == 0) continue;
                        const xt = j.xtabs[dx];
                        const ones_w: u32 = if (xt.cnt == 2) blk: {
                            const x0 = xt.x0;
                            const s0 = bitAt(r0, x0) * xt.w[0] + bitAt(r0, x0 + 1) * xt.w[1];
                            const s1 = bitAt(r1, x0) * xt.w[0] + bitAt(r1, x0 + 1) * xt.w[1];
                            break :blk s0 * wy0 + s1 * wy1;
                        } else blk: {
                            var s0: u32 = 0;
                            var s1: u32 = 0;
                            for (0..xt.cnt) |kx| {
                                s0 += bitAt(r0, xt.x0 + kx) * xt.w[kx];
                                s1 += bitAt(r1, xt.x0 + kx) * xt.w[kx];
                            }
                            break :blk s0 * wy0 + s1 * wy1;
                        };
                        const dp = drow[dx * 4 ..][0..4];
                        if (cx == 256) {
                            if (ones_w == 0) {
                                dp.* = @bitCast(c0_u32);
                            } else if (ones_w == 65536) {
                                dp.* = @bitCast(c1_u32);
                            } else {
                                const g: u8 = @intCast((g0 * (65536 - ones_w) + g1 * ones_w + 32768) >> 16);
                                dp.* = .{ g, g, g, 255 };
                            }
                        } else {
                            const g: u32 = (g0 * (65536 - ones_w) + g1 * ones_w + 32768) >> 16;
                            const inv_a: u32 = 256 - cx;
                            dp[0] = @intCast((g * cx + @as(u32, dp[0]) * inv_a + 128) >> 8);
                            dp[1] = @intCast((g * cx + @as(u32, dp[1]) * inv_a + 128) >> 8);
                            dp[2] = @intCast((g * cx + @as(u32, dp[2]) * inv_a + 128) >> 8);
                            dp[3] = @intCast((255 * cx + @as(u32, dp[3]) * inv_a + 128) >> 8);
                        }
                    }
                } else {
                    for (0..j.dev.w()) |dx| {
                        const cx = j.cov_x[dx];
                        if (cx == 0) continue;
                        const xt = j.xtabs[dx];
                        var ones_w: u32 = 0;
                        for (0..ycnt) |ky| {
                            const sr = yrows[ky];
                            var sx: u32 = 0;
                            for (0..xt.cnt) |kx| sx += bitAt(sr, xt.x0 + kx) * xt.w[kx];
                            ones_w += sx * yw[ky];
                        }
                        const px = if (ones_w == 0) j.c0 else if (ones_w == 65536) j.c1 else blk: {
                            const w0 = 65536 - ones_w;
                            break :blk [4]u8{
                                @intCast((@as(u32, j.c0[0]) * w0 + @as(u32, j.c1[0]) * ones_w + 32768) >> 16),
                                @intCast((@as(u32, j.c0[1]) * w0 + @as(u32, j.c1[1]) * ones_w + 32768) >> 16),
                                @intCast((@as(u32, j.c0[2]) * w0 + @as(u32, j.c1[2]) * ones_w + 32768) >> 16),
                                255,
                            };
                        };
                        const dp = drow[dx * 4 ..][0..4];
                        if (row_full and cx == 256) {
                            dp.* = px;
                        } else {
                            const a: u32 = (cov_y * cx + 128) >> 8;
                            const inv_a: u32 = 256 - a;
                            dp[0] = @intCast((@as(u32, px[0]) * a + @as(u32, dp[0]) * inv_a + 128) >> 8);
                            dp[1] = @intCast((@as(u32, px[1]) * a + @as(u32, dp[1]) * inv_a + 128) >> 8);
                            dp[2] = @intCast((@as(u32, px[2]) * a + @as(u32, dp[2]) * inv_a + 128) >> 8);
                            dp[3] = @intCast((255 * a + @as(u32, dp[3]) * inv_a + 128) >> 8);
                        }
                    }
                }
            }
        }
    };
    const job = Job{
        .bits = src.full,
        .row_bytes = src.row_bytes,
        .h = h,
        .hf = hf,
        .max_yi = max_yi,
        .dv = dv,
        .use_area = use_area,
        .c0 = c0,
        .c1 = c1,
        .is_gray = is_gray,
        .dst_data = c.dst.data,
        .dst_y0 = c.dst.r.y0,
        .dst_stride = c.dst.r.w() * 4,
        .dx_off = @intCast(dev.x0 - c.dst.r.x0),
        .dev = dev,
        .inv = inv,
        .ry0 = ry0,
        .ry1 = ry1,
        .thin_cy = thin_cy,
        .cov_x = cov_x,
        .xtabs = xtabs,
    };
    if (dw * dh >= (1 << 16) and nb > 1 and parallel.threadCount() > 1) {
        parallel.forEach(nb, &job, Job.run);
    } else {
        for (0..nb) |bi| job.run(bi);
    }
    return true;
}

inline fn unmatteRGB(pv: @Vector(4, u32), pa_raw: u32, mt: [3]u32) @Vector(4, u32) {
    if (pa_raw >= 255 or pa_raw == 0) return pv;
    const inv_m: i32 = @intCast(255 - pa_raw);
    const pa_i: i32 = @intCast(pa_raw);
    const half: i32 = @divTrunc(pa_i, 2);
    var out = pv;
    inline for (0..3) |k| {
        const num: i32 = @as(i32, @intCast(pv[k])) * 255 - @as(i32, @intCast(mt[k])) * inv_m;
        const clamped = std.math.clamp(num, 0, pa_i * 255);
        out[k] = @intCast(@divTrunc(clamped + half, pa_i));
    }
    return out;
}

/// Blit directo en paralelo (enteros/SIMD) para imágenes alineadas a ejes sin giro, soportando
/// máscara de recorte (`clip_mask`), `clip_rect` analítico y `/SMask` de igual tamaño (`sh.alpha`, con o sin `/Matte`).
/// Evita `raster.fill`, búferes `acc`/`cov` y la ida y vuelta `u8 -> f32 -> u8`.
fn tryBlitAxisFast(c: *interp.Ctx, img: *const Reduced, sh: *const ImgShader, dev: IRect, ctm: Matrix, is_mask: bool) !bool {
    if (ctm.b != 0 or ctm.c != 0 or ctm.a == 0 or ctm.d == 0 or !sh.inv.isFinite()) return false;
    if (img.w == 0 or img.h == 0) return false;
    const sm_img: ?*const Reduced = if (sh.alpha) |a| blk: {
        if (is_mask or !img.opaque_all or a.w != img.w or a.h != img.h or a.fw != img.fw or a.fh != img.fh) return false;
        break :blk a;
    } else null;
    const matte_u: ?[3]u32 = if (sm_img != null) if (sh.matte) |mt| .{
        @intFromFloat(std.math.clamp(mt[0] * 255.0 + 0.5, 0.0, 255.0)),
        @intFromFloat(std.math.clamp(mt[1] * 255.0 + 0.5, 0.0, 255.0)),
        @intFromFloat(std.math.clamp(mt[2] * 255.0 + 0.5, 0.0, 255.0)),
    } else null else null;
    if (c.gs.blend != .normal) return false;
    if (is_mask and c.gs.fill.cs.* == .pattern) return false;
    const r = c.r;
    if (r.rec != null or r.defer_dst == c.dst or r.alpha_only or r.shape_only) return false;
    if (c.dst.fdata != null or c.dst.dither or c.gs.cvx != null) return false;
    // Según ISO 32000-1 §11.6.4.3, el /SMask propio de la imagen sustituye al del estado gráfico.
    if ((sm_img == null and c.hasSmask()) or r.ss != 1) return false;
    if (c.gs.clip_rect != null and c.gs.clip_rect_center and !c.clipRectCovers(dev)) return false;
    if (!(c.gs.ca > 0)) return true;
    const dw = dev.w();
    const dh = dev.h();
    if (dw == 0 or dh == 0 or dw > 16384) return false;
    if (sh.area) |b| {
        if ((b[0] > 8.0 and img.w > 9) or (b[1] > 8.0 and img.h > 9)) return false;
    }

    const clip_mask: ?*const canvas.Mask = if (c.gs.clip == null and c.gs.clip_pend == null) null else switch (try c.clipMaskFor(dev)) {
        .none => return true,
        .full => null,
        .mask => |mk| mk,
    };

    c.flushSplats();
    r.canvasReady(c.dst);

    var rx0 = @min(ctm.e, ctm.e + ctm.a);
    var rx1 = @max(ctm.e, ctm.e + ctm.a);
    var ry0 = @min(ctm.f, ctm.f + ctm.d);
    var ry1 = @max(ctm.f, ctm.f + ctm.d);
    if (c.gs.clip_rect) |cr| {
        if (!c.gs.clip_rect_center) {
            rx0 = @max(rx0, cr.x0);
            rx1 = @min(rx1, cr.x1);
            ry0 = @max(ry0, cr.y0);
            ry1 = @min(ry1, cr.y1);
            if (!(rx1 > rx0 and ry1 > ry0)) return true;
        }
    }
    const ca_u: u32 = @intFromFloat(std.math.clamp(c.gs.ca * 256.0 + 0.5, 0.0, 256.0));
    if (ca_u == 0) return true;
    const sr_u: u32 = if (sh.stencil) |sc| @intFromFloat(std.math.clamp(sc[0] * 255.0 + 0.5, 0.0, 255.0)) else 0;
    const sg_u: u32 = if (sh.stencil) |sc| @intFromFloat(std.math.clamp(sc[1] * 255.0 + 0.5, 0.0, 255.0)) else 0;
    const sb_u: u32 = if (sh.stencil) |sc| @intFromFloat(std.math.clamp(sc[2] * 255.0 + 0.5, 0.0, 255.0)) else 0;
    const solid_px = [4]u8{ @intCast(sr_u), @intCast(sg_u), @intCast(sb_u), 255 };

    // ISO 32000-1 §10.6.5: una imagen más fina que un píxel de dispositivo garantiza cobertura
    // completa en el píxel que contiene su centro, evitando engrosar 2 píxeles por roces mínimos.
    const thin_x = @abs(ctm.a) < 1.0;
    const thin_y = @abs(ctm.d) < 1.0;
    const mid_x = (rx0 + rx1) * 0.5;
    const mid_y = (ry0 + ry1) * 0.5;
    const thin_cx: ?i32 = if (thin_x and std.math.isFinite(mid_x) and mid_x >= @as(f64, @floatFromInt(dev.x0)) and mid_x < @as(f64, @floatFromInt(dev.x1)))
        @intFromFloat(@floor(mid_x))
    else
        null;
    const thin_cy: ?i32 = if (thin_y and std.math.isFinite(mid_y) and mid_y >= @as(f64, @floatFromInt(dev.y0)) and mid_y < @as(f64, @floatFromInt(dev.y1)))
        @intFromFloat(@floor(mid_y))
    else
        null;

    const gpa = r.gpa;
    const cov_x = try gpa.alloc(u16, dw);
    defer gpa.free(cov_x);
    for (0..dw) |i| {
        const px_i = dev.x0 + @as(i32, @intCast(i));
        const xf: f64 = @floatFromInt(px_i);
        const cx = std.math.clamp(@min(rx1, xf + 1.0) - @max(rx0, xf), 0.0, 1.0);
        cov_x[i] = if (thin_cx != null and px_i == thin_cx.? and cx > 0.0) 256 else @intFromFloat(cx * 256.0 + 0.5);
    }

    const wf, const hf = img.size();
    const max_xi = @ceil(wf) - 1.0;
    const max_yi = @ceil(hf) - 1.0;
    const dx_off: usize = @intCast(dev.x0 - c.dst.r.x0);
    const dst_stride: usize = c.dst.r.w() * 4;

    if (c.dst.dirty) |drt| {
        const y0i: usize = @intCast(dev.y0 - c.dst.r.y0);
        @memset(drt[y0i .. y0i + dh], 1);
    }

    const BH: usize = 16;
    const nb = (dh + BH - 1) / BH;
    const area_work: usize = if (sh.area) |b| @intFromFloat(@max(1.0, b[0]) * @max(1.0, b[1])) else 1;
    const use_par = dw *| dh *| area_work >= (1 << 16) and nb > 1 and parallel.threadCount() > 1;

    if (sh.area) |b| {
        // Caja de media entera (hasta 9 muestras por eje, cubre factores hasta 8×) precalculada en X
        const XTap = struct { x0: u32, cnt: u8, w: [9]u16 };
        const xtabs = try gpa.alloc(XTap, dw);
        defer gpa.free(xtabs);
        for (0..dw) |i| {
            const px = @as(f64, @floatFromInt(dev.x0 + @as(i32, @intCast(i)))) + 0.5;
            const uc = (sh.inv.a * px + sh.inv.e) * wf;
            const xs = boxSpan(uc, b[0], wf);
            const x0_i: usize = @intFromFloat(std.math.clamp(xs[0], 0.0, max_xi));
            const x1_i: usize = @min(img.w, @as(usize, @intFromFloat(std.math.clamp(@ceil(xs[1]), 0.0, @as(f64, @floatFromInt(img.w))))));
            const cnt: usize = @min(@as(usize, 9), @max(@as(usize, 1), x1_i -| x0_i));
            const span = xs[1] - xs[0];
            var ws: [9]u16 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
            var sum_w: u32 = 0;
            if (span > 0.0) {
                for (0..cnt) |k| {
                    const fx: f64 = @floatFromInt(x0_i + k);
                    const wf_k = @max(0.0, @min(xs[1], fx + 1.0) - @max(xs[0], fx));
                    const q: u16 = @intFromFloat(std.math.clamp(wf_k / span * 256.0 + 0.5, 0.0, 256.0));
                    ws[k] = q;
                    sum_w += q;
                }
            }
            if (sum_w == 0) {
                ws[0] = 256;
            } else if (sum_w != 256) {
                // Ajustar la muestra dominante para que los pesos sumen exactamente 256
                var best: usize = 0;
                for (1..cnt) |k| if (ws[k] > ws[best]) {
                    best = k;
                };
                ws[best] = @intCast(@as(i32, ws[best]) + 256 - @as(i32, @intCast(sum_w)));
            }
            xtabs[i] = .{ .x0 = @intCast(x0_i), .cnt = @intCast(cnt), .w = ws };
        }
        const AreaJob = struct {
            img: *const Reduced,
            alpha: ?*const Reduced,
            matte_u: ?[3]u32,
            clip_mask: ?*const canvas.Mask,
            dst_data: []u8,
            dst_y0: i32,
            dst_stride: usize,
            dx_off: usize,
            dev: IRect,
            inv: Matrix,
            hf: f64,
            max_yi: f64,
            by: f64,
            ry0: f64,
            ry1: f64,
            thin_cy: ?i32,
            ca_u: u32,
            is_mask: bool,
            solid_px: [4]u8,
            cov_x: []const u16,
            xtabs: []const XTap,
            fn run(j: *const @This(), bi: usize) void {
                const V4 = @Vector(4, u32);
                const ya = bi * BH;
                const yb = @min(j.dev.h(), ya + BH);
                const stride = j.img.w * 4;
                const solid_v = V4{ j.solid_px[0], j.solid_px[1], j.solid_px[2], 255 };
                for (ya..yb) |yi| {
                    const y = j.dev.y0 + @as(i32, @intCast(yi));
                    const yf: f64 = @floatFromInt(y);
                    const cy_f = std.math.clamp(@min(j.ry1, yf + 1.0) - @max(j.ry0, yf), 0.0, 1.0);
                    const cov_y: u32 = if (j.thin_cy != null and y == j.thin_cy.? and cy_f > 0.0) 256 else @intFromFloat(cy_f * 256.0 + 0.5);
                    if (cov_y == 0) continue;
                    const row_cov: u32 = (cov_y * j.ca_u + 128) >> 8;
                    if (row_cov == 0) continue;
                    const row_full = row_cov == 256;
                    const py = yf + 0.5;
                    const v_norm = 1.0 - (j.inv.d * py + j.inv.f);
                    const ys = boxSpan(v_norm * j.hf, j.by, j.hf);
                    const y0: usize = @intFromFloat(std.math.clamp(ys[0], 0.0, j.max_yi));
                    const y1: usize = @min(j.img.h, @as(usize, @intFromFloat(std.math.clamp(@ceil(ys[1]), 0.0, @as(f64, @floatFromInt(j.img.h))))));
                    const ycnt: usize = @min(@as(usize, 9), @max(@as(usize, 1), y1 -| y0));
                    const yspan = ys[1] - ys[0];
                    var yrows: [9][]const u8 = undefined;
                    var arows: [9][]const u8 = undefined;
                    var yw: [9]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
                    var ysum: u32 = 0;
                    for (0..ycnt) |k| {
                        yrows[k] = j.img.px[(y0 + k) * stride ..][0..stride];
                        if (j.alpha) |al| arows[k] = al.px[(y0 + k) * stride ..][0..stride];
                        if (yspan > 0.0) {
                            const fy: f64 = @floatFromInt(y0 + k);
                            const wf_k = @max(0.0, @min(ys[1], fy + 1.0) - @max(ys[0], fy));
                            const q: u32 = @intFromFloat(std.math.clamp(wf_k / yspan * 256.0 + 0.5, 0.0, 256.0));
                            yw[k] = q;
                            ysum += q;
                        }
                    }
                    if (ysum == 0) {
                        yw[0] = 256;
                    } else if (ysum != 256) {
                        var best: usize = 0;
                        for (1..ycnt) |k| if (yw[k] > yw[best]) {
                            best = k;
                        };
                        yw[best] = @intCast(@as(i32, @intCast(yw[best])) + 256 - @as(i32, @intCast(ysum)));
                    }
                    const drow = j.dst_data[@as(usize, @intCast(y - j.dst_y0)) * j.dst_stride + j.dx_off * 4 ..];
                    if (j.is_mask) {
                        for (0..j.dev.w()) |dx| {
                            const cx = j.cov_x[dx];
                            if (cx == 0) continue;
                            const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                            if (cm_u == 0) continue;
                            const xt = j.xtabs[dx];
                            var asum: u32 = 0;
                            for (0..ycnt) |ky| {
                                const w_y = yw[ky];
                                const srow = yrows[ky];
                                var xsum: u32 = 0;
                                for (0..xt.cnt) |kx| {
                                    xsum += @as(u32, srow[(xt.x0 + kx) * 4 + 3]) * xt.w[kx];
                                }
                                asum += xsum * w_y;
                            }
                            var a: u32 = (asum + 32768) >> 16;
                            if (!row_full or cx < 256) {
                                const ef = (row_cov * cx + 128) >> 8;
                                a = (a * ef + 128) >> 8;
                            }
                            if (cm_u < 255) a = (a * cm_u + 127) / 255;
                            if (a == 0) continue;
                            const dp = drow[dx * 4 ..][0..4];
                            if (a >= 255) {
                                dp.* = j.solid_px;
                            } else {
                                const inv_a: u32 = 255 - a;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const res = (solid_v * @as(V4, @splat(a)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128)));
                                dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                            }
                        }
                    } else if (j.alpha == null and j.clip_mask == null and j.img.opaque_all and row_full and ycnt == 2) {
                        // Camino rápido 2×2 opaco (típico en escaneos ~1:1 a 4000 px como 2848×4047 -> 2827×4000)
                        const wy0v: V4 = @splat(yw[0]);
                        const wy1v: V4 = @splat(yw[1]);
                        const r0 = yrows[0];
                        const r1 = yrows[1];
                        for (0..j.dev.w()) |dx| {
                            const cx = j.cov_x[dx];
                            if (cx == 0) continue;
                            const xt = j.xtabs[dx];
                            var pv: V4 = undefined;
                            if (xt.cnt == 2) {
                                const wx0v: V4 = @splat(@as(u32, xt.w[0]));
                                const wx1v: V4 = @splat(@as(u32, xt.w[1]));
                                const p00: V4 = @as(@Vector(4, u8), r0[xt.x0 * 4 ..][0..4].*);
                                const p10: V4 = @as(@Vector(4, u8), r0[(xt.x0 + 1) * 4 ..][0..4].*);
                                const p01: V4 = @as(@Vector(4, u8), r1[xt.x0 * 4 ..][0..4].*);
                                const p11: V4 = @as(@Vector(4, u8), r1[(xt.x0 + 1) * 4 ..][0..4].*);
                                const top = p00 * wx0v + p10 * wx1v;
                                const bot = p01 * wx0v + p11 * wx1v;
                                pv = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                            } else {
                                var top: V4 = @splat(0);
                                var bot: V4 = @splat(0);
                                for (0..xt.cnt) |kx| {
                                    const w_x: V4 = @splat(@as(u32, xt.w[kx]));
                                    top += @as(V4, @as(@Vector(4, u8), r0[(xt.x0 + kx) * 4 ..][0..4].*)) * w_x;
                                    bot += @as(V4, @as(@Vector(4, u8), r1[(xt.x0 + kx) * 4 ..][0..4].*)) * w_x;
                                }
                                pv = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                            }
                            const dp = drow[dx * 4 ..][0..4];
                            if (cx == 256) {
                                dp.* = .{ @intCast(pv[0]), @intCast(pv[1]), @intCast(pv[2]), 255 };
                            } else {
                                const a: u32 = (cx * 255 + 128) >> 8;
                                const inv_a: u32 = 255 - a;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const sv = V4{ pv[0], pv[1], pv[2], 255 };
                                const res = sv * @as(V4, @splat(a)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                            }
                        }
                    } else {
                        for (0..j.dev.w()) |dx| {
                            const cx = j.cov_x[dx];
                            if (cx == 0) continue;
                            const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                            if (cm_u == 0) continue;
                            const xt = j.xtabs[dx];
                            var sum: V4 = @splat(0);
                            var asum: u32 = 0;
                            for (0..ycnt) |ky| {
                                const w_y: V4 = @splat(yw[ky]);
                                const srow = yrows[ky];
                                var xsum: V4 = @splat(0);
                                for (0..xt.cnt) |kx| {
                                    const pv0: V4 = @as(@Vector(4, u8), srow[(xt.x0 + kx) * 4 ..][0..4].*);
                                    xsum += pv0 * @as(V4, @splat(@as(u32, xt.w[kx])));
                                }
                                sum += xsum * w_y;
                                if (j.alpha != null) {
                                    const arow = arows[ky];
                                    var axsum: u32 = 0;
                                    for (0..xt.cnt) |kx| axsum += @as(u32, arow[(xt.x0 + kx) * 4 + 3]) * xt.w[kx];
                                    asum += axsum * yw[ky];
                                }
                            }
                            var pv: V4 = (sum + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                            const dp = drow[dx * 4 ..][0..4];
                            if (j.alpha != null) {
                                const pa_raw: u32 = (asum + 32768) >> 16;
                                if (pa_raw == 0) continue;
                                if (j.matte_u) |mt| pv = unmatteRGB(pv, pa_raw, mt);
                                var pa: u32 = pa_raw;
                                if (!row_full or cx < 256) {
                                    const ef = (row_cov * cx + 128) >> 8;
                                    pa = (pa * ef + 128) >> 8;
                                }
                                if (cm_u < 255) pa = (pa * cm_u + 127) / 255;
                                if (pa == 0) continue;
                                if (pa >= 255) {
                                    dp.* = .{ @intCast(pv[0]), @intCast(pv[1]), @intCast(pv[2]), 255 };
                                    continue;
                                }
                                const inv_a: u32 = 255 - pa;
                                const sv = V4{ pv[0], pv[1], pv[2], 255 };
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const res = sv * @as(V4, @splat(pa)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                            } else if (row_full and cx == 256 and cm_u == 255) {
                                const pa = pv[3];
                                if (pa >= 255) {
                                    dp.* = @as(@Vector(4, u8), @intCast(pv));
                                    continue;
                                }
                                if (pa == 0) continue;
                                const inv_a: u32 = 255 - pa;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                            } else {
                                var ef = (row_cov * cx + 128) >> 8;
                                if (cm_u < 255) ef = (ef * cm_u + 127) / 255;
                                pv = (pv * @as(V4, @splat(ef)) + @as(V4, @splat(128))) >> @as(@Vector(4, u5), @splat(8));
                                const pa = pv[3];
                                if (pa == 0) continue;
                                if (pa >= 255) {
                                    dp.* = @as(@Vector(4, u8), @intCast(pv));
                                    continue;
                                }
                                const inv_a: u32 = 255 - pa;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                            }
                        }
                    }
                }
            }
        };
        const job = AreaJob{
            .img = img,
            .alpha = sm_img,
            .matte_u = matte_u,
            .clip_mask = clip_mask,
            .dst_data = c.dst.data,
            .dst_y0 = c.dst.r.y0,
            .dst_stride = dst_stride,
            .dx_off = dx_off,
            .dev = dev,
            .inv = sh.inv,
            .hf = hf,
            .max_yi = max_yi,
            .by = b[1],
            .ry0 = ry0,
            .ry1 = ry1,
            .thin_cy = thin_cy,
            .ca_u = ca_u,
            .is_mask = is_mask,
            .solid_px = solid_px,
            .cov_x = cov_x,
            .xtabs = xtabs,
        };
        if (use_par) parallel.forEach(nb, &job, AreaJob.run) else for (0..nb) |bi| job.run(bi);
        return true;
    }

    if (!sh.smooth) {
        // Vecino más próximo: tabla xi[] precalculada una sola vez
        const xis = try gpa.alloc(u32, dw);
        defer gpa.free(xis);
        for (0..dw) |i| {
            const px = @as(f64, @floatFromInt(dev.x0 + @as(i32, @intCast(i)))) + 0.5;
            const u = std.math.clamp(sh.inv.a * px + sh.inv.e, 0.0, 1.0);
            xis[i] = @intFromFloat(std.math.clamp(@floor(u * wf), 0.0, max_xi));
        }
        const NearJob = struct {
            img: *const Reduced,
            alpha: ?*const Reduced,
            matte_u: ?[3]u32,
            clip_mask: ?*const canvas.Mask,
            dst_data: []u8,
            dst_y0: i32,
            dst_stride: usize,
            dx_off: usize,
            dev: IRect,
            inv: Matrix,
            hf: f64,
            max_yi: f64,
            ry0: f64,
            ry1: f64,
            thin_cy: ?i32,
            ca_u: u32,
            is_mask: bool,
            solid_px: [4]u8,
            cov_x: []const u16,
            xis: []const u32,
            fn run(j: *const @This(), bi: usize) void {
                const V4 = @Vector(4, u32);
                const ya = bi * BH;
                const yb = @min(j.dev.h(), ya + BH);
                const stride = j.img.w * 4;
                const solid_v = V4{ j.solid_px[0], j.solid_px[1], j.solid_px[2], 255 };
                for (ya..yb) |yi| {
                    const y = j.dev.y0 + @as(i32, @intCast(yi));
                    const yf: f64 = @floatFromInt(y);
                    const cy_f = std.math.clamp(@min(j.ry1, yf + 1.0) - @max(j.ry0, yf), 0.0, 1.0);
                    const cov_y: u32 = if (j.thin_cy != null and y == j.thin_cy.? and cy_f > 0.0) 256 else @intFromFloat(cy_f * 256.0 + 0.5);
                    if (cov_y == 0) continue;
                    const row_cov: u32 = (cov_y * j.ca_u + 128) >> 8;
                    if (row_cov == 0) continue;
                    const row_full = row_cov == 256;
                    const v = std.math.clamp(1.0 - (j.inv.d * (yf + 0.5) + j.inv.f), 0.0, 1.0);
                    const sy: usize = @intFromFloat(std.math.clamp(@floor(v * j.hf), 0.0, j.max_yi));
                    const srow = j.img.px[sy * stride ..][0..stride];
                    const arow: ?[]const u8 = if (j.alpha) |al| al.px[sy * stride ..][0..stride] else null;
                    const drow = j.dst_data[@as(usize, @intCast(y - j.dst_y0)) * j.dst_stride + j.dx_off * 4 ..];
                    if (j.is_mask) {
                        for (0..j.dev.w()) |dx| {
                            const cx = j.cov_x[dx];
                            if (cx == 0) continue;
                            const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                            if (cm_u == 0) continue;
                            var a: u32 = srow[j.xis[dx] * 4 + 3];
                            if (a == 0) continue;
                            if (!row_full or cx < 256) {
                                const ef = (row_cov * cx + 128) >> 8;
                                a = (a * ef + 128) >> 8;
                            }
                            if (cm_u < 255) a = (a * cm_u + 127) / 255;
                            if (a == 0) continue;
                            const dp = drow[dx * 4 ..][0..4];
                            if (a >= 255) {
                                dp.* = j.solid_px;
                            } else {
                                const inv_a: u32 = 255 - a;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const res = solid_v * @as(V4, @splat(a)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                            }
                        }
                    } else {
                        for (0..j.dev.w()) |dx| {
                            const cx = j.cov_x[dx];
                            if (cx == 0) continue;
                            const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                            if (cm_u == 0) continue;
                            const xi = j.xis[dx];
                            const sp = srow[xi * 4 ..][0..4];
                            const dp = drow[dx * 4 ..][0..4];
                            if (arow) |ar| {
                                const pa_raw: u32 = ar[xi * 4 + 3];
                                if (pa_raw == 0) continue;
                                var pv_u: V4 = @as(@Vector(4, u8), sp.*);
                                if (j.matte_u) |mt| pv_u = unmatteRGB(pv_u, pa_raw, mt);
                                var pa: u32 = pa_raw;
                                if (!row_full or cx < 256) {
                                    const ef = (row_cov * cx + 128) >> 8;
                                    pa = (pa * ef + 128) >> 8;
                                }
                                if (cm_u < 255) pa = (pa * cm_u + 127) / 255;
                                if (pa == 0) continue;
                                if (pa >= 255) {
                                    dp.* = .{ @intCast(pv_u[0]), @intCast(pv_u[1]), @intCast(pv_u[2]), 255 };
                                    continue;
                                }
                                const inv_a: u32 = 255 - pa;
                                const sv = V4{ pv_u[0], pv_u[1], pv_u[2], 255 };
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const res = sv * @as(V4, @splat(pa)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                            } else if (row_full and cx == 256 and cm_u == 255) {
                                const pa = sp[3];
                                if (pa == 255) {
                                    dp.* = sp.*;
                                    continue;
                                }
                                if (pa == 0) continue;
                                const pv: V4 = @as(@Vector(4, u8), sp.*);
                                const inv_a: u32 = 255 - pa;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                            } else {
                                var ef = (row_cov * cx + 128) >> 8;
                                if (cm_u < 255) ef = (ef * cm_u + 127) / 255;
                                const pv = (@as(V4, @as(@Vector(4, u8), sp.*)) * @as(V4, @splat(ef)) + @as(V4, @splat(128))) >> @as(@Vector(4, u5), @splat(8));
                                const pa = pv[3];
                                if (pa == 0) continue;
                                if (pa >= 255) {
                                    dp.* = @as(@Vector(4, u8), @intCast(pv));
                                    continue;
                                }
                                const inv_a: u32 = 255 - pa;
                                const dv: V4 = @as(@Vector(4, u8), dp.*);
                                const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                            }
                        }
                    }
                }
            }
        };
        const job = NearJob{
            .img = img,
            .alpha = sm_img,
            .matte_u = matte_u,
            .clip_mask = clip_mask,
            .dst_data = c.dst.data,
            .dst_y0 = c.dst.r.y0,
            .dst_stride = dst_stride,
            .dx_off = dx_off,
            .dev = dev,
            .inv = sh.inv,
            .hf = hf,
            .max_yi = max_yi,
            .ry0 = ry0,
            .ry1 = ry1,
            .thin_cy = thin_cy,
            .ca_u = ca_u,
            .is_mask = is_mask,
            .solid_px = solid_px,
            .cov_x = cov_x,
            .xis = xis,
        };
        if (use_par) parallel.forEach(nb, &job, NearJob.run) else for (0..nb) |bi| job.run(bi);
        return true;
    }

    // Bilineal en punto fijo (pesos 0..256) con tabla X precalculada una sola vez
    const BTap = struct { x0: u32, x1: u32, wx: u16 };
    const btabs = try gpa.alloc(BTap, dw);
    defer gpa.free(btabs);
    for (0..dw) |i| {
        const px = @as(f64, @floatFromInt(dev.x0 + @as(i32, @intCast(i)))) + 0.5;
        const u = std.math.clamp(sh.inv.a * px + sh.inv.e, 0.0, 1.0);
        const fx = std.math.clamp(u * wf - 0.5, 0.0, max_xi);
        const x0_i: usize = @min(img.w - 1, @as(usize, @intFromFloat(std.math.clamp(@floor(fx), 0.0, max_xi))));
        const x1_i = @min(x0_i + 1, img.w - 1);
        const tx = std.math.clamp(fx - @floor(fx), 0.0, 1.0);
        btabs[i] = .{ .x0 = @intCast(x0_i), .x1 = @intCast(x1_i), .wx = @intFromFloat(tx * 256.0 + 0.5) };
    }
    const BilinJob = struct {
        img: *const Reduced,
        alpha: ?*const Reduced,
        matte_u: ?[3]u32,
        clip_mask: ?*const canvas.Mask,
        dst_data: []u8,
        dst_y0: i32,
        dst_stride: usize,
        dx_off: usize,
        dev: IRect,
        inv: Matrix,
        hf: f64,
        max_yi: f64,
        ry0: f64,
        ry1: f64,
        thin_cy: ?i32,
        ca_u: u32,
        is_mask: bool,
        solid_px: [4]u8,
        cov_x: []const u16,
        btabs: []const BTap,
        fn run(j: *const @This(), bi: usize) void {
            const V4 = @Vector(4, u32);
            const ya = bi * BH;
            const yb = @min(j.dev.h(), ya + BH);
            const stride = j.img.w * 4;
            const solid_v = V4{ j.solid_px[0], j.solid_px[1], j.solid_px[2], 255 };
            for (ya..yb) |yi| {
                const y = j.dev.y0 + @as(i32, @intCast(yi));
                const yf: f64 = @floatFromInt(y);
                const cy_f = std.math.clamp(@min(j.ry1, yf + 1.0) - @max(j.ry0, yf), 0.0, 1.0);
                const cov_y: u32 = if (j.thin_cy != null and y == j.thin_cy.? and cy_f > 0.0) 256 else @intFromFloat(cy_f * 256.0 + 0.5);
                if (cov_y == 0) continue;
                const row_cov: u32 = (cov_y * j.ca_u + 128) >> 8;
                if (row_cov == 0) continue;
                const row_full = row_cov == 256;
                const v = std.math.clamp(1.0 - (j.inv.d * (yf + 0.5) + j.inv.f), 0.0, 1.0);
                const fy = std.math.clamp(v * j.hf - 0.5, 0.0, j.max_yi);
                const y0: usize = @min(j.img.h - 1, @as(usize, @intFromFloat(std.math.clamp(@floor(fy), 0.0, j.max_yi))));
                const y1 = @min(y0 + 1, j.img.h - 1);
                const wy: u32 = @intFromFloat(std.math.clamp(fy - @floor(fy), 0.0, 1.0) * 256.0 + 0.5);
                const omy: u32 = 256 - wy;
                const srow0 = j.img.px[y0 * stride ..][0..stride];
                const srow1 = j.img.px[y1 * stride ..][0..stride];
                const arow0: ?[]const u8 = if (j.alpha) |al| al.px[y0 * stride ..][0..stride] else null;
                const arow1: ?[]const u8 = if (j.alpha) |al| al.px[y1 * stride ..][0..stride] else null;
                const drow = j.dst_data[@as(usize, @intCast(y - j.dst_y0)) * j.dst_stride + j.dx_off * 4 ..];
                if (j.is_mask) {
                    for (0..j.dev.w()) |dx| {
                        const cx = j.cov_x[dx];
                        if (cx == 0) continue;
                        const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                        if (cm_u == 0) continue;
                        const bt = j.btabs[dx];
                        const wx: u32 = bt.wx;
                        const omx: u32 = 256 - wx;
                        const top = @as(u32, srow0[bt.x0 * 4 + 3]) * omx + @as(u32, srow0[bt.x1 * 4 + 3]) * wx;
                        const bot = @as(u32, srow1[bt.x0 * 4 + 3]) * omx + @as(u32, srow1[bt.x1 * 4 + 3]) * wx;
                        var a: u32 = (top * omy + bot * wy + 32768) >> 16;
                        if (a == 0) continue;
                        if (!row_full or cx < 256) {
                            const ef = (row_cov * cx + 128) >> 8;
                            a = (a * ef + 128) >> 8;
                        }
                        if (cm_u < 255) a = (a * cm_u + 127) / 255;
                        if (a == 0) continue;
                        const dp = drow[dx * 4 ..][0..4];
                        if (a >= 255) {
                            dp.* = j.solid_px;
                        } else {
                            const inv_a: u32 = 255 - a;
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const res = solid_v * @as(V4, @splat(a)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                            dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                        }
                    }
                } else {
                    const v_omy: V4 = @splat(omy);
                    const v_wy: V4 = @splat(wy);
                    for (0..j.dev.w()) |dx| {
                        const cx = j.cov_x[dx];
                        if (cx == 0) continue;
                        const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.dev.x0 + @as(i32, @intCast(dx)), y) else 255;
                        if (cm_u == 0) continue;
                        const bt = j.btabs[dx];
                        const v_wx: V4 = @splat(@as(u32, bt.wx));
                        const v_omx: V4 = @splat(@as(u32, 256 - bt.wx));
                        const p00: V4 = @as(@Vector(4, u8), srow0[bt.x0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), srow0[bt.x1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), srow1[bt.x0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), srow1[bt.x1 * 4 ..][0..4].*);
                        const top = p00 * v_omx + p10 * v_wx;
                        const bot = p01 * v_omx + p11 * v_wx;
                        var pv: V4 = (top * v_omy + bot * v_wy + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        const dp = drow[dx * 4 ..][0..4];
                        if (arow0 != null) {
                            const ar0 = arow0.?;
                            const ar1 = arow1.?;
                            const wx: u32 = bt.wx;
                            const omx: u32 = 256 - wx;
                            const atop = @as(u32, ar0[bt.x0 * 4 + 3]) * omx + @as(u32, ar0[bt.x1 * 4 + 3]) * wx;
                            const abot = @as(u32, ar1[bt.x0 * 4 + 3]) * omx + @as(u32, ar1[bt.x1 * 4 + 3]) * wx;
                            const pa_raw: u32 = (atop * omy + abot * wy + 32768) >> 16;
                            if (pa_raw == 0) continue;
                            if (j.matte_u) |mt| pv = unmatteRGB(pv, pa_raw, mt);
                            var pa: u32 = pa_raw;
                            if (!row_full or cx < 256) {
                                const ef = (row_cov * cx + 128) >> 8;
                                pa = (pa * ef + 128) >> 8;
                            }
                            if (cm_u < 255) pa = (pa * cm_u + 127) / 255;
                            if (pa == 0) continue;
                            if (pa >= 255) {
                                dp.* = .{ @intCast(pv[0]), @intCast(pv[1]), @intCast(pv[2]), 255 };
                                continue;
                            }
                            const inv_a: u32 = 255 - pa;
                            const sv = V4{ pv[0], pv[1], pv[2], 255 };
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const res = sv * @as(V4, @splat(pa)) + dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                            dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                        } else if (row_full and cx == 256 and cm_u == 255) {
                            const pa = pv[3];
                            if (pa >= 255) {
                                dp.* = @as(@Vector(4, u8), @intCast(pv));
                                continue;
                            }
                            if (pa == 0) continue;
                            const inv_a: u32 = 255 - pa;
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                            const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                            dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                        } else {
                            var ef = (row_cov * cx + 128) >> 8;
                            if (cm_u < 255) ef = (ef * cm_u + 127) / 255;
                            pv = (pv * @as(V4, @splat(ef)) + @as(V4, @splat(128))) >> @as(@Vector(4, u5), @splat(8));
                            const pa = pv[3];
                            if (pa == 0) continue;
                            if (pa >= 255) {
                                dp.* = @as(@Vector(4, u8), @intCast(pv));
                                continue;
                            }
                            const inv_a: u32 = 255 - pa;
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                            const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                            dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                        }
                    }
                }
            }
        }
    };
    const job = BilinJob{
        .img = img,
        .alpha = sm_img,
        .matte_u = matte_u,
        .clip_mask = clip_mask,
        .dst_data = c.dst.data,
        .dst_y0 = c.dst.r.y0,
        .dst_stride = dst_stride,
        .dx_off = dx_off,
        .dev = dev,
        .inv = sh.inv,
        .hf = hf,
        .max_yi = max_yi,
        .ry0 = ry0,
        .ry1 = ry1,
        .thin_cy = thin_cy,
        .ca_u = ca_u,
        .is_mask = is_mask,
        .solid_px = solid_px,
        .cov_x = cov_x,
        .btabs = btabs,
    };
    if (use_par) parallel.forEach(nb, &job, BilinJob.run) else for (0..nb) |bi| job.run(bi);
    return true;
}

/// Blit directo en paralelo para imágenes opacas giradas exactamente 90°/270° (`inv.a == 0, inv.d == 0`).
/// En este caso `u` depende solo de `y` y `v` solo de `x`: evita `Edges`, `raster.fill` y f32.
fn blitImageRot90(dst: *canvas.Pixmap, img: *const Reduced, inv: Matrix, dr: geom.Rect, dev: IRect, smooth: bool) void {
    if (dst.dirty) |drt| {
        const y0i: usize = @intCast(dev.y0 - dst.r.y0);
        @memset(drt[y0i .. y0i + dev.h()], 1);
    }
    const BH: i32 = 32;
    const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(dev.h())) + BH - 1, BH));
    const wf, const hf = img.size();
    const Job = struct {
        dst: *canvas.Pixmap,
        img: *const Reduced,
        inv: Matrix,
        dr: geom.Rect,
        dev: IRect,
        wf: f64,
        hf: f64,
        smooth: bool,
        fn run(j: *const @This(), bi: usize) void {
            const V4 = @Vector(4, u32);
            const y_start = j.dev.y0 + @as(i32, @intCast(bi)) * BH;
            const y_end = @min(j.dev.y1, y_start + BH);
            const w = j.dev.w();
            const dx_off: usize = @intCast((j.dev.x0 - j.dst.r.x0) * 4);
            const stride = j.img.w * 4;
            const max_xi: usize = j.img.w - 1;
            const max_yi: usize = j.img.h - 1;
            const max_xf: f64 = @ceil(j.wf) - 1.0;
            const max_yf: f64 = @ceil(j.hf) - 1.0;
            const x0_px = @as(f64, @floatFromInt(j.dev.x0)) + 0.5;
            const v_start = 1.0 - (j.inv.b * x0_px + j.inv.f);
            const v_step = -j.inv.b;
            var y = y_start;
            while (y < y_end) : (y += 1) {
                const fy_dev: f64 = @floatFromInt(y);
                const cy_f = std.math.clamp(@min(fy_dev + 1.0, j.dr.y1) - @max(fy_dev, j.dr.y0), 0.0, 1.0);
                if (!(cy_f > 0.0)) continue;
                const row_full = cy_f >= 1.0;
                const py = fy_dev + 0.5;
                const u = std.math.clamp(j.inv.c * py + j.inv.e, 0.0, 1.0);
                const drow = j.dst.row(y)[dx_off .. dx_off + w * 4];
                if (!j.smooth) {
                    const xi_s: usize = @min(max_xi, @as(usize, @intFromFloat(std.math.clamp(@floor(u * j.wf), 0.0, max_xf))));
                    var v_raw = v_start;
                    for (0..w) |xi| {
                        const v = std.math.clamp(v_raw, 0.0, 1.0);
                        v_raw += v_step;
                        const yi_s: usize = @min(max_yi, @as(usize, @intFromFloat(std.math.clamp(@floor(v * j.hf), 0.0, max_yf))));
                        const sp = j.img.px[yi_s * stride + xi_s * 4 ..][0..4];
                        const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                        const fx_dev: f64 = @floatFromInt(x_dev);
                        const cx_f = std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                        if (!(cx_f > 0.0)) continue;
                        if (row_full and cx_f >= 1.0) {
                            drow[xi * 4 ..][0..4].* = .{ sp[0], sp[1], sp[2], 255 };
                        } else {
                            const cov: u32 = @intFromFloat(std.math.clamp(cx_f * cy_f * 255.0 + 0.5, 0.0, 255.0));
                            const inv_c = 255 - cov;
                            const dp = drow[xi * 4 ..][0..4];
                            const sv = V4{ sp[0], sp[1], sp[2], 255 };
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const res = sv * @as(V4, @splat(cov)) + dv * @as(V4, @splat(inv_c)) + @as(V4, @splat(128));
                            dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                        }
                    }
                } else {
                    const fx = std.math.clamp(u * j.wf - 0.5, 0.0, max_xf);
                    const ix0: usize = @min(max_xi, @as(usize, @intFromFloat(@floor(fx))));
                    const ix1 = @min(ix0 + 1, max_xi);
                    const wx1: u32 = @intFromFloat(std.math.clamp((fx - @floor(fx)) * 256.0 + 0.5, 0.0, 256.0));
                    const wx0v: V4 = @splat(256 - wx1);
                    const wx1v: V4 = @splat(wx1);
                    var v_raw = v_start;
                    for (0..w) |xi| {
                        const v = std.math.clamp(v_raw, 0.0, 1.0);
                        v_raw += v_step;
                        const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                        const fx_dev: f64 = @floatFromInt(x_dev);
                        const cx_f = std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                        if (!(cx_f > 0.0)) continue;
                        const fy = std.math.clamp(v * j.hf - 0.5, 0.0, max_yf);
                        const iy0: usize = @min(max_yi, @as(usize, @intFromFloat(@floor(fy))));
                        const iy1 = @min(iy0 + 1, max_yi);
                        const wy1: u32 = @intFromFloat(std.math.clamp((fy - @floor(fy)) * 256.0 + 0.5, 0.0, 256.0));
                        const wy0v: V4 = @splat(256 - wy1);
                        const wy1v: V4 = @splat(wy1);
                        const r0 = j.img.px[iy0 * stride ..][0..stride];
                        const r1 = j.img.px[iy1 * stride ..][0..stride];
                        const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                        const top = p00 * wx0v + p10 * wx1v;
                        const bot = p01 * wx0v + p11 * wx1v;
                        const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        if (row_full and cx_f >= 1.0) {
                            drow[xi * 4 ..][0..4].* = .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 };
                        } else {
                            const cov: u32 = @intFromFloat(std.math.clamp(cx_f * cy_f * 255.0 + 0.5, 0.0, 255.0));
                            const inv_c = 255 - cov;
                            const dp = drow[xi * 4 ..][0..4];
                            const sv = V4{ v4[0], v4[1], v4[2], 255 };
                            const dv: V4 = @as(@Vector(4, u8), dp.*);
                            const res = sv * @as(V4, @splat(cov)) + dv * @as(V4, @splat(inv_c)) + @as(V4, @splat(128));
                            dp.* = @as(@Vector(4, u8), @intCast((res + (res >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                        }
                    }
                }
            }
        }
    };
    const job = Job{ .dst = dst, .img = img, .inv = inv, .dr = dr, .dev = dev, .wf = wf, .hf = hf, .smooth = smooth };
    if (nb > 1 and parallel.threadCount() > 1 and dev.area() >= (1 << 16)) {
        parallel.forEach(nb, &job, Job.run);
    } else {
        for (0..nb) |bi| job.run(bi);
    }
}

/// Blit directo en enteros (punto fijo 32.32 + bilineal u16) de una imagen opaca alineada con los
/// ejes sobre `dst` dentro de `dev`, en paralelo por bandas de filas. Respeta cobertura analítica
/// exacta en los píxeles de borde fraccionario de `dr`.
fn blitImageDirect(dst: *canvas.Pixmap, img: *const Reduced, inv: Matrix, dr: geom.Rect, dev: IRect, smooth: bool) void {
    if (dst.dirty) |drt| {
        const y0i: usize = @intCast(dev.y0 - dst.r.y0);
        @memset(drt[y0i .. y0i + dev.h()], 1);
    }
    const BH: i32 = 32;
    const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(dev.h())) + BH - 1, BH));
    const wf, const hf = img.size();
    const Job = struct {
        dst: *canvas.Pixmap,
        img: *const Reduced,
        inv: Matrix,
        dr: geom.Rect,
        dev: IRect,
        wf: f64,
        hf: f64,
        smooth: bool,

        inline fn writePx(dp: *[4]u8, col: [4]u8, cov: u32) void {
            if (cov >= 255) {
                dp.* = col;
                return;
            }
            if (cov == 0) return;
            const inv_c = 255 - cov;
            const r0 = @as(u32, col[0]) * cov + @as(u32, dp[0]) * inv_c + 128;
            const g0 = @as(u32, col[1]) * cov + @as(u32, dp[1]) * inv_c + 128;
            const b0 = @as(u32, col[2]) * cov + @as(u32, dp[2]) * inv_c + 128;
            const a0 = 255 * cov + @as(u32, dp[3]) * inv_c + 128;
            dp[0] = @intCast((r0 + (r0 >> 8)) >> 8);
            dp[1] = @intCast((g0 + (g0 >> 8)) >> 8);
            dp[2] = @intCast((b0 + (b0 >> 8)) >> 8);
            dp[3] = @intCast((a0 + (a0 >> 8)) >> 8);
        }

        fn run(j: *const @This(), bi: usize) void {
            const V4 = @Vector(4, u32);
            const y_start = j.dev.y0 + @as(i32, @intCast(bi)) * BH;
            const y_end = @min(j.dev.y1, y_start + BH);
            const w = j.dev.w();
            const dx_off: usize = @intCast((j.dev.x0 - j.dst.r.x0) * 4);
            const stride = j.img.w * 4;
            const max_xi: usize = j.img.w - 1;
            const max_yi: usize = j.img.h - 1;
            const max_xf: f64 = @ceil(j.wf) - 1.0;
            const max_yf: f64 = @ceil(j.hf) - 1.0;
            const scale32: f64 = 4294967296.0;
            const max_fp: i64 = @as(i64, @intCast(max_xi)) << 32;
            const x0_px = @as(f64, @floatFromInt(j.dev.x0)) + 0.5;
            const u_start = j.inv.a * x0_px + j.inv.e;
            const u_step_px = j.inv.a * j.wf;
            const fx0_d = if (j.smooth) (u_start * j.wf - 0.5) else (u_start * j.wf);
            // Comprobar si la coordenada en punto fijo cabe holgadamente en i64
            const use_fp = @abs(fx0_d) < 1e8 and @abs(u_step_px) < 1e7;
            const fx_start_fp: i64 = if (use_fp) @intFromFloat(@round(fx0_d * scale32)) else 0;
            const fx_step_fp: i64 = if (use_fp) @intFromFloat(@round(u_step_px * scale32)) else 0;
            const ix0_in: i32 = @intFromFloat(std.math.clamp(@ceil(j.dr.x0), @as(f64, @floatFromInt(j.dev.x0)), @as(f64, @floatFromInt(j.dev.x1))));
            const ix1_in: i32 = @intFromFloat(std.math.clamp(@floor(j.dr.x1), @as(f64, @floatFromInt(j.dev.x0)), @as(f64, @floatFromInt(j.dev.x1))));
            const has_full_x = ix1_in > ix0_in;

            var y = y_start;
            while (y < y_end) : (y += 1) {
                const fy_dev: f64 = @floatFromInt(y);
                const cy_f = std.math.clamp(@min(fy_dev + 1.0, j.dr.y1) - @max(fy_dev, j.dr.y0), 0.0, 1.0);
                if (!(cy_f > 0.0)) continue;
                const row_full = cy_f >= 1.0;
                const py = fy_dev + 0.5;
                const v = std.math.clamp(1.0 - (j.inv.d * py + j.inv.f), 0.0, 1.0);
                const drow = j.dst.row(y)[dx_off .. dx_off + w * 4];
                if (!j.smooth) {
                    const yi: usize = @min(max_yi, @as(usize, @intFromFloat(std.math.clamp(@floor(v * j.hf), 0.0, max_yf))));
                    const srow = j.img.px[yi * stride ..][0..stride];
                    if (row_full and has_full_x and use_fp and ix0_in == j.dev.x0 and ix1_in == j.dev.x1) {
                        var fx_fp = fx_start_fp;
                        for (0..w) |xi| {
                            const cl = std.math.clamp(fx_fp, 0, max_fp);
                            const sx: usize = @intCast(cl >> 32);
                            fx_fp +%= fx_step_fp;
                            const sp = srow[sx * 4 ..][0..4];
                            drow[xi * 4 ..][0..4].* = .{ sp[0], sp[1], sp[2], 255 };
                        }
                    } else {
                        var u_raw = u_start;
                        for (0..w) |xi| {
                            const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                            const fx_dev: f64 = @floatFromInt(x_dev);
                            const cx_f = if (x_dev >= ix0_in and x_dev < ix1_in) 1.0 else std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                            const u = std.math.clamp(u_raw, 0.0, 1.0);
                            u_raw += j.inv.a;
                            if (!(cx_f > 0.0)) continue;
                            const sx: usize = @min(max_xi, @as(usize, @intFromFloat(std.math.clamp(@floor(u * j.wf), 0.0, max_xf))));
                            const sp = srow[sx * 4 ..][0..4];
                            const col = [4]u8{ sp[0], sp[1], sp[2], 255 };
                            if (row_full and cx_f >= 1.0) {
                                drow[xi * 4 ..][0..4].* = col;
                            } else {
                                const cov: u32 = @intFromFloat(std.math.clamp(cx_f * cy_f * 255.0 + 0.5, 0.0, 255.0));
                                writePx(drow[xi * 4 ..][0..4], col, cov);
                            }
                        }
                    }
                    continue;
                }
                const fy = std.math.clamp(v * j.hf - 0.5, 0.0, max_yf);
                const y0: usize = @min(max_yi, @as(usize, @intFromFloat(@floor(fy))));
                const y1 = @min(y0 + 1, max_yi);
                const ty = fy - @floor(fy);
                const wy1: u32 = @intFromFloat(std.math.clamp(ty * 256.0 + 0.5, 0.0, 256.0));
                const wy0: u32 = 256 - wy1;
                const wy0v: V4 = @splat(wy0);
                const wy1v: V4 = @splat(wy1);
                const r0 = j.img.px[y0 * stride ..][0..stride];
                const r1 = j.img.px[y1 * stride ..][0..stride];
                if (row_full and has_full_x and use_fp) {
                    const left_end: usize = @intCast(ix0_in - j.dev.x0);
                    const right_start: usize = @intCast(ix1_in - j.dev.x0);
                    var fx_fp = fx_start_fp;
                    // Borde izquierdo parcial (0 ó 1 píxel)
                    for (0..left_end) |xi| {
                        const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                        const fx_dev: f64 = @floatFromInt(x_dev);
                        const cx_f = std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                        const cl = std.math.clamp(fx_fp, 0, max_fp);
                        fx_fp +%= fx_step_fp;
                        if (!(cx_f > 0.0)) continue;
                        const ix0: usize = @intCast(cl >> 32);
                        const ix1 = @min(ix0 + 1, max_xi);
                        const wx1: u32 = @intCast((@as(u64, @intCast(cl & 0xFFFFFFFF)) + (1 << 23)) >> 24);
                        const wx0: u32 = 256 - wx1;
                        const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                        const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                        const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                        const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        const cov: u32 = @intFromFloat(std.math.clamp(cx_f * 255.0 + 0.5, 0.0, 255.0));
                        writePx(drow[xi * 4 ..][0..4], .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 }, cov);
                    }
                    // Interior de cobertura 1.0: punto fijo puro, escritura directa
                    for (left_end..right_start) |xi| {
                        const cl = std.math.clamp(fx_fp, 0, max_fp);
                        fx_fp +%= fx_step_fp;
                        const ix0: usize = @intCast(cl >> 32);
                        const ix1 = @min(ix0 + 1, max_xi);
                        const wx1: u32 = @intCast((@as(u64, @intCast(cl & 0xFFFFFFFF)) + (1 << 23)) >> 24);
                        const wx0: u32 = 256 - wx1;
                        const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                        const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                        const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                        const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        drow[xi * 4 ..][0..4].* = .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 };
                    }
                    // Borde derecho parcial (0 ó 1 píxel)
                    for (right_start..w) |xi| {
                        const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                        const fx_dev: f64 = @floatFromInt(x_dev);
                        const cx_f = std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                        const cl = std.math.clamp(fx_fp, 0, max_fp);
                        fx_fp +%= fx_step_fp;
                        if (!(cx_f > 0.0)) continue;
                        const ix0: usize = @intCast(cl >> 32);
                        const ix1 = @min(ix0 + 1, max_xi);
                        const wx1: u32 = @intCast((@as(u64, @intCast(cl & 0xFFFFFFFF)) + (1 << 23)) >> 24);
                        const wx0: u32 = 256 - wx1;
                        const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                        const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                        const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                        const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        const cov: u32 = @intFromFloat(std.math.clamp(cx_f * 255.0 + 0.5, 0.0, 255.0));
                        writePx(drow[xi * 4 ..][0..4], .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 }, cov);
                    }
                } else {
                    var u_raw = u_start;
                    for (0..w) |xi| {
                        const x_dev = j.dev.x0 + @as(i32, @intCast(xi));
                        const fx_dev: f64 = @floatFromInt(x_dev);
                        const cx_f = std.math.clamp(@min(fx_dev + 1.0, j.dr.x1) - @max(fx_dev, j.dr.x0), 0.0, 1.0);
                        const u = std.math.clamp(u_raw, 0.0, 1.0);
                        u_raw += j.inv.a;
                        if (!(cx_f > 0.0)) continue;
                        const fx = std.math.clamp(u * j.wf - 0.5, 0.0, max_xf);
                        const ix0: usize = @min(max_xi, @as(usize, @intFromFloat(@floor(fx))));
                        const ix1 = @min(ix0 + 1, max_xi);
                        const tx = fx - @floor(fx);
                        const wx1: u32 = @intFromFloat(std.math.clamp(tx * 256.0 + 0.5, 0.0, 256.0));
                        const wx0: u32 = 256 - wx1;
                        const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                        const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                        const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                        const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                        const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                        const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                        const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                        const cov: u32 = @intFromFloat(std.math.clamp(cx_f * cy_f * 255.0 + 0.5, 0.0, 255.0));
                        writePx(drow[xi * 4 ..][0..4], .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 }, cov);
                    }
                }
            }
        }
    };
    const job = Job{ .dst = dst, .img = img, .inv = inv, .dr = dr, .dev = dev, .wf = wf, .hf = hf, .smooth = smooth };
    if (nb > 1 and parallel.threadCount() > 1 and dev.area() >= (1 << 16)) {
        parallel.forEach(nb, &job, Job.run);
    } else {
        for (0..nb) |bi| job.run(bi);
    }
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
        info.cs = c.resolveDirectCS(cso);
    }
    info.nc = info.cs.?.ncomps();
    if (info.nc == 0) return error.Bad;
    info.cs.?.defaultDecode(info.bpc, &info.decode);
    if (doc.getDictKey(d, "Decode").getArray()) |a| {
        if (a.len >= 2 * info.nc) {
            for (0..2 * info.nc) |i| info.decode[i] = doc.resolve(a[i]).asNum() orelse info.decode[i];
        }
    }
    if (kind == .color and doc.getDictKey(d, "SMask") != .stream) {
        if (doc.getDictKey(d, "Mask").getArray()) |a| {
            if (a.len >= 2 * info.nc) {
                var k: [2 * color.MAX_COMPS]i64 = .{0} ** (2 * color.MAX_COMPS);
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
    full_rgba: bool = false,
    pos: usize = 0,
    // modo flate en streaming
    streaming: bool = false,
    release_input: bool = false,
    released: usize = 0,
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
            if (rs.release_input and rs.inf.pos > rs.released + (5 << 20)) {
                const upto = rs.inf.pos - (1 << 20);
                platform.releasePages(rs.inf.in[rs.released..upto]);
                rs.released = upto;
            }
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
            unfilterPngRow(rs.praw[0], rs.praw[1 .. 1 + rs.row_bytes], rs.prev, rs.row, bpp);
            @memcpy(rs.prev, rs.row);
            return rs.row;
        }
        const n = rs.readBytes(rs.row);
        if (n == 0) return null;
        if (n < rs.row.len) @memset(rs.row[n..], 0);
        if (rs.pred == 2) {
            // TIFF: diferencias horizontales (1, 2, 4, 8 o 16 bits por componente)
            // (/Colors no tiene por qué cuadrar con la imagen: puede pasar de la fila entera)
            if (rs.bpc == 8 and rs.colors < rs.row_bytes) {
                unfilterTiffRow(rs.row, rs.colors);
            } else if (rs.bpc == 16 and rs.colors * 2 < rs.row_bytes) {
                unfilterTiffRow16(rs.row, rs.colors);
            } else if ((rs.bpc == 1 or rs.bpc == 2 or rs.bpc == 4) and rs.colors > 0) {
                unfilterTiffRowSub(rs.row, rs.colors, rs.bpc);
            }
        }
        return rs.row;
    }
};

fn unfilterTiffRow16(row: []u8, colors: usize) void {
    const stride = colors * 2;
    if (stride == 0 or stride >= row.len) return;
    var i: usize = stride;
    while (i + 1 < row.len) : (i += 2) {
        const prev = (@as(u16, row[i - stride]) << 8) | row[i - stride + 1];
        const cur = (@as(u16, row[i]) << 8) | row[i + 1];
        const sum = prev +% cur;
        row[i] = @truncate(sum >> 8);
        row[i + 1] = @truncate(sum);
    }
}

fn unfilterTiffRowSub(row: []u8, colors: usize, bpc: usize) void {
    const total_bits = row.len * 8;
    const pixel_bits = colors * bpc;
    if (pixel_bits == 0 or total_bits <= pixel_bits) return;
    const cols = total_bits / pixel_bits;
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bpc)) - 1);
    const sh_u3: u3 = @intCast(8 - bpc);
    var x: usize = 1;
    while (x < cols) : (x += 1) {
        for (0..colors) |k| {
            const pbit = ((x - 1) * colors + k) * bpc;
            const cbit = (x * colors + k) * bpc;
            const pv = (row[pbit >> 3] >> @intCast(sh_u3 - @as(u3, @truncate(pbit & 7)))) & mask;
            const cv = (row[cbit >> 3] >> @intCast(sh_u3 - @as(u3, @truncate(cbit & 7)))) & mask;
            const nv = (pv +% cv) & mask;
            const shift: u3 = sh_u3 - @as(u3, @truncate(cbit & 7));
            row[cbit >> 3] = (row[cbit >> 3] & ~(@as(u8, mask) << shift)) | (nv << shift);
        }
    }
}

fn unfilterTiffRow(row: []u8, colors: usize) void {
    if (colors == 0 or colors >= row.len) return;
    if (colors == 3) {
        var a0: u8 = row[0];
        var a1: u8 = row[1];
        var a2: u8 = row[2];
        var i: usize = 3;
        while (i + 3 <= row.len) : (i += 3) {
            a0 +%= row[i];
            a1 +%= row[i + 1];
            a2 +%= row[i + 2];
            row[i] = a0;
            row[i + 1] = a1;
            row[i + 2] = a2;
        }
        while (i < row.len) : (i += 1) row[i] +%= row[i - 3];
        return;
    }
    for (colors..row.len) |i| row[i] +%= row[i - colors];
}

/// Deshace un filtro de fila PNG (0=None, 1=Sub, 2=Up, 3=Average, 4=Paeth).
/// `out` y `prev` no deben solaparse; `cur` puede ser igual a `out`.
fn unfilterPngRow(tag: u8, cur: []const u8, prev: []const u8, out: []u8, bpp: usize) void {
    const rb = out.len;
    std.debug.assert(cur.len == rb and prev.len == rb);
    switch (tag) {
        0 => if (out.ptr != cur.ptr) @memcpy(out, cur),
        1 => {
            if (bpp == 3 and rb >= 3) {
                var a0: u8 = cur[0];
                var a1: u8 = cur[1];
                var a2: u8 = cur[2];
                out[0] = a0;
                out[1] = a1;
                out[2] = a2;
                var i: usize = 3;
                while (i + 3 <= rb) : (i += 3) {
                    a0 +%= cur[i];
                    a1 +%= cur[i + 1];
                    a2 +%= cur[i + 2];
                    out[i] = a0;
                    out[i + 1] = a1;
                    out[i + 2] = a2;
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% out[i - 3];
            } else if (bpp == 4 and rb >= 4) {
                var va: @Vector(4, u8) = cur[0..4].*;
                out[0..4].* = va;
                var i: usize = 4;
                while (i + 4 <= rb) : (i += 4) {
                    va +%= cur[i..][0..4].*;
                    out[i..][0..4].* = va;
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% out[i - 4];
            } else if (bpp == 1 and rb >= 1) {
                var a: u8 = 0;
                for (0..rb) |i| {
                    a +%= cur[i];
                    out[i] = a;
                }
            } else {
                const m = @min(bpp, rb);
                if (out.ptr != cur.ptr) @memcpy(out[0..m], cur[0..m]);
                var i: usize = m;
                while (i < rb) : (i += 1) out[i] = cur[i] +% out[i - bpp];
            }
        },
        2 => {
            var i: usize = 0;
            while (i + 32 <= rb) : (i += 32) {
                const a: @Vector(32, u8) = cur[i..][0..32].*;
                const b: @Vector(32, u8) = prev[i..][0..32].*;
                out[i..][0..32].* = a +% b;
            }
            while (i < rb) : (i += 1) out[i] = cur[i] +% prev[i];
        },
        3 => {
            if (bpp == 3 and rb >= 3) {
                var a0: u8 = cur[0] +% (prev[0] >> 1);
                var a1: u8 = cur[1] +% (prev[1] >> 1);
                var a2: u8 = cur[2] +% (prev[2] >> 1);
                out[0] = a0;
                out[1] = a1;
                out[2] = a2;
                var i: usize = 3;
                while (i + 3 <= rb) : (i += 3) {
                    a0 = cur[i] +% @as(u8, @truncate((@as(u16, a0) + @as(u16, prev[i])) >> 1));
                    a1 = cur[i + 1] +% @as(u8, @truncate((@as(u16, a1) + @as(u16, prev[i + 1])) >> 1));
                    a2 = cur[i + 2] +% @as(u8, @truncate((@as(u16, a2) + @as(u16, prev[i + 2])) >> 1));
                    out[i] = a0;
                    out[i + 1] = a1;
                    out[i + 2] = a2;
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% @as(u8, @truncate((@as(u16, out[i - 3]) + @as(u16, prev[i])) >> 1));
            } else if (bpp == 4 and rb >= 4) {
                const V4 = @Vector(4, u16);
                const p0: V4 = @as(@Vector(4, u8), prev[0..4].*);
                const c0: V4 = @as(@Vector(4, u8), cur[0..4].*);
                var va: V4 = (c0 + (p0 >> @splat(1))) & @as(V4, @splat(255));
                out[0..4].* = @as(@Vector(4, u8), @truncate(va));
                var i: usize = 4;
                while (i + 4 <= rb) : (i += 4) {
                    const vb: V4 = @as(@Vector(4, u8), prev[i..][0..4].*);
                    const vc: V4 = @as(@Vector(4, u8), cur[i..][0..4].*);
                    va = (vc + ((va + vb) >> @splat(1))) & @as(V4, @splat(255));
                    out[i..][0..4].* = @as(@Vector(4, u8), @truncate(va));
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% @as(u8, @truncate((@as(u16, out[i - 4]) + @as(u16, prev[i])) >> 1));
            } else if (bpp == 1 and rb >= 1) {
                var a: u8 = cur[0] +% (prev[0] >> 1);
                out[0] = a;
                for (1..rb) |i| {
                    a = cur[i] +% @as(u8, @truncate((@as(u16, a) + @as(u16, prev[i])) >> 1));
                    out[i] = a;
                }
            } else {
                const m = @min(bpp, rb);
                for (0..m) |i| out[i] = cur[i] +% (prev[i] >> 1);
                var i: usize = m;
                while (i < rb) : (i += 1) {
                    out[i] = cur[i] +% @as(u8, @truncate((@as(u16, out[i - bpp]) + @as(u16, prev[i])) >> 1));
                }
            }
        },
        4 => {
            if (bpp == 3 and rb >= 3) {
                const V4 = @Vector(4, i16);
                var vc = V4{ prev[0], prev[1], prev[2], 0 };
                var va = (V4{ cur[0], cur[1], cur[2], 0 } + vc) & @as(V4, @splat(255));
                out[0] = @intCast(va[0]);
                out[1] = @intCast(va[1]);
                out[2] = @intCast(va[2]);
                var i: usize = 3;
                while (i + 3 <= rb) : (i += 3) {
                    const vb = V4{ prev[i], prev[i + 1], prev[i + 2], 0 };
                    const pa = @abs(vb - vc);
                    const pb = @abs(va - vc);
                    const pc = @abs(va + vb - vc - vc);
                    const bc = @select(i16, pb <= pc, vb, vc);
                    const pr = @select(i16, pa <= pb, @select(i16, pa <= pc, va, bc), bc);
                    va = (V4{ cur[i], cur[i + 1], cur[i + 2], 0 } + pr) & @as(V4, @splat(255));
                    out[i] = @intCast(va[0]);
                    out[i + 1] = @intCast(va[1]);
                    out[i + 2] = @intCast(va[2]);
                    vc = vb;
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% @as(u8, @truncate(paeth(out[i - 3], prev[i], prev[i - 3])));
            } else if (bpp == 4 and rb >= 4) {
                const V4 = @Vector(4, i16);
                var vc: V4 = @as(@Vector(4, u8), prev[0..4].*);
                var va: V4 = (@as(V4, @as(@Vector(4, u8), cur[0..4].*)) + vc) & @as(V4, @splat(255));
                out[0..4].* = @as(@Vector(4, u8), @intCast(va));
                var i: usize = 4;
                while (i + 4 <= rb) : (i += 4) {
                    const vb: V4 = @as(@Vector(4, u8), prev[i..][0..4].*);
                    const pa = @abs(vb - vc);
                    const pb = @abs(va - vc);
                    const pc = @abs(va + vb - vc - vc);
                    const bc = @select(i16, pb <= pc, vb, vc);
                    const pr = @select(i16, pa <= pb, @select(i16, pa <= pc, va, bc), bc);
                    va = (@as(V4, @as(@Vector(4, u8), cur[i..][0..4].*)) + pr) & @as(V4, @splat(255));
                    out[i..][0..4].* = @as(@Vector(4, u8), @intCast(va));
                    vc = vb;
                }
                while (i < rb) : (i += 1) out[i] = cur[i] +% @as(u8, @truncate(paeth(out[i - 4], prev[i], prev[i - 4])));
            } else {
                const m = @min(bpp, rb);
                for (0..m) |i| out[i] = cur[i] +% prev[i];
                var i: usize = m;
                while (i < rb) : (i += 1) {
                    out[i] = cur[i] +% @as(u8, @truncate(paeth(out[i - bpp], prev[i], prev[i - bpp])));
                }
            }
        },
        else => if (out.ptr != cur.ptr) @memcpy(out, cur),
    }
}

fn paeth(a: u32, b: u32, c: u32) u32 {
    const p: i32 = @as(i32, @intCast(a)) + @as(i32, @intCast(b)) - @as(i32, @intCast(c));
    const pa = @abs(p - @as(i32, @intCast(a)));
    const pb = @abs(p - @as(i32, @intCast(b)));
    const pc = @abs(p - @as(i32, @intCast(c)));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn openSource(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, reduce_hint: u8, want_rgba: bool) !?RowSource {
    const r = c.r;
    const doc = r.doc;
    const gpa = r.gpa;
    const row_bytes = (info.w * info.nc * info.bpc + 7) / 8;
    var rs = RowSource{ .gpa = gpa, .row_bytes = row_bytes };
    errdefer rs.deinit();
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
                if (pred == 2 and pbpc != 1 and pbpc != 2 and pbpc != 4 and pbpc != 8 and pbpc != 16) stream_ok = false;
                const pred_rb = (pcols *| pcolors *| pbpc +| 7) / 8;
                if (pred_rb != row_bytes) stream_ok = false;
            }
        }
        if (stream_ok) {
            rs.row = try gpa.alloc(u8, row_bytes);
            rs.streaming = true;
            rs.release_input = doc.isMapped(s.raw);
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
    // con holgura para el predictor y para los datos de los filtros de imagen (acotado a 512 MiB
    // para evitar OOM de 8 GiB cuando se desactiva el streaming con DecodeParms o filtros encadenados)
    const max_out = @min(@max(@as(usize, 2) *| row_bytes *| info.h, 64 << 20), 512 << 20);
    const dec = doc.decodeStream(s, gpa, max_out) catch return null;
    if (dec.image_filter) |f| {
        defer gpa.free(dec.data);
        if (std.mem.eql(u8, f, "DCTDecode") or std.mem.eql(u8, f, "DCT")) {
            const indexed = info.kind == .color and info.cs.?.* == .indexed;
            const j_red: u8 = if (indexed) 0 else reduce_hint;
            const max_f = @as(usize, 1) << @intCast(@min(j_red, 3));
            const is_cmyk = info.kind == .color and info.cs != null and info.cs.?.* == .cmyk;
            const dim_opt = if (want_rgba and !indexed) peekJpegDim(dec.data) else null;
            const ok_dim = if (!is_cmyk) (if (dim_opt) |dim|
                (dim[0] <= info.w and dim[1] <= info.h and dim[2] == 3 and dim[0] >= 16 * max_f and dim[1] >= 16 * max_f)
            else
                false) else false;
            const cmyk_mode: jpeg.CmykMode = if (is_cmyk) (if (dim_opt) |dim|
                (if (dim[0] <= info.w and dim[1] <= info.h and dim[2] == 4 and dim[0] >= 16 * max_f and dim[1] >= 16 * max_f) cmykDecodeMode(info) else .none)
            else
                .none) else .none;
            const dct_ct: ?i32 = if (dec.image_parms) |pp| blk_ct: {
                const cto = pp.get("ColorTransform") orelse break :blk_ct null;
                const iv = doc.resolve(cto).asInt() orelse break :blk_ct null;
                break :blk_ct @intCast(std.math.clamp(iv, 0, 1));
            } else null;
            var jinfo = jpeg.decodeScaledOptEx(gpa, dec.data, j_red, ok_dim, dct_ct, cmyk_mode) catch return null;
            errdefer gpa.free(jinfo.data);
            // la imagen JPEG manda en tamaño y componentes
            info.w = jinfo.w;
            info.h = jinfo.h;
            info.bpc = 8;
            if (jinfo.rgba) {
                rs.full_rgba = true;
                rs.full_owned = jinfo.data;
                rs.full = jinfo.data;
                jinfo.data = &.{};
                return rs;
            }
            if (jinfo.nc != info.nc and info.kind == .color) {
                info.cs = switch (jinfo.nc) {
                    1 => &color.gray_cs,
                    4 => &color.cmyk_cs,
                    else => &color.rgb_cs,
                };
                info.nc = jinfo.nc;
                info.key = null;
                info.cs.?.defaultDecode(8, &info.decode);
            }
            // CMYK con marcador Adobe: en PDF no se invierte (como PDFium y pdf.js); quien
            // escribe un CMYK invertido lo indica con /Decode [1 0 1 0 1 0 1 0]
            const new_rb = info.w * info.nc;
            rs.row_bytes = new_rb;
            rs.row = try gpa.alloc(u8, new_rb);
            rs.full_owned = jinfo.data;
            rs.full = jinfo.data;
            jinfo.data = &.{};
            return rs;
        }
        if (std.mem.eql(u8, f, "JPXDecode")) {
            // JPEG 2000: se descartan los niveles de resolución que no se verían
            // (los índices de una paleta no se pueden promediar: a resolución completa)
            const indexed = info.kind == .color and info.cs.?.* == .indexed;
            const want_jpx_rgba = want_rgba and !indexed and info.kind == .color and info.cs != null and info.cs.?.* == .rgb and info.nc == 3;
            var img = jpx.decode(gpa, dec.data, .{ .reduce = if (indexed) 0 else reduce_hint, .raw_index = indexed, .want_rgba = want_jpx_rgba }) catch return null;
            defer gpa.free(img.data);
            info.w = img.w;
            info.h = img.h;
            info.bpc = 8;
            if (img.rgba) {
                rs.full_rgba = true;
                rs.full_owned = img.data;
                rs.full = img.data;
                img.data = &.{};
                return rs;
            }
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
                    info.key = null;
                }
                // ISO 32000-1 §7.4.9: en JPXDecode, /Decode se ignora salvo si la imagen es máscara.
                info.cs.?.defaultDecode(8, &info.decode);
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
            rs.row_bytes = new_rb;
            rs.row = try gpa.alloc(u8, new_rb);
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
        rs.row_bytes = new_rb;
        rs.row = try gpa.alloc(u8, new_rb);
        rs.full_owned = bits;
        rs.full = bits[0 .. rs.row_bytes * bh];
        return rs;
    }
    if (dec.data.len == 0) {
        gpa.free(dec.data);
        return null;
    }
    rs.full_owned = dec.data;
    rs.full = dec.data;
    rs.row = try gpa.alloc(u8, row_bytes);
    return rs;
}

/// Columnas que se convierten de una vez en la pila.
const SPAN = 4096;

/// Filas por caja de `fx` columnas sin que la suma de sus muestras se salga de 32 bits.
fn boxRows(fx: usize, fy: usize) usize {
    return @max(1, @min(fy, (1 << 24) / fx));
}

/// Decodifica la imagen y la reduce por cajas de fx×fy píxeles.
inline fn cmykDecodeMode(info: *const Info) jpeg.CmykMode {
    if (info.decode[0] == 0 and info.decode[1] == 1 and
        info.decode[2] == 0 and info.decode[3] == 1 and
        info.decode[4] == 0 and info.decode[5] == 1 and
        info.decode[6] == 0 and info.decode[7] == 1) return .normal;
    if (info.decode[0] == 1 and info.decode[1] == 0 and
        info.decode[2] == 1 and info.decode[3] == 0 and
        info.decode[4] == 1 and info.decode[5] == 0 and
        info.decode[6] == 1 and info.decode[7] == 0) return .invert;
    return .none;
}

fn decodeReduced(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, fx_in: usize, fy_in: usize, codec_reduce: u8) !?Reduced {
    const gpa = c.r.gpa;
    if (try decodeReducedParallel(c, d, s, info, fx_in, fy_in)) |red| return red;
    // reducción que puede hacer el propio códec (JPEG/JPX: potencias de 2)
    var reduce: u8 = codec_reduce;
    while (reduce < 8 and (@as(usize, 2) << @intCast(reduce)) <= @min(fx_in, fy_in)) reduce += 1;
    const w_old = info.w;
    const h_old = info.h;
    const max_f = @as(usize, 1) << @intCast(@min(reduce, 3));
    const direct_cs = info.kind == .color and info.key == null and
        ((info.cs.?.* == .rgb and
            info.decode[0] == 0 and info.decode[1] == 1 and
            info.decode[2] == 0 and info.decode[3] == 1 and
            info.decode[4] == 0 and info.decode[5] == 1) or
            (info.cs.?.* == .cmyk and cmykDecodeMode(info) != .none));
    const want_rgba = direct_cs and
        fx_in <= max_f and fy_in <= max_f and w_old >= 16 * max_f and h_old >= 16 * max_f and
        w_old *| h_old <= (16 << 20);
    var src = (try openSource(c, d, s, info, reduce, want_rgba)) orelse return null;
    defer src.deinit();
    const w = info.w;
    const h = info.h;
    // si el códec cambió el tamaño, los factores se escalan en proporción
    var fx = @max(1, @min(if (w != w_old) fx_in *| w / @max(w_old, 1) else fx_in, w));
    var fy = boxRows(fx, @max(1, @min(if (h != h_old) fy_in *| h / @max(h_old, 1) else fy_in, h)));
    var w2 = (w + fx - 1) / fx;
    var h2 = (h + fy - 1) / fy;
    if (src.full_rgba and src.full_owned != null) {
        if (fx == 1 and fy == 1 and w2 *| h2 <= (64 << 20)) {
            const px = src.full_owned.?;
            src.full_owned = null;
            return .{ .w = w, .h = h, .px = px, .opaque_all = true, .fw = @floatFromInt(w), .fh = @floatFromInt(h) };
        }
        // Fallback seguro si el códec redujo menos de lo esperado (p. ej. dimensión < 16*sc):
        // promediar directamente el búfer RGBA8 por cajas fx×fy en vez de descartar la imagen.
        const rgba_in = src.full_owned.?;
        if (w2 == 0 or h2 == 0 or w2 *| h2 > (64 << 20)) return null;
        const out_rgba = try gpa.alloc(u8, w2 * h2 * 4);
        errdefer gpa.free(out_rgba);
        for (0..h2) |oy| {
            const y0 = oy * fy;
            const y1 = @min(h, y0 + fy);
            for (0..w2) |ox| {
                const x0 = ox * fx;
                const x1 = @min(w, x0 + fx);
                var s0: u32 = 0;
                var s1: u32 = 0;
                var s2: u32 = 0;
                var s3: u32 = 0;
                for (y0..y1) |yy| {
                    const rrow = rgba_in[yy * w * 4 ..];
                    for (x0..x1) |xx| {
                        const q = rrow[xx * 4 ..][0..4];
                        s0 += q[0];
                        s1 += q[1];
                        s2 += q[2];
                        s3 += q[3];
                    }
                }
                const nn: u32 = @intCast((y1 - y0) * (x1 - x0));
                const half = nn / 2;
                const dst_p = out_rgba[(oy * w2 + ox) * 4 ..][0..4];
                dst_p.* = .{
                    @intCast((s0 + half) / nn),
                    @intCast((s1 + half) / nn),
                    @intCast((s2 + half) / nn),
                    @intCast((s3 + half) / nn),
                };
            }
        }
        return .{ .w = w2, .h = h2, .px = out_rgba, .opaque_all = true, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
    }
    if (src.full_rgba) return null;
    // Tope de 64M píxeles reducidos (256 MiB RGBA8) para neutralizar bombas 65k×65k a escala 1:1.
    const MAX_REDUCED_PX: usize = 64 << 20;
    while (w2 *| h2 > MAX_REDUCED_PX and (fx < w or fy < h)) {
        if (w2 >= h2 and fx < w) {
            fx = @min(w, fx *| 2);
            fy = boxRows(fx, fy);
        } else if (fy < h) {
            const nfy = boxRows(fx, @min(h, fy *| 2));
            if (nfy == fy) {
                if (fx >= w) break;
                fx = @min(w, fx *| 2);
            } else fy = nfy;
        } else break;
        w2 = (w + fx - 1) / fx;
        h2 = (h + fy - 1) / fy;
    }
    if (w2 == 0 or h2 == 0 or w2 *| h2 > MAX_REDUCED_PX) return null;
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
        return .{ .w = w2, .h = h2, .px = out, .opaque_all = info.kind == .color and info.key == null, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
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
        return .{ .w = w2, .h = h2, .px = out, .opaque_all = info.kind == .color and info.key == null and y_cur == h, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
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
    return .{ .w = w2, .h = h2, .px = out, .opaque_all = info.kind == .color and info.key == null and y == h, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
}

/// Flate grande (sin predictor, TIFF o PNG): inflate paralelo, desfiltrado y reducción en
/// paralelo por bandas de filas.
const ExactDev = struct {
    dev: IRect,
    ctm: Matrix,
};

const ExactBin = struct {
    xl: usize,
    xin0: usize,
    xin1: usize,
    xr: usize,
    wl: f64,
    wr: f64,
    cov: f64,
};

fn exactReduceCol16(xbins: []const ExactBin, local_f: []f64, col: []const u16) void {
    for (xbins, 0..) |bn, j| {
        if (bn.cov <= 0) continue;
        var s0: u64 = 0;
        var s1: u64 = 0;
        var s2: u64 = 0;
        var x = bn.xin0;
        while (x < bn.xin1) : (x += 1) {
            const p = col[x * 3 ..][0..3];
            s0 += p[0];
            s1 += p[1];
            s2 += p[2];
        }
        var f0: f64 = @floatFromInt(s0);
        var f1: f64 = @floatFromInt(s1);
        var f2: f64 = @floatFromInt(s2);
        if (bn.wl > 0) {
            const p = col[bn.xl * 3 ..][0..3];
            f0 += bn.wl * @as(f64, @floatFromInt(p[0]));
            f1 += bn.wl * @as(f64, @floatFromInt(p[1]));
            f2 += bn.wl * @as(f64, @floatFromInt(p[2]));
        }
        if (bn.wr > 0) {
            const p = col[bn.xr * 3 ..][0..3];
            f0 += bn.wr * @as(f64, @floatFromInt(p[0]));
            f1 += bn.wr * @as(f64, @floatFromInt(p[1]));
            f2 += bn.wr * @as(f64, @floatFromInt(p[2]));
        }
        local_f[j * 3 + 0] += f0;
        local_f[j * 3 + 1] += f1;
        local_f[j * 3 + 2] += f2;
    }
}

fn exactReduceRowU8(xbins: []const ExactBin, local_f: []f64, row: []const u8) void {
    for (xbins, 0..) |bn, j| {
        if (bn.cov <= 0) continue;
        var s0: u32 = 0;
        var s1: u32 = 0;
        var s2: u32 = 0;
        var x = bn.xin0;
        while (x < bn.xin1) : (x += 1) {
            const p = row[x * 3 ..][0..3];
            s0 += p[0];
            s1 += p[1];
            s2 += p[2];
        }
        var f0: f64 = @floatFromInt(s0);
        var f1: f64 = @floatFromInt(s1);
        var f2: f64 = @floatFromInt(s2);
        if (bn.wl > 0) {
            const p = row[bn.xl * 3 ..][0..3];
            f0 += bn.wl * @as(f64, @floatFromInt(p[0]));
            f1 += bn.wl * @as(f64, @floatFromInt(p[1]));
            f2 += bn.wl * @as(f64, @floatFromInt(p[2]));
        }
        if (bn.wr > 0) {
            const p = row[bn.xr * 3 ..][0..3];
            f0 += bn.wr * @as(f64, @floatFromInt(p[0]));
            f1 += bn.wr * @as(f64, @floatFromInt(p[1]));
            f2 += bn.wr * @as(f64, @floatFromInt(p[2]));
        }
        local_f[j * 3 + 0] = f0;
        local_f[j * 3 + 1] = f1;
        local_f[j * 3 + 2] = f2;
    }
}

fn decodeReducedParallel(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, fx_in: usize, fy_in: usize) !?Reduced {
    return decodeReducedParallelEx(c, d, s, info, fx_in, fy_in, null);
}

fn decodeReducedParallelEx(c: *interp.Ctx, d: Dict, s: *const Stream, info: *Info, fx_in: usize, fy_in: usize, exact_in: ?ExactDev) !?Reduced {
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
    const w = info.w;
    const h = info.h;
    const row_bytes = (w * info.nc * info.bpc + 7) / 8;
    var pred: i64 = 1;
    var pcolors: usize = info.nc;
    var pbpc: usize = info.bpc;
    const pa = doc.resolve(d.get("DecodeParms") orelse .null);
    const parms = if (pa.getArray()) |pp| (if (pp.len > 0) doc.resolve(pp[0]).getDict() else null) else pa.getDict();
    if (parms) |p| {
        pred = doc.getInt(p, "Predictor", 1);
        if (pred > 1) {
            if (pred != 2 and !(pred >= 10 and pred <= 15)) return null;
            const pcols: usize = @intCast(@max(1, doc.getInt(p, "Columns", 1)));
            pcolors = @intCast(std.math.clamp(doc.getInt(p, "Colors", 1), 1, 32));
            pbpc = @intCast(std.math.clamp(doc.getInt(p, "BitsPerComponent", 8), 1, 16));
            const pred_rb = (pcols *| pcolors *| pbpc +| 7) / 8;
            if (pred_rb != row_bytes) return null;
            if (pred == 2 and pbpc != 8) return null;
        }
    }
    const is_png = pred >= 10;
    const is_tiff = pred == 2;
    const bpp = @max(@as(usize, 1), (pcolors * pbpc + 7) / 8);
    const stride = if (is_png) row_bytes +| 1 else row_bytes;
    // Evitar DoS de memoria en imágenes hostiles de ancho extremo (p. ej. 16M×1 px):
    // cada hilo reserva varios búferes de tamaño `stride`.
    if (stride == 0 or stride > (2 << 20)) return null;
    const fx = @max(1, @min(fx_in, w));
    const fy = boxRows(fx, @max(1, @min(fy_in, h)));
    const w2 = (w + fx - 1) / fx;
    const h2 = (h + fy - 1) / fy;
    if (w2 == 0 or h2 == 0 or w2 *| h2 > (64 << 20)) return null;
    const total_bytes = h *| stride;
    if (total_bytes < (16 << 20) or total_bytes == std.math.maxInt(usize)) return null;
    var conv = try Converter.init(gpa, info);
    defer conv.deinit(gpa);
    const is_exact = exact_in != null and conv.fast == .rgb8;
    if (exact_in != null and !is_exact) return null;
    const ex_dev: ExactDev = exact_in orelse .{ .dev = .{}, .ctm = .{} };
    const dw: usize = if (is_exact) ex_dev.dev.w() else 0;
    const dh: usize = if (is_exact) ex_dev.dev.h() else 0;
    const xbins: []ExactBin = if (is_exact) try gpa.alloc(ExactBin, dw) else &.{};
    defer if (xbins.len > 0) gpa.free(xbins);
    const cov_y: []f64 = if (is_exact) try gpa.alloc(f64, dh) else &.{};
    defer if (cov_y.len > 0) gpa.free(cov_y);
    if (is_exact) {
        const wf: f64 = @floatFromInt(w);
        const abs_a = @abs(ex_dev.ctm.a);
        for (0..dw) |j| {
            const dx: f64 = @floatFromInt(ex_dev.dev.x0 + @as(i32, @intCast(j)));
            const ux0 = (dx - ex_dev.ctm.e) / ex_dev.ctm.a;
            const ux1 = (dx + 1.0 - ex_dev.ctm.e) / ex_dev.ctm.a;
            const a = std.math.clamp(@min(ux0, ux1) * wf, 0.0, wf);
            const b = std.math.clamp(@max(ux0, ux1) * wf, 0.0, wf);
            const cov = std.math.clamp((b - a) * (abs_a / wf), 0.0, 1.0);
            if (!(b > a)) {
                xbins[j] = .{ .xl = 0, .xin0 = 0, .xin1 = 0, .xr = 0, .wl = 0, .wr = 0, .cov = 0 };
            } else {
                const ix0: usize = @min(w - 1, @as(usize, @intFromFloat(@floor(a))));
                const ix1: usize = @min(w, @as(usize, @intFromFloat(@ceil(b))));
                if (ix1 <= ix0 + 1) {
                    xbins[j] = .{ .xl = ix0, .xin0 = 0, .xin1 = 0, .xr = 0, .wl = b - a, .wr = 0, .cov = cov };
                } else {
                    xbins[j] = .{
                        .xl = ix0,
                        .xin0 = ix0 + 1,
                        .xin1 = ix1 - 1,
                        .xr = ix1 - 1,
                        .wl = @as(f64, @floatFromInt(ix0 + 1)) - a,
                        .wr = b - @as(f64, @floatFromInt(ix1 - 1)),
                        .cov = cov,
                    };
                }
            }
        }
        const py_min = @min(ex_dev.ctm.f, ex_dev.ctm.d + ex_dev.ctm.f);
        const py_max = @max(ex_dev.ctm.f, ex_dev.ctm.d + ex_dev.ctm.f);
        for (0..dh) |i| {
            const dy: f64 = @floatFromInt(ex_dev.dev.y0 + @as(i32, @intCast(i)));
            const y0 = @max(dy, py_min);
            const y1 = @min(dy + 1.0, py_max);
            cov_y[i] = @max(0.0, y1 - y0);
        }
    }
    const acc_f: []f64 = if (is_exact) try gpa.alloc(f64, dw * dh * 3) else &.{};
    defer if (acc_f.len > 0) gpa.free(acc_f);
    if (acc_f.len > 0 and !heap.freshZero(gpa, acc_f.len * @sizeOf(f64))) @memset(acc_f, 0);
    // Cuando la caja cabe en u16 (fx*fy <= 257 => suma <= 65535) y el formato es RGB8, guardar el
    // acumulador global en 3×u16 por píxel reducido (37,5 % de memoria frente a 4×u32).
    const use_acc16 = !is_exact and conv.fast == .rgb8 and fx *| fy <= 257;
    const acc: []u32 = if (is_exact or use_acc16) &.{} else try gpa.alloc(u32, w2 * h2 * 4);
    defer if (acc.len > 0) gpa.free(acc);
    if (acc.len > 0 and !heap.freshZero(gpa, acc.len * @sizeOf(u32))) @memset(acc, 0);
    const acc16: []u16 = if (use_acc16) try gpa.alloc(u16, w2 * h2 * 3) else &.{};
    var own_acc16 = acc16.len > 0;
    defer if (own_acc16) gpa.free(acc16);
    if (acc16.len > 0 and !heap.freshZero(gpa, acc16.len * @sizeOf(u16))) @memset(acc16, 0);
    // El inflate paralelo entrega trozos desordenados y desde varios hilos. Cada hilo suma lo
    // suyo en su propio estado y lo vuelca con un cerrojo al cambiar de fila reducida.
    // - Sin predictor (pred == 1): en RGB8 se suma byte a byte en columnas u16 (sirve cualquier
    //   trozo de fila); en el resto, las filas partidas se recomponen aparte.
    // - Predictor PNG (pred >= 10): cada hilo mantiene su fila anterior y desfiltra en paralelo
    //   todo tramo desde cualquier fila None/Sub (o desde una cola ya resuelta del trozo previo);
    //   solo las pocas filas prefijo antes del primer None/Sub esperan en `pending_rows`, con
    //   contrapresión si un documento carece de filas None/Sub.
    const Worker = struct {
        col: []u16 = &.{}, // RGB8: sumas por byte de lo pendiente
        local: []u32 = &.{}, // acumulador de una fila reducida
        local_f: []f64 = &.{}, // modo exacto a dispositivo: acumulador f64 de una fila destino
        oy: usize = 0,
        nr: usize = 0, // tramos sumados en col (en u16 caben 257)
        nbytes: usize = 0, // bytes RGB8 sumados en esta fila reducida
        any: bool = false, // hay algo en local/col
        // estado de fila para predictor PNG/TIFF
        prev: []u8 = &.{},
        unfilt: []u8 = &.{},
        have_prev: bool = false,
        prev_y: usize = 0,
        // ensamblado local sin cerrojo de filas partidas dentro del mismo trozo
        part_buf: []u8 = &.{},
        part_y: usize = 0,
        part_len: usize = 0,
        expect_off: usize = std.math.maxInt(usize),
        ready: bool = false,
    };
    const Sink = struct {
        gpa: Allocator,
        conv: *const Converter,
        acc: []u32,
        acc16: []u16,
        acc_f: []f64,
        xbins: []const ExactBin,
        ex_dev: ExactDev,
        dw: usize,
        is_exact: bool,
        oy_bytes: []usize, // RGB8: bytes recibidos por fila reducida
        w: usize,
        h: usize,
        fx: usize,
        fy: usize,
        w2: usize,
        row_bytes: usize,
        stride: usize,
        is_png: bool,
        is_tiff: bool,
        bpp: usize,
        pcolors: usize,
        workers: []Worker,
        mu: std.Thread.Mutex = .{},
        partials: std.ArrayList(Partial) = .empty,
        // PNG: colas ya desfiltradas (clave = y) y filas filtradas a la espera de y-1 (clave = y)
        tails: std.AutoHashMapUnmanaged(usize, []u8) = .{},
        pending_rows: std.AutoHashMapUnmanaged(usize, []u8) = .{},
        /// Reserva reutilizable de búferes de fila (evita fragmentación de slabs entre hilos)
        row_pool: std.ArrayList([]u8) = .empty,
        reset_bits: []std.atomic.Value(u64) = &.{},
        pending_bytes: std.atomic.Value(usize) = .init(0),
        backpressure: std.atomic.Value(bool) = .init(false),
        received: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        const Partial = struct { y: usize, buf: []u8, filled: usize };
        const BP_HI: usize = 24 << 20;
        const BP_LO: usize = 12 << 20;
        const MAX_ROW_POOL: usize = 64;

        /// Debe llamarse con `sk.mu` tomado.
        fn getRowBuf(sk: *@This()) ?[]u8 {
            if (sk.row_pool.pop()) |b| return b;
            return sk.gpa.alloc(u8, sk.stride) catch {
                sk.failed.store(true, .release);
                return null;
            };
        }

        /// Debe llamarse con `sk.mu` tomado.
        fn putRowBuf(sk: *@This(), b: []u8) void {
            if (sk.row_pool.items.len < MAX_ROW_POOL) {
                sk.row_pool.append(sk.gpa, b) catch sk.gpa.free(b);
            } else {
                sk.gpa.free(b);
            }
        }

        fn freeTmp(sk: *@This()) void {
            for (sk.partials.items) |pp| sk.gpa.free(pp.buf);
            sk.partials.deinit(sk.gpa);
            sk.partials = .empty;
            var tit = sk.tails.valueIterator();
            while (tit.next()) |v| sk.gpa.free(v.*);
            sk.tails.deinit(sk.gpa);
            sk.tails = .{};
            var pit = sk.pending_rows.valueIterator();
            while (pit.next()) |v| sk.gpa.free(v.*);
            sk.pending_rows.deinit(sk.gpa);
            sk.pending_rows = .{};
            for (sk.row_pool.items) |b| sk.gpa.free(b);
            sk.row_pool.deinit(sk.gpa);
            sk.row_pool = .empty;
        }

        fn putRowBufLock(sk: *@This(), b: []u8) void {
            sk.mu.lock();
            sk.putRowBuf(b);
            sk.mu.unlock();
        }

        fn markReset(sk: *@This(), y: usize) void {
            if (sk.reset_bits.len == 0) return;
            _ = sk.reset_bits[y >> 6].fetchOr(@as(u64, 1) << @intCast(y & 63), .release);
        }

        fn isReset(sk: *const @This(), y: usize) bool {
            if (sk.reset_bits.len == 0 or y >= sk.h) return true;
            return (sk.reset_bits[y >> 6].load(.acquire) & (@as(u64, 1) << @intCast(y & 63))) != 0;
        }

        fn updateBP(sk: *@This(), cur: usize) void {
            if (cur >= BP_HI) {
                sk.backpressure.store(true, .release);
            } else if (cur <= BP_LO) {
                sk.backpressure.store(false, .release);
            }
        }

        pub fn consumeAt(sk: *@This(), wi: usize, offset: usize, bytes_in: []const u8) void {
            const st_stride = sk.stride;
            const total = sk.h *| st_stride;
            if (offset >= total) return;
            var b = bytes_in[0..@min(bytes_in.len, total - offset)];
            _ = sk.received.fetchAdd(b.len, .monotonic);
            var off = offset;
            if (!sk.is_png and !sk.is_tiff and !sk.is_exact and sk.conv.fast == .rgb8) {
                const st = sk.state(wi) orelse return;
                while (b.len > 0) {
                    const at = off % sk.row_bytes;
                    const n = @min(sk.row_bytes - at, b.len);
                    sk.addSeg(st, off / sk.row_bytes, at, b[0..n]);
                    off += n;
                    b = b[n..];
                }
                return;
            }
            const st = sk.state(wi) orelse return;
            // Si cambiamos de trozo (salto en offset), volcar el estado del trozo anterior
            if (off != st.expect_off) {
                if (sk.is_png and st.have_prev) sk.publishTail(wi, st);
                if (st.part_len > 0) {
                    const py = st.part_y;
                    const pl = st.part_len;
                    st.part_len = 0;
                    sk.partial(wi, py, 0, st.part_buf[0..pl]);
                }
            }
            st.expect_off = off + b.len;
            const r0 = off % st_stride;
            if (r0 != 0) {
                const n = @min(st_stride - r0, b.len);
                const y = off / st_stride;
                if (st.part_len == r0 and st.part_y == y) {
                    @memcpy(st.part_buf[r0 .. r0 + n], b[0..n]);
                    st.part_len += n;
                    if (st.part_len == st_stride) {
                        st.part_len = 0;
                        sk.deliverStreamRow(wi, st, y, st.part_buf);
                    }
                } else {
                    if (st.part_len > 0) {
                        const py = st.part_y;
                        const pl = st.part_len;
                        st.part_len = 0;
                        sk.partial(wi, py, 0, st.part_buf[0..pl]);
                    }
                    sk.partial(wi, y, r0, b[0..n]);
                }
                off += n;
                b = b[n..];
            }
            const nfull = b.len / st_stride;
            if (nfull > 0) {
                const y0 = off / st_stride;
                if (sk.is_png or sk.is_tiff or sk.is_exact) {
                    for (0..nfull) |i| {
                        sk.deliverStreamRow(wi, st, y0 + i, b[i * st_stride ..][0..st_stride]);
                    }
                } else {
                    sk.rows(wi, y0, b[0 .. nfull * st_stride], nfull);
                }
            }
            const rest = b[nfull * st_stride ..];
            if (rest.len > 0) {
                if (st.part_len > 0) {
                    const py = st.part_y;
                    const pl = st.part_len;
                    st.part_len = 0;
                    sk.partial(wi, py, 0, st.part_buf[0..pl]);
                }
                st.part_y = off / st_stride + nfull;
                @memcpy(st.part_buf[0..rest.len], rest);
                st.part_len = rest.len;
            }
        }

        /// Llamado por pinflate al acabar cada trozo: publica inmediatamente cola y parcial local
        /// para que otro hilo (especialmente bajo contrapresión 100% Paeth) nunca quede bloqueado.
        pub fn endPiece(sk: *@This(), wi: usize) void {
            const st = &sk.workers[wi];
            if (!st.ready) return;
            if (sk.is_png and st.have_prev) sk.publishTail(wi, st);
            if (st.part_len > 0) {
                const py = st.part_y;
                const pl = st.part_len;
                st.part_len = 0;
                sk.partial(wi, py, 0, st.part_buf[0..pl]);
                if (sk.is_png and st.have_prev) sk.publishTail(wi, st);
            }
            st.expect_off = std.math.maxInt(usize);
        }

        fn initWorker(sk: *@This(), st: *Worker) !void {
            const local: []u32 = if (sk.is_exact) &.{} else try sk.gpa.alloc(u32, sk.w2 * 4);
            errdefer if (local.len > 0) sk.gpa.free(local);
            const local_f: []f64 = if (sk.is_exact) try sk.gpa.alloc(f64, sk.dw * 3) else &.{};
            errdefer if (local_f.len > 0) sk.gpa.free(local_f);
            const col: []u16 = if (sk.conv.fast == .rgb8) try sk.gpa.alloc(u16, sk.row_bytes) else &.{};
            errdefer if (col.len > 0) sk.gpa.free(col);
            const part_buf: []u8 = if (sk.is_png or sk.is_tiff or sk.is_exact or sk.conv.fast != .rgb8) try sk.gpa.alloc(u8, sk.stride) else &.{};
            errdefer if (part_buf.len > 0) sk.gpa.free(part_buf);
            const unfilt: []u8 = if (sk.is_png or sk.is_tiff) try sk.gpa.alloc(u8, sk.row_bytes) else &.{};
            errdefer if (unfilt.len > 0) sk.gpa.free(unfilt);
            const prev: []u8 = if (sk.is_png) try sk.gpa.alloc(u8, sk.row_bytes) else &.{};
            if (local.len > 0) @memset(local, 0);
            if (local_f.len > 0) @memset(local_f, 0);
            if (col.len > 0) @memset(col, 0);
            st.local = local;
            st.local_f = local_f;
            st.col = col;
            st.part_buf = part_buf;
            st.unfilt = unfilt;
            st.prev = prev;
            st.ready = true;
        }

        fn state(sk: *@This(), wi: usize) ?*Worker {
            if (sk.failed.load(.acquire)) return null;
            const st = &sk.workers[wi];
            if (!st.ready) {
                sk.initWorker(st) catch {
                    sk.failed.store(true, .release);
                    return null;
                };
            }
            return st;
        }

        /// Fila ya sin predictor: acumula en RGB8 o convierte en general.
        fn emitUnfiltered(sk: *@This(), wi: usize, st: *Worker, y: usize, row: []const u8) void {
            if (sk.is_exact) {
                const hf: f64 = @floatFromInt(sk.h);
                const ya = sk.ex_dev.ctm.d * (1.0 - @as(f64, @floatFromInt(y + 1)) / hf) + sk.ex_dev.ctm.f;
                const yb = sk.ex_dev.ctm.d * (1.0 - @as(f64, @floatFromInt(y)) / hf) + sk.ex_dev.ctm.f;
                const p0 = @min(ya, yb);
                const p1 = @max(ya, yb);
                const dev = sk.ex_dev.dev;
                if (p1 <= @as(f64, @floatFromInt(dev.y0)) or p0 >= @as(f64, @floatFromInt(dev.y1))) return;
                const dy0_i: i32 = @intFromFloat(@floor(p0));
                const corte: f64 = @floatFromInt(dy0_i + 1);
                if (p1 <= corte) {
                    if (dy0_i < dev.y0 or dy0_i >= dev.y1) return;
                    const oy: usize = @intCast(dy0_i - dev.y0);
                    if (st.any and oy != st.oy) sk.flushWorker(st);
                    st.oy = oy;
                    st.any = true;
                    if (st.nr == 257) {
                        exactReduceCol16(sk.xbins, st.local_f, st.col);
                        @memset(st.col, 0);
                        st.nr = 0;
                    }
                    addRow(st.col, row);
                    st.nr += 1;
                } else {
                    if (st.any) sk.flushWorker(st);
                    const span = p1 - p0;
                    const w0 = if (span > 0) (corte - p0) / span else 1.0;
                    const w1 = 1.0 - w0;
                    exactReduceRowU8(sk.xbins, st.local_f, row);
                    {
                        sk.mu.lock();
                        defer sk.mu.unlock();
                        if (dy0_i >= dev.y0 and dy0_i < dev.y1) {
                            const oy0: usize = @intCast(dy0_i - dev.y0);
                            const dst0 = sk.acc_f[oy0 * sk.dw * 3 ..][0 .. sk.dw * 3];
                            for (dst0, st.local_f) |*dv, lv| dv.* += lv * w0;
                        }
                        if (dy0_i + 1 >= dev.y0 and dy0_i + 1 < dev.y1) {
                            const oy1: usize = @intCast(dy0_i + 1 - dev.y0);
                            const dst1 = sk.acc_f[oy1 * sk.dw * 3 ..][0 .. sk.dw * 3];
                            for (dst1, st.local_f) |*dv, lv| dv.* += lv * w1;
                        }
                    }
                    @memset(st.local_f, 0);
                }
                return;
            }
            if (sk.conv.fast == .rgb8) {
                sk.addSeg(st, y, 0, row);
            } else {
                sk.rows(wi, y, row, 1);
            }
        }

        /// Entrega una fila completa del stream (con predictor si lo hay).
        fn deliverStreamRow(sk: *@This(), wi: usize, st: *Worker, y: usize, raw: []const u8) void {
            if (sk.is_tiff) {
                @memcpy(st.unfilt, raw);
                if (sk.pcolors < sk.row_bytes) unfilterTiffRow(st.unfilt, sk.pcolors);
                sk.emitUnfiltered(wi, st, y, st.unfilt);
                return;
            }
            if (!sk.is_png) {
                sk.emitUnfiltered(wi, st, y, raw);
                return;
            }
            const tag = raw[0];
            const cur = raw[1..];
            const is_independent = (tag == 0 or tag == 1 or tag > 4);
            if (is_independent) {
                sk.markReset(y);
                const contiguous = st.have_prev and st.prev_y + 1 == y;
                if (st.have_prev and !contiguous) sk.publishTail(wi, st);
                if (!contiguous and y > 0) {
                    sk.mu.lock();
                    if (sk.tails.fetchRemove(y - 1)) |kv| sk.putRowBuf(kv.value);
                    sk.mu.unlock();
                }
                if (tag == 0 or tag > 4) {
                    sk.emitUnfiltered(wi, st, y, cur);
                    @memcpy(st.prev, cur);
                } else {
                    unfilterPngRow(1, cur, st.prev, st.unfilt, sk.bpp);
                    sk.emitUnfiltered(wi, st, y, st.unfilt);
                    std.mem.swap([]u8, &st.prev, &st.unfilt);
                }
                st.have_prev = true;
                st.prev_y = y;
                return;
            }
            // tag in {2, 3, 4}: depende de la fila y-1
            if (y == 0) {
                @memset(st.prev, 0);
                unfilterPngRow(tag, cur, st.prev, st.unfilt, sk.bpp);
                sk.emitUnfiltered(wi, st, 0, st.unfilt);
                std.mem.swap([]u8, &st.prev, &st.unfilt);
                st.have_prev = true;
                st.prev_y = 0;
                return;
            }
            if (st.have_prev and st.prev_y + 1 == y) {
                unfilterPngRow(tag, cur, st.prev, st.unfilt, sk.bpp);
                sk.emitUnfiltered(wi, st, y, st.unfilt);
                std.mem.swap([]u8, &st.prev, &st.unfilt);
                st.prev_y = y;
                return;
            }
            // No tenemos y-1 en este hilo: publicar nuestra cola previa si había una
            if (st.have_prev) sk.publishTail(wi, st);
            // Comprobar si y-1 ya está en `tails`
            var got_prev: ?[]u8 = null;
            {
                sk.mu.lock();
                defer sk.mu.unlock();
                if (sk.tails.fetchRemove(y - 1)) |kv| {
                    got_prev = kv.value;
                } else {
                    // Guardar fila filtrada en pending_rows hasta que llegue y-1
                    const dup = sk.getRowBuf() orelse return;
                    @memcpy(dup[0..raw.len], raw);
                    const old = sk.pending_rows.fetchPut(sk.gpa, y, dup) catch {
                        sk.putRowBuf(dup);
                        sk.failed.store(true, .release);
                        return;
                    };
                    if (old) |kv| {
                        sk.putRowBuf(kv.value);
                    } else {
                        const cur_b = sk.pending_bytes.fetchAdd(dup.len, .acq_rel) + dup.len;
                        sk.updateBP(cur_b);
                    }
                    return;
                }
            }
            if (got_prev) |pb| {
                defer sk.putRowBufLock(pb);
                unfilterPngRow(tag, cur, pb[0..sk.row_bytes], st.unfilt, sk.bpp);
                sk.emitUnfiltered(wi, st, y, st.unfilt);
                std.mem.swap([]u8, &st.prev, &st.unfilt);
                st.have_prev = true;
                st.prev_y = y;
            }
        }

        /// Publica st.prev (fila st.prev_y) resolviendo cualquier cadena de pending_rows[y+1..]
        /// y guardando la cola final solo si la fila siguiente no es None/Sub.
        fn publishTail(sk: *@This(), wi: usize, st: *Worker) void {
            if (!st.have_prev) return;
            st.have_prev = false;
            var y = st.prev_y;
            while (y + 1 < sk.h) {
                var next_raw: ?[]u8 = null;
                {
                    sk.mu.lock();
                    defer sk.mu.unlock();
                    if (sk.pending_rows.fetchRemove(y + 1)) |kv| {
                        next_raw = kv.value;
                        const cur_b = sk.pending_bytes.fetchSub(kv.value.len, .acq_rel) - kv.value.len;
                        sk.updateBP(cur_b);
                    } else {
                        if (!sk.isReset(y + 1)) {
                            const dup = sk.getRowBuf() orelse return;
                            @memcpy(dup[0..sk.row_bytes], st.prev);
                            const old = sk.tails.fetchPut(sk.gpa, y, dup) catch {
                                sk.putRowBuf(dup);
                                sk.failed.store(true, .release);
                                return;
                            };
                            if (old) |kv| sk.putRowBuf(kv.value);
                        }
                        return;
                    }
                }
                if (next_raw) |nr| {
                    unfilterPngRow(nr[0], nr[1..sk.stride], st.prev, st.unfilt, sk.bpp);
                    sk.putRowBufLock(nr);
                    sk.emitUnfiltered(wi, st, y + 1, st.unfilt);
                    std.mem.swap([]u8, &st.prev, &st.unfilt);
                    y += 1;
                }
            }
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
                    const buf = sk.getRowBuf() orelse return;
                    sk.partials.append(sk.gpa, .{ .y = y, .buf = buf, .filled = 0 }) catch {
                        sk.putRowBuf(buf);
                        sk.failed.store(true, .release);
                        return;
                    };
                    idx = sk.partials.items.len - 1;
                }
                const pp = &sk.partials.items[idx.?];
                @memcpy(pp.buf[at .. at + bytes.len], bytes);
                pp.filled += bytes.len;
                if (pp.filled == sk.stride) {
                    done = pp.buf;
                    _ = sk.partials.swapRemove(idx.?);
                }
            }
            if (done) |buf| {
                defer sk.putRowBufLock(buf);
                const st = sk.state(wi) orelse return;
                sk.deliverStreamRow(wi, st, y, buf);
            }
        }

        /// Vuelca lo pendiente del hilo en el acumulador global.
        fn flushWorker(sk: *@This(), st: *Worker) void {
            if (!st.any) return;
            if (sk.is_exact) {
                if (st.nr > 0) {
                    exactReduceCol16(sk.xbins, st.local_f, st.col);
                    @memset(st.col, 0);
                    st.nr = 0;
                }
                {
                    sk.mu.lock();
                    defer sk.mu.unlock();
                    const dst = sk.acc_f[st.oy * sk.dw * 3 ..][0 .. sk.dw * 3];
                    for (dst, st.local_f) |*dv, lv| dv.* += lv;
                }
                @memset(st.local_f, 0);
                st.any = false;
                return;
            }
            if (st.nr > 0) {
                colsRgb8(st.local, st.col, sk.w, sk.fx);
                @memset(st.col, 0);
                st.nr = 0;
            }
            {
                sk.mu.lock();
                defer sk.mu.unlock();
                if (sk.acc16.len > 0) {
                    const dst = sk.acc16[st.oy * sk.w2 * 3 ..][0 .. sk.w2 * 3];
                    for (0..sk.w2) |ox| {
                        dst[ox * 3 + 0] +|= @intCast(@min(@as(u32, 65535), st.local[ox * 4 + 0]));
                        dst[ox * 3 + 1] +|= @intCast(@min(@as(u32, 65535), st.local[ox * 4 + 1]));
                        dst[ox * 3 + 2] +|= @intCast(@min(@as(u32, 65535), st.local[ox * 4 + 2]));
                    }
                } else {
                    const dst = sk.acc[st.oy * sk.w2 * 4 ..][0 .. sk.w2 * 4];
                    for (dst, st.local) |*dv, l| dv.* += l;
                }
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
                const step = if (sk.fx <= 4096) 4096 - (4096 % sk.fx) else 4096;
                var x: usize = 0;
                while (x < sk.w) {
                    const xe = @min(sk.w, x + step);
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
            gpa.free(wk.local_f);
            gpa.free(wk.prev);
            gpa.free(wk.unfilt);
            gpa.free(wk.part_buf);
        }
        gpa.free(workers);
    }
    const oy_bytes: []usize = if (is_exact) &.{} else try gpa.alloc(usize, h2);
    defer if (oy_bytes.len > 0) gpa.free(oy_bytes);
    if (oy_bytes.len > 0) @memset(oy_bytes, 0);
    const reset_bits: []std.atomic.Value(u64) = if (is_png) try gpa.alloc(std.atomic.Value(u64), (h + 63) / 64) else &.{};
    defer if (reset_bits.len > 0) gpa.free(reset_bits);
    for (reset_bits) |*rb| rb.* = .init(0);
    var sink = Sink{
        .gpa = gpa,
        .conv = &conv,
        .acc = acc,
        .acc16 = acc16,
        .acc_f = acc_f,
        .xbins = xbins,
        .ex_dev = ex_dev,
        .dw = dw,
        .is_exact = is_exact,
        .oy_bytes = oy_bytes,
        .w = w,
        .h = h,
        .fx = fx,
        .fy = fy,
        .w2 = w2,
        .row_bytes = row_bytes,
        .stride = stride,
        .is_png = is_png,
        .is_tiff = is_tiff,
        .bpp = bpp,
        .pcolors = pcolors,
        .workers = workers,
        .reset_bits = reset_bits,
    };
    defer sink.freeTmp();
    const start = inflate.skipZlibHeader(s.raw);
    const max_out = @min(@max(total_bytes *| 2, 64 << 20), 1 << 33);
    _ = pinflate.runUnorderedOpts(gpa, s.raw[start..], &sink, stride, .{
        .expect = total_bytes,
        .inflight_max = 48 << 20,
        .max_out = max_out,
        .release_input = doc.isMapped(s.raw),
        .backpressure = if (is_png) &sink.backpressure else null,
    }) catch |e| {
        if (e != error.TooBig or sink.received.load(.monotonic) < total_bytes) return e;
    };
    // Vaciar colas y filas parciales restantes de cada hilo (ya en un solo hilo)
    for (workers, 0..) |*wk, wi| {
        if (is_png and wk.have_prev) sink.publishTail(wi, wk);
        if (wk.part_len > 0) {
            const py = wk.part_y;
            const pl = wk.part_len;
            wk.part_len = 0;
            sink.partial(wi, py, 0, wk.part_buf[0..pl]);
        }
    }
    if (is_png) {
        for (workers, 0..) |*wk, wi| {
            if (wk.have_prev) sink.publishTail(wi, wk);
        }
        // Si quedara alguna fila en pending_rows (p. ej. por orden de cierre de parciales o flujo truncado),
        // resolver en orden creciente de y.
        if (sink.pending_rows.count() > 0) {
            const keys = try gpa.alloc(usize, sink.pending_rows.count());
            defer gpa.free(keys);
            var ki: usize = 0;
            var it = sink.pending_rows.keyIterator();
            while (it.next()) |k| : (ki += 1) keys[ki] = k.*;
            std.mem.sort(usize, keys, {}, std.sort.asc(usize));
            if (sink.state(0)) |st0| {
                for (keys) |ky| {
                    if (sink.pending_rows.fetchRemove(ky)) |kv| {
                        defer gpa.free(kv.value);
                        if (ky == 0) {
                            @memset(st0.prev, 0);
                        } else if (!st0.have_prev or st0.prev_y + 1 != ky) {
                            if (sink.tails.fetchRemove(ky - 1)) |tkv| {
                                @memcpy(st0.prev, tkv.value[0..row_bytes]);
                                gpa.free(tkv.value);
                            } else @memset(st0.prev, 0);
                        }
                        unfilterPngRow(kv.value[0], kv.value[1..stride], st0.prev, st0.unfilt, bpp);
                        sink.emitUnfiltered(0, st0, ky, st0.unfilt);
                        std.mem.swap([]u8, &st0.prev, &st0.unfilt);
                        st0.have_prev = true;
                        st0.prev_y = ky;
                    }
                }
            }
        }
    }
    for (workers) |*wk| sink.flushWorker(wk);
    sink.freeTmp();
    if (sink.failed.load(.acquire)) return error.OutOfMemory;
    if (is_exact) {
        if (sink.received.load(.monotonic) < total_bytes) return null;
        const out = try gpa.alloc(u8, dw * dh * 4);
        errdefer gpa.free(out);
        const inv_scale = (@abs(ex_dev.ctm.a) / @as(f64, @floatFromInt(w))) * (@abs(ex_dev.ctm.d) / @as(f64, @floatFromInt(h)));
        const ExFin = struct {
            acc_f: []const f64,
            xbins: []const ExactBin,
            cov_y: []const f64,
            out: []u8,
            dw: usize,
            inv_scale: f64,
            fn run(j: *const @This(), i: usize) void {
                const cy = j.cov_y[i];
                const a_row = j.acc_f[i * j.dw * 3 ..][0 .. j.dw * 3];
                const o_row = j.out[i * j.dw * 4 ..][0 .. j.dw * 4];
                for (0..j.dw) |x| {
                    const af = j.xbins[x].cov * cy;
                    const a8: u8 = @intFromFloat(std.math.clamp(af * 255.0 + 0.5, 0.0, 255.0));
                    const o = o_row[x * 4 ..][0..4];
                    if (a8 == 0) {
                        o.* = .{ 0, 0, 0, 0 };
                    } else {
                        inline for (0..3) |k| {
                            const v = a_row[x * 3 + k] * j.inv_scale;
                            const u: u8 = @intFromFloat(std.math.clamp(v + 0.5, 0.0, 255.0));
                            o[k] = @min(a8, u);
                        }
                        o[3] = a8;
                    }
                }
            }
        };
        const ex_fin = ExFin{ .acc_f = acc_f, .xbins = xbins, .cov_y = cov_y, .out = out, .dw = dw, .inv_scale = inv_scale };
        parallel.forEach(dh, &ex_fin, ExFin.run);
        return .{ .w = dw, .h = dh, .px = out, .opaque_all = false };
    }
    if (conv.fast == .rgb8 and acc.len > 0) {
        // alfa: 255 por píxel de las filas recibidas
        for (0..h2) |oy| {
            const nrows = oy_bytes[oy] / row_bytes;
            for (0..w2) |ox| {
                const cols = @min(fx, w - ox * fx);
                acc[(oy * w2 + ox) * 4 + 3] = @intCast(255 * cols * nrows);
            }
        }
    }
    // medias en paralelo por filas de salida
    const out = try gpa.alloc(u8, w2 * h2 * 4);
    errdefer gpa.free(out);
    const opaque_all = info.kind == .color and info.key == null and sink.received.load(.monotonic) >= total_bytes;
    const keep_rgb16 = opaque_all and acc16.len > 0 and (fx > 1 or fy > 1);
    const FinJob = struct {
        acc: []const u32,
        acc16: []u16,
        oy_bytes: []const usize,
        out: []u8,
        w: usize,
        h: usize,
        fx: usize,
        fy: usize,
        w2: usize,
        row_bytes: usize,
        keep_rgb16: bool,
        fn run(j: *const @This(), oy: usize) void {
            const rows_n = @min(j.fy, j.h - oy * j.fy);
            if (j.acc16.len > 0) {
                const nrows = j.oy_bytes[oy] / j.row_bytes;
                const full_alpha: u8 = if (nrows >= rows_n) 255 else @intCast(@min(255, (255 * nrows + rows_n / 2) / rows_n));
                const a_row = j.acc16[oy * j.w2 * 3 ..][0 .. j.w2 * 3];
                const o_row = j.out[oy * j.w2 * 4 ..][0 .. j.w2 * 4];
                const full_ox = j.w / j.fx;
                const nn_full: u32 = @intCast(j.fx * rows_n);
                const half_full = nn_full / 2;
                for (0..full_ox) |ox| {
                    const a = a_row[ox * 3 ..][0..3];
                    const o = o_row[ox * 4 ..][0..4];
                    inline for (0..3) |k| {
                        const s32: u32 = a[k];
                        o[k] = @intCast(@min(255, (s32 + half_full) / nn_full));
                        if (j.keep_rgb16) a[k] = @intCast(@min(65535, (s32 * 257 + half_full) / nn_full));
                    }
                    o[3] = full_alpha;
                }
                for (full_ox..j.w2) |ox| {
                    const cols = @min(j.fx, j.w - ox * j.fx);
                    const nn: u32 = @intCast(cols * rows_n);
                    const half = nn / 2;
                    const a = a_row[ox * 3 ..][0..3];
                    const o = o_row[ox * 4 ..][0..4];
                    inline for (0..3) |k| {
                        const s32: u32 = a[k];
                        o[k] = @intCast(@min(255, (s32 + half) / nn));
                        if (j.keep_rgb16) a[k] = @intCast(@min(65535, (s32 * 257 + half) / nn));
                    }
                    const alpha_sum: u32 = @intCast(255 * cols * nrows);
                    o[3] = @intCast(@min(255, (alpha_sum + half) / nn));
                }
            } else {
                const a_row = j.acc[oy * j.w2 * 4 ..][0 .. j.w2 * 4];
                const o_row = j.out[oy * j.w2 * 4 ..][0 .. j.w2 * 4];
                for (0..j.w2) |ox| {
                    const cols = @min(j.fx, j.w - ox * j.fx);
                    const nn: u32 = @intCast(cols * rows_n);
                    const half = nn / 2;
                    const a = a_row[ox * 4 ..][0..4];
                    const o = o_row[ox * 4 ..][0..4];
                    inline for (0..4) |k| o[k] = @intCast(@min(255, (a[k] + half) / nn));
                }
            }
        }
    };
    const fin = FinJob{
        .acc = acc,
        .acc16 = acc16,
        .oy_bytes = oy_bytes,
        .out = out,
        .w = w,
        .h = h,
        .fx = fx,
        .fy = fy,
        .w2 = w2,
        .row_bytes = row_bytes,
        .keep_rgb16 = keep_rgb16,
    };
    parallel.forEach(h2, &fin, FinJob.run);
    if (keep_rgb16) own_acc16 = false;
    return .{ .w = w2, .h = h2, .px = out, .rgb16 = if (keep_rgb16) acc16 else null, .opaque_all = opaque_all, .fw = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(fx)), .fh = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(fy)) };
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
const SRGB_ENC_N = 4096;
var srgb_enc_once = std.once(initSrgbEnc);
var srgb_enc_tab: [SRGB_ENC_N]u8 = undefined;
fn initSrgbEnc() void {
    for (&srgb_enc_tab, 0..) |*o, v| o.* = @intFromFloat(color.gamma(@as(f64, @floatFromInt(v)) / (SRGB_ENC_N - 1)) * 255 + 0.5);
}
inline fn srgbEnc() *const [SRGB_ENC_N]u8 {
    srgb_enc_once.call();
    return &srgb_enc_tab;
}

const CalTab = struct {
    const N = SRGB_ENC_N;
    col: [3][256]@Vector(4, f32), // lo que aporta cada componente a R, G y B lineales, en 0..N-1
    enc: *const [N]u8,

    fn create(gpa: Allocator, k: *const color.CalRGB) !*CalTab {
        const t = try gpa.create(CalTab);
        for (0..3) |i| for (&t.col[i], 0..) |*o, v| {
            const p = k.linearize(i, @as(f64, @floatFromInt(v)) / 255.0) * (N - 1);
            o.* = .{ @floatCast(k.m[i] * p), @floatCast(k.m[3 + i] * p), @floatCast(k.m[6 + i] * p), 0 };
        };
        t.enc = srgbEnc();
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
    enc: *const [N]u8,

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
        t.enc = srgbEnc();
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
    bpc1_lut: ?*[256][32]u8 = null, // 1 bit por píxel: 1 byte -> 8 píxeles RGBA8 (32 bytes)
    fast: enum { none, gray8, rgb8, cmyk8, cmyk8_inv, cal8, lab8 } = .none,
    cal: ?*CalTab = null, // CalRGB de 8 bits por componente
    lab: ?*LabTab = null, // Lab de 8 bits por componente
    maxv: f64,
    /// coste por píxel de funciones DeviceN/Separation caras y presupuesto compartido entre hilos
    tint_cost: i64 = 0,
    tint_budget: ?*std.atomic.Value(i64) = null,
    tint_cache_id: u64 = 0,

    const TINT_OPS_BUDGET: i64 = 100_000_000;
    var next_tint_cache_id = std.atomic.Value(u64).init(1);

    fn init(gpa: Allocator, info: *const Info) !Converter {
        var cv = Converter{ .info = info, .maxv = @floatFromInt((@as(u64, 1) << @intCast(info.bpc)) - 1) };
        errdefer cv.deinit(gpa);
        if (info.kind == .color) {
            if (info.cs) |cs| {
                if (cs.* == .sep) {
                    if (cs.sep.func) |fn_ptr| {
                        const cst = fn_ptr.cost();
                        if (cst >= 64) {
                            const b = try gpa.create(std.atomic.Value(i64));
                            b.* = std.atomic.Value(i64).init(TINT_OPS_BUDGET);
                            cv.tint_cost = @intCast(@min(cst, @as(usize, TINT_OPS_BUDGET)));
                            cv.tint_budget = b;
                            var cid = next_tint_cache_id.fetchAdd(1, .monotonic);
                            if (cid == 0) cid = next_tint_cache_id.fetchAdd(1, .monotonic);
                            cv.tint_cache_id = cid;
                        }
                    }
                }
            }
        }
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
                for (0..3) |k| lut[v * 3 + k] = if (std.math.isFinite(rgb[k])) @intFromFloat(std.math.clamp(rgb[k] * 255 + 0.5, 0, 255)) else 0;
            }
            cv.lut = lut;
        }
        // Tabla rápida 1-bit -> 8 píxeles RGBA8 (32 bytes por byte de entrada; p. ej. escaneos CCITT/JBIG2)
        if (info.bpc == 1 and info.nc == 1 and info.key == null and (info.kind == .stencil or cv.lut != null)) {
            const t1 = try gpa.create([256][32]u8);
            var p0: [4]u8 = undefined;
            var p1: [4]u8 = undefined;
            if (info.kind == .stencil) {
                const a0: u8 = if (info.decode[0] < info.decode[1]) 255 else 0;
                const a1: u8 = 255 - a0;
                p0 = .{ a0, a0, a0, a0 };
                p1 = .{ a1, a1, a1, a1 };
            } else if (info.kind == .alpha) {
                const l = cv.lut.?;
                p0 = .{ l[0], l[0], l[0], l[0] };
                p1 = .{ l[3], l[3], l[3], l[3] };
            } else {
                const l = cv.lut.?;
                p0 = .{ l[0], l[1], l[2], 255 };
                p1 = .{ l[3], l[4], l[5], 255 };
            }
            for (0..256) |bv| {
                const b: u8 = @intCast(bv);
                inline for (0..8) |bit| {
                    const px = if (((b >> @intCast(7 - bit)) & 1) != 0) p1 else p0;
                    t1[bv][bit * 4 ..][0..4].* = px;
                }
            }
            cv.bpc1_lut = t1;
        }
        return cv;
    }

    fn deinit(cv: *Converter, gpa: Allocator) void {
        if (cv.lut) |l| gpa.free(l);
        if (cv.bpc1_lut) |t1| gpa.destroy(t1);
        if (cv.cal) |t| gpa.destroy(t);
        if (cv.lab) |t| gpa.destroy(t);
        if (cv.tint_budget) |b| gpa.destroy(b);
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

    /// Evalúa una función de tinta cara con caché thread-local persistente entre filas (sin usar pila).
    noinline fn evalTintCached(cv: *const Converter, nc: usize, raw_s: []const u32, comps: []const f64) [3]u8 {
        const TintSlot = struct {
            cid: u64 = 0,
            key: u64 = 0,
            rgb: [3]u8 = .{ 0, 0, 0 },
            raw: [color.MAX_COMPS]u32 = undefined,
        };
        const S = struct {
            threadlocal var cache: [256]TintSlot = [_]TintSlot{.{}} ** 256;
        };
        var kh: u64 = 0xcbf29ce484222325;
        for (raw_s[0..nc]) |rv| kh = (kh ^ rv) *% 0x100000001b3;
        const slot_idx: usize = @intCast(kh & 255);
        const sl = &S.cache[slot_idx];
        if (sl.cid == cv.tint_cache_id and sl.key == kh and std.mem.eql(u32, sl.raw[0..nc], raw_s[0..nc])) {
            return sl.rgb;
        }
        var rgb: [3]f32 = undefined;
        const tb = cv.tint_budget.?;
        if (tb.load(.monotonic) <= 0 or tb.fetchSub(cv.tint_cost, .monotonic) <= 0) {
            var tsum: f64 = 0;
            for (comps[0..nc]) |cv_i| tsum += cv_i;
            const g: f32 = @floatCast(1.0 - std.math.clamp(tsum / @as(f64, @floatFromInt(@max(nc, 1))), 0.0, 1.0));
            rgb = .{ g, g, g };
        } else {
            rgb = cv.info.cs.?.toRGB(comps[0..nc]);
        }
        var rgb8: [3]u8 = undefined;
        for (0..3) |k| rgb8[k] = if (std.math.isFinite(rgb[k])) @intFromFloat(std.math.clamp(rgb[k] * 255 + 0.5, 0, 255)) else 0;
        sl.cid = cv.tint_cache_id;
        sl.key = kh;
        sl.rgb = rgb8;
        @memcpy(sl.raw[0..nc], raw_s[0..nc]);
        return rgb8;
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
        if (cv.lut) |l| if (info.kind == .color and info.bpc == 8 and info.key == null) {
            for (xa..xb) |x| {
                const v: usize = row[x];
                out[(x - xa) * 4 ..][0..4].* = .{ l[v * 3], l[v * 3 + 1], l[v * 3 + 2], 255 };
            }
            return;
        };
        if (cv.bpc1_lut) |t1| {
            var x = xa;
            while (x < xb and (x & 7) != 0) : (x += 1) {
                const b = row[x >> 3];
                const bit = x & 7;
                out[(x - xa) * 4 ..][0..4].* = t1[b][bit * 4 ..][0..4].*;
            }
            while (x + 8 <= xb) : (x += 8) {
                out[(x - xa) * 4 ..][0..32].* = t1[row[x >> 3]];
            }
            while (x < xb) : (x += 1) {
                const b = row[x >> 3];
                const bit = x & 7;
                out[(x - xa) * 4 ..][0..4].* = t1[b][bit * 4 ..][0..4].*;
            }
            return;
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
                var raw_s: [color.MAX_COMPS]u32 = undefined;
                var prev_raw: [color.MAX_COMPS]u32 = undefined;
                var prev_rgb: [3]u8 = .{ 0, 0, 0 };
                var have_prev = false;
                for (xa..xb) |x| {
                    var masked = info.key != null;
                    var rgb8: [3]u8 = undefined;
                    if (cv.lut) |l| {
                        const v = sample(row, x, info.bpc);
                        if (info.key) |k| masked = @as(i64, v) >= k[0] and @as(i64, v) <= k[1];
                        rgb8 = .{ l[v * 3], l[v * 3 + 1], l[v * 3 + 2] };
                    } else {
                        var same = have_prev;
                        for (0..nc) |k| {
                            const v = sample(row, x * nc + k, info.bpc);
                            raw_s[k] = v;
                            if (same and v != prev_raw[k]) same = false;
                            if (info.key) |kk| {
                                if (!(@as(i64, v) >= kk[2 * k] and @as(i64, v) <= kk[2 * k + 1])) masked = false;
                            }
                            comps[k] = info.decode[2 * k] + @as(f64, @floatFromInt(v)) * (info.decode[2 * k + 1] - info.decode[2 * k]) / cv.maxv;
                        }
                        if (same) {
                            rgb8 = prev_rgb;
                        } else {
                            if (cv.tint_budget != null) {
                                rgb8 = cv.evalTintCached(nc, raw_s[0..nc], comps[0..nc]);
                            } else {
                                const rgb = info.cs.?.toRGB(comps[0..nc]);
                                for (0..3) |k| rgb8[k] = if (std.math.isFinite(rgb[k])) @intFromFloat(std.math.clamp(rgb[k] * 255 + 0.5, 0, 255)) else 0;
                            }
                            @memcpy(prev_raw[0..nc], raw_s[0..nc]);
                            prev_rgb = rgb8;
                            have_prev = true;
                        }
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
        if (img.rgb16) |p16| {
            var rows16: [10][]const u16 = undefined;
            var wts: [10]f32 = undefined;
            var n: usize = 0;
            var y: usize = @intFromFloat(@min(ys[0], @ceil(hf) - 1));
            const y1: usize = @min(img.h, @as(usize, @intFromFloat(@ceil(ys[1]))));
            const inv_yh: f64 = 1.0 / ((ys[1] - ys[0]) * 65535.0);
            while (n < rows16.len and y < y1) : (y += 1) {
                const fy: f64 = @floatFromInt(y);
                rows16[n] = p16[y * img.w * 3 ..][0 .. img.w * 3];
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
                const xi1: usize = @min(img.w, @as(usize, @intFromFloat(@ceil(xs[1]))));
                var sum = [3]f32{ 0, 0, 0 };
                for (xi0..xi1) |x| {
                    var wx: f32 = 1.0;
                    if (x == xi0 or x + 1 == xi1) {
                        const fx: f64 = @floatFromInt(x);
                        wx = @floatCast(@min(xs[1], fx + 1.0) - @max(xs[0], fx));
                    }
                    var col_v = [3]f32{ 0, 0, 0 };
                    for (rows16[0..n], wts[0..n]) |r, wy| {
                        const q = r[x * 3 ..][0..3];
                        col_v[0] += @as(f32, @floatFromInt(q[0])) * wy;
                        col_v[1] += @as(f32, @floatFromInt(q[1])) * wy;
                        col_v[2] += @as(f32, @floatFromInt(q[2])) * wy;
                    }
                    sum[0] += col_v[0] * wx;
                    sum[1] += col_v[1] * wx;
                    sum[2] += col_v[2] * wx;
                }
                const inv_xw: f32 = @floatCast(1.0 / (xs[1] - xs[0]));
                o.* = .{
                    @min(sum[0] * inv_xw, 1.0),
                    @min(sum[1] * inv_xw, 1.0),
                    @min(sum[2] * inv_xw, 1.0),
                    1.0,
                };
            }
            return;
        }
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
    if (img.rgb16) |p16| {
        var sum = [3]f32{ 0, 0, 0 };
        while (y < y1) : (y += 1) {
            const fy: f64 = @floatFromInt(y);
            const wy: f32 = @floatCast(@min(ys[1], fy + 1) - @max(ys[0], fy));
            const row = p16[(y * img.w + x0) * 3 ..][0 .. (x1 - x0) * 3];
            var line = [3]f32{ 0, 0, 0 };
            for (0..x1 - x0) |i| {
                var wx: f32 = 1;
                if (i == 0 or i + 1 == x1 - x0) {
                    const fx: f64 = @floatFromInt(x0 + i);
                    wx = @floatCast(@min(xs[1], fx + 1) - @max(xs[0], fx));
                }
                const q = row[i * 3 ..][0..3];
                line[0] += @as(f32, @floatFromInt(q[0])) * wx;
                line[1] += @as(f32, @floatFromInt(q[1])) * wx;
                line[2] += @as(f32, @floatFromInt(q[2])) * wx;
            }
            sum[0] += line[0] * wy;
            sum[1] += line[1] * wy;
            sum[2] += line[2] * wy;
        }
        const a: f32 = @floatCast((xs[1] - xs[0]) * (ys[1] - ys[0]) * 65535.0);
        return .{ @min(sum[0] / a, 1.0), @min(sum[1] / a, 1.0), @min(sum[2] / a, 1.0), 1.0 };
    }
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

test "unfilterPngRow SIMD/registros igual a escalar en todos los filtros y bpp" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rnd = prng.random();
    for ([_]usize{ 1, 2, 3, 4, 6 }) |bpp| {
        for ([_]usize{ 1, 3, 4, 7, 35, 100 }) |rb| {
            var cur: [100]u8 = undefined;
            var prev: [100]u8 = undefined;
            var got: [100]u8 = undefined;
            var want: [100]u8 = undefined;
            rnd.bytes(cur[0..rb]);
            rnd.bytes(prev[0..rb]);
            for ([_]u8{ 0, 1, 2, 3, 4, 9 }) |tag| {
                // referencia escalar
                for (0..rb) |i| {
                    const a: u8 = if (i >= bpp) want[i - bpp] else 0;
                    const b: u8 = prev[i];
                    const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
                    const pred: u8 = switch (tag) {
                        0 => 0,
                        1 => a,
                        2 => b,
                        3 => @truncate((@as(u16, a) + @as(u16, b)) >> 1),
                        4 => @truncate(paeth(a, b, c)),
                        else => 0,
                    };
                    want[i] = cur[i] +% pred;
                }
                unfilterPngRow(tag, cur[0..rb], prev[0..rb], got[0..rb], bpp);
                try std.testing.expectEqualSlices(u8, want[0..rb], got[0..rb]);
            }
        }
    }
}

test "unfilterTiffRow con colors == 0 no falla" {
    var row = [_]u8{ 10, 20, 30, 40 };
    unfilterTiffRow(&row, 0);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, &row);
}

test "blitImageDirect coincide con ImgShader dentro de +/-1 en todos los canales" {
    const gpa = std.testing.allocator;
    var src_px: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| {
        src_px[i * 4 + 0] = @intCast((i * 37) & 255);
        src_px[i * 4 + 1] = @intCast((i * 73 + 19) & 255);
        src_px[i * 4 + 2] = @intCast((i * 113 + 5) & 255);
        src_px[i * 4 + 3] = 255;
    }
    const img = Reduced{ .w = 4, .h = 4, .px = &src_px };
    const rect = IRect{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 };
    const ctm = Matrix{ .a = 12.6, .b = 0, .c = 0, .d = -11.4, .e = 1.3, .f = 13.7 };
    const inv = ctm.invert().?;
    const dr = ctm.transformRect(.{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 });
    const dev = IRect.fromRect(dr).intersect(rect);
    for ([_]bool{ false, true }) |smooth| {
        var pa = try canvas.Pixmap.init(gpa, rect);
        defer pa.deinit(gpa);
        var pb = try canvas.Pixmap.init(gpa, rect);
        defer pb.deinit(gpa);
        pa.fill(.{ 255, 255, 255, 255 });
        pb.fill(.{ 255, 255, 255, 255 });
        blitImageDirect(&pa, &img, inv, dr, dev, smooth);
        const sh = ImgShader{ .img = &img, .alpha = null, .inv = inv, .smooth = smooth, .stencil = null };
        var p = geom.Path{};
        defer p.deinit(gpa);
        try p.rect(gpa, 0, 0, 1, 1);
        var edges = raster.Edges{};
        defer edges.deinit(gpa);
        try raster.flattenPath(gpa, &p, ctm, &edges);
        const sink = canvas.FillSink{ .dst = &pb, .paint = .{ .shader = sh.shader() }, .alpha = 1.0 };
        try raster.fill(gpa, &edges, .nonzero, .normal, rect, &sink);
        for (pa.data, pb.data) |a, b| {
            const diff = if (a >= b) a - b else b - a;
            try std.testing.expect(diff <= 2);
        }
    }
}

test "Cache libera rgb16 al desalojar y detecta repetición 1-bit" {
    const gpa = std.testing.allocator;
    var cache = Cache{};
    defer cache.deinit(gpa);
    try std.testing.expect(!cache.markOrSeen1Bit(gpa, 42));
    try std.testing.expect(cache.markOrSeen1Bit(gpa, 42));
    try std.testing.expect(!cache.markOrSeen1Bit(gpa, 43));
    // Comprobar que 20 XObjects distintos en round-robin no evaden seen_1bit
    for (100..120) |id| try std.testing.expect(!cache.markOrSeen1Bit(gpa, @intCast(id)));
    for (100..120) |id| try std.testing.expect(cache.markOrSeen1Bit(gpa, @intCast(id)));

    const px = try gpa.alloc(u8, 64);
    const rgb16 = try gpa.alloc(u16, 48);
    const key = Cache.Key{ .num = 7, .kind = .color, .cs = 0, .fx = 2, .fy = 2, .dhash = 1 };
    const img = Reduced{ .w = 4, .h = 4, .px = px, .rgb16 = rgb16, .shared = true, .cache_key = key };
    try std.testing.expect(cache.evictFor(gpa, px.len + rgb16.len * 2, null));
    try cache.map.put(gpa, key, .{ .img = img, .w = 4, .h = 4, .last_used = 1, .pins = 0 });
    cache.bytes +|= Cache.entryBytes(&img);
    cache.clear(gpa);
    try std.testing.expectEqual(@as(usize, 0), cache.bytes);
}
