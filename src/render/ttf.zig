//! TrueType: tablas cmap, hmtx, loca/glyf (con glifos compuestos) y post.
const std = @import("std");
const geom = @import("geom.zig");
const ttvm = @import("ttvm.zig");
const Path = geom.Path;
const Allocator = std.mem.Allocator;

pub const Font = struct {
    data: []const u8,
    units: f64 = 1000,
    units_raw: u16 = 1000,
    num_glyphs: u32 = 0,
    loca_long: bool = false,
    loca: []const u8 = &.{},
    glyf: []const u8 = &.{},
    hmtx: []const u8 = &.{},
    num_hmetrics: u32 = 0,
    cmap: []const u8 = &.{},
    post: []const u8 = &.{},
    fpgm: []const u8 = &.{},
    prep: []const u8 = &.{},
    cvt: []const u8 = &.{},
    name_tab: []const u8 = &.{},
    max_fdefs: u32 = 0,
    max_storage: u32 = 0,
    tricky: bool = false,
    // subtablas de cmap elegidas (desplazamientos dentro de cmap)
    cmap_31: ?usize = null, // Unicode BMP (3,1) o (0,x)
    cmap_310: ?usize = null, // Unicode completo (3,10)
    cmap_30: ?usize = null, // símbolo (3,0)
    cmap_10: ?usize = null, // Mac Roman (1,0)

    pub fn parse(data: []const u8) !Font {
        return parseStyle(data, 0);
    }

    /// `style`: negrita (1) y cursiva (2), para elegir la cara de una colección.
    pub fn parseStyle(data: []const u8, style: u2) !Font {
        var f = Font{ .data = data };
        if (data.len < 12) return error.Bad;
        var base: usize = 0;
        // colección: la cara de ese estilo o, si no está, la primera
        if (std.mem.eql(u8, data[0..4], "ttcf")) {
            if (data.len < 16) return error.Bad;
            base = rd32(data, 12);
            for (0..@min(rd32(data, 8), 64)) |k| {
                const b: usize = rd32(data, 12 + 4 * k);
                if (b != 0 and faceStyle(data, b) == style) {
                    base = b;
                    break;
                }
            }
        }
        const ntables = rd16(data, base + 4);
        var i: usize = 0;
        while (i < ntables) : (i += 1) {
            const rec = base + 12 + i * 16;
            if (rec + 16 > data.len) break;
            const tag = data[rec .. rec + 4];
            const off: usize = rd32(data, rec + 8);
            const len: usize = rd32(data, rec + 12);
            if (off > data.len) continue;
            const t = data[off .. off + @min(data.len - off, len)];
            if (std.mem.eql(u8, tag, "head")) {
                if (t.len >= 54) {
                    // sin unidades por em la tabla no está donde dice el directorio (o está rota):
                    // la fuente no sirve y quien llama busca otra
                    if (rd16(t, 18) == 0) return error.Bad;
                    f.units_raw = @max(16, rd16(t, 18));
                    f.units = @floatFromInt(f.units_raw);
                    f.loca_long = rd16(t, 50) != 0;
                }
            } else if (std.mem.eql(u8, tag, "maxp")) {
                if (t.len >= 6) f.num_glyphs = rd16(t, 4);
                if (t.len >= 22) {
                    f.max_storage = rd16(t, 18);
                    f.max_fdefs = rd16(t, 20);
                }
            } else if (std.mem.eql(u8, tag, "loca")) {
                f.loca = t;
            } else if (std.mem.eql(u8, tag, "glyf")) {
                f.glyf = t;
            } else if (std.mem.eql(u8, tag, "hmtx")) {
                f.hmtx = t;
            } else if (std.mem.eql(u8, tag, "hhea")) {
                if (t.len >= 36) f.num_hmetrics = rd16(t, 34);
            } else if (std.mem.eql(u8, tag, "cmap")) {
                f.cmap = t;
            } else if (std.mem.eql(u8, tag, "post")) {
                f.post = t;
            } else if (std.mem.eql(u8, tag, "fpgm")) {
                f.fpgm = t;
            } else if (std.mem.eql(u8, tag, "prep")) {
                f.prep = t;
            } else if (std.mem.eql(u8, tag, "cvt ")) {
                f.cvt = t;
            } else if (std.mem.eql(u8, tag, "name")) {
                f.name_tab = t;
            }
        }
        // (algunas dicen loca larga y la llevan corta)
        const nl = @as(usize, f.num_glyphs) + 1;
        if (f.loca_long and f.num_glyphs > 1 and f.loca.len <= nl * 2 + 3 and f.loca.len >= nl * 2) f.loca_long = false;
        f.tricky = f.fpgm.len > 0 and ttvm.isTrickyName(f.name_tab);
        f.pickCmaps();
        return f;
    }

    /// Bits de negrita y cursiva de la tabla head de una cara.
    fn faceStyle(data: []const u8, base: usize) ?u2 {
        for (0..rd16(data, base + 4)) |i| {
            const rec = base + 12 + i * 16;
            if (rec + 16 > data.len) break;
            if (std.mem.eql(u8, data[rec..][0..4], "head")) return @truncate(rd16(data, @as(usize, rd32(data, rec + 8)) + 44));
        }
        return null;
    }

    fn pickCmaps(f: *Font) void {
        const c = f.cmap;
        if (c.len < 4) return;
        const n = rd16(c, 2);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const rec = 4 + i * 8;
            if (rec + 8 > c.len) break;
            const pid = rd16(c, rec);
            const eid = rd16(c, rec + 2);
            const off: usize = rd32(c, rec + 4);
            if (off + 4 > c.len) continue;
            const fmt = rd16(c, off);
            if (fmt != 0 and fmt != 4 and fmt != 6 and fmt != 12) continue;
            if ((pid == 3 and eid == 10) or (pid == 0 and (eid == 4 or eid == 6) and f.cmap_310 == null)) f.cmap_310 = off;
            if ((pid == 3 and eid == 1) or (pid == 0 and eid != 4 and eid != 6 and f.cmap_31 == null)) f.cmap_31 = off;
            if (pid == 0 and f.cmap_31 == null) f.cmap_31 = off;
            if (pid == 3 and eid == 0) f.cmap_30 = off;
            if (pid == 1 and eid == 0) f.cmap_10 = off;
        }
    }

    /// Glifo para un código en la subtabla de cmap que empieza en `off`.
    pub fn lookup(f: *const Font, off_opt: ?usize, code: u32) u32 {
        const off = off_opt orelse return 0;
        const c = f.cmap;
        const fmt = rd16(c, off);
        switch (fmt) {
            0 => {
                if (code < 256 and off + 6 + code < c.len) return c[off + 6 + code];
                return 0;
            },
            4 => {
                if (code > 0xFFFF) return 0;
                const segx2: usize = rd16(c, off + 6);
                const ends = off + 14;
                const starts = ends + segx2 + 2;
                const deltas = starts + segx2;
                const ranges = deltas + segx2;
                if (ranges + segx2 > c.len) return 0;
                // búsqueda binaria del primer segmento con end >= code
                var lo: usize = 0;
                var hi: usize = segx2 / 2;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    if (rd16(c, ends + mid * 2) < code) lo = mid + 1 else hi = mid;
                }
                if (lo >= segx2 / 2) return 0;
                const seg = lo;
                const start = rd16(c, starts + seg * 2);
                if (code < start) return 0;
                const delta = rd16(c, deltas + seg * 2);
                const ro: usize = rd16(c, ranges + seg * 2);
                if (ro == 0) return (code + delta) & 0xFFFF;
                const gaddr = ranges + seg * 2 + ro + (code - start) * 2;
                if (gaddr + 2 > c.len) return 0;
                const g = rd16(c, gaddr);
                if (g == 0) return 0;
                return g +% delta;
            },
            6 => {
                const first: u32 = rd16(c, off + 6);
                const cnt: u32 = rd16(c, off + 8);
                if (code < first or code >= first + cnt) return 0;
                const a = off + 10 + (code - first) * 2;
                if (a + 2 > c.len) return 0;
                return rd16(c, a);
            },
            12 => {
                const ngroups: usize = rd32(c, off + 12);
                var lo: usize = 0;
                var hi: usize = ngroups;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const g = off + 16 + mid * 12;
                    if (g + 12 > c.len) return 0;
                    const sc = rd32(c, g);
                    const ec = rd32(c, g + 4);
                    if (code < sc) {
                        hi = mid;
                    } else if (code > ec) {
                        lo = mid + 1;
                    } else return rd32(c, g + 8) +% (code - sc);
                }
                return 0;
            },
            else => return 0,
        }
    }

    pub fn glyphForUnicode(f: *const Font, u: u32) u32 {
        if (f.cmap_310) |o| {
            const g = f.lookup(o, u);
            if (g != 0) return g;
        }
        return f.lookup(f.cmap_31, u);
    }

    /// Avance horizontal en milésimas de em.
    pub fn advance(f: *const Font, gid: u32) f64 {
        if (f.num_hmetrics == 0 or f.hmtx.len < 4) return 0;
        const i = @min(gid, f.num_hmetrics - 1);
        if (i * 4 + 2 > f.hmtx.len) return 0;
        return @as(f64, @floatFromInt(rd16(f.hmtx, i * 4))) * 1000 / f.units;
    }

    fn glyphRange(f: *const Font, gid: u32) ?[]const u8 {
        if (gid >= f.num_glyphs and f.num_glyphs != 0) return null;
        var a: usize = undefined;
        var b: usize = undefined;
        const i: usize = gid;
        const n: usize = if (f.loca_long) 4 else 2; // bytes por entrada
        if ((i + 1) * n > f.loca.len) return null;
        const last = (i + 2) * n > f.loca.len; // falta la entrada final
        if (f.loca_long) {
            a = rd32(f.loca, i * 4);
            b = if (last) f.glyf.len else rd32(f.loca, i * 4 + 4);
        } else {
            a = @as(usize, rd16(f.loca, i * 2)) * 2;
            b = if (last) f.glyf.len else @as(usize, rd16(f.loca, i * 2 + 2)) * 2;
        }
        if (a == b or a >= f.glyf.len) return null;
        // Glifos guardados en otro orden (loca que retrocede) o final fuera de la tabla: el glifo
        // se delimita solo, así que basta con su principio.
        if (b < a or b > f.glyf.len) b = f.glyf.len;
        return f.glyf[a..b];
    }

    /// Añade el contorno del glifo a `p`, escalado a 1/1000 de em (espacio de glifo PDF) y
    /// transformado por m (en esas unidades).
    pub fn outline(f: *const Font, gpa: Allocator, gid: u32, p: *Path, m: [6]f64, depth: u32) Allocator.Error!void {
        var left: u32 = 256;
        return f.outlinePart(gpa, gid, p, m, depth, &left);
    }

    fn hmetricsRaw(f: *const Font, gid: u32) struct { adv: i32, lsb: i32 } {
        if (f.num_hmetrics == 0 or f.hmtx.len < 4) return .{ .adv = @intCast(f.units_raw), .lsb = 0 };
        const g_u: usize = gid;
        const nh_u: usize = f.num_hmetrics;
        if (g_u < nh_u and g_u *| 4 +| 4 <= f.hmtx.len) {
            return .{
                .adv = rd16(f.hmtx, g_u * 4),
                .lsb = @as(i16, @bitCast(rd16(f.hmtx, g_u * 4 + 2))),
            };
        }
        const adv: i32 = rd16(f.hmtx, (nh_u - 1) * 4);
        const lsb_off = nh_u *| 4 +| (g_u -| nh_u) *| 2;
        const lsb: i32 = if (lsb_off +| 2 <= f.hmtx.len) @as(i16, @bitCast(rd16(f.hmtx, lsb_off))) else 0;
        return .{ .adv = adv, .lsb = lsb };
    }

    /// Contorno ejecutando bytecode TrueType (`ttvm.Program`) para fuentes CJK «tricky».
    pub fn outlineHinted(f: *const Font, gpa: Allocator, gid: u32, p: *Path, m: [6]f64, prog: *const ttvm.Program) Allocator.Error!void {
        const g = f.glyphRange(gid) orelse return;
        if (g.len < 10) return;
        const nc: i16 = @bitCast(rd16(g, 0));
        const xmin: i32 = @as(i16, @bitCast(rd16(g, 2)));
        var pts: std.ArrayList([2]i32) = .empty;
        defer pts.deinit(gpa);
        var on_c: std.ArrayList(bool) = .empty;
        defer on_c.deinit(gpa);
        var ends: std.ArrayList(u16) = .empty;
        defer ends.deinit(gpa);
        var instr: []const u8 = &.{};
        if (nc >= 0) {
            const ncont: usize = @intCast(nc);
            if (ncont == 0 or 10 + ncont * 2 + 2 > g.len) return;
            const ilen: usize = rd16(g, 10 + ncont * 2);
            if (ilen == 0) return f.outline(gpa, gid, p, m, 0);
            if (12 + ncont * 2 + ilen <= g.len) instr = g[12 + ncont * 2 ..][0..ilen];
            var left: u32 = 256;
            try f.collectRawPoints(gpa, gid, .{ 1, 0, 0, 1, 0, 0 }, 0, &left, &pts, &on_c, &ends);
        } else {
            // Compuesto: recorrer componentes para hallar sus instrucciones y recolectar puntos
            var pos: usize = 10;
            var has_instr = false;
            while (pos + 4 <= g.len) {
                const fl = rd16(g, pos);
                pos += 4;
                pos += if (fl & 1 != 0) @as(usize, 4) else 2;
                if (fl & 8 != 0) {
                    pos += 2;
                } else if (fl & 0x40 != 0) {
                    pos += 4;
                } else if (fl & 0x80 != 0) {
                    pos += 8;
                }
                if (fl & 0x100 != 0) has_instr = true;
                if (fl & 0x20 == 0) break;
            }
            if (!has_instr or pos + 2 > g.len) return f.outline(gpa, gid, p, m, 0);
            const ilen: usize = rd16(g, pos);
            if (ilen == 0 or pos + 2 + ilen > g.len) return f.outline(gpa, gid, p, m, 0);
            instr = g[pos + 2 ..][0..ilen];
            var left: u32 = 256;
            try f.collectRawPoints(gpa, gid, .{ 1, 0, 0, 1, 0, 0 }, 0, &left, &pts, &on_c, &ends);
        }
        if (pts.items.len == 0 or ends.items.len == 0) return;
        const hm = f.hmetricsRaw(gid);
        try prog.runGlyph(gpa, instr, pts.items, on_c.items, ends.items, xmin, hm.adv, hm.lsb);
        // Convertir F26.6 -> 1/1000 em y emitir contornos
        const s = 1000.0 / (f.units * 64.0);
        const xs = try gpa.alloc(f64, pts.items.len);
        defer gpa.free(xs);
        const ys = try gpa.alloc(f64, pts.items.len);
        defer gpa.free(ys);
        const fls = try gpa.alloc(u8, pts.items.len);
        defer gpa.free(fls);
        for (pts.items, on_c.items, 0..) |pt, oc, i| {
            xs[i] = @floatFromInt(pt[0]);
            ys[i] = @floatFromInt(pt[1]);
            fls[i] = if (oc) 1 else 0;
        }
        var start: usize = 0;
        for (ends.items) |ep| {
            const end: usize = @as(usize, ep) + 1;
            if (end > pts.items.len or end <= start) {
                start = end;
                continue;
            }
            try emitContour(gpa, p, fls[start..end], xs[start..end], ys[start..end], m, s);
            start = end;
        }
    }

    fn collectRawPoints(
        f: *const Font,
        gpa: Allocator,
        gid: u32,
        cm_in: [6]f64,
        depth: u32,
        left: *u32,
        pts: *std.ArrayList([2]i32),
        on_c: *std.ArrayList(bool),
        ends: *std.ArrayList(u16),
    ) Allocator.Error!void {
        if (depth > 8 or left.* == 0 or pts.items.len > 4000) return;
        left.* -= 1;
        const g = f.glyphRange(gid) orelse return;
        if (g.len < 10) return;
        const nc: i16 = @bitCast(rd16(g, 0));
        if (nc >= 0) {
            const ncont: usize = @intCast(nc);
            if (ncont == 0 or 10 + ncont * 2 + 2 > g.len) return;
            const npts: usize = @as(usize, rd16(g, 10 + (ncont - 1) * 2)) + 1;
            const ilen: usize = rd16(g, 10 + ncont * 2);
            var pos: usize = 12 + ncont * 2 + ilen;
            if (npts > 4000 or pts.items.len + npts > 4092) return;
            const flags = try gpa.alloc(u8, npts);
            defer gpa.free(flags);
            const xs = try gpa.alloc(i32, npts);
            defer gpa.free(xs);
            const ys = try gpa.alloc(i32, npts);
            defer gpa.free(ys);
            var i: usize = 0;
            while (i < npts) {
                if (pos >= g.len) return;
                const fl = g[pos];
                pos += 1;
                flags[i] = fl;
                i += 1;
                if (fl & 8 != 0) {
                    if (pos >= g.len) return;
                    var rep = g[pos];
                    pos += 1;
                    while (rep > 0 and i < npts) : (rep -= 1) {
                        flags[i] = fl;
                        i += 1;
                    }
                }
            }
            var v: i32 = 0;
            for (0..npts) |k| {
                const fl = flags[k];
                if (fl & 2 != 0) {
                    if (pos >= g.len) return;
                    const d: i32 = g[pos];
                    pos += 1;
                    v += if (fl & 16 != 0) d else -d;
                } else if (fl & 16 == 0) {
                    if (pos + 2 > g.len) return;
                    v += @as(i16, @bitCast(rd16(g, pos)));
                    pos += 2;
                }
                if (v != @as(i16, @truncate(v))) return;
                xs[k] = v;
            }
            v = 0;
            for (0..npts) |k| {
                const fl = flags[k];
                if (fl & 4 != 0) {
                    if (pos >= g.len) return;
                    const d: i32 = g[pos];
                    pos += 1;
                    v += if (fl & 32 != 0) d else -d;
                } else if (fl & 32 == 0) {
                    if (pos + 2 > g.len) return;
                    v += @as(i16, @bitCast(rd16(g, pos)));
                    pos += 2;
                }
                if (v != @as(i16, @truncate(v))) return;
                ys[k] = v;
            }
            const base_pt: usize = pts.items.len;
            for (0..npts) |k| {
                const xf: f64 = @floatFromInt(xs[k]);
                const yf: f64 = @floatFromInt(ys[k]);
                const rxf = @round(cm_in[0] * xf + cm_in[2] * yf + cm_in[4]);
                const ryf = @round(cm_in[1] * xf + cm_in[3] * yf + cm_in[5]);
                const tx: i32 = if (std.math.isFinite(rxf)) @intFromFloat(std.math.clamp(rxf, -1_000_000.0, 1_000_000.0)) else 0;
                const ty: i32 = if (std.math.isFinite(ryf)) @intFromFloat(std.math.clamp(ryf, -1_000_000.0, 1_000_000.0)) else 0;
                try pts.append(gpa, .{ tx, ty });
                try on_c.append(gpa, (flags[k] & 1) != 0);
            }
            var prev_ep: ?usize = if (ends.items.len > 0) ends.items[ends.items.len - 1] else null;
            for (0..ncont) |ci| {
                const ep: usize = base_pt + @as(usize, rd16(g, 10 + ci * 2));
                if (ep >= pts.items.len or ep > std.math.maxInt(u16)) break;
                if (prev_ep) |pe| if (ep <= pe) continue;
                try ends.append(gpa, @intCast(ep));
                prev_ep = ep;
            }
            return;
        }
        const comp_base: usize = pts.items.len;
        var pos: usize = 10;
        while (pos + 4 <= g.len) {
            const fl = rd16(g, pos);
            const sub = rd16(g, pos + 2);
            pos += 4;
            var arg1_u: u16 = 0;
            var arg2_u: u16 = 0;
            var dx: f64 = 0;
            var dy: f64 = 0;
            if (fl & 1 != 0) {
                if (pos + 4 > g.len) return;
                arg1_u = rd16(g, pos);
                arg2_u = rd16(g, pos + 2);
                dx = @floatFromInt(@as(i16, @bitCast(arg1_u)));
                dy = @floatFromInt(@as(i16, @bitCast(arg2_u)));
                pos += 4;
            } else {
                if (pos + 2 > g.len) return;
                arg1_u = g[pos];
                arg2_u = g[pos + 1];
                dx = @floatFromInt(@as(i8, @bitCast(g[pos])));
                dy = @floatFromInt(@as(i8, @bitCast(g[pos + 1])));
                pos += 2;
            }
            var a: f64 = 1;
            var b: f64 = 0;
            var c: f64 = 0;
            var d: f64 = 1;
            if (fl & 8 != 0) {
                if (pos + 2 > g.len) return;
                a = f2dot14(rd16(g, pos));
                d = a;
                pos += 2;
            } else if (fl & 0x40 != 0) {
                if (pos + 4 > g.len) return;
                a = f2dot14(rd16(g, pos));
                d = f2dot14(rd16(g, pos + 2));
                pos += 4;
            } else if (fl & 0x80 != 0) {
                if (pos + 8 > g.len) return;
                a = f2dot14(rd16(g, pos));
                b = f2dot14(rd16(g, pos + 2));
                c = f2dot14(rd16(g, pos + 4));
                d = f2dot14(rd16(g, pos + 6));
                pos += 8;
            }
            if (fl & 2 != 0) {
                if ((fl & 0x0800 != 0) and (fl & 0x1000 == 0)) {
                    const tdx = a * dx + c * dy;
                    const tdy = b * dx + d * dy;
                    dx = tdx;
                    dy = tdy;
                }
                const mm = mulM(.{ a, b, c, d, dx, dy }, cm_in);
                try f.collectRawPoints(gpa, sub, mm, depth + 1, left, pts, on_c, ends);
            } else {
                // ARGS_ARE_XY_VALUES == 0: anclaje por índice de punto (padre, hijo)
                const sub_base: usize = pts.items.len;
                const mm = mulM(.{ a, b, c, d, 0, 0 }, cm_in);
                try f.collectRawPoints(gpa, sub, mm, depth + 1, left, pts, on_c, ends);
                const p_idx: usize = comp_base + @as(usize, arg1_u);
                const c_idx: usize = sub_base + @as(usize, arg2_u);
                if (p_idx < sub_base and c_idx < pts.items.len) {
                    const sx = pts.items[p_idx][0] -| pts.items[c_idx][0];
                    const sy = pts.items[p_idx][1] -| pts.items[c_idx][1];
                    for (pts.items[sub_base..]) |*pt| {
                        pt[0] = std.math.clamp(pt[0] +| sx, -1_000_000, 1_000_000);
                        pt[1] = std.math.clamp(pt[1] +| sy, -1_000_000, 1_000_000);
                    }
                }
            }
            if (fl & 0x20 == 0) break;
        }
    }

    /// Puntos de un glifo compuesto a partir de los que no se añade nada más (fuentes dañadas).
    const MAX_PTS = 1 << 16;

    /// `left`: componentes que quedan (un glifo que se incluye a sí mismo muchas veces crecería
    /// exponencialmente aun con la profundidad limitada).
    fn outlinePart(f: *const Font, gpa: Allocator, gid: u32, p: *Path, m: [6]f64, depth: u32, left: *u32) Allocator.Error!void {
        if (depth > 8 or left.* == 0 or p.pts.items.len > MAX_PTS) return;
        left.* -= 1;
        const g = f.glyphRange(gid) orelse return;
        if (g.len < 10) return;
        const nc: i16 = @bitCast(rd16(g, 0));
        const s = 1000 / f.units;
        if (nc >= 0) {
            const ncont: usize = @intCast(nc);
            if (ncont == 0) return;
            if (10 + ncont * 2 + 2 > g.len) return;
            const npts: usize = @as(usize, rd16(g, 10 + (ncont - 1) * 2)) + 1;
            const ilen: usize = rd16(g, 10 + ncont * 2);
            var pos: usize = 12 + ncont * 2 + ilen;
            if (npts > 65536) return;
            const flags = try gpa.alloc(u8, npts);
            defer gpa.free(flags);
            const xs = try gpa.alloc(f64, npts);
            defer gpa.free(xs);
            const ys = try gpa.alloc(f64, npts);
            defer gpa.free(ys);
            var i: usize = 0;
            while (i < npts) {
                if (pos >= g.len) return;
                const fl = g[pos];
                pos += 1;
                flags[i] = fl;
                i += 1;
                if (fl & 8 != 0) {
                    if (pos >= g.len) return;
                    var rep = g[pos];
                    pos += 1;
                    while (rep > 0 and i < npts) : (rep -= 1) {
                        flags[i] = fl;
                        i += 1;
                    }
                }
            }
            var v: i32 = 0;
            for (0..npts) |k| {
                const fl = flags[k];
                if (fl & 2 != 0) {
                    if (pos >= g.len) return;
                    const d: i32 = g[pos];
                    pos += 1;
                    v += if (fl & 16 != 0) d else -d;
                } else if (fl & 16 == 0) {
                    if (pos + 2 > g.len) return;
                    v += @as(i16, @bitCast(rd16(g, pos)));
                    pos += 2;
                }
                if (v != @as(i16, @truncate(v))) return; // (coordenadas de 16 bits: si se salen, el glifo está dañado)
                xs[k] = @floatFromInt(v);
            }
            v = 0;
            for (0..npts) |k| {
                const fl = flags[k];
                if (fl & 4 != 0) {
                    if (pos >= g.len) return;
                    const d: i32 = g[pos];
                    pos += 1;
                    v += if (fl & 32 != 0) d else -d;
                } else if (fl & 32 == 0) {
                    if (pos + 2 > g.len) return;
                    v += @as(i16, @bitCast(rd16(g, pos)));
                    pos += 2;
                }
                if (v != @as(i16, @truncate(v))) return;
                ys[k] = @floatFromInt(v);
            }
            var start: usize = 0;
            for (0..ncont) |ci| {
                const end: usize = @as(usize, rd16(g, 10 + ci * 2)) + 1;
                if (end > npts or end <= start) {
                    start = end;
                    continue;
                }
                try emitContour(gpa, p, flags[start..end], xs[start..end], ys[start..end], m, s);
                start = end;
            }
            return;
        }
        // compuesto: si algún componente (o subcomponente) usa anclaje por puntos (flag 2 == 0), resolvemos en FUnits
        var pm_left: u32 = 256;
        if (compositeHasPointMatch(f, g, 0, &pm_left)) {
            var pts = std.ArrayList([2]i32).empty;
            defer pts.deinit(gpa);
            var on_c = std.ArrayList(bool).empty;
            defer on_c.deinit(gpa);
            var ends = std.ArrayList(u16).empty;
            defer ends.deinit(gpa);
            left.* += 1;
            try f.collectRawPoints(gpa, gid, .{ 1, 0, 0, 1, 0, 0 }, depth, left, &pts, &on_c, &ends);
            if (pts.items.len == 0 or ends.items.len == 0) return;
            const xs = try gpa.alloc(f64, pts.items.len);
            defer gpa.free(xs);
            const ys = try gpa.alloc(f64, pts.items.len);
            defer gpa.free(ys);
            const fls = try gpa.alloc(u8, pts.items.len);
            defer gpa.free(fls);
            for (pts.items, on_c.items, 0..) |pt, oc, idx| {
                xs[idx] = @floatFromInt(pt[0]);
                ys[idx] = @floatFromInt(pt[1]);
                fls[idx] = if (oc) 1 else 0;
            }
            var start: usize = 0;
            for (ends.items) |ep| {
                const end: usize = @as(usize, ep) + 1;
                if (end > pts.items.len or end <= start) {
                    start = end;
                    continue;
                }
                try emitContour(gpa, p, fls[start..end], xs[start..end], ys[start..end], m, s);
                start = end;
            }
            return;
        }
        var pos: usize = 10;
        while (pos + 4 <= g.len) {
            const fl = rd16(g, pos);
            const sub = rd16(g, pos + 2);
            pos += 4;
            var dx: f64 = 0;
            var dy: f64 = 0;
            if (fl & 1 != 0) {
                if (pos + 4 > g.len) return;
                dx = @floatFromInt(@as(i16, @bitCast(rd16(g, pos))));
                dy = @floatFromInt(@as(i16, @bitCast(rd16(g, pos + 2))));
                pos += 4;
            } else {
                if (pos + 2 > g.len) return;
                dx = @floatFromInt(@as(i8, @bitCast(g[pos])));
                dy = @floatFromInt(@as(i8, @bitCast(g[pos + 1])));
                pos += 2;
            }
            var a: f64 = 1;
            var b: f64 = 0;
            var c: f64 = 0;
            var d: f64 = 1;
            if (fl & 8 != 0) {
                if (pos + 2 > g.len) return;
                a = f2dot14(rd16(g, pos));
                d = a;
                pos += 2;
            } else if (fl & 0x40 != 0) {
                if (pos + 4 > g.len) return;
                a = f2dot14(rd16(g, pos));
                d = f2dot14(rd16(g, pos + 2));
                pos += 4;
            } else if (fl & 0x80 != 0) {
                if (pos + 8 > g.len) return;
                a = f2dot14(rd16(g, pos));
                b = f2dot14(rd16(g, pos + 2));
                c = f2dot14(rd16(g, pos + 4));
                d = f2dot14(rd16(g, pos + 6));
                pos += 8;
            }
            if ((fl & 0x0800 != 0) and (fl & 0x1000 == 0)) {
                const tdx = a * dx + c * dy;
                const tdy = b * dx + d * dy;
                dx = tdx;
                dy = tdy;
            }
            const sc = s;
            // componente en unidades de la fuente -> 1/1000 em, luego m
            const cm = [6]f64{ a, b, c, d, dx * sc, dy * sc };
            const mm = mulM(cm, m);
            // (las coordenadas de la subcomponente ya se escalan a 1/1000 dentro)
            try f.outlinePart(gpa, sub, p, mm, depth + 1, left);
            if (fl & 0x20 == 0) break;
        }
    }

    /// Nombre de glifo (tabla post formato 2), para fuentes con /Differences.
    pub fn glyphByName(f: *const Font, name: []const u8) u32 {
        const t = f.post;
        if (t.len < 34) return 0;
        if (rd32(t, 0) != 0x00020000) return 0;
        const n: usize = rd16(t, 32);
        if (34 + n * 2 > t.len) return 0;
        // nombres Pascal a partir del índice 258
        var names = std.ArrayList([]const u8).empty;
        _ = &names;
        var pos: usize = 34 + n * 2;
        var extra: [1024][]const u8 = undefined;
        var ne: usize = 0;
        while (pos < t.len and ne < extra.len) {
            const l: usize = t[pos];
            if (pos + 1 + l > t.len) break;
            extra[ne] = t[pos + 1 .. pos + 1 + l];
            ne += 1;
            pos += 1 + l;
        }
        for (0..n) |gi| {
            const idx = rd16(t, 34 + gi * 2);
            const nm: []const u8 = if (idx < 258) mac_names[idx] else if (idx - 258 < ne) extra[idx - 258] else "";
            if (std.mem.eql(u8, nm, name)) return @intCast(gi);
        }
        return 0;
    }
};

