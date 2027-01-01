//! Sombreados: tipo 1 (función), 2 (axial), 3 (radial) y 4-7 (mallas de triángulos y parches).
const std = @import("std");
const syn = @import("../syntax.zig");
const parallel = @import("../parallel.zig");
const platform = @import("../platform.zig");
const pinflate = @import("../pinflate.zig");
const geom = @import("geom.zig");
const canvas = @import("canvas.zig");
const color = @import("color.zig");
const function = @import("function.zig");
const psc = @import("psc.zig");
const interp = @import("interp.zig");

const Obj = syn.Obj;
const Dict = syn.Dict;
const Matrix = geom.Matrix;
const Rect = geom.Rect;
const IRect = geom.IRect;
const Function = function.Function;
const CS = color.CS;
const Allocator = std.mem.Allocator;

const LUT_N = 1024;

pub const Vertex = struct { x: f32, y: f32, c: [3]f32 }; // c: rgb (o t en c[0] con función)

pub const Shading = struct {
    kind: u8,
    cs: *const CS,
    funcs: []*const Function = &.{},
    bbox: ?Rect = null,
    background: ?[3]f32 = null,
    matrix: Matrix = .{}, // tipo 1
    domain: [4]f64 = .{ 0, 1, 0, 1 },
    coords: [6]f64 = .{ 0, 0, 0, 0, 0, 0 },
    extend: [2]bool = .{ false, false },
    lut: []const [3]f32 = &.{}, // tipos 2 y 3, y mallas con función
    // mallas: vértices en espacio de usuario; con lattice_w > 0 forman una retícula de filas de
    // lattice_w vértices, si no van de tres en tres (triángulos)
    verts: []const Vertex = &.{},
    lattice_w: usize = 0,
    mesh_func: bool = false,
    /// Malla en espacio CIE (Lab / CalRGB / CalGray) sin función: se interpolan sus componentes
    /// originales por píxel y se convierten a sRGB después (ISO 32000-1 §8.7.4.4).
    mesh_cie: bool = false,
    // retícula grande sin descodificar (tipo 5): se lee del flujo al rasterizar (ver rasterLattice)
    lat: ?*const LatticeSrc = null,

    pub fn domainRect(sh: *const Shading) ?Rect {
        if (sh.kind != 1) return null;
        return .{ .x0 = sh.domain[0], .y0 = sh.domain[2], .x1 = sh.domain[1], .y1 = sh.domain[3] };
    }

    /// Si el sombreado pinta un único color uniforme en todo el plano (sin /BBox), lo devuelve.
    /// Permite sustituir sombreados constantes (p. ej. sombras con color fijo y alfa en /SMask)
    /// por un relleno sólido entero/SIMD exacto según ISO 32000-1 §8.7.4.5.
    pub fn constantColor(sh: *const Shading) ?[3]f32 {
        if (sh.bbox != null or sh.lut.len == 0) return null;
        if (!sh.extend[0] or !sh.extend[1]) return null;
        const c0 = sh.lut[0];
        for (sh.lut[1..]) |cc| {
            if (cc[0] != c0[0] or cc[1] != c0[1] or cc[2] != c0[2]) return null;
        }
        if (sh.kind == 2) {
            const dx = sh.coords[2] - sh.coords[0];
            const dy = sh.coords[3] - sh.coords[1];
            const d2 = dx * dx + dy * dy;
            if (d2 > 0 and std.math.isFinite(d2) and std.math.isFinite(1.0 / d2)) return c0;
            return null;
        }
        if (sh.kind == 3) {
            for (sh.coords) |cv| if (!std.math.isFinite(cv)) return null;
            const dx = sh.coords[3] - sh.coords[0];
            const dy = sh.coords[4] - sh.coords[1];
            const r0 = sh.coords[2];
            const r1 = sh.coords[5];
            // Un círculo estrictamente contenido en el otro con ambos extremos extendidos cubre
            // todo el plano con r(t) >= 0 (ISO 32000-1 §8.7.4.5.4).
            if (std.math.hypot(dx, dy) < @abs(r1 - r0)) return c0;
            return null;
        }
        return null;
    }

    /// Color (rgb) para los valores de entrada de las funciones (o tinte directo si no hay funciones).
    fn evalColor(sh: *const Shading, in: []const f64) [3]f32 {
        const n = sh.cs.ncomps();
        if (sh.funcs.len == 0) {
            var direct: [color.MAX_COMPS]f64 = [_]f64{0} ** color.MAX_COMPS;
            const k = @min(n, in.len);
            @memcpy(direct[0..k], in[0..k]);
            return sh.cs.toRGB(direct[0..n]);
        }
        var out: [color.MAX_COMPS]f64 = [_]f64{0} ** color.MAX_COMPS;
        if (sh.funcs.len == 1) {
            sh.funcs[0].eval(in, out[0..@max(n, sh.funcs[0].n)]);
        } else {
            for (sh.funcs, 0..) |f, i| {
                if (i >= color.MAX_COMPS) break;
                var o: [color.MAX_COMPS]f64 = undefined;
                f.eval(in, o[0..f.n]);
                out[i] = o[0];
            }
        }
        return sh.cs.toRGB(out[0..n]);
    }

    inline fn lutAt(sh: *const Shading, t: f64) [3]f32 {
        const t0 = sh.domain[0];
        const t1 = sh.domain[1];
        var u = if (t1 != t0) (t - t0) / (t1 - t0) else 0;
        if (!std.math.isFinite(u)) u = 0;
        u = std.math.clamp(u, 0, 1);
        const fi = u * (LUT_N - 1);
        const i: usize = @intFromFloat(@floor(fi));
        if (i >= LUT_N - 1) return sh.lut[LUT_N - 1];
        const f: f32 = @floatCast(fi - @floor(fi));
        const a = sh.lut[i];
        const b = sh.lut[i + 1];
        return .{ a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f };
    }
};

fn readNums(doc: anytype, o: Obj, out: []f64) usize {
    const a = doc.resolve(o).getArray() orelse return 0;
    const n = @min(a.len, out.len);
    for (0..n) |i| out[i] = doc.resolve(a[i]).asNum() orelse 0;
    return n;
}

pub fn load(r: *interp.Renderer, o_in: Obj) !*Shading {
    const doc = r.doc;
    const alloc = r.arena();
    const o = doc.resolve(o_in);
    const d = o.getDict() orelse return error.Bad;
    const kind: u8 = @intCast(std.math.clamp(doc.getInt(d, "ShadingType", 0), 0, 7));
    if (kind == 0) return error.Bad;
    const cs = color.load(doc, alloc, d.get("ColorSpace") orelse return error.Bad, null, 0) catch return error.Bad;
    const sh = try alloc.create(Shading);
    sh.* = .{ .kind = kind, .cs = if (cs.* == .pattern) (cs.pattern orelse &color.rgb_cs) else cs };
    if (d.get("BBox")) |b| sh.bbox = interp.Ctx.readRect(doc, b);
    if (d.get("Background")) |b| {
        var v: [color.MAX_COMPS]f64 = undefined;
        const n = readNums(doc, b, &v);
        if (n >= sh.cs.ncomps()) sh.background = sh.cs.toRGB(v[0..n]);
    }
    if (d.get("Function")) |fo| {
        const fv = doc.resolve(fo);
        if (fv.getArray()) |arr| {
            const fs = try alloc.alloc(*const Function, arr.len);
            var k: usize = 0;
            for (arr) |x| {
                if (r.getFunction(x)) |f| {
                    fs[k] = f;
                    k += 1;
                }
            }
            sh.funcs = fs[0..k];
        } else if (r.getFunction(fo)) |f| {
            const fs = try alloc.alloc(*const Function, 1);
            fs[0] = f;
            sh.funcs = fs;
        }
    }
    // las funciones son de dos entradas en el tipo 1 y de una en los demás (8.7.4.5): con otras el
    // sombreado no vale y no pinta nada
    for (sh.funcs) |f| if (f.m != @as(usize, if (kind == 1) 2 else 1)) return error.Bad;
    switch (kind) {
        1 => {
            if (sh.funcs.len == 0) return error.Bad;
            _ = readNums(doc, d.get("Domain") orelse .null, &sh.domain);
            var m: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
            if (readNums(doc, d.get("Matrix") orelse .null, &m) == 6) sh.matrix = Matrix.fromArray(m);
        },
        2, 3 => {
            if (sh.funcs.len == 0) return error.Bad;
            const nc: usize = if (kind == 2) 4 else 6;
            if (readNums(doc, d.get("Coords") orelse .null, sh.coords[0..nc]) < nc) return error.Bad;
            sh.domain[0] = 0;
            sh.domain[1] = 1;
            _ = readNums(doc, d.get("Domain") orelse .null, sh.domain[0..2]);
            if (doc.getDictKey(d, "Extend").getArray()) |e| {
                if (e.len == 2) {
                    sh.extend[0] = doc.resolve(e[0]).getBool() orelse false;
                    sh.extend[1] = doc.resolve(e[1]).getBool() orelse false;
                }
            }
            try buildLut(sh, alloc);
        },
        4, 5, 6, 7 => {
            const s = switch (o) {
                .stream => |s| s,
                else => return error.Bad,
            };
            // ISO 32000-1 §8.7.4.5.5: en mallas con /Function o con espacio Separation (1 tinte),
            // se interpola el parámetro escalar por píxel y se evalúa el color después mediante LUT.
            sh.mesh_func = sh.funcs.len > 0 or (sh.cs.* == .sep and sh.cs.sep.n == 1);
            sh.mesh_cie = !sh.mesh_func and (sh.cs.* == .lab or sh.cs.* == .calrgb or sh.cs.* == .calgray);
            if (sh.mesh_func) {
                sh.domain = .{ 0, 1, 0, 1 };
                // el dominio de t lo da Decode[4..6]
                var dec: [6]f64 = undefined;
                if (readNums(doc, d.get("Decode") orelse .null, &dec) >= 6 and
                    std.math.isFinite(dec[4]) and std.math.isFinite(dec[5]))
                {
                    sh.domain[0] = dec[4];
                    sh.domain[1] = dec[5];
                }
                try buildLut(sh, alloc);
            }
            if (kind == 5) {
                if (try latticeSrc(r, sh, d, s)) |ls| {
                    sh.lat = ls;
                    sh.lattice_w = ls.vpr;
                    return sh;
                }
            }
            const t0 = std.time.nanoTimestamp();
            const data = doc.decodeStreamRaw(s, r.gpa, 512 << 20) catch return error.Bad;
            defer r.gpa.free(data);
            const t1 = std.time.nanoTimestamp();
            defer interp.dbg("malla: descomprimir {d} ms, leer {d} ms ({d} bytes)", .{ @divTrunc(t1 - t0, 1000000), @divTrunc(std.time.nanoTimestamp() - t1, 1000000), data.len });
            sh.verts = try parseMesh(r, sh, d, data);
        },
        else => return error.Bad,
    }
    return sh;
}

fn buildLut(sh: *Shading, alloc: Allocator) !void {
    const lut = try alloc.alloc([3]f32, LUT_N);
    var cost: usize = switch (sh.cs.*) {
        .sep => |s| if (s.func) |fn_| fn_.cost() else 1,
        else => 1,
    };
    for (sh.funcs) |fn_| cost = @max(cost, fn_.cost());
    // Si evaluar cada punto es muy caro (p. ej. DeviceN muestreado de 14 tintas), muestrear una
    // malla más gruesa (65 nodos) e interpolar linealmente para acotar el tiempo de construcción.
    const step: usize = if (cost > 4096) 16 else 1;
    var i: usize = 0;
    while (i < LUT_N) : (i += step) {
        const t = sh.domain[0] + (sh.domain[1] - sh.domain[0]) * @as(f64, @floatFromInt(i)) / (LUT_N - 1);
        lut[i] = sh.evalColor(&.{t});
    }
    if (step > 1) {
        lut[LUT_N - 1] = sh.evalColor(&.{sh.domain[1]});
        var a: usize = 0;
        while (a + 1 < LUT_N) {
            const b = @min(LUT_N - 1, a + step);
            const ca = lut[a];
            const cb = lut[b];
            const span: f32 = @floatFromInt(b - a);
            for (a + 1..b) |k| {
                const w: f32 = @as(f32, @floatFromInt(k - a)) / span;
                lut[k] = .{
                    ca[0] + (cb[0] - ca[0]) * w,
                    ca[1] + (cb[1] - ca[1]) * w,
                    ca[2] + (cb[2] - ca[2]) * w,
                };
            }
            a = b;
        }
    }
    sh.lut = lut;
}

// ------------------------------------------------------------------ mallas

const BitReader = struct {
    data: []const u8,
    bit: usize = 0,
    fn read(b: *BitReader, n: u32) ?u64 {
        if (n == 0) return 0;
        if (b.bit + n > b.data.len * 8) return null;
        var v: u64 = 0;
        var k: u32 = 0;
        // rápido para múltiplos de 8 alineados
        if (n % 8 == 0 and b.bit % 8 == 0) {
            const p = b.bit / 8;
            while (k < n / 8) : (k += 1) v = (v << 8) | b.data[p + k];
            b.bit += n;
            return v;
        }
        while (k < n) : (k += 1) {
            const bb = b.bit + k;
            v = (v << 1) | ((b.data[bb / 8] >> @intCast(7 - (bb % 8))) & 1);
        }
        b.bit += n;
        return v;
    }
    fn alignByte(b: *BitReader) void {
        b.bit = (b.bit + 7) & ~@as(usize, 7);
    }
};

