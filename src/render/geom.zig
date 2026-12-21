//! Geometría: matrices afines (doble precisión), rectángulos y paths en espacio de usuario.
const std = @import("std");

pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity = Matrix{};

    pub fn fromArray(v: [6]f64) Matrix {
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }

    /// m × n: primero m, luego n (convención PDF: CTM' = cm × CTM).
    pub fn mul(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .e = m.e * n.a + m.f * n.c + n.e,
            .f = m.e * n.b + m.f * n.d + n.f,
        };
    }

    pub inline fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }
    pub inline fn applyVec(m: Matrix, x: f64, y: f64) [2]f64 {
        return .{ m.a * x + m.c * y, m.b * x + m.d * y };
    }

    pub fn det(m: Matrix) f64 {
        return m.a * m.d - m.b * m.c;
    }

    pub fn invert(m: Matrix) ?Matrix {
        const dt = m.det();
        if (dt == 0 or !std.math.isFinite(dt)) return null;
        const id = 1.0 / dt;
        const a = m.d * id;
        const b = -m.b * id;
        const c = -m.c * id;
        const d = m.a * id;
        return .{ .a = a, .b = b, .c = c, .d = d, .e = -(m.e * a + m.f * c), .f = -(m.e * b + m.f * d) };
    }

    /// Factor de escala medio (raíz del determinante).
    pub fn scale(m: Matrix) f64 {
        return @sqrt(@abs(m.det()));
    }
    /// Mayor valor singular (cuánto puede estirar la matriz un vector unidad).
    pub fn maxScale(m: Matrix) f64 {
        const p = m.a * m.a + m.b * m.b;
        const q = m.c * m.c + m.d * m.d;
        const r = m.a * m.c + m.b * m.d;
        const s = (p + q) / 2;
        const t = @sqrt(@max(0, (p - q) * (p - q) / 4 + r * r));
        return @sqrt(s + t);
    }
    pub fn minScale(m: Matrix) f64 {
        const p = m.a * m.a + m.b * m.b;
        const q = m.c * m.c + m.d * m.d;
        const r = m.a * m.c + m.b * m.d;
        const s = (p + q) / 2;
        const t = @sqrt(@max(0, (p - q) * (p - q) / 4 + r * r));
        return @sqrt(@max(0, s - t));
    }

    pub fn isFinite(m: Matrix) bool {
        return std.math.isFinite(m.a) and std.math.isFinite(m.b) and std.math.isFinite(m.c) and
            std.math.isFinite(m.d) and std.math.isFinite(m.e) and std.math.isFinite(m.f);
    }

    pub fn translate(tx: f64, ty: f64) Matrix {
        return .{ .e = tx, .f = ty };
    }
    pub fn scaling(sx: f64, sy: f64) Matrix {
        return .{ .a = sx, .d = sy };
    }

    /// Caja envolvente del rectángulo r transformado.
    pub fn transformRect(m: Matrix, r: Rect) Rect {
        const p = [4][2]f64{ m.apply(r.x0, r.y0), m.apply(r.x1, r.y0), m.apply(r.x0, r.y1), m.apply(r.x1, r.y1) };
        var o = Rect{ .x0 = p[0][0], .y0 = p[0][1], .x1 = p[0][0], .y1 = p[0][1] };
        for (p[1..]) |q| o.include(q[0], q[1]);
        return o;
    }
};

pub const Rect = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    pub const empty = Rect{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };

    pub fn include(r: *Rect, x: f64, y: f64) void {
        r.x0 = @min(r.x0, x);
        r.y0 = @min(r.y0, y);
        r.x1 = @max(r.x1, x);
        r.y1 = @max(r.y1, y);
    }
    pub fn intersect(a: Rect, b: Rect) Rect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
    pub fn isEmpty(r: Rect) bool {
        return !(r.x1 > r.x0 and r.y1 > r.y0);
    }
    pub fn width(r: Rect) f64 {
        return r.x1 - r.x0;
    }
    pub fn height(r: Rect) f64 {
        return r.y1 - r.y0;
    }
};