fn emitContour(gpa: Allocator, p: *Path, fl: []const u8, xs: []const f64, ys: []const f64, m: [6]f64, s: f64) !void {
    const n = fl.len;
    const T = struct {
        fn ap(mm: [6]f64, x: f64, y: f64) [2]f64 {
            return .{ mm[0] * x + mm[2] * y + mm[4], mm[1] * x + mm[3] * y + mm[5] };
        }
    };
    // punto inicial: el primero "on"; si no hay, el medio entre los dos primeros
    var first: usize = n;
    for (0..n) |i| {
        if (fl[i] & 1 != 0) {
            first = i;
            break;
        }
    }
    var sx: f64 = undefined;
    var sy: f64 = undefined;
    if (first == n) {
        sx = (xs[0] + xs[1 % n]) / 2;
        sy = (ys[0] + ys[1 % n]) / 2;
        first = 0;
    } else {
        sx = xs[first];
        sy = ys[first];
    }
    const st = T.ap(m, sx * s, sy * s);
    try p.moveTo(gpa, st[0], st[1]);
    var cx = sx;
    var cy = sy;
    var have_ctrl = false;
    var qx: f64 = 0;
    var qy: f64 = 0;
    var k: usize = 1;
    while (k <= n) : (k += 1) {
        const i = (first + k) % n;
        const on = fl[i] & 1 != 0;
        const x = if (k == n) sx else xs[i];
        const y = if (k == n) sy else ys[i];
        const is_on = if (k == n) true else on;
        if (is_on) {
            if (have_ctrl) {
                try quad(gpa, p, m, s, cx, cy, qx, qy, x, y);
                have_ctrl = false;
            } else {
                const q = T.ap(m, x * s, y * s);
                try p.lineTo(gpa, q[0], q[1]);
            }
            cx = x;
            cy = y;
        } else {
            if (have_ctrl) {
                const mx = (qx + x) / 2;
                const my = (qy + y) / 2;
                try quad(gpa, p, m, s, cx, cy, qx, qy, mx, my);
                cx = mx;
                cy = my;
            }
            qx = x;
            qy = y;
            have_ctrl = true;
        }
    }
    if (have_ctrl) try quad(gpa, p, m, s, cx, cy, qx, qy, sx, sy);
    try p.close(gpa);
}