fn parseMesh(r: *interp.Renderer, sh: *Shading, d: Dict, data: []const u8) ![]const Vertex {
    const doc = r.doc;
    const alloc = r.arena();
    const bpcoord: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerCoordinate", 16), 1, 32));
    const bpcomp: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerComponent", 8), 1, 16));
    const bpflag: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerFlag", 8), 0, 8));
    const ncomp: usize = if (sh.mesh_func) 1 else sh.cs.ncomps();
    var dec: [4 + 2 * color.MAX_COMPS]f64 = undefined;
    const nd = readNums(doc, d.get("Decode") orelse .null, &dec);
    if (nd < 4 + 2 * ncomp) return error.Bad;
    const cmax: f64 = @floatFromInt((@as(u64, 1) << @intCast(bpcoord)) - 1);
    const kmax: f64 = @floatFromInt((@as(u64, 1) << @intCast(bpcomp)) - 1);
    const sx = (dec[1] - dec[0]) / cmax;
    const sy = (dec[3] - dec[2]) / cmax;

    var br = BitReader{ .data = data };
    const Rd = struct {
        br: *BitReader,
        bpcoord: u32,
        bpcomp: u32,
        ncomp: usize,
        dec: []const f64,
        sx: f64,
        sy: f64,
        kmax: f64,
        sh: *Shading,
        fn vertex(s: @This()) ?Vertex {
            const xv = s.br.read(s.bpcoord) orelse return null;
            const yv = s.br.read(s.bpcoord) orelse return null;
            const cc = s.color() orelse return null;
            return Vertex{ .x = @floatCast(s.dec[0] + @as(f64, @floatFromInt(xv)) * s.sx), .y = @floatCast(s.dec[2] + @as(f64, @floatFromInt(yv)) * s.sy), .c = .{ cc[0], cc[1], cc[2] } };
        }
        fn color(s: @This()) ?[4]f32 {
            var comps: [color_.MAX_COMPS]f64 = undefined;
            for (0..s.ncomp) |k| {
                const cv = s.br.read(s.bpcomp) orelse return null;
                comps[k] = s.dec[4 + 2 * k] + @as(f64, @floatFromInt(cv)) * (s.dec[5 + 2 * k] - s.dec[4 + 2 * k]) / s.kmax;
            }
            if (s.sh.mesh_func) return .{ @floatCast(comps[0]), 0, 0, 0 };
            if (s.sh.mesh_cie) {
                return .{
                    @floatCast(comps[0]),
                    if (s.ncomp > 1) @floatCast(comps[1]) else 0,
                    if (s.ncomp > 2) @floatCast(comps[2]) else 0,
                    0,
                };
            }
            const rgb = s.sh.cs.toRGB(comps[0..s.ncomp]);
            return .{ rgb[0], rgb[1], rgb[2], 0 };
        }
        fn point(s: @This()) ?[2]f64 {
            const xv = s.br.read(s.bpcoord) orelse return null;
            const yv = s.br.read(s.bpcoord) orelse return null;
            return .{ s.dec[0] + @as(f64, @floatFromInt(xv)) * s.sx, s.dec[2] + @as(f64, @floatFromInt(yv)) * s.sy };
        }
    };
    const MAX_MESH_VERTS: usize = 32_000_000;
    const MAX_PATCH_VERTS: usize = 6_000_000;
    const rd = Rd{ .br = &br, .bpcoord = bpcoord, .bpcomp = bpcomp, .ncomp = ncomp, .dec = dec[0..nd], .sx = sx, .sy = sy, .kmax = kmax, .sh = sh };
    // Construir en gpa temporal y copiar una sola vez a la arena para evitar retener búferes
    // intermedios del crecimiento exponencial de ArrayList en la arena de la página.
    const tmp_gpa = r.gpa;
    var tris: std.ArrayList(Vertex) = .empty;
    defer tris.deinit(tmp_gpa);
    switch (sh.kind) {
        4 => {
            var a: Vertex = undefined;
            var b: Vertex = undefined;
            var cc: Vertex = undefined;
            var have: usize = 0;
            while (true) {
                if (tris.items.len + 3 > MAX_MESH_VERTS) break;
                const flag = (br.read(bpflag) orelse break) & 3;
                const v = rd.vertex() orelse break;
                br.alignByte();
                if (flag == 0 or have < 3) {
                    if (flag == 0 and have >= 3) have = 0;
                    switch (have) {
                        0 => a = v,
                        1 => b = v,
                        else => cc = v,
                    }
                    have += 1;
                    if (have == 3) {
                        try tris.appendSlice(tmp_gpa, &.{ a, b, cc });
                        have = 3;
                    }
                    continue;
                }
                if (flag == 1) {
                    a = b;
                    b = cc;
                } else {
                    b = cc;
                }
                cc = v;
                try tris.appendSlice(tmp_gpa, &.{ a, b, cc });
            }
        },
        5 => {
            const vpr: usize = @intCast(std.math.clamp(doc.getInt(d, "VerticesPerRow", 2), 2, 1 << 24));
            const bits_v: u64 = 2 * @as(u64, bpcoord) + @as(u64, ncomp) * @as(u64, bpcomp);
            if (bits_v == 0) return error.Bad;
            const denom: u64 = bits_v *| @as(u64, vpr);
            if (denom == 0) return error.Bad;
            const rows: u64 = (@as(u64, data.len) *| 8) / denom;
            const total_u64: u64 = rows *| @as(u64, vpr);
            if (total_u64 > MAX_MESH_VERTS) return error.Bad;
            const total: usize = @intCast(total_u64);
            const out = try alloc.alloc(Vertex, total);
            // cada vértice ocupa bits_v bits: se leen por tramos en paralelo
            const Job = struct {
                rd: *const Rd,
                data: []const u8,
                bits_v: usize,
                out: []Vertex,
                const STEP = 1 << 16;
                fn run(j: *const @This(), ci: usize) void {
                    const a = ci * STEP;
                    const b = @min(a + STEP, j.out.len);
                    var lbr = BitReader{ .data = j.data, .bit = a * j.bits_v };
                    var lrd = j.rd.*;
                    lrd.br = &lbr;
                    for (a..b) |i| j.out[i] = lrd.vertex() orelse Vertex{ .x = 0, .y = 0, .c = .{ 0, 0, 0 } };
                }
            };
            const job = Job{ .rd = &rd, .data = data, .bits_v = @intCast(bits_v), .out = out };
            parallel.forEach((total + Job.STEP - 1) / Job.STEP, &job, Job.run);
            sh.lattice_w = vpr;
            return out;
        },
        6, 7 => {
            const npts: usize = if (sh.kind == 6) 12 else 16;
            const RawPatch = struct {
                g: [4][4][2]f64,
                cl: [4][4]f32,
                off: usize,
                n: u8,
            };
            const BATCH_MAX: usize = 16384;
            var patches: std.ArrayList(RawPatch) = .empty;
            defer patches.deinit(tmp_gpa);
            const flushBatch = struct {
                fn run(gpa_t: Allocator, out_tris: *std.ArrayList(Vertex), batch: *std.ArrayList(RawPatch), batch_verts: usize) !void {
                    if (batch_verts == 0) {
                        batch.clearRetainingCapacity();
                        return;
                    }
                    const base = out_tris.items.len;
                    try out_tris.resize(gpa_t, base + batch_verts);
                    const dst = out_tris.items[base..];
                    if (batch.items.len >= 64 and parallel.threadCount() > 1) {
                        const PatchJob = struct {
                            patches: []const RawPatch,
                            out: []Vertex,
                            const STEP = 64;
                            fn work(j: *const @This(), ci: usize) void {
                                const a = ci * STEP;
                                const b = @min(a + STEP, j.patches.len);
                                for (j.patches[a..b]) |*rp| {
                                    tessellateInto(j.out[rp.off..], &rp.g, rp.cl, rp.n);
                                }
                            }
                        };
                        const job = PatchJob{ .patches = batch.items, .out = dst };
                        parallel.forEach((batch.items.len + PatchJob.STEP - 1) / PatchJob.STEP, &job, PatchJob.work);
                    } else {
                        for (batch.items) |*rp| {
                            tessellateInto(dst[rp.off..], &rp.g, rp.cl, rp.n);
                        }
                    }
                    batch.clearRetainingCapacity();
                }
            }.run;
            var p: [16][2]f64 = undefined;
            var cl: [4][4]f32 = undefined;
            var have = false;
            var total_verts: usize = 0;
            var batch_verts: usize = 0;
            patches_loop: while (true) {
                if (total_verts + 6 > MAX_PATCH_VERTS) break :patches_loop;
                const flag = (br.read(bpflag) orelse break :patches_loop) & 3;
                var np: [16][2]f64 = undefined;
                var nc: [4][4]f32 = undefined;
                if (flag == 0 or !have) {
                    for (0..npts) |i| np[i] = rd.point() orelse break :patches_loop;
                    for (0..4) |i| nc[i] = rd.color() orelse break :patches_loop;
                } else {
                    // aristas compartidas con el parche anterior (orden de contorno de 12 puntos)
                    const e: [4]usize = switch (flag) {
                        1 => .{ 3, 4, 5, 6 },
                        2 => .{ 6, 7, 8, 9 },
                        else => .{ 9, 10, 11, 0 },
                    };
                    const ce: [2]usize = switch (flag) {
                        1 => .{ 1, 2 },
                        2 => .{ 2, 3 },
                        else => .{ 3, 0 },
                    };
                    const pc = contour(sh.kind, p);
                    for (0..4) |i| np[i] = pc[e[i]];
                    for (4..npts) |i| np[i] = rd.point() orelse break :patches_loop;
                    nc[0] = cl[ce[0]];
                    nc[1] = cl[ce[1]];
                    nc[2] = rd.color() orelse break :patches_loop;
                    nc[3] = rd.color() orelse break :patches_loop;
                }
                br.alignByte();
                p = np;
                cl = nc;
                have = true;
                if (preparePatch(sh.kind, sh.mesh_func or sh.mesh_cie, p, cl, total_verts, MAX_PATCH_VERTS)) |prep| {
                    const add = @as(usize, 6) * @as(usize, prep.n) * @as(usize, prep.n);
                    try patches.append(tmp_gpa, .{ .g = prep.g, .cl = cl, .off = batch_verts, .n = prep.n });
                    batch_verts += add;
                    total_verts += add;
                    if (patches.items.len >= BATCH_MAX) {
                        try flushBatch(tmp_gpa, &tris, &patches, batch_verts);
                        batch_verts = 0;
                    }
                }
            }
            if (total_verts == 0) return &.{};
            // Caso frecuente (un solo lote): escribir directo en `alloc` sin copia intermedia en `tris`.
            if (tris.items.len == 0) {
                const out = try alloc.alloc(Vertex, batch_verts);
                if (patches.items.len >= 64 and parallel.threadCount() > 1) {
                    const PatchJob = struct {
                        patches: []const RawPatch,
                        out: []Vertex,
                        const STEP = 64;
                        fn work(j: *const @This(), ci: usize) void {
                            const a = ci * STEP;
                            const b = @min(a + STEP, j.patches.len);
                            for (j.patches[a..b]) |*rp| {
                                tessellateInto(j.out[rp.off..], &rp.g, rp.cl, rp.n);
                            }
                        }
                    };
                    const job = PatchJob{ .patches = patches.items, .out = out };
                    parallel.forEach((patches.items.len + PatchJob.STEP - 1) / PatchJob.STEP, &job, PatchJob.work);
                } else {
                    for (patches.items) |*rp| {
                        tessellateInto(out[rp.off..], &rp.g, rp.cl, rp.n);
                    }
                }
                return out;
            }
            try flushBatch(tmp_gpa, &tris, &patches, batch_verts);
        },
        else => {},
    }
    if (tris.items.len == 0) return &.{};
    return try alloc.dupe(Vertex, tris.items);
}

/// Los 12 puntos del contorno de un parche en orden (para los parches tipo 6, tal cual).
fn contour(kind: u8, p: [16][2]f64) [12][2]f64 {
    var o: [12][2]f64 = undefined;
    for (0..12) |i| o[i] = p[i];
    _ = kind;
    return o;
}

const PreparedPatch = struct {
    g: [4][4][2]f64,
    n: u8,
};

fn preparePatch(kind: u8, mesh_func: bool, p: [16][2]f64, cl: [4][4]f32, used: usize, max_verts: usize) ?PreparedPatch {
    // Puntos de control en rejilla 4x4: g[i][j], i = u (0..3), j = v (0..3).
    // Orden del contorno (tipo 6): p0..p3 lado u=0 (v crece), p3..p6 lado v=1, p6..p9 lado u=1
    // (v decrece), p9..p11,p0 lado v=0.
    var g: [4][4][2]f64 = undefined;
    g[0][0] = p[0];
    g[0][1] = p[1];
    g[0][2] = p[2];
    g[0][3] = p[3];
    g[1][3] = p[4];
    g[2][3] = p[5];
    g[3][3] = p[6];
    g[3][2] = p[7];
    g[3][1] = p[8];
    g[3][0] = p[9];
    g[2][0] = p[10];
    g[1][0] = p[11];
    if (kind == 7) {
        g[1][1] = p[12];
        g[1][2] = p[13];
        g[2][2] = p[14];
        g[2][1] = p[15];
    } else {
        // Coons: puntos interiores implícitos
        const f = struct {
            fn inner(a: [2]f64, b: [2]f64, c: [2]f64, d: [2]f64, e: [2]f64, h: [2]f64, k: [2]f64, l: [2]f64) [2]f64 {
                var o: [2]f64 = undefined;
                for (0..2) |i| o[i] = (-4 * a[i] + 6 * (b[i] + c[i]) - 2 * (d[i] + e[i]) + 3 * (h[i] + k[i]) - l[i]) / 9;
                return o;
            }
        };
        g[1][1] = f.inner(g[0][0], g[0][1], g[1][0], g[0][3], g[3][0], g[3][1], g[1][3], g[3][3]);
        g[1][2] = f.inner(g[0][3], g[0][2], g[1][3], g[0][0], g[3][3], g[3][2], g[1][0], g[3][0]);
        g[2][1] = f.inner(g[3][0], g[3][1], g[2][0], g[3][3], g[0][0], g[0][1], g[2][3], g[0][3]);
        g[2][2] = f.inner(g[3][3], g[3][2], g[2][3], g[3][0], g[0][3], g[0][2], g[2][0], g[0][0]);
    }
    var minx = g[0][0][0];
    var maxx = minx;
    var miny = g[0][0][1];
    var maxy = miny;
    var max_dev: f64 = 0;
    for (0..4) |i| {
        const u = @as(f64, @floatFromInt(i)) / 3.0;
        for (0..4) |j| {
            const v = @as(f64, @floatFromInt(j)) / 3.0;
            const pt = g[i][j];
            minx = @min(minx, pt[0]);
            maxx = @max(maxx, pt[0]);
            miny = @min(miny, pt[1]);
            maxy = @max(maxy, pt[1]);
            const bx = (1 - u) * ((1 - v) * g[0][0][0] + v * g[0][3][0]) + u * ((1 - v) * g[3][0][0] + v * g[3][3][0]);
            const by = (1 - u) * ((1 - v) * g[0][0][1] + v * g[0][3][1]) + u * ((1 - v) * g[3][0][1] + v * g[3][3][1]);
            const dev = @max(@abs(pt[0] - bx), @abs(pt[1] - by));
            if (dev > max_dev) max_dev = dev;
        }
    }
    const span = @max(maxx - minx, maxy - miny);
    if (!(span > 0) or !std.math.isFinite(span)) return null;
    var max_ctwist: f32 = 0;
    for (0..3) |k| {
        const tw = @abs(cl[0][k] - cl[1][k] + cl[2][k] - cl[3][k]);
        if (tw > max_ctwist) max_ctwist = tw;
    }
    const is_flat = max_dev <= 1e-3 * span and !mesh_func and max_ctwist <= 0.04;
    const is_mild = max_dev <= 0.025 * span and !mesh_func and max_ctwist <= 0.10;
    const is_med = max_dev <= 0.08 * span and !mesh_func;
    var N: usize = if (is_flat)
        1
    else if (is_mild)
        (if (used < 2_500_000) @as(usize, 2) else 1)
    else if (is_med)
        (if (used < 1_500_000) @as(usize, 4) else if (used < 3_500_000) 2 else 1)
    else if (used < 1_500_000)
        8
    else if (used < 3_000_000)
        4
    else if (used < 4_500_000)
        2
    else
        1;
    while (N > 1 and used + 6 * N * N > max_verts) N /= 2;
    if (used + 6 * N * N > max_verts) return null;
    return .{ .g = g, .n = @intCast(N) };
}

fn bernTable(comptime N: usize) [N + 1][4]f64 {
    var tab: [N + 1][4]f64 = undefined;
    const nf: f64 = @floatFromInt(N);
    for (0..N + 1) |i| tab[i] = bern(@as(f64, @floatFromInt(i)) / nf);
    return tab;
}

const BERN_1 = bernTable(1);
const BERN_2 = bernTable(2);
const BERN_4 = bernTable(4);
const BERN_8 = bernTable(8);

/// Evaluación separable de la superficie bicúbica de Bézier (4 curvas en u, luego v) con escritura
/// directa en `out` sin realojamientos.
fn tessellateInto(out: []Vertex, g: *const [4][4][2]f64, cl: [4][4]f32, n_u8: u8) void {
    const N: usize = n_u8;
    const bt: []const [4]f64 = switch (n_u8) {
        1 => &BERN_1,
        2 => &BERN_2,
        4 => &BERN_4,
        else => &BERN_8,
    };
    const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(N));
    var grid: [9][9]Vertex = undefined;
    for (0..N + 1) |iu| {
        const bu = bt[iu];
        // Contraer eje u -> 4 puntos de control para la curva en v
        var rx: [4]f64 = undefined;
        var ry: [4]f64 = undefined;
        inline for (0..4) |j| {
            rx[j] = bu[0] * g[0][j][0] + bu[1] * g[1][j][0] + bu[2] * g[2][j][0] + bu[3] * g[3][j][0];
            ry[j] = bu[0] * g[0][j][1] + bu[1] * g[1][j][1] + bu[2] * g[2][j][1] + bu[3] * g[3][j][1];
        }
        const uf = @as(f32, @floatFromInt(iu)) * inv_n;
        const c0u = [3]f32{
            (1 - uf) * cl[0][0] + uf * cl[3][0],
            (1 - uf) * cl[0][1] + uf * cl[3][1],
            (1 - uf) * cl[0][2] + uf * cl[3][2],
        };
        const c1u = [3]f32{
            (1 - uf) * cl[1][0] + uf * cl[2][0],
            (1 - uf) * cl[1][1] + uf * cl[2][1],
            (1 - uf) * cl[1][2] + uf * cl[2][2],
        };
        for (0..N + 1) |iv| {
            const bv = bt[iv];
            const x = bv[0] * rx[0] + bv[1] * rx[1] + bv[2] * rx[2] + bv[3] * rx[3];
            const y = bv[0] * ry[0] + bv[1] * ry[1] + bv[2] * ry[2] + bv[3] * ry[3];
            const vf = @as(f32, @floatFromInt(iv)) * inv_n;
            grid[iu][iv] = .{
                .x = @floatCast(x),
                .y = @floatCast(y),
                .c = .{
                    (1 - vf) * c0u[0] + vf * c1u[0],
                    (1 - vf) * c0u[1] + vf * c1u[1],
                    (1 - vf) * c0u[2] + vf * c1u[2],
                },
            };
        }
    }
    var w: usize = 0;
    for (0..N) |iu| for (0..N) |iv| {
        out[w] = grid[iu][iv];
        out[w + 1] = grid[iu + 1][iv];
        out[w + 2] = grid[iu][iv + 1];
        out[w + 3] = grid[iu + 1][iv];
        out[w + 4] = grid[iu + 1][iv + 1];
        out[w + 5] = grid[iu][iv + 1];
        w += 6;
    };
}

