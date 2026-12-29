//! Intérprete ligero de bytecode TrueType para fuentes CJK «tricky» (DFKaiShu, MingLiU,
//! HuaTian, DLC...) cuyos glifos compuestos construyen/colocan sus trazos mediante instrucciones
//! en `fpgm`, `prep` y `glyf`. No se ejecuta en fuentes normales.
const std = @import("std");
const geom = @import("geom.zig");
const Path = geom.Path;
const Allocator = std.mem.Allocator;

const MAX_STACK = 4096;
const MAX_CALL_DEPTH = 32;
const MAX_STEPS: u32 = 250_000;
const MAX_PTS: usize = 4096;

/// Punto en el espacio de la VM (coordenadas F26.6: 64 = 1 píxel).
const Pt = struct {
    x: i32 = 0,
    y: i32 = 0,
    ox: i32 = 0,
    oy: i32 = 0,
    on_curve: bool = false,
    touch_x: bool = false,
    touch_y: bool = false,
};

const RoundMode = enum { grid, half_grid, double_grid, down_grid, up_grid, off };

const GState = struct {
    pvx: i32 = 0x4000, // F2.14 (1.0, 0.0)
    pvy: i32 = 0,
    fvx: i32 = 0x4000,
    fvy: i32 = 0,
    dpvx: i32 = 0x4000,
    dpvy: i32 = 0,
    rp0: u32 = 0,
    rp1: u32 = 0,
    rp2: u32 = 0,
    loop: u32 = 1,
    round: RoundMode = .grid,
    min_dist: i32 = 64,
    cvt_cutin: i32 = 68, // 17/16 px
    single_width_cutin: i32 = 0,
    single_width_val: i32 = 0,
    auto_flip: bool = true,
    delta_base: i32 = 9,
    delta_shift: u5 = 3,
    instruct_ctrl: u8 = 0,
};

const FuncDef = struct {
    code: []const u8,
};

/// Estado compartido por fuente (fpgm + prep ya ejecutados a `ppem = unitsPerEm`).
pub const Program = struct {
    units: u16,
    ppem: i32,
    fdefs: []?FuncDef,
    cvt_init: []i32,
    storage_init: []i32,
    gs_init: GState,

    pub fn init(gpa: Allocator, units_in: u16, fpgm: []const u8, prep: []const u8, cvt_raw: []const u8, max_fdefs: u32, max_storage: u32) !Program {
        const units: u16 = @max(16, units_in);
        const ppem: i32 = @intCast(units);
        const nf: usize = @min(@max(max_fdefs, 512), 4096);
        const ns: usize = @min(@max(max_storage, 256), 4096);
        const fdefs = try gpa.alloc(?FuncDef, nf);
        errdefer gpa.free(fdefs);
        @memset(fdefs, null);

        const ncvt = @min(cvt_raw.len / 2, 65536);
        const cvt = try gpa.alloc(i32, ncvt);
        errdefer gpa.free(cvt);
        // Con ppem == unitsPerEm, 1 FUnit == 1 píxel == 64 en F26.6.
        for (0..ncvt) |i| {
            const v: i16 = @bitCast(rd16(cvt_raw, i * 2));
            cvt[i] = @as(i32, v) * 64;
        }

        const storage = try gpa.alloc(i32, ns);
        errdefer gpa.free(storage);
        @memset(storage, 0);

        var vm = VM{
            .ppem = ppem,
            .fdefs = fdefs,
            .cvt = cvt,
            .storage = storage,
            .gs = .{},
            .pts = &.{},
            .end_pts = &.{},
        };
        if (fpgm.len > 0 and fpgm.len <= (2 << 20)) vm.run(fpgm, 0);
        if (prep.len > 0 and prep.len <= (2 << 20)) {
            vm.sp = 0;
            vm.steps = 0;
            vm.gs = .{};
            vm.run(prep, 0);
        }
        return .{
            .units = units,
            .ppem = ppem,
            .fdefs = fdefs,
            .cvt_init = cvt,
            .storage_init = storage,
            .gs_init = vm.gs,
        };
    }

    pub fn deinit(p: *Program, gpa: Allocator) void {
        gpa.free(p.fdefs);
        gpa.free(p.cvt_init);
        gpa.free(p.storage_init);
    }

    /// Ejecuta las instrucciones de un glifo sobre `pts` (en FUnits, con 4 puntos fantasma al final).
    /// Devuelve los puntos ya transformados en F26.6 (dividir por 64 para FUnits).
    pub fn runGlyph(p: *const Program, gpa: Allocator, code: []const u8, pts_funit: [][2]i32, on_curve: []bool, end_pts: []const u16, xmin: i32, adv_w: i32, lsb: i32) !void {
        if (code.len == 0 or pts_funit.len == 0 or pts_funit.len + 4 > MAX_PTS) return;
        const n = pts_funit.len;
        var pts_stack: [512]Pt = undefined;
        const pts_heap = n + 4 > pts_stack.len;
        const pts = if (pts_heap) try gpa.alloc(Pt, n + 4) else pts_stack[0 .. n + 4];
        defer if (pts_heap) gpa.free(pts);
        for (0..n) |i| {
            const x64 = pts_funit[i][0] *% 64;
            const y64 = pts_funit[i][1] *% 64;
            pts[i] = .{ .x = x64, .y = y64, .ox = x64, .oy = y64, .on_curve = on_curve[i] };
        }
        // 4 puntos fantasma estándar TrueType (origin_x, advance_x, top_origin, top_advance)
        const p0x = (xmin - lsb) *% 64;
        pts[n] = .{ .x = p0x, .y = 0, .ox = p0x, .oy = 0 };
        pts[n + 1] = .{ .x = p0x +% adv_w *% 64, .y = 0, .ox = p0x +% adv_w *% 64, .oy = 0 };
        pts[n + 2] = .{ .x = 0, .y = 0, .ox = 0, .oy = 0 };
        pts[n + 3] = .{ .x = 0, .y = 0, .ox = 0, .oy = 0 };

        var cvt_stack: [512]i32 = undefined;
        const cvt_heap = p.cvt_init.len > cvt_stack.len;
        const cvt = if (cvt_heap) try gpa.dupe(i32, p.cvt_init) else blk: {
            @memcpy(cvt_stack[0..p.cvt_init.len], p.cvt_init);
            break :blk cvt_stack[0..p.cvt_init.len];
        };
        defer if (cvt_heap) gpa.free(cvt);

        var storage_stack: [512]i32 = undefined;
        const storage_heap = p.storage_init.len > storage_stack.len;
        const storage = if (storage_heap) try gpa.dupe(i32, p.storage_init) else blk: {
            @memcpy(storage_stack[0..p.storage_init.len], p.storage_init);
            break :blk storage_stack[0..p.storage_init.len];
        };
        defer if (storage_heap) gpa.free(storage);

        var vm = VM{
            .ppem = p.ppem,
            .fdefs = p.fdefs,
            .cvt = cvt,
            .storage = storage,
            .gs = p.gs_init,
            .pts = pts,
            .end_pts = end_pts,
        };
        // Reiniciar vectores y contadores al entrar en un glifo (especificación TrueType)
        vm.gs.pvx = 0x4000;
        vm.gs.pvy = 0;
        vm.gs.fvx = 0x4000;
        vm.gs.fvy = 0;
        vm.gs.dpvx = 0x4000;
        vm.gs.dpvy = 0;
        vm.gs.rp0 = 0;
        vm.gs.rp1 = 0;
        vm.gs.rp2 = 0;
        vm.gs.loop = 1;
        vm.run(code, 0);

        // Desplazar respecto al punto fantasma 0 si fue movido
        const shift_x = pts[n].x -% p0x;
        for (0..n) |i| {
            pts_funit[i][0] = pts[i].x -% shift_x;
            pts_funit[i][1] = pts[i].y;
            on_curve[i] = pts[i].on_curve;
        }
    }
};

