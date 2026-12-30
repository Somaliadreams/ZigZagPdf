//! Funciones PDF: tipo 0 (muestreada), 2 (exponencial), 3 (por tramos) y 4 (PostScript).
const std = @import("std");
const syn = @import("../syntax.zig");
const Doc = @import("../doc.zig").Doc;
const ps = @import("ps.zig");
const psc = @import("psc.zig");
const Obj = syn.Obj;

pub const MAX_IO = 32;

pub const Function = struct {
    m: usize, // entradas
    n: usize, // salidas
    domain: [2 * MAX_IO]f64 = undefined,
    range: ?[2 * MAX_IO]f64 = null,
    /// Coste precalculado en `loadN` para evitar recorridos exponenciales sobre DAGs de stitching.
    cached_cost: usize = 0,
    kind: union(enum) {
        sampled: struct {
            size: [MAX_IO]usize,
            bps: u32,
            encode: [2 * MAX_IO]f64,
            decode: [2 * MAX_IO]f64,
            samples: []f32, // ya normalizadas a [0,1]
        },
        exponential: struct { c0: [MAX_IO]f64, c1: [MAX_IO]f64, e: f64 },
        stitching: struct { fns: []*Function, bounds: []f64, encode: []f64 },
        postscript: struct { prog: ps.Program, compiled: ?*psc.Compiled },
    },

    /// Coste estimado en operaciones de una evaluación escalar de `f` (para acotar tint transforms y supersampling).
    pub fn cost(f: *const Function) usize {
        if (f.cached_cost != 0) return f.cached_cost;
        return switch (f.kind) {
            .exponential => 1,
            .sampled => (@as(usize, 1) << @intCast(@min(f.m, 14))) *| @max(f.n, 1),
            .stitching => |s| blk: {
                var mx: usize = 1;
                for (s.fns) |sub| mx = @max(mx, sub.cost());
                break :blk 1 +| mx;
            },
            .postscript => |p| @max(1, p.prog.code.len),
        };
    }

    /// Escribe las `n` salidas en `out`; si `out` es más corto, solo las que caben (el número de
    /// salidas lo dice el fichero y puede no ser el que espera quien llama).
    pub fn eval(f: *const Function, in: []const f64, out: []f64) void {
        if (out.len >= f.n) return f.evalFull(in, out);
        var tmp: [MAX_IO]f64 = undefined;
        f.evalFull(in, tmp[0..f.n]);
        @memcpy(out, tmp[0..out.len]);
    }

    fn evalFull(f: *const Function, in: []const f64, out: []f64) void {
        var x: [MAX_IO]f64 = undefined;
        for (0..f.m) |i| {
            const v = if (i < in.len) in[i] else 0;
            x[i] = std.math.clamp(v, f.domain[2 * i], f.domain[2 * i + 1]);
            if (std.math.isNan(x[i])) x[i] = f.domain[2 * i];
        }
        switch (f.kind) {
            .exponential => |e| {
                const t = x[0];
                const p = if (e.e == 1) t else std.math.pow(f64, t, e.e);
                for (0..f.n) |j| out[j] = e.c0[j] + p * (e.c1[j] - e.c0[j]);
            },
            .stitching => |s| {
                const t = x[0];
                const k = s.fns.len;
                var i: usize = 0;
                if (k <= 16) {
                    while (i < k - 1 and t >= s.bounds[i]) i += 1;
                } else {
                    var lo_i: usize = 0;
                    var hi_i: usize = k - 1;
                    while (lo_i < hi_i) {
                        const mid = lo_i + (hi_i - lo_i) / 2;
                        if (t >= s.bounds[mid]) lo_i = mid + 1 else hi_i = mid;
                    }
                    i = lo_i;
                }
                const lo = if (i == 0) f.domain[0] else s.bounds[i - 1];
                const hi = if (i == k - 1) f.domain[1] else s.bounds[i];
                const e0 = s.encode[2 * i];
                const e1 = s.encode[2 * i + 1];
                const tt = if (hi > lo) e0 + (t - lo) * (e1 - e0) / (hi - lo) else e0;
                if (s.fns[i].n < f.n) @memset(out[s.fns[i].n..f.n], 0);
                s.fns[i].eval(&.{tt}, out[0..f.n]);
            },
            .sampled => |s| evalSampled(f, &s, x[0..f.m], out),
            .postscript => |p| {
                if (p.compiled) |c| {
                    c.evalOne(x[0..f.m], out[0..f.n]);
                } else {
                    var st: [256]f64 = undefined;
                    @memcpy(st[0..f.m], x[0..f.m]);
                    const sp = ps.run(p.prog.code, &st, f.m);
                    for (0..f.n) |j| {
                        const idx = (sp + j) -| f.n;
                        out[j] = if (sp >= f.n) st[idx] else 0;
                    }
                }
            },
        }
        // por puntero: el opcional es una tabla de 520 bytes (sin copiarla en cada punto)
        if (f.range) |*r| {
            for (0..f.n) |j| out[j] = std.math.clamp(out[j], r[2 * j], r[2 * j + 1]);
        }
    }

    /// Evaluación en lote (count puntos consecutivos de m entradas en `in`; n salidas cada uno).
    pub fn evalMany(f: *const Function, in: []const f64, out: []f64, count: usize) void {
        if (f.kind == .postscript) {
            if (f.kind.postscript.compiled) |c| {
                // todo de una vez (el compilado recorta al dominio al cargar las entradas)
                c.evalBatchDom(in[0 .. count * f.m], out[0 .. count * f.n], count, f.domain[0 .. 2 * f.m]);
                if (f.range) |r| {
                    for (0..count) |p| {
                        for (0..f.n) |j| out[p * f.n + j] = std.math.clamp(out[p * f.n + j], r[2 * j], r[2 * j + 1]);
                    }
                }
                return;
            }
        }
        for (0..count) |i| f.eval(in[i * f.m .. (i + 1) * f.m], out[i * f.n .. (i + 1) * f.n]);
    }
};