fn tessellatePatch(alloc: Allocator, tris: *std.ArrayList(Vertex), kind: u8, mesh_func: bool, p: [16][2]f64, cl: [4][4]f32, max_verts: usize) !void {
    const prep = preparePatch(kind, mesh_func, p, cl, tris.items.len, max_verts) orelse return;
    const add = @as(usize, 6) * @as(usize, prep.n) * @as(usize, prep.n);
    const old = tris.items.len;
    try tris.resize(alloc, old + add);
    tessellateInto(tris.items[old..], &prep.g, cl, prep.n);
}

fn bern(t: f64) [4]f64 {
    const m = 1 - t;
    return .{ m * m * m, 3 * m * m * t, 3 * m * t * t, t * t * t };
}

const color_ = color;

// ------------------------------------------------------------------ instancia

/// Malla ya rasterizada (caché del Renderer). `users`: instancias que la están usando (no se
/// puede sustituir mientras tanto).
pub const MeshSlot = struct {
    sh: ?*const Shading = null,
    m: Matrix = .{},
    reg: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    buf: ?[]u8 = null,
    users: u32 = 0,
    last: u64 = 0,
};

/// Un sombreado colocado en el dispositivo.
pub const Inst = struct {
    sh: *const Shading,
    inv: Matrix,
    ctm: Matrix,
    sh_inv2: [4]f64 = .{ 1, 0, 0, 1 },
    sh_inv_ok: bool = false,
    exact_page: bool = false,
    page_x0: f64 = 0,
    page_y0: f64 = 0,
    page_w: f64 = 0,
    page_h: f64 = 0,
    page_wpx: f64 = 0,
    page_hpx: f64 = 0,
    region: IRect,
    buf: ?[]u8 = null, // RGBA8 sin premultiplicar sobre `region` (precalculado)
    owned: bool = true, // false: el búfer es de la caché del Renderer
    use_bg: bool,
    cache: ?*MeshSlot = null, // para soltar el uso al acabar
    clip_bbox: bool = false, // la /BBox recorta (fuera de ella, el fondo o nada)
    user: Matrix, // del dispositivo al espacio del sombreado, donde está la /BBox

    /// Mapea un centro de píxel `(px, py)` al dominio del sombreado tipo 1 en dos pasos
    /// (dispositivo -> usuario -> dominio, evitando multiplicación por inversas redondeadas y
    /// restando traslación antes de la 2×2 inversa) para evitar pérdida de 1 ULP en sistemas
    /// caóticos (ISO 32000-1 §8.7.4.5.2).
    inline fn domainPoint(inst: *const Inst, px: f64, py: f64) [2]f64 {
        if (inst.sh_inv_ok) {
            var ux: f64 = undefined;
            var uy: f64 = undefined;
            if (inst.exact_page) {
                ux = inst.page_x0 + px * inst.page_w / inst.page_wpx;
                uy = inst.page_y0 + (inst.page_h - py * inst.page_h / inst.page_hpx);
            } else if (inst.ctm.b == 0 and inst.ctm.c == 0) {
                ux = (-inst.ctm.e / inst.ctm.a) + px / inst.ctm.a;
                uy = (-inst.ctm.f / inst.ctm.d) + py / inst.ctm.d;
            } else {
                const u = inst.user.apply(px, py);
                ux = u[0];
                uy = u[1];
            }
            const dx = ux - inst.sh.matrix.e;
            const dy = uy - inst.sh.matrix.f;
            const m = inst.sh_inv2;
            return .{ m[0] * dx + m[2] * dy, m[1] * dx + m[3] * dy };
        }
        return inst.inv.apply(px, py);
    }

    pub fn init(r: *interp.Renderer, sh: *const Shading, ctm: Matrix, region: IRect, is_pattern: bool) !Inst {
        const full = if (sh.kind == 1) sh.matrix.mul(ctm) else ctm;
        const user = ctm.invert() orelse Matrix{ .a = 0, .d = 0 };
        var sh_inv2: [4]f64 = .{ 1, 0, 0, 1 };
        var sh_inv_ok = false;
        if (sh.kind == 1) {
            const sm = sh.matrix;
            const cdet = ctm.det();
            if (cdet != 0 and std.math.isFinite(cdet)) {
                var cand: [4]f64 = .{ 1, 0, 0, 1 };
                var got = false;
                if (sm.b == 0 and sm.c == 0) {
                    if (sm.a != 0 and sm.d != 0 and std.math.isFinite(sm.a) and std.math.isFinite(sm.d)) {
                        cand = .{ 1.0 / sm.a, 0, 0, 1.0 / sm.d };
                        got = true;
                    }
                } else if (sm.a == 0 and sm.d == 0) {
                    if (sm.b != 0 and sm.c != 0 and std.math.isFinite(sm.b) and std.math.isFinite(sm.c)) {
                        cand = .{ 0, 1.0 / sm.c, 1.0 / sm.b, 0 };
                        got = true;
                    }
                } else {
                    const dt = sm.a * sm.d - sm.b * sm.c;
                    if (dt != 0 and std.math.isFinite(dt)) {
                        cand = .{ sm.d / dt, -sm.b / dt, -sm.c / dt, sm.a / dt };
                        got = true;
                    }
                }
                if (got and std.math.isFinite(cand[0]) and std.math.isFinite(cand[1]) and std.math.isFinite(cand[2]) and std.math.isFinite(cand[3])) {
                    sh_inv2 = cand;
                    sh_inv_ok = true;
                }
            }
        }
        const tol = 64.0 * std.math.floatEps(f64);
        const s_scale = @max(@abs(r.page_ctm.a), @abs(r.page_ctm.d));
        const ctm_near_page = @abs(ctm.a - r.page_ctm.a) <= tol * @abs(r.page_ctm.a) and
            @abs(ctm.d - r.page_ctm.d) <= tol * @abs(r.page_ctm.d) and
            @abs(ctm.b - r.page_ctm.b) <= tol * s_scale and
            @abs(ctm.c - r.page_ctm.c) <= tol * s_scale and
            @abs(ctm.e - r.page_ctm.e) <= tol * @max(1.0, @abs(r.page_ctm.e)) and
            @abs(ctm.f - r.page_ctm.f) <= tol * @max(1.0, @abs(r.page_ctm.f));
        const exact_page = sh_inv_ok and r.page_exact_ok and ctm_near_page;
        var inst = Inst{
            .sh = sh,
            .inv = full.invert() orelse Matrix{ .a = 0, .d = 0 },
            .ctm = ctm,
            .sh_inv2 = sh_inv2,
            .sh_inv_ok = sh_inv_ok,
            .exact_page = exact_page,
            .page_x0 = r.page_x0,
            .page_y0 = r.page_y0,
            .page_w = r.page_w,
            .page_h = r.page_h,
            .page_wpx = r.page_wpx,
            .page_hpx = r.page_hpx,
            .region = region,
            .use_bg = is_pattern and sh.background != null,
            .clip_bbox = is_pattern and sh.bbox != null,
            .user = user,
        };
        if (region.isEmpty()) return inst;
        if (sh.kind >= 4) {
            // la misma malla en el mismo sitio (p. ej. máscara y pintura): se reutiliza
            r.mesh_tick += 1;
            for (&r.mesh_cache) |*mc| {
                if (mc.buf != null and mc.sh == sh and std.meta.eql(mc.m, ctm) and mc.reg.containsRect(region)) {
                    // cada píxel de la malla no depende de la región: vale una mayor
                    inst.region = mc.reg;
                    inst.buf = mc.buf;
                    inst.owned = false;
                    inst.cache = mc;
                    mc.users += 1;
                    mc.last = r.mesh_tick;
                    return inst;
                }
            }
            const buf = if (sh.lat) |ls| try rasterLattice(r, sh, ls, ctm, region) else try rasterMesh(r.gpa, sh, ctm, region);
            // se sustituye la entrada menos reciente que nadie esté usando (p. ej. una máscara
            // suave se dibuja a mitad del relleno de otra malla)
            var victim: ?*MeshSlot = null;
            for (&r.mesh_cache) |*mc| {
                if (mc.users != 0) continue;
                if (victim == null or mc.last < victim.?.last) victim = mc;
            }
            if (buf.len <= (64 << 20)) if (victim) |mc| {
                if (mc.buf) |old| r.gpa.free(old);
                mc.* = .{ .sh = sh, .m = ctm, .reg = region, .buf = buf, .users = 1, .last = r.mesh_tick };
                inst.owned = false;
                inst.cache = mc;
            };
            inst.buf = buf;
        } else if (sh.kind == 1 and !is_pattern and region.area() > 65536) {
            const tq = std.time.nanoTimestamp();
            inst.buf = try precompute(r.gpa, &inst);
            const P = @import("psc.zig");
            interp.dbg("sh tipo 1: evaluar {d} ms; pasos vec {d}, carriles {d}, escalares {d}", .{ @divTrunc(std.time.nanoTimestamp() - tq, 1000000), P.stat_vec.load(.monotonic), P.stat_lanes.load(.monotonic), P.stat_scal.load(.monotonic) });
        }
        return inst;
    }

    pub fn deinit(inst: *Inst, gpa: Allocator) void {
        if (inst.buf) |b| if (inst.owned) gpa.free(b);
        if (inst.cache) |mc| mc.users -= 1;
        inst.cache = null;
        inst.buf = null;
    }

    pub fn shader(inst: *const Inst) canvas.Shader {
        return .{ .ctx = inst, .rowFn = rowThunk };
    }

    fn rowThunk(ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void {
        const inst: *const Inst = @ptrCast(@alignCast(ctx));
        inst.row(y, x0, out);
        if (inst.clip_bbox) inst.clipRow(y, x0, out);
    }

    /// Quita lo que cae fuera de la /BBox (por el centro de cada píxel).
    fn clipRow(inst: *const Inst, y: i32, x0: i32, out: [][4]f32) void {
        const bb = inst.sh.bbox.?;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const p = inst.user.apply(@as(f64, @floatFromInt(x0)) + @as(f64, @floatFromInt(i)) + 0.5, py);
            if (!(p[0] >= bb.x0 and p[0] <= bb.x1 and p[1] >= bb.y0 and p[1] <= bb.y1)) inst.setBg(o);
        }
    }

    pub fn row(inst: *const Inst, y: i32, x0: i32, out: [][4]f32) void {
        if (inst.buf) |b| {
            const reg = inst.region;
            for (out, 0..) |*o, i| {
                const x = x0 + @as(i32, @intCast(i));
                if (y < reg.y0 or y >= reg.y1 or x < reg.x0 or x >= reg.x1) {
                    o.* = .{ 0, 0, 0, 0 };
                    continue;
                }
                const p = b[(@as(usize, @intCast(y - reg.y0)) * reg.w() + @as(usize, @intCast(x - reg.x0))) * 4 ..][0..4];
                o.* = .{ @as(f32, @floatFromInt(p[0])) / 255, @as(f32, @floatFromInt(p[1])) / 255, @as(f32, @floatFromInt(p[2])) / 255, @as(f32, @floatFromInt(p[3])) / 255 };
            }
            return;
        }
        inst.compute(y, x0, out);
    }

    fn setBg(inst: *const Inst, o: *[4]f32) void {
        if (inst.use_bg) {
            const b = inst.sh.background.?;
            o.* = .{ b[0], b[1], b[2], 1 };
        } else o.* = .{ 0, 0, 0, 0 };
    }

    /// Calcula colores (sin premultiplicar + alfa) para una fila de centros de píxel.
    fn compute(inst: *const Inst, y: i32, x0: i32, out: [][4]f32) void {
        const sh = inst.sh;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        switch (sh.kind) {
            1 => {
                const area = inst.region.area();
                var slow_fn = false;
                for (sh.funcs) |f| {
                    const compiled_ps = f.kind == .postscript and f.kind.postscript.compiled != null;
                    const fc = f.cost();
                    if ((fc > 128 and !compiled_ps) or fc > 4096) {
                        slow_fn = true;
                        break;
                    }
                }
                const ss_n: usize = if (slow_fn) 1 else if (area <= 2048) 8 else if (area <= 65536) 4 else 1;
                if (ss_n > 1) {
                    const inv_s: f64 = 1.0 / @as(f64, @floatFromInt(ss_n));
                    const inv_n: f32 = @floatCast(1.0 / @as(f64, @floatFromInt(ss_n * ss_n)));
                    const yf: f64 = @floatFromInt(y);
                    var sub_pts: [64 * 2]f64 = undefined;
                    var sub_idx: [64]u16 = undefined;
                    var sub_out: [64][4]f32 = undefined;
                    for (out, 0..) |*o, j| {
                        const xf: f64 = @floatFromInt(x0 + @as(i32, @intCast(j)));
                        var k: usize = 0;
                        var si: usize = 0;
                        for (0..ss_n) |sy| {
                            const spy = yf + (@as(f64, @floatFromInt(sy)) + 0.5) * inv_s;
                            for (0..ss_n) |sx| {
                                const spx = xf + (@as(f64, @floatFromInt(sx)) + 0.5) * inv_s;
                                const p = inst.domainPoint(spx, spy);
                                if (p[0] >= sh.domain[0] and p[0] <= sh.domain[1] and p[1] >= sh.domain[2] and p[1] <= sh.domain[3]) {
                                    sub_pts[2 * k] = p[0];
                                    sub_pts[2 * k + 1] = p[1];
                                    sub_idx[k] = @intCast(si);
                                    k += 1;
                                } else inst.setBg(&sub_out[si]);
                                si += 1;
                            }
                        }
                        if (k > 0) evalPoints(sh, sub_pts[0 .. 2 * k], sub_idx[0..k], &sub_out);
                        var acc = [4]f32{ 0, 0, 0, 0 };
                        for (sub_out[0 .. ss_n * ss_n]) |sv| {
                            acc[0] += sv[0] * sv[3];
                            acc[1] += sv[1] * sv[3];
                            acc[2] += sv[2] * sv[3];
                            acc[3] += sv[3];
                        }
                        const a = acc[3] * inv_n;
                        if (a > 0) {
                            const inv_a = 1.0 / acc[3];
                            o.* = .{ acc[0] * inv_a, acc[1] * inv_a, acc[2] * inv_a, a };
                        } else o.* = .{ 0, 0, 0, 0 };
                    }
                    return;
                }
                const CH = 128;
                var i: usize = 0;
                while (i < out.len) {
                    const n: usize = @min(CH, out.len - i);
                    var pts: [CH * 2]f64 = undefined;
                    var idx: [CH]u16 = undefined;
                    var k: usize = 0;
                    for (0..n) |j| {
                        const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i + j)))) + 0.5;
                        const p = inst.domainPoint(px, py);
                        if (p[0] >= sh.domain[0] and p[0] <= sh.domain[1] and p[1] >= sh.domain[2] and p[1] <= sh.domain[3]) {
                            pts[2 * k] = p[0];
                            pts[2 * k + 1] = p[1];
                            idx[k] = @intCast(j);
                            k += 1;
                        } else inst.setBg(&out[i + j]);
                    }
                    if (k > 0) evalPoints(sh, pts[0 .. 2 * k], idx[0..k], out[i..]);
                    i += n;
                }
            },
            2 => {
                const c = sh.coords;
                const dx = c[2] - c[0];
                const dy = c[3] - c[1];
                const den = dx * dx + dy * dy;
                // ISO 32000-1 §8.7.4.5.3: si ambos puntos coinciden, el sombreado axial no pinta nada
                // (en patrones de sombreado con /Background, corresponde el color de fondo).
                if (!(den > 0) or !std.math.isFinite(den)) {
                    for (out) |*o| inst.setBg(o);
                    return;
                }
                const inv_den = 1.0 / den;
                const m = inst.inv;
                // s(x) = s0 + (x - x0) * ds (lineal en x: 8 píxeles a la vez con SIMD)
                const px0 = @as(f64, @floatFromInt(x0)) + 0.5;
                const p0 = m.apply(px0, py);
                const s0 = ((p0[0] - c[0]) * dx + (p0[1] - c[1]) * dy) * inv_den;
                const ds = (m.a * dx + m.b * dy) * inv_den;
                if (!std.math.isFinite(s0) or !std.math.isFinite(ds)) {
                    for (out) |*o| inst.setBg(o);
                    return;
                }
                const zero: RF = @splat(0);
                const one: RF = @splat(1);
                const scale_lut: RF = @splat(LUT_N - 1);
                const offs = RF{ 0, 1, 2, 3, 4, 5, 6, 7 };
                const ds_v: RF = @splat(ds);
                var jb: usize = 0;
                while (jb + RL <= out.len) : (jb += RL) {
                    const base_s: RF = @splat(s0 + @as(f64, @floatFromInt(jb)) * ds);
                    const sv = base_s + offs * ds_v;
                    const lt = sv < zero;
                    const gt = sv > one;
                    const sc = @max(zero, @min(sv, one));
                    const fi = sc * scale_lut;
                    const fl = @floor(fi);
                    const fr: @Vector(RL, f32) = @floatCast(fi - fl);
                    inline for (0..RL) |k| {
                        if ((lt[k] and !sh.extend[0]) or (gt[k] and !sh.extend[1])) {
                            inst.setBg(&out[jb + k]);
                        } else {
                            const idx_l: usize = @intFromFloat(fl[k]);
                            if (idx_l >= LUT_N - 1) {
                                const l = sh.lut[LUT_N - 1];
                                out[jb + k] = .{ l[0], l[1], l[2], 1 };
                            } else {
                                const la = sh.lut[idx_l];
                                const lb = sh.lut[idx_l + 1];
                                const fv = fr[k];
                                out[jb + k] = .{ la[0] + (lb[0] - la[0]) * fv, la[1] + (lb[1] - la[1]) * fv, la[2] + (lb[2] - la[2]) * fv, 1 };
                            }
                        }
                    }
                }
                for (out[jb..], jb..) |*o, j| {
                    var s = s0 + @as(f64, @floatFromInt(j)) * ds;
                    if (s < 0) {
                        if (!sh.extend[0]) {
                            inst.setBg(o);
                            continue;
                        }
                        s = 0;
                    } else if (s > 1) {
                        if (!sh.extend[1]) {
                            inst.setBg(o);
                            continue;
                        }
                        s = 1;
                    }
                    const fi = s * (LUT_N - 1);
                    const idx_l: usize = @intFromFloat(@floor(fi));
                    if (idx_l >= LUT_N - 1) {
                        const l = sh.lut[LUT_N - 1];
                        o.* = .{ l[0], l[1], l[2], 1 };
                    } else {
                        const la = sh.lut[idx_l];
                        const lb = sh.lut[idx_l + 1];
                        const fv: f32 = @floatCast(fi - @floor(fi));
                        o.* = .{ la[0] + (lb[0] - la[0]) * fv, la[1] + (lb[1] - la[1]) * fv, la[2] + (lb[2] - la[2]) * fv, 1 };
                    }
                }
            },
            3 => {
                // de 8 en 8 con vectores (mismas operaciones por píxel); el resto, uno a uno
                var jb: usize = 0;
                while (jb + RL <= out.len) : (jb += RL) {
                    if (!radialRow8(inst, py, x0 + @as(i32, @intCast(jb)), out[jb..][0..RL])) break;
                }
                for (out[jb..], jb..) |*o, j| {
                    const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(j)))) + 0.5;
                    const p = inst.inv.apply(px, py);
                    const s = radialS(sh, p[0], p[1]) orelse {
                        inst.setBg(o);
                        continue;
                    };
                    const rgb = sh.lutAt(sh.domain[0] + s * (sh.domain[1] - sh.domain[0]));
                    o.* = .{ rgb[0], rgb[1], rgb[2], 1 };
                }
            },
            else => for (out) |*o| inst.setBg(o),
        }
    }
};