/// Detecta fuentes CJK «tricky» por su tabla `name` (como FreeType `tt_check_trickyness`).
pub fn isTrickyName(name_tab: []const u8) bool {
    if (name_tab.len < 6) return false;
    const cnt = rd16(name_tab, 2);
    const str_off: usize = rd16(name_tab, 4);
    if (str_off > name_tab.len) return false;
    const needles = [_][]const u8{
        "DFKai", "MingLiU", "PMingLiU", "HuaTian", "DLCLiShu", "DLCYen", "DLCHay", "kaiu",
    };
    var buf: [128]u8 = undefined;
    var i: usize = 0;
    while (i < @min(cnt, 64)) : (i += 1) {
        const rec = 6 + i * 12;
        if (rec + 12 > name_tab.len) break;
        const pid = rd16(name_tab, rec);
        const nid = rd16(name_tab, rec + 6);
        if (nid != 1 and nid != 4 and nid != 6) continue;
        const ln: usize = rd16(name_tab, rec + 8);
        const off: usize = str_off + rd16(name_tab, rec + 10);
        if (off + ln > name_tab.len) continue;
        const raw = name_tab[off .. off + ln];
        var ascii_len: usize = 0;
        if (pid == 0 or pid == 3) {
            var j: usize = 0;
            while (j + 1 < raw.len and ascii_len < buf.len) : (j += 2) {
                if (raw[j] == 0 and raw[j + 1] >= 0x20 and raw[j + 1] < 0x7f) {
                    buf[ascii_len] = raw[j + 1];
                    ascii_len += 1;
                }
            }
        } else {
            ascii_len = @min(raw.len, buf.len);
            @memcpy(buf[0..ascii_len], raw[0..ascii_len]);
        }
        const s = buf[0..ascii_len];
        for (needles) |nd| {
            if (std.mem.indexOf(u8, s, nd) != null) return true;
        }
    }
    return false;
}

