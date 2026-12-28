//! ¿Qué comparaciones de un programa de tipo 4 no ven nunca un NaN?
//!
//! `not (a >= b)` y `a < b` solo se distinguen si algún operando es NaN. Para poder tratarlas
//! como la misma expresión (psc.Builder.nonan) se demuestra, con intervalos, que no puede haberlo:
//!
//! - El programa se recorre por tramos del nivel superior (ps.Seg). `w` contiene la pila antes de
//!   cualquier tramo visto desde el último cambio de altura; solo crece, y un tramo ya comprobado
//!   con la `w` de ahora no se vuelve a mirar, así que miles de pasos con unas pocas formas
//!   cuestan lo que esas formas. Lo que crece sin parar (un contador) se lleva de golpe a una cota
//!   que ya no crece (sumar 1 a 1e100 no lo cambia).
//! - En cada rama de una selección se usa lo que dice su condición: con x·x + y·y < 4, |x| <= 2.
//!   Sin eso, el cuadrado de un paso alimentaría al siguiente y las cotas se irían a infinito.
//!
//! Las operaciones de f64 redondean de forma monótona, así que los extremos calculados con ellas
//! acotan los valores de verdad; al revés (de un resultado a sus operandos) se deja holgura.
const std = @import("std");
const psc = @import("psc.zig");
const ps = @import("ps.zig");
const Node = psc.Node;
const Rng = psc.Rng;

const MAX_N = 512; // nodos de un tramo
const MAX_DEPTH = 4; // selecciones anidadas con su condición
const MAX_EVALS = 4096;

const Graph = struct { nodes: []Node, outs: []u32, din: usize };

/// Un valor por texto (Seg.id): true si en todas sus apariciones las comparaciones se hacen con
/// operandos finitos. Siempre es correcto devolver false.
pub fn analyze(gpa: std.mem.Allocator, code: []const ps.Ins, segs: []const ps.Seg, m: usize, dom: []const f64) error{OutOfMemory}![]bool {
    var nid: usize = 0;
    for (segs) |s| nid = @max(nid, s.id + 1);
    const ok = try gpa.alloc(bool, nid);
    errdefer gpa.free(ok);
    @memset(ok, false);
    if (m == 0 or dom.len < 2 * m) return ok;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const al = arena.allocator();
    const graphs = try al.alloc(?Graph, nid);
    @memset(graphs, null);
    const seen = try al.alloc(u32, nid); // versión de `w` con la que se comprobó (0: nunca)
    @memset(seen, 0);
    // ¿hay algo que ganar?
    {
        var any = false;
        var lo: usize = 0;
        for (segs) |s| {
            if (seen[s.id] == 0) {
                seen[s.id] = 1;
                for (code[lo..s.end]) |ins| switch (ins.op) {
                    .not, .not_boolean, .ge, .le => any = true,
                    else => {},
                };
            }
            lo = s.end;
        }
        if (!any) return ok;
        @memset(seen, 0);
    }
    @memset(ok, true);

    var w = try al.alloc(f64, 2 * m);
    for (0..m) |k| {
        w[2 * k] = @min(dom[2 * k], dom[2 * k + 1]);
        w[2 * k + 1] = @max(dom[2 * k], dom[2 * k + 1]);
    }
    var grow = try al.alloc(u8, 2 * m);
    @memset(grow, 0);
    var ver: u32 = 1;
    var evals: usize = 0;
    var lo: usize = 0;
    for (segs, 0..) |s, si| {
        defer lo = s.end;
        if (seen[s.id] == ver) {
            if (graphs[s.id].?.din * 2 == w.len) continue;
        }
        evals += 1;
        const g: ?Graph = blk: {
            if (evals > MAX_EVALS) break :blk null;
            if (graphs[s.id]) |g| break :blk if (g.din * 2 == w.len) g else null;
            const g = psc.segGraph(al, code, lo, s.end, w.len / 2, MAX_N) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :blk null,
            };
            graphs[s.id] = .{ .nodes = g.nodes, .outs = g.outs, .din = w.len / 2 };
            break :blk graphs[s.id].?;
        };
        const gg = g orelse {
            // no se sabe qué deja: de aquí en adelante, nada
            for (segs[si..]) |t| ok[t.id] = false;
            return ok;
        };
        seen[s.id] = ver;
        const D = gg.outs.len;
        const out = try al.alloc(f64, 2 * D);
        var ev = Eval{ .nodes = gg.nodes, .dom = w, .al = al };
        const rg = try ev.ranges(try ev.none(), 0);
        for (gg.outs, 0..) |o, k| {
            out[2 * k] = rg.r[o].lo;
            out[2 * k + 1] = rg.r[o].hi;
            if (!rg.r[o].fin) {
                out[2 * k] = -std.math.inf(f64);
                out[2 * k + 1] = std.math.inf(f64);
            }
        }
        if (!try ev.check(rg, gg.outs, 0)) ok[s.id] = false;
        if (2 * D != w.len) {
            w = out;
            grow = try al.alloc(u8, 2 * D);
            @memset(grow, 0);
            ver += 1;
            continue;
        }
        var changed = false;
        for (0..2 * D) |k| {
            const up = k % 2 == 1;
            if (if (up) out[k] <= w[k] else out[k] >= w[k]) continue;
            changed = true;
            grow[k] +|= 1;
            var v = @abs(out[k]);
            const away = (out[k] > 0) == up;
            if (grow[k] > 12 and away) v = for ([_]f64{ 1e6, 1e15, 1e100 }) |c| {
                if (v < c / 2) break c;
            } else std.math.inf(f64);
            w[k] = if (grow[k] > 12 and !away) 0 else if (out[k] < 0) -v else v;
        }
        if (changed) ver += 1;
    }
    return ok;
}