const RL = 8;
const RF = @Vector(RL, f64);
const RB = @Vector(RL, bool);

inline fn andB(a: RB, b: RB) RB {
    return @select(bool, a, b, @as(RB, @splat(false)));
}
inline fn orB(a: RB, b: RB) RB {
    return @select(bool, a, @as(RB, @splat(true)), b);
}
inline fn notB(a: RB) RB {
    return @select(bool, a, @as(RB, @splat(false)), @as(RB, @splat(true)));
}

/// Como el bucle del tipo 3 en compute para RL píxeles seguidos (desde x0), con las mismas
/// operaciones por píxel que radialS y lutAt (resultado idéntico). false si no aplica.
fn radialRow8(inst: *const Inst, py: f64, x0: i32, out: *[RL][4]f32) bool {
    const sh = inst.sh;
    const c = sh.coords;
    const cdx = c[3] - c[0];
    const cdy = c[4] - c[1];
    const dr = c[5] - c[2];
    const r0 = c[2];
    const a = cdx * cdx + cdy * cdy - dr * dr;
    var px: RF = undefined;
    inline for (0..RL) |k| px[k] = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(k)))) + 0.5;
    const m = inst.inv;
    const pyv: RF = @splat(py);
    // como Matrix.apply
    const x = @as(RF, @splat(m.a)) * px + @as(RF, @splat(m.c)) * pyv + @as(RF, @splat(m.e));
    const y = @as(RF, @splat(m.b)) * px + @as(RF, @splat(m.d)) * pyv + @as(RF, @splat(m.f));
    const pdx = x - @as(RF, @splat(c[0]));
    const pdy = y - @as(RF, @splat(c[1]));
    const zero: RF = @splat(0);
    const one: RF = @splat(1);
    var res: RF = zero;
    var done: RB = @splat(false);
    if (cdx == 0 and cdy == 0 and r0 == 0 and dr > 0) {
        // Caso concéntrico desde radio 0 (frecuente en máscaras y halos radiales): s = dist / r1.
        const dist = @sqrt(pdx * pdx + pdy * pdy);
        const s = dist * @as(RF, @splat(1.0 / dr));
        const finite = s == s;
        if (sh.extend[1]) {
            res = @min(s, one);
            done = finite;
        } else {
            const ok = notB(s > one);
            res = @select(f64, ok, s, zero);
            done = andB(ok, finite);
        }
    } else {
        const b = pdx * @as(RF, @splat(cdx)) + pdy * @as(RF, @splat(cdy)) + @as(RF, @splat(r0 * dr));
        const cc = pdx * pdx + pdy * pdy - @as(RF, @splat(r0 * r0));
        if (@abs(a) < 1e-12) {
            // Caso tangente (|c1 - c0| == |r1 - r0|): 2*b*s = cc -> s = cc / (2*b)
            const b_ok = b != zero;
            const sv = @select(f64, b_ok, cc / (@as(RF, @splat(2.0)) * b), zero);
            const finite = sv == sv;
            const back = @as(RF, @splat(r0)) + sv * @as(RF, @splat(dr)) < zero;
            const lt = sv < zero;
            const gt = sv > one;
            var take = andB(notB(lt), notB(gt));
            if (sh.extend[0]) take = orB(take, lt);
            if (sh.extend[1]) take = orB(take, gt);
            done = andB(andB(andB(take, notB(back)), b_ok), finite);
            res = @select(f64, lt, zero, @select(f64, gt, one, sv));
        } else {
            const av: RF = @splat(a);
            const disc = b * b - av * cc;
            const real = notB(disc < zero);
            const sq = @sqrt(@select(f64, real, disc, zero));
            const s1 = (b + sq) / av;
            const s2 = (b - sq) / av;
            const cand = [2]RF{ @max(s1, s2), @min(s1, s2) };
            inline for (cand) |sv| {
                const back = @as(RF, @splat(r0)) + sv * @as(RF, @splat(dr)) < zero;
                const lt = sv < zero;
                const gt = sv > one;
                const mid = andB(notB(lt), notB(gt));
                var take = mid;
                if (sh.extend[0]) take = orB(take, lt);
                if (sh.extend[1]) take = orB(take, gt);
                take = andB(andB(take, notB(back)), notB(done));
                const val = @select(f64, lt, zero, @select(f64, gt, one, sv));
                res = @select(f64, take, val, res);
                done = orB(done, take);
            }
            done = andB(done, real);
        }
    }
    // lutAt con t = d0 + s*(d1-d0) -> u = s si d1 != d0
    const u = if (sh.domain[1] != sh.domain[0]) @max(zero, @min(res, one)) else zero;
    const fi = u * @as(RF, @splat(LUT_N - 1));
    const fl = @floor(fi);
    const fr: @Vector(RL, f32) = @floatCast(fi - fl);
    inline for (0..RL) |k| {
        if (!done[k]) {
            inst.setBg(&out[k]);
        } else {
            const i: usize = @intFromFloat(fl[k]);
            if (i >= LUT_N - 1) {
                const l = sh.lut[LUT_N - 1];
                out[k] = .{ l[0], l[1], l[2], 1 };
            } else {
                const la = sh.lut[i];
                const lb = sh.lut[i + 1];
                const f = fr[k];
                out[k] = .{ la[0] + (lb[0] - la[0]) * f, la[1] + (lb[1] - la[1]) * f, la[2] + (lb[2] - la[2]) * f, 1 };
            }
        }
    }
    return true;
}

fn radialS(sh: *const Shading, x: f64, y: f64) ?f64 {
    const c = sh.coords;
    const cdx = c[3] - c[0];
    const cdy = c[4] - c[1];
    const dr = c[5] - c[2];
    const pdx = x - c[0];
    const pdy = y - c[1];
    const r0 = c[2];
    const a = cdx * cdx + cdy * cdy - dr * dr;
    const b = pdx * cdx + pdy * cdy + r0 * dr;
    const cc = pdx * pdx + pdy * pdy - r0 * r0;
    var cand: [2]f64 = undefined;
    var nc: usize = 0;
    if (@abs(a) < 1e-12) {
        if (b == 0) return null;
        cand[0] = cc / (2 * b);
        nc = 1;
    } else {
        const disc = b * b - a * cc;
        if (disc < 0) return null;
        const sq = @sqrt(disc);
        const s1 = (b + sq) / a;
        const s2 = (b - sq) / a;
        cand[0] = @max(s1, s2);
        cand[1] = @min(s1, s2);
        nc = 2;
    }
    for (cand[0..nc]) |s| {
        if (r0 + s * dr < 0) continue;
        if (s < 0) {
            if (sh.extend[0]) return 0 else continue;
        }
        if (s > 1) {
            if (sh.extend[1]) return 1 else continue;
        }
        return s;
    }
    return null;
}

/// Color (rgb) de las salidas de una función. Si da menos que componentes tiene el espacio de color,
/// las que faltan valen 0.
inline fn outRGB(sh: *const Shading, v: []const f64) [3]f32 {
    if (sh.cs.* == .rgb and v.len >= 3) return .{ @floatCast(clamp01(v[0])), @floatCast(clamp01(v[1])), @floatCast(clamp01(v[2])) };
    const n = sh.cs.ncomps();
    if (v.len >= n) return sh.cs.toRGB(v[0..n]);
    var c = [_]f64{0} ** color.MAX_COMPS;
    @memcpy(c[0..v.len], v);
    return sh.cs.toRGB(c[0..n]);
}

fn evalPoints(sh: *const Shading, pts: []const f64, idx: []const u16, out: [][4]f32) void {
    const k = idx.len;
    const ncs = sh.cs.ncomps();
    var res: [128 * color.MAX_COMPS]f64 = undefined;
    if (sh.funcs.len == 1) {
        const f = sh.funcs[0];
        const n = f.n;
        if (n * k > res.len) return;
        f.evalMany(pts, res[0 .. n * k], k);
        for (0..k) |j| {
            const rgb = outRGB(sh, res[j * n ..][0..n]);
            out[idx[j]] = .{ rgb[0], rgb[1], rgb[2], 1 };
        }
    } else {
        // Evaluar cada función del array por lotes con evalMany (SIMD/JIT) en lugar de 1 píxel a la vez.
        const nf = @min(sh.funcs.len, color.MAX_COMPS);
        var comps_all: [128][color.MAX_COMPS]f64 = undefined;
        var fbuf: [128 * color.MAX_COMPS]f64 = undefined;
        for (sh.funcs[0..nf], 0..) |f, fi| {
            if (f.n * k <= fbuf.len) {
                f.evalMany(pts, fbuf[0 .. f.n * k], k);
                for (0..k) |j| comps_all[j][fi] = fbuf[j * f.n];
            } else {
                var o: [color.MAX_COMPS]f64 = undefined;
                for (0..k) |j| {
                    f.eval(pts[2 * j ..][0..2], o[0..f.n]);
                    comps_all[j][fi] = o[0];
                }
            }
        }
        for (0..k) |j| {
            const rgb = sh.cs.toRGB(comps_all[j][0..ncs]);
            out[idx[j]] = .{ rgb[0], rgb[1], rgb[2], 1 };
        }
    }
}

inline fn clamp01(v: f64) f64 {
    return if (v > 1) 1 else if (v > 0) v else 0;
}

inline fn to8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
}

threadlocal var tl_band_f: []f64 = &.{};
threadlocal var tl_band_i: []u32 = &.{};

fn bandBuf(comptime T: type, slot: *[]T, n: usize) ?[]T {
    if (slot.len < n) {
        if (slot.len > 0) @import("../heap.zig").page.free(slot.*);
        slot.* = &.{};
        slot.* = @import("../heap.zig").page.alloc(T, n) catch return null;
    }
    return slot.*[0..n];
}

/// Sombreado tipo 1 con una función PostScript compilada por evalStream: cada hilo pide
/// píxeles de un contador común y escribe los colores según le llegan.
const SJob = struct {
    inst: *const Inst,
    buf: []u8,
    c: *const psc.Compiled,
    cur: std.atomic.Value(usize) = .init(0),

    const PB = 256; // píxeles por petición al contador

    fn run(j: *SJob, _: usize) void {
        const f = j.inst.sh.funcs[0];
        j.c.evalStream(.{ .ctx = j, .pull = pull, .push = push }, f.domain[0 .. 2 * f.m]);
    }

    fn pull(ctx: *anyopaque, in: []f64, ids: []u32) usize {
        const j: *SJob = @ptrCast(@alignCast(ctx));
        const sh = j.inst.sh;
        const r = j.inst.region;
        const ww = r.w();
        const area = r.area();
        var k: usize = 0;
        while (k + PB <= ids.len) {
            const p0 = j.cur.fetchAdd(PB, .monotonic);
            if (p0 >= area) break;
            for (p0..@min(p0 + PB, area)) |pi| {
                const yi = pi / ww;
                const xi = pi % ww;
                const py = @as(f64, @floatFromInt(r.y0 + @as(i32, @intCast(yi)))) + 0.5;
                const px = @as(f64, @floatFromInt(r.x0 + @as(i32, @intCast(xi)))) + 0.5;
                const p = j.inst.domainPoint(px, py);
                if (p[0] >= sh.domain[0] and p[0] <= sh.domain[1] and p[1] >= sh.domain[2] and p[1] <= sh.domain[3]) {
                    in[2 * k] = p[0];
                    in[2 * k + 1] = p[1];
                    ids[k] = @intCast(pi);
                    k += 1;
                } else {
                    var bg: [4]f32 = undefined;
                    j.inst.setBg(&bg);
                    j.buf[pi * 4 ..][0..4].* = .{ to8(bg[0]), to8(bg[1]), to8(bg[2]), to8(bg[3]) };
                }
            }
        }
        return k;
    }

    fn push(ctx: *anyopaque, ids: []const u32, out: []const f64) void {
        const j: *SJob = @ptrCast(@alignCast(ctx));
        const sh = j.inst.sh;
        const f = sh.funcs[0];
        const n = f.n;
        // el rango por puntero: copiar el opcional (520 bytes) en cada componente costaba más
        // que el resto del bucle
        const range: ?[]const f64 = if (f.range) |*rg| rg else null;
        for (ids, 0..) |id, q| {
            var comps: [4]f64 = undefined;
            for (0..n) |k| {
                comps[k] = out[q * n + k];
                if (range) |rg| comps[k] = std.math.clamp(comps[k], rg[2 * k], rg[2 * k + 1]);
            }
            const rgb = outRGB(sh, comps[0..n]);
            j.buf[@as(usize, id) * 4 ..][0..4].* = .{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]), 255 };
        }
    }
};