const VM = struct {
    ppem: i32,
    fdefs: []?FuncDef,
    cvt: []i32,
    storage: []i32,
    gs: GState,
    pts: []Pt,
    end_pts: []const u16,
    stack: [MAX_STACK]i32 = undefined,
    sp: usize = 0,
    steps: u32 = 0,
    err: bool = false,

    inline fn push(v: *VM, x: i32) void {
        if (v.sp >= MAX_STACK) {
            v.err = true;
            return;
        }
        v.stack[v.sp] = x;
        v.sp += 1;
    }

    inline fn pop(v: *VM) i32 {
        if (v.sp == 0) {
            v.err = true;
            return 0;
        }
        v.sp -= 1;
        return v.stack[v.sp];
    }

    inline fn proj(v: *const VM, dx: i32, dy: i32) i32 {
        const dot: i64 = @as(i64, dx) * v.gs.pvx + @as(i64, dy) * v.gs.pvy;
        return @intCast(std.math.clamp((dot + 0x2000) >> 14, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    inline fn dualProj(v: *const VM, dx: i32, dy: i32) i32 {
        const dot: i64 = @as(i64, dx) * v.gs.dpvx + @as(i64, dy) * v.gs.dpvy;
        return @intCast(std.math.clamp((dot + 0x2000) >> 14, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    inline fn movePoint(v: *VM, idx: u32, dist: i32) void {
        if (idx >= v.pts.len) return;
        const p = &v.pts[idx];
        const denom: i128 = @as(i128, v.gs.pvx) * v.gs.fvx + @as(i128, v.gs.pvy) * v.gs.fvy;
        if (@abs(denom) < (1 << 16)) return; // pv y fv casi ortogonales
        if (v.gs.fvx != 0) {
            const num: i128 = @as(i128, dist) * @as(i128, v.gs.fvx) * 0x4000;
            const dx: i32 = @intCast(std.math.clamp(@divTrunc(num, denom), std.math.minInt(i32) / 2, std.math.maxInt(i32) / 2));
            p.x +%= dx;
            p.touch_x = true;
        }
        if (v.gs.fvy != 0) {
            const num: i128 = @as(i128, dist) * @as(i128, v.gs.fvy) * 0x4000;
            const dy: i32 = @intCast(std.math.clamp(@divTrunc(num, denom), std.math.minInt(i32) / 2, std.math.maxInt(i32) / 2));
            p.y +%= dy;
            p.touch_y = true;
        }
    }

    inline fn roundVal(v: *const VM, val: i32) i32 {
        const neg = val < 0;
        const a: i64 = if (neg) -@as(i64, val) else @as(i64, val);
        const r: i64 = switch (v.gs.round) {
            .off => a,
            .grid => (a + 32) & ~@as(i64, 63),
            .half_grid => (a & ~@as(i64, 63)) + 32,
            .double_grid => (a + 16) & ~@as(i64, 31),
            .down_grid => a & ~@as(i64, 63),
            .up_grid => (a + 63) & ~@as(i64, 63),
        };
        const out: i64 = if (neg) -r else r;
        return @intCast(std.math.clamp(out, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    fn setVecLine(v: *VM, p1_i: u32, p2_i: u32, perp: bool, set_fv: bool, dual: bool) void {
        if (p1_i >= v.pts.len or p2_i >= v.pts.len) return;
        const p1 = v.pts[p1_i];
        const p2 = v.pts[p2_i];
        var dx: f64 = @floatFromInt(if (dual) @as(i64, p1.ox) - @as(i64, p2.ox) else @as(i64, p1.x) - @as(i64, p2.x));
        var dy: f64 = @floatFromInt(if (dual) @as(i64, p1.oy) - @as(i64, p2.oy) else @as(i64, p1.y) - @as(i64, p2.y));
        const len = std.math.hypot(dx, dy);
        var vx: i32 = 0x4000;
        var vy: i32 = 0;
        if (len > 1e-6) {
            if (perp) {
                const t = dx;
                dx = -dy;
                dy = t;
            }
            vx = @intFromFloat(@round(dx / len * 16384.0));
            vy = @intFromFloat(@round(dy / len * 16384.0));
        } else if (perp) {
            vx = 0;
            vy = 0x4000;
        }
        if (dual) {
            v.gs.dpvx = vx;
            v.gs.dpvy = vy;
            if (!set_fv) {
                v.gs.pvx = vx;
                v.gs.pvy = vy;
            }
        } else if (set_fv) {
            v.gs.fvx = vx;
            v.gs.fvy = vy;
        } else {
            v.gs.pvx = vx;
            v.gs.pvy = vy;
            v.gs.dpvx = vx;
            v.gs.dpvy = vy;
        }
    }

    inline fn charge(v: *VM, n: usize) bool {
        v.steps +|= @intCast(@min(n, MAX_STEPS + 1));
        if (v.steps > MAX_STEPS) {
            v.err = true;
            return false;
        }
        return true;
    }

    fn skipBranch(v: *VM, code: []const u8, start: usize, stop_at_else: bool) usize {
        var pc = start;
        var nest: u32 = 0;
        while (pc < code.len) {
            if (!v.charge(1)) return code.len;
            const op = code[pc];
            pc += 1;
            switch (op) {
                0x40 => {
                    if (pc < code.len) pc += 1 + @as(usize, code[pc]);
                },
                0x41 => {
                    if (pc < code.len) pc += 1 + 2 * @as(usize, code[pc]);
                },
                0xB0...0xB7 => pc += (op - 0xB0 + 1),
                0xB8...0xBF => pc += 2 * (op - 0xB8 + 1),
                0x58 => nest += 1, // IF
                0x1B => if (nest == 0 and stop_at_else) return pc, // ELSE
                0x59 => { // EIF
                    if (nest == 0) return pc;
                    nest -= 1;
                },
                else => {},
            }
        }
        return code.len;
    }

    fn skipFdef(v: *VM, code: []const u8, start: usize) usize {
        var pc = start;
        while (pc < code.len) {
            if (!v.charge(1)) return code.len;
            const op = code[pc];
            pc += 1;
            switch (op) {
                0x40 => {
                    if (pc < code.len) pc += 1 + @as(usize, code[pc]);
                },
                0x41 => {
                    if (pc < code.len) pc += 1 + 2 * @as(usize, code[pc]);
                },
                0xB0...0xB7 => pc += (op - 0xB0 + 1),
                0xB8...0xBF => pc += 2 * (op - 0xB8 + 1),
                0x2D => return pc, // ENDF
                else => {},
            }
        }
        return code.len;
    }

    fn iup(v: *VM, is_x: bool) void {
        var start: usize = 0;
        for (v.end_pts) |ep| {
            const end: usize = @as(usize, ep) + 1;
            if (end > v.pts.len or end <= start) {
                start = end;
                continue;
            }
            const seg = v.pts[start..end];
            const n = seg.len;
            if (!v.charge(n)) return;
            var first: ?usize = null;
            for (seg, 0..) |pt, k| {
                if (if (is_x) pt.touch_x else pt.touch_y) {
                    first = k;
                    break;
                }
            }
            const f = first orelse {
                start = end;
                continue;
            };
            var cur = f;
            while (true) {
                var nxt = (cur + 1) % n;
                while (nxt != f and !(if (is_x) seg[nxt].touch_x else seg[nxt].touch_y)) {
                    nxt = (nxt + 1) % n;
                }
                if (nxt == cur) {
                    // Solo un punto tocado en todo el contorno: desplazar todos por el mismo delta
                    const d = if (is_x) seg[cur].x -% seg[cur].ox else seg[cur].y -% seg[cur].oy;
                    for (seg, 0..) |*pt, k| {
                        if (k == cur) continue;
                        if (is_x) pt.x = pt.ox +% d else pt.y = pt.oy +% d;
                    }
                    break;
                }
                // Interpolar entre `cur` y `nxt`
                const o1 = if (is_x) seg[cur].ox else seg[cur].oy;
                const c1 = if (is_x) seg[cur].x else seg[cur].y;
                const o2 = if (is_x) seg[nxt].ox else seg[nxt].oy;
                const c2 = if (is_x) seg[nxt].x else seg[nxt].y;
                const lo_o = @min(o1, o2);
                const hi_o = @max(o1, o2);
                const d_lo = if (o1 <= o2) c1 -% o1 else c2 -% o2;
                const d_hi = if (o1 <= o2) c2 -% o2 else c1 -% o1;
                const span_o: i128 = @as(i128, hi_o) - lo_o;
                const span_c: i128 = @as(i128, if (o1 <= o2) c2 else c1) - @as(i128, if (o1 <= o2) c1 else c2);
                const base_c: i128 = if (o1 <= o2) c1 else c2;
                var k = (cur + 1) % n;
                while (k != nxt) : (k = (k + 1) % n) {
                    const orig = if (is_x) seg[k].ox else seg[k].oy;
                    const new_v: i32 = if (orig <= lo_o)
                        orig +% d_lo
                    else if (orig >= hi_o)
                        orig +% d_hi
                    else if (span_o > 0)
                        @intCast(std.math.clamp(base_c + @divTrunc((@as(i128, orig) - lo_o) * span_c, span_o), std.math.minInt(i32), std.math.maxInt(i32)))
                    else
                        orig +% d_lo;
                    if (is_x) seg[k].x = new_v else seg[k].y = new_v;
                }
                if (nxt == f) break;
                cur = nxt;
            }
            start = end;
        }
    }

    fn run(v: *VM, code: []const u8, depth: u32) void {
        if (depth > MAX_CALL_DEPTH or v.err) return;
        var pc: usize = 0;
        while (pc < code.len and !v.err) {
            v.steps += 1;
            if (v.steps > MAX_STEPS) {
                v.err = true;
                return;
            }
            const op_pc = pc;
            const op = code[pc];
            pc += 1;
            switch (op) {
                0x00 => { // SVTCA[y]
                    v.gs.pvx = 0;
                    v.gs.pvy = 0x4000;
                    v.gs.fvx = 0;
                    v.gs.fvy = 0x4000;
                    v.gs.dpvx = 0;
                    v.gs.dpvy = 0x4000;
                },
                0x01 => { // SVTCA[x]
                    v.gs.pvx = 0x4000;
                    v.gs.pvy = 0;
                    v.gs.fvx = 0x4000;
                    v.gs.fvy = 0;
                    v.gs.dpvx = 0x4000;
                    v.gs.dpvy = 0;
                },
                0x02 => { // SPVTCA[y]
                    v.gs.pvx = 0;
                    v.gs.pvy = 0x4000;
                    v.gs.dpvx = 0;
                    v.gs.dpvy = 0x4000;
                },
                0x03 => { // SPVTCA[x]
                    v.gs.pvx = 0x4000;
                    v.gs.pvy = 0;
                    v.gs.dpvx = 0x4000;
                    v.gs.dpvy = 0;
                },
                0x04 => { // SFVTCA[y]
                    v.gs.fvx = 0;
                    v.gs.fvy = 0x4000;
                },
                0x05 => { // SFVTCA[x]
                    v.gs.fvx = 0x4000;
                    v.gs.fvy = 0;
                },
                0x06, 0x07 => { // SPVTL
                    const p2: u32 = @bitCast(v.pop());
                    const p1: u32 = @bitCast(v.pop());
                    v.setVecLine(p1, p2, (op & 1) != 0, false, false);
                },
                0x08, 0x09 => { // SFVTL
                    const p2: u32 = @bitCast(v.pop());
                    const p1: u32 = @bitCast(v.pop());
                    v.setVecLine(p1, p2, (op & 1) != 0, true, false);
                },
                0x0A => { // SPVFS
                    const y = v.pop();
                    const x = v.pop();
                    v.gs.pvx = x;
                    v.gs.pvy = y;
                    v.gs.dpvx = x;
                    v.gs.dpvy = y;
                },
                0x0B => { // SFVFS
                    const y = v.pop();
                    const x = v.pop();
                    v.gs.fvx = x;
                    v.gs.fvy = y;
                },
                0x0C => { // GPV
                    v.push(v.gs.pvx);
                    v.push(v.gs.pvy);
                },
                0x0D => { // GFV
                    v.push(v.gs.fvx);
                    v.push(v.gs.fvy);
                },
                0x0E => { // SFVTPV
                    v.gs.fvx = v.gs.pvx;
                    v.gs.fvy = v.gs.pvy;
                },
                0x0F => { // ISECT
                    const b1: u32 = @bitCast(v.pop());
                    const b0: u32 = @bitCast(v.pop());
                    const a1: u32 = @bitCast(v.pop());
                    const a0: u32 = @bitCast(v.pop());
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len and a0 < v.pts.len and a1 < v.pts.len and b0 < v.pts.len and b1 < v.pts.len) {
                        const ax: f64 = @floatFromInt(@as(i64, v.pts[a1].x) - @as(i64, v.pts[a0].x));
                        const ay: f64 = @floatFromInt(@as(i64, v.pts[a1].y) - @as(i64, v.pts[a0].y));
                        const bx: f64 = @floatFromInt(@as(i64, v.pts[b1].x) - @as(i64, v.pts[b0].x));
                        const by: f64 = @floatFromInt(@as(i64, v.pts[b1].y) - @as(i64, v.pts[b0].y));
                        const det = ax * by - ay * bx;
                        if (std.math.isFinite(det) and @abs(det) > 1e-3) {
                            const dx: f64 = @floatFromInt(@as(i64, v.pts[b0].x) - @as(i64, v.pts[a0].x));
                            const dy: f64 = @floatFromInt(@as(i64, v.pts[b0].y) - @as(i64, v.pts[a0].y));
                            const t = (dx * by - dy * bx) / det;
                            const ox = @round(t * ax);
                            const oy = @round(t * ay);
                            if (std.math.isFinite(ox) and std.math.isFinite(oy)) {
                                const ix: i32 = @intFromFloat(std.math.clamp(ox, @as(f64, @floatFromInt(std.math.minInt(i32) / 2)), @as(f64, @floatFromInt(std.math.maxInt(i32) / 2))));
                                const iy: i32 = @intFromFloat(std.math.clamp(oy, @as(f64, @floatFromInt(std.math.minInt(i32) / 2)), @as(f64, @floatFromInt(std.math.maxInt(i32) / 2))));
                                v.pts[p].x = v.pts[a0].x +% ix;
                                v.pts[p].y = v.pts[a0].y +% iy;
                            }
                        } else {
                            v.pts[p].x = @divTrunc(v.pts[a0].x +% v.pts[a1].x +% v.pts[b0].x +% v.pts[b1].x, 4);
                            v.pts[p].y = @divTrunc(v.pts[a0].y +% v.pts[a1].y +% v.pts[b0].y +% v.pts[b1].y, 4);
                        }
                        v.pts[p].touch_x = true;
                        v.pts[p].touch_y = true;
                    }
                },
                0x10 => v.gs.rp0 = @bitCast(v.pop()),
                0x11 => v.gs.rp1 = @bitCast(v.pop()),
                0x12 => v.gs.rp2 = @bitCast(v.pop()),
                0x13, 0x14, 0x15, 0x16 => _ = v.pop(), // SZP0..SZPS
                0x17 => { // SLOOP
                    const n = v.pop();
                    v.gs.loop = if (n > 0) @min(@as(u32, @intCast(n)), MAX_STACK) else 0;
                },
                0x18 => v.gs.round = .grid,
                0x19 => v.gs.round = .half_grid,
                0x1A => v.gs.min_dist = v.pop(),
                0x1B => pc = v.skipBranch(code, pc, false), // ELSE (saltar hasta EIF)
                0x1C => { // JMPR
                    const off = v.pop();
                    const np: i64 = @as(i64, @intCast(op_pc)) + off;
                    if (np < 0 or np > @as(i64, @intCast(code.len))) {
                        v.err = true;
                        return;
                    }
                    pc = @intCast(np);
                },
                0x1D => v.gs.cvt_cutin = v.pop(),
                0x1E => v.gs.single_width_cutin = v.pop(),
                0x1F => v.gs.single_width_val = v.pop(),
                0x20 => { // DUP
                    const a = v.pop();
                    v.push(a);
                    v.push(a);
                },
                0x21 => _ = v.pop(), // POP
                0x22 => v.sp = 0, // CLEAR
                0x23 => { // SWAP
                    const b = v.pop();
                    const a = v.pop();
                    v.push(b);
                    v.push(a);
                },
                0x24 => v.push(@intCast(v.sp)), // DEPTH
                0x25 => { // CINDEX
                    const k = v.pop();
                    if (k >= 1 and @as(usize, @intCast(k)) <= v.sp) {
                        v.push(v.stack[v.sp - @as(usize, @intCast(k))]);
                    } else v.push(0);
                },
                0x26 => { // MINDEX
                    const k = v.pop();
                    if (k >= 1 and @as(usize, @intCast(k)) <= v.sp) {
                        const idx = v.sp - @as(usize, @intCast(k));
                        const val = v.stack[idx];
                        std.mem.copyForwards(i32, v.stack[idx .. v.sp - 1], v.stack[idx + 1 .. v.sp]);
                        v.stack[v.sp - 1] = val;
                    }
                },
                0x27 => { // ALIGNPTS
                    const p2: u32 = @bitCast(v.pop());
                    const p1: u32 = @bitCast(v.pop());
                    if (p1 < v.pts.len and p2 < v.pts.len) {
                        const d = @divTrunc(v.proj(v.pts[p2].x -% v.pts[p1].x, v.pts[p2].y -% v.pts[p1].y), 2);
                        v.movePoint(p1, d);
                        v.movePoint(p2, 0 -% d);
                    }
                },
                0x2A => { // LOOPCALL
                    const fn_id: u32 = @bitCast(v.pop());
                    const cnt = v.pop();
                    if (fn_id < v.fdefs.len) if (v.fdefs[fn_id]) |fd| {
                        var k: i32 = 0;
                        while (k < cnt and !v.err) : (k += 1) {
                            v.steps += 1;
                            if (v.steps > MAX_STEPS) {
                                v.err = true;
                                return;
                            }
                            v.run(fd.code, depth + 1);
                        }
                    };
                },
                0x2B => { // CALL
                    const fn_id: u32 = @bitCast(v.pop());
                    if (fn_id < v.fdefs.len) if (v.fdefs[fn_id]) |fd| {
                        v.run(fd.code, depth + 1);
                    };
                },
                0x2C => { // FDEF
                    const fn_id: u32 = @bitCast(v.pop());
                    const end_pc = v.skipFdef(code, pc);
                    if (!v.err and fn_id < v.fdefs.len and end_pc > pc) {
                        v.fdefs[fn_id] = .{ .code = code[pc .. end_pc - 1] };
                    }
                    pc = end_pc;
                },
                0x2D => return, // ENDF
                0x2E, 0x2F => { // MDAP
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len) {
                        if ((op & 1) != 0) {
                            const c = v.proj(v.pts[p].x, v.pts[p].y);
                            v.movePoint(p, v.roundVal(c) -% c);
                        } else {
                            if (v.gs.fvx != 0) v.pts[p].touch_x = true;
                            if (v.gs.fvy != 0) v.pts[p].touch_y = true;
                        }
                    }
                    v.gs.rp0 = p;
                    v.gs.rp1 = p;
                },
                0x30 => v.iup(false), // IUP[y]
                0x31 => v.iup(true), // IUP[x]
                0x32, 0x33 => { // SHP
                    const rp = if ((op & 1) != 0) v.gs.rp1 else v.gs.rp2;
                    const d = if (rp < v.pts.len) v.proj(v.pts[rp].x -% v.pts[rp].ox, v.pts[rp].y -% v.pts[rp].oy) else 0;
                    const lp = @min(v.gs.loop, MAX_STACK);
                    v.gs.loop = 1;
                    for (0..lp) |_| {
                        if (v.err or !v.charge(1)) break;
                        const p: u32 = @bitCast(v.pop());
                        v.movePoint(p, d);
                    }
                },
                0x34, 0x35 => { // SHC
                    const cid: u32 = @bitCast(v.pop());
                    const rp = if ((op & 1) != 0) v.gs.rp1 else v.gs.rp2;
                    const d = if (rp < v.pts.len) v.proj(v.pts[rp].x -% v.pts[rp].ox, v.pts[rp].y -% v.pts[rp].oy) else 0;
                    if (cid < v.end_pts.len) {
                        const s0: usize = if (cid == 0) 0 else @as(usize, v.end_pts[cid - 1]) + 1;
                        const s1: usize = @min(v.pts.len, @as(usize, v.end_pts[cid]) + 1);
                        if (s0 < s1) {
                            if (!v.charge(s1 - s0)) return;
                            for (s0..s1) |k| {
                                if (k != rp) v.movePoint(@intCast(k), d);
                            }
                        }
                    }
                },
                0x36, 0x37 => { // SHZ
                    _ = v.pop();
                    const rp = if ((op & 1) != 0) v.gs.rp1 else v.gs.rp2;
                    const d = if (rp < v.pts.len) v.proj(v.pts[rp].x -% v.pts[rp].ox, v.pts[rp].y -% v.pts[rp].oy) else 0;
                    if (!v.charge(v.pts.len)) return;
                    for (0..v.pts.len) |k| {
                        if (k != rp) v.movePoint(@intCast(k), d);
                    }
                },
                0x38 => { // SHPIX
                    const d = v.pop();
                    const lp = @min(v.gs.loop, MAX_STACK);
                    v.gs.loop = 1;
                    for (0..lp) |_| {
                        if (v.err or !v.charge(1)) break;
                        const p: u32 = @bitCast(v.pop());
                        if (p < v.pts.len) {
                            const dx: i32 = @intCast(std.math.clamp((@as(i64, d) * v.gs.fvx + 0x2000) >> 14, std.math.minInt(i32), std.math.maxInt(i32)));
                            const dy: i32 = @intCast(std.math.clamp((@as(i64, d) * v.gs.fvy + 0x2000) >> 14, std.math.minInt(i32), std.math.maxInt(i32)));
                            v.pts[p].x +%= dx;
                            v.pts[p].y +%= dy;
                            if (v.gs.fvx != 0) v.pts[p].touch_x = true;
                            if (v.gs.fvy != 0) v.pts[p].touch_y = true;
                        }
                    }
                },
                0x39 => { // IP
                    const lp = @min(v.gs.loop, MAX_STACK);
                    v.gs.loop = 1;
                    const ok = v.gs.rp1 < v.pts.len and v.gs.rp2 < v.pts.len;
                    const o1 = if (ok) v.dualProj(v.pts[v.gs.rp1].ox, v.pts[v.gs.rp1].oy) else 0;
                    const o2 = if (ok) v.dualProj(v.pts[v.gs.rp2].ox, v.pts[v.gs.rp2].oy) else 0;
                    const c1 = if (ok) v.proj(v.pts[v.gs.rp1].x, v.pts[v.gs.rp1].y) else 0;
                    const c2 = if (ok) v.proj(v.pts[v.gs.rp2].x, v.pts[v.gs.rp2].y) else 0;
                    const orng: i128 = @as(i128, o2) - o1;
                    const crng: i128 = @as(i128, c2) - c1;
                    for (0..lp) |_| {
                        if (v.err or !v.charge(1)) break;
                        const p: u32 = @bitCast(v.pop());
                        if (!ok or p >= v.pts.len) continue;
                        const op_d = v.dualProj(v.pts[p].ox, v.pts[p].oy);
                        const cp = v.proj(v.pts[p].x, v.pts[p].y);
                        const target: i32 = if (orng != 0)
                            @intCast(std.math.clamp(@as(i128, c1) + @divTrunc((@as(i128, op_d) - o1) * crng, orng), std.math.minInt(i32), std.math.maxInt(i32)))
                        else
                            c1;
                        v.movePoint(p, target -% cp);
                    }
                },
                0x3A, 0x3B => { // MSIRP
                    const dist = v.pop();
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len and v.gs.rp0 < v.pts.len) {
                        const cur = v.proj(v.pts[p].x -% v.pts[v.gs.rp0].x, v.pts[p].y -% v.pts[v.gs.rp0].y);
                        v.movePoint(p, dist -% cur);
                    }
                    v.gs.rp1 = v.gs.rp0;
                    v.gs.rp2 = p;
                    if ((op & 1) != 0) v.gs.rp0 = p;
                },
                0x3C => { // ALIGNRP
                    const lp = @min(v.gs.loop, MAX_STACK);
                    v.gs.loop = 1;
                    const ok = v.gs.rp0 < v.pts.len;
                    const c0 = if (ok) v.proj(v.pts[v.gs.rp0].x, v.pts[v.gs.rp0].y) else 0;
                    for (0..lp) |_| {
                        if (v.err or !v.charge(1)) break;
                        const p: u32 = @bitCast(v.pop());
                        if (!ok or p >= v.pts.len) continue;
                        const cp = v.proj(v.pts[p].x, v.pts[p].y);
                        v.movePoint(p, c0 -% cp);
                    }
                },
                0x3D => v.gs.round = .double_grid,
                0x3E, 0x3F => { // MIAP
                    const ci: u32 = @bitCast(v.pop());
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len) {
                        var cv = if (ci < v.cvt.len) v.cvt[ci] else 0;
                        const cp = v.proj(v.pts[p].x, v.pts[p].y);
                        if ((op & 1) != 0) {
                            if (v.gs.cvt_cutin < 0 or @abs(@as(i64, cv) - cp) > @as(u64, @intCast(v.gs.cvt_cutin))) cv = cp;
                            cv = v.roundVal(cv);
                        }
                        v.movePoint(p, cv -% cp);
                    }
                    v.gs.rp0 = p;
                    v.gs.rp1 = p;
                },
                0x40 => { // NPUSHB
                    if (pc >= code.len) break;
                    const n: usize = code[pc];
                    pc += 1;
                    for (0..n) |_| {
                        if (pc >= code.len) break;
                        v.push(code[pc]);
                        pc += 1;
                    }
                },
                0x41 => { // NPUSHW
                    if (pc >= code.len) break;
                    const n: usize = code[pc];
                    pc += 1;
                    for (0..n) |_| {
                        if (pc + 2 > code.len) break;
                        const w: i16 = @bitCast(rd16(code, pc));
                        v.push(w);
                        pc += 2;
                    }
                },
                0x42 => { // WS
                    const val = v.pop();
                    const idx: u32 = @bitCast(v.pop());
                    if (idx < v.storage.len) v.storage[idx] = val;
                },
                0x43 => { // RS
                    const idx: u32 = @bitCast(v.pop());
                    v.push(if (idx < v.storage.len) v.storage[idx] else 0);
                },
                0x44 => { // WCVTP
                    const val = v.pop();
                    const idx: u32 = @bitCast(v.pop());
                    if (idx < v.cvt.len) v.cvt[idx] = val;
                },
                0x45 => { // RCVT
                    const idx: u32 = @bitCast(v.pop());
                    v.push(if (idx < v.cvt.len) v.cvt[idx] else 0);
                },
                0x46, 0x47 => { // GC[cur/orig]
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len) {
                        const c = if ((op & 1) == 0) v.proj(v.pts[p].x, v.pts[p].y) else v.dualProj(v.pts[p].ox, v.pts[p].oy);
                        v.push(c);
                    } else v.push(0);
                },
                0x48 => { // SCFS
                    const val = v.pop();
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len) {
                        const cp = v.proj(v.pts[p].x, v.pts[p].y);
                        v.movePoint(p, val -% cp);
                    }
                },
                0x49, 0x4A => { // MD[grid/orig]
                    const p2: u32 = @bitCast(v.pop());
                    const p1: u32 = @bitCast(v.pop());
                    if (p1 < v.pts.len and p2 < v.pts.len) {
                        const d = if ((op & 1) == 0)
                            v.proj(v.pts[p1].x -% v.pts[p2].x, v.pts[p1].y -% v.pts[p2].y)
                        else
                            v.dualProj(v.pts[p1].ox -% v.pts[p2].ox, v.pts[p1].oy -% v.pts[p2].oy);
                        v.push(d);
                    } else v.push(0);
                },
                0x4B, 0x4C => v.push(v.ppem), // MPPEM, MPS
                0x4D => v.gs.auto_flip = true,
                0x4E => v.gs.auto_flip = false,
                0x4F => _ = v.pop(), // DEBUG
                0x50 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a < b) 1 else 0);
                },
                0x51 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a <= b) 1 else 0);
                },
                0x52 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a > b) 1 else 0);
                },
                0x53 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a >= b) 1 else 0);
                },
                0x54 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a == b) 1 else 0);
                },
                0x55 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a != b) 1 else 0);
                },
                0x56 => { // ODD
                    const r = v.roundVal(v.pop());
                    v.push(if ((@divFloor(r, 64) & 1) != 0) 1 else 0);
                },
                0x57 => { // EVEN
                    const r = v.roundVal(v.pop());
                    v.push(if ((@divFloor(r, 64) & 1) == 0) 1 else 0);
                },
                0x58 => { // IF
                    const cond = v.pop();
                    if (cond == 0) pc = v.skipBranch(code, pc, true);
                },
                0x59 => {}, // EIF
                0x5A => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a != 0 and b != 0) 1 else 0);
                },
                0x5B => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(if (a != 0 or b != 0) 1 else 0);
                },
                0x5C => v.push(if (v.pop() == 0) 1 else 0),
                0x5D => v.gs.delta_base = v.pop(),
                0x5E => v.gs.delta_shift = @intCast(std.math.clamp(v.pop(), 0, 6)),
                0x60 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(a +% b);
                },
                0x61 => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(a -% b);
                },
                0x62 => { // DIV (F26.6)
                    const b = v.pop();
                    const a = v.pop();
                    if (b == 0) {
                        v.push(0);
                    } else {
                        const res = @divTrunc(@as(i64, a) * 64, @as(i64, b));
                        v.push(@intCast(std.math.clamp(res, std.math.minInt(i32), std.math.maxInt(i32))));
                    }
                },
                0x63 => { // MUL (F26.6)
                    const b = v.pop();
                    const a = v.pop();
                    const prod: i64 = @as(i64, a) * @as(i64, b);
                    const res = @divTrunc(prod + (if (prod >= 0) @as(i64, 32) else @as(i64, -32)), 64);
                    v.push(@intCast(std.math.clamp(res, std.math.minInt(i32), std.math.maxInt(i32))));
                },
                0x64 => {
                    const a = v.pop();
                    v.push(if (a == std.math.minInt(i32)) std.math.maxInt(i32) else @intCast(@abs(a)));
                },
                0x65 => v.push(0 -% v.pop()),
                0x66 => v.push(v.pop() & ~@as(i32, 63)),
                0x67 => v.push((v.pop() +% 63) & ~@as(i32, 63)),
                0x68...0x6B => v.push(v.roundVal(v.pop())),
                0x6C...0x6F => {}, // NROUND (no-op)
                0x70 => { // WCVTF (FUnits -> F26.6; con ppem==units, * 64)
                    const val = v.pop();
                    const idx: u32 = @bitCast(v.pop());
                    if (idx < v.cvt.len) v.cvt[idx] = val *% 64;
                },
                0x71...0x75 => { // DELTAP1..3, DELTAC1..3
                    const n = v.pop();
                    var k: i32 = 0;
                    while (k < n and !v.err) : (k += 1) {
                        _ = v.pop();
                        _ = v.pop();
                    }
                },
                0x76, 0x77 => _ = v.pop(), // SROUND, S45ROUND
                0x78 => { // JROT
                    const cond = v.pop();
                    const off = v.pop();
                    if (cond != 0) {
                        const np: i64 = @as(i64, @intCast(op_pc)) + off;
                        if (np < 0 or np > @as(i64, @intCast(code.len))) {
                            v.err = true;
                            return;
                        }
                        pc = @intCast(np);
                    }
                },
                0x79 => { // JROF
                    const cond = v.pop();
                    const off = v.pop();
                    if (cond == 0) {
                        const np: i64 = @as(i64, @intCast(op_pc)) + off;
                        if (np < 0 or np > @as(i64, @intCast(code.len))) {
                            v.err = true;
                            return;
                        }
                        pc = @intCast(np);
                    }
                },
                0x7A => v.gs.round = .off,
                0x7C => v.gs.round = .up_grid,
                0x7D => v.gs.round = .down_grid,
                0x7E, 0x7F => _ = v.pop(),
                0x80 => { // FLIPPT
                    const lp = @min(v.gs.loop, MAX_STACK);
                    v.gs.loop = 1;
                    for (0..lp) |_| {
                        if (v.err or !v.charge(1)) break;
                        const p: u32 = @bitCast(v.pop());
                        if (p < v.pts.len) v.pts[p].on_curve = !v.pts[p].on_curve;
                    }
                },
                0x81, 0x82 => { // FLIPRGON, FLIPRGOFF
                    const hi: u32 = @bitCast(v.pop());
                    const lo: u32 = @bitCast(v.pop());
                    const val = op == 0x81;
                    if (lo <= hi and hi < v.pts.len) {
                        if (!v.charge(@as(usize, hi - lo) + 1)) return;
                        for (lo..hi + 1) |k| v.pts[k].on_curve = val;
                    }
                },
                0x85 => _ = v.pop(), // SCANCTRL
                0x86, 0x87 => { // SDPVTL
                    const p2: u32 = @bitCast(v.pop());
                    const p1: u32 = @bitCast(v.pop());
                    v.setVecLine(p1, p2, (op & 1) != 0, false, true);
                },
                0x88 => { // GETINFO
                    const sel = v.pop();
                    var res: i32 = 0;
                    if ((sel & 1) != 0) res |= 35; // versión FreeType/Windows
                    v.push(res);
                },
                0x89 => { // IDEF
                    _ = v.pop();
                    pc = v.skipFdef(code, pc);
                },
                0x8A => { // ROLL (a b c -> b c a)
                    const c = v.pop();
                    const b = v.pop();
                    const a = v.pop();
                    v.push(b);
                    v.push(c);
                    v.push(a);
                },
                0x8B => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(@max(a, b));
                },
                0x8C => {
                    const b = v.pop();
                    const a = v.pop();
                    v.push(@min(a, b));
                },
                0x8D => _ = v.pop(), // SCANTYPE
                0x8E => { // INSTCTRL
                    _ = v.pop();
                    _ = v.pop();
                },
                0xB0...0xB7 => { // PUSHB
                    const n: usize = op - 0xB0 + 1;
                    for (0..n) |_| {
                        if (pc >= code.len) break;
                        v.push(code[pc]);
                        pc += 1;
                    }
                },
                0xB8...0xBF => { // PUSHW
                    const n: usize = op - 0xB8 + 1;
                    for (0..n) |_| {
                        if (pc + 2 > code.len) break;
                        const w: i16 = @bitCast(rd16(code, pc));
                        v.push(w);
                        pc += 2;
                    }
                },
                0xC0...0xDF => { // MDRP
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len and v.gs.rp0 < v.pts.len) {
                        const rp0 = v.gs.rp0;
                        var od = v.dualProj(v.pts[p].ox -% v.pts[rp0].ox, v.pts[p].oy -% v.pts[rp0].oy);
                        if (v.gs.single_width_cutin > 0 and @abs(@as(i64, od) - v.gs.single_width_val) < @as(u64, @intCast(v.gs.single_width_cutin))) {
                            od = if (od >= 0) v.gs.single_width_val else 0 -% v.gs.single_width_val;
                        }
                        var d = if ((op & 4) != 0) v.roundVal(od) else od;
                        if ((op & 8) != 0) {
                            if (od >= 0) {
                                if (d < v.gs.min_dist) d = v.gs.min_dist;
                            } else {
                                if (d > (0 -% v.gs.min_dist)) d = 0 -% v.gs.min_dist;
                            }
                        }
                        const cur = v.proj(v.pts[p].x -% v.pts[rp0].x, v.pts[p].y -% v.pts[rp0].y);
                        v.movePoint(p, d -% cur);
                    }
                    v.gs.rp1 = v.gs.rp0;
                    v.gs.rp2 = p;
                    if ((op & 16) != 0) v.gs.rp0 = p;
                },
                0xE0...0xFF => { // MIRP
                    const ci: u32 = @bitCast(v.pop());
                    const p: u32 = @bitCast(v.pop());
                    if (p < v.pts.len and v.gs.rp0 < v.pts.len) {
                        const rp0 = v.gs.rp0;
                        var cv = if (ci < v.cvt.len) v.cvt[ci] else 0;
                        if (v.gs.single_width_cutin > 0 and @abs(@as(i64, cv) - v.gs.single_width_val) < @as(u64, @intCast(v.gs.single_width_cutin))) {
                            cv = if (cv >= 0) v.gs.single_width_val else 0 -% v.gs.single_width_val;
                        }
                        const od = v.dualProj(v.pts[p].ox -% v.pts[rp0].ox, v.pts[p].oy -% v.pts[rp0].oy);
                        if (v.gs.auto_flip and ((od ^ cv) < 0)) cv = 0 -% cv;
                        var d = cv;
                        if ((op & 4) != 0) {
                            if (v.gs.cvt_cutin < 0 or @abs(@as(i64, cv) - od) > @as(u64, @intCast(v.gs.cvt_cutin))) d = od;
                            d = v.roundVal(d);
                        }
                        if ((op & 8) != 0) {
                            if (od >= 0) {
                                if (d < v.gs.min_dist) d = v.gs.min_dist;
                            } else {
                                if (d > (0 -% v.gs.min_dist)) d = 0 -% v.gs.min_dist;
                            }
                        }
                        const cur = v.proj(v.pts[p].x -% v.pts[rp0].x, v.pts[p].y -% v.pts[rp0].y);
                        v.movePoint(p, d -% cur);
                    }
                    v.gs.rp1 = v.gs.rp0;
                    v.gs.rp2 = p;
                    if ((op & 16) != 0) v.gs.rp0 = p;
                },
                else => {},
            }
        }
    }
};