fn quad(gpa: Allocator, p: *Path, m: [6]f64, s: f64, x0: f64, y0: f64, qx: f64, qy: f64, x1: f64, y1: f64) !void {
    const c1x = x0 + 2.0 / 3.0 * (qx - x0);
    const c1y = y0 + 2.0 / 3.0 * (qy - y0);
    const c2x = x1 + 2.0 / 3.0 * (qx - x1);
    const c2y = y1 + 2.0 / 3.0 * (qy - y1);
    const a = [2]f64{ m[0] * c1x * s + m[2] * c1y * s + m[4], m[1] * c1x * s + m[3] * c1y * s + m[5] };
    const b = [2]f64{ m[0] * c2x * s + m[2] * c2y * s + m[4], m[1] * c2x * s + m[3] * c2y * s + m[5] };
    const e = [2]f64{ m[0] * x1 * s + m[2] * y1 * s + m[4], m[1] * x1 * s + m[3] * y1 * s + m[5] };
    try p.curveTo(gpa, a[0], a[1], b[0], b[1], e[0], e[1]);
}

pub fn mulM(a: [6]f64, b: [6]f64) [6]f64 {
    return .{
        a[0] * b[0] + a[1] * b[2],
        a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2],
        a[2] * b[1] + a[3] * b[3],
        a[4] * b[0] + a[5] * b[2] + b[4],
        a[4] * b[1] + a[5] * b[3] + b[5],
    };
}