/// Rectángulo entero de píxeles [x0, x1) × [y0, y1).
pub const IRect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    pub fn fromRect(r: Rect) IRect {
        if (r.isEmpty()) return .{};
        const lim = 1 << 24;
        return .{
            .x0 = @intFromFloat(std.math.clamp(@floor(r.x0), -lim, lim)),
            .y0 = @intFromFloat(std.math.clamp(@floor(r.y0), -lim, lim)),
            .x1 = @intFromFloat(std.math.clamp(@ceil(r.x1), -lim, lim)),
            .y1 = @intFromFloat(std.math.clamp(@ceil(r.y1), -lim, lim)),
        };
    }
    pub fn intersect(a: IRect, b: IRect) IRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
    pub fn isEmpty(r: IRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }
    pub fn w(r: IRect) usize {
        return if (r.x1 > r.x0) @intCast(r.x1 - r.x0) else 0;
    }
    pub fn h(r: IRect) usize {
        return if (r.y1 > r.y0) @intCast(r.y1 - r.y0) else 0;
    }
    pub fn area(r: IRect) usize {
        return r.w() * r.h();
    }
    pub fn toRect(r: IRect) Rect {
        return .{ .x0 = @floatFromInt(r.x0), .y0 = @floatFromInt(r.y0), .x1 = @floatFromInt(r.x1), .y1 = @floatFromInt(r.y1) };
    }
    pub fn eql(a: IRect, b: IRect) bool {
        return a.x0 == b.x0 and a.y0 == b.y0 and a.x1 == b.x1 and a.y1 == b.y1;
    }
    /// ¿`b` (no vacío) está dentro de `a`?
    pub fn containsRect(a: IRect, b: IRect) bool {
        return b.x0 >= a.x0 and b.y0 >= a.y0 and b.x1 <= a.x1 and b.y1 <= a.y1;
    }
    pub fn outset(r: IRect, d: i32) IRect {
        return .{ .x0 = r.x0 -| d, .y0 = r.y0 -| d, .x1 = r.x1 +| d, .y1 = r.y1 +| d };
    }
};

pub const Verb = enum(u8) { move, line, curve, close };