/// Calcula en paralelo el sombreado sobre la región (para los caros, tipo 1).
fn precompute(gpa: Allocator, inst: *const Inst) ![]u8 {
    const reg = inst.region;
    const w = reg.w();
    const buf = try gpa.alloc(u8, reg.area() * 4);
    if (inst.sh.funcs.len == 1 and inst.sh.funcs[0].n <= 4 and !inst.use_bg) {
        // por bandas de filas: una sola evaluación por banda (los carriles del compilador de
        // PostScript se reparten mejor cuantos más puntos haya)
        const BAND = 4;
        const BJob = struct {
            inst: *const Inst,
            buf: []u8,
            fn run(j: *const @This(), bi: usize) void {
                const sh = j.inst.sh;
                const r = j.inst.region;
                const ww = r.w();
                const ya = bi * BAND;
                const yb = @min(ya + BAND, r.h());
                const np = (yb - ya) * ww;
                const f = sh.funcs[0];
                // memoria de trabajo del hilo, reutilizada entre bandas (pedirla y soltarla al
                // sistema en cada banda cuesta llamadas y fallos de página)
                const mem = bandBuf(f64, &tl_band_f, np * (2 + f.n)) orelse {
                    for (ya..yb) |yi| precomputeRow(j.inst, j.buf, yi);
                    return;
                };
                const idx = bandBuf(u32, &tl_band_i, np) orelse {
                    for (ya..yb) |yi| precomputeRow(j.inst, j.buf, yi);
                    return;
                };
                const pts = mem[0 .. 2 * np];
                const res = mem[2 * np ..];
                var k: usize = 0;
                for (ya..yb) |yi| {
                    const py = @as(f64, @floatFromInt(r.y0 + @as(i32, @intCast(yi)))) + 0.5;
                    for (0..ww) |xi| {
                        const px = @as(f64, @floatFromInt(r.x0 + @as(i32, @intCast(xi)))) + 0.5;
                        const p = j.inst.domainPoint(px, py);
                        const o = j.buf[(yi * ww + xi) * 4 ..][0..4];
                        if (p[0] >= sh.domain[0] and p[0] <= sh.domain[1] and p[1] >= sh.domain[2] and p[1] <= sh.domain[3]) {
                            pts[2 * k] = p[0];
                            pts[2 * k + 1] = p[1];
                            idx[k] = @intCast(yi * ww + xi);
                            k += 1;
                        } else {
                            var bg: [4]f32 = undefined;
                            j.inst.setBg(&bg);
                            o.* = .{ to8(bg[0]), to8(bg[1]), to8(bg[2]), to8(bg[3]) };
                        }
                    }
                }
                if (k == 0) return;
                const n = f.n;
                f.evalMany(pts[0 .. 2 * k], res[0 .. n * k], k);
                for (0..k) |q| {
                    const rgb = outRGB(sh, res[q * n ..][0..n]);
                    j.buf[idx[q] * 4 ..][0..4].* = .{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]), 255 };
                }
            }
        };
        const f0 = inst.sh.funcs[0];
        if (f0.kind == .postscript) if (f0.kind.postscript.compiled) |pc| if (pc.streamable()) {
            // un motor por hilo que va pidiendo píxeles hasta que se acaben (ver evalStream):
            // sin bandas que acaben con pocos carriles ocupados
            var sj = SJob{ .inst = inst, .buf = buf, .c = pc };
            parallel.forEach(parallel.threadCount(), &sj, SJob.run);
            return buf;
        };
        const bj = BJob{ .inst = inst, .buf = buf };
        parallel.forEach((reg.h() + BAND - 1) / BAND, &bj, BJob.run);
        return buf;
    }
    const Job = struct {
        inst: *const Inst,
        buf: []u8,
        fn run(j: *const @This(), yi: usize) void {
            const r = j.inst.region;
            const ww = r.w();
            var tmp: [512][4]f32 = undefined;
            var x: usize = 0;
            while (x < ww) {
                const n: usize = @min(512, ww - x);
                j.inst.compute(r.y0 + @as(i32, @intCast(yi)), r.x0 + @as(i32, @intCast(x)), tmp[0..n]);
                for (0..n) |i| {
                    const p = j.buf[(yi * ww + x + i) * 4 ..][0..4];
                    p.* = .{ to8(tmp[i][0]), to8(tmp[i][1]), to8(tmp[i][2]), to8(tmp[i][3]) };
                }
                x += n;
            }
        }
    };
    _ = w;
    const job = Job{ .inst = inst, .buf = buf };
    parallel.forEach(reg.h(), &job, Job.run);
    return buf;
}

fn precomputeRow(inst: *const Inst, buf: []u8, yi: usize) void {
    const r = inst.region;
    const ww = r.w();
    var tmp: [512][4]f32 = undefined;
    var x: usize = 0;
    while (x < ww) {
        const n: usize = @min(512, ww - x);
        inst.compute(r.y0 + @as(i32, @intCast(yi)), r.x0 + @as(i32, @intCast(x)), tmp[0..n]);
        for (0..n) |i| {
            const p = buf[(yi * ww + x + i) * 4 ..][0..4];
            p.* = .{ to8(tmp[i][0]), to8(tmp[i][1]), to8(tmp[i][2]), to8(tmp[i][3]) };
        }
        x += n;
    }
}

/// Índices de los vértices del triángulo t.
inline fn triIdx(sh: *const Shading, t: usize) [3]usize {
    if (sh.lattice_w == 0) return .{ 3 * t, 3 * t + 1, 3 * t + 2 };
    const w = sh.lattice_w;
    const q = t / 2;
    const row = q / (w - 1);
    const col = q % (w - 1);
    const p = row * w + col;
    return if (t % 2 == 0) .{ p, p + 1, p + w } else .{ p + 1, p + w + 1, p + w };
}

fn triCount(sh: *const Shading) usize {
    if (sh.lattice_w == 0) return sh.verts.len / 3;
    const rows = sh.verts.len / sh.lattice_w;
    if (rows < 2) return 0;
    return (rows - 1) * (sh.lattice_w - 1) * 2;
}