/// Intervalos de todos los nodos en un entorno y los de cada rama de sus selecciones.
const Level = struct {
    r: []Rng,
    lim: []const Rng,
    subs: std.ArrayList(Sub) = .empty,
};
const Sub = struct { cond: u32, val: bool, lv: ?*Level };

const Eval = struct {
    nodes: []const Node,
    dom: []const f64,
    al: std.mem.Allocator,

    /// Entorno sin nada sabido.
    fn none(e: *Eval) ![]Rng {
        const l = try e.al.alloc(Rng, e.nodes.len);
        @memset(l, .{});
        return l;
    }

    fn ranges(e: *Eval, lim: []const Rng, depth: u32) error{OutOfMemory}!*Level {
        const lv = try e.al.create(Level);
        lv.* = .{ .r = try e.al.alloc(Rng, e.nodes.len), .lim = lim };
        for (e.nodes, 0..) |n, id| {
            var r = psc.rangeOf(e.nodes, lv.r, id, e.dom);
            if (n.kind == .sel) {
                const t = try e.arm(lv, n.a, true, id, depth);
                const f = try e.arm(lv, n.a, false, id, depth);
                // (una rama imposible no aporta nada)
                if (t == null and f == null) {
                    r = lv.r[n.b];
                } else if (t == null or f == null) {
                    r = if (t) |x| x.r[n.b] else f.?.r[n.c];
                } else {
                    const a = t.?.r[n.b];
                    const b = f.?.r[n.c];
                    r = .{ .int = a.int and b.int };
                    if (a.fin and b.fin) r = .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi), .int = a.int and b.int, .fin = true };
                }
            }
            if (r.fin and lim[id].lo > -std.math.inf(f64)) r.lo = @max(r.lo, lim[id].lo);
            if (r.fin and lim[id].hi < std.math.inf(f64)) r.hi = @min(r.hi, lim[id].hi);
            lv.r[id] = r;
        }
        return lv;
    }

    /// Intervalos sabiendo que `cond` vale `val`; null: no puede ser. Los nodos posteriores a
    /// `upto` aún no están calculados en `lv`, y no hacen falta: la rama va antes.
    fn arm(e: *Eval, lv: *Level, cond: u32, val: bool, upto: usize, depth: u32) !?*Level {
        for (lv.subs.items) |s| if (s.cond == cond and s.val == val) return s.lv;
        var res: ?*Level = lv;
        if (depth < MAX_DEPTH) {
            const lim = try e.al.dupe(Rng, lv.lim);
            if (e.assume(lv.r, lim, cond, val)) {
                var sub = Eval{ .nodes = e.nodes[0..upto], .dom = e.dom, .al = e.al };
                res = try sub.ranges(lim[0..upto], depth + 1);
            } else res = null;
        }
        try lv.subs.append(e.al, .{ .cond = cond, .val = val, .lv = res });
        return res;
    }

    fn isBool(e: *const Eval, id: u32) bool {
        const n = e.nodes[id];
        return switch (n.kind) {
            .bin => switch (n.op) {
                .lt, .le, .eq, .ne => true,
                .@"and", .@"or", .xor => e.isBool(n.a) and e.isBool(n.b),
                else => false,
            },
            .un => n.op == .not_boolean,
            .konst => n.op == .true,
            .sel => e.isBool(n.b) and e.isBool(n.c),
            else => false,
        };
    }

    /// Añade a `lim` lo que se deduce de que `id` sea cierto o falso. false: contradicción.
    fn assume(e: *const Eval, r: []const Rng, lim: []Rng, id: u32, val: bool) bool {
        const n = e.nodes[id];
        if (n.kind == .un and n.op == .not_boolean) return e.assume(r, lim, n.a, !val);
        if (n.kind != .bin) return true;
        switch (n.op) {
            .@"and" => return !(val and e.isBool(id)) or (e.assume(r, lim, n.a, true) and e.assume(r, lim, n.b, true)),
            .@"or" => return !(!val and e.isBool(id)) or (e.assume(r, lim, n.a, false) and e.assume(r, lim, n.b, false)),
            .lt, .le => {
                const a = r[n.a];
                const b = r[n.b];
                if (!a.fin or !b.fin) return true;
                if (val) return e.narrow(r, lim, n.a, a.lo, b.hi, 0) and e.narrow(r, lim, n.b, a.lo, b.hi, 0);
                return e.narrow(r, lim, n.a, b.lo, a.hi, 0) and e.narrow(r, lim, n.b, b.lo, a.hi, 0);
            },
            else => return true,
        }
    }

    /// El nodo `id` está en [lo0, hi0]: lo anota y lo lleva a sus operandos. false: vacío.
    fn narrow(e: *const Eval, r: []const Rng, lim: []Rng, id: u32, lo0: f64, hi0: f64, d: u32) bool {
        const lo = @max(@max(lo0, lim[id].lo), r[id].lo);
        const hi = @min(@min(hi0, lim[id].hi), r[id].hi);
        if (lo > hi) return false;
        lim[id].lo = lo;
        lim[id].hi = hi;
        const n = e.nodes[id];
        if (d >= 16) return true;
        // holgura para deshacer un redondeo
        const sl = struct {
            fn f(a: f64, b: f64, c: f64) f64 {
                return 1e-12 * (@abs(a) + @abs(b) + @abs(c)) + 1e-150;
            }
        }.f;
        switch (n.kind) {
            .un => if (n.op == .neg) return e.narrow(r, lim, n.a, -hi, -lo, d + 1),
            .bin => {
                const a = r[n.a];
                const b = r[n.b];
                if (!a.fin or !b.fin) return true;
                const s = sl(@max(@abs(lo), @abs(hi)), @max(@abs(a.lo), @abs(a.hi)), @max(@abs(b.lo), @abs(b.hi)));
                switch (n.op) {
                    .add => return e.narrow(r, lim, n.a, lo - b.hi - s, hi - b.lo + s, d + 1) and
                        e.narrow(r, lim, n.b, lo - a.hi - s, hi - a.lo + s, d + 1),
                    .sub => return e.narrow(r, lim, n.a, lo + b.lo - s, hi + b.hi + s, d + 1) and
                        e.narrow(r, lim, n.b, a.lo - hi - s, a.hi - lo + s, d + 1),
                    .mul => if (n.a == n.b) {
                        const q = @sqrt(@max(hi, 0)) * (1 + 1e-12) + 1e-150;
                        return e.narrow(r, lim, n.a, -q, q, d + 1);
                    } else for ([2][2]u32{ .{ n.a, n.b }, .{ n.b, n.a } }) |p| {
                        const kn = e.nodes[p[1]];
                        if (kn.kind != .konst or !(@abs(kn.val) > 1e-100) or !(@abs(kn.val) < 1e100)) continue;
                        const x = lo / kn.val;
                        const y = hi / kn.val;
                        const t = sl(x, y, 0);
                        return e.narrow(r, lim, p[0], @min(x, y) - t, @max(x, y) + t, d + 1);
                    },
                    else => {},
                }
            },
            else => {},
        }
        return true;
    }

    /// ¿Son finitos los operandos de todas las comparaciones que cuentan para `roots`? Las de una
    /// rama se miran en el entorno de esa rama: si no se toma, su valor no se usa.
    fn check(e: *Eval, lv: *Level, roots: []const u32, depth: u32) error{OutOfMemory}!bool {
        const done = try e.al.alloc(bool, e.nodes.len);
        @memset(done, false);
        var stk: std.ArrayList(u32) = .empty;
        try stk.appendSlice(e.al, roots);
        while (stk.pop()) |id| {
            if (done[id]) continue;
            done[id] = true;
            const n = e.nodes[id];
            switch (n.kind) {
                .input, .konst => {},
                .un => try stk.append(e.al, n.a),
                .bin => {
                    switch (n.op) {
                        .lt, .le => if (!lv.r[n.a].fin or !lv.r[n.b].fin) return false,
                        else => {},
                    }
                    try stk.append(e.al, n.a);
                    try stk.append(e.al, n.b);
                },
                .sel => {
                    try stk.append(e.al, n.a);
                    inline for (.{ .{ n.b, true }, .{ n.c, false } }) |x| {
                        const sub: ?*Level = for (lv.subs.items) |s| {
                            if (s.cond == n.a and s.val == x[1]) break s.lv;
                        } else lv;
                        if (sub) |sv| {
                            if (sv == lv) {
                                try stk.append(e.al, x[0]);
                            } else if (!try e.check(sv, &.{x[0]}, depth + 1)) return false;
                        }
                    }
                },
            }
        }
        return true;
    }
};