fn evalSampled(f: *const Function, s: anytype, x: []const f64, out: []f64) void {
    // Interpolación multilineal exacta en O(2^k_act) por plegado iterativo 1D sobre las
    // dimensiones con parte fraccionaria > 0 (soporta hasta 14 dims fraccionarias simultáneas,
    // p. ej. DeviceN de 13 tintas, sin el factor k_act ni visitar esquinas de peso 0).
    var ib: [MAX_IO]usize = undefined;
    var fr: [MAX_IO]f64 = undefined;
    var strides: [MAX_IO]usize = undefined;
    var base_idx: usize = 0;
    var cur_stride: usize = 1;
    var act: [MAX_IO]usize = undefined;
    var n_act: usize = 0;
    for (0..f.m) |i| {
        if (s.size[i] == 0) {
            @memset(out[0..f.n], 0);
            return;
        }
        const d0 = f.domain[2 * i];
        const d1 = f.domain[2 * i + 1];
        const sz: f64 = @floatFromInt(s.size[i]);
        var v = if (d1 != d0) s.encode[2 * i] + (x[i] - d0) * (s.encode[2 * i + 1] - s.encode[2 * i]) / (d1 - d0) else s.encode[2 * i];
        v = if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, sz - 1);
        const fl = @floor(v);
        ib[i] = @intFromFloat(fl);
        fr[i] = v - fl;
        if (ib[i] >= s.size[i] - 1) {
            ib[i] = s.size[i] - 1;
            fr[i] = 0;
        }
        strides[i] = cur_stride;
        base_idx += ib[i] * cur_stride;
        cur_stride *|= s.size[i];
        if (fr[i] > 0) {
            act[n_act] = i;
            n_act += 1;
        }
    }
    const MAX_ACT = 14;
    const k_act = @min(n_act, MAX_ACT);
    if (n_act > k_act) {
        // Las dimensiones sobrantes se redondean al vecino más cercano
        for (act[k_act..n_act]) |di| {
            if (fr[di] >= 0.5) base_idx += strides[di];
        }
    }
    if (k_act == 0) {
        for (0..f.n) |j| {
            const p = base_idx * f.n + j;
            const sv: f64 = if (p < s.samples.len) s.samples[p] else 0;
            out[j] = s.decode[2 * j] + sv * (s.decode[2 * j + 1] - s.decode[2 * j]);
        }
        return;
    }
    const corners: usize = @as(usize, 1) << @intCast(k_act);
    // Plegado iterativo por ejes: para cada salida j, recoge los `corners` valores en O(2^k)
    // y pliega eje a eje en O(2^k). Para k_act <= 8 usa pila pequeña (4 KiB); para k_act > 8
    // usa almacenamiento threadlocal (evalSampled no es reentrante) para no inflar la pila.
    var s_buf: [256]f64 = undefined;
    var s_idxs: [256]usize = undefined;
    const Big = struct {
        threadlocal var buf: [1 << MAX_ACT]f64 = undefined;
        threadlocal var idxs: [1 << MAX_ACT]usize = undefined;
    };
    const buf: []f64 = if (k_act <= 8) s_buf[0..corners] else Big.buf[0..corners];
    const idxs: []usize = if (k_act <= 8) s_idxs[0..corners] else Big.idxs[0..corners];
    idxs[0] = base_idx;
    for (0..k_act) |ai| {
        const span = @as(usize, 1) << @intCast(ai);
        const st = strides[act[ai]];
        for (0..span) |m| idxs[span + m] = idxs[m] + st;
    }
    for (0..f.n) |j| {
        for (0..corners) |m| {
            const p = idxs[m] * f.n + j;
            buf[m] = if (p < s.samples.len) s.samples[p] else 0;
        }
        var half = corners >> 1;
        var ai: usize = k_act;
        while (ai > 0) {
            ai -= 1;
            const t = fr[act[ai]];
            for (0..half) |m| buf[m] += t * (buf[m + half] - buf[m]);
            half >>= 1;
        }
        out[j] = s.decode[2 * j] + buf[0] * (s.decode[2 * j + 1] - s.decode[2 * j]);
    }
}