fn f2dot14(v: u16) f64 {
    return @as(f64, @floatFromInt(@as(i16, @bitCast(v)))) / 16384.0;
}

pub inline fn rd16(d: []const u8, o: usize) u16 {
    if (o + 2 > d.len) return 0;
    return (@as(u16, d[o]) << 8) | d[o + 1];
}
pub inline fn rd32(d: []const u8, o: usize) u32 {
    if (o + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[o..][0..4], .big);
}

/// Los 258 nombres estándar de Macintosh (tabla post).
pub const mac_names = [258][]const u8{
    ".notdef",        ".null",          "nonmarkingreturn", "space",          "exclam",        "quotedbl",       "numbersign",    "dollar",        "percent",        "ampersand",
    "quotesingle",    "parenleft",      "parenright",       "asterisk",       "plus",          "comma",          "hyphen",        "period",        "slash",          "zero",
    "one",            "two",            "three",            "four",           "five",          "six",            "seven",         "eight",         "nine",           "colon",
    "semicolon",      "less",           "equal",            "greater",        "question",      "at",             "A",             "B",             "C",              "D",
    "E",              "F",              "G",                "H",              "I",             "J",              "K",             "L",             "M",              "N",
    "O",              "P",              "Q",                "R",              "S",             "T",              "U",             "V",             "W",              "X",
    "Y",              "Z",              "bracketleft",      "backslash",      "bracketright",  "asciicircum",    "underscore",    "grave",         "a",              "b",
    "c",              "d",              "e",                "f",              "g",             "h",              "i",             "j",             "k",              "l",
    "m",              "n",              "o",                "p",              "q",             "r",              "s",             "t",             "u",              "v",
    "w",              "x",              "y",                "z",              "braceleft",     "bar",            "braceright",    "asciitilde",    "Adieresis",      "Aring",
    "Ccedilla",       "Eacute",         "Ntilde",           "Odieresis",      "Udieresis",     "aacute",         "agrave",        "acircumflex",   "adieresis",      "atilde",
    "aring",          "ccedilla",       "eacute",           "egrave",         "ecircumflex",   "edieresis",      "iacute",        "igrave",        "icircumflex",    "idieresis",
    "ntilde",         "oacute",         "ograve",           "ocircumflex",    "odieresis",     "otilde",         "uacute",        "ugrave",        "ucircumflex",    "udieresis",
    "dagger",         "degree",         "cent",             "sterling",       "section",       "bullet",         "paragraph",     "germandbls",    "registered",     "copyright",
    "trademark",      "acute",          "dieresis",         "notequal",       "AE",            "Oslash",         "infinity",      "plusminus",     "lessequal",      "greaterequal",
    "yen",            "mu",             "partialdiff",      "summation",      "product",       "pi",             "integral",      "ordfeminine",   "ordmasculine",   "Omega",
    "ae",             "oslash",         "questiondown",     "exclamdown",     "logicalnot",    "radical",        "florin",        "approxequal",   "Delta",          "guillemotleft",
    "guillemotright", "ellipsis",       "nonbreakingspace", "Agrave",         "Atilde",        "Otilde",         "OE",            "oe",            "endash",         "emdash",
    "quotedblleft",   "quotedblright",  "quoteleft",        "quoteright",     "divide",        "lozenge",        "ydieresis",     "Ydieresis",     "fraction",       "currency",
    "guilsinglleft",  "guilsinglright", "fi",               "fl",             "daggerdbl",     "periodcentered", "quotesinglbase", "quotedblbase", "perthousand",    "Acircumflex",
    "Ecircumflex",    "Aacute",         "Edieresis",        "Egrave",         "Iacute",        "Icircumflex",    "Idieresis",     "Igrave",        "Oacute",         "Ocircumflex",
    "apple",          "Ograve",         "Uacute",           "Ucircumflex",    "Ugrave",        "dotlessi",       "circumflex",    "tilde",         "macron",         "breve",
    "dotaccent",      "ring",           "cedilla",          "hungarumlaut",   "ogonek",        "caron",          "Lslash",        "lslash",        "Scaron",         "scaron",
    "Zcaron",         "zcaron",         "brokenbar",        "Eth",            "eth",           "Yacute",         "yacute",        "Thorn",         "thorn",          "minus",
    "multiply",       "onesuperior",    "twosuperior",      "threesuperior",  "onehalf",       "onequarter",     "threequarters", "franc",         "Gbreve",         "gbreve",
    "Idotaccent",     "Scedilla",       "scedilla",         "Cacute",         "cacute",        "Ccaron",         "ccaron",        "dcroat",
};