/// Rasteriza los triángulos de una malla muestreando los centros de píxel; el último triángulo
/// que cubre un centro decide su color (orden del fichero). Los triángulos se reparten por
/// bandas horizontales (conservando el orden) y cada banda se dibuja en paralelo.
fn rasterMesh(gpa: Allocator, sh: *const Shading, ctm: Matrix, region: IRect) ![]u8 {
    const tq = std.time.nanoTimestamp();
    defer interp.dbg("malla: rasterizar {d} ms", .{@divTrunc(std.time.nanoTimestamp() - tq, 1000000)});
    const buf = try gpa.alloc(u8, region.area() * 4);
    errdefer gpa.free(buf);
    @memset(buf, 0);
    const ntri = triCount(sh);
    if (ntri == 0) return buf;
    // vértices a dispositivo una sola vez
    const dv = try gpa.alloc([2]f32, sh.verts.len);
    defer gpa.free(dv);
    const CHUNK = 65536;
    const XJob = struct {
        sh: *const Shading,
        m: Matrix,
        dv: [][2]f32,
        fn run(j: *const @This(), ci: usize) void {
            const lo = ci * CHUNK;
            const hi = @min(j.dv.len, lo + CHUNK);
            for (lo..hi) |i| {
                const v = j.sh.verts[i];
                const p = j.m.apply(v.x, v.y);
                j.dv[i] = .{ @floatCast(std.math.clamp(p[0], -1e7, 1e7)), @floatCast(std.math.clamp(p[1], -1e7, 1e7)) };
            }
        }
    };
    const xj = XJob{ .sh = sh, .m = ctm, .dv = dv };
    parallel.forEach((dv.len + CHUNK - 1) / CHUNK, &xj, XJob.run);

    const band_h: i32 = 8;
    const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(region.h())) + band_h - 1, band_h));
    const nchunks = (ntri + CHUNK - 1) / CHUNK;
    const counts = try gpa.alloc(u32, nchunks * nb);
    defer gpa.free(counts);
    @memset(counts, 0);
    const Bin = struct {
        sh: *const Shading,
        dv: []const [2]f32,
        region: IRect,
        band_h: i32,
        nb: usize,
        ntri: usize,
        counts: []u32,
        list: []u32 = &.{},
        fn bands(j: *const @This(), t: usize) ?[2]usize {
            const ix = triIdx(j.sh, t);
            const a = j.dv[ix[0]];
            const b = j.dv[ix[1]];
            const c = j.dv[ix[2]];
            const miny = @min(a[1], @min(b[1], c[1]));
            const maxy = @max(a[1], @max(b[1], c[1]));
            const minx = @min(a[0], @min(b[0], c[0]));
            const maxx = @max(a[0], @max(b[0], c[0]));
            const r = j.region;
            // centros de píxel cubiertos posibles
            const ys = @max(@as(f32, @floatFromInt(r.y0)), @ceil(miny - 0.5));
            const ye = @min(@as(f32, @floatFromInt(r.y1 - 1)), @floor(maxy - 0.5));
            if (!(ys <= ye)) return null;
            if (!(@ceil(minx - 0.5) <= @floor(maxx - 0.5)) or maxx < @as(f32, @floatFromInt(r.x0)) or minx > @as(f32, @floatFromInt(r.x1))) return null;
            const b0: usize = @intCast(@divTrunc(@as(i32, @intFromFloat(ys)) - r.y0, j.band_h));
            const b1: usize = @intCast(@divTrunc(@as(i32, @intFromFloat(ye)) - r.y0, j.band_h));
            return .{ b0, @min(b1, j.nb - 1) };
        }
        fn count(j: *const @This(), ci: usize) void {
            const lo = ci * CHUNK;
            const hi = @min(j.ntri, lo + CHUNK);
            const cnt = j.counts[ci * j.nb ..][0..j.nb];
            for (lo..hi) |t| {
                const br = j.bands(t) orelse continue;
                for (br[0]..br[1] + 1) |b| cnt[b] += 1;
            }
        }
        fn fill(j: *const @This(), ci: usize) void {
            const lo = ci * CHUNK;
            const hi = @min(j.ntri, lo + CHUNK);
            const off = j.counts[ci * j.nb ..][0..j.nb];
            for (lo..hi) |t| {
                const br = j.bands(t) orelse continue;
                for (br[0]..br[1] + 1) |b| {
                    j.list[off[b]] = @intCast(t);
                    off[b] += 1;
                }
            }
        }
    };
    var bin = Bin{ .sh = sh, .dv = dv, .region = region, .band_h = band_h, .nb = nb, .ntri = ntri, .counts = counts };
    parallel.forEach(nchunks, &bin, Bin.count);
    var total: usize = 0;
    for (counts) |v| total +|= v;
    // Si hay solapamiento masivo entre bandas (p. ej. 400k triángulos a página completa),
    // evitar reservar cientos de MB para `list`: cada banda recorre en orden inverso directo
    // y corta en cuanto pinta sus píxeles (100 % exacto porque gana el último triángulo).
    const use_list = total <= 8_000_000;
    const band_start: []u32 = if (use_list) try gpa.alloc(u32, nb + 1) else &.{};
    defer if (use_list) gpa.free(band_start);
    const list: []u32 = if (use_list) try gpa.alloc(u32, total) else &.{};
    defer if (use_list) gpa.free(list);
    if (use_list) {
        // desplazamientos: banda por banda, trozo por trozo (conserva el orden)
        var off: usize = 0;
        for (0..nb) |b| {
            band_start[b] = @intCast(off);
            for (0..nchunks) |ci| {
                const v = counts[ci * nb + b];
                counts[ci * nb + b] = @intCast(off);
                off += v;
            }
        }
        band_start[nb] = @intCast(off);
        bin.list = list;
        parallel.forEach(nchunks, &bin, Bin.fill);
    }

    const Job = struct {
        sh: *const Shading,
        dv: []const [2]f32,
        region: IRect,
        buf: []u8,
        band_h: i32,
        ntri: usize,
        use_list: bool,
        list: []const u32,
        band_start: []const u32,
        fn run(j: *const @This(), bi: usize) void {
            const reg = j.region;
            const by0 = reg.y0 + @as(i32, @intCast(bi)) * j.band_h;
            const by1 = @min(reg.y1, by0 + j.band_h);
            const w = reg.w();
            if (w == 0 or by0 >= by1) return;
            const bh_cur: usize = @intCast(by1 - by0);
            const exact_bits = w <= 4096;
            const bw: usize = if (exact_bits) 64 else @max(@as(usize, 1), (w + 63) / 64);
            const nbuck: usize = (w + bw - 1) / bw;
            // Nivel 1 (w <= 4096): 1 bit por píxel sin pintar (4 KB en pila); si w > 4096, contador por bloque.
            var pix_bits: [8][64]u64 = undefined;
            var b_rem: [8][64]u32 = undefined;
            var row_bits: [8]u64 = .{0} ** 8;
            for (0..bh_cur) |ry| {
                var mask: u64 = 0;
                for (0..nbuck) |bk| {
                    const bx0 = bk * bw;
                    const bx1 = @min(w, bx0 + bw);
                    const cnt = bx1 - bx0;
                    if (exact_bits) {
                        pix_bits[ry][bk] = if (cnt >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(cnt)) - 1;
                    } else {
                        b_rem[ry][bk] = @intCast(cnt);
                    }
                    mask |= (@as(u64, 1) << @intCast(bk));
                }
                row_bits[ry] = mask;
            }
            var band_bits: u64 = row_bits[0];
            var band_rem: usize = bh_cur * w;

            const start: usize = if (j.use_list) j.band_start[bi] else 0;
            var idx: usize = if (j.use_list) j.band_start[bi + 1] else j.ntri;
            while (idx > start and band_rem > 0) {
                idx -= 1;
                const tu: usize = if (j.use_list) j.list[idx] else idx;
                const ix = triIdx(j.sh, tu);
                const a = j.dv[ix[0]];
                const b = j.dv[ix[1]];
                const c = j.dv[ix[2]];
                const miny = @min(a[1], @min(b[1], c[1]));
                const maxy = @max(a[1], @max(b[1], c[1]));
                const minx = @min(a[0], @min(b[0], c[0]));
                const maxx = @max(a[0], @max(b[0], c[0]));
                if (!(std.math.isFinite(miny) and std.math.isFinite(maxy) and std.math.isFinite(minx) and std.math.isFinite(maxx))) continue;
                const ys = @max(by0, @as(i32, @intFromFloat(std.math.clamp(@ceil(miny - 0.5), -1e7, 1e7))));
                const ye = @min(by1 - 1, @as(i32, @intFromFloat(std.math.clamp(@floor(maxy - 0.5), -1e7, 1e7))));
                if (ys > ye) continue;
                const xs = @max(reg.x0, @as(i32, @intFromFloat(std.math.clamp(@ceil(minx - 0.5), -1e7, 1e7))));
                const xe = @min(reg.x1 - 1, @as(i32, @intFromFloat(std.math.clamp(@floor(maxx - 0.5), -1e7, 1e7))));
                if (xs > xe) continue;
                const bk0: usize = @as(usize, @intCast(xs - reg.x0)) / bw;
                const bk1: usize = @as(usize, @intCast(xe - reg.x0)) / bw;
                const hi_mask: u64 = if (bk1 >= 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bk1 + 1)) - 1;
                const lo_mask: u64 = (@as(u64, 1) << @intCast(bk0)) - 1;
                const tri_mask: u64 = hi_mask & ~lo_mask;
                if ((band_bits & tri_mask) == 0) continue;
                const den = (b[1] - c[1]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[1] - c[1]);
                if (den == 0 or !std.math.isFinite(den)) continue;
                const inv = 1.0 / den;
                // Pendientes horizontales de las 3 baricéntricas: l_k(px, py) = A_k * px + C_k(py).
                const a1 = (b[1] - c[1]) * inv;
                const a2 = (c[1] - a[1]) * inv;
                const a3 = -(a1 + a2);
                const va = j.sh.verts[ix[0]].c;
                const vb = j.sh.verts[ix[1]].c;
                const vc = j.sh.verts[ix[2]].c;
                const eps: f32 = -1e-6;
                const eps_span: f32 = -1e-5;
                var y = ys;
                while (y <= ye) : (y += 1) {
                    const ry: usize = @intCast(y - by0);
                    if ((row_bits[ry] & tri_mask) == 0) continue;
                    const py = @as(f32, @floatFromInt(y)) + 0.5;
                    // Intervalo horizontal exacto [sx0, sx1] donde l1, l2, l3 >= eps_span.
                    const c1 = (-c[0] * (b[1] - c[1]) + (c[0] - b[0]) * (py - c[1])) * inv;
                    const c2 = (-c[0] * (c[1] - a[1]) + (a[0] - c[0]) * (py - c[1])) * inv;
                    const c3 = 1.0 - c1 - c2;
                    var lo_x: f32 = @as(f32, @floatFromInt(xs)) + 0.5;
                    var hi_x: f32 = @as(f32, @floatFromInt(xe)) + 0.5;
                    if (a1 > 0) {
                        lo_x = @max(lo_x, (eps_span - c1) / a1);
                    } else if (a1 < 0) {
                        hi_x = @min(hi_x, (eps_span - c1) / a1);
                    } else if (c1 < eps_span) continue;
                    if (a2 > 0) {
                        lo_x = @max(lo_x, (eps_span - c2) / a2);
                    } else if (a2 < 0) {
                        hi_x = @min(hi_x, (eps_span - c2) / a2);
                    } else if (c2 < eps_span) continue;
                    if (a3 > 0) {
                        lo_x = @max(lo_x, (eps_span - c3) / a3);
                    } else if (a3 < 0) {
                        hi_x = @min(hi_x, (eps_span - c3) / a3);
                    } else if (c3 < eps_span) continue;
                    if (!(lo_x <= hi_x) or !std.math.isFinite(lo_x) or !std.math.isFinite(hi_x)) continue;
                    const sx0 = @max(xs, @as(i32, @intFromFloat(std.math.clamp(@ceil(lo_x - 0.5), -1e7, 1e7))));
                    const sx1 = @min(xe, @as(i32, @intFromFloat(std.math.clamp(@floor(hi_x - 0.5), -1e7, 1e7))));
                    if (sx0 > sx1) continue;

                    const sb0: usize = @as(usize, @intCast(sx0 - reg.x0)) / bw;
                    const sb1: usize = @as(usize, @intCast(sx1 - reg.x0)) / bw;
                    const shi_m: u64 = if (sb1 >= 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(sb1 + 1)) - 1;
                    const slo_m: u64 = (@as(u64, 1) << @intCast(sb0)) - 1;
                    var active = row_bits[ry] & (shi_m & ~slo_m);
                    if (active == 0) continue;
                    const row_off = @as(usize, @intCast(y - reg.y0)) * w;
                    if (exact_bits) {
                        while (active != 0) {
                            const bk: u6 = @intCast(@ctz(active));
                            active &= active - 1;
                            const base_x = reg.x0 + @as(i32, @intCast(@as(usize, bk) * 64));
                            const seg_x0 = @max(sx0, base_x);
                            const seg_x1 = @min(sx1, base_x + 63);
                            const bit0: u6 = @intCast(seg_x0 - base_x);
                            const bit1: u6 = @intCast(seg_x1 - base_x);
                            const w_hi: u64 = if (bit1 == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(@as(u7, bit1) + 1)) - 1;
                            const w_lo: u64 = (@as(u64, 1) << bit0) - 1;
                            var bits = pix_bits[ry][bk] & (w_hi & ~w_lo);
                            if (bits == 0) continue;
                            var cleared: u64 = 0;
                            while (bits != 0) {
                                const bt: u6 = @intCast(@ctz(bits));
                                bits &= bits - 1;
                                const x = base_x + @as(i32, bt);
                                const px = @as(f32, @floatFromInt(x)) + 0.5;
                                const l1 = ((b[1] - c[1]) * (px - c[0]) + (c[0] - b[0]) * (py - c[1])) * inv;
                                const l2 = ((c[1] - a[1]) * (px - c[0]) + (a[0] - c[0]) * (py - c[1])) * inv;
                                const l3 = 1 - l1 - l2;
                                if (l1 < eps or l2 < eps or l3 < eps) continue;
                                var rgb: [3]f32 = undefined;
                                if (j.sh.mesh_func) {
                                    rgb = j.sh.lutAt(l1 * va[0] + l2 * vb[0] + l3 * vc[0]);
                                } else if (j.sh.mesh_cie) {
                                    const raw = [3]f64{
                                        @as(f64, l1 * va[0] + l2 * vb[0] + l3 * vc[0]),
                                        @as(f64, l1 * va[1] + l2 * vb[1] + l3 * vc[1]),
                                        @as(f64, l1 * va[2] + l2 * vb[2] + l3 * vc[2]),
                                    };
                                    rgb = j.sh.cs.toRGB(raw[0..j.sh.cs.ncomps()]);
                                } else {
                                    for (0..3) |k| rgb[k] = l1 * va[k] + l2 * vb[k] + l3 * vc[k];
                                }
                                const p = j.buf[(row_off + @as(usize, @intCast(x - reg.x0))) * 4 ..][0..4];
                                p.* = .{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]), 255 };
                                cleared |= (@as(u64, 1) << bt);
                                band_rem -= 1;
                            }
                            if (cleared != 0) {
                                pix_bits[ry][bk] &= ~cleared;
                                if (pix_bits[ry][bk] == 0) {
                                    row_bits[ry] &= ~(@as(u64, 1) << bk);
                                    var bb: u64 = 0;
                                    for (0..bh_cur) |rr| bb |= row_bits[rr];
                                    band_bits = bb;
                                }
                            }
                        }
                    } else {
                        while (active != 0) {
                            const bk: u6 = @intCast(@ctz(active));
                            active &= active - 1;
                            const seg_x0 = @max(sx0, reg.x0 + @as(i32, @intCast(@as(usize, bk) * bw)));
                            const seg_x1 = @min(sx1, reg.x0 + @as(i32, @intCast(@min(w, (@as(usize, bk) + 1) * bw))) - 1);
                            var x = seg_x0;
                            while (x <= seg_x1) : (x += 1) {
                                const p = j.buf[(row_off + @as(usize, @intCast(x - reg.x0))) * 4 ..][0..4];
                                if (p[3] != 0) continue;
                                const px = @as(f32, @floatFromInt(x)) + 0.5;
                                const l1 = ((b[1] - c[1]) * (px - c[0]) + (c[0] - b[0]) * (py - c[1])) * inv;
                                const l2 = ((c[1] - a[1]) * (px - c[0]) + (a[0] - c[0]) * (py - c[1])) * inv;
                                const l3 = 1 - l1 - l2;
                                if (l1 < eps or l2 < eps or l3 < eps) continue;
                                var rgb: [3]f32 = undefined;
                                if (j.sh.mesh_func) {
                                    rgb = j.sh.lutAt(l1 * va[0] + l2 * vb[0] + l3 * vc[0]);
                                } else if (j.sh.mesh_cie) {
                                    const raw = [3]f64{
                                        @as(f64, l1 * va[0] + l2 * vb[0] + l3 * vc[0]),
                                        @as(f64, l1 * va[1] + l2 * vb[1] + l3 * vc[1]),
                                        @as(f64, l1 * va[2] + l2 * vb[2] + l3 * vc[2]),
                                    };
                                    rgb = j.sh.cs.toRGB(raw[0..j.sh.cs.ncomps()]);
                                } else {
                                    for (0..3) |k| rgb[k] = l1 * va[k] + l2 * vb[k] + l3 * vc[k];
                                }
                                p.* = .{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]), 255 };
                                band_rem -= 1;
                                b_rem[ry][bk] -= 1;
                                if (b_rem[ry][bk] == 0) {
                                    row_bits[ry] &= ~(@as(u64, 1) << bk);
                                    var bb: u64 = 0;
                                    for (0..bh_cur) |rr| bb |= row_bits[rr];
                                    band_bits = bb;
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
    };
    const job = Job{ .sh = sh, .dv = dv, .region = region, .buf = buf, .band_h = band_h, .ntri = ntri, .use_list = use_list, .list = list, .band_start = band_start };
    parallel.forEach(nb, &job, Job.run);
    return buf;
}

// ------------------------------------------------------------------ retículas grandes

/// Flujos de retícula (tipo 5) a partir de este tamaño comprimido se leen al rasterizar.
const LAZY_MIN: usize = 1 << 20;

/// Retícula grande con vértices alineados a byte: en vez de guardar la tabla de vértices
/// (20 bytes por vértice, ~3 veces los datos), se guarda cómo leerlos y el flujo se
/// descomprime cuando hace falta rasterizar; coordenadas y colores salen de los bytes.
pub const LatticeSrc = struct {
    stream: *const syn.Stream,
    vpr: usize,
    cb: usize, // bytes por coordenada
    kb: usize, // bytes por componente de color
    ncomp: usize,
    dec: [4 + 2 * color.MAX_COMPS]f64,
    sx: f64,
    sy: f64,
    kmax: f64,

    inline fn stride(ls: *const LatticeSrc) usize {
        return 2 * ls.cb + ls.ncomp * ls.kb;
    }

    inline fn be(p: []const u8, n: usize) u64 {
        var v: u64 = 0;
        for (p[0..n]) |b| v = (v << 8) | b;
        return v;
    }

    /// Posición del vértice i en espacio de usuario (f32, como en la tabla de vértices).
    inline fn pos(ls: *const LatticeSrc, data: []const u8, i: usize, comptime cb: usize) [2]f32 {
        const p = data[i * ls.stride() ..];
        const xv = be(p, cb);
        const yv = be(p[cb..], cb);
        return .{ @floatCast(ls.dec[0] + @as(f64, @floatFromInt(xv)) * ls.sx), @floatCast(ls.dec[2] + @as(f64, @floatFromInt(yv)) * ls.sy) };
    }

    /// Color del vértice i (rgb, o t en [0] con función), igual que parseMesh.
    fn col(ls: *const LatticeSrc, sh: *const Shading, data: []const u8, i: usize) [3]f32 {
        const p = data[i * ls.stride() + 2 * ls.cb ..];
        var comps: [color.MAX_COMPS]f64 = undefined;
        for (0..ls.ncomp) |k| {
            const cv = be(p[k * ls.kb ..], ls.kb);
            comps[k] = ls.dec[4 + 2 * k] + @as(f64, @floatFromInt(cv)) * (ls.dec[5 + 2 * k] - ls.dec[4 + 2 * k]) / ls.kmax;
        }
        if (sh.mesh_func) return .{ @floatCast(comps[0]), 0, 0 };
        if (sh.mesh_cie) return .{
            @floatCast(comps[0]),
            if (ls.ncomp > 1) @floatCast(comps[1]) else 0,
            if (ls.ncomp > 2) @floatCast(comps[2]) else 0,
        };
        return sh.cs.toRGB(comps[0..ls.ncomp]);
    }

    /// Vértice i en dispositivo, como lo deja rasterMesh (transformado en f64, recortado, f32).
    inline fn dev(ls: *const LatticeSrc, data: []const u8, i: usize, m: Matrix, comptime cb: usize) [2]f32 {
        const v = ls.pos(data, i, cb);
        const p = m.apply(v[0], v[1]);
        return .{ @floatCast(std.math.clamp(p[0], -1e7, 1e7)), @floatCast(std.math.clamp(p[1], -1e7, 1e7)) };
    }
};

/// ¿Se puede leer esta retícula al vuelo? (tipo 5, flujo grande, campos múltiplos de 8 bits)
fn latticeSrc(r: *interp.Renderer, sh: *const Shading, d: Dict, s: *const syn.Stream) !?*const LatticeSrc {
    if (s.raw.len < LAZY_MIN) return null;
    const doc = r.doc;
    const bpcoord: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerCoordinate", 16), 1, 32));
    const bpcomp: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerComponent", 8), 1, 16));
    if (bpcoord % 8 != 0 or bpcomp % 8 != 0) return null;
    const ncomp: usize = if (sh.mesh_func) 1 else sh.cs.ncomps();
    var dec: [4 + 2 * color.MAX_COMPS]f64 = undefined;
    const nd = readNums(doc, d.get("Decode") orelse .null, &dec);
    if (nd < 4 + 2 * ncomp) return error.Bad;
    const cmax: f64 = @floatFromInt((@as(u64, 1) << @intCast(bpcoord)) - 1);
    const kmax: f64 = @floatFromInt((@as(u64, 1) << @intCast(bpcomp)) - 1);
    const ls = try r.arena().create(LatticeSrc);
    ls.* = .{
        .stream = s,
        .vpr = @intCast(std.math.clamp(doc.getInt(d, "VerticesPerRow", 2), 2, 1 << 24)),
        .cb = bpcoord / 8,
        .kb = bpcomp / 8,
        .ncomp = ncomp,
        .dec = dec,
        .sx = (dec[1] - dec[0]) / cmax,
        .sy = (dec[3] - dec[2]) / cmax,
        .kmax = kmax,
    };
    return ls;
}

/// Rasteriza una retícula leída al vuelo, con el mismo resultado que rasterMesh: cada centro
/// de píxel toma el color del último triángulo (en orden del fichero) que lo cubre.
/// El flujo se descomprime por olas (pinflate) y se rasteriza por tandas de filas sin guardarlo
/// entero (ver LatRaster).
fn rasterLattice(r: *interp.Renderer, sh: *const Shading, ls: *const LatticeSrc, ctm: Matrix, region: IRect) ![]u8 {
    const gpa = r.gpa;
    const tq = std.time.nanoTimestamp();
    const buf = try gpa.alloc(u8, region.area() * 4);
    errdefer gpa.free(buf);
    @memset(buf, 0);
    var lr = LatRaster{ .sh = sh, .ls = ls, .m = ctm, .region = region, .buf = buf, .gpa = gpa };
    defer lr.deinit();
    // gris o RGB de 8 bits: cada canal depende de una sola componente, así que su valor
    // (el mismo que daría toRGB) sale de una tabla de 256 entradas
    var clut: [3][256]f32 = undefined;
    const nc: usize = switch (sh.cs.*) {
        .gray => 1,
        .rgb => 3,
        else => 0,
    };
    if (ls.kb == 1 and !sh.mesh_func and nc == ls.ncomp) {
        for (0..256) |v| {
            for (0..nc) |k| {
                var comps = [_]f64{0} ** color.MAX_COMPS;
                comps[k] = ls.dec[4 + 2 * k] + @as(f64, @floatFromInt(v)) * (ls.dec[5 + 2 * k] - ls.dec[4 + 2 * k]) / ls.kmax;
                const rgb = sh.cs.toRGB(comps[0..nc]);
                if (nc == 3) {
                    clut[k][v] = rgb[k];
                } else {
                    for (0..3) |q| clut[q][v] = rgb[q];
                }
            }
        }
        lr.clut = &clut;
        lr.clut_n = nc;
    }
    const s = ls.stream;
    const LAT_MAX_OUT: usize = 512 << 20;
    var streamed = false;
    if (canStream(r.doc, s)) {
        const start = @import("../inflate.zig").skipZlibHeader(s.raw);
        if (pinflate.runOpts(gpa, s.raw[start..], &lr, .{ .max_out = LAT_MAX_OUT })) |_| {
            streamed = true;
        } else |e| {
            if (e == error.OutOfMemory) return e;
            if (e == error.TooBig) {
                streamed = true;
            } else {
                // se empieza de nuevo por el camino general (más tolerante)
                lr.reset();
            }
        }
    }
    if (!streamed) {
        const data = r.doc.decodeStreamRaw(s, gpa, LAT_MAX_OUT) catch |e| {
            if (e == error.OutOfMemory) return e;
            return buf;
        };
        defer gpa.free(data);
        var k: usize = 0;
        while (k < data.len) : (k += LatRaster.BATCH) try lr.consume(data[k..@min(data.len, k + LatRaster.BATCH)]);
    }
    try lr.flush();
    // el flujo comprimido (proyectado del fichero) ya no hace falta en memoria del proceso
    platform.releasePages(s.raw);
    interp.dbg("malla: retícula al vuelo{s}, {d} ms ({d} filas)", .{ if (streamed) " (por olas)" else "", @divTrunc(std.time.nanoTimestamp() - tq, 1000000), lr.row0 + 1 });
    return buf;
}

/// ¿Se puede descomprimir por olas sin pasar por decodeStream? (solo Flate, sin parámetros)
fn canStream(doc: anytype, s: *const syn.Stream) bool {
    if (s.raw.len < (4 << 20)) return false;
    if (doc.crypt) |c| if (c.needsStreamDecrypt(s)) return false;
    if (s.dict.get("DecodeParms") != null or s.dict.get("DP") != null) return false;
    var f = doc.resolve(s.dict.get("Filter") orelse s.dict.get("F") orelse return false);
    if (f.getArray()) |a| {
        if (a.len != 1) return false;
        f = doc.resolve(a[0]);
    }
    const n = f.getName() orelse return false;
    return std.mem.eql(u8, n, "FlateDecode") or std.mem.eql(u8, n, "Fl");
}

/// Rasterizado por tandas de una retícula. En `pend` quedan los bytes desde la fila `row0`
/// (la última fila de la tanda anterior hace falta para las celdas siguientes).
/// Por tanda: 1) en paralelo por filas, los vértices a dispositivo, sus colores y, por tramos
/// de SEG celdas, el intervalo vertical que ocupan; 2) en paralelo por franjas horizontales
/// del resultado: cada franja recorre los triángulos en orden del fichero (saltando los tramos
/// que no la tocan) y pinta los centros cubiertos. Cada píxel es de una sola franja, así que
/// gana el último triángulo sin atómicos ni listas.
const LatRaster = struct {
    sh: *const Shading,
    ls: *const LatticeSrc,
    m: Matrix,
    region: IRect,
    buf: []u8,
    gpa: Allocator,
    pend: std.ArrayList(u8) = .empty,
    row0: usize = 0,
    dx: std.ArrayList(f32) = .empty, // vértices de la tanda en dispositivo: x
    dy: std.ArrayList(f32) = .empty, // y
    // y sus colores (como Vertex.c), por canales
    cr: std.ArrayList(f32) = .empty,
    cg: std.ArrayList(f32) = .empty,
    cb: std.ArrayList(f32) = .empty,
    seg: std.ArrayList([4]f32) = .empty, // por fila y tramo: y mínima y máxima, x mínima y máxima
    cnt: std.ArrayList(u32) = .empty, // por fila de celdas y franja: tramos (luego desplazamiento)
    zstart: std.ArrayList(u32) = .empty, // inicio de cada franja en `list`
    list: std.ArrayList(u32) = .empty, // tramos (fila * nseg + tramo) de cada franja, en orden
    clut: ?*const [3][256]f32 = null, // gris o RGB con componentes de 8 bits: color por tabla
    clut_n: usize = 0, // componentes (1 gris, 3 RGB)

    const BATCH: usize = 4 << 20;
    const SEG: usize = 8;

    pub fn consume(lr: *LatRaster, bytes: []const u8) !void {
        try lr.pend.appendSlice(lr.gpa, bytes);
        if (lr.pend.items.len >= BATCH) try lr.flush();
    }

    fn deinit(lr: *LatRaster) void {
        lr.pend.deinit(lr.gpa);
        lr.dx.deinit(lr.gpa);
        lr.dy.deinit(lr.gpa);
        lr.cr.deinit(lr.gpa);
        lr.cg.deinit(lr.gpa);
        lr.cb.deinit(lr.gpa);
        lr.seg.deinit(lr.gpa);
        lr.cnt.deinit(lr.gpa);
        lr.zstart.deinit(lr.gpa);
        lr.list.deinit(lr.gpa);
    }

    fn reset(lr: *LatRaster) void {
        lr.pend.clearRetainingCapacity();
        lr.row0 = 0;
        @memset(lr.buf, 0);
    }

    /// Procesa las filas completas de `pend` y deja solo la última (y lo que sobre).
    fn flush(lr: *LatRaster) !void {
        const w = lr.ls.vpr;
        const rowb = lr.ls.stride() * w;
        const nrows = lr.pend.items.len / rowb;
        if (nrows < 2) return;
        const nseg = (w - 1 + SEG - 1) / SEG;
        try lr.dx.resize(lr.gpa, nrows * w);
        try lr.dy.resize(lr.gpa, nrows * w);
        try lr.cr.resize(lr.gpa, nrows * w);
        try lr.cg.resize(lr.gpa, nrows * w);
        try lr.cb.resize(lr.gpa, nrows * w);
        try lr.seg.resize(lr.gpa, nrows * nseg);
        const prep = Prep{ .lr = lr, .data = lr.pend.items[0 .. nrows * rowb], .nseg = nseg };
        parallel.forEach(nrows, &prep, Prep.run);
        // franjas a lo largo de la mayor extensión de la tanda (una tanda de filas suele ser
        // una banda horizontal: con franjas verticales todos los hilos tienen trabajo); varias
        // por hilo para repartir bien
        var ext = [4]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32) };
        for (lr.seg.items[0 .. nrows * nseg]) |sg| {
            ext[0] = @min(ext[0], sg[0]);
            ext[1] = @max(ext[1], sg[1]);
            ext[2] = @min(ext[2], sg[2]);
            ext[3] = @max(ext[3], sg[3]);
        }
        const reg = lr.region;
        const fr = reg.toRect();
        const ey = @min(ext[1], fr.y1) - @max(ext[0], fr.y0);
        const ex = @min(ext[3], fr.x1) - @max(ext[2], fr.x0);
        const vert = ex > ey;
        const len = if (vert) reg.w() else reg.h();
        const nb = @min(len, @max(1, parallel.threadCount()) * 4);
        const bh = (len + nb - 1) / nb;
        // tramos de cada franja, en orden: recuento por fila de celdas, desplazamientos, relleno
        try lr.cnt.resize(lr.gpa, (nrows - 1) * nb);
        @memset(lr.cnt.items, 0);
        try lr.zstart.resize(lr.gpa, nb + 1);
        var bin = Bin{ .lr = lr, .nseg = nseg, .nb = nb, .bh = bh, .vert = vert };
        parallel.forEach(nrows - 1, &bin, Bin.count);
        var tot: usize = 0;
        for (0..nb) |z| {
            lr.zstart.items[z] = @intCast(tot);
            for (0..nrows - 1) |cr| {
                const v = lr.cnt.items[cr * nb + z];
                lr.cnt.items[cr * nb + z] = @intCast(tot);
                tot += v;
            }
        }
        lr.zstart.items[nb] = @intCast(tot);
        try lr.list.resize(lr.gpa, tot);
        parallel.forEach(nrows - 1, &bin, Bin.fill);
        const bj = Bands{ .lr = lr, .data = lr.pend.items[0 .. nrows * rowb], .nseg = nseg, .bh = bh, .vert = vert };
        parallel.forEach(nb, &bj, Bands.run);
        const keep = lr.pend.items.len - (nrows - 1) * rowb;
        std.mem.copyForwards(u8, lr.pend.items[0..keep], lr.pend.items[(nrows - 1) * rowb ..]);
        lr.pend.items.len = keep;
        lr.row0 += nrows - 1;
    }

    const Prep = struct {
        lr: *const LatRaster,
        data: []const u8,
        nseg: usize,
        fn run(j: *const @This(), row: usize) void {
            switch (j.lr.ls.cb) {
                inline 1, 2, 3, 4 => |cb| j.runN(row, cb),
                else => unreachable,
            }
        }
        fn runN(j: *const @This(), row: usize, comptime cb: usize) void {
            const lr = j.lr;
            const w = lr.ls.vpr;
            const dx = lr.dx.items[row * w ..][0..w];
            const dy = lr.dy.items[row * w ..][0..w];
            // como LatticeSrc.dev, de 4 en 4 (mismas operaciones en f64 y f32)
            const ls = lr.ls;
            const st = ls.stride();
            const D = @Vector(4, f64);
            const F = @Vector(4, f32);
            const m = lr.m;
            var k0: usize = 0;
            while (k0 + 4 <= w) : (k0 += 4) {
                const k = k0;
                var xa: [4]f64 = undefined;
                var ya: [4]f64 = undefined;
                inline for (0..4) |q| {
                    const p = j.data[(row * w + k + q) * st ..];
                    xa[q] = @floatFromInt(LatticeSrc.be(p, cb));
                    ya[q] = @floatFromInt(LatticeSrc.be(p[cb..], cb));
                }
                const ux: F = @floatCast(@as(D, @splat(ls.dec[0])) + @as(D, xa) * @as(D, @splat(ls.sx)));
                const uy: F = @floatCast(@as(D, @splat(ls.dec[2])) + @as(D, ya) * @as(D, @splat(ls.sy)));
                const fx: D = @floatCast(ux);
                const fy: D = @floatCast(uy);
                const px = @as(D, @splat(m.a)) * fx + @as(D, @splat(m.c)) * fy + @as(D, @splat(m.e));
                const py = @as(D, @splat(m.b)) * fx + @as(D, @splat(m.d)) * fy + @as(D, @splat(m.f));
                const lo: D = @splat(-1e7);
                const hi: D = @splat(1e7);
                dx[k..][0..4].* = @as(F, @floatCast(@max(lo, @min(px, hi))));
                dy[k..][0..4].* = @as(F, @floatCast(@max(lo, @min(py, hi))));
            }
            while (k0 < w) : (k0 += 1) {
                const p = ls.dev(j.data, row * w + k0, m, cb);
                dx[k0] = p[0];
                dy[k0] = p[1];
            }
            const cr = lr.cr.items[row * w ..][0..w];
            const cg = lr.cg.items[row * w ..][0..w];
            const cbl = lr.cb.items[row * w ..][0..w];
            if (lr.clut) |t| {
                // gris o RGB de 8 bits: por tabla, de los bytes
                const base = j.data[row * w * st + 2 * ls.cb ..];
                if (lr.clut_n == 3) {
                    for (0..w) |q| {
                        const p = base[q * st ..];
                        cr[q] = t[0][p[0]];
                        cg[q] = t[1][p[1]];
                        cbl[q] = t[2][p[2]];
                    }
                } else {
                    for (0..w) |q| {
                        const p = base[q * st ..];
                        cr[q] = t[0][p[0]];
                        cg[q] = t[1][p[0]];
                        cbl[q] = t[2][p[0]];
                    }
                }
            } else {
                for (0..w) |q| {
                    const c = ls.col(lr.sh, j.data, row * w + q);
                    cr[q] = c[0];
                    cg[q] = c[1];
                    cbl[q] = c[2];
                }
            }
            const seg = lr.seg.items[row * j.nseg ..][0..j.nseg];
            for (seg, 0..) |*sg, si| {
                // vértices de las celdas del tramo: columnas si*SEG ..= (si+1)*SEG
                const k1 = @min(w - 1, (si + 1) * SEG);
                if (k1 == (si + 1) * SEG) {
                    // tramo completo: SEG + 1 vértices (sin NaN: dev los deja acotados)
                    const vx: @Vector(SEG, f32) = dx[si * SEG ..][0..SEG].*;
                    const vy: @Vector(SEG, f32) = dy[si * SEG ..][0..SEG].*;
                    sg.* = .{ @min(@reduce(.Min, vy), dy[k1]), @max(@reduce(.Max, vy), dy[k1]), @min(@reduce(.Min, vx), dx[k1]), @max(@reduce(.Max, vx), dx[k1]) };
                    continue;
                }
                var e = [4]f32{ dy[si * SEG], dy[si * SEG], dx[si * SEG], dx[si * SEG] };
                for (si * SEG + 1..k1 + 1) |k| {
                    e[0] = @min(e[0], dy[k]);
                    e[1] = @max(e[1], dy[k]);
                    e[2] = @min(e[2], dx[k]);
                    e[3] = @max(e[3], dx[k]);
                }
                sg.* = e;
            }
        }
    };

    /// Reparto de los tramos de celdas entre las franjas que tocan.
    const Bin = struct {
        lr: *const LatRaster,
        nseg: usize,
        nb: usize,
        bh: usize,
        vert: bool,
        /// Franjas [z0, z1] que toca el tramo si de la fila de celdas cr.
        fn zones(j: *const @This(), cr: usize, si: usize) ?[2]usize {
            const lr = j.lr;
            const sa = lr.seg.items[cr * j.nseg + si];
            const sb = lr.seg.items[(cr + 1) * j.nseg + si];
            const reg = lr.region;
            const k: usize = if (j.vert) 2 else 0;
            const a0: f32 = @floatFromInt(if (j.vert) reg.x0 else reg.y0);
            const a1: f32 = @floatFromInt(if (j.vert) reg.x1 - 1 else reg.y1 - 1);
            const lo = @max(a0, @ceil(@min(sa[k], sb[k]) - 0.5));
            const hi = @min(a1, @floor(@max(sa[k + 1], sb[k + 1]) - 0.5));
            if (!(lo <= hi)) return null;
            const z0 = @as(usize, @intFromFloat(lo - a0)) / j.bh;
            const z1 = @as(usize, @intFromFloat(hi - a0)) / j.bh;
            return .{ @min(z0, j.nb - 1), @min(z1, j.nb - 1) };
        }
        fn count(j: *const @This(), cr: usize) void {
            const c = j.lr.cnt.items[cr * j.nb ..][0..j.nb];
            for (0..j.nseg) |si| {
                const zr = j.zones(cr, si) orelse continue;
                for (zr[0]..zr[1] + 1) |z| c[z] += 1;
            }
        }
        fn fill(j: *const @This(), cr: usize) void {
            const c = j.lr.cnt.items[cr * j.nb ..][0..j.nb];
            for (0..j.nseg) |si| {
                const zr = j.zones(cr, si) orelse continue;
                for (zr[0]..zr[1] + 1) |z| {
                    j.lr.list.items[c[z]] = @intCast(cr * j.nseg + si);
                    c[z] += 1;
                }
            }
        }
    };

    const Bands = struct {
        lr: *const LatRaster,
        data: []const u8,
        nseg: usize,
        bh: usize,
        vert: bool, // franjas verticales (si no, horizontales)
        fn run(j: *const @This(), bi: usize) void {
            const lr = j.lr;
            const reg = lr.region;
            // zona propia de esta tarea: [x0, x1) x [y0, y1)
            var z = reg;
            const off: i32 = @intCast(bi * j.bh);
            if (j.vert) {
                z.x0 = reg.x0 + off;
                z.x1 = @min(reg.x1, z.x0 + @as(i32, @intCast(j.bh)));
                if (z.x0 >= z.x1) return;
            } else {
                z.y0 = reg.y0 + off;
                z.y1 = @min(reg.y1, z.y0 + @as(i32, @intCast(j.bh)));
                if (z.y0 >= z.y1) return;
            }
            const fy0: f32 = @floatFromInt(z.y0);
            const fy1: f32 = @floatFromInt(z.y1 - 1);
            const fx0: f32 = @floatFromInt(z.x0);
            const fx1: f32 = @floatFromInt(z.x1 - 1);
            const w = lr.ls.vpr;
            const X = lr.dx.items;
            const Y = lr.dy.items;
            const func = lr.sh.mesh_func or lr.sh.mesh_cie;
            for (lr.list.items[lr.zstart.items[bi]..lr.zstart.items[bi + 1]]) |id| {
                const row = id / j.nseg;
                const si = id % j.nseg;
                const c0 = si * SEG;
                const c1 = @min(w - 1, c0 + SEG);
                if (!func and c1 - c0 == SEG) {
                    j.seg8(z, row, c0, .{ fx0, fx1, fy0, fy1 });
                    continue;
                }
                for (c0..c1) |col| {
                    // par: (p, p+1, p+w); impar: (p+1, p+w+1, p+w)
                    inline for (0..2) |odd| {
                        const t = j.tri(row, col, odd);
                        const a = [2]f32{ X[t[0]], Y[t[0]] };
                        const b = [2]f32{ X[t[1]], Y[t[1]] };
                        const c = [2]f32{ X[t[2]], Y[t[2]] };
                        const miny = @min(a[1], @min(b[1], c[1]));
                        const maxy = @max(a[1], @max(b[1], c[1]));
                        const ys = @max(fy0, @ceil(miny - 0.5));
                        const ye = @min(fy1, @floor(maxy - 0.5));
                        if (ys <= ye) {
                            const minx = @min(a[0], @min(b[0], c[0]));
                            const maxx = @max(a[0], @max(b[0], c[0]));
                            const xs = @max(fx0, @ceil(minx - 0.5));
                            const xe = @min(fx1, @floor(maxx - 0.5));
                            if (xs <= xe) paint(lr, z.x1, a, b, c, j.color(t[0]), j.color(t[1]), j.color(t[2]), @intFromFloat(xs), @intFromFloat(xe), @intFromFloat(ys), @intFromFloat(ye));
                        }
                    }
                }
            }
        }

        /// Vértices (índices de la tanda) del triángulo par o impar de la celda (row, col).
        inline fn tri(j: *const @This(), row: usize, col: usize, comptime odd: usize) [3]usize {
            const w = j.lr.ls.vpr;
            return if (odd == 0)
                .{ row * w + col, row * w + col + 1, (row + 1) * w + col }
            else
                .{ row * w + col + 1, (row + 1) * w + col + 1, (row + 1) * w + col };
        }

        /// Triángulos de más centros que esto van por paint (los aciertos de cada triángulo
        /// caben en 16 bits).
        const KCAP = 16;

        /// Las 8 celdas (16 triángulos) de un tramo completo, con un carril por triángulo:
        /// los mismos límites y la misma prueba de cada centro que paint (mismas operaciones
        /// en f32), recorriendo a la vez el k-ésimo centro de la caja de cada triángulo.
        /// Los aciertos se escriben después en el orden del fichero (gana el último).
        fn seg8(j: *const @This(), z: IRect, row: usize, c0: usize, f: [4]f32) void {
            comptime std.debug.assert(SEG == 8);
            const lr = j.lr;
            const w = lr.ls.vpr;
            const X = lr.dx.items;
            const Y = lr.dy.items;
            const V = @Vector(8, f32);
            const I = @Vector(8, i32);
            const U = @Vector(8, u32);
            const pa = row * w + c0;
            const pb = pa + w;
            const ax0: V = X[pa..][0..8].*;
            const ax1: V = X[pa + 1 ..][0..8].*;
            const ay0: V = Y[pa..][0..8].*;
            const ay1: V = Y[pa + 1 ..][0..8].*;
            const bx0: V = X[pb..][0..8].*;
            const bx1: V = X[pb + 1 ..][0..8].*;
            const by0: V = Y[pb..][0..8].*;
            const by1: V = Y[pb + 1 ..][0..8].*;
            // par: a = (fila, col), b = (fila, col+1), c = (fila+1, col)
            // impar: a = (fila, col+1), b = (fila+1, col+1), c = (fila+1, col)
            const T = [2][3][2]V{
                .{ .{ ax0, ay0 }, .{ ax1, ay1 }, .{ bx0, by0 } },
                .{ .{ ax1, ay1 }, .{ bx1, by1 }, .{ bx0, by0 } },
            };
            // colores de los vértices por canal, con el mismo reparto
            const CH = [3][]const f32{ lr.cr.items, lr.cg.items, lr.cb.items };
            var CA: [3][4]V = undefined; // (fila, col), (fila, col+1), (fila+1, col), (fila+1, col+1)
            inline for (0..3) |q| {
                CA[q] = .{ CH[q][pa..][0..8].*, CH[q][pa + 1 ..][0..8].*, CH[q][pb..][0..8].*, CH[q][pb + 1 ..][0..8].* };
            }
            const vsel = [2][3]usize{ .{ 0, 1, 2 }, .{ 1, 3, 2 } };
            // color empaquetado de cada acierto (triángulo, k-ésimo centro), por carril
            var colk: [2][KCAP][8]u32 = undefined;
            // y su posición en el búfer (en píxeles)
            var offk: [2][KCAP][8]u32 = undefined;
            const reg = lr.region;
            const rw = reg.w();
            const rwv: I = @splat(@intCast(rw));
            const half: V = @splat(0.5);
            const zero: V = @splat(0);
            const eps: V = @splat(-1e-6);
            var hit: [2][8]u32 = undefined;
            var big: [2]u8 = undefined;
            var nz: [2]u8 = undefined; // carriles con aciertos
            inline for (0..2) |odd| {
                const a = T[odd][0];
                const b = T[odd][1];
                const c = T[odd][2];
                const miny = @min(a[1], @min(b[1], c[1]));
                const maxy = @max(a[1], @max(b[1], c[1]));
                const ys = @max(@as(V, @splat(f[2])), @ceil(miny - half));
                const ye = @min(@as(V, @splat(f[3])), @floor(maxy - half));
                const minx = @min(a[0], @min(b[0], c[0]));
                const maxx = @max(a[0], @max(b[0], c[0]));
                const xs = @max(@as(V, @splat(f[0])), @ceil(minx - half));
                const xe = @min(@as(V, @splat(f[1])), @floor(maxx - half));
                const valid = (ys <= ye) & (xs <= xe);
                const xsi: I = @intFromFloat(@select(f32, valid, xs, zero));
                const xei: I = @intFromFloat(@select(f32, valid, xe, zero));
                const ysi: I = @intFromFloat(@select(f32, valid, ys, zero));
                const yei: I = @intFromFloat(@select(f32, valid, ye, zero));
                const wb = xei - xsi + @as(I, @splat(1));
                const area = wb * (yei - ysi + @as(I, @splat(1)));
                const bigm = valid & (area > @as(I, @splat(KCAP)));
                big[odd] = @bitCast(bigm);
                // como paint: sin área (den 0) o no finita, nada
                const den = (b[1] - c[1]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[1] - c[1]);
                const dok = (den != zero) & (@abs(den) < @as(V, @splat(std.math.inf(f32))));
                const cnt = @select(i32, valid & !bigm & dok, area, @as(I, @splat(0)));
                const inv = @as(V, @splat(1)) / den;
                const k1 = b[1] - c[1];
                const k2 = c[0] - b[0];
                const k3 = c[1] - a[1];
                const k4 = a[0] - c[0];
                var cx: I = @splat(0);
                var cy: I = @splat(0);
                var hm: U = @splat(0);
                const base = (ysi -% @as(I, @splat(reg.y0))) *% rwv +% (xsi -% @as(I, @splat(reg.x0)));
                var bit: U = @splat(1);
                const kmax = @reduce(.Max, cnt);
                var k: i32 = 0;
                while (k < kmax) : (k += 1) {
                    const px = @as(V, @floatFromInt(xsi + cx)) + half;
                    const py = @as(V, @floatFromInt(ysi + cy)) + half;
                    const dx = px - c[0];
                    const dy = py - c[1];
                    const l1 = (k1 * dx + k2 * dy) * inv;
                    const l2 = (k3 * dx + k4 * dy) * inv;
                    const l3 = @as(V, @splat(1)) - l1 - l2;
                    const out = (l1 < eps) | (l2 < eps) | (l3 < eps);
                    const in = !out & (@as(I, @splat(k)) < cnt);
                    if (@reduce(.Or, in)) {
                        // to8 en vector, como paint
                        var px32: U = @splat(0xff000000);
                        inline for (0..3) |q| {
                            const v = l1 * CA[q][vsel[odd][0]] + l2 * CA[q][vsel[odd][1]] + l3 * CA[q][vsel[odd][2]];
                            const xv = v * @as(V, @splat(255)) + half;
                            const h = @select(f32, xv <= @as(V, @splat(255)), xv, @as(V, @splat(255)));
                            const cl = @select(f32, h < @as(V, @splat(0)), @as(V, @splat(0)), h);
                            const qi: I = @intFromFloat(cl);
                            px32 |= @as(U, @bitCast(qi)) << @splat(8 * q);
                        }
                        colk[odd][@intCast(k)] = px32;
                        offk[odd][@intCast(k)] = @bitCast(base +% cy *% rwv +% cx);
                    }
                    hm |= @select(u32, in, bit, @as(U, @splat(0)));
                    bit <<= @splat(1);
                    cx += @splat(1);
                    const wrap = cx == wb;
                    cx = @select(i32, wrap, @as(I, @splat(0)), cx);
                    cy = @select(i32, wrap, cy + @as(I, @splat(1)), cy);
                }
                hit[odd] = hm;
                nz[odd] = @bitCast(hm != @as(U, @splat(0)));
            }
            const buf32: [*]align(1) u32 = @ptrCast(lr.buf.ptr);
            if ((big[0] | big[1]) == 0) {
                // aciertos en el orden del fichero: triángulo f = 2l + impar, sus 16 bits en
                // [16f, 16f + 16) (cada triángulo pinta centros distintos: dentro de uno da igual)
                const he: @Vector(8, u16) = @truncate(@as(U, hit[0]));
                const ho: @Vector(8, u16) = @truncate(@as(U, hit[1]));
                const hv = @shuffle(u16, he, ho, [16]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3), 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
                const words: [4]u64 = @bitCast(hv);
                inline for (0..4) |wi| {
                    var m = words[wi];
                    while (m != 0) : (m &= m - 1) {
                        const bt: u32 = @ctz(m);
                        const fi = 4 * wi + (bt >> 4);
                        const kk = bt & 15;
                        const l = fi >> 1;
                        const odd = fi & 1;
                        buf32[offk[odd][kk][l]] = std.mem.nativeToLittle(u32, colk[odd][kk][l]);
                    }
                }
                return;
            }
            // con triángulos grandes (por paint), carril a carril en el orden del fichero:
            // bit 2l par, 2l+1 impar
            var lanes: u16 = spread8(nz[0] | big[0]) | (spread8(nz[1] | big[1]) << 1);
            while (lanes != 0) : (lanes &= lanes - 1) {
                const bit: u4 = @intCast(@ctz(lanes));
                const l: usize = bit >> 1;
                const odd: usize = bit & 1;
                if ((big[odd] >> @intCast(l)) & 1 != 0) {
                    const t = triR(row, c0 + l, odd, w);
                    const a = [2]f32{ X[t[0]], Y[t[0]] };
                    const b = [2]f32{ X[t[1]], Y[t[1]] };
                    const c = [2]f32{ X[t[2]], Y[t[2]] };
                    const miny = @min(a[1], @min(b[1], c[1]));
                    const maxy = @max(a[1], @max(b[1], c[1]));
                    const ys = @max(f[2], @ceil(miny - 0.5));
                    const ye = @min(f[3], @floor(maxy - 0.5));
                    const minx = @min(a[0], @min(b[0], c[0]));
                    const maxx = @max(a[0], @max(b[0], c[0]));
                    const xs = @max(f[0], @ceil(minx - 0.5));
                    const xe = @min(f[1], @floor(maxx - 0.5));
                    paint(lr, z.x1, a, b, c, j.color(t[0]), j.color(t[1]), j.color(t[2]), @intFromFloat(xs), @intFromFloat(xe), @intFromFloat(ys), @intFromFloat(ye));
                } else {
                    var m = hit[odd][l];
                    while (m != 0) : (m &= m - 1) {
                        const kk = @ctz(m);
                        buf32[offk[odd][kk][l]] = std.mem.nativeToLittle(u32, colk[odd][kk][l]);
                    }
                }
            }
        }

        /// Los 8 bits de x en las posiciones pares de un u16.
        inline fn spread8(x: u8) u16 {
            var v: u16 = x;
            v = (v | (v << 4)) & 0x0F0F;
            v = (v | (v << 2)) & 0x3333;
            v = (v | (v << 1)) & 0x5555;
            return v;
        }

        /// tri con la paridad en tiempo de ejecución.
        inline fn triR(row: usize, col: usize, odd: usize, w: usize) [3]usize {
            const p = row * w + col;
            return if (odd == 0) .{ p, p + 1, p + w } else .{ p + 1, p + w + 1, p + w };
        }

        /// Color del vértice i de la tanda (como Vertex.c).
        inline fn color(j: *const @This(), i: usize) [3]f32 {
            const lr = j.lr;
            return .{ lr.cr.items[i], lr.cg.items[i], lr.cb.items[i] };
        }

        /// Pinta los centros cubiertos (mismo criterio y operaciones que rasterMesh), por
        /// bloques de 4x4 centros. `zx1`: borde derecho de la zona propia (solo se escribe dentro).
        inline fn paint(lr: *const LatRaster, zx1: i32, a: [2]f32, b: [2]f32, c: [2]f32, va: [3]f32, vb: [3]f32, vc: [3]f32, xs: i32, xe: i32, ys: i32, ye: i32) void {
            const den = (b[1] - c[1]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[1] - c[1]);
            if (den == 0 or !std.math.isFinite(den)) return;
            const inv = 1.0 / den;
            const reg = lr.region;
            const rw = reg.w();
            // bloques de 4x2 (casi todos los triángulos caben en uno)
            const V = @Vector(8, f32);
            const I = @Vector(8, i32);
            const U = @Vector(8, u32);
            const lx: I = .{ 0, 1, 2, 3, 0, 1, 2, 3 };
            const ly: I = .{ 0, 0, 0, 0, 1, 1, 1, 1 };
            const eps: V = @splat(-1e-6);
            const half: V = @splat(0.5);
            const func = lr.sh.mesh_func;
            const cie = lr.sh.mesh_cie;
            var by = ys;
            while (by <= ye) : (by += 2) {
                var bx = xs;
                while (bx <= xe) : (bx += 4) {
                    const xi = lx + @as(I, @splat(bx));
                    const yi = ly + @as(I, @splat(by));
                    const valid = (xi <= @as(I, @splat(xe))) & (yi <= @as(I, @splat(ye)));
                    const px = @as(V, @floatFromInt(xi)) + half;
                    const py = @as(V, @floatFromInt(yi)) + half;
                    const dx = px - @as(V, @splat(c[0]));
                    const dy = py - @as(V, @splat(c[1]));
                    const l1 = (@as(V, @splat(b[1] - c[1])) * dx + @as(V, @splat(c[0] - b[0])) * dy) * @as(V, @splat(inv));
                    const l2 = (@as(V, @splat(c[1] - a[1])) * dx + @as(V, @splat(a[0] - c[0])) * dy) * @as(V, @splat(inv));
                    const l3 = @as(V, @splat(1)) - l1 - l2;
                    const out = (l1 < eps) | (l2 < eps) | (l3 < eps);
                    var bits: u8 = @bitCast(valid & !out);
                    if (bits == 0) continue;
                    if (func or cie) {
                        // con función o espacio CIE: evaluar color por píxel
                        const l1a: [8]f32 = l1;
                        const l2a: [8]f32 = l2;
                        const l3a: [8]f32 = l3;
                        while (bits != 0) : (bits &= bits - 1) {
                            const k = @ctz(bits);
                            const rgb = if (func)
                                lr.sh.lutAt(l1a[k] * va[0] + l2a[k] * vb[0] + l3a[k] * vc[0])
                            else blk: {
                                const raw = [3]f64{
                                    @as(f64, l1a[k] * va[0] + l2a[k] * vb[0] + l3a[k] * vc[0]),
                                    @as(f64, l1a[k] * va[1] + l2a[k] * vb[1] + l3a[k] * vc[1]),
                                    @as(f64, l1a[k] * va[2] + l2a[k] * vb[2] + l3a[k] * vc[2]),
                                };
                                break :blk lr.sh.cs.toRGB(raw[0..lr.sh.cs.ncomps()]);
                            };
                            const o = (@as(usize, @intCast(by + (k >> 2) - reg.y0)) * rw + @as(usize, @intCast(bx + (k & 3) - reg.x0))) * 4;
                            lr.buf[o..][0..4].* = .{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]), 255 };
                        }
                        continue;
                    }
                    var px32: U = @splat(0xff000000);
                    inline for (0..3) |k| {
                        const v = l1 * @as(V, @splat(va[k])) + l2 * @as(V, @splat(vb[k])) + l3 * @as(V, @splat(vc[k]));
                        // to8 en vector: clamp(x, 0, 255) con el mismo trato del NaN (da 255)
                        const x = v * @as(V, @splat(255)) + half;
                        const h = @select(f32, x <= @as(V, @splat(255)), x, @as(V, @splat(255)));
                        const cl = @select(f32, h < @as(V, @splat(0)), @as(V, @splat(0)), h);
                        const q: I = @intFromFloat(cl);
                        px32 |= @as(U, @bitCast(q)) << @splat(8 * k);
                    }
                    const pa: [8]u32 = px32;
                    if (bx + 3 < zx1) {
                        // fila a fila: mezcla de 4 píxeles (los de fuera conservan su valor)
                        inline for (0..2) |r| {
                            const m4: u4 = @truncate(bits >> (4 * r));
                            if (m4 != 0) {
                                const o = (@as(usize, @intCast(by + @as(i32, r) - reg.y0)) * rw + @as(usize, @intCast(bx - reg.x0))) * 4;
                                const dst: *align(1) @Vector(4, u32) = @ptrCast(lr.buf[o..][0..16]);
                                const mv: @Vector(4, bool) = @bitCast(m4);
                                dst.* = @select(u32, mv, @as(@Vector(4, u32), pa[4 * r ..][0..4].*), dst.*);
                            }
                        }
                    } else {
                        while (bits != 0) : (bits &= bits - 1) {
                            const k = @ctz(bits);
                            const o = (@as(usize, @intCast(by + (k >> 2) - reg.y0)) * rw + @as(usize, @intCast(bx + (k & 3) - reg.x0))) * 4;
                            std.mem.writeInt(u32, lr.buf[o..][0..4], pa[k], .little);
                        }
                    }
                }
            }
        }
    };
};