/// Intervalos [mín, máx] en su orden (std.math.clamp lo exige).
fn sortPairs(p: []f64) void {
    var i: usize = 0;
    while (i + 1 < p.len) : (i += 2) {
        if (std.math.isNan(p[i])) p[i] = 0;
        if (std.math.isNan(p[i + 1])) p[i + 1] = p[i];
        if (p[i] > p[i + 1]) std.mem.swap(f64, &p[i], &p[i + 1]);
    }
}

pub const LoadError = error{ Bad, OutOfMemory };

const MemoEntry = struct { f: *Function, height: u32 };

/// Carga una función. `alloc` debe vivir tanto como la función (caché del documento).
pub fn load(doc: *Doc, alloc: std.mem.Allocator, o_in: Obj) LoadError!*Function {
    var left: usize = MAX_FNS;
    var memo: std.AutoHashMapUnmanaged(u32, MemoEntry) = .empty;
    defer memo.deinit(doc.gpa);
    return (try loadN(doc, alloc, o_in, 0, &left, &memo)).f;
}

/// Funciones que se cargan como mucho para una: las de tipo 3 pueden repetir la misma en cada
/// nivel, y sin tope el trabajo crece como una potencia.
const MAX_FNS = 1 << 16;

fn loadN(doc: *Doc, alloc: std.mem.Allocator, o_in: Obj, depth: u32, left: *usize, memo: *std.AutoHashMapUnmanaged(u32, MemoEntry)) LoadError!MemoEntry {
    if (o_in == .ref) {
        if (memo.get(o_in.ref.num)) |cached| {
            if (depth + cached.height > 8) return error.Bad;
            return cached;
        }
    }
    if (depth > 8 or left.* == 0) return error.Bad;
    left.* -= 1;
    const o = doc.resolve(o_in);
    const d = o.getDict() orelse return error.Bad;
    const ft = doc.getInt(d, "FunctionType", -1);
    const f = try alloc.create(Function);
    const dom = doc.getDictKey(d, "Domain").getArray() orelse return error.Bad;
    if (dom.len < 2 or dom.len > 2 * MAX_IO) return error.Bad;
    f.* = .{ .m = dom.len / 2, .n = 0, .kind = undefined };
    for (dom, 0..) |v, i| f.domain[i] = doc.resolve(v).asNum() orelse 0;
    sortPairs(f.domain[0 .. 2 * f.m]);
    if (doc.getDictKey(d, "Range").getArray()) |r| {
        if (r.len >= 2 and r.len <= 2 * MAX_IO) {
            var rr: [2 * MAX_IO]f64 = undefined;
            for (r, 0..) |v, i| rr[i] = doc.resolve(v).asNum() orelse 0;
            f.n = r.len / 2;
            sortPairs(rr[0 .. 2 * f.n]);
            f.range = rr;
        }
    }
    var height: u32 = 0;
    switch (ft) {
        2 => {
            var c0 = [_]f64{0} ** MAX_IO;
            var c1 = [_]f64{1} ** MAX_IO;
            var n: usize = 1;
            if (doc.getDictKey(d, "C0").getArray()) |a| {
                n = @min(a.len, MAX_IO);
                for (a[0..n], 0..) |v, i| c0[i] = doc.resolve(v).asNum() orelse 0;
            }
            if (doc.getDictKey(d, "C1").getArray()) |a| {
                n = @min(a.len, MAX_IO);
                for (a[0..n], 0..) |v, i| c1[i] = doc.resolve(v).asNum() orelse 1;
            }
            f.n = n;
            f.kind = .{ .exponential = .{ .c0 = c0, .c1 = c1, .e = doc.getNum(d, "N", 1) } };
        },
        3 => {
            const fa = doc.getDictKey(d, "Functions").getArray() orelse return error.Bad;
            if (fa.len == 0 or fa.len > MAX_FNS) return error.Bad;
            const fns = try alloc.alloc(*Function, fa.len);
            var max_ch: u32 = 0;
            for (fa, 0..) |fo, i| {
                const sub = try loadN(doc, alloc, fo, depth + 1, left, memo);
                fns[i] = sub.f;
                if (sub.height > max_ch) max_ch = sub.height;
            }
            height = 1 + max_ch;
            const bounds = try alloc.alloc(f64, fa.len - 1);
            const ba = doc.getDictKey(d, "Bounds").getArray() orelse &.{};
            for (bounds, 0..) |*b, i| {
                const raw_b = if (i < ba.len) (doc.resolve(ba[i]).asNum() orelse 0) else f.domain[1];
                b.* = if (std.math.isNan(raw_b)) (if (i > 0) bounds[i - 1] else f.domain[0]) else raw_b;
                if (i > 0 and b.* < bounds[i - 1]) b.* = bounds[i - 1];
            }
            const enc = try alloc.alloc(f64, 2 * fa.len);
            const ea = doc.getDictKey(d, "Encode").getArray() orelse &.{};
            for (enc, 0..) |*e, i| e.* = if (i < ea.len) (doc.resolve(ea[i]).asNum() orelse 0) else @floatFromInt(i % 2);
            if (f.n == 0) f.n = fns[0].n;
            f.kind = .{ .stitching = .{ .fns = fns, .bounds = bounds, .encode = enc } };
        },
        0 => {
            const s = switch (o) {
                .stream => |s| s,
                else => return error.Bad,
            };
            if (f.range == null) return error.Bad;
            var size: [MAX_IO]usize = undefined;
            const sa = doc.getDictKey(d, "Size").getArray() orelse return error.Bad;
            if (sa.len < f.m) return error.Bad;
            var total: usize = 1;
            for (0..f.m) |i| {
                size[i] = @intCast(std.math.clamp(doc.resolve(sa[i]).asInt() orelse 1, 1, 1 << 20));
                total = total *| size[i];
                if (total *| f.n > (1 << 24)) return error.Bad;
            }
            const bps: u32 = @intCast(std.math.clamp(doc.getInt(d, "BitsPerSample", 8), 1, 32));
            var enc: [2 * MAX_IO]f64 = undefined;
            for (0..f.m) |i| {
                enc[2 * i] = 0;
                enc[2 * i + 1] = @floatFromInt(size[i] - 1);
            }
            if (doc.getDictKey(d, "Encode").getArray()) |ea| {
                for (0..@min(ea.len, 2 * f.m)) |i| enc[i] = doc.resolve(ea[i]).asNum() orelse enc[i];
            }
            var dec: [2 * MAX_IO]f64 = f.range.?;
            if (doc.getDictKey(d, "Decode").getArray()) |da| {
                for (0..@min(da.len, 2 * f.n)) |i| dec[i] = doc.resolve(da[i]).asNum() orelse dec[i];
            }
            const raw = doc.decodeStreamRaw(s, doc.gpa, 64 << 20) catch return error.Bad;
            defer doc.gpa.free(raw);
            const samples = try alloc.alloc(f32, total * f.n);
            if (bps == 8) {
                const inv: f32 = 1.0 / 255.0;
                const ncopy = @min(samples.len, raw.len);
                for (0..ncopy) |i| samples[i] = @as(f32, @floatFromInt(raw[i])) * inv;
                if (ncopy < samples.len) @memset(samples[ncopy..], 0);
            } else if (bps == 16) {
                const inv: f32 = 1.0 / 65535.0;
                for (samples, 0..) |*v, i| {
                    const p = i * 2;
                    const hi: u16 = if (p < raw.len) raw[p] else 0;
                    const lo: u16 = if (p + 1 < raw.len) raw[p + 1] else 0;
                    v.* = @as(f32, @floatFromInt((hi << 8) | lo)) * inv;
                }
            } else {
                const maxv: f64 = @floatFromInt((@as(u64, 1) << @intCast(bps)) - 1);
                for (samples, 0..) |*v, i| {
                    const bit = i * bps;
                    var val: u64 = 0;
                    var k: u32 = 0;
                    while (k < bps) : (k += 1) {
                        const bb = bit + k;
                        const byte = if (bb / 8 < raw.len) raw[bb / 8] else 0;
                        val = (val << 1) | ((byte >> @intCast(7 - (bb % 8))) & 1);
                    }
                    v.* = @floatCast(@as(f64, @floatFromInt(val)) / maxv);
                }
            }
            f.kind = .{ .sampled = .{ .size = size, .bps = bps, .encode = enc, .decode = dec, .samples = samples } };
        },
        4 => {
            const s = switch (o) {
                .stream => |s| s,
                else => return error.Bad,
            };
            if (f.range == null) return error.Bad;
            const src = doc.decodeStreamRaw(s, doc.gpa, 32 << 20) catch return error.Bad;
            defer doc.gpa.free(src);
            const tq0 = std.time.nanoTimestamp();
            const prog = ps.parse(alloc, src) catch return error.Bad;
            const tq1 = std.time.nanoTimestamp();
            defer @import("interp.zig").dbg("ps: leer {d} ms, compilar {d} ms ({d} bytes)", .{ @divTrunc(tq1 - tq0, 1000000), @divTrunc(std.time.nanoTimestamp() - tq1, 1000000), src.len });
            f.kind = .{ .postscript = .{ .prog = prog, .compiled = null } };
            f.kind.postscript.compiled = psc.compileSegs(alloc, prog.code, prog.segs, f.m, f.n, f.domain[0 .. 2 * f.m]) catch null;
        },
        else => return error.Bad,
    }
    if (f.n == 0) f.n = 1;
    // Precalcula `cached_cost` en O(len(fns)) aprovechando la memoización del DAG en `loadN`
    f.cached_cost = switch (f.kind) {
        .exponential => 1,
        .sampled => (@as(usize, 1) << @intCast(@min(f.m, 14))) *| @max(f.n, 1),
        .stitching => |s| blk: {
            var mx: usize = 1;
            for (s.fns) |sub| mx = @max(mx, sub.cost());
            break :blk 1 +| mx;
        },
        .postscript => |p| @max(1, p.prog.code.len),
    };
    const res = MemoEntry{ .f = f, .height = height };
    if (o_in == .ref) memo.put(doc.gpa, o_in.ref.num, res) catch {};
    return res;
}