fn compositeHasPointMatch(f: *const Font, g: []const u8, depth: u32, left: *u32) bool {
    if (depth > 8 or left.* == 0) return false;
    left.* -= 1;
    var pos: usize = 10;
    while (pos + 4 <= g.len) {
        if (left.* == 0) return false;
        const fl = rd16(g, pos);
        const sub = rd16(g, pos + 2);
        pos += 4;
        if (fl & 2 == 0) return true;
        pos += if (fl & 1 != 0) @as(usize, 4) else 2;
        if (fl & 8 != 0) {
            pos += 2;
        } else if (fl & 0x40 != 0) {
            pos += 4;
        } else if (fl & 0x80 != 0) {
            pos += 8;
        }
        if (f.glyphRange(sub)) |sg| {
            if (sg.len >= 10 and @as(i16, @bitCast(rd16(sg, 0))) < 0) {
                if (compositeHasPointMatch(f, sg, depth + 1, left)) return true;
            }
        }
        if (fl & 0x20 == 0) break;
    }
    return false;
}

test "loca que retrocede, sin entrada final, y cabecera sin unidades" {
    const t = std.testing;
    // un triángulo: 1 contorno, 3 puntos en línea recta (on), coordenadas de 16 bits
    const tri = "\x00\x01" ++ "\x00" ** 8 ++ "\x00\x02" ++ "\x00\x00" ++ "\x01\x01\x01" ++
        "\x00\x00\x00\x64\x00\x00" ++ "\x00\x00\x00\x00\x00\x64" ++ "\x00";
    try t.expectEqual(@as(usize, 30), tri.len);
    var f = Font{ .data = "", .num_glyphs = 3, .loca_long = true, .glyf = tri ++ tri };
    // glifo 0 en 30, glifo 1 en 0 (retrocede), glifo 2 en 30 sin entrada final
    f.loca = "\x00\x00\x00\x1e" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x1e";
    for (0..3) |g| {
        var p = Path{};
        defer p.deinit(t.allocator);
        try f.outline(t.allocator, @intCast(g), &p, .{ 1, 0, 0, 1, 0, 0 }, 0);
        try t.expect(p.pts.items.len >= 3);
    }
    try t.expect(f.glyphRange(3) == null);
    f.loca = "\xff\xff\xff\xff" ** 4;
    try t.expect(f.glyphRange(0) == null);

    // un compuesto que se incluye a sí mismo muchas veces acaba
    const comp = "\xff\xff" ++ "\x00" ** 8 ++ "\x00\x22\x00\x00\x00\x00" ** 200;
    f = .{ .data = "", .num_glyphs = 1, .loca = "\x00\x00\x02\x5d", .glyf = comp };
    var p = Path{};
    defer p.deinit(t.allocator);
    try f.outline(t.allocator, 0, &p, .{ 1, 0, 0, 1, 0, 0 }, 0);

    const dir = "\x00\x01\x00\x00\x00\x01" ++ "\x00" ** 6 ++ "head" ++ "\x00" ** 7 ++ "\x1c\x00\x00\x00\x36";
    try t.expectError(error.Bad, Font.parse(dir ++ "\x00" ** 54));
    _ = try Font.parse(dir ++ "\x00" ** 18 ++ "\x08\x00" ++ "\x00" ** 34);
}