fn rd16(b: []const u8, off: usize) u16 {
    if (off + 2 > b.len) return 0;
    return (@as(u16, b[off]) << 8) | b[off + 1];
}

test "ttvm adversarial bytecode: huge SLOOP, empty LOOPCALL, extreme coords and vectors" {
    const gpa = std.testing.allocator;
    // fpgm: FDEF 0 vacía (PUSHB[0] 0, FDEF, ENDF)
    const fpgm = [_]u8{ 0xB0, 0x00, 0x2C, 0x2D };
    var prog = try Program.init(gpa, 1000, &fpgm, &.{}, &.{}, 4, 4);
    defer prog.deinit(gpa);

    var pts = [_][2]i32{ .{ -30000, 30000 }, .{ 30000, -30000 }, .{ 0, 0 }, .{ 100, 100 } };
    var on_c = [_]bool{ true, true, true, true };
    const ends = [_]u16{3};

    // 1. LOOPCALL 32767 veces sobre FDEF 0 vacía: debe terminar acotado por MAX_STEPS sin colgarse.
    const empty_loopcall = [_]u8{ 0xB8, 0x7F, 0xFF, 0xB0, 0x00, 0x2A };
    try prog.runGlyph(gpa, &empty_loopcall, &pts, &on_c, &ends, 0, 1000, 0);

    // 2. SLOOP 32767 + SHP sin operandos en pila: debe parar en cuanto v.err = true.
    const huge_sloop = [_]u8{ 0xB8, 0x7F, 0xFF, 0x17, 0x32 };
    try prog.runGlyph(gpa, &huge_sloop, &pts, &on_c, &ends, 0, 1000, 0);

    // 3. SFVFS / SPVFS grandes + SHPIX + ISECT + IP + IUP + MDRP/MIRP con valores extremos (no panic en ReleaseSafe).
    const extremes = [_]u8{
        0xB8, 0x7F, 0xFF, 0xB8, 0x7F, 0xFF, 0x0A, // SPVFS(32767, 32767)
        0xB8, 0x7F, 0xFF, 0xB8, 0x7F, 0xFF, 0x0B, // SFVFS(32767, 32767)
        0xB0, 0x00, 0xB8, 0x7F, 0xFF, 0x38, // SHPIX(p=0, d=32767)
        0xB0, 0x02, 0xB0, 0x00, 0xB0, 0x01, 0xB0, 0x02, 0xB0, 0x03, 0x0F, // ISECT
        0xB0, 0x00, 0x11, 0xB0, 0x01, 0x12, 0xB0, 0x02, 0x39, // SRP1, SRP2, IP
        0x30, 0x31, // IUP[y], IUP[x]
        0xB8, 0x80, 0x00, 0x1A, // SMD(-32768)
        0xB0, 0x01, 0xCC, // MDRP[min_dist, round]
        0xB0, 0x01, 0xB0, 0x00, 0xEC, // MIRP[min_dist, round]
    };
    try prog.runGlyph(gpa, &extremes, &pts, &on_c, &ends, 0, 1000, 0);

    // 4. SHC con end_pts no monótonos ([3, 1]): no debe hacer panic (s0 > s1) en ReleaseSafe.
    const bad_ends = [_]u16{ 3, 1 };
    const shc_bad = [_]u8{ 0xB0, 0x01, 0x34 }; // PUSHB[0] 1, SHC[rp2]
    try prog.runGlyph(gpa, &shc_bad, &pts, &on_c, &bad_ends, 0, 1000, 0);

    // 5. Bucle infinito con SHZ + IUP + IF(0)...EIF: debe acotarse por MAX_STEPS en < 100 ms.
    const loop_jmpr = [_]u8{
        0xB0, 0x00, 0x36, // PUSHB 0, SHZ
        0x30, 0x31, // IUP[y], IUP[x]
        0xB0, 0x00, 0x58, 0x59, // PUSHB 0, IF, EIF
        0xB8, 0xFF, 0xF4, 0x1C, // PUSHW -12, JMPR (salta al inicio)
    };
    try prog.runGlyph(gpa, &loop_jmpr, &pts, &on_c, &ends, 0, 1000, 0);
}