test "eval con menos sitio que salidas no escribe de más" {
    var f = Function{ .m = 1, .n = 32, .kind = .{ .exponential = .{ .c0 = [_]f64{0.25} ** MAX_IO, .c1 = [_]f64{1} ** MAX_IO, .e = 1 } } };
    f.domain[0] = 0;
    f.domain[1] = 1;
    var out = [_]f64{ -7, -7, -7 };
    f.eval(&.{0}, out[0..1]);
    try std.testing.expectEqualSlices(f64, &.{ 0.25, -7, -7 }, &out);
}

test "stitching grande usa búsqueda binaria exacta" {
    const N = 64;
    var sub_fns: [N]Function = undefined;
    var ptrs: [N]*Function = undefined;
    var bounds: [N - 1]f64 = undefined;
    var enc: [2 * N]f64 = undefined;
    for (0..N) |i| {
        const v: f64 = @floatFromInt(i);
        sub_fns[i] = .{ .m = 1, .n = 1, .kind = .{ .exponential = .{ .c0 = [_]f64{v} ** MAX_IO, .c1 = [_]f64{v + 1} ** MAX_IO, .e = 1 } } };
        sub_fns[i].domain[0] = 0;
        sub_fns[i].domain[1] = 1;
        ptrs[i] = &sub_fns[i];
        enc[2 * i] = 0;
        enc[2 * i + 1] = 1;
        if (i + 1 < N) bounds[i] = @as(f64, @floatFromInt(i + 1)) / @as(f64, N);
    }
    var st = Function{
        .m = 1,
        .n = 1,
        .kind = .{ .stitching = .{ .fns = &ptrs, .bounds = &bounds, .encode = &enc } },
    };
    st.domain[0] = 0;
    st.domain[1] = 1;
    var out = [_]f64{0};
    for (0..N) |i| {
        const t = (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, N);
        st.eval(&.{t}, &out);
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(i)) + 0.5, out[0], 1e-9);
    }
    st.eval(&.{bounds[31]}, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 32.0), out[0], 1e-9);
}