test "compuesto con anclaje por puntos y desplazamiento escalado" {
    const t = std.testing;
    // Glifo 0: triángulo (0,0), (100,0), (100,100)
    const tri = "\x00\x01" ++ "\x00" ** 8 ++ "\x00\x02" ++ "\x00\x00" ++ "\x01\x01\x01" ++
        "\x00\x00\x00\x64\x00\x00" ++ "\x00\x00\x00\x00\x00\x64" ++ "\x00";
    // Glifo 1: compuesto de glifo 0 en (0,0) + glifo 0 anclado punto padre 2 (100,100) con punto hijo 0 (0,0)
    // comp1: flags=0x0022 (MORE_COMPONENTS | ARGS_ARE_XY_VALUES), gid=0, dx=0, dy=0
    // comp2: flags=0x0000 (ARGS_ARE_XY_VALUES=0, byte args), gid=0, parent_pt=2, child_pt=0
    const comp_pm = "\xff\xff" ++ "\x00" ** 8 ++ "\x00\x22\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x02\x00";
    // Glifo 2: compuesto de glifo 0 con SCALED_COMPONENT_OFFSET (0x0800 | 0x0008 | 0x0002 = 0x080A), dx=50, dy=0, scale=0.5 (0x2000)
    const comp_sc = "\xff\xff" ++ "\x00" ** 8 ++ "\x08\x0a\x00\x00\x32\x00\x20\x00";
    const glyf = tri ++ comp_pm ++ comp_sc;
    const off1: u32 = tri.len;
    const off2: u32 = off1 + comp_pm.len;
    const off3: u32 = off2 + comp_sc.len;
    var loca: [16]u8 = undefined;
    std.mem.writeInt(u32, loca[0..4], 0, .big);
    std.mem.writeInt(u32, loca[4..8], off1, .big);
    std.mem.writeInt(u32, loca[8..12], off2, .big);
    std.mem.writeInt(u32, loca[12..16], off3, .big);
    const f = Font{ .data = "", .units = 1000, .num_glyphs = 3, .loca_long = true, .loca = &loca, .glyf = glyf };

    var p1 = Path{};
    defer p1.deinit(t.allocator);
    try f.outline(t.allocator, 1, &p1, .{ 1, 0, 0, 1, 0, 0 }, 0);
    // Cada triángulo cerrado emite 4 puntos (move + 3 lines); el segundo empieza en (100, 100) y alcanza (200, 200)
    try t.expectEqual(@as(usize, 8), p1.pts.items.len);
    try t.expectApproxEqAbs(@as(f64, 100.0), p1.pts.items[4][0], 0.01);
    try t.expectApproxEqAbs(@as(f64, 100.0), p1.pts.items[4][1], 0.01);
    try t.expectApproxEqAbs(@as(f64, 200.0), p1.pts.items[6][0], 0.01);
    try t.expectApproxEqAbs(@as(f64, 200.0), p1.pts.items[6][1], 0.01);

    var p2 = Path{};
    defer p2.deinit(t.allocator);
    try f.outline(t.allocator, 2, &p2, .{ 1, 0, 0, 1, 0, 0 }, 0);
    // dx=50 escalado por 0.5 -> traslación 25; vértice (0,0) -> (25,0), (100,100) -> (75,50)
    try t.expectEqual(@as(usize, 4), p2.pts.items.len);
    try t.expectApproxEqAbs(@as(f64, 25.0), p2.pts.items[0][0], 0.01);
    try t.expectApproxEqAbs(@as(f64, 75.0), p2.pts.items[2][0], 0.01);
    try t.expectApproxEqAbs(@as(f64, 50.0), p2.pts.items[2][1], 0.01);
}