/// Path en espacio de usuario. Los puntos de las curvas van de tres en tres (c1, c2, fin).
pub const Path = struct {
    verbs: std.ArrayList(Verb) = .empty,
    pts: std.ArrayList([2]f64) = .empty,
    cur: [2]f64 = .{ 0, 0 },
    start: [2]f64 = .{ 0, 0 },
    has_cur: bool = false,

    pub fn reset(p: *Path) void {
        p.verbs.clearRetainingCapacity();
        p.pts.clearRetainingCapacity();
        p.has_cur = false;
    }
    pub fn deinit(p: *Path, gpa: std.mem.Allocator) void {
        p.verbs.deinit(gpa);
        p.pts.deinit(gpa);
    }
    pub fn isEmpty(p: *const Path) bool {
        return p.verbs.items.len == 0;
    }

    pub fn moveTo(p: *Path, gpa: std.mem.Allocator, x: f64, y: f64) !void {
        // Un moveto seguido de otro: se sustituye.
        if (p.verbs.items.len > 0 and p.verbs.items[p.verbs.items.len - 1] == .move) {
            p.pts.items[p.pts.items.len - 1] = .{ x, y };
        } else {
            try p.verbs.append(gpa, .move);
            try p.pts.append(gpa, .{ x, y });
        }
        p.cur = .{ x, y };
        p.start = p.cur;
        p.has_cur = true;
    }
    pub fn lineTo(p: *Path, gpa: std.mem.Allocator, x: f64, y: f64) !void {
        if (!p.has_cur) return p.moveTo(gpa, x, y);
        try p.verbs.append(gpa, .line);
        try p.pts.append(gpa, .{ x, y });
        p.cur = .{ x, y };
    }
    pub fn curveTo(p: *Path, gpa: std.mem.Allocator, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) !void {
        if (!p.has_cur) try p.moveTo(gpa, x1, y1);
        try p.verbs.append(gpa, .curve);
        try p.pts.appendSlice(gpa, &.{ .{ x1, y1 }, .{ x2, y2 }, .{ x3, y3 } });
        p.cur = .{ x3, y3 };
    }
    /// Como curveTo, pero colapsa a lineTo las cúbicas rectas (controles en extremos o colineales
    /// dentro del segmento [p0, p3]).
    pub fn cubicOrLine(p: *Path, gpa: std.mem.Allocator, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) !void {
        if (!p.has_cur) return p.curveTo(gpa, x1, y1, x2, y2, x3, y3);
        const x0 = p.cur[0];
        const y0 = p.cur[1];
        if ((x1 == x0 and y1 == y0 and x2 == x3 and y2 == y3) or
            (x1 == x3 and y1 == y3 and x2 == x0 and y2 == y0) or
            (x3 == x0 and y3 == y0 and x1 == x0 and y1 == y0 and x2 == x0 and y2 == y0))
        {
            return p.lineTo(gpa, x3, y3);
        }
        const dx = x3 - x0;
        const dy = y3 - y0;
        const len2 = dx * dx + dy * dy;
        const len4 = len2 * len2;
        if (len2 > 0 and std.math.isFinite(len4)) {
            const c1 = (x1 - x0) * dy - (y1 - y0) * dx;
            const c2 = (x2 - x0) * dy - (y2 - y0) * dx;
            const lim = 1e-18 * len4;
            if (c1 * c1 <= lim and c2 * c2 <= lim) {
                const t1 = (x1 - x0) * dx + (y1 - y0) * dy;
                const t2 = (x2 - x0) * dx + (y2 - y0) * dy;
                if (t1 >= 0 and t1 <= len2 and t2 >= 0 and t2 <= len2) {
                    return p.lineTo(gpa, x3, y3);
                }
            }
        }
        return p.curveTo(gpa, x1, y1, x2, y2, x3, y3);
    }
    pub fn close(p: *Path, gpa: std.mem.Allocator) !void {
        if (!p.has_cur) return;
        if (p.verbs.items.len > 0 and p.verbs.items[p.verbs.items.len - 1] == .close) return;
        try p.verbs.append(gpa, .close);
        p.cur = p.start;
    }
    pub fn rect(p: *Path, gpa: std.mem.Allocator, x: f64, y: f64, w: f64, h: f64) !void {
        try p.verbs.ensureUnusedCapacity(gpa, 5);
        try p.pts.ensureUnusedCapacity(gpa, 4);
        if (p.verbs.items.len > 0 and p.verbs.items[p.verbs.items.len - 1] == .move) {
            _ = p.verbs.pop();
            _ = p.pts.pop();
        }
        p.verbs.appendSliceAssumeCapacity(&.{ .move, .line, .line, .line, .close });
        p.pts.appendSliceAssumeCapacity(&.{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } });
        p.start = .{ x, y };
        p.cur = p.start;
        p.has_cur = true;
    }

    /// Caja envolvente (de los puntos de control) en espacio de usuario.
    pub fn bounds(p: *const Path) Rect {
        var r = Rect.empty;
        for (p.pts.items) |q| r.include(q[0], q[1]);
        return r;
    }

    /// Si el path es un único rectángulo alineado con los ejes, lo devuelve.
    pub fn asRect(p: *const Path) ?Rect {
        const v = p.verbs.items;
        const q = p.pts.items;
        var n = v.len;
        if (n > 0 and v[n - 1] == .close) n -= 1;
        if (!(n == 4 or n == 5)) return null;
        if (v[0] != .move) return null;
        for (v[1..n]) |vv| if (vv != .line) return null;
        if (n == 5) {
            if (q[4][0] != q[0][0] or q[4][1] != q[0][1]) return null;
        }
        const a = q[0];
        const b = q[1];
        const c = q[2];
        const d = q[3];
        if ((a[0] == b[0] and b[1] == c[1] and c[0] == d[0] and d[1] == a[1]) or
            (a[1] == b[1] and b[0] == c[0] and c[1] == d[1] and d[0] == a[0]))
        {
            return .{ .x0 = @min(a[0], c[0]), .y0 = @min(a[1], c[1]), .x1 = @max(a[0], c[0]), .y1 = @max(a[1], c[1]) };
        }
        return null;
    }
};