test "funcion muestreada de 13 entradas interpola sin descartar dimensiones" {
    const gpa = std.testing.allocator;
    const M = 13;
    const total: usize = 1 << M;
    const samples = try gpa.alloc(f32, total);
    defer gpa.free(samples);
    for (0..total) |idx| {
        // valor igual a la suma de bits 0 y 12 (normalizado en 0..1)
        const b0: f32 = @floatFromInt(idx & 1);
        const b12: f32 = @floatFromInt((idx >> 12) & 1);
        samples[idx] = (b0 + b12) * 0.5;
    }
    var f = Function{
        .m = M,
        .n = 1,
        .kind = .{ .sampled = .{
            .size = [_]usize{2} ** MAX_IO,
            .bps = 8,
            .encode = [_]f64{0} ** (2 * MAX_IO),
            .decode = [_]f64{0} ** (2 * MAX_IO),
            .samples = samples,
        } },
    };
    for (0..M) |i| {
        f.domain[2 * i] = 0;
        f.domain[2 * i + 1] = 1;
        f.kind.sampled.encode[2 * i] = 0;
        f.kind.sampled.encode[2 * i + 1] = 1;
    }
    f.kind.sampled.decode[0] = 0;
    f.kind.sampled.decode[1] = 1;
    var in = [_]f64{0} ** M;
    in[0] = 0.5;
    in[12] = 1.0;
    var out = [_]f64{0};
    f.eval(&in, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), out[0], 1e-6);
}