test "min165: parche tipo 6 curvo tras 16000 vacíos mantiene subdivisión N=8" {
    const gpa = std.testing.allocator;
    var tris: std.ArrayList(Vertex) = .empty;
    defer tris.deinit(gpa);
    const empty_p = [_][2]f64{.{ 0, 0 }} ** 16;
    const cl = [4][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 }, .{ 1, 1, 0, 1 } };
    for (0..16_000) |_| {
        try tessellatePatch(gpa, &tris, 6, false, empty_p, cl, 6_000_000);
    }
    try std.testing.expectEqual(@as(usize, 0), tris.items.len);
    // Parche curvo grande tras los 16.000 vacíos
    var curved = [_][2]f64{.{ 0, 0 }} ** 16;
    curved[0] = .{ 0, 0 };
    curved[1] = .{ -40, 33 };
    curved[2] = .{ -40, 66 };
    curved[3] = .{ 0, 100 };
    curved[4] = .{ 33, 140 };
    curved[5] = .{ 66, 140 };
    curved[6] = .{ 100, 100 };
    curved[7] = .{ 140, 66 };
    curved[8] = .{ 140, 33 };
    curved[9] = .{ 100, 0 };
    curved[10] = .{ 66, -40 };
    curved[11] = .{ 33, -40 };
    try tessellatePatch(gpa, &tris, 6, false, curved, cl, 6_000_000);
    // N=8 -> 8*8*6 = 384 vértices
    try std.testing.expectEqual(@as(usize, 384), tris.items.len);
}
