//! Intérprete de contenido PDF: estado gráfico, paths, recortes, color, ExtGState, formularios,
//! grupos de transparencia (con caché de texturas por escala proyectada), máscaras suaves,
//! sombreados, imágenes y texto.
const std = @import("std");
const filters = @import("../filters.zig");
const ccitt = @import("ccitt.zig");
const cstream = @import("cstream.zig");
const recs = @import("recs.zig");
const inflate = @import("../inflate.zig");
const syn = @import("../syntax.zig");
const docm = @import("../doc.zig");
const parallel = @import("../parallel.zig");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const bigpath = @import("bigpath.zig");
const nube = @import("nube.zig");
const knockout = @import("knockout.zig");
const canvas = @import("canvas.zig");
const color = @import("color.zig");
const function = @import("function.zig");
const shading = @import("shading.zig");
const image = @import("image.zig");
const text = @import("text.zig");
const predefined_cmap = @import("predefined_cmap.zig");
const pattern = @import("pattern.zig");
const recorte = @import("recorte.zig");

const Doc = docm.Doc;
const Obj = syn.Obj;
const Dict = syn.Dict;
const Stream = syn.Stream;
const Matrix = geom.Matrix;
const Rect = geom.Rect;
const IRect = geom.IRect;
const Path = geom.Path;
const Pixmap = canvas.Pixmap;
const Mask = canvas.Mask;
const Blend = canvas.Blend;
const CS = color.CS;
const Allocator = std.mem.Allocator;

/// Máscara compartida entre estados gráficos (recorte o máscara suave), con contador de uso.
pub const Clip = struct {
    mask: *Mask,
    rc: u32 = 1,
    /// Profundidad de recortes sucesivos en esta máscara (para decidir cuándo abrir Onion en lienzos 4k).
    depth: u16 = 1,
    /// Recorte candidato a composición única de bordes al salir del ámbito `q/Q` (sin conflación).
    scope_ctx: ?*Ctx = null,
    scope_dst: ?*Pixmap = null,
    scope_q: usize = 0,
    scope_active: bool = false,
};

/// Recorte no rectangular pendiente de rasterizar: se materializa solo si se pinta dentro
/// (la primera vez, solo en la caja de lo que se pinta; si después hace falta otra zona, en
/// toda su región).
pub const ClipPend = struct {
    rc: u32 = 1,
    edges: raster.Edges = .{},
    rule: raster.FillRule,
    mode: raster.CovMode,
    region: IRect,
    mask: ?*Mask = null,
    full: bool = false,
    /// Máscara completa compartida cuando un recorte exterior diferido se materializa dentro de q…Q.
    full_clip: ?*Clip = null,
    mat_count: u32 = 0,
    scope_ctx: ?*Ctx = null,
    scope_dst: ?*Pixmap = null,
    scope_q: usize = 0,
};

pub const PaintState = struct {
    cs: *const CS = &color.gray_cs,
    c: [color.MAX_COMPS]f64 = [_]f64{0} ** color.MAX_COMPS,
    pat: Obj = .null,
    /// Espacio de coordenadas en el que se fijó `pat` (ISO 32000-1 §8.7.3.1): un patrón heredado
    /// por un Form con /Matrix sigue anclado al espacio de quien lo seleccionó.
    pat_base: Matrix = .{},
};

/// Rellenos de una copia de mosaico, para repetirlos desplazados en las demás (véase
/// drawTileCopies). Solo rellenos lisos sobre `dst`; cualquier otra cosa la invalida.
pub const Recording = struct {
    dst: *const Pixmap,
    clip: ?*Clip,
    clip_box: IRect = .{},
    clip_rect: ?Rect = null,
    clip_rect_center: bool = false,
    bad: bool = false,
    /// solo se graba: los rellenos sobre `dst` no se pintan (recordAside, lienzo que se tira)
    dry: bool = false,
    /// grabación de fuera que sigue activa (los rellenos van a todas las del mismo destino)
    parent: ?*Recording = null,
    lines: std.ArrayList(raster.Line) = .empty,
    fills: std.ArrayList(RFill) = .empty,
    /// aristas ya copiadas a Renderer.dlines (desde dbase) mientras Renderer.dgen == dgen: las
    /// repeticiones aplazadas las comparten, cada una con su desplazamiento
    dbase: u32 = 0,
    dgen: u32 = std.math.maxInt(u32),
    /// semiplanos de las copias de otras grabaciones (RFill.inst)
    planes: std.ArrayList([3]f64) = .empty,
    /// tiene copias de otras grabaciones: solo vale con el lienzo virtual
    has_inst: bool = false,
    /// hojas estimadas que expande esta grabación (cota contra DAGs exponenciales)
    weight: u64 = 0,
    /// copiada a Renderer.gfills[g0..g1] mientras Renderer.ggen == ggen
    g0: u32 = 0,
    g1: u32 = 0,
    ggen: u32 = std.math.maxInt(u32),

    pub const RFill = struct {
        l0: u32,
        l1: u32,
        rule: raster.FillRule,
        rgb: [3]f32,
        alpha: f64,
        bb: [4]f32,
        subpaths: u32,
        abs_area: f64,
        pos_area: f64 = 0,
        neg_area: f64 = 0,
        perim: f64,
        /// copia de otra grabación ya compartida (Renderer.gfills[l0..l1]) desplazada (dx, dy),
        /// con los semiplanos planes[p0..p1]; la caja es la de todo su contenido
        inst: bool = false,
        dx: f32 = 0,
        dy: f32 = 0,
        p0: u32 = 0,
        p1: u32 = 0,
    };

    fn deinit(rc: *Recording, gpa: Allocator) void {
        rc.lines.deinit(gpa);
        rc.fills.deinit(gpa);
        rc.planes.deinit(gpa);
    }

    /// Caja de todo lo grabado.
    fn box(rc: *const Recording) [4]f32 {
        var b = [4]f32{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        for (rc.fills.items) |f| {
            b[0] = @min(b[0], f.bb[0]);
            b[1] = @min(b[1], f.bb[1]);
            b[2] = @max(b[2], f.bb[2]);
            b[3] = @max(b[3], f.bb[3]);
        }
        return b;
    }
};

/// Máscara suave fijada con `gs` pero aún sin dibujar.
pub const SmaskPend = struct {
    smd: Dict,
    ctm: Matrix,
    /// región máxima (recorte y destino al fijarla)
    region: IRect,
    res: Dict,
};

pub const GState = struct {
    ctm: Matrix = .{},
    clip: ?*Clip = null,
    /// recorte rectangular analítico en dispositivo (sin máscara), aplicado junto con `clip_box`
    clip_rect: ?Rect = null,
    clip_rect_center: bool = false,
    /// recorte no rectangular aún sin rasterizar (mutuamente excluyente con `clip`)
    clip_pend: ?*ClipPend = null,
    clip_box: IRect = .{},
    fill: PaintState = .{},
    stroke: PaintState = .{},
    lw: f64 = 1,
    cap: raster.Cap = .butt,
    join: raster.Join = .miter,
    miter: f64 = 10,
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
    ca: f64 = 1,
    CA: f64 = 1,
    /// /AIS: ca y la máscara suave son forma, no opacidad (solo importa en grupos de knockout)
    ais: bool = false,
    /// /TK: knockout de texto (ISO 32000-1 §9.3.8; valor inicial true)
    tk: bool = true,
    blend: Blend = .normal,
    smask: ?*Clip = null,
    /// máscara suave aún sin dibujar: se dibuja solo donde se pinta (véase Ctx.smaskFor)
    smask_pend: ?SmaskPend = null,
    /// recorte convexo pendiente (semiplanos en dispositivo), aplicado a las aristas al rellenar
    cvx: ?*const Cvx = null,
    // texto
    font: ?*text.Font = null,
    fsize: f64 = 0,
    tc: f64 = 0,
    tw: f64 = 0,
    th: f64 = 1,
    tl: f64 = 0,
    rise: f64 = 0,
    tr: u8 = 0,
};

/// Intersección de semiplanos a·x + b·y + c ≥ 0 en dispositivo.
pub const Cvx = struct {
    n: usize = 0,
    p: [32][3]f64 = undefined,
};

/// Semiplanos de un rectángulo de usuario `ur` visto con la matriz `m` (calculados con la
/// inversa: precisos aunque la escala sea enorme).
fn rectPlanes(ur: Rect, m: Matrix) ?[4][3]f64 {
    const inv = m.invert() orelse return null;
    var out = [4][3]f64{
        .{ inv.a, inv.c, inv.e - ur.x0 },
        .{ -inv.a, -inv.c, ur.x1 - inv.e },
        .{ inv.b, inv.d, inv.f - ur.y0 },
        .{ -inv.b, -inv.d, ur.y1 - inv.f },
    };
    for (&out) |*pl| {
        const n = @sqrt(pl[0] * pl[0] + pl[1] * pl[1]);
        if (!(n > 0) or !std.math.isFinite(n) or !std.math.isFinite(pl[2])) return null;
        pl.* = .{ pl[0] / n, pl[1] / n, pl[2] / n };
    }
    return out;
}

/// Token de contenido ya leído (por otro hilo): número en `val` (bits de f64) o posición en la
/// ventana (`val`) y longitud.
pub const Tok = extern struct {
    kind: Kind,
    len: u32,
    val: u64,
    /// `path`: una racha de operadores de trazado ya construida (`val`: su *PathRun)
    pub const Kind = enum(u8) { num, name, lit, hex, true_, false_, null_, complex, op, path };
};

/// Racha larga de operadores de trazado (m l c v y h re, cada uno con sus operandos numéricos
/// justos) que empieza en un m o un re: el lector deja construido su path, que no depende de lo
/// anterior (un m o un re fijan el punto actual y el inicio del subtrayecto), y el intérprete
/// lo añade al suyo de una vez (Ctx.appendRun) en lugar de ejecutar operador a operador.
pub const PathRun = struct {
    path: Path = .{},
    /// primer verbo de cada rectángulo: sus cinco verbos son de un solo operador
    rects: std.ArrayList(u32) = .empty,
    /// bytes de la ventana que ocupa (del final del operador anterior al del último suyo)
    src0: usize = 0,
    src1: usize = 0,

    /// Un operador de la racha (ya comprobado: isPathOp).
    inline fn apply(run: *PathRun, gpa: Allocator, k: u32, v: *const [6]f64) !void {
        const p = &run.path;
        switch (k) {
            Ctx.K("l") => try p.lineTo(gpa, v[0], v[1]),
            Ctx.K("m") => try p.moveTo(gpa, v[0], v[1]),
            Ctx.K("h") => try p.close(gpa),
            Ctx.K("re") => {
                const nv = p.verbs.items.len;
                try run.rects.append(gpa, @intCast(if (nv > 0 and p.verbs.items[nv - 1] == .move) nv - 1 else nv));
                try p.rect(gpa, v[0], v[1], v[2], v[3]);
            },
            Ctx.K("c") => try p.cubicOrLine(gpa, v[0], v[1], v[2], v[3], v[4], v[5]),
            Ctx.K("v") => {
                const p0 = p.cur;
                try p.cubicOrLine(gpa, p0[0], p0[1], v[0], v[1], v[2], v[3]);
            },
            Ctx.K("y") => try p.cubicOrLine(gpa, v[0], v[1], v[2], v[3], v[2], v[3]),
            else => unreachable,
        }
    }
};

/// Operador de trazado con `n` operandos numéricos, los suyos justos.
pub inline fn isPathOp(k: u32, n: usize) bool {
    return switch (k) {
        Ctx.K("l"), Ctx.K("m") => n == 2,
        Ctx.K("h") => n == 0,
        Ctx.K("re"), Ctx.K("v"), Ctx.K("y") => n == 4,
        Ctx.K("c") => n == 6,
        else => false,
    };
}

/// Operador tras el que el path está vacío y no hay objeto de texto abierto.
pub inline fn cleanOp(k: u32) bool {
    return switch (k) {
        Ctx.K("f"), Ctx.K("F"), Ctx.K("f*"), Ctx.K("n"), Ctx.K("S"), Ctx.K("s"), Ctx.K("B"), Ctx.K("B*"), Ctx.K("b"), Ctx.K("b*"), Ctx.K("ET") => true,
        else => false,
    };
}

/// Operadores de trazado seguidos a partir de los que el lector construye la racha.
const RUN_MIN: u32 = 32;

/// Rachas de trazado de una lista de tokens (se reutilizan de una lista a la siguiente).
pub const PathRuns = struct {
    runs: std.ArrayList(*PathRun) = .empty,
    used: usize = 0,
    /// alguna racha guarda memoria
    has_mem: bool = false,
    /// plantillas de registros (recs.zig) para las rachas; null: sin ellas
    cache: ?*recs.Cache = null,
    /// parar tras el primer operador que deja el path vacío y fuera de un BT (LexRes.clean)
    stop_clean: bool = false,

    pub fn reset(ps: *PathRuns) void {
        ps.used = 0;
    }
    /// Suelta la memoria de las rachas (cuando la lista en curso no tiene ninguna).
    pub fn trim(ps: *PathRuns, gpa: Allocator) void {
        if (!ps.has_mem) return;
        for (ps.runs.items) |r| {
            r.path.verbs.clearAndFree(gpa);
            r.path.pts.clearAndFree(gpa);
            r.rects.clearAndFree(gpa);
        }
        ps.has_mem = false;
    }
    pub fn deinit(ps: *PathRuns, gpa: Allocator) void {
        for (ps.runs.items) |r| {
            r.path.deinit(gpa);
            r.rects.deinit(gpa);
            gpa.destroy(r);
        }
        ps.runs.deinit(gpa);
    }
    fn take(ps: *PathRuns, gpa: Allocator) !*PathRun {
        if (ps.used == ps.runs.items.len) {
            const r = try gpa.create(PathRun);
            r.* = .{};
            ps.runs.append(gpa, r) catch |e| {
                gpa.destroy(r);
                return e;
            };
        }
        const r = ps.runs.items[ps.used];
        ps.used += 1;
        ps.has_mem = true;
        r.path.reset();
        r.rects.clearRetainingCapacity();
        return r;
    }
};

/// Lee `data` y deja los tokens en `out`, hasta el último operador entero (si no es el final).
/// No toca el documento ni el estado: puede ir en otro hilo. Devuelve hasta dónde llegó y si se
/// paró en una imagen en línea (`stop`: lo que sigue lo tiene que leer el intérprete).
pub const LexOut = struct { safe: usize, stop: bool };

pub fn lexWindow(gpa: Allocator, data: []const u8, final: bool, out: *std.ArrayList(Tok), scratch: Allocator) !LexOut {
    out.clearRetainingCapacity();
    const r = try lexRange(gpa, data, 0, null, final, out, scratch, null);
    return .{ .safe = r.safe, .stop = r.stop };
}

pub const LexRes = struct {
    safe: usize, // tras el último operador (si has_op)
    safe_n: usize, // tokens en `out` hasta ahí (índice absoluto)
    has_op: bool,
    stop: bool, // imagen en línea
    first: usize, // inicio del primer token (maxInt si ninguno)
    next: ?usize, // con soft_end: inicio del primer token >= soft_end (null: llegó al final)
    clean: bool = false, // parado por PathRuns.stop_clean
};

/// Empieza una racha de trazado: los tokens desde `tok0` (operadores de trazado con sus números,
/// leídos desde `src0`) pasan a un path, que sigue leyendo directamente desde `pos`. Deja en
/// `out` un token `.path` en su lugar y devuelve hasta dónde llegó la racha.
noinline fn startPathRun(gpa: Allocator, ps: *PathRuns, data: []const u8, out: *std.ArrayList(Tok), tok0: usize, src0: usize, pos: usize, soft_end: ?usize, final: bool, lim: usize) !usize {
    const run = try ps.take(gpa);
    run.src0 = src0;
    var v: [6]f64 = undefined;
    var nv: usize = 0;
    for (out.items[tok0..]) |t| {
        if (t.kind == .num) {
            v[nv] = @bitCast(t.val);
            nv += 1;
        } else {
            try run.apply(gpa, t.len, &v);
            nv = 0;
        }
    }
    out.items.len = tok0;
    const end = try lexPathRun(gpa, data, pos, soft_end, final, lim, run, ps.cache);
    run.src1 = end;
    try addTok(out, gpa, .{ .kind = .path, .len = 0, .val = @intFromPtr(run) });
    return end;
}

/// Lee desde `begin`. Con `soft_end`, se para ante el primer token que empiece en soft_end o
/// después (sin recortar los operandos pendientes); si no, como lexWindow. Añade a `out`.
/// Con `paths`, las rachas largas de operadores de trazado salen como un solo token (PathRun).
fn lexRange(gpa: Allocator, data: []const u8, begin: usize, soft_end: ?usize, final: bool, out: *std.ArrayList(Tok), scratch: Allocator, paths: ?*PathRuns) !LexRes {
    var lex = syn.Lexer.init(data);
    lex.pos = begin;
    var safe: usize = begin;
    var safe_n: usize = out.items.len;
    var has_op = false;
    var first: usize = std.math.maxInt(usize);
    const lim = if (data.len > 0) data.len - 1 else 0;
    // rachas de trazado: operadores de trazado seguidos desde un m o un re (`streak`) y dónde
    // empieza la racha (token y byte). Con `dirty`, desde el último operador hay algo más que
    // números (o no se sabe qué quedó pendiente antes de esta lectura); sin él, los tokens
    // posteriores a `safe_n` son los números del operador en curso
    var dirty = true;
    var streak: u32 = 0;
    var streak_tok: usize = 0;
    var streak_src: usize = 0;
    while (true) {
        lex.skipWs();
        const start = lex.pos;
        if (soft_end) |se| {
            if (start >= se) return .{ .safe = safe, .safe_n = safe_n, .has_op = has_op, .stop = false, .first = first, .next = start };
        }
        if (first == std.math.maxInt(usize)) first = start;
        // caminos rápidos (el mismo resultado que lex.next): números cortos y operadores
        if (start < data.len) {
            const ch = data[start];
            if ((ch >= '0' and ch <= '9') or ch == '-' or ch == '.' or ch == '+') {
                if (fastNum(data, start)) |fnum| {
                    lex.pos = fnum.end;
                    if (!final and lex.pos >= lim) break;
                    try addTok(out, gpa, .{ .kind = .num, .len = 0, .val = @bitCast(fnum.v) });
                    continue;
                }
            } else if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '\'' or ch == '"') {
                var p = start + 1;
                while (p < data.len and syn.isRegular(data[p])) p += 1;
                lex.pos = p;
                if (!final and lex.pos >= lim) break;
                const kw = data[start..p];
                if (kw.len > 3) {
                    if (std.mem.eql(u8, kw, "true")) {
                        try addTok(out, gpa, .{ .kind = .true_, .len = 0, .val = 0 });
                        dirty = true;
                        continue;
                    }
                    if (std.mem.eql(u8, kw, "false")) {
                        try addTok(out, gpa, .{ .kind = .false_, .len = 0, .val = 0 });
                        dirty = true;
                        continue;
                    }
                    if (std.mem.eql(u8, kw, "null")) {
                        try addTok(out, gpa, .{ .kind = .null_, .len = 0, .val = 0 });
                        dirty = true;
                        continue;
                    }
                } else if (kw.len == 2 and kw[0] == 'B' and kw[1] == 'I') {
                    out.items.len = safe_n;
                    return .{ .safe = safe, .safe_n = safe_n, .has_op = has_op, .stop = true, .first = first, .next = null };
                }
                const key = opKey(kw);
                const prev_safe = safe;
                const prev_n = safe_n;
                try addTok(out, gpa, .{ .kind = .op, .len = key, .val = start });
                safe = lex.pos;
                safe_n = out.items.len;
                has_op = true;
                if (paths) |ps| {
                    if (isPathOp(key, safe_n - 1 - prev_n) and !dirty and (streak > 0 or key == Ctx.K("m") or key == Ctx.K("re"))) {
                        if (streak == 0) {
                            streak_tok = prev_n;
                            streak_src = prev_safe;
                        }
                        streak += 1;
                        if (streak == RUN_MIN) {
                            @branchHint(.unlikely);
                            // racha larga: sus tokens pasan a un path y el resto se lee directo
                            lex.pos = try startPathRun(gpa, ps, data, out, streak_tok, streak_src, lex.pos, soft_end, final, lim);
                            safe = lex.pos;
                            safe_n = out.items.len;
                            streak = 0;
                        }
                    } else streak = 0;
                    dirty = false;
                    if (ps.stop_clean and cleanOp(key)) return .{ .safe = safe, .safe_n = safe_n, .has_op = true, .stop = false, .first = first, .next = null, .clean = true };
                }
                continue;
            }
        }
        // (por el camino general: sin rachas hasta el próximo operador)
        dirty = true;
        streak = 0;
        const t = lex.next();
        if (!final and (t == .eof or lex.pos >= lim)) break;
        switch (t) {
            .eof => {
                safe = data.len;
                safe_n = out.items.len;
                break;
            },
            .int => |i| try addTok(out, gpa, .{ .kind = .num, .len = 0, .val = @bitCast(@as(f64, @floatFromInt(i))) }),
            .real => |v| try addTok(out, gpa, .{ .kind = .num, .len = 0, .val = @bitCast(v) }),
            .name => |n| try addTok(out, gpa, .{ .kind = .name, .len = @intCast(n.len), .val = @intFromPtr(n.ptr) - @intFromPtr(data.ptr) }),
            .lit_string => |n| try addTok(out, gpa, .{ .kind = .lit, .len = @intCast(n.len), .val = @intFromPtr(n.ptr) - @intFromPtr(data.ptr) }),
            .hex_string => |n| try addTok(out, gpa, .{ .kind = .hex, .len = @intCast(n.len), .val = @intFromPtr(n.ptr) - @intFromPtr(data.ptr) }),
            .array_open, .dict_open => {
                var p = syn.Parser.init(data, scratch);
                p.lex.pos = lex.pos;
                _ = p.parseFrom(t) catch {
                    if (!final and p.lex.pos >= lim) break;
                    // como el intérprete: se descartan los operandos
                    lex.pos = @max(p.lex.pos, lex.pos + 1);
                    try addTok(out, gpa, .{ .kind = .op, .len = 0, .val = 0 });
                    continue;
                };
                if (!final and p.lex.pos >= lim) break;
                lex.pos = p.lex.pos;
                try addTok(out, gpa, .{ .kind = .complex, .len = 0, .val = start });
            },
            .array_close, .dict_close, .brace_open, .brace_close => {},
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "true")) {
                    try addTok(out, gpa, .{ .kind = .true_, .len = 0, .val = 0 });
                    continue;
                }
                if (std.mem.eql(u8, kw, "false")) {
                    try addTok(out, gpa, .{ .kind = .false_, .len = 0, .val = 0 });
                    continue;
                }
                if (std.mem.eql(u8, kw, "null")) {
                    try addTok(out, gpa, .{ .kind = .null_, .len = 0, .val = 0 });
                    continue;
                }
                if (std.mem.eql(u8, kw, "BI")) {
                    out.items.len = safe_n;
                    return .{ .safe = safe, .safe_n = safe_n, .has_op = has_op, .stop = true, .first = first, .next = null };
                }
                // el operador va ya en clave (Ctx.K): el intérprete no vuelve a leer sus bytes
                try addTok(out, gpa, .{ .kind = .op, .len = opKey(kw), .val = @intFromPtr(kw.ptr) - @intFromPtr(data.ptr) });
                safe = lex.pos;
                safe_n = out.items.len;
                has_op = true;
                dirty = false;
            },
        }
    }
    out.items.len = safe_n;
    return .{ .safe = safe, .safe_n = safe_n, .has_op = has_op, .stop = false, .first = first, .next = null };
}

/// Sigue una racha de trazado desde `pos` (justo tras un operador suyo): lee operadores de
/// trazado con sus operandos justos mientras los haya, los mismos tokens que leería lexRange
/// (números cortos y operadores, separados por blancos), y los aplica a `run`. Devuelve la
/// posición tras el último operador aplicado: lo que sigue (otra cosa, un token que puede estar
/// cortado o que empieza en `soft_end` o después) lo lee lexRange desde ahí.
fn lexPathRun(gpa: Allocator, data: []const u8, pos: usize, soft_end: ?usize, final: bool, lim: usize, run: *PathRun, cache: ?*recs.Cache) !usize {
    const stop = if (soft_end) |se| @min(se, data.len) else data.len;
    const path = &run.path;
    var good = pos;
    var v: [6]f64 = undefined;
    while (true) {
        // sitio para lo que añade un operador (cinco verbos y cuatro puntos como mucho)
        if (path.verbs.capacity - path.verbs.items.len < 8) try path.verbs.ensureUnusedCapacity(gpa, 4096);
        if (path.pts.capacity - path.pts.items.len < 8) try path.pts.ensureUnusedCapacity(gpa, 4096);
        // al acabar un subtrayecto: los siguientes, por plantillas
        if (cache != null and path.verbs.items[path.verbs.items.len - 1] == .close) {
            const g = try runRecords(gpa, data, good, stop, final, lim, run, cache.?);
            if (g != good) {
                good = g;
                continue;
            }
        }
        var p = good;
        var n: usize = 0;
        const key: u32 = while (true) {
            while (p < stop and syn.isWs(data[p])) p += 1;
            if (p >= stop) return good;
            const ch = data[p];
            if ((ch >= '0' and ch <= '9') or ch == '-' or ch == '.' or ch == '+') {
                if (n == 6) return good;
                const fnum = fastNum(data, p) orelse return good;
                if (!final and fnum.end >= lim) return good;
                v[n] = fnum.v;
                n += 1;
                p = fnum.end;
            } else if (ch >= 'a' and ch <= 'z') {
                var q = p + 1;
                while (q < data.len and syn.isRegular(data[q])) q += 1;
                if (!final and q >= lim) return good;
                if (q - p > 2) return good;
                const k = opKey(data[p..q]);
                p = q;
                break k;
            } else return good;
        };
        // (la racha ya tiene punto actual: empezó con un m o un re)
        const nv = path.verbs.items.len;
        if (key == Ctx.K("l") and n == 2) {
            // como Path.lineTo
            path.verbs.appendAssumeCapacity(.line);
            path.pts.appendAssumeCapacity(.{ v[0], v[1] });
            path.cur = .{ v[0], v[1] };
        } else if (key == Ctx.K("m") and n == 2) {
            // como Path.moveTo
            if (path.verbs.items[nv - 1] == .move) {
                path.pts.items[path.pts.items.len - 1] = .{ v[0], v[1] };
            } else {
                path.verbs.appendAssumeCapacity(.move);
                path.pts.appendAssumeCapacity(.{ v[0], v[1] });
            }
            path.cur = .{ v[0], v[1] };
            path.start = path.cur;
        } else if (key == Ctx.K("h") and n == 0) {
            // como Path.close
            if (path.verbs.items[nv - 1] != .close) {
                path.verbs.appendAssumeCapacity(.close);
                path.cur = path.start;
            }
        } else if (isPathOp(key, n)) {
            try run.apply(gpa, key, &v);
        } else return good;
        good = p;
    }
}

/// Subtrayectos seguidos que repiten la forma de uno ya visto (recs.zig), desde `pos` (tras un h
/// o un re). Devuelve dónde acaba el último añadido a `run`.
noinline fn runRecords(gpa: Allocator, data: []const u8, pos: usize, stop: usize, final: bool, lim: usize, run: *PathRun, cache: *recs.Cache) !usize {
    const path = &run.path;
    var good = pos;
    var v: [recs.MAXN + 8]f64 = undefined;
    while (true) {
        const t = cache.get(data, good, true) orelse return good;
        const e = good + t.len;
        if (e > stop or (!final and e >= lim)) return good;
        t.numbers(data, good, v[0..recs.MAXN]);
        if (t.shape == .lines and path.verbs.items[path.verbs.items.len - 1] != .move) {
            const nv = t.nops;
            const np = t.nn / 2;
            try path.verbs.ensureUnusedCapacity(gpa, nv + 8);
            try path.pts.ensureUnusedCapacity(gpa, np + 8);
            path.verbs.appendSliceAssumeCapacity(t.verbs[0..nv]);
            const P: *const [recs.MAXN / 2][2]f64 = @ptrCast(&v);
            path.pts.appendSliceAssumeCapacity(P[0..np]);
            path.start = P[0];
            path.cur = if (t.verbs[nv - 1] == .close) P[0] else P[np - 1];
        } else {
            var i: usize = 0;
            for (t.ops[0..t.nops]) |o| {
                const n = o.b - o.a;
                try run.apply(gpa, o.k, v[i..][0..6]);
                i += n;
            }
        }
        good = e;
    }
}

/// lexRange para otros módulos (cstream): lee desde `begin` y, con `soft_end`, se para ante el
/// primer token que empiece ahí o después (sin recortar los operandos pendientes).
pub fn lexFrom(gpa: Allocator, data: []const u8, begin: usize, soft_end: ?usize, final: bool, out: *std.ArrayList(Tok), scratch: Allocator, paths: ?*PathRuns) !LexRes {
    return lexRange(gpa, data, begin, soft_end, final, out, scratch, paths);
}

/// Añade un token: el caso con sitio, en línea (ArrayList.append no se expande y es una
/// llamada por token).
inline fn addTok(out: *std.ArrayList(Tok), gpa: Allocator, t: Tok) !void {
    if (out.items.len < out.capacity) {
        out.appendAssumeCapacity(t);
    } else try out.append(gpa, t);
}

const pow10_tab = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16 };
pub const FastNum = struct { v: f64, end: usize };

/// Número corto ([signo] dígitos [. dígitos], hasta 15 dígitos) que acaba el token: el mismo
/// valor que syn.parseNumber. null: otra cosa (que lo lea el camino general).
pub inline fn fastNum(data: []const u8, s: usize) ?FastNum {
    var p = s;
    var neg = false;
    if (data[p] == '-' or data[p] == '+') {
        neg = data[p] == '-';
        p += 1;
    }
    if (p + 16 <= data.len) {
        const w1 = std.mem.readInt(u64, data[p..][0..8], .little);
        const n1 = digitRun(w1);
        if (n1 < 8) {
            var q = p + n1;
            var mant: u64 = if (n1 > 0) digits8(w1, n1) else 0;
            var nd: usize = n1;
            var frac: usize = 0;
            var dot = false;
            if (data[q] == '.') {
                dot = true;
                q += 1;
                const w2 = std.mem.readInt(u64, data[q..][0..8], .little);
                const n2 = digitRun(w2);
                if (n2 == 8) return fastNumSlow(data, s);
                if (n2 > 0) mant = mant * pow10_u64[n2] + digits8(w2, n2);
                nd += n2;
                frac = n2;
                q += n2;
            }
            if (nd == 0 or nd > 15) return null;
            if (q < data.len and syn.isRegular(data[q])) return null;
            if (!dot) {
                const v: i64 = @intCast(mant);
                return .{ .v = @floatFromInt(if (neg) -v else v), .end = q };
            }
            const r = @as(f64, @floatFromInt(mant)) / pow10_tab[frac];
            return .{ .v = if (neg) -r else r, .end = q };
        }
    }
    return fastNumSlow(data, s);
}

const pow10_u64 = [_]u64{ 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000 };

inline fn digitRun(w: u64) usize {
    const hi = (w & 0xF0F0F0F0F0F0F0F0) ^ 0x3030303030303030;
    const lo = ((w & 0x0F0F0F0F0F0F0F0F) +% 0x0606060606060606) & 0xF0F0F0F0F0F0F0F0;
    const bad = hi | lo;
    const nz = (((bad & 0x7F7F7F7F7F7F7F7F) +% 0x7F7F7F7F7F7F7F7F) | bad) & 0x8080808080808080;
    return if (nz == 0) 8 else @ctz(nz) / 8;
}

inline fn digits8(w: u64, n: usize) u64 {
    var v = (w -% 0x3030303030303030) << @intCast(8 * (8 - n));
    v = (v *% 10 +% (v >> 8)) & 0x00FF00FF00FF00FF;
    v = (v *% 100 +% (v >> 16)) & 0x0000FFFF0000FFFF;
    v = (v *% 10000 +% (v >> 32)) & 0xFFFFFFFF;
    return v;
}

inline fn fastNumSlow(data: []const u8, s: usize) ?FastNum {
    var p = s;
    var neg = false;
    if (data[p] == '-' or data[p] == '+') {
        neg = data[p] == '-';
        p += 1;
    }
    var mant: u64 = 0;
    var nd: u32 = 0;
    var frac: u32 = 0;
    var dot = false;
    while (p < data.len) : (p += 1) {
        const ch = data[p];
        if (ch >= '0' and ch <= '9') {
            mant = mant * 10 + (ch - '0');
            nd += 1;
            if (dot) frac += 1;
        } else if (ch == '.' and !dot) {
            dot = true;
        } else break;
    }
    if (nd == 0 or nd > 15) return null;
    if (p < data.len and syn.isRegular(data[p])) return null;
    if (!dot) {
        const v: i64 = @intCast(mant);
        return .{ .v = @floatFromInt(if (neg) -v else v), .end = p };
    }
    const r = @as(f64, @floatFromInt(mant)) / pow10_tab[frac];
    return .{ .v = if (neg) -r else r, .end = p };
}

/// Clave de un operador (como Ctx.K); los de más de 3 letras no existen: 0xFF.
pub inline fn opKey(kw: []const u8) u32 {
    if (kw.len > 3) return 0xFF;
    var k: u32 = @intCast(kw.len);
    for (kw, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
    return k;
}

/// `st`: huella de lo que el grupo hereda de quien lo llama (0: no depende de nada).
const GroupKey = struct { num: u32, q: i32, st: u64 = 0, pb: bool = false };
/// Partes del estado gráfico que un formulario puede usar sin haberlas fijado él.
const Inh = struct {
    const fill: u16 = 1;
    const stroke: u16 = 2;
    const lw: u16 = 4;
    const cap: u16 = 8;
    const join: u16 = 16;
    const miter: u16 = 32;
    const dash: u16 = 64;
    const font: u16 = 128;
    const text: u16 = 256;
    const pen: u16 = stroke | lw | cap | join | miter | dash;
    const all: u16 = 511;
};
/// Formulario y recursos con los que se ejecuta (sin los suyos usa los de quien lo llama).
const BackdropKey = struct { num: u32, res: usize };
/// Clave de caché de una máscara suave (/SMask) reutilizada dentro de la misma página.
const SMaskKey = struct {
    g_num: u32,
    lum: bool,
    bc_hash: u64,
    res_ptr: usize,
    ctm: [6]u64,
};
const SMaskEntry = struct { key: SMaskKey, clip: *Clip };

fn smaskCacheKey(doc: *Doc, smd: Dict, ctm: Matrix, cres: Dict, ss: f64, avg_all: bool, alpha_only: bool, shape_only: bool) ?SMaskKey {
    if (ss != 1 or avg_all or alpha_only or shape_only) return null;
    const go = smd.get("G") orelse return null;
    if (go != .ref or go.ref.num == 0) return null;
    if (smd.get("TR")) |tr_o| {
        if (!doc.resolve(tr_o).isName("Identity")) return null;
    }
    const gs_obj = doc.resolve(go);
    const gs_ = switch (gs_obj) {
        .stream => |s| s,
        else => return null,
    };
    const lum = !doc.getDictKey(smd, "S").isName("Alpha");
    var bc_hash: u64 = 0;
    if (lum) {
        if (doc.getDictKey(smd, "BC").getArray()) |a| {
            var h: u64 = 0xcbf29ce484222325;
            const nn = @min(a.len, color.MAX_COMPS);
            for (0..nn) |i| {
                const fv = doc.resolve(a[i]).asNum() orelse 0;
                const bits: u64 = if (fv == 0) 0 else @bitCast(fv);
                h = (h ^ bits) *% 0x100000001b3;
            }
            bc_hash = h ^ @as(u64, nn);
        }
    }
    const res_ptr: usize = if (doc.getDictKey(gs_.dict, "Resources").getDict() != null) 0 else @intFromPtr(cres.entries.ptr);
    const vals = [6]f64{ ctm.a, ctm.b, ctm.c, ctm.d, ctm.e, ctm.f };
    var cb: [6]u64 = undefined;
    for (vals, 0..) |v, i| cb[i] = if (v == 0) 0 else @bitCast(v);
    return .{
        .g_num = go.ref.num,
        .lum = lum,
        .bc_hash = bc_hash,
        .res_ptr = res_ptr,
        .ctm = cb,
    };
}
/// Textura de un grupo con su pirámide de reducciones 2x2 (la media se conserva).
const Texture = struct {
    pix: Pixmap,
    to_tex: Matrix,
    /// Caja apretada en espacio de usuario de los texeles con alfa > 0 (para no componer zonas vacías).
    ink_user: ?Rect = null,
    ink_empty: bool = false,
    mips: [MAX_MIPS]?Pixmap = [_]?Pixmap{null} ** MAX_MIPS,
    nmips: usize = 0,
    /// Cada nivel filtrado con una caja de 2x2 texeles sin diezmar (un texel más por lado, medio
    /// texel desplazado): una muestra bilineal suya es la media de cuatro de su nivel.
    pre: [MAX_MIPS + 1]?Pixmap = [_]?Pixmap{null} ** (MAX_MIPS + 1),

    const MAX_MIPS = 14;

    fn deinit(t: *Texture, gpa: Allocator) void {
        t.pix.deinit(gpa);
        for (t.mips[0..t.nmips]) |*m| if (m.*) |*mm| mm.deinit(gpa);
        for (&t.pre) |*m| if (m.*) |*mm| mm.deinit(gpa);
    }

    /// Nivel `l` filtrado con la caja de 2x2 (ver `pre`); null si no hay memoria.
    fn prefiltered(t: *Texture, gpa: Allocator, l: usize) ?*const Pixmap {
        const src = t.level(gpa, l);
        const k = @min(l, t.nmips);
        if (t.pre[k]) |*p| return p;
        const sw = src.r.w();
        const sh = src.r.h();
        // (se escriben todos los texeles: sin borrar antes)
        var d = Pixmap.initUndef(gpa, .{ .x1 = @intCast(sw + 1), .y1 = @intCast(sh + 1) }) catch return null;
        if (src.fdata) |sfd| if (!src.fbad) {
            d.attachFloatUndef(gpa);
            if (d.fdata) |dfd| {
                const fzero = gpa.alloc(f32, sw * 4) catch {
                    d.deinit(gpa);
                    return null;
                };
                defer gpa.free(fzero);
                @memset(fzero, 0);
                const n = sw * 4;
                for (0..sh + 1) |y| {
                    const a = if (y == 0) fzero else sfd[(y - 1) * n ..][0..n];
                    const b = if (y == sh) fzero else sfd[y * n ..][0..n];
                    const of = dfd[y * (n + 4) ..][0 .. n + 4];
                    const o8 = d.data[y * (n + 4) ..][0 .. n + 4];
                    for (0..4) |c| {
                        const v0 = (a[c] + b[c]) * 0.25;
                        const v1 = (a[n - 4 + c] + b[n - 4 + c]) * 0.25;
                        of[c] = v0;
                        of[n + c] = v1;
                        o8[c] = @intFromFloat(std.math.clamp(v0 + 0.5, 0, 255));
                        o8[n + c] = @intFromFloat(std.math.clamp(v1 + 0.5, 0, 255));
                    }
                    for (4..n) |i| {
                        const v = (a[i - 4] + a[i] + b[i - 4] + b[i]) * 0.25;
                        of[i] = v;
                        o8[i] = @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
                    }
                }
                t.pre[k] = d;
                return &t.pre[k].?;
            }
        };
        const zero = gpa.alloc(u8, sw * 4) catch {
            d.deinit(gpa);
            return null;
        };
        defer gpa.free(zero);
        @memset(zero, 0);
        const n = sw * 4;
        for (0..sh + 1) |y| {
            const a = if (y == 0) zero else src.data[(y - 1) * n ..][0..n];
            const b = if (y == sh) zero else src.data[y * n ..][0..n];
            const o = d.data[y * (n + 4) ..][0 .. n + 4];
            // bordes: la mitad de la caja cae fuera (transparente)
            for (0..4) |c| {
                o[c] = @intCast((@as(u16, a[c]) + b[c] + 2) >> 2);
                o[n + c] = @intCast((@as(u16, a[n - 4 + c]) + b[n - 4 + c] + 2) >> 2);
            }
            for (4..n) |i| o[i] = @intCast((@as(u16, a[i - 4]) + a[i] + b[i - 4] + b[i] + 2) >> 2);
        }
        t.pre[k] = d;
        return &t.pre[k].?;
    }

    /// Nivel `l` de la pirámide (0 = la textura); lo construye si hace falta.
    fn level(t: *Texture, gpa: Allocator, l: usize) *const Pixmap {
        if (l == 0) return &t.pix;
        while (t.nmips < l and t.nmips < MAX_MIPS) {
            const src: *const Pixmap = if (t.nmips == 0) &t.pix else &t.mips[t.nmips - 1].?;
            const sw = src.r.w();
            const sh = src.r.h();
            if (sw <= 1 and sh <= 1) break;
            const dw = (sw + 1) / 2;
            const dh = (sh + 1) / 2;
            var d = Pixmap.initUndef(gpa, .{ .x1 = @intCast(dw), .y1 = @intCast(dh) }) catch break;
            if (src.fdata) |sfd| if (!src.fbad) {
                d.attachFloatUndef(gpa);
                if (d.fdata) |dfd| {
                    for (0..dh) |y| {
                        for (0..dw) |x| {
                            var acc = [4]f32{ 0, 0, 0, 0 };
                            for (0..2) |j| {
                                const yy = 2 * y + j;
                                if (yy >= sh) continue;
                                for (0..2) |i| {
                                    const xx = 2 * x + i;
                                    if (xx >= sw) continue;
                                    const q = sfd[(yy * sw + xx) * 4 ..][0..4];
                                    inline for (0..4) |k| acc[k] += q[k];
                                }
                            }
                            const of = dfd[(y * dw + x) * 4 ..][0..4];
                            const o8 = d.data[(y * dw + x) * 4 ..][0..4];
                            inline for (0..4) |k| {
                                const v = acc[k] * 0.25;
                                of[k] = v;
                                o8[k] = @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
                            }
                        }
                    }
                    t.mips[t.nmips] = d;
                    t.nmips += 1;
                    continue;
                }
            };
            for (0..dh) |y| {
                for (0..dw) |x| {
                    var acc = [4]u32{ 0, 0, 0, 0 };
                    for (0..2) |j| {
                        const yy = 2 * y + j;
                        if (yy >= sh) continue;
                        for (0..2) |i| {
                            const xx = 2 * x + i;
                            if (xx >= sw) continue;
                            const q = src.data[(yy * sw + xx) * 4 ..][0..4];
                            inline for (0..4) |k| acc[k] += q[k];
                        }
                    }
                    const o = d.data[(y * dw + x) * 4 ..][0..4];
                    inline for (0..4) |k| o[k] = @intCast((acc[k] + 2) / 4);
                }
            }
            t.mips[t.nmips] = d;
            t.nmips += 1;
        }
        const k = @min(l, t.nmips);
        return if (k == 0) &t.pix else &t.mips[k - 1].?;
    }
};
const GroupEntry = struct { count: u32 = 0, tex: ?*Texture = null, failed: bool = false };

/// Variables de entorno, leídas una vez (varios documentos pueden abrirse a la vez en hilos
/// distintos): Renderer.init y dbg esperan a que lo estén.
var env_once = std.once(readEnv);
var dbg_on: bool = false;
/// ZPDF_NOPPAR: sin repartir contenidos entre hilos
pub var env_noppar: bool = false;
pub fn readEnvOnce() void {
    env_once.call();
}
fn readEnv() void {
    prof_on = std.process.hasEnvVarConstant("ZPDF_PROF");
    raster.stat_on = prof_on;
    dbg_on = std.process.hasEnvVarConstant("ZPDF_DEBUG");
    env_noppar = std.process.hasEnvVarConstant("ZPDF_NOPPAR");
}
pub var copies_drawn = std.atomic.Value(usize).init(0);
pub var prof_ns = [_]std.atomic.Value(i64){.init(0)} ** 16;
pub inline fn profAdd(i: usize, ns: i128) void {
    // (sin perfiles, tnow da siempre 0)
    if (ns != 0) _ = prof_ns[i].fetchAdd(@intCast(ns), .monotonic);
}
/// ZPDF_PROF: medir tiempos también en los caminos muy frecuentes (Renderer.init lo fija)
pub var prof_on: bool = false;
/// Reloj para los perfiles: solo se lee con ZPDF_PROF o ZPDF_DEBUG (en los caminos de cada
/// relleno no es gratis).
pub inline fn tnow() i128 {
    return if (prof_on or dbg_on) std.time.nanoTimestamp() else 0;
}
/// Forms dibujados como mucho por página. Con cada uno llamando dos veces al siguiente, unos pocos
/// objetos piden 2^48 dibujos; los grupos repetidos se dibujan una vez y no gastan.
pub const MAX_FORMS: usize = 1 << 20;
/// Forms anidados profundamente (`depth >= 3`) como mucho por página: frena DAGs exponenciales sin afectar Forms planos ni versiones envueltas.
pub const MAX_NESTED_FORMS: usize = 262_144;
pub const MAX_PATTERNS: usize = 4096;
pub const MAX_TILE_EVALS: usize = 65_536;
/// Evaluaciones directas de mosaicos planos (nivel raíz) por página: cubre decenas de miles de
/// rellenos sueltos con patrón simple sin levantar el tope `MAX_TILE_EVALS` de mosaicos anidados.
pub const MAX_FLAT_TILE_EVALS: usize = 1 << 20;
pub const MAX_T3_GLYPHS: usize = 250_000;
pub const MAX_Q_DEPTH: usize = 4096;
pub const MAX_SMASKS: usize = 131_072;
pub const MAX_GROUP_PIX: usize = 262_144;
const CONTENT_MEM_CAP: usize = 256 << 20;

pub const PROF_NAMES = [_][]const u8{ "media", "ss", "estampar", "texto", "relleno", "mascara", "trazo", "decodificar", "cvx/grupo-init", "aplazar/componer", "textura-grupo", "patron", "imagen", "prefetch", "sombreado", "lex/exec" };
pub fn dbg(comptime fmt: []const u8, args: anytype) void {
    env_once.call();
    if (dbg_on) std.debug.print("zpdf: " ++ fmt ++ "\n", args);
}

/// @memset en paralelo, por trozos de 256 KB.
fn parallelSet(data: []u8, v: u8) void {
    const CH = 1 << 18;
    const Z = struct {
        d: []u8,
        v: u8,
        fn run(z: *const @This(), i: usize) void {
            const a = i * CH;
            @memset(z.d[a..@min(z.d.len, a + CH)], z.v);
        }
    };
    const z = Z{ .d = data, .v = v };
    parallel.forEach((data.len + CH - 1) / CH, &z, Z.run);
}

/// El blanco inicial de la página, en tareas sueltas del pool mientras el hilo de la página
/// sigue (descomprimir e interpretar el contenido, preparar mosaicos): en páginas de pocos ms
/// las faltas de página de los 4 MB se notan. Quien vaya a tocar el lienzo espera antes
/// (Renderer.canvasReady).
const WhiteJob = struct {
    const CH = 1 << 19;
    const N = 8;
    const Part = struct {
        a: parallel.Async = .{ .func = run },
        d: []u8 = &.{},
        fn run(a: *parallel.Async) void {
            const pt: *Part = @alignCast(@fieldParentPtr("a", a));
            @memset(pt.d, 255);
        }
    };
    parts: [N]Part = .{Part{}} ** N,
    data: []u8,

    fn start(w: *WhiteJob) void {
        const n: usize = @min(N, (w.data.len + CH - 1) / CH);
        if (n == 0) return;
        const per = (w.data.len + n - 1) / n;
        for (w.parts[0..n], 0..) |*pt, i| {
            pt.d = w.data[@min(w.data.len, i * per)..@min(w.data.len, (i + 1) * per)];
            pt.a.start();
        }
    }

    fn wait(w: *WhiteJob) void {
        for (&w.parts) |*pt| pt.a.wait();
    }
};

/// Adónde va el resultado ya reducido de un mosaico por muestras: a `small` (filas y columnas
/// desde 0) para componerlo después (compositeSmall), o, cuando componerlo es copiar
/// (Ctx.directOut), directamente al lienzo `dst`, con origen (ox, oy) y solo dentro de `clip`.
const RedOut = struct {
    small: ?*Pixmap = null,
    dst: ?*Pixmap = null,
    clip: IRect = .{},
    ox: i32 = 0,
    oy: i32 = 0,

    /// Píxel (xx, yy) del resultado (RGBA premultiplicado).
    inline fn put(o: *const RedOut, xx: usize, yy: usize, px: [4]u8) void {
        if (o.small) |sm| {
            sm.data[(yy * @as(usize, @intCast(sm.r.w())) + xx) * 4 ..][0..4].* = px;
            return;
        }
        const d = o.dst.?;
        const x = o.ox + @as(i32, @intCast(xx));
        const y = o.oy + @as(i32, @intCast(yy));
        if (x < o.clip.x0 or x >= o.clip.x1 or y < o.clip.y0 or y >= o.clip.y1) return;
        const row = d.row(y);
        putPx(row[@as(usize, @intCast(x - d.r.x0)) * 4 ..][0..4], px);
    }

    /// Fila yy del resultado reducida 4x4 desde las cuatro filas de muestras que empiezan en
    /// `src` (separadas `stride` bytes; 16 bytes de muestras por píxel), en trozos de 512 píxeles.
    fn putReduced(o: *const RedOut, yy: usize, w: usize, src: []const u8, stride: usize) void {
        var buf: [512 * 4]u8 = undefined;
        var x0: usize = 0;
        while (x0 < w) : (x0 += 512) {
            const n: usize = @min(512, w - x0); // (con tipo: @min lo estrecharía a u10)
            const dst = buf[0 .. n * 4];
            reduce4(src[x0 * 16 ..], stride, dst);
            o.putRow(yy, x0, dst);
        }
    }

    /// Píxeles seguidos (RGBA premultiplicado) desde (x0, yy) del resultado.
    fn putRow(o: *const RedOut, yy: usize, x0: usize, px: []const u8) void {
        const n = px.len / 4;
        if (o.small) |sm| {
            @memcpy(sm.data[(yy * @as(usize, @intCast(sm.r.w())) + x0) * 4 ..][0 .. n * 4], px);
            return;
        }
        // el tramo de la fila dentro del recorte, de una vez; de 4 en 4 si son opacos
        const d = o.dst.?;
        const y = o.oy + @as(i32, @intCast(yy));
        if (y < o.clip.y0 or y >= o.clip.y1) return;
        const xs = o.ox + @as(i32, @intCast(x0));
        const xa = @max(xs, o.clip.x0);
        const xb = @min(xs + @as(i32, @intCast(n)), o.clip.x1);
        if (xb <= xa) return;
        const m: usize = @intCast(xb - xa);
        const row = d.row(y)[@as(usize, @intCast(xa - d.r.x0)) * 4 ..][0 .. m * 4];
        const sr = px[@as(usize, @intCast(xa - xs)) * 4 ..][0 .. m * 4];
        var k: usize = 0;
        while (k + 4 <= m) : (k += 4) {
            const v: @Vector(16, u8) = sr[k * 4 ..][0..16].*;
            const al = @shuffle(u8, v, undefined, @Vector(4, i32){ 3, 7, 11, 15 });
            if (@reduce(.And, al == @as(@Vector(4, u8), @splat(255)))) {
                row[k * 4 ..][0..16].* = v;
            } else for (k..k + 4) |q| putPx(row[q * 4 ..][0..4], sr[q * 4 ..][0..4].*);
        }
        while (k < m) : (k += 1) putPx(row[k * 4 ..][0..4], sr[k * 4 ..][0..4].*);
    }
};

/// Reducción 4x4 premultiplicada: cada píxel de `dst` es la media redondeada de un bloque de
/// 4x4 muestras RGBA (filas separadas `stride` bytes). En enteros: con vectores sale lo mismo.
fn reduce4(src: []const u8, stride: usize, dst: []u8) void {
    const n = dst.len / 4;
    var k: usize = 0;
    // cuatro píxeles a la vez: 64 bytes por fila
    while (k + 4 <= n) : (k += 4) {
        var acc: @Vector(64, u16) = @splat(0);
        inline for (0..4) |sy| {
            const v: @Vector(64, u8) = src[sy * stride + k * 16 ..][0..64].*;
            acc += @as(@Vector(64, u16), v);
        }
        // lane k*4+q suma las cuatro muestras de la fila del píxel k, canal q
        const m0 = comptime red4Idx(0);
        const m1 = comptime red4Idx(1);
        const m2 = comptime red4Idx(2);
        const m3 = comptime red4Idx(3);
        const t = @shuffle(u16, acc, undefined, m0) + @shuffle(u16, acc, undefined, m1) + @shuffle(u16, acc, undefined, m2) + @shuffle(u16, acc, undefined, m3);
        const r: @Vector(16, u8) = @intCast((t + @as(@Vector(16, u16), @splat(8))) >> @splat(4));
        dst[k * 4 ..][0..16].* = r;
    }
    while (k < n) : (k += 1) {
        var acc = [4]u32{ 0, 0, 0, 0 };
        for (0..4) |sy| {
            const row = src[sy * stride + k * 16 ..][0..16];
            inline for (0..4) |sx| {
                inline for (0..4) |q| acc[q] += row[sx * 4 + q];
            }
        }
        inline for (0..4) |q| dst[k * 4 + q] = @intCast((acc[q] + 8) / 16);
    }
}

/// Índices de reduce4: muestra `sx` de cada uno de los cuatro píxeles, canal a canal.
fn red4Idx(comptime sx: usize) @Vector(16, i32) {
    var m: [16]i32 = undefined;
    for (0..4) |px| {
        for (0..4) |q| m[px * 4 + q] = @intCast(px * 16 + sx * 4 + q);
    }
    return m;
}

/// Compone un píxel premultiplicado sobre el lienzo (Normal, opaco): lo mismo que la
/// composición general de compositeSmall, que con alfa 255 es copiarlo y con 0 no tocar nada.
inline fn putPx(d: *[4]u8, px: [4]u8) void {
    if (px[3] == 255) {
        d.* = px;
    } else if (px[3] != 0) {
        const ia: f32 = 1.0 / @as(f32, @floatFromInt(px[3]));
        const sp = [1][4]f32{.{ @as(f32, @floatFromInt(px[0])) * ia, @as(f32, @floatFromInt(px[1])) * ia, @as(f32, @floatFromInt(px[2])) * ia, @as(f32, @floatFromInt(px[3])) / 255.0 }};
        canvas.compositeRow(d, &sp, .normal);
    }
}

/// Muestras por píxel y eje de los mosaicos por muestras (fillTilingSS).
const SS_K = 4;

/// Píxeles de zona hasta los que un mosaico se dibuja en 16 pasadas (y hasta 4 veces más, en 4).
const TILE_PASS_AREA: usize = 1 << 21;
/// Trabajo (operadores y copias) que puede sumar un mosaico entre todas sus pasadas.
const TILE_PASS_WORK: usize = 1 << 21;
/// Orden de las 16 pasadas (sitios de 4x4): matriz de Bayer, para repartir bien las primeras.
const TILE_ORDER = [16]u8{ 0, 10, 2, 8, 5, 15, 7, 13, 1, 11, 3, 9, 4, 14, 6, 12 };

/// Relleno liso aplazado (ver Renderer.defer_dst).
const DFill = struct {
    l0: u32,
    l1: u32,
    minx: f32,
    miny: f32,
    maxx: f32,
    maxy: f32,
    rule: raster.FillRule,
    rgb: [3]f32,
    alpha: f32,
    region: IRect,
    /// semiplanos de recorte (en Renderer.dplanes), aplicados al pintar cada fila
    p0: u32 = 0,
    p1: u32 = 0,
    /// desplazamiento de las aristas (copias repetidas de una grabación: comparten aristas)
    dx: f32 = 0,
    dy: f32 = 0,
    /// copia de una grabación compartida: l0..l1 son sus elementos en Renderer.gfills (véase
    /// drawItems) y la caja es la de todo su contenido
    inst: bool = false,
};

/// Elemento de una grabación compartida (lienzo virtual): relleno (aristas glines[l0..l1]) o
/// copia de otra grabación (elementos gfills[l0..l1]) desplazada (dx, dy) y recortada por los
/// semiplanos gplanes[p0..p1] (en el sitio de la grabación que la contiene).
const GFill = struct {
    l0: u32,
    l1: u32,
    bb: [4]f32,
    rule: raster.FillRule = .nonzero,
    rgb: [3]f32 = .{ 0, 0, 0 },
    alpha: f32 = 1,
    inst: bool = false,
    dx: f32 = 0,
    dy: f32 = 0,
    p0: u32 = 0,
    p1: u32 = 0,
    /// primero de una tanda de `run` rellenos lisos opacos seguidos, ya partida en trapecios
    /// (Renderer.gtraps[c0..c1]) con la caja `rbb` de toda la tanda; c0 == c1: no
    c0: u32 = 0,
    c1: u32 = 0,
    run: u32 = 1,
    rbb: [4]f32 = .{ 0, 0, 0, 0 },
};

/// Arista de un trapecio, sin desplazar: en la fila de centro cy está en x0 + (cy - y0) * k.
const TEdge = struct {
    x0: f32,
    y0: f32,
    k: f32,
    fn of(l: raster.Line) TEdge {
        const up = l.y0 < l.y1;
        const ya = if (up) l.y0 else l.y1;
        const yb = if (up) l.y1 else l.y0;
        const xa = if (up) l.x0 else l.x1;
        const xb = if (up) l.x1 else l.x0;
        return .{ .x0 = xa, .y0 = ya, .k = (xb - xa) / (yb - ya) };
    }
};
/// aristas encadenadas por lado de un trapecio, como mucho
const KC = 2;
/// Trapecio de una tanda de rellenos lisos compartida: entre las filas de centro en [y0, y1)
/// lo que va de la cadena de aristas `l` a la `r` es del color Renderer.gdith[f]. La segunda
/// arista de una cadena vale desde la fila de centro `ls` (`rs`); sin segunda, +inf (son los
/// trapecios seguidos de franjas consecutivas con el mismo color y aristas que siguen: menos
/// trapecios, y más altos). `il`/`ir`: la última de cada lado (en glines), para seguir.
/// `ym`: el mayor y1 de los trapecios de la tanda hasta este (para saltar los de arriba).
const Trap = struct {
    l: [KC]TEdge,
    r: [KC]TEdge,
    ls: f32,
    rs: f32,
    nl: u8 = 1,
    nr: u8 = 1,
    il: u32,
    ir: u32,
    y0: f32,
    y1: f32,
    f: u32,
    ym: f32 = 0,
};
/// Listas donde Renderer.trapezoids deja los trapecios y los colores (de un hilo).
const TrapOut = struct {
    traps: *std.ArrayList(Trap),
    dith: *std.ArrayList([4][8]u32),
    dith_rgb: *std.ArrayList([3]f32),
    const gpa = @import("../heap.zig").gpa;

    /// Añade un trapecio, o alarga uno de la franja anterior (traps[open0..open1]) del mismo
    /// color cuyas aristas sean las mismas o sigan en estas (el extremo de abajo de la anterior
    /// es el de arriba de la nueva), si caben en sus cadenas.
    fn add(o: TrapOut, open0: usize, open1: usize, lines: []const raster.Line, l: u32, rr: u32, f: u32, ya: f32, yb: f32) !void {
        const sigue = struct {
            fn g(ls: []const raster.Line, a: u32, b: u32, n: u8) ?bool {
                if (a == b) return false;
                if (n == KC) return null;
                const la = ls[a];
                const lb = ls[b];
                const abajo = if (la.y0 > la.y1) [2]f32{ la.x0, la.y0 } else [2]f32{ la.x1, la.y1 };
                const arriba = if (lb.y0 < lb.y1) [2]f32{ lb.x0, lb.y0 } else [2]f32{ lb.x1, lb.y1 };
                return if (abajo[0] == arriba[0] and abajo[1] == arriba[1]) true else null;
            }
        }.g;
        for (o.traps.items[open0..open1]) |*t| {
            if (t.f != f or t.y1 != ya) continue;
            const nl = sigue(lines, t.il, l, t.nl) orelse continue;
            const nr = sigue(lines, t.ir, rr, t.nr) orelse continue;
            if (nl) {
                t.l[t.nl] = TEdge.of(lines[l]);
                t.ls = ya;
                t.nl += 1;
                t.il = l;
            }
            if (nr) {
                t.r[t.nr] = TEdge.of(lines[rr]);
                t.rs = ya;
                t.nr += 1;
                t.ir = rr;
            }
            t.y1 = yb;
            return;
        }
        const inf = std.math.inf(f32);
        const e0 = TEdge{ .x0 = 0, .y0 = 0, .k = 0 };
        try o.traps.append(gpa, .{
            .l = .{ TEdge.of(lines[l]), e0 },
            .r = .{ TEdge.of(lines[rr]), e0 },
            .ls = inf,
            .rs = inf,
            .il = l,
            .ir = rr,
            .y0 = ya,
            .y1 = yb,
            .f = f,
        });
    }

    fn undo(o: TrapOut, t0: u32, d0: usize) [2]u32 {
        o.traps.shrinkRetainingCapacity(t0);
        o.dith.shrinkRetainingCapacity(d0);
        o.dith_rgb.shrinkRetainingCapacity(d0);
        return .{ t0, t0 };
    }
};
/// rellenos y aristas de una tanda partida en trapecios, como mucho
const RUN_MAX = 32;
const RUN_MAXE = 128;

/// Grabaciones compartidas, para pintarlas (en otros hilos).
const Groups = struct {
    items: []const GFill = &.{},
    lines: []const raster.Line = &.{},
    planes: []const [3]f64 = &.{},
    traps: []const Trap = &.{},
    /// y0 e y1 de cada trapecio, aparte (con relleno al final: se leen de 8 en 8)
    ty0: []const f32 = &.{},
    ty1: []const f32 = &.{},
    /// colores umbralizados de los rellenos de las tandas (Trap.f)
    dith: []const [4][8]u32 = &.{},
    /// color exacto [0..1] de cada entrada en `dith` (para tablas de 256 niveles en `drawReduceMulti`)
    dith_rgb: []const [3]f32 = &.{},
    /// tabla opcional de 256 niveles por pasada vertical (si=0..3, yr&3, x&15 duplicado a 32)
    dith256: []const [4][4][32]u32 = &.{},
};

/// Recorte convexo hecho al pintar: de cada fila solo pasan los píxeles cuyo centro está dentro
/// de todos los semiplanos (lo mismo que recortar la geometría y muestrear por centro, sin
/// tener que recortar las aristas).
const PlaneSink = struct {
    inner: *const canvas.FillSink,
    planes: []const [3]f64,
    /// píxeles [a, b) de la fila y que quedan dentro
    fn rowRange(s: *const PlaneSink, y: i32) [2]i32 {
        const yc = @as(f64, @floatFromInt(y)) + 0.5;
        var lo: f64 = -1e9;
        var hi: f64 = 1e9;
        for (s.planes) |q| {
            const v = q[1] * yc + q[2];
            if (@abs(q[0]) <= 1e-12 * @abs(q[1])) {
                if (v < 0) return .{ 0, 0 };
                continue;
            }
            const t = -v / q[0];
            if (q[0] > 0) lo = @max(lo, @ceil(t - 0.5)) else hi = @min(hi, @floor(t - 0.5) + 1);
        }
        if (!(hi > lo)) return .{ 0, 0 };
        return .{ @intFromFloat(lo), @intFromFloat(hi) };
    }
    pub fn canFull(s: *const PlaneSink) bool {
        return s.inner.canFull();
    }
    pub fn spanFull(s: *const PlaneSink, y: i32, x0: i32, n: usize) bool {
        const rr = s.rowRange(y);
        const a = @max(x0, rr[0]);
        const b = @min(x0 + @as(i32, @intCast(n)), rr[1]);
        if (b <= a) return true;
        return s.inner.spanFull(y, a, @intCast(b - a));
    }
    pub fn span(s: *const PlaneSink, y: i32, x0: i32, cov: []const f32) void {
        const rr = s.rowRange(y);
        const a = @max(x0, rr[0]);
        const b = @min(x0 + @as(i32, @intCast(cov.len)), rr[1]);
        if (b <= a) return;
        s.inner.span(y, a, cov[@intCast(a - x0)..@intCast(b - x0)]);
    }
};

/// Tinta aplazada (text.splat) sobre los píxeles (x, y), (x+1, y), (x, y+1), (x+1, y+1).
pub const Splat = struct {
    x: i32,
    y: i32,
    a: [4]f32,
    col: u32,
};
/// Filas por banda al componer la cola de tinta (finas: el texto suele llegar por franjas).
const SPLAT_BH = 16;
/// Columnas por casilla al componer la cola: el contenido suele llegar en franjas de pocas filas
/// (una fila de manzanas, una línea de texto), así que también se reparte a lo ancho.
const SPLAT_TW = 64;
/// Peso como máximo antes de vaciar la cola (un splat pesa 1; un relleno, SPLAT_FILL_W).
const SPLAT_MAX: usize = 1 << 17;
/// Peso de un relleno en la cola (aplanarlo y rellenarlo cuesta lo que muchos splats).
const SPLAT_FILL_W: usize = 16;
/// `col` de una entrada que es un relleno pequeño (`x` es su índice en SplatBuf.fills).
const SPLAT_FILL: u32 = std.math.maxInt(u32);
/// Bit alto en `Splat.col` para discos opacos subpíxel (e.a = {cx-x0, cy-y0, rad, 0}).
pub const SPLAT_DOT_BIT: u32 = 1 << 31;

/// Cuentas de la cola de tinta (con ZPDF_PROF): entradas, entradas por casilla, rellenos, lotes,
/// espera al vaciado en curso y vaciados en este hilo (ns).
pub var qstat = [6]std.atomic.Value(usize){ .init(0), .init(0), .init(0), .init(0), .init(0), .init(0) };

/// Relleno pequeño de color liso aplazado en la cola de tinta: al componer, cada banda lo aplana
/// y lo rellena entero, exactamente como paint/fillWith, y escribe solo sus filas.
const QFill = struct {
    v0: u32,
    v1: u32,
    p0: u32,
    p1: u32,
    ctm: Matrix,
    /// zona de recorte del relleno (clip_box del estado ∩ lienzo)
    clip: IRect,
    rule: raster.FillRule,
    rgb: [3]f32,
    alpha: f64,
    /// filas y columnas que puede tocar (caja de todos sus puntos, también los de control), en
    /// el lienzo
    y0: i32,
    y1: i32,
    x0: i32,
    x1: i32,
};

/// Una cola de tinta: splats y rellenos pequeños, en orden de llegada.
const SplatBuf = struct {
    q: std.ArrayList(Splat) = .empty,
    cols: std.ArrayList([3]f32) = .empty,
    /// al componer, los índices de cada banda (en orden) son idx[off[b] .. off[b + 1]] (una
    /// sola lista: con una por banda, cada una se quedaría con su máximo)
    idx: std.ArrayList(u32) = .empty,
    tags: std.ArrayList(u16) = .empty,
    off: []u32 = &.{},
    fills: std.ArrayList(QFill) = .empty,
    verbs: std.ArrayList(geom.Verb) = .empty,
    pts: std.ArrayList([2]f64) = .empty,
    pal_map: std.ArrayList(u8) = .empty,
    has_dots: bool = false,

    fn clear(b: *SplatBuf) void {
        b.q.clearRetainingCapacity();
        b.cols.clearRetainingCapacity();
        b.fills.clearRetainingCapacity();
        b.verbs.clearRetainingCapacity();
        b.pts.clearRetainingCapacity();
        b.pal_map.clearRetainingCapacity();
        b.has_dots = false;
    }
    fn deinit(b: *SplatBuf, gpa: Allocator) void {
        b.q.deinit(gpa);
        b.cols.deinit(gpa);
        b.idx.deinit(@import("../heap.zig").gpa);
        b.tags.deinit(@import("../heap.zig").gpa);
        gpa.free(b.off);
        b.fills.deinit(gpa);
        b.verbs.deinit(gpa);
        b.pts.deinit(gpa);
        b.pal_map.deinit(gpa);
    }
};

/// Filas [y0, y1) y columnas [xa, xb) de otro destino de relleno: lo de fuera no se escribe.
const RowSink = struct {
    inner: *const canvas.FillSink,
    y0: i32,
    y1: i32,
    xa: i32,
    xb: i32,
    pub fn canFull(s: *const RowSink) bool {
        return s.inner.canFull();
    }
    pub fn spanFull(s: *const RowSink, y: i32, x0: i32, n: usize) bool {
        if (y < s.y0 or y >= s.y1) return s.inner.canFull();
        const a = @max(x0, s.xa);
        const b = @min(x0 + @as(i32, @intCast(n)), s.xb);
        if (b <= a) return s.inner.canFull();
        return s.inner.spanFull(y, a, @intCast(b - a));
    }
    pub fn span(s: *const RowSink, y: i32, x0: i32, cov: []const f32) void {
        if (y < s.y0 or y >= s.y1) return;
        const a = @max(x0, s.xa);
        const b = @min(x0 + @as(i32, @intCast(cov.len)), s.xb);
        if (b <= a) return;
        s.inner.span(y, a, cov[@intCast(a - x0)..@intCast(b - x0)]);
    }
};

const TokEntry = struct {
    len: usize,
    runs: u32 = 0,
    toks: ?[]Tok = null,
    bad: bool = false, // imagen en línea u otro problema: siempre por el camino normal
};

const FirstClip = struct {
    valid: bool = false,
    filled: bool = false,
    mask: ?*Mask = null,
    pend: ?*ClipPend = null,
    dst: ?*Pixmap = null,
    nverbs: u16 = 0,
    npts: u16 = 0,
    verbs: [128]geom.Verb = undefined,
    pts: [256][2]f64 = undefined,
    m: Matrix = .{},
    rule: raster.FillRule = .nonzero,
    fill_rgb: [3]f32 = .{ 0, 0, 0 },
};

const DirectCsKey = struct { ptr: usize, len: usize, res: usize };

pub const Renderer = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    doc: *Doc,
    fns: std.AutoHashMapUnmanaged(u32, ?*function.Function) = .empty,
    cspaces: std.AutoHashMapUnmanaged(u32, *const color.CS) = .empty,
    /// caché de espacios de color directos en `/Resources /ColorSpace` (p. ej. `/Indexed`, `/Separation`)
    cspaces_direct: std.AutoHashMapUnmanaged(DirectCsKey, *const color.CS) = .empty,
    shadings: std.AutoHashMapUnmanaged(u32, ?*shading.Shading) = .empty,
    /// última malla rasterizada (se pinta a menudo dos veces: máscara y color)
    mesh_cache: [2]shading.MeshSlot = .{ .{}, .{} },
    mesh_tick: u64 = 0,
    glyph_cache: text.GlyphCache = .{},
    contents: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// streams de contenido que alcanzaron CONTENT_MEM_CAP y deben ejecutarse siempre en streaming
    stream_contents: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// tokens de contenidos que se ejecutan varias veces (celdas, formularios, glifos Type3),
    /// por la dirección de los datos (de getContent: no se mueven ni se liberan)
    tok_cache: std.AutoHashMapUnmanaged(usize, TokEntry) = .empty,
    /// Lienzo cuyos rellenos lisos (por centro, sin máscara) se aplazan y luego se dibujan por
    /// bandas en paralelo, en el mismo orden dentro de cada banda. Antes de cualquier otra
    /// escritura en él (o de leerlo) hay que llamar a flushDeferred.
    defer_dst: ?*Pixmap = null,
    dfills: std.ArrayList(DFill) = .empty,
    dlines: std.ArrayList(raster.Line) = .empty,
    /// lote que se dibuja en otro hilo (kickDeferred) y su hilo
    dfills2: std.ArrayList(DFill) = .empty,
    dlines2: std.ArrayList(raster.Line) = .empty,
    dplanes: std.ArrayList([3]f64) = .empty,
    dplanes2: std.ArrayList([3]f64) = .empty,
    dthread: ?std.Thread = null,
    dfailed: std.atomic.Value(bool) = .init(false),
    /// cambia cada vez que dlines se vacía o se cambia de búfer (véase Recording.dgen)
    dgen: u32 = 0,
    /// `defer_dst` es un lienzo de muestras aún sin memoria (fillTilingSS): todo se aplaza y al
    /// final se pinta por bandas pequeñas reduciendo directamente (drawReduce); si algo
    /// necesita el lienzo, flushDeferred lo crea y se sigue como siempre
    defer_virtual: bool = false,
    /// grabaciones compartidas del lienzo virtual (véase drawItems); se vacían con él
    gfills: std.ArrayList(GFill) = .empty,
    glines: std.ArrayList(raster.Line) = .empty,
    gplanes: std.ArrayList([3]f64) = .empty,
    gtraps: std.ArrayList(Trap) = .empty,
    /// y0 e y1 de cada uno de gtraps aparte (para leerlos de 8 en 8; con 8 de relleno al final)
    gty0: std.ArrayList(f32) = .empty,
    gty1: std.ArrayList(f32) = .empty,
    gdith: std.ArrayList([4][8]u32) = .empty,
    gdith_rgb: std.ArrayList([3]f32) = .empty,
    /// tramos de gfills aún sin partir en tandas de trapecios (véase prepTraps)
    gsegs: std.ArrayList([2]u32) = .empty,
    ggen: u32 = 0,
    /// lienzo de la página en curso (renderRect) y aplazamiento "perezoso" sobre él: lo
    /// activan los trazos de guiones menores que un píxel; se compone en coma flotante (un solo
    /// redondeo para todas las capas) y se desactiva en el primer volcado
    page_pix: ?*Pixmap = null,
    /// La página en page_pix, en píxeles sin redondear (véase Ctx.coversPage).
    page_box: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    defer_lazy: bool = false,
    defer_clip: ?*Clip = null,
    /// lienzo pintándose de blanco en otro hilo (véase WhiteJob)
    white: ?*WhiteJob = null,
    fonts: std.AutoHashMapUnmanaged(u32, ?*text.Font) = .empty,
    groups: std.AutoHashMapUnmanaged(GroupKey, GroupEntry) = .empty,
    group_tex_bytes: usize = 0,
    group_f32_bytes: usize = 0,
    /// formularios cuyo dibujo no depende de la caché de grupos (ver countFree)
    count_free: std.AutoHashMapUnmanaged(u32, bool) = .empty,
    /// formularios cuyo contenido se funde con lo que hay debajo (ver needsBackdrop)
    backdrop_dep: std.AutoHashMapUnmanaged(BackdropKey, bool) = .empty,
    inherits: std.AutoHashMapUnmanaged(BackdropKey, u16) = .empty,
    /// dibujando un grupo solo por su alfa: los no aislados no necesitan el fondo
    alpha_only: bool = false,
    patterns: std.AutoHashMapUnmanaged(u32, ?*pattern.Tiling) = .empty,
    /// color medio (premultiplicado) de la celda de cada patrón de mosaico
    tile_avg: std.AutoHashMapUnmanaged(u32, [4]f32) = .empty,
    img_cache: image.Cache = .{},
    /// recursos ya mirados por pageBlends
    blend_seen: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    /// recursos ya mirados por anyBlend (ExtGState con modo distinto de Normal)
    res_blend: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    /// Búferes pre-puestos a cero para grupos de transparencia y máscaras alfa, reutilizados
    /// entre grupos de la página para evitar reservas del SO y borrados repetidos.
    group_pool: [8]GroupBuf = undefined,
    group_pool_n: usize = 0,
    group_pool_bytes: usize = 0,
    /// Búferes sin inicializar para copias de fondo en drawGroupBackdrop (evita faltas de página).
    backdrop_pool: [4]GroupBuf = undefined,
    backdrop_pool_n: usize = 0,
    backdrop_pool_bytes: usize = 0,
    /// texturas de celda ya dibujadas
    tile_tex: std.AutoHashMapUnmanaged(pattern.TexKey, *Pixmap) = .empty,
    tile_tex_bytes: usize = 0,
    /// caché de máscaras suaves (/SMask) reutilizadas dentro de la misma página
    smask_cache: [16]SMaskEntry = undefined,
    smask_cache_n: usize = 0,
    smask_cache_bytes: usize = 0,
    fonts_direct: std.ArrayList(*text.Font) = .empty,
    /// caché por puntero de diccionario para fuentes directas (evita re-parsear en cada Tf)
    fonts_direct_map: std.AutoHashMapUnmanaged(usize, ?*text.Font) = .empty,
    /// caché de CMaps predefinidos ISO 32000-1 Tabla 118 descomprimidos bajo demanda
    predefined_cmaps: predefined_cmap.Cache = .{},
    /// caché de listas de guiones (/ExtGState /D) por puntero de arreglo (evita repetir allocs en arena)
    dash_cache: std.AutoHashMapUnmanaged(usize, []const f64) = .empty,
    /// presupuesto acumulado de flujos FontFile* descomprimidos en la arena del renderizador
    font_file_bytes: usize = 0,
    path: Path = .{},
    /// path gigante en curso (por bloques: véase bigpath.zig)
    big: ?*bigpath.Big = null,
    edges: raster.Edges = .{},
    depth: u32 = 0,
    /// Forms que se pueden dibujar aún en esta página (véase MAX_FORMS)
    forms_left: usize = MAX_FORMS,
    /// Forms en profundidad >= 3 que se pueden dibujar aún en esta página (véase MAX_NESTED_FORMS)
    nested_forms_left: usize = MAX_NESTED_FORMS,
    /// Presupuesto de píxeles pintados dentro de Forms anidados (`depth >= 2`)
    nested_px_budget: usize = 64 << 20,
    /// Presupuesto acumulado de píxeles en máscaras suaves y grupos intermedios por página
    smask_px_budget: usize = 128 << 20,
    group_px_budget: usize = 256 << 20,
    /// Presupuesto acumulado de píxeles para `Onion` (recortes 16×16) y `nube` (512×128) por página
    onion_px_budget: usize = 32 << 20,
    nube_px_budget: usize = 4 << 20,
    /// Presupuesto acumulado de escaneo EOD en imágenes en línea por página
    inline_eod_budget: usize = 128 << 20,
    /// Presupuesto acumulado de copias de fondo para knockout de texto con opacidad mixta (/TK)
    text_ko_px_budget: usize = 128 << 20,
    /// Patrones (texturas / medias nuevas) que se pueden construir aún en esta página
    patterns_left: usize = MAX_PATTERNS,
    /// Evaluaciones directas de contenido de mosaico anidado restantes en esta página (corta DAGs exponenciales)
    tile_evals_left: usize = MAX_TILE_EVALS,
    /// Evaluaciones directas de mosaicos planos (sin anidamiento) restantes en esta página
    flat_tile_evals_left: usize = MAX_FLAT_TILE_EVALS,
    /// Glifos Type 3 sin caché restantes en esta página (corta DAGs exponenciales en Type 3)
    t3_left: usize = MAX_T3_GLYPHS,
    /// Máscaras suaves (/SMask) restantes en esta página (corta DAGs exponenciales de SMasks)
    smasks_left: usize = MAX_SMASKS,
    /// Grupos de transparencia sin caché (lienzo intermedio / fondo) restantes en esta página
    group_pix_left: usize = MAX_GROUP_PIX,
    /// muestras por píxel y eje del dibujo en curso (>1: muestreo por centro, sin suavizar)
    ss: f64 = 1,
    /// calculando la media de una celda: los mosaicos de dentro usan también su media
    avg_all: bool = false,
    lex_only: bool = false,
    tex_small: bool = false,
    /// grabación de la copia de mosaico en curso (drawTileCopies)
    rec: ?*Recording = null,
    no_rec: bool = false,
    avg_k: f64 = 1,
    /// dibujando un mosaico en varias pasadas (fillTilingSS)
    tile_multi: bool = false,
    /// grabando una escena de mosaico reutilizable para todos los desplazamientos subpíxel
    multi_shift: bool = false,
    multi_shift_ok: bool = false,
    /// se pintó un mosaico anidado durante la pasada actual de fillTilingSS
    nested_tile_used: bool = false,
    /// niveles activos de mosaicos anidados con ramificación (>= 2 copias visibles en el nivel)
    tile_branch_depth: u32 = 0,
    /// objetos (formularios y mosaicos) que se están dibujando, de fuera a dentro (véase enter)
    active: [512]u32 = undefined,
    nactive: usize = 0,
    /// grupos /SMask /G en evaluación actualmente (nunca se borra en máscaras anidadas: corta ciclos SMask->SMask)
    smask_active: [16]u32 = undefined,
    smask_nactive: usize = 0,
    /// copias de celdas dibujadas o repetidas en la página
    tile_copies: usize = 0,
    no_ss: bool = false,
    /// Sobremuestreo del lienzo en curso respecto al dispositivo (texturas de grupo, véase
    /// TEX_OS_Q): el límite de los trazos finos (thinLimit) se mide en píxeles de dispositivo.
    os: f64 = 1,
    /// Composición puntual sin pre-filtrado para árboles de grupos aislados con mezclas no lineales (ISO 32000 §11.3)
    point_blend: bool = false,
    point_in_tex: bool = false,
    point_ss: u8 = 1,
    point_root_depth: u32 = 0,
    point_blend_budget: usize = 1800 << 20,
    point_blend_work: usize = 24_000_000_000,
    no_defer: bool = false,
    group_cache: bool = true,
    /// dibujando solo la forma de un elemento (knockout.zig): se ignoran ca, CA y las máscaras
    shape_only: bool = false,
    /// Cola de tinta (glifos y polígonos diminutos, color liso, sin recorte ni máscara) sobre
    /// el lienzo de la página: se compone luego por bandas de filas en paralelo, cada banda en
    /// el orden de llegada (el resultado es el mismo). Cualquier otra escritura en ese lienzo
    /// tiene que llamar antes a flushSplats.
    splat_dst: ?*Pixmap = null,
    /// la cola que se llena y su peso; llena, pasa a componerse en el pool (sq_bg) mientras
    /// se llena la otra
    sq: SplatBuf = .{},
    splat_n: usize = 0,
    sq_bg: SplatBuf = .{},
    splat_bg: parallel.Async = .{ .func = splatBgRun },
    splat_bg_on: bool = false,
    splat_bg_dst: ?*Pixmap = null,
    splat_use_hi: bool = false,
    splat_hi_on: bool = false,
    splat_hi_dst: ?*Pixmap = null,
    splat_hi: []u16 = &.{},
    splat_bg_hi: ?[]u16 = null,
    /// Búfer de subpíxeles 8×8 con paleta (hasta 255 colores) para nubes densas de puntos
    /// redondos opacos (evita el halo (1-a)^k de Porter-Duff por píxel entero).
    splat_sub_on: bool = false,
    splat_sub_dst: ?*Pixmap = null,
    splat_sub: []u8 = &.{},
    splat_sub_touched: []u8 = &.{},
    splat_sub_pal: [256][3]u8 = undefined,
    splat_sub_npal: u16 = 0,
    splat_bg_sub: ?[]u8 = null,
    splat_bg_touched: ?[]u8 = null,
    /// profundidad de recursión real en la pila C de `drawForm` (independiente del trampolín iterativo)
    call_depth: u32 = 0,
    /// si se pone a true (desde otro hilo), el dibujo en curso acaba pronto con error.Cancelled
    cancel: ?*const std.atomic.Value(bool) = null,
    ops_count: u32 = 0,
    oc_init: bool = false,
    oc_base_off: bool = false,
    oc_off: std.AutoHashMapUnmanaged(u32, void) = .empty,
    oc_on: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// API en C: si mide justo lo del rectángulo (RGBA), renderRect dibuja aquí sin copiar; el
    /// Pixmap devuelto apunta entonces a esta memoria y no hay que liberarlo.
    target: ?[]u8 = null,
    first_clip: FirstClip = .{},
    /// Geometría exacta de la página en curso (para inversión sin pérdida de ULP en sombreados).
    page_ctm: Matrix = .{},
    page_x0: f64 = 0,
    page_y0: f64 = 0,
    page_w: f64 = 0,
    page_h: f64 = 0,
    page_wpx: f64 = 0,
    page_hpx: f64 = 0,
    page_exact_ok: bool = false,

    pub fn init(gpa: Allocator, doc: *Doc) Renderer {
        env_once.call();
        return .{ .gpa = gpa, .arena_state = std.heap.ArenaAllocator.init(gpa), .doc = doc, .group_cache = !std.process.hasEnvVarConstant("ZPDF_NOCACHE"), .lex_only = std.process.hasEnvVarConstant("ZPDF_LEXONLY"), .tex_small = std.process.hasEnvVarConstant("ZPDF_TEX"), .no_ss = std.process.hasEnvVarConstant("ZPDF_NOSS"), .no_defer = std.process.hasEnvVarConstant("ZPDF_NODEFER"), .no_rec = std.process.hasEnvVarConstant("ZPDF_NOREC"), .avg_k = if (std.process.getEnvVarOwned(@import("../heap.zig").page, "ZPDF_AVGK")) |v| (std.fmt.parseFloat(f64, v) catch 1) else |_| 1 };
    }

    /// ¿Estamos dentro de una expansión anidada real de Forms (DAG / rejilla, no una cadena
    /// lineal corta de envoltorios)? Solo entonces se aplica `nested_px_budget`.
    pub inline fn inNestedFanout(r: *const Renderer) bool {
        return r.depth >= 2 and (MAX_FORMS -| r.forms_left) >= 64;
    }

    inline fn hasTileEval(r: *const Renderer, nested: bool) bool {
        return if (nested) r.tile_evals_left > 0 else r.flat_tile_evals_left > 0;
    }

    inline fn takeTileEval(r: *Renderer, nested: bool, content_len: usize) bool {
        if (nested) {
            if (r.tile_evals_left == 0) return false;
            r.tile_evals_left -= 1;
            return true;
        }
        if (r.flat_tile_evals_left == 0) return false;
        const cost: usize = @max(@as(usize, 1), content_len / 64);
        r.flat_tile_evals_left -|= cost;
        return true;
    }

    const GroupBuf = struct { data: []u8, dirty: []u8 };
    const GROUP_POOL_MAX_BYTES: usize = 192 << 20;

    fn borrowGroupPix(r: *Renderer, dev: IRect) !struct { pix: Pixmap, slot: GroupBuf } {
        const need = dev.area() * 4;
        const h = dev.h();
        var best: ?usize = null;
        for (0..r.group_pool_n) |i| {
            const len = r.group_pool[i].data.len;
            if (len >= need) {
                if (best == null or len < r.group_pool[best.?].data.len) best = i;
            }
        }
        var slot: GroupBuf = undefined;
        if (best) |bi| {
            slot = r.group_pool[bi];
            r.group_pool_n -= 1;
            r.group_pool[bi] = r.group_pool[r.group_pool_n];
            r.group_pool_bytes -= slot.data.len;
            errdefer {
                r.gpa.free(slot.data);
                r.gpa.free(slot.dirty);
            }
            if (slot.dirty.len < h) {
                const nd = try r.gpa.alloc(u8, h);
                r.gpa.free(slot.dirty);
                slot.dirty = nd;
            }
        } else {
            const d = try r.gpa.alloc(u8, need);
            errdefer r.gpa.free(d);
            if (!@import("../heap.zig").freshZero(r.gpa, need)) parallelSet(d, 0);
            const dirty = try r.gpa.alloc(u8, h);
            slot = .{ .data = d, .dirty = dirty };
        }
        @memset(slot.dirty[0..h], 0);
        return .{ .pix = .{ .r = dev, .data = slot.data[0..need], .dirty = slot.dirty[0..h] }, .slot = slot };
    }

    fn returnGroupPix(r: *Renderer, pix: *Pixmap, slot: GroupBuf) void {
        if (r.group_pool_n < r.group_pool.len and r.group_pool_bytes + slot.data.len <= GROUP_POOL_MAX_BYTES) {
            const wb = pix.r.w() * 4;
            const h = pix.r.h();
            const d = slot.dirty[0..h];
            if (wb * h >= (1 << 18) and h >= 64 and parallel.threadCount() > 1) {
                const BH: usize = 64;
                const Job = struct {
                    data: []u8,
                    dirty: []const u8,
                    wb: usize,
                    h: usize,
                    fn run(j: *const @This(), bi: usize) void {
                        const ya = bi * BH;
                        const yb = @min(j.h, ya + BH);
                        for (ya..yb) |yi| {
                            if (j.dirty[yi] != 0) @memset(j.data[yi * j.wb ..][0..j.wb], 0);
                        }
                    }
                };
                const job = Job{ .data = slot.data, .dirty = d, .wb = wb, .h = h };
                parallel.forEach((h + BH - 1) / BH, &job, Job.run);
            } else {
                for (0..h) |yi| {
                    if (d[yi] != 0) @memset(slot.data[yi * wb ..][0..wb], 0);
                }
            }
            r.group_pool[r.group_pool_n] = slot;
            r.group_pool_n += 1;
            r.group_pool_bytes += slot.data.len;
        } else {
            r.gpa.free(slot.data);
            r.gpa.free(slot.dirty);
        }
        pix.* = undefined;
    }

    fn borrowBackdropPix(r: *Renderer, dev: IRect) !struct { pix: Pixmap, slot: GroupBuf } {
        const need = dev.area() * 4;
        const h = dev.h();
        var best: ?usize = null;
        for (0..r.backdrop_pool_n) |i| {
            const len = r.backdrop_pool[i].data.len;
            if (len >= need) {
                if (best == null or len < r.backdrop_pool[best.?].data.len) best = i;
            }
        }
        var slot: GroupBuf = undefined;
        if (best) |bi| {
            slot = r.backdrop_pool[bi];
            r.backdrop_pool_n -= 1;
            r.backdrop_pool[bi] = r.backdrop_pool[r.backdrop_pool_n];
            r.backdrop_pool_bytes -= slot.data.len;
            errdefer {
                r.gpa.free(slot.data);
                r.gpa.free(slot.dirty);
            }
            if (slot.dirty.len < h) {
                const nd = try r.gpa.alloc(u8, h);
                r.gpa.free(slot.dirty);
                slot.dirty = nd;
            }
        } else {
            const d = try r.gpa.alloc(u8, need);
            errdefer r.gpa.free(d);
            const dirty = try r.gpa.alloc(u8, h);
            slot = .{ .data = d, .dirty = dirty };
        }
        return .{ .pix = .{ .r = dev, .data = slot.data[0..need] }, .slot = slot };
    }

    fn returnBackdropPix(r: *Renderer, pix: *Pixmap, slot: GroupBuf) void {
        if (r.backdrop_pool_n < r.backdrop_pool.len and r.backdrop_pool_bytes + slot.data.len <= GROUP_POOL_MAX_BYTES) {
            r.backdrop_pool[r.backdrop_pool_n] = slot;
            r.backdrop_pool_n += 1;
            r.backdrop_pool_bytes += slot.data.len;
        } else {
            r.gpa.free(slot.data);
            r.gpa.free(slot.dirty);
        }
        pix.* = undefined;
    }

    pub fn deinit(r: *Renderer) void {
        r.img_cache.deinit(r.gpa);
        r.blend_seen.deinit(r.gpa);
        r.res_blend.deinit(r.gpa);
        for (0..r.group_pool_n) |i| {
            r.gpa.free(r.group_pool[i].data);
            r.gpa.free(r.group_pool[i].dirty);
        }
        r.group_pool_n = 0;
        r.group_pool_bytes = 0;
        for (0..r.backdrop_pool_n) |i| {
            r.gpa.free(r.backdrop_pool[i].data);
            r.gpa.free(r.backdrop_pool[i].dirty);
        }
        r.backdrop_pool_n = 0;
        r.backdrop_pool_bytes = 0;
        for (&r.mesh_cache) |*mc| if (mc.buf) |b| r.gpa.free(b);
        r.waitDeferred() catch {};
        r.clearDeferred();
        r.dfills.deinit(r.gpa);
        r.dlines.deinit(r.gpa);
        r.dfills2.deinit(r.gpa);
        r.dlines2.deinit(r.gpa);
        r.dplanes.deinit(r.gpa);
        r.dplanes2.deinit(r.gpa);
        r.gfills.deinit(r.gpa);
        r.glines.deinit(r.gpa);
        r.gplanes.deinit(r.gpa);
        r.gtraps.deinit(r.gpa);
        r.gty0.deinit(r.gpa);
        r.gty1.deinit(r.gpa);
        r.gdith.deinit(r.gpa);
        r.gdith_rgb.deinit(r.gpa);
        r.gsegs.deinit(r.gpa);
        r.waitSplatBg();
        r.sq.deinit(r.gpa);
        r.sq_bg.deinit(r.gpa);
        if (r.splat_hi.len > 0) r.gpa.free(r.splat_hi);
        if (r.splat_sub.len > 0) r.gpa.free(r.splat_sub);
        if (r.splat_sub_touched.len > 0) r.gpa.free(r.splat_sub_touched);
        var kit = r.tok_cache.valueIterator();
        while (kit.next()) |e| if (e.toks) |t| r.gpa.free(t);
        r.tok_cache.deinit(r.gpa);
        r.oc_off.deinit(r.gpa);
        r.oc_on.deinit(r.gpa);
        var it = r.groups.valueIterator();
        while (it.next()) |e| {
            if (e.tex) |t| {
                t.deinit(r.gpa);
                r.gpa.destroy(t);
            }
        }
        r.groups.deinit(r.gpa);
        r.count_free.deinit(r.gpa);
        r.backdrop_dep.deinit(r.gpa);
        r.inherits.deinit(r.gpa);
        var fit = r.fonts.valueIterator();
        while (fit.next()) |f| if (f.*) |ff| ff.deinit();
        for (r.fonts_direct.items) |f| f.deinit();
        r.fonts_direct.deinit(r.gpa);
        r.fonts_direct_map.deinit(r.gpa);
        r.predefined_cmaps.deinit(r.gpa);
        r.dash_cache.deinit(r.gpa);
        r.fonts.deinit(r.gpa);
        r.glyph_cache.deinit(r.gpa);
        r.fns.deinit(r.gpa);
        r.cspaces.deinit(r.gpa);
        r.cspaces_direct.deinit(r.gpa);
        r.shadings.deinit(r.gpa);
        r.contents.deinit(r.gpa);
        r.stream_contents.deinit(r.gpa);
        r.patterns.deinit(r.gpa);
        r.tile_avg.deinit(r.gpa);
        r.freeTileTex();
        r.freeSmaskCache();
        r.path.deinit(r.gpa);
        if (r.big) |b| b.destroy();
        r.edges.deinit(r.gpa);
        r.arena_state.deinit();
    }

    pub fn freeTileTex(r: *Renderer) void {
        var tit = r.tile_tex.valueIterator();
        while (tit.next()) |p| {
            p.*.deinit(r.gpa);
            r.gpa.destroy(p.*);
        }
        r.tile_tex.deinit(r.gpa);
    }

    pub fn freeSmaskCache(r: *Renderer) void {
        for (r.smask_cache[0..r.smask_cache_n]) |e| {
            if (e.clip.rc <= 1) {
                e.clip.mask.deinit(r.gpa);
                r.gpa.destroy(e.clip);
            } else {
                e.clip.rc -= 1;
            }
        }
        r.smask_cache_n = 0;
        r.smask_cache_bytes = 0;
    }

    pub fn arena(r: *Renderer) Allocator {
        return r.arena_state.allocator();
    }

    pub fn getFunction(r: *Renderer, o: Obj) ?*const function.Function {
        if (o == .ref) {
            // (marca nula antes de cargar: corta ciclos; luego `put`, porque la carga puede
            // insertar en el mapa y dejar inválidos sus punteros)
            if (r.fns.get(o.ref.num)) |v| return v;
            r.fns.put(r.gpa, o.ref.num, null) catch return null;
            const v = function.load(r.doc, r.arena(), o) catch null;
            r.fns.put(r.gpa, o.ref.num, v) catch {};
            return v;
        }
        return function.load(r.doc, r.arena(), o) catch null;
    }

    pub fn getShading(r: *Renderer, o: Obj) ?*shading.Shading {
        if (o == .ref) {
            if (r.shadings.get(o.ref.num)) |v| return v;
            r.shadings.put(r.gpa, o.ref.num, null) catch return null;
            const v = shading.load(r, o) catch |e| blk: {
                dbg("shading {d}: {s}", .{ o.ref.num, @errorName(e) });
                break :blk null;
            };
            r.shadings.put(r.gpa, o.ref.num, v) catch {};
            return v;
        }
        return shading.load(r, o) catch null;
    }

    fn deferFill(r: *Renderer, edges: *const raster.Edges, rule: raster.FillRule, rgb: [3]f32, alpha: f64, region: IRect, planes: []const [3]f64) !void {
        const p0: u32 = @intCast(r.dplanes.items.len);
        try r.dplanes.appendSlice(r.gpa, planes);
        const l0: u32 = @intCast(r.dlines.items.len);
        try r.dlines.appendSlice(r.gpa, edges.lines.items);
        try r.dfills.append(r.gpa, .{
            .l0 = l0,
            .l1 = @intCast(r.dlines.items.len),
            .minx = edges.minx,
            .miny = edges.miny,
            .maxx = edges.maxx,
            .maxy = edges.maxy,
            .rule = rule,
            .rgb = rgb,
            .alpha = @floatCast(alpha),
            .region = region,
            .p0 = p0,
            .p1 = @intCast(r.dplanes.items.len),
        });
        try r.deferredGrew();
    }

    /// Tras aplazar: si el lote ya es grande, se dibuja (en otro hilo si se puede).
    fn deferredGrew(r: *Renderer) !void {
        if (r.defer_virtual) {
            // lienzo virtual: la lista entera espera al final; si crece demasiado, se crea el
            // lienzo (flushDeferred) y se sigue por lotes
            const bytes = r.dlines.items.len * @sizeOf(raster.Line) + r.dfills.items.len * @sizeOf(DFill) + r.dplanes.items.len * @sizeOf([3]f64);
            if (bytes > (32 << 20)) try r.flushDeferred();
            return;
        }
        if (r.dlines.items.len > (1 << 22)) {
            try r.flushDeferred();
        } else if (r.dlines.items.len > (1 << 16) and !r.defer_lazy and parallel.threadCount() > 2) {
            try r.kickDeferred();
        }
    }

    fn shared(r: *const Renderer) Groups {
        return .{ .items = r.gfills.items, .lines = r.glines.items, .planes = r.gplanes.items, .traps = r.gtraps.items, .ty0 = r.gty0.items, .ty1 = r.gty1.items, .dith = r.gdith.items, .dith_rgb = r.gdith_rgb.items };
    }

    /// Copia la grabación a las compartidas (una vez por lienzo virtual).
    fn shareRec(r: *Renderer, rec: *Recording) !void {
        if (rec.ggen == r.ggen) return;
        const lb: u32 = @intCast(r.glines.items.len);
        try r.glines.appendSlice(r.gpa, rec.lines.items);
        const pb: u32 = @intCast(r.gplanes.items.len);
        try r.gplanes.appendSlice(r.gpa, rec.planes.items);
        const g0: u32 = @intCast(r.gfills.items.len);
        try r.gfills.ensureUnusedCapacity(r.gpa, rec.fills.items.len);
        for (rec.fills.items) |f| {
            if (f.inst) {
                r.gfills.appendAssumeCapacity(.{ .l0 = f.l0, .l1 = f.l1, .bb = f.bb, .inst = true, .dx = f.dx, .dy = f.dy, .p0 = pb + f.p0, .p1 = pb + f.p1 });
            } else r.gfills.appendAssumeCapacity(.{ .l0 = lb + f.l0, .l1 = lb + f.l1, .bb = f.bb, .rule = f.rule, .rgb = f.rgb, .alpha = @floatCast(f.alpha), .rbb = f.bb });
        }
        // (las tandas de trapecios se hacen antes de pintar, todas a la vez: prepTraps)
        try r.gsegs.append(r.gpa, .{ g0, @intCast(r.gfills.items.len) });
        rec.g0 = g0;
        rec.g1 = @intCast(r.gfills.items.len);
        rec.ggen = r.ggen;
    }

    /// Parte en tandas de trapecios los rellenos compartidos que aún no lo están (gsegs), en
    /// paralelo (cada tramo en sus listas; luego se juntan en gtraps y gdith, en orden).
    fn prepTraps(r: *Renderer) !void {
        const segs = r.gsegs.items;
        if (segs.len == 0) return;
        const Seg = struct {
            traps: std.ArrayList(Trap) = .empty,
            dith: std.ArrayList([4][8]u32) = .empty,
            dith_rgb: std.ArrayList([3]f32) = .empty,
        };
        const outs = try r.gpa.alloc(Seg, segs.len);
        defer r.gpa.free(outs);
        @memset(outs, .{});
        const hgpa = @import("../heap.zig").gpa;
        defer for (outs) |*o| {
            o.traps.deinit(hgpa);
            o.dith.deinit(hgpa);
            o.dith_rgb.deinit(hgpa);
        };
        const Job = struct {
            segs: []const [2]u32,
            outs: []Seg,
            items: []GFill,
            lines: []const raster.Line,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), k: usize) void {
                const o = &j.outs[k];
                runs(j.items[j.segs[k][0]..j.segs[k][1]], j.lines, .{ .traps = &o.traps, .dith = &o.dith, .dith_rgb = &o.dith_rgb }) catch j.failed.store(true, .monotonic);
            }
        };
        var job = Job{ .segs = segs, .outs = outs, .items = r.gfills.items, .lines = r.glines.items };
        parallel.forEach(segs.len, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        // (sitio para todos de una vez)
        var ntr: usize = 0;
        var ndi: usize = 0;
        for (outs) |o| {
            ntr += o.traps.items.len;
            ndi += o.dith.items.len;
        }
        try r.gtraps.ensureUnusedCapacity(r.gpa, ntr);
        try r.gdith.ensureUnusedCapacity(r.gpa, ndi);
        try r.gdith_rgb.ensureUnusedCapacity(r.gpa, ndi);
        for (segs, outs) |sg, *o| {
            const tb: u32 = @intCast(r.gtraps.items.len);
            const db: u32 = @intCast(r.gdith.items.len);
            try r.gtraps.ensureUnusedCapacity(r.gpa, o.traps.items.len);
            for (o.traps.items) |t| {
                var t2 = t;
                t2.f += db;
                r.gtraps.appendAssumeCapacity(t2);
            }
            try r.gdith.appendSlice(r.gpa, o.dith.items);
            try r.gdith_rgb.appendSlice(r.gpa, o.dith_rgb.items);
            for (r.gfills.items[sg[0]..sg[1]]) |*g| {
                if (g.c1 > g.c0) {
                    g.c0 += tb;
                    g.c1 += tb;
                }
            }
        }
        r.gsegs.clearRetainingCapacity();
        // y0 e y1 aparte, con 8 de relleno
        const nt = r.gtraps.items.len;
        r.gty0.shrinkRetainingCapacity(@min(r.gty0.items.len, nt));
        r.gty1.shrinkRetainingCapacity(@min(r.gty1.items.len, nt));
        try r.gty0.ensureTotalCapacity(r.gpa, nt + 8);
        try r.gty1.ensureTotalCapacity(r.gpa, nt + 8);
        for (r.gtraps.items[r.gty0.items.len..]) |t| {
            r.gty0.appendAssumeCapacity(t.y0);
            r.gty1.appendAssumeCapacity(t.y1);
        }
        r.gty0.appendNTimesAssumeCapacity(std.math.inf(f32), 8);
        r.gty1.appendNTimesAssumeCapacity(std.math.inf(f32), 8);
        r.gty0.shrinkRetainingCapacity(nt);
        r.gty1.shrinkRetainingCapacity(nt);
    }

    /// Tandas de rellenos lisos opacos seguidos de un tramo de gfills: cada una se pinta de una
    /// vez (trapecios con el color del de más arriba); si no se puede, cada relleno solo.
    fn runs(fills: []GFill, lines: []const raster.Line, out: TrapOut) !void {
        // (sitio de una vez: crecer de uno en uno copia los trapecios varias veces)
        try out.traps.ensureUnusedCapacity(TrapOut.gpa, 128);
        var i: usize = 0;
        while (i < fills.len) {
            if (fills[i].inst) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < fills.len and j - i < RUN_MAX and !fills[j].inst and fills[j].alpha >= 1) j += 1;
            var cc = [2]u32{ 0, 0 };
            if (j > i) {
                cc = try trapezoids(out, lines, fills[i..j]);
                if (cc[1] == cc[0] and j > i + 1) {
                    j = i + 1;
                    cc = try trapezoids(out, lines, fills[i..j]);
                }
            }
            if (j == i) j = i + 1;
            if (cc[1] == cc[0]) j = i + 1;
            var ym = -std.math.inf(f32);
            for (out.traps.items[cc[0]..cc[1]]) |*t| {
                ym = @max(ym, t.y1);
                t.ym = ym;
            }
            var rbb = [4]f32{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
            for (fills[i..j]) |g| {
                rbb[0] = @min(rbb[0], g.bb[0]);
                rbb[1] = @min(rbb[1], g.bb[1]);
                rbb[2] = @max(rbb[2], g.bb[2]);
                rbb[3] = @max(rbb[3], g.bb[3]);
            }
            for (fills[i..j], 0..) |*g, k| {
                g.c0 = if (k == 0) cc[0] else 0;
                g.c1 = if (k == 0) cc[1] else 0;
                g.run = if (k == 0) @intCast(j - i) else 1;
                g.rbb = rbb;
            }
            i = j;
        }
    }

    /// Parte una tanda de rellenos lisos opacos en trapecios, si se puede: entre dos alturas
    /// seguidas de vértices o de cortes de aristas, las aristas que la cruzan no cambian de
    /// orden, así que cada tramo entre dos de ellas es del color del relleno de más arriba que
    /// lo cubre (o de ninguno), igual en toda la franja; los tramos seguidos del mismo color se
    /// juntan, y los trapecios seguidos con las mismas aristas y color, también. Al pintar
    /// (trapsFill) cada fila es un tramo por trapecio, sin ordenar cortes, con los mismos
    /// cálculos de cada arista que bandFill: cada muestra queda del color que dejaría pintar
    /// los rellenos uno a uno. Devuelve el rango en out.traps (vacío: no se puede; se pinta
    /// como siempre); los colores van a out.dith (Trap.f, índice ahí).
    fn trapezoids(out: TrapOut, lines: []const raster.Line, fills: []const GFill) ![2]u32 {
        const MAXE = RUN_MAXE;
        const t0: u32 = @intCast(out.traps.items.len);
        const d0 = out.dith.items.len;
        const none = [2]u32{ t0, t0 };
        if (fills.len > RUN_MAX) return none;
        // aristas (f64): x arriba, y arriba, pendiente, y abajo, x mínima y máxima
        const Lx = struct {
            xa: f64,
            ya: f64,
            k: f64,
            yb: f64,
            x0: f64,
            x1: f64,
            fn of(l: raster.Line) @This() {
                const up = l.y0 < l.y1;
                const xa: f64 = if (up) l.x0 else l.x1;
                const ya: f64 = if (up) l.y0 else l.y1;
                const xb: f64 = if (up) l.x1 else l.x0;
                const yb: f64 = if (up) l.y1 else l.y0;
                return .{ .xa = xa, .ya = ya, .k = (xb - xa) / (yb - ya), .yb = yb, .x0 = @min(xa, xb), .x1 = @max(xa, xb) };
            }
            fn at(e: @This(), y: f64) f64 {
                return e.xa + (y - e.ya) * e.k;
            }
        };
        var lx: [MAXE]Lx = undefined;
        var es: [MAXE]u32 = undefined;
        var ef: [MAXE]u8 = undefined;
        var ne: usize = 0;
        // alturas: en la pila si caben (la de todos los cortes posibles son 33 KB, que en cada
        // hilo nuevo cuestan faltas de página); si no, en el montón
        var ys_buf: [1024]f32 = undefined;
        var ys: []f32 = &ys_buf;
        var ys_heap: ?[]f32 = null;
        defer if (ys_heap) |h| TrapOut.gpa.free(h);
        var ny: usize = 0;
        for (fills, 0..) |f, fi| {
            for (lines[f.l0..f.l1], f.l0..) |l, k| {
                if (l.y0 == l.y1) continue;
                if (!(std.math.isFinite(l.x0) and std.math.isFinite(l.x1) and std.math.isFinite(l.y0) and std.math.isFinite(l.y1))) return none;
                if (ne == MAXE) return none;
                es[ne] = @intCast(k);
                ef[ne] = @intCast(fi);
                lx[ne] = Lx.of(l);
                ne += 1;
                ys[ny] = l.y0;
                ys[ny + 1] = l.y1;
                ny += 2;
            }
        }
        if (ne < 2) return none;
        const ymax = 2 * ne + ne * (ne - 1) / 2;
        if (ymax > ys.len) {
            const h = try TrapOut.gpa.alloc(f32, ymax);
            @memcpy(h[0..ny], ys[0..ny]);
            ys_heap = h;
            ys = h;
        }
        // alturas donde se cortan dos aristas: ahí también cambia el orden
        for (lx[0..ne], 0..) |la, a| {
            for (lx[a + 1 .. ne]) |lb| {
                if (la.x1 < lb.x0 or lb.x1 < la.x0) continue;
                const y0 = @max(la.ya, lb.ya);
                const y1 = @min(la.yb, lb.yb);
                if (!(y1 > y0)) continue;
                const v0 = la.at(y0) - lb.at(y0);
                const v1 = la.at(y1) - lb.at(y1);
                if ((v0 < 0 and v1 > 0) or (v0 > 0 and v1 < 0)) {
                    const yc: f32 = @floatCast(y0 + (y1 - y0) * (v0 / (v0 - v1)));
                    if (yc > y0 and yc < y1) {
                        ys[ny] = yc;
                        ny += 1;
                    }
                }
            }
        }
        std.sort.pdq(f32, ys[0..ny], {}, std.sort.asc(f32));
        var nu: usize = 1;
        for (ys[1..ny]) |v| {
            if (v != ys[nu - 1]) {
                ys[nu] = v;
                nu += 1;
            }
        }
        // colores umbralizados de los rellenos
        for (fills) |f| {
            var t4: [4][4]u32 = undefined;
            ditherWords(f.rgb, &t4);
            var t8: [4][8]u32 = undefined;
            for (0..4) |yy| t8[yy] = t4[yy] ++ t4[yy];
            try out.dith.append(TrapOut.gpa, t8);
            try out.dith_rgb.append(TrapOut.gpa, f.rgb);
        }
        // trapecios de la franja anterior, aún abiertos
        var open0: usize = t0;
        for (0..nu - 1) |k| {
            const ya = ys[k];
            const yb = ys[k + 1];
            const ym = (@as(f64, ya) + yb) / 2;
            var act: [MAXE]u8 = undefined;
            var xm: [MAXE]f64 = undefined;
            var na: usize = 0;
            for (lx[0..ne], 0..) |e, q| {
                if (e.ya <= ya and e.yb >= yb) {
                    const x = e.at(ym);
                    var z = na;
                    while (z > 0 and xm[z - 1] > x) : (z -= 1) {
                        xm[z] = xm[z - 1];
                        act[z] = act[z - 1];
                    }
                    xm[z] = x;
                    act[z] = @intCast(q);
                    na += 1;
                }
            }
            // el orden no cambia en la franja (con margen: la altura de un corte va redondeada)
            for ([2]f64{ ya, yb }) |yy| {
                var prev = -std.math.inf(f64);
                for (act[0..na]) |q| {
                    const x = lx[q].at(yy);
                    if (x < prev - 1e-2) return out.undo(t0, d0);
                    prev = x;
                }
            }
            const open1 = out.traps.items.len;
            var wind = [_]i32{0} ** RUN_MAX;
            var mask: u32 = 0;
            var cur: ?u32 = null;
            var start: u32 = 0;
            for (act[0..na]) |q| {
                const ei = es[q];
                const fi = ef[q];
                const l = lines[ei];
                wind[fi] += if (l.y0 < l.y1) 1 else -1;
                const in = if (fills[fi].rule == .nonzero) wind[fi] != 0 else (wind[fi] & 1) != 0;
                const bit = @as(u32, 1) << @intCast(fi);
                mask = if (in) mask | bit else mask & ~bit;
                const top: ?u32 = if (mask != 0) 31 - @as(u32, @clz(mask)) else null;
                if (top == cur) continue;
                // cambia el color de lo que sigue: se cierra el tramo anterior
                if (cur) |cf| try out.add(open0, open1, lines, start, ei, @intCast(d0 + cf), ya, yb);
                cur = top;
                start = ei;
            }
            // abiertos: los que acaban en yb (van al final, en orden)
            var o = open0;
            while (o < out.traps.items.len and out.traps.items[o].y1 != yb) : (o += 1) {}
            open0 = o;
        }
        return .{ t0, @intCast(out.traps.items.len) };
    }

    /// Vacía la lista de rellenos aplazados (las aristas de grabaciones copiadas ahí dejan de valer).
    fn clearDeferred(r: *Renderer) void {
        r.dfills.clearRetainingCapacity();
        r.dlines.clearRetainingCapacity();
        r.dplanes.clearRetainingCapacity();
        r.dgen +%= 1;
        if (r.defer_clip) |cl| {
            r.defer_clip = null;
            cl.rc -= 1;
            if (cl.rc == 0) {
                cl.mask.deinit(r.gpa);
                r.gpa.destroy(cl);
            }
        }
    }

    /// Dibuja los rellenos aplazados (los pendientes en otro hilo y luego los de ahora), por
    /// bandas de filas en paralelo.
    pub fn flushDeferred(r: *Renderer) !void {
        try r.waitDeferred();
        const dst = r.defer_dst orelse return;
        r.canvasReady(dst);
        if (r.defer_virtual) {
            // algo necesita el lienzo de muestras: se crea ahora (páginas nuevas del sistema, ya
            // a cero; o el de una banda anterior, ya borrado) y se sigue como siempre
            r.defer_virtual = false;
            if (dst.data.len == 0) {
                dst.data = try @import("../heap.zig").page.alloc(u8, dst.r.area() * 4);
                if (!@import("../heap.zig").pageFreshZero()) Ctx.parallelZero(dst.data);
            }
        }
        if (r.dfills.items.len == 0) {
            if (r.defer_lazy) {
                r.defer_lazy = false;
                r.defer_dst = null;
            }
            r.clearDeferred();
            return;
        }
        defer r.clearDeferred();
        const t0 = tnow();
        defer profAdd(4, tnow() - t0);
        if (r.defer_lazy) {
            // (los rellenos de este modo nunca llevan semiplanos ni van en otro hilo)
            r.defer_lazy = false;
            r.defer_dst = null;
            const cm: ?*const Mask = if (r.defer_clip) |cl| cl.mask else null;
            return flushFloat(dst, r.dfills.items, r.dlines.items, cm);
        }
        try r.prepTraps();
        try drawDeferred(r.gpa, dst, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared());
    }

    /// Espera al lote de rellenos aplazados que se dibuja en otro hilo (véase kickDeferred).
    pub fn waitDeferred(r: *Renderer) !void {
        const t = r.dthread orelse return;
        t.join();
        r.dthread = null;
        r.dfills2.clearRetainingCapacity();
        r.dlines2.clearRetainingCapacity();
        r.dplanes2.clearRetainingCapacity();
        if (r.dfailed.load(.monotonic)) {
            r.dfailed.store(false, .monotonic);
            return error.OutOfMemory;
        }
    }

    /// Lote grande de rellenos aplazados: se dibuja en otro hilo (con el resto de núcleos)
    /// mientras este sigue interpretando y aplazando en el otro búfer. Solo un lote a la vez y
    /// siempre en orden: el siguiente espera a que acabe este, y flushDeferred también.
    fn kickDeferred(r: *Renderer) !void {
        const dst = r.defer_dst orelse return;
        r.canvasReady(dst);
        try r.waitDeferred();
        std.mem.swap(std.ArrayList(DFill), &r.dfills, &r.dfills2);
        std.mem.swap(std.ArrayList(raster.Line), &r.dlines, &r.dlines2);
        std.mem.swap(std.ArrayList([3]f64), &r.dplanes, &r.dplanes2);
        r.dgen +%= 1;
        const Bg = struct {
            fn run(rr: *Renderer, d: *Pixmap) void {
                // (sin grupos: solo los hay con el lienzo virtual, que nunca pinta en otro hilo)
                drawDeferred(@import("../heap.zig").gpa, d, rr.dfills2.items, rr.dlines2.items, rr.dplanes2.items, .{}) catch rr.dfailed.store(true, .monotonic);
            }
        };
        r.dthread = std.Thread.spawn(.{ .stack_size = parallel.STACK }, Bg.run, .{ r, dst }) catch {
            // sin hilo: aquí mismo
            Bg.run(r, dst);
            return r.waitDeferredSync();
        };
    }

    fn waitDeferredSync(r: *Renderer) !void {
        r.dfills2.clearRetainingCapacity();
        r.dlines2.clearRetainingCapacity();
        r.dplanes2.clearRetainingCapacity();
        if (r.dfailed.load(.monotonic)) {
            r.dfailed.store(false, .monotonic);
            return error.OutOfMemory;
        }
    }

    fn drawDeferred(gpa: Allocator, dst: *Pixmap, fills_in: []const DFill, lines: []raster.Line, planes: []const [3]f64, gr: Groups) !void {
        if (fills_in.len == 0) return;
        const fills = fills_in;
        const Rng = struct {
            /// filas [a, b) que toca un relleno
            fn rows(f: DFill) [2]f32 {
                const reg = f.region;
                return .{ @max(@as(f32, @floatFromInt(reg.y0)), f.miny), @min(@as(f32, @floatFromInt(reg.y1)), f.maxy + 1) };
            }
            /// filas enteras [a, b) relativas a y0 (dentro de [0, h))
            fn irows(f: DFill, y0: i32, h: usize) [2]usize {
                const ab = rows(f);
                if (!(ab[1] > ab[0])) return .{ 1, 0 };
                const fy0: f32 = @floatFromInt(y0);
                const top: f32 = @floatFromInt(h - 1);
                const a: usize = @intFromFloat(std.math.clamp(@floor(ab[0] - fy0), 0, top));
                const b: usize = @intFromFloat(std.math.clamp(@floor(ab[1] - fy0), 0, top));
                return .{ a, b };
            }
        };
        // bandas solo sobre las filas que toca el lote
        var ya: f32 = std.math.inf(f32);
        var yb: f32 = -std.math.inf(f32);
        for (fills) |f| {
            const ab = Rng.rows(f);
            if (!(ab[1] > ab[0])) continue;
            ya = @min(ya, ab[0]);
            yb = @max(yb, ab[1]);
        }
        if (!(yb > ya)) return;
        const fy0: f32 = @floatFromInt(dst.r.y0);
        const fy1: f32 = @floatFromInt(dst.r.y1);
        const y0: i32 = @intFromFloat(std.math.clamp(@floor(ya), fy0, fy1));
        const y1: i32 = @intFromFloat(std.math.clamp(@ceil(yb), @as(f32, @floatFromInt(y0)), fy1));
        if (y1 <= y0) return;
        const h: usize = @intCast(y1 - y0);
        // Bandas de trabajo parecido (los rellenos de un lote suelen amontonarse en pocas
        // filas): coste estimado de cada fila = suma de los anchos que la cruzan (más un fijo).
        const want = parallel.threadCount() * 4;
        const rowc = try gpa.alloc(f64, h + 1);
        defer gpa.free(rowc);
        @memset(rowc, 0);
        for (fills) |f| {
            const ir = Rng.irows(f, y0, h);
            if (ir[0] > ir[1]) continue;
            const wd = std.math.clamp(@as(f64, f.maxx) - @as(f64, f.minx), 0, @as(f64, @floatFromInt(f.region.w()))) + 16;
            rowc[ir[0]] += wd;
            rowc[ir[1] + 1] -= wd;
        }
        var total: f64 = 0;
        for (rowc[0..h]) |*v| {
            total += v.*;
            v.* = total; // coste de la fila
        }
        var sum_all: f64 = 0;
        for (rowc[0..h]) |v| sum_all += v;
        // límites de banda (en filas relativas) y banda de cada fila
        const bnd = try gpa.alloc(u32, want + 1);
        defer gpa.free(bnd);
        const band_of = try gpa.alloc(u32, h);
        defer gpa.free(band_of);
        var nb: usize = 0;
        {
            const target = sum_all / @as(f64, @floatFromInt(want));
            bnd[0] = 0;
            var acc: f64 = 0;
            var start: usize = 0;
            for (0..h) |yy| {
                acc += rowc[yy];
                band_of[yy] = @intCast(nb);
                const last = yy + 1 == h;
                if (last or (acc >= target * @as(f64, @floatFromInt(nb + 1)) and yy + 1 - start >= 4 and nb + 1 < want)) {
                    nb += 1;
                    bnd[nb] = @intCast(yy + 1);
                    start = yy + 1;
                }
            }
        }
        // rellenos de cada banda (en su orden), para no recorrerlos todos en cada una
        const cnt = try gpa.alloc(u32, nb + 1);
        defer gpa.free(cnt);
        @memset(cnt, 0);
        for (fills) |f| {
            const ir = Rng.irows(f, y0, h);
            if (ir[0] > ir[1]) continue;
            for (band_of[ir[0]]..band_of[ir[1]] + 1) |b| cnt[b + 1] += 1;
        }
        for (0..nb) |b| cnt[b + 1] += cnt[b];
        const idx = try gpa.alloc(u32, cnt[nb]);
        defer gpa.free(idx);
        {
            const pos = try gpa.alloc(u32, nb);
            defer gpa.free(pos);
            @memcpy(pos, cnt[0..nb]);
            for (fills, 0..) |f, fi| {
                const ir = Rng.irows(f, y0, h);
                if (ir[0] > ir[1]) continue;
                for (band_of[ir[0]]..band_of[ir[1]] + 1) |b| {
                    idx[pos[b]] = @intCast(fi);
                    pos[b] += 1;
                }
            }
        }
        const Job = struct {
            dst: *Pixmap,
            fills: []const DFill,
            lines: []raster.Line,
            planes: []const [3]f64,
            gr: Groups,
            cnt: []const u32,
            idx: []const u32,
            y0: i32,
            bnd: []const u32,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), bi: usize) void {
                const band = IRect{ .x0 = j.dst.r.x0, .y0 = j.y0 + @as(i32, @intCast(j.bnd[bi])), .x1 = j.dst.r.x1, .y1 = j.y0 + @as(i32, @intCast(j.bnd[bi + 1])) };
                var stack: std.ArrayList([3]f64) = .empty;
                defer stack.deinit(@import("../heap.zig").gpa);
                for (j.idx[j.cnt[bi]..j.cnt[bi + 1]]) |fi| {
                    const f = &j.fills[fi];
                    const reg = f.region.intersect(band);
                    if (reg.isEmpty()) continue;
                    drawOne(j.dst, f, j.lines, j.planes, j.gr, reg, &stack) catch j.failed.store(true, .monotonic);
                }
            }
        };
        var job = Job{ .dst = dst, .fills = fills, .lines = lines, .planes = planes, .gr = gr, .cnt = cnt, .idx = idx, .y0 = y0, .bnd = bnd };
        parallel.forEach(nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Relleno liso ya desplazado listo para pintar: aristas (compartidas) más su
    /// desplazamiento, caja ya desplazada y semiplanos de recorte.
    const FillDesc = struct {
        lines: []const raster.Line,
        dx: f32 = 0,
        dy: f32 = 0,
        minx: f32,
        miny: f32,
        maxx: f32,
        maxy: f32,
        rule: raster.FillRule,
        rgb: [3]f32,
        alpha: f32,
        planes: []const [3]f64,

        fn ofDFill(f: *const DFill, lines: []const raster.Line, planes: []const [3]f64) FillDesc {
            return .{ .lines = lines[f.l0..f.l1], .dx = f.dx, .dy = f.dy, .minx = f.minx, .miny = f.miny, .maxx = f.maxx, .maxy = f.maxy, .rule = f.rule, .rgb = f.rgb, .alpha = f.alpha, .planes = planes[f.p0..f.p1] };
        }
    };

    const MAX_BAND_STEPS: usize = 1_000_000;
    const MAX_BAND_LEAVES: usize = 65_536;
    const MAX_BAND_PLANES: usize = 131_072;
    const MAX_REC_WEIGHT: u64 = 16_000_000;

    /// Pinta un relleno aplazado (o la copia de grabación que es) en `dst`, solo dentro de `reg`.
    /// `stack`: memoria de trabajo para los semiplanos de las copias anidadas.
    fn drawOne(dst: *Pixmap, f: *const DFill, lines: []const raster.Line, planes: []const [3]f64, gr: Groups, reg: IRect, stack: *std.ArrayList([3]f64)) !void {
        var budget: usize = MAX_BAND_STEPS;
        return drawOneX(1, dst, f, lines, planes, gr, reg, 0, 0, 0, stack, &budget);
    }

    fn drawOneX(comptime HX: comptime_int, dst: *Pixmap, f: *const DFill, lines: []const raster.Line, planes: []const [3]f64, gr: Groups, reg: IRect, sx: f32, sy: f32, si: u2, stack: *std.ArrayList([3]f64), budget: *usize) !void {
        if (budget.* == 0) return;
        const hgpa = @import("../heap.zig").gpa;
        stack.clearRetainingCapacity();
        if (sx != 0 or sy != 0) {
            for (planes[f.p0..f.p1]) |q0| {
                try stack.append(hgpa, .{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, sx) - q0[1] * @as(f64, sy) });
            }
        } else if (f.inst) {
            try stack.appendSlice(hgpa, planes[f.p0..f.p1]);
        }
        if (f.inst) {
            return drawItemsX(HX, dst, gr, f.l0, f.l1, f.dx + sx, f.dy + sy, si, stack, 0, reg, budget);
        }
        budget.* -= 1;
        const pl: []const [3]f64 = if (sx != 0 or sy != 0) stack.items else planes[f.p0..f.p1];
        const d = FillDesc{
            .lines = lines[f.l0..f.l1],
            .dx = f.dx + sx,
            .dy = f.dy + sy,
            .minx = f.minx + sx,
            .miny = f.miny + sy,
            .maxx = f.maxx + sx,
            .maxy = f.maxy + sy,
            .rule = f.rule,
            .rgb = f.rgb,
            .alpha = f.alpha,
            .planes = pl,
        };
        if (bandFillX(HX, dst, &d, reg, si)) return;
        try drawDFillX(HX, dst, &d, reg);
    }

    /// Pinta los elementos gr.items[g0..g1] de una grabación compartida desplazados (dx, dy), con
    /// los semiplanos stack[lvl..] (ya desplazados) como recorte: lo mismo que haría
    /// replayDeferred con cada relleno (los que quedan fuera de algún semiplano no se pintan; a
    /// cada uno solo le llegan los que cortan su caja), anidando las copias de dentro.
    fn drawItemsX(comptime HX: comptime_int, dst: *Pixmap, gr: Groups, g0: u32, g1: u32, dx: f32, dy: f32, si: u2, stack: *std.ArrayList([3]f64), lvl: usize, reg: IRect, budget: *usize) error{OutOfMemory}!void {
        const hgpa = @import("../heap.zig").gpa;
        const ry0: f32 = @floatFromInt(reg.y0);
        const ry1: f32 = @floatFromInt(reg.y1);
        const rx0: f32 = @floatFromInt(reg.x0);
        const rx1: f32 = @floatFromInt(reg.x1);
        const top = stack.items.len;
        defer stack.shrinkRetainingCapacity(top);
        var gi = g0;
        items: while (gi < g1) {
            if (budget.* == 0) return;
            budget.* -= 1;
            const it = &gr.items[gi];
            // tanda en trapecios: de una vez, con la caja de toda ella
            const run = it.c1 > it.c0 and dst.dither;
            gi += if (run) it.run else 1;
            const bx = if (run) it.rbb else it.bb;
            const minx = bx[0] + dx;
            const miny = bx[1] + dy;
            const maxx = bx[2] + dx;
            const maxy = bx[3] + dy;
            // (filas [miny, maxy + 1) como los rellenos aplazados; columnas con margen)
            if (!(maxy + 1 > ry0 and miny < ry1 and maxx + 1 > rx0 and minx - 1 < rx1)) continue;
            stack.shrinkRetainingCapacity(top);
            // semiplanos que cortan la caja; si alguno la deja fuera entera, no se pinta
            const has_planes = (lvl < top) or (it.inst and it.p1 > it.p0);
            if (has_planes) {
                const cs = [4][2]f64{ .{ minx, miny }, .{ maxx, miny }, .{ minx, maxy }, .{ maxx, maxy } };
                const Cut = struct {
                    fn count(q: [3]f64, pts: [4][2]f64) u32 {
                        var nin: u32 = 0;
                        for (pts) |pt| {
                            if (q[0] * pt[0] + q[1] * pt[1] + q[2] >= 1e-6) nin += 1;
                        }
                        return nin;
                    }
                };
                for (lvl..top) |k| {
                    const q = stack.items[k];
                    const nin = Cut.count(q, cs);
                    if (nin == 0) continue :items;
                    if (nin < 4) try stack.append(hgpa, q);
                }
                if (it.inst) {
                    // los semiplanos propios de la copia, llevados al sitio de esta repetición
                    for (gr.planes[it.p0..it.p1]) |q0| {
                        const q = [3]f64{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, dx) - q0[1] * @as(f64, dy) };
                        const nin = Cut.count(q, cs);
                        if (nin == 0) continue :items;
                        if (nin < 4) try stack.append(hgpa, q);
                    }
                }
            }
            if (it.inst) {
                try drawItemsX(HX, dst, gr, it.l0, it.l1, dx + it.dx, dy + it.dy, si, stack, top, reg, budget);
                continue;
            }
            if (run) {
                trapsFillX(HX, dst, gr, it, dx, dy, si, stack.items[top..], reg);
                continue;
            }
            const d = FillDesc{ .lines = gr.lines[it.l0..it.l1], .dx = dx, .dy = dy, .minx = minx, .miny = miny, .maxx = maxx, .maxy = maxy, .rule = it.rule, .rgb = it.rgb, .alpha = it.alpha, .planes = stack.items[top..] };
            if (bandFillX(HX, dst, &d, reg, si)) continue;
            try drawDFillX(HX, dst, &d, reg);
        }
    }

    inline fn writeDitherSpan(row: [*]u32, off: usize, n: usize, ph: usize, drow: *const [8]u32) void {
        std.debug.assert(n > 0);
        const dw = row[off..][0..n];
        switch (n) {
            1 => dw[0] = drow[ph],
            2 => dw[0..2].* = drow[ph..][0..2].*,
            3 => {
                dw[0..2].* = drow[ph..][0..2].*;
                dw[2] = drow[ph + 2];
            },
            4 => dw[0..4].* = drow[ph..][0..4].*,
            else => {
                const vs: [4]u32 = drow[ph..][0..4].*;
                if (n >= 16) {
                    const pat: @Vector(16, u32) = @shuffle(u32, @as(@Vector(4, u32), vs), undefined, @Vector(16, i32){ 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3 });
                    var q: usize = 0;
                    while (q + 16 < n) : (q += 16) dw[q..][0..16].* = pat;
                    const ve: [4]u32 = drow[(ph + n) & 3 ..][0..4].*;
                    dw[n - 16 ..][0..16].* = @shuffle(u32, @as(@Vector(4, u32), ve), undefined, @Vector(16, i32){ 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3 });
                } else {
                    var q: usize = 0;
                    while (q + 4 < n) : (q += 4) dw[q..][0..4].* = vs;
                    dw[n - 4 ..][0..4].* = drow[(ph + n) & 3 ..][0..4].*;
                }
            },
        }
    }

    inline fn writeDitherSpan16(row: [*]u32, off: usize, n: usize, ph: usize, drow: *const [32]u32) void {
        std.debug.assert(n > 0);
        const dw = row[off..][0..n];
        if (n >= 16) {
            const pat: [16]u32 = drow[ph..][0..16].*;
            var q: usize = 0;
            while (q + 16 < n) : (q += 16) dw[q..][0..16].* = pat;
            dw[n - 16 ..][0..16].* = drow[(ph + n) & 15 ..][0..16].*;
        } else {
            @memcpy(dw, drow[ph..][0..n]);
        }
    }

    /// bandFill para un relleno partido en trapecios (trapezoids), desplazado (dx, dy): cada
    /// fila de cada trapecio es un tramo entre sus dos aristas, sin ordenar cortes.
    fn trapsFillX(comptime HX: comptime_int, pix: *Pixmap, gr: Groups, it: *const GFill, dx: f32, dy: f32, si: u2, planes: []const [3]f64, reg_in: IRect) void {
        trapsFillImpl(HX, false, pix, &.{}, pix.r, gr, it, dx, dy, si, planes, reg_in);
    }

    fn trapsFillIdx(comptime HX: comptime_int, idx_buf: []u16, idx_r: IRect, gr: Groups, it: *const GFill, dx: f32, dy: f32, planes: []const [3]f64, reg_in: IRect) void {
        trapsFillImpl(HX, true, null, idx_buf, idx_r, gr, it, dx, dy, 0, planes, reg_in);
    }

    fn trapsFillImpl(comptime HX: comptime_int, comptime idx_mode: bool, pix_opt: ?*Pixmap, idx_buf: []u16, idx_r: IRect, gr: Groups, it: *const GFill, dx: f32, dy: f32, si: u2, planes: []const [3]f64, reg_in: IRect) void {
        const bb = it.rbb;
        if (!(bb[2] >= bb[0]) or !(bb[3] >= bb[1])) return;
        const dst_r = if (idx_mode) idx_r else pix_opt.?.r;
        const fhx: f32 = @floatFromInt(HX);
        const reg_u = IRect{ .x0 = reg_in.x0 * HX, .y0 = reg_in.y0, .x1 = reg_in.x1 * HX, .y1 = reg_in.y1 };
        const reg = IRect.fromRect(.{ .x0 = (bb[0] + dx) * fhx, .y0 = bb[1] + dy, .x1 = (bb[2] + dx) * fhx, .y1 = bb[3] + dy }).intersect(reg_u).intersect(dst_r);
        if (reg.isEmpty()) return;
        const fw: f32 = @floatFromInt(reg.w());
        const rx0: f32 = @floatFromInt(reg.x0);
        const pw: usize = @intCast(dst_r.w());
        // recorte de los semiplanos de cada fila de la zona, una vez (PlaneSink.rowRange)
        const MAXR = 64;
        const N = 8;
        var plo: [MAXR + N]i32 = undefined;
        var phi: [MAXR + N]i32 = undefined;
        const pre = planes.len > 0 and reg.h() <= MAXR;
        if (pre) {
            planeRowsX(HX, planes, reg.y0, reg.y1, plo[0..MAXR], phi[0..MAXR]);
            const rh: usize = @intCast(reg.h());
            @memset(plo[rh..], 0);
            @memset(phi[rh..], 0);
        }
        const fry0: f32 = @floatFromInt(reg.y0);
        const fry1: f32 = @floatFromInt(reg.y1);
        // los de arriba de la zona, de una vez (búsqueda binaria por el y1 mayor hasta cada uno)
        const ts = gr.traps[it.c0..it.c1];
        var lo: usize = 0;
        if (ts.len > 8 and (ts[0].ym + dy) + 1 < fry0) {
            var hi: usize = ts.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if ((ts[mid].ym + dy) + 1 < fry0) lo = mid + 1 else hi = mid;
            }
        }
        // filas de 8 trapecios a la vez: con el centro en [y0, y1) (desplazados como los
        // extremos de las aristas); ceil(t - 0.5) en f32 es exacto aquí (|t| < 2^22: restar
        // 0,5 no redondea). Van por y0 creciente: el primero que empieza bajo la zona acaba.
        const VT = @Vector(8, f32);
        const VTI = @Vector(8, i32);
        const c0: usize = it.c0;
        var gi: usize = lo;
        grupos: while (gi < ts.len) : (gi += 8) {
            const ty0: VT = gr.ty0.ptr[c0 + gi ..][0..8].*;
            const ty1: VT = gr.ty1.ptr[c0 + gi ..][0..8].*;
            const a0 = ty0 + @as(VT, @splat(dy));
            const a1 = ty1 + @as(VT, @splat(dy));
            const lim = @as(VT, @splat(-4e6));
            const lsup = @as(VT, @splat(4e6));
            const y0v = @max(@as(VTI, @intFromFloat(@ceil(@min(@max(a0, lim), lsup) - @as(VT, @splat(0.5))))), @as(VTI, @splat(reg.y0)));
            const y1v = @min(@as(VTI, @intFromFloat(@ceil(@min(@max(a1, lim), lsup) - @as(VT, @splat(0.5))))), @as(VTI, @splat(reg.y1)));
            const dentro = std.simd.iota(u32, 8) < @as(@Vector(8, u32), @splat(@intCast(ts.len - gi)));
            const fin = dentro & (a0 - @as(VT, @splat(1)) > @as(VT, @splat(fry1)));
            const nfin: u8 = @bitCast(fin);
            const hasta: u8 = if (nfin != 0) (@as(u8, 1) << @intCast(@ctz(nfin))) -% 1 else 0xff;
            var tb: u8 = @as(u8, @bitCast(dentro & (y1v > y0v))) & hasta;
            const y0a: [8]i32 = y0v;
            const y1a: [8]i32 = y1v;
            while (tb != 0) {
                const kt: usize = @ctz(tb);
                tb &= tb - 1;
                const t = &ts[gi + kt];
                const y0 = y0a[kt];
                const y1 = y1a[kt];
                if (idx_mode and t.f >= gr.dith_rgb.len) continue;
                const cidx: u16 = if (idx_mode) @intCast(t.f + 1) else 0;
                const use256 = comptime (!idx_mode and HX == 4);
                const has256 = use256 and t.f < gr.dith256.len;
                const dt = if (!idx_mode) &gr.dith[t.f] else undefined;
                // Camino escalar rápido para trapecios muy bajos (1-2 filas: caso común en celdas pequeñas)
                if (y1 - y0 <= 2) {
                    var yr = y0;
                    while (yr < y1) : (yr += 1) {
                        const cy: f32 = @as(f32, @floatFromInt(yr)) + 0.5;
                        const le = if (cy >= t.ls + dy) t.l[1] else t.l[0];
                        const re = if (cy >= t.rs + dy) t.r[1] else t.r[0];
                        const xl = ((le.x0 + dx) + (cy - (le.y0 + dy)) * le.k) * fhx;
                        const xr = ((re.x0 + dx) + (cy - (re.y0 + dy)) * re.k) * fhx;
                        var a = reg.x0 + @as(i32, @intFromFloat(@min(@max(@ceil(xl - 0.5) - rx0, 0), fw)));
                        var b = reg.x0 + @as(i32, @intFromFloat(@min(@max(@ceil(xr - 0.5) - rx0, 0), fw)));
                        if (pre) {
                            const k0: usize = @intCast(yr - reg.y0);
                            a = @max(a, plo[k0]);
                            b = @min(b, phi[k0]);
                        } else if (planes.len > 0) {
                            const rr = planeRowRangeX(HX, planes, yr);
                            a = @max(a, rr[0]);
                            b = @min(b, rr[1]);
                        }
                        if (b <= a) continue;
                        if (idx_mode) {
                            const irow = idx_buf[@as(usize, @intCast(yr - dst_r.y0)) * pw ..][0..pw];
                            @memset(irow[@intCast(a - dst_r.x0)..@intCast(b - dst_r.x0)], cidx);
                        } else {
                            const pix = pix_opt.?;
                            const row: [*]u32 = @ptrCast(@alignCast(pix.data.ptr + @as(usize, @intCast(yr - dst_r.y0)) * pw * 4));
                            if (has256) {
                                const ph16: usize = @intCast(a & 15);
                                writeDitherSpan16(row, @intCast(a - dst_r.x0), @intCast(b - a), ph16, &gr.dith256[t.f][si][@as(usize, @intCast(yr & 3))]);
                            } else {
                                const ph: usize = @intCast(a & 3);
                                const drow = &dt[@as(usize, @intCast(yr & 3))];
                                writeDitherSpan(row, @intCast(a - dst_r.x0), @intCast(b - a), ph, drow);
                            }
                        }
                    }
                    continue;
                }
                // filas de 8 en 8: la arista de cada cadena (la última que ya vale) y los extremos
                // de cada fila a la vez (las mismas cuentas que fila a fila)
                const VF = @Vector(N, f32);
                const VI = @Vector(N, i32);
                const sp = struct {
                    inline fn f(v: f32) VF {
                        return @splat(v);
                    }
                }.f;
                const lX0 = sp((t.l[0].x0 + dx) * fhx);
                const lX1 = sp((t.l[1].x0 + dx) * fhx);
                const lY0 = sp(t.l[0].y0 + dy);
                const lY1 = sp(t.l[1].y0 + dy);
                const lK0 = sp(t.l[0].k * fhx);
                const lK1 = sp(t.l[1].k * fhx);
                const rX0 = sp((t.r[0].x0 + dx) * fhx);
                const rX1 = sp((t.r[1].x0 + dx) * fhx);
                const rY0 = sp(t.r[0].y0 + dy);
                const rY1 = sp(t.r[1].y0 + dy);
                const rK0 = sp(t.r[0].k * fhx);
                const rK1 = sp(t.r[1].k * fhx);
                var y = y0;
                while (y < y1) : (y += N) {
                    const cy = sp(@floatFromInt(y)) + std.simd.iota(f32, N) + sp(0.5);
                    const ml = cy >= sp(t.ls + dy);
                    const mr = cy >= sp(t.rs + dy);
                    const lX = @select(f32, ml, lX1, lX0);
                    const lY = @select(f32, ml, lY1, lY0);
                    const lK = @select(f32, ml, lK1, lK0);
                    const rX = @select(f32, mr, rX1, rX0);
                    const rY = @select(f32, mr, rY1, rY0);
                    const rK = @select(f32, mr, rK1, rK0);
                    const xl = lX + (cy - lY) * lK;
                    const xr = rX + (cy - rY) * rK;
                    const ia: VI = @intFromFloat(@min(@max(@ceil(xl - sp(0.5)) - sp(rx0), sp(0)), sp(fw)));
                    const ib: VI = @intFromFloat(@min(@max(@ceil(xr - sp(0.5)) - sp(rx0), sp(0)), sp(fw)));
                    var av = ia + @as(VI, @splat(reg.x0));
                    var bv = ib + @as(VI, @splat(reg.x0));
                    if (pre) {
                        const k0: usize = @intCast(y - reg.y0);
                        av = @max(av, @as(VI, plo[k0..][0..N].*));
                        bv = @min(bv, @as(VI, phi[k0..][0..N].*));
                    }
                    const aa: [N]i32 = av;
                    const ba: [N]i32 = bv;
                    // solo las filas con algo (con el recorte ya puesto, si lo está)
                    const en = std.simd.iota(i32, N) < @as(VI, @splat(y1 - y));
                    const lleno = if (planes.len > 0 and !pre) en else en & (bv > av);
                    var bits: u8 = @bitCast(lleno);
                    while (bits != 0) {
                        const kk: usize = @ctz(bits);
                        bits &= bits - 1;
                        var a = aa[kk];
                        var b = ba[kk];
                        const yr = y + @as(i32, @intCast(kk));
                        if (planes.len > 0 and !pre) {
                            const rr = planeRowRangeX(HX, planes, yr);
                            a = @max(a, rr[0]);
                            b = @min(b, rr[1]);
                        }
                        if (b <= a) continue;
                        if (idx_mode) {
                            const irow = idx_buf[@as(usize, @intCast(yr - dst_r.y0)) * pw ..][0..pw];
                            @memset(irow[@intCast(a - dst_r.x0)..@intCast(b - dst_r.x0)], cidx);
                        } else {
                            const pix = pix_opt.?;
                            const row: [*]u32 = @ptrCast(@alignCast(pix.data.ptr + @as(usize, @intCast(yr - dst_r.y0)) * pw * 4));
                            if (has256) {
                                const ph16: usize = @intCast(a & 15);
                                writeDitherSpan16(row, @intCast(a - dst_r.x0), @intCast(b - a), ph16, &gr.dith256[t.f][si][@as(usize, @intCast(yr & 3))]);
                            } else {
                                const ph: usize = @intCast(a & 3);
                                const drow = &dt[@as(usize, @intCast(yr & 3))];
                                writeDitherSpan(row, @intCast(a - dst_r.x0), @intCast(b - a), ph, drow);
                            }
                        }
                    }
                }
            }
            if (nfin != 0) break :grupos;
        }
    }

    fn planeRowRangeX(comptime HX: comptime_int, planes: []const [3]f64, y: i32) [2]i32 {
        const fhx: f64 = @floatFromInt(HX);
        const yc = @as(f64, @floatFromInt(y)) + 0.5;
        var lo: f64 = -1e9;
        var hi: f64 = 1e9;
        for (planes) |q| {
            const v = q[1] * yc + q[2];
            if (@abs(q[0]) <= 1e-12 * @abs(q[1])) {
                if (v < 0) return .{ 0, 0 };
                continue;
            }
            const t = (-v / q[0]) * fhx;
            if (q[0] > 0) lo = @max(lo, @ceil(t - 0.5)) else hi = @min(hi, @floor(t - 0.5) + 1);
        }
        lo = std.math.clamp(lo, -1e9, 1e9);
        hi = std.math.clamp(hi, -1e9, 1e9);
        if (!(hi > lo)) return .{ 0, 0 };
        return .{ @intFromFloat(lo), @intFromFloat(hi) };
    }

    /// PlaneSink.rowRange de las filas [y0, y1) (como mucho 64), de 8 en 8 (las mismas cuentas)
    fn planeRowsX(comptime HX: comptime_int, planes: []const [3]f64, y0: i32, y1: i32, olo: *[64]i32, ohi: *[64]i32) void {
        const N = 8;
        const V = @Vector(N, f64);
        const fhx: V = @splat(@floatFromInt(HX));
        var y = y0;
        while (y < y1) : (y += N) {
            const yc = @as(V, @splat(@as(f64, @floatFromInt(y)))) + std.simd.iota(f64, N) + @as(V, @splat(0.5));
            var lo: V = @splat(-1e9);
            var hi: V = @splat(1e9);
            var vacia: @Vector(N, bool) = @splat(false);
            for (planes) |q| {
                const v = @as(V, @splat(q[1])) * yc + @as(V, @splat(q[2]));
                if (@abs(q[0]) <= 1e-12 * @abs(q[1])) {
                    vacia = vacia | (v < @as(V, @splat(0)));
                    continue;
                }
                const t = (-v / @as(V, @splat(q[0]))) * fhx;
                if (q[0] > 0) lo = @max(lo, @ceil(t - @as(V, @splat(0.5)))) else hi = @min(hi, @floor(t - @as(V, @splat(0.5))) + @as(V, @splat(1)));
            }
            const lim_lo: V = @splat(-1e9);
            const lim_hi: V = @splat(1e9);
            lo = @min(@max(lo, lim_lo), lim_hi);
            hi = @min(@max(hi, lim_lo), lim_hi);
            vacia = vacia | !(hi > lo);
            const z: V = @splat(0);
            const li: @Vector(N, i32) = @intFromFloat(@select(f64, vacia, z, lo));
            const hj: @Vector(N, i32) = @intFromFloat(@select(f64, vacia, z, hi));
            const la: [N]i32 = li;
            const ha: [N]i32 = hj;
            const n: usize = @intCast(@min(N, y1 - y));
            const k0: usize = @intCast(y - y0);
            for (0..n) |k| {
                olo[k0 + k] = la[k];
                ohi[k0 + k] = ha[k];
            }
        }
    }

    /// Colores umbralizados de `rgb` en palabras RGBA (como FillSink.ditherTable).
    fn ditherWords(rgb: [3]f32, tb: *[4][4]u32) void {
        const V = @Vector(4, f32);
        const c255 = [3]f32{ rgb[0] * 255, rgb[1] * 255, rgb[2] * 255 };
        for (0..4) |yy| {
            var tv: V = undefined;
            inline for (0..4) |xx| tv[xx] = (@as(f32, @floatFromInt(canvas.BAYER4[yy][xx])) + 0.5) * (1.0 / 16.0);
            var ch: [3]@Vector(4, u8) = undefined;
            inline for (0..3) |q| ch[q] = @intFromFloat(@min(@as(V, @splat(255)), @as(V, @splat(c255[q])) + tv));
            inline for (0..4) |xx| tb[yy][xx] = @bitCast([4]u8{ ch[0][xx], ch[1][xx], ch[2][xx], 255 });
        }
    }

    /// Tabla de umbralizado de 256 niveles (4 pasadas verticales × 4 filas × 16 columnas por píxel
    /// en `HX=4`): los 256 subpíxeles cubren exactamente los umbrales (0.5..255.5)/256 sin sesgo de 1/16.
    fn ditherWords256Pass(rgb: [3]f32, si: u2, tb: *[4][32]u32) void {
        const c255 = [3]f32{ rgb[0] * 255.0, rgb[1] * 255.0, rgb[2] * 255.0 };
        for (0..4) |yy| {
            for (0..16) |xx| {
                const lvl: u32 = @as(u32, canvas.BAYER4[yy][xx & 3]) * 16 + @as(u32, canvas.BAYER4[si][xx >> 2]);
                const thr: f32 = (@as(f32, @floatFromInt(lvl)) + 0.5) * (1.0 / 256.0);
                const w: u32 = @bitCast([4]u8{
                    @intFromFloat(std.math.clamp(c255[0] + thr, 0.0, 255.0)),
                    @intFromFloat(std.math.clamp(c255[1] + thr, 0.0, 255.0)),
                    @intFromFloat(std.math.clamp(c255[2] + thr, 0.0, 255.0)),
                    255,
                });
                tb[yy][xx] = w;
                tb[yy][xx + 16] = w;
            }
        }
    }

    /// Pinta el relleno `d` en `dst`, solo dentro de `reg` (las copias repetidas trasladan aquí
    /// sus aristas compartidas, en una copia local).
    fn drawDFillX(comptime HX: comptime_int, dst: *Pixmap, d: *const FillDesc, reg_in: IRect) !void {
        const hgpa = @import("../heap.zig").gpa;
        const fhx: f32 = @floatFromInt(HX);
        const reg = IRect{ .x0 = reg_in.x0 * HX, .y0 = reg_in.y0, .x1 = reg_in.x1 * HX, .y1 = reg_in.y1 };
        var e = raster.Edges{ .minx = d.minx * fhx, .miny = d.miny, .maxx = d.maxx * fhx, .maxy = d.maxy };
        const src = d.lines;
        var tmp: [256]raster.Line = undefined;
        var owned: []raster.Line = &.{};
        defer if (owned.len > 0) hgpa.free(owned);
        if (HX != 1 or d.dx != 0 or d.dy != 0) {
            const t = if (src.len <= tmp.len) tmp[0..src.len] else blk: {
                owned = try hgpa.alloc(raster.Line, src.len);
                break :blk owned;
            };
            for (t, src) |*o, ln| o.* = .{ .x0 = (ln.x0 + d.dx) * fhx, .y0 = ln.y0 + d.dy, .x1 = (ln.x1 + d.dx) * fhx, .y1 = ln.y1 + d.dy };
            e.lines = .{ .items = t, .capacity = t.len };
        } else e.lines = .{ .items = @constCast(src), .capacity = src.len };
        var sink = canvas.FillSink{ .dst = dst, .paint = .{ .solid = d.rgb }, .alpha = d.alpha, .clip = null, .smask = null, .blend = .normal };
        const tb = if (dst.dither) canvas.FillSink.ditherTable(d.rgb) else undefined;
        if (dst.dither) sink.dith = &tb;
        if (d.planes.len > 0) {
            var ptmp: [32][3]f64 = undefined;
            var powned: [][3]f64 = &.{};
            defer if (powned.len > 0) hgpa.free(powned);
            const pls: []const [3]f64 = if (HX == 1) d.planes else blk: {
                const dst_p = if (d.planes.len <= ptmp.len) ptmp[0..d.planes.len] else p: {
                    powned = try hgpa.alloc([3]f64, d.planes.len);
                    break :p powned;
                };
                const inv_hx: f64 = 1.0 / @as(f64, @floatFromInt(HX));
                for (dst_p, d.planes) |*o, q| o.* = .{ q[0] * inv_hx, q[1], q[2] };
                break :blk dst_p;
            };
            const ps = PlaneSink{ .inner = &sink, .planes = pls };
            try raster.fill(hgpa, &e, d.rule, .center, reg, &ps);
        } else try raster.fill(hgpa, &e, d.rule, .center, reg, &sink);
    }

    /// drawDFill para un relleno opaco de pocas aristas sobre un lienzo de muestras con umbral
    /// ordenado: los mismos cálculos que raster.fill (.center) con FillSink y PlaneSink, pero
    /// sin sus comprobaciones por tramo (el rango de los semiplanos se calcula una vez por fila
    /// y los colores umbralizados, una vez por relleno). false: no aplica.
    fn bandFillX(comptime HX: comptime_int, pix: *Pixmap, d: *const FillDesc, reg_in: IRect, si: u2) bool {
        return bandFillImpl(HX, false, pix, &.{}, pix.r, 0, d, reg_in, si);
    }

    fn bandFillIdx(comptime HX: comptime_int, idx_buf: []u16, idx_r: IRect, color_idx: u16, d: *const FillDesc, reg_in: IRect) bool {
        return bandFillImpl(HX, true, null, idx_buf, idx_r, color_idx, d, reg_in, 0);
    }

    fn bandFillImpl(comptime HX: comptime_int, comptime idx_mode: bool, pix_opt: ?*Pixmap, idx_buf: []u16, idx_r: IRect, color_idx: u16, d: *const FillDesc, reg_in: IRect, si: u2) bool {
        const MAXE = 256;
        const src = d.lines;
        if (!(d.alpha >= 1) or src.len > MAXE or (!idx_mode and !pix_opt.?.dither)) return false;
        if (!(d.maxx >= d.minx) or !(d.maxy >= d.miny)) return true;
        const dst_r = if (idx_mode) idx_r else pix_opt.?.r;
        const fhx: f32 = @floatFromInt(HX);
        const reg_u = IRect{ .x0 = reg_in.x0 * HX, .y0 = reg_in.y0, .x1 = reg_in.x1 * HX, .y1 = reg_in.y1 };
        const reg = IRect.fromRect(.{ .x0 = d.minx * fhx, .y0 = d.miny, .x1 = d.maxx * fhx, .y1 = d.maxy }).intersect(reg_u).intersect(dst_r);
        if (reg.isEmpty()) return true;
        // aristas no horizontales que cruzan algún centro de fila de la zona, por y mínima
        const Ed = struct { ymin: f32, ymax: f32, x0: f32, dxdy: f32, dir: i32 };
        var es: [MAXE]Ed = undefined;
        var n: usize = 0;
        const ylo = @as(f32, @floatFromInt(reg.y0)) + 0.5;
        const yhi = @as(f32, @floatFromInt(reg.y1 - 1)) + 0.5;
        for (src) |sl| {
            const l = raster.Line{ .x0 = (sl.x0 + d.dx) * fhx, .y0 = sl.y0 + d.dy, .x1 = (sl.x1 + d.dx) * fhx, .y1 = sl.y1 + d.dy };
            if (l.y0 == l.y1) continue;
            const up = l.y0 < l.y1;
            const ya = if (up) l.y0 else l.y1;
            const yb = if (up) l.y1 else l.y0;
            if (yb <= ylo or ya > yhi) continue;
            const xa = if (up) l.x0 else l.x1;
            const xb = if (up) l.x1 else l.x0;
            const e = Ed{ .ymin = ya, .ymax = yb, .x0 = xa, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 };
            var z = n;
            while (z > 0 and es[z - 1].ymin > e.ymin) : (z -= 1) es[z] = es[z - 1];
            es[z] = e;
            n += 1;
        }
        if (n < 2) return true;
        // colores ya umbralizados (256 niveles en HX=4, 16 niveles en HX=1/2)
        var tb: [4][4]u32 = undefined;
        var tb16: [4][32]u32 = undefined;
        if (!idx_mode) {
            if (HX == 4) ditherWords256Pass(d.rgb, si, &tb16) else ditherWords(d.rgb, &tb);
        }
        // aristas activas, en el orden de x de la fila anterior (casi siempre sigue valiendo:
        // la ordenación por inserción de cada fila es casi lineal)
        const X = struct { x: f32, d: i32, e: u8 };
        var xs: [MAXE]X = undefined;
        var nx: usize = 0;
        const fw: f32 = @floatFromInt(reg.w());
        const rx0: f32 = @floatFromInt(reg.x0);
        const pw: usize = @intCast(dst_r.w());
        var next: usize = 0;
        var y = reg.y0;
        while (y < reg.y1) : (y += 1) {
            const cy = @as(f32, @floatFromInt(y)) + 0.5;
            // quitar las que acaban y poner al día la x de las demás (sin cambiar su orden)
            var m: usize = 0;
            for (xs[0..nx]) |v| {
                const e = es[v.e];
                if (e.ymax <= cy) continue;
                xs[m] = .{ .x = e.x0 + (cy - e.ymin) * e.dxdy, .d = v.d, .e = v.e };
                m += 1;
            }
            nx = m;
            while (next < n and es[next].ymin <= cy) : (next += 1) {
                const e = es[next];
                if (e.ymax <= cy) continue;
                xs[nx] = .{ .x = e.x0 + (cy - e.ymin) * e.dxdy, .d = e.dir, .e = @intCast(next) };
                nx += 1;
            }
            {
                var q: usize = 1;
                while (q < nx) : (q += 1) {
                    const v = xs[q];
                    var z = q;
                    while (z > 0 and xs[z - 1].x > v.x) : (z -= 1) xs[z] = xs[z - 1];
                    xs[z] = v;
                }
            }
            if (nx < 2) {
                if (nx == 0 and next >= n) break;
                continue;
            }
            // recorte de los semiplanos en esta fila (PlaneSink.rowRange)
            var lo: i32 = dst_r.x0;
            var hi: i32 = dst_r.x1;
            if (d.planes.len > 0) {
                const rr = planeRowRangeX(HX, d.planes, y);
                lo = @max(lo, rr[0]);
                hi = @min(hi, rr[1]);
                if (hi <= lo) continue;
            }
            const words: []align(1) u32 = if (!idx_mode) std.mem.bytesAsSlice(u32, pix_opt.?.data[@as(usize, @intCast(y - dst_r.y0)) * pw * 4 ..][0 .. pw * 4]) else &.{};
            const trow = &tb[@as(usize, @intCast(y & 3))];
            const trow16 = &tb16[@as(usize, @intCast(y & 3))];
            var wind: i32 = 0;
            for (xs[0 .. nx - 1], 0..) |c, i| {
                wind += c.d;
                const inside = if (d.rule == .nonzero) wind != 0 else (wind & 1) != 0;
                if (!inside) continue;
                const ia: i32 = @intFromFloat(@min(@max(@ceil(c.x - 0.5) - rx0, 0), fw));
                const ib: i32 = @intFromFloat(@min(@max(@ceil(xs[i + 1].x - 0.5) - rx0, 0), fw));
                if (ib <= ia) continue;
                const a = @max(reg.x0 + ia, lo);
                const b = @min(reg.x0 + ib, hi);
                if (b <= a) continue;
                if (idx_mode) {
                    const irow = idx_buf[@as(usize, @intCast(y - dst_r.y0)) * pw ..][0..pw];
                    @memset(irow[@intCast(a - dst_r.x0)..@intCast(b - dst_r.x0)], color_idx);
                } else if (HX == 4) {
                    const row_ptr: [*]u32 = @ptrCast(@alignCast(pix_opt.?.data.ptr + @as(usize, @intCast(y - dst_r.y0)) * pw * 4));
                    writeDitherSpan16(row_ptr, @intCast(a - dst_r.x0), @intCast(b - a), @intCast(a & 15), trow16);
                } else {
                    var vs: [4]u32 = undefined;
                    inline for (0..4) |q| vs[q] = trow[@as(usize, @intCast((a + @as(i32, q)) & 3))];
                    const dw = words[@intCast(a - dst_r.x0)..@intCast(b - dst_r.x0)];
                    var t: usize = 0;
                    while (t + 4 <= dw.len) : (t += 4) dw[t..][0..4].* = vs;
                    while (t < dw.len) : (t += 1) dw[t] = vs[t & 3];
                }
            }
        }
        return true;
    }

    /// Lienzo de muestras virtual (`vr`, origen 0,0; SS_K×SS_K muestras por píxel): los rellenos
    /// aplazados se pintan por bandas de filas, cada una en un búfer del hilo que cabe en caché,
    /// y cada banda se reduce directamente a sus filas de `small`. Igual que pintarlos en el
    /// lienzo entero y reducirlo, sin ese lienzo (16 veces la zona) ni su ancho de banda.
    fn drawReduce(gpa: Allocator, vr: IRect, fills: []const DFill, lines: []const raster.Line, planes: []const [3]f64, gr: Groups, out: RedOut) !void {
        const S = SS_K;
        // filas de muestras por banda (múltiplo de S): 4000 muestras de ancho son 512 KB
        const BH = 32;
        const H: usize = @intCast(vr.h());
        const W: usize = @intCast(vr.w());
        const nb = (H + BH - 1) / BH;
        if (nb == 0 or W == 0) return;
        const Rng = struct {
            /// bandas [a, b] que puede tocar un relleno
            fn bands(f: *const DFill, vr_: IRect, nb_: usize) ?[2]usize {
                const reg = f.region.intersect(vr_);
                if (reg.isEmpty()) return null;
                const a = @max(@as(f32, @floatFromInt(reg.y0)), f.miny);
                const b = @min(@as(f32, @floatFromInt(reg.y1)), f.maxy + 1);
                if (!(b > a)) return null;
                const fy0: f32 = @floatFromInt(vr_.y0);
                const top: f32 = @floatFromInt(nb_ * BH - 1);
                const ia: usize = @intFromFloat(std.math.clamp(@floor(a - fy0), 0, top));
                const ib: usize = @intFromFloat(std.math.clamp(@floor(b - fy0), 0, top));
                return .{ ia / BH, ib / BH };
            }
        };
        // rellenos de cada banda (en su orden)
        const cnt = try gpa.alloc(u32, nb + 1);
        defer gpa.free(cnt);
        @memset(cnt, 0);
        for (fills) |*f| {
            const ab = Rng.bands(f, vr, nb) orelse continue;
            for (ab[0]..ab[1] + 1) |b| cnt[b + 1] += 1;
        }
        for (0..nb) |b| cnt[b + 1] += cnt[b];
        const idx = try gpa.alloc(u32, cnt[nb]);
        defer gpa.free(idx);
        {
            const pos = try gpa.alloc(u32, nb);
            defer gpa.free(pos);
            @memcpy(pos, cnt[0..nb]);
            for (fills, 0..) |*f, fi| {
                const ab = Rng.bands(f, vr, nb) orelse continue;
                for (ab[0]..ab[1] + 1) |b| {
                    idx[pos[b]] = @intCast(fi);
                    pos[b] += 1;
                }
            }
        }
        // memoria de cada hilo: búfer de banda (se crea al primer uso) y pila de semiplanos
        const nt = parallel.threadCount();
        const bufs = try gpa.alloc([]u8, nt);
        defer gpa.free(bufs);
        @memset(bufs, &.{});
        const stacks = try gpa.alloc(std.ArrayList([3]f64), nt);
        defer gpa.free(stacks);
        @memset(stacks, .empty);
        defer {
            const hgpa = @import("../heap.zig").gpa;
            for (bufs) |b| if (b.len > 0) hgpa.free(b);
            for (stacks) |*st| st.deinit(hgpa);
        }
        const Job = struct {
            vr: IRect,
            w: usize,
            fills: []const DFill,
            lines: []const raster.Line,
            planes: []const [3]f64,
            gr: Groups,
            cnt: []const u32,
            idx: []const u32,
            bufs: [][]u8,
            stacks: []std.ArrayList([3]f64),
            out: RedOut,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), wk: usize, bi: usize) void {
                const y0 = j.vr.y0 + @as(i32, @intCast(bi * BH));
                const band = IRect{ .x0 = j.vr.x0, .y0 = y0, .x1 = j.vr.x1, .y1 = @min(j.vr.y1, y0 + BH) };
                const bw: usize = @intCast(band.w());
                if (j.bufs[wk].len == 0) j.bufs[wk] = @import("../heap.zig").gpa.alloc(u8, bw * BH * 4) catch {
                    j.failed.store(true, .monotonic);
                    return;
                };
                var pix = Pixmap{ .r = band, .data = j.bufs[wk][0 .. band.area() * 4], .dither = true };
                @memset(pix.data, 0);
                for (j.idx[j.cnt[bi]..j.cnt[bi + 1]]) |fi| {
                    const f = &j.fills[fi];
                    const reg = f.region.intersect(band);
                    if (reg.isEmpty()) continue;
                    drawOne(&pix, f, j.lines, j.planes, j.gr, reg, &j.stacks[wk]) catch j.failed.store(true, .monotonic);
                }
                // reducción SxS (premultiplicada), como en fillTilingSS
                const rows: usize = @intCast(@divExact(band.h(), S));
                const py0: usize = @intCast(@divExact(band.y0 - j.vr.y0, S));
                for (0..rows) |ry| j.out.putReduced(py0 + ry, j.w, pix.data[ry * S * bw * 4 ..], bw * 4);
            }
        };
        var job = Job{ .vr = vr, .w = W / S, .fills = fills, .lines = lines, .planes = planes, .gr = gr, .cnt = cnt, .idx = idx, .bufs = bufs, .stacks = stacks, .out = out };
        parallel.forEachWorker(nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Acumula `4` filas de muestras (con `4 * HX` muestras horizontales por píxel) sobre `acc_row`.
    fn accumReducedX(comptime HX: comptime_int, src: []const u8, stride: usize, w: usize, acc_row: []u32) void {
        if (HX == 4) {
            const m32a = comptime blk: {
                var m: [32]i32 = undefined;
                for (0..32) |i| m[i] = @intCast(i);
                break :blk m;
            };
            const m32b = comptime blk: {
                var m: [32]i32 = undefined;
                for (0..32) |i| m[i] = @intCast(i + 32);
                break :blk m;
            };
            const m16a = comptime blk: {
                var m: [16]i32 = undefined;
                for (0..16) |i| m[i] = @intCast(i);
                break :blk m;
            };
            const m16b = comptime blk: {
                var m: [16]i32 = undefined;
                for (0..16) |i| m[i] = @intCast(i + 16);
                break :blk m;
            };
            const m8a = comptime blk: {
                var m: [8]i32 = undefined;
                for (0..8) |i| m[i] = @intCast(i);
                break :blk m;
            };
            const m8b = comptime blk: {
                var m: [8]i32 = undefined;
                for (0..8) |i| m[i] = @intCast(i + 8);
                break :blk m;
            };
            for (0..w) |k| {
                var v: @Vector(64, u16) = @splat(0);
                inline for (0..4) |ry| {
                    const s: @Vector(64, u8) = src[ry * stride + k * 64 ..][0..64].*;
                    v += @as(@Vector(64, u16), s);
                }
                const v32 = @shuffle(u16, v, undefined, m32a) + @shuffle(u16, v, undefined, m32b);
                const v16 = @shuffle(u16, v32, undefined, m16a) + @shuffle(u16, v32, undefined, m16b);
                const v8 = @shuffle(u16, v16, undefined, m8a) + @shuffle(u16, v16, undefined, m8b);
                const v4 = @shuffle(u16, v8, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(u16, v8, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
                const cur: @Vector(4, u32) = acc_row[k * 4 ..][0..4].*;
                acc_row[k * 4 ..][0..4].* = cur + @as(@Vector(4, u32), v4);
            }
        } else if (HX == 2) {
            const m16a = comptime blk: {
                var m: [16]i32 = undefined;
                for (0..16) |i| m[i] = @intCast(i);
                break :blk m;
            };
            const m16b = comptime blk: {
                var m: [16]i32 = undefined;
                for (0..16) |i| m[i] = @intCast(i + 16);
                break :blk m;
            };
            const m8a = comptime blk: {
                var m: [8]i32 = undefined;
                for (0..8) |i| m[i] = @intCast(i);
                break :blk m;
            };
            const m8b = comptime blk: {
                var m: [8]i32 = undefined;
                for (0..8) |i| m[i] = @intCast(i + 8);
                break :blk m;
            };
            for (0..w) |k| {
                var v: @Vector(32, u16) = @splat(0);
                inline for (0..4) |ry| {
                    const s: @Vector(32, u8) = src[ry * stride + k * 32 ..][0..32].*;
                    v += @as(@Vector(32, u16), s);
                }
                const v16 = @shuffle(u16, v, undefined, m16a) + @shuffle(u16, v, undefined, m16b);
                const v8 = @shuffle(u16, v16, undefined, m8a) + @shuffle(u16, v16, undefined, m8b);
                const v4 = @shuffle(u16, v8, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(u16, v8, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
                const cur: @Vector(4, u32) = acc_row[k * 4 ..][0..4].*;
                acc_row[k * 4 ..][0..4].* = cur + @as(@Vector(4, u32), v4);
            }
        } else {
            for (0..w) |k| {
                var v: @Vector(16, u16) = @splat(0);
                inline for (0..4) |ry| {
                    const s: @Vector(16, u8) = src[ry * stride + k * 16 ..][0..16].*;
                    v += @as(@Vector(16, u16), s);
                }
                const v8 = @shuffle(u16, v, undefined, @Vector(8, i32){ 0, 1, 2, 3, 4, 5, 6, 7 }) + @shuffle(u16, v, undefined, @Vector(8, i32){ 8, 9, 10, 11, 12, 13, 14, 15 });
                const v4 = @shuffle(u16, v8, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(u16, v8, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
                const cur: @Vector(4, u32) = acc_row[k * 4 ..][0..4].*;
                acc_row[k * 4 ..][0..4].* = cur + @as(@Vector(4, u32), v4);
            }
        }
    }

    const BandLeaf = struct {
        idx: u32,
        dx: f32,
        dy: f32,
        p0: u32,
        p1: u32,
        reg: IRect,
        kind: enum(u8) { trap, gfill, dfill },
    };

    /// Recolecta una vez por banda las hojas visibles de un árbol de instancias (con margen
    /// ±0.5 muestras para que sirva para todos los desplazamientos subpíxel en orden exacto).
    /// Devuelve false si supera las cotas por banda (entonces se pinta en streaming con O(profundidad)).
    fn collectItems(leaves: *std.ArrayList(BandLeaf), lplanes: *std.ArrayList([3]f64), gr: Groups, g0: u32, g1: u32, dx: f32, dy: f32, stack: *std.ArrayList([3]f64), lvl: usize, reg: IRect, pad_reg: IRect, budget: *usize) error{OutOfMemory}!bool {
        const hgpa = @import("../heap.zig").gpa;
        const ry0: f32 = @floatFromInt(pad_reg.y0);
        const ry1: f32 = @floatFromInt(pad_reg.y1);
        const rx0: f32 = @floatFromInt(pad_reg.x0);
        const rx1: f32 = @floatFromInt(pad_reg.x1);
        const top = stack.items.len;
        defer stack.shrinkRetainingCapacity(top);
        var gi = g0;
        items: while (gi < g1) {
            if (budget.* == 0 or leaves.items.len >= MAX_BAND_LEAVES or lplanes.items.len >= MAX_BAND_PLANES) return false;
            budget.* -= 1;
            const it_idx = gi;
            const it = &gr.items[gi];
            const run = it.c1 > it.c0;
            gi += if (run) it.run else 1;
            const bx = if (run) it.rbb else it.bb;
            const minx = bx[0] + dx;
            const miny = bx[1] + dy;
            const maxx = bx[2] + dx;
            const maxy = bx[3] + dy;
            if (!(maxy + 1 > ry0 and miny < ry1 and maxx + 1 > rx0 and minx - 1 < rx1)) continue;
            stack.shrinkRetainingCapacity(top);
            const has_planes = (lvl < top) or (it.inst and it.p1 > it.p0);
            if (has_planes) {
                const cs = [4][2]f64{ .{ minx, miny }, .{ maxx, miny }, .{ minx, maxy }, .{ maxx, maxy } };
                const Cut = struct {
                    fn classify(q: [3]f64, pts: [4][2]f64) enum { out, cut, inside } {
                        const pad = 0.5 * (@abs(q[0]) + @abs(q[1])) + 1e-5;
                        var any_in = false;
                        var all_in = true;
                        for (pts) |pt| {
                            const v = q[0] * pt[0] + q[1] * pt[1] + q[2];
                            if (v >= -pad) any_in = true;
                            if (v < pad) all_in = false;
                        }
                        if (!any_in) return .out;
                        if (all_in) return .inside;
                        return .cut;
                    }
                };
                for (lvl..top) |k| {
                    const q = stack.items[k];
                    switch (Cut.classify(q, cs)) {
                        .out => continue :items,
                        .inside => {},
                        .cut => try stack.append(hgpa, q),
                    }
                }
                if (it.inst) {
                    for (gr.planes[it.p0..it.p1]) |q0| {
                        const q = [3]f64{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, dx) - q0[1] * @as(f64, dy) };
                        switch (Cut.classify(q, cs)) {
                            .out => continue :items,
                            .inside => {},
                            .cut => try stack.append(hgpa, q),
                        }
                    }
                }
            }
            if (it.inst) {
                if (!try collectItems(leaves, lplanes, gr, it.l0, it.l1, dx + it.dx, dy + it.dy, stack, top, reg, pad_reg, budget)) return false;
                continue;
            }
            const lp0: u32 = @intCast(lplanes.items.len);
            if (stack.items.len > top) {
                if (lplanes.items.len + (stack.items.len - top) > MAX_BAND_PLANES) return false;
                try lplanes.appendSlice(hgpa, stack.items[top..]);
            }
            try leaves.append(hgpa, .{
                .idx = it_idx,
                .dx = dx,
                .dy = dy,
                .p0 = lp0,
                .p1 = @intCast(lplanes.items.len),
                .reg = reg,
                .kind = if (run) .trap else .gfill,
            });
        }
        return true;
    }

    /// Acumula `4` filas de índices de paleta (`u16`, 16 muestras horizontales por píxel) sobre
    /// `acc_row` en coma flotante exacta sin error de tramado ni cuantización intermedia.
    fn accumReducedIdx4(src: []const u16, stride: usize, w: usize, pal: []const @Vector(4, f32), acc_row: [][4]f32) void {
        const V16 = @Vector(16, u16);
        const VF = @Vector(4, f32);
        const v16f: VF = @splat(16.0);
        for (0..w) |k| {
            var sum: VF = acc_row[k];
            inline for (0..4) |ry| {
                const row_ptr = src[ry * stride + k * 16 ..][0..16];
                const v: V16 = row_ptr.*;
                const first = v[0];
                if (@reduce(.And, v == @as(V16, @splat(first)))) {
                    if (first != 0) sum += pal[first] * v16f;
                } else {
                    inline for (0..16) |q| sum += pal[row_ptr[q]];
                }
            }
            acc_row[k] = sum;
        }
    }

    inline fn palColorVec(rgb: [3]f32) @Vector(4, f32) {
        const r: f32 = if (std.math.isFinite(rgb[0])) std.math.clamp(rgb[0], 0.0, 1.0) * 255.0 else 0.0;
        const g: f32 = if (std.math.isFinite(rgb[1])) std.math.clamp(rgb[1], 0.0, 1.0) * 255.0 else 0.0;
        const b: f32 = if (std.math.isFinite(rgb[2])) std.math.clamp(rgb[2], 0.0, 1.0) * 255.0 else 0.0;
        return .{ r, g, b, 255.0 };
    }

    /// Como drawReduce, pero evalúa todos los desplazamientos subpíxel en una sola pasada por
    /// bandas (reutilizando la escena grabada, los trapecios, el índice por banda y la lista
    /// aplanada de hojas por banda; con HX=4/2 funde las pasadas horizontales).
    fn drawReduceMulti(comptime HX: comptime_int, gpa: Allocator, vr: IRect, fills: []const DFill, lines: []const raster.Line, planes: []const [3]f64, gr: Groups, shifts: []const [2]f32, out: RedOut) !void {
        const S = SS_K;
        const BH = 32 / HX;
        const H: usize = @intCast(vr.h());
        const W: usize = @intCast(vr.w());
        const nb = (H + BH - 1) / BH;
        if (nb == 0 or W == 0 or shifts.len == 0) return;
        std.debug.assert(HX * shifts.len <= 64);
        const Rng = struct {
            /// bandas [a, b] que puede tocar un relleno con desplazamiento |sy| < 0.5
            fn bands(f: *const DFill, vr_: IRect, nb_: usize) ?[2]usize {
                const reg = f.region.intersect(vr_);
                if (reg.isEmpty()) return null;
                const a = @max(@as(f32, @floatFromInt(reg.y0)), f.miny - 1);
                const b = @min(@as(f32, @floatFromInt(reg.y1)), f.maxy + 2);
                if (!(b > a)) return null;
                const fy0: f32 = @floatFromInt(vr_.y0);
                const top: f32 = @floatFromInt(nb_ * BH - 1);
                const ia: usize = @intFromFloat(std.math.clamp(@floor(a - fy0), 0, top));
                const ib: usize = @intFromFloat(std.math.clamp(@floor(b - fy0), 0, top));
                return .{ ia / BH, ib / BH };
            }
        };
        const cnt = try gpa.alloc(u32, nb + 1);
        defer gpa.free(cnt);
        @memset(cnt, 0);
        for (fills) |*f| {
            const ab = Rng.bands(f, vr, nb) orelse continue;
            for (ab[0]..ab[1] + 1) |b| cnt[b + 1] += 1;
        }
        for (0..nb) |b| cnt[b + 1] += cnt[b];
        const idx = try gpa.alloc(u32, cnt[nb]);
        defer gpa.free(idx);
        {
            const pos = try gpa.alloc(u32, nb);
            defer gpa.free(pos);
            @memcpy(pos, cnt[0..nb]);
            for (fills, 0..) |*f, fi| {
                const ab = Rng.bands(f, vr, nb) orelse continue;
                for (ab[0]..ab[1] + 1) |b| {
                    idx[pos[b]] = @intCast(fi);
                    pos[b] += 1;
                }
            }
        }
        const nt = parallel.threadCount();
        const bufs = try gpa.alloc([]u8, nt);
        defer gpa.free(bufs);
        @memset(bufs, &.{});
        const accs = try gpa.alloc([]u32, nt);
        defer gpa.free(accs);
        @memset(accs, &.{});
        const ibufs = try gpa.alloc([]u16, nt);
        defer gpa.free(ibufs);
        @memset(ibufs, &.{});
        const faccs = try gpa.alloc([][4]f32, nt);
        defer gpa.free(faccs);
        @memset(faccs, &.{});
        const stacks = try gpa.alloc(std.ArrayList([3]f64), nt);
        defer gpa.free(stacks);
        @memset(stacks, .empty);
        const leaf_lists = try gpa.alloc(std.ArrayList(BandLeaf), nt);
        defer gpa.free(leaf_lists);
        @memset(leaf_lists, .empty);
        const plane_lists = try gpa.alloc(std.ArrayList([3]f64), nt);
        defer gpa.free(plane_lists);
        @memset(plane_lists, .empty);
        const pal_bufs = try gpa.alloc(std.ArrayList(@Vector(4, f32)), nt);
        defer gpa.free(pal_bufs);
        @memset(pal_bufs, .empty);
        const leaf_cidxs = try gpa.alloc(std.ArrayList(u16), nt);
        defer gpa.free(leaf_cidxs);
        @memset(leaf_cidxs, .empty);
        defer {
            const hgpa = @import("../heap.zig").gpa;
            for (bufs) |b| if (b.len > 0) hgpa.free(b);
            for (accs) |a| if (a.len > 0) hgpa.free(a);
            for (ibufs) |b| if (b.len > 0) hgpa.free(b);
            for (faccs) |a| if (a.len > 0) hgpa.free(a);
            for (stacks) |*st| st.deinit(hgpa);
            for (leaf_lists) |*ll| ll.deinit(hgpa);
            for (plane_lists) |*pl| pl.deinit(hgpa);
            for (pal_bufs) |*pb| pb.deinit(hgpa);
            for (leaf_cidxs) |*lc| lc.deinit(hgpa);
        }
        var base_pal: []@Vector(4, f32) = &.{};
        defer if (base_pal.len > 0) gpa.free(base_pal);
        if (HX == 4 and gr.dith_rgb.len <= 60_000) {
            if (gpa.alloc(@Vector(4, f32), 1 + gr.dith_rgb.len)) |bp| {
                bp[0] = .{ 0, 0, 0, 0 };
                for (gr.dith_rgb, 0..) |rgb, di| bp[1 + di] = palColorVec(rgb);
                base_pal = bp;
            } else |_| {}
        }
        const Job = struct {
            vr: IRect,
            w: usize,
            fills: []const DFill,
            lines: []const raster.Line,
            planes: []const [3]f64,
            gr: Groups,
            shifts: []const [2]f32,
            cnt: []const u32,
            idx: []const u32,
            bufs: [][]u8,
            accs: [][]u32,
            ibufs: [][]u16,
            faccs: [][][4]f32,
            base_pal: []const @Vector(4, f32),
            stacks: []std.ArrayList([3]f64),
            leaf_lists: []std.ArrayList(BandLeaf),
            plane_lists: []std.ArrayList([3]f64),
            pal_bufs: []std.ArrayList(@Vector(4, f32)),
            leaf_cidxs: []std.ArrayList(u16),
            out: RedOut,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), wk: usize, bi: usize) void {
                const hgpa = @import("../heap.zig").gpa;
                const y0 = j.vr.y0 + @as(i32, @intCast(bi * BH));
                const band = IRect{ .x0 = j.vr.x0, .y0 = y0, .x1 = j.vr.x1, .y1 = @min(j.vr.y1, y0 + BH) };
                const band_u = IRect{ .x0 = band.x0 * HX, .y0 = band.y0, .x1 = band.x1 * HX, .y1 = band.y1 };
                const bw_u: usize = @intCast(band_u.w());
                const rows: usize = @intCast(@divExact(band.h(), S));
                // Con varios desplazamientos, aplanar las hojas de la banda una sola vez evita
                // recorrer el árbol de instancias y recortar cajas en cada pasada.
                var use_flat = j.shifts.len > 1;
                if (use_flat) {
                    const leaves = &j.leaf_lists[wk];
                    const lplanes = &j.plane_lists[wk];
                    const stack = &j.stacks[wk];
                    leaves.clearRetainingCapacity();
                    lplanes.clearRetainingCapacity();
                    const pad_reg = IRect{ .x0 = band.x0 - 1, .y0 = band.y0 - 1, .x1 = band.x1 + 1, .y1 = band.y1 + 1 };
                    var col_budget: usize = MAX_BAND_STEPS;
                    for (j.idx[j.cnt[bi]..j.cnt[bi + 1]]) |fi| {
                        const f = &j.fills[fi];
                        const reg = f.region.intersect(band);
                        if (reg.isEmpty()) continue;
                        if (f.inst) {
                            stack.clearRetainingCapacity();
                            stack.appendSlice(hgpa, j.planes[f.p0..f.p1]) catch {
                                j.failed.store(true, .monotonic);
                                return;
                            };
                            const ok = collectItems(leaves, lplanes, j.gr, f.l0, f.l1, f.dx, f.dy, stack, 0, reg, pad_reg, &col_budget) catch {
                                j.failed.store(true, .monotonic);
                                return;
                            };
                            if (!ok) {
                                use_flat = false;
                                break;
                            }
                        } else {
                            if (leaves.items.len >= MAX_BAND_LEAVES or lplanes.items.len + (f.p1 - f.p0) > MAX_BAND_PLANES) {
                                use_flat = false;
                                break;
                            }
                            const lp0: u32 = @intCast(lplanes.items.len);
                            if (f.p1 > f.p0) lplanes.appendSlice(hgpa, j.planes[f.p0..f.p1]) catch {
                                j.failed.store(true, .monotonic);
                                return;
                            };
                            leaves.append(hgpa, .{
                                .idx = fi,
                                .dx = f.dx,
                                .dy = f.dy,
                                .p0 = lp0,
                                .p1 = @intCast(lplanes.items.len),
                                .reg = reg,
                                .kind = .dfill,
                            }) catch {
                                j.failed.store(true, .monotonic);
                                return;
                            };
                        }
                    }
                    if (!use_flat) {
                        leaves.clearRetainingCapacity();
                        lplanes.clearRetainingCapacity();
                    }
                }
                // Camino exacto sin tramado por paleta de índices u16 (HX=4, todas las hojas opacas
                // de color sólido): mitad de ancho de banda y acumulación f32 sin ruido de cuantización.
                if (comptime HX == 4) idx_path: {
                    if (!use_flat or j.base_pal.len == 0) break :idx_path;
                    const leaves = &j.leaf_lists[wk];
                    var has_extra = false;
                    var extra_cnt: usize = 0;
                    for (leaves.items) |*lf| {
                        switch (lf.kind) {
                            .trap => {},
                            .gfill => {
                                const it = &j.gr.items[lf.idx];
                                if (!(it.alpha >= 1.0) or (it.l1 - it.l0) > 256) break :idx_path;
                                has_extra = true;
                                extra_cnt += 1;
                            },
                            .dfill => {
                                const f = &j.fills[lf.idx];
                                if (!(f.alpha >= 1.0) or (f.l1 - f.l0) > 256) break :idx_path;
                                has_extra = true;
                                extra_cnt += 1;
                            },
                        }
                    }
                    if (j.base_pal.len + extra_cnt > 65535) break :idx_path;
                    var band_pal: []const @Vector(4, f32) = j.base_pal;
                    const lcidxs = &j.leaf_cidxs[wk];
                    if (has_extra) {
                        const pbuf_w = &j.pal_bufs[wk];
                        pbuf_w.clearRetainingCapacity();
                        lcidxs.clearRetainingCapacity();
                        pbuf_w.appendSlice(hgpa, j.base_pal) catch {
                            j.failed.store(true, .monotonic);
                            return;
                        };
                        lcidxs.resize(hgpa, leaves.items.len) catch {
                            j.failed.store(true, .monotonic);
                            return;
                        };
                        for (leaves.items, 0..) |*lf, li| {
                            switch (lf.kind) {
                                .trap => lcidxs.items[li] = 0,
                                .gfill => {
                                    lcidxs.items[li] = @intCast(pbuf_w.items.len);
                                    pbuf_w.append(hgpa, palColorVec(j.gr.items[lf.idx].rgb)) catch {
                                        j.failed.store(true, .monotonic);
                                        return;
                                    };
                                },
                                .dfill => {
                                    lcidxs.items[li] = @intCast(pbuf_w.items.len);
                                    pbuf_w.append(hgpa, palColorVec(j.fills[lf.idx].rgb)) catch {
                                        j.failed.store(true, .monotonic);
                                        return;
                                    };
                                },
                            }
                        }
                        band_pal = pbuf_w.items;
                    }
                    if (j.ibufs[wk].len == 0) j.ibufs[wk] = hgpa.alloc(u16, bw_u * BH) catch {
                        j.failed.store(true, .monotonic);
                        return;
                    };
                    if (j.faccs[wk].len == 0) j.faccs[wk] = hgpa.alloc([4]f32, (BH / S) * j.w) catch {
                        j.failed.store(true, .monotonic);
                        return;
                    };
                    const ibuf = j.ibufs[wk][0..band_u.area()];
                    const facc = j.faccs[wk][0 .. rows * j.w];
                    @memset(facc, .{ 0, 0, 0, 0 });
                    if (leaves.items.len > 0) {
                        const lplanes = &j.plane_lists[wk];
                        const stack = &j.stacks[wk];
                        var pbuf: [32][3]f64 = undefined;
                        for (j.shifts) |sh| {
                            @memset(ibuf, 0);
                            const sx = sh[0];
                            const sy = sh[1];
                            for (leaves.items, 0..) |*lf, li| {
                                const raw_p = lplanes.items[lf.p0..lf.p1];
                                const pls: []const [3]f64 = if (raw_p.len == 0) &.{} else blk: {
                                    if (raw_p.len <= pbuf.len) {
                                        for (pbuf[0..raw_p.len], raw_p) |*o, q0| {
                                            o.* = .{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, sx) - q0[1] * @as(f64, sy) };
                                        }
                                        break :blk pbuf[0..raw_p.len];
                                    }
                                    stack.clearRetainingCapacity();
                                    for (raw_p) |q0| {
                                        stack.append(hgpa, .{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, sx) - q0[1] * @as(f64, sy) }) catch {
                                            j.failed.store(true, .monotonic);
                                            return;
                                        };
                                    }
                                    break :blk stack.items;
                                };
                                switch (lf.kind) {
                                    .trap => trapsFillIdx(HX, ibuf, band_u, j.gr, &j.gr.items[lf.idx], lf.dx + sx, lf.dy + sy, pls, lf.reg),
                                    .gfill => {
                                        const it = &j.gr.items[lf.idx];
                                        const d = FillDesc{
                                            .lines = j.gr.lines[it.l0..it.l1],
                                            .dx = lf.dx + sx,
                                            .dy = lf.dy + sy,
                                            .minx = it.bb[0] + lf.dx + sx,
                                            .miny = it.bb[1] + lf.dy + sy,
                                            .maxx = it.bb[2] + lf.dx + sx,
                                            .maxy = it.bb[3] + lf.dy + sy,
                                            .rule = it.rule,
                                            .rgb = it.rgb,
                                            .alpha = it.alpha,
                                            .planes = pls,
                                        };
                                        _ = bandFillIdx(HX, ibuf, band_u, lcidxs.items[li], &d, lf.reg);
                                    },
                                    .dfill => {
                                        const f = &j.fills[lf.idx];
                                        const d = FillDesc{
                                            .lines = j.lines[f.l0..f.l1],
                                            .dx = lf.dx + sx,
                                            .dy = lf.dy + sy,
                                            .minx = f.minx + sx,
                                            .miny = f.miny + sy,
                                            .maxx = f.maxx + sx,
                                            .maxy = f.maxy + sy,
                                            .rule = f.rule,
                                            .rgb = f.rgb,
                                            .alpha = f.alpha,
                                            .planes = pls,
                                        };
                                        _ = bandFillIdx(HX, ibuf, band_u, lcidxs.items[li], &d, lf.reg);
                                    },
                                }
                            }
                            for (0..rows) |ry| {
                                accumReducedIdx4(ibuf[ry * S * bw_u ..], bw_u, j.w, band_pal, facc[ry * j.w ..][0..j.w]);
                            }
                        }
                    }
                    const total: f32 = @floatFromInt(S * S * HX * j.shifts.len);
                    const v_inv: @Vector(4, f32) = @splat(1.0 / total);
                    const v_half: @Vector(4, f32) = @splat(0.5);
                    const v_zero: @Vector(4, f32) = @splat(0.0);
                    const v_255: @Vector(4, f32) = @splat(255.0);
                    const py0: usize = @intCast(@divExact(band.y0 - j.vr.y0, S));
                    var rbuf: [512 * 4]u8 = undefined;
                    for (0..rows) |ry| {
                        const arow = facc[ry * j.w ..][0..j.w];
                        var x0: usize = 0;
                        while (x0 < j.w) : (x0 += 512) {
                            const n: usize = @min(512, j.w - x0);
                            const dst = rbuf[0 .. n * 4];
                            for (0..n) |k| {
                                const fv: @Vector(4, f32) = arow[x0 + k];
                                const qv = @min(@max(fv * v_inv + v_half, v_zero), v_255);
                                const bv: @Vector(4, u8) = @intFromFloat(qv);
                                dst[k * 4 ..][0..4].* = bv;
                            }
                            j.out.putRow(py0 + ry, x0, dst);
                        }
                    }
                    return;
                }
                if (j.bufs[wk].len == 0) j.bufs[wk] = hgpa.alloc(u8, bw_u * BH * 4) catch {
                    j.failed.store(true, .monotonic);
                    return;
                };
                if (j.accs[wk].len == 0) j.accs[wk] = hgpa.alloc(u32, (BH / S) * j.w * 4) catch {
                    j.failed.store(true, .monotonic);
                    return;
                };
                var pix = Pixmap{ .r = band_u, .data = j.bufs[wk][0 .. band_u.area() * 4], .dither = true };
                const acc = j.accs[wk][0 .. rows * j.w * 4];
                @memset(acc, 0);
                if (use_flat) {
                    const leaves = &j.leaf_lists[wk];
                    const lplanes = &j.plane_lists[wk];
                    const stack = &j.stacks[wk];
                    var pbuf: [32][3]f64 = undefined;
                    for (j.shifts, 0..) |sh, si_idx| {
                        const si: u2 = @intCast(si_idx & 3);
                        @memset(pix.data, 0);
                        const sx = sh[0];
                        const sy = sh[1];
                        for (leaves.items) |*lf| {
                            const raw_p = lplanes.items[lf.p0..lf.p1];
                            const pls: []const [3]f64 = if (raw_p.len == 0) &.{} else blk: {
                                if (raw_p.len <= pbuf.len) {
                                    for (pbuf[0..raw_p.len], raw_p) |*o, q0| {
                                        o.* = .{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, sx) - q0[1] * @as(f64, sy) };
                                    }
                                    break :blk pbuf[0..raw_p.len];
                                }
                                stack.clearRetainingCapacity();
                                for (raw_p) |q0| {
                                    stack.append(hgpa, .{ q0[0], q0[1], q0[2] - q0[0] * @as(f64, sx) - q0[1] * @as(f64, sy) }) catch {
                                        j.failed.store(true, .monotonic);
                                        return;
                                    };
                                }
                                break :blk stack.items;
                            };
                            switch (lf.kind) {
                                .trap => trapsFillX(HX, &pix, j.gr, &j.gr.items[lf.idx], lf.dx + sx, lf.dy + sy, si, pls, lf.reg),
                                .gfill => {
                                    const it = &j.gr.items[lf.idx];
                                    const d = FillDesc{
                                        .lines = j.gr.lines[it.l0..it.l1],
                                        .dx = lf.dx + sx,
                                        .dy = lf.dy + sy,
                                        .minx = it.bb[0] + lf.dx + sx,
                                        .miny = it.bb[1] + lf.dy + sy,
                                        .maxx = it.bb[2] + lf.dx + sx,
                                        .maxy = it.bb[3] + lf.dy + sy,
                                        .rule = it.rule,
                                        .rgb = it.rgb,
                                        .alpha = it.alpha,
                                        .planes = pls,
                                    };
                                    if (!bandFillX(HX, &pix, &d, lf.reg, si)) {
                                        drawDFillX(HX, &pix, &d, lf.reg) catch j.failed.store(true, .monotonic);
                                    }
                                },
                                .dfill => {
                                    const f = &j.fills[lf.idx];
                                    const d = FillDesc{
                                        .lines = j.lines[f.l0..f.l1],
                                        .dx = lf.dx + sx,
                                        .dy = lf.dy + sy,
                                        .minx = f.minx + sx,
                                        .miny = f.miny + sy,
                                        .maxx = f.maxx + sx,
                                        .maxy = f.maxy + sy,
                                        .rule = f.rule,
                                        .rgb = f.rgb,
                                        .alpha = f.alpha,
                                        .planes = pls,
                                    };
                                    if (!bandFillX(HX, &pix, &d, lf.reg, si)) {
                                        drawDFillX(HX, &pix, &d, lf.reg) catch j.failed.store(true, .monotonic);
                                    }
                                },
                            }
                        }
                        for (0..rows) |ry| {
                            accumReducedX(HX, pix.data[ry * S * bw_u * 4 ..], bw_u * 4, j.w, acc[ry * j.w * 4 ..][0 .. j.w * 4]);
                        }
                    }
                } else {
                    for (j.shifts, 0..) |sh, si_idx| {
                        const si: u2 = @intCast(si_idx & 3);
                        @memset(pix.data, 0);
                        var band_budget: usize = MAX_BAND_STEPS;
                        for (j.idx[j.cnt[bi]..j.cnt[bi + 1]]) |fi| {
                            if (band_budget == 0) break;
                            const f = &j.fills[fi];
                            const reg = f.region.intersect(band);
                            if (reg.isEmpty()) continue;
                            drawOneX(HX, &pix, f, j.lines, j.planes, j.gr, reg, sh[0], sh[1], si, &j.stacks[wk], &band_budget) catch j.failed.store(true, .monotonic);
                        }
                        for (0..rows) |ry| {
                            accumReducedX(HX, pix.data[ry * S * bw_u * 4 ..], bw_u * 4, j.w, acc[ry * j.w * 4 ..][0 .. j.w * 4]);
                        }
                    }
                }
                const total: u32 = @intCast(S * S * HX * j.shifts.len);
                const half: u32 = total / 2;
                const py0: usize = @intCast(@divExact(band.y0 - j.vr.y0, S));
                var rbuf: [512 * 4]u8 = undefined;
                for (0..rows) |ry| {
                    const arow = acc[ry * j.w * 4 ..][0 .. j.w * 4];
                    var x0: usize = 0;
                    while (x0 < j.w) : (x0 += 512) {
                        const n: usize = @min(512, j.w - x0);
                        const dst = rbuf[0 .. n * 4];
                        const src_a = arow[x0 * 4 ..][0 .. n * 4];
                        if (total == 1024) {
                            for (dst, src_a) |*d, a| d.* = @intCast((a + 512) >> 10);
                        } else if (total == 256) {
                            for (dst, src_a) |*d, a| d.* = @intCast((a + 128) >> 8);
                        } else if (total == 64) {
                            for (dst, src_a) |*d, a| d.* = @intCast((a + 32) >> 6);
                        } else {
                            for (dst, src_a) |*d, a| d.* = @intCast((a + half) / total);
                        }
                        j.out.putRow(py0 + ry, x0, dst);
                    }
                }
            }
        };
        var gr_eff = gr;
        var d256: [][4][4][32]u32 = &.{};
        defer if (d256.len > 0) gpa.free(d256);
        if (HX == 4 and shifts.len >= 4 and gr.dith_rgb.len > 0 and gr.dith_rgb.len <= 8192) {
            if (gpa.alloc([4][4][32]u32, gr.dith_rgb.len)) |buf| {
                d256 = buf;
                for (gr.dith_rgb, 0..) |rgb, di| {
                    for (0..4) |s_i| ditherWords256Pass(rgb, @intCast(s_i), &d256[di][s_i]);
                }
                gr_eff.dith256 = d256;
            } else |_| {}
        }
        var job = Job{ .vr = vr, .w = W / S, .fills = fills, .lines = lines, .planes = planes, .gr = gr_eff, .shifts = shifts, .cnt = cnt, .idx = idx, .bufs = bufs, .accs = accs, .ibufs = ibufs, .faccs = faccs, .base_pal = base_pal, .stacks = stacks, .leaf_lists = leaf_lists, .plane_lists = plane_lists, .pal_bufs = pal_bufs, .leaf_cidxs = leaf_cidxs, .out = out };
        parallel.forEachWorker(nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Arista de un relleno aplazado en coma flotante, preparada una vez para todas las bandas
    /// (las mismas cuentas que raster.fillCenterSmall).
    const FEdge = struct { ymin: f32, ymax: f32, x0: f32, dxdy: f32, dir: i32 };

    /// Como flushDeferred, pero cada banda se pasa a coma flotante, se le componen todos sus
    /// rellenos y se redondea una vez (capas semitransparentes superpuestas sin error acumulado).
    /// Si todos los rellenos son pequeños (bandas/guiones), muestrea 4x4 por píxel en coma
    /// flotante para suavizar bordes sin costuras entre tiras contiguas.
    fn flushFloat(dst: *Pixmap, fills: []const DFill, lines: []raster.Line, clip: ?*const Mask) !void {
        const wpx = dst.r.w();
        if (wpx == 0 or dst.r.h() == 0) return;
        const hgpa = @import("../heap.zig").gpa;
        var all_small = fills.len > 0;
        for (fills) |f| {
            if (f.l1 - f.l0 > raster.SMALL_EDGES) {
                all_small = false;
                break;
            }
        }
        const use_ss = all_small and dst.r.w() <= 8192 and dst.r.h() <= 8192 and
            @abs(dst.r.x0) <= 65536 and @abs(dst.r.y0) <= 65536 and
            @abs(dst.r.x1) <= 65536 and @abs(dst.r.y1) <= 65536;
        const S: i32 = if (use_ss) (if (dst.r.w() <= 2048 and dst.r.h() <= 2048) 8 else 4) else 1;
        const Su: usize = @intCast(S);
        const Sf: f32 = @floatFromInt(S);
        // bandas finas (~128-512 KB de coma flotante) y un búfer por hilo para todas las suyas
        const BH: usize = if (S == 8) std.math.clamp((1 << 9) / wpx, 1, 4) else if (use_ss) std.math.clamp((1 << 11) / wpx, 1, 8) else std.math.clamp((1 << 13) / wpx, 1, 32);
        const h: usize = @intCast(dst.r.h());
        const nb = (h + BH - 1) / BH;
        const nt = parallel.threadCount();
        const bufs = try hgpa.alloc([]f32, nt);
        defer hgpa.free(bufs);
        @memset(bufs, &.{});
        defer for (bufs) |b| hgpa.free(b);
        // aristas de cada relleno pequeño, ordenadas una sola vez (antes, en cada banda: miles
        // de rellenos por pocas filas cada uno)
        const fo = try hgpa.alloc(u32, fills.len + 1);
        defer hgpa.free(fo);
        var fe: std.ArrayList(FEdge) = .empty;
        defer fe.deinit(hgpa);
        try fe.ensureTotalCapacity(hgpa, lines.len);
        for (fills, 0..) |f, fi| {
            fo[fi] = @intCast(fe.items.len);
            if (f.l1 - f.l0 > raster.SMALL_EDGES) continue;
            const e0 = fe.items.len;
            for (lines[f.l0..f.l1]) |l| {
                if (l.y0 == l.y1) continue;
                const up = l.y0 < l.y1;
                const ya = if (up) l.y0 else l.y1;
                const yb = if (up) l.y1 else l.y0;
                const xa = if (up) l.x0 else l.x1;
                const xb = if (up) l.x1 else l.x0;
                const e = FEdge{ .ymin = ya * Sf, .ymax = yb * Sf, .x0 = xa * Sf, .dxdy = (xb - xa) / (yb - ya), .dir = if (up) 1 else -1 };
                // inserción estable por y mínima
                fe.appendAssumeCapacity(e);
                const it = fe.items;
                var z = it.len - 1;
                while (z > e0 and it[z - 1].ymin > e.ymin) : (z -= 1) it[z] = it[z - 1];
                it[z] = e;
            }
        }
        fo[fills.len] = @intCast(fe.items.len);
        // rellenos de cada banda, en su orden (con una banda de margen a cada lado: la prueba
        // exacta se repite dentro)
        const cnt = try hgpa.alloc(u32, nb + 1);
        defer hgpa.free(cnt);
        @memset(cnt, 0);
        const Bands = struct {
            fn of(f: *const DFill, y0: i32, bh: usize, nb_: usize) ?[2]usize {
                if (!(f.maxy >= f.miny)) return null;
                const top: f32 = @floatFromInt(nb_ - 1);
                const fy0: f32 = @floatFromInt(y0);
                const fbh: f32 = @floatFromInt(bh);
                const a: usize = @intFromFloat(std.math.clamp(@floor((f.miny - fy0) / fbh) - 1, 0, top));
                const b: usize = @intFromFloat(std.math.clamp(@floor((f.maxy - fy0) / fbh) + 1, 0, top));
                return .{ a, b };
            }
        };
        for (fills) |*f| {
            const ab = Bands.of(f, dst.r.y0, BH, nb) orelse continue;
            for (ab[0]..ab[1] + 1) |b| cnt[b + 1] += 1;
        }
        for (0..nb) |b| cnt[b + 1] += cnt[b];
        const idx = try hgpa.alloc(u32, cnt[nb]);
        defer hgpa.free(idx);
        {
            const pos = try hgpa.alloc(u32, nb);
            defer hgpa.free(pos);
            @memcpy(pos, cnt[0..nb]);
            for (fills, 0..) |*f, fi| {
                const ab = Bands.of(f, dst.r.y0, BH, nb) orelse continue;
                for (ab[0]..ab[1] + 1) |b| {
                    idx[pos[b]] = @intCast(fi);
                    pos[b] += 1;
                }
            }
        }
        const Job = struct {
            dst: *Pixmap,
            fills: []const DFill,
            lines: []raster.Line,
            fe: []const FEdge,
            fo: []const u32,
            cnt: []const u32,
            idx: []const u32,
            bh: usize,
            ss: i32,
            ss_u: usize,
            clip: ?*const Mask,
            bufs: [][]f32,
            failed: std.atomic.Value(bool) = .init(false),
            inline fn maskAt(m: *const Mask, x: i32, y: i32) u8 {
                if (x < m.r.x0 or x >= m.r.x1 or y < m.r.y0 or y >= m.r.y1) return m.outside;
                return m.data[@as(usize, @intCast(y - m.r.y0)) * m.r.w() + @as(usize, @intCast(x - m.r.x0))];
            }
            fn run(j: *@This(), wk: usize, bi: usize) void {
                const by0 = j.dst.r.y0 + @as(i32, @intCast(bi * j.bh));
                const band = IRect{ .x0 = j.dst.r.x0, .y0 = by0, .x1 = j.dst.r.x1, .y1 = @min(j.dst.r.y1, by0 + @as(i32, @intCast(j.bh))) };
                const fy0: f32 = @floatFromInt(band.y0);
                const fy1: f32 = @floatFromInt(band.y1);
                const mine = j.idx[j.cnt[bi]..j.cnt[bi + 1]];
                // solo el rectángulo que tocan los rellenos de la banda pasa a coma flotante
                var u = IRect{ .x0 = std.math.maxInt(i32), .y0 = std.math.maxInt(i32), .x1 = std.math.minInt(i32), .y1 = std.math.minInt(i32) };
                for (mine) |fi| {
                    const f = &j.fills[fi];
                    if (f.maxy < fy0 or f.miny > fy1) continue;
                    const e = raster.Edges{ .minx = f.minx, .miny = f.miny, .maxx = f.maxx, .maxy = f.maxy };
                    const reg = e.bbox().intersect(f.region).intersect(band);
                    if (reg.isEmpty()) continue;
                    u = .{ .x0 = @min(u.x0, reg.x0), .y0 = @min(u.y0, reg.y0), .x1 = @max(u.x1, reg.x1), .y1 = @max(u.y1, reg.y1) };
                }
                if (u.isEmpty()) return;
                const w = u.w();
                const sw = w * j.ss_u;
                const sh = u.h() * j.ss_u;
                const need = sw * sh * 4;
                if (j.bufs[wk].len < need) {
                    @import("../heap.zig").gpa.free(j.bufs[wk]);
                    j.bufs[wk] = &.{};
                    j.bufs[wk] = @import("../heap.zig").gpa.alloc(f32, j.dst.r.w() * j.bh * j.ss_u * j.ss_u * 4) catch {
                        j.failed.store(true, .monotonic);
                        return;
                    };
                }
                const buf = j.bufs[wk][0..need];
                const xoff: usize = @intCast((u.x0 - j.dst.r.x0) * 4);
                var y = u.y0;
                if (j.ss == 1) {
                    while (y < u.y1) : (y += 1) {
                        const src = j.dst.row(y)[xoff..][0 .. w * 4];
                        const fb = buf[@as(usize, @intCast(y - u.y0)) * w * 4 ..][0 .. w * 4];
                        var q: usize = 0;
                        while (q + 16 <= src.len) : (q += 16) {
                            const bv: @Vector(16, u8) = src[q..][0..16].*;
                            fb[q..][0..16].* = @as(@Vector(16, f32), @floatFromInt(bv));
                        }
                        for (src[q..], fb[q..]) |b, *v| v.* = @floatFromInt(b);
                    }
                } else {
                    while (y < u.y1) : (y += 1) {
                        const src = j.dst.row(y)[xoff..][0 .. w * 4];
                        const row0_off = @as(usize, @intCast(y - u.y0)) * j.ss_u * sw * 4;
                        const row0 = buf[row0_off..][0 .. sw * 4];
                        for (0..w) |xi| {
                            const p4: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u8), src[xi * 4 ..][0..4].*));
                            const base_x = xi * j.ss_u * 4;
                            for (0..j.ss_u) |sx| {
                                row0[base_x + sx * 4 ..][0..4].* = p4;
                            }
                        }
                        for (1..j.ss_u) |sy| {
                            @memcpy(buf[row0_off + sy * sw * 4 ..][0 .. sw * 4], row0);
                        }
                    }
                }
                const u_s = IRect{ .x0 = u.x0 * j.ss, .y0 = u.y0 * j.ss, .x1 = u.x1 * j.ss, .y1 = u.y1 * j.ss };
                for (mine) |fi| {
                    const f = &j.fills[fi];
                    if (f.maxy < fy0 or f.miny > fy1) continue;
                    const reg = f.region.intersect(u);
                    if (reg.isEmpty()) continue;
                    var e = raster.Edges{ .minx = f.minx, .miny = f.miny, .maxx = f.maxx, .maxy = f.maxy };
                    const sink = canvas.FloatSink{ .r = u_s, .data = buf, .rgb = .{ f.rgb[0] * 255, f.rgb[1] * 255, f.rgb[2] * 255 }, .alpha = f.alpha };
                    if (f.l1 - f.l0 > raster.SMALL_EDGES) {
                        e.lines = .{ .items = j.lines[f.l0..f.l1], .capacity = f.l1 - f.l0 };
                        raster.fill(@import("../heap.zig").gpa, &e, f.rule, .center, reg, &sink) catch j.failed.store(true, .monotonic);
                        continue;
                    }
                    // lo mismo que raster.fill(.center) con las aristas ya preparadas
                    const region = e.bbox().intersect(reg);
                    if (region.isEmpty() or f.l1 == f.l0) continue;
                    const region_s = IRect{ .x0 = region.x0 * j.ss, .y0 = region.y0 * j.ss, .x1 = region.x1 * j.ss, .y1 = region.y1 * j.ss };
                    centerFloat(j.fe[j.fo[fi]..j.fo[fi + 1]], f.rule, region_s, &sink);
                }
                y = u.y0;
                if (j.ss == 1) {
                    if (j.clip) |cm| {
                        while (y < u.y1) : (y += 1) {
                            const dr = j.dst.row(y)[xoff..][0 .. w * 4];
                            const fb = buf[@as(usize, @intCast(y - u.y0)) * w * 4 ..][0 .. w * 4];
                            for (0..w) |xi| {
                                const cv = maskAt(cm, u.x0 + @as(i32, @intCast(xi)), y);
                                if (cv == 0) continue;
                                const o = xi * 4;
                                if (cv == 255) {
                                    for (0..4) |k| dr[o + k] = @intFromFloat(std.math.clamp(fb[o + k] + 0.5, 0, 255));
                                } else {
                                    const cf: f32 = @as(f32, @floatFromInt(cv)) * (1.0 / 255.0);
                                    const inv = 1.0 - cf;
                                    for (0..4) |k| {
                                        const v = @as(f32, @floatFromInt(dr[o + k])) * inv + fb[o + k] * cf;
                                        dr[o + k] = @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
                                    }
                                }
                            }
                        }
                    } else {
                        while (y < u.y1) : (y += 1) {
                            const dr = j.dst.row(y)[xoff..][0 .. w * 4];
                            const fb = buf[@as(usize, @intCast(y - u.y0)) * w * 4 ..][0 .. w * 4];
                            // (lo mismo que clamp(v + 0.5, 0, 255) truncado, de dieciséis en dieciséis)
                            var q: usize = 0;
                            while (q + 16 <= dr.len) : (q += 16) {
                                const V = @Vector(16, f32);
                                const v: V = fb[q..][0..16].*;
                                const cl = @max(@as(V, @splat(0)), @min(v + @as(V, @splat(0.5)), @as(V, @splat(255))));
                                dr[q..][0..16].* = @as(@Vector(16, u8), @intFromFloat(cl));
                            }
                            for (dr[q..], fb[q..]) |*b, v| b.* = @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
                        }
                    }
                } else {
                    const V4 = @Vector(4, f32);
                    const inv_ss2: V4 = @splat(1.0 / @as(f32, @floatFromInt(j.ss_u * j.ss_u)));
                    const half: V4 = @splat(0.5);
                    const z0: V4 = @splat(0);
                    const z255: V4 = @splat(255);
                    const stride_f = sw * 4;
                    while (y < u.y1) : (y += 1) {
                        const dr = j.dst.row(y)[xoff..][0 .. w * 4];
                        const base_off = @as(usize, @intCast(y - u.y0)) * j.ss_u * stride_f;
                        for (0..w) |xi| {
                            const cv: u8 = if (j.clip) |cm| maskAt(cm, u.x0 + @as(i32, @intCast(xi)), y) else 255;
                            if (cv == 0) continue;
                            const o = xi * j.ss_u * 4;
                            var s: V4 = @splat(0);
                            for (0..j.ss_u) |sy| {
                                const row_s = buf[base_off + sy * stride_f + o ..];
                                for (0..j.ss_u) |sx| {
                                    s += @as(V4, row_s[sx * 4 ..][0..4].*);
                                }
                            }
                            var avg = s * inv_ss2;
                            if (cv != 255) {
                                const cf: V4 = @splat(@as(f32, @floatFromInt(cv)) * (1.0 / 255.0));
                                const orig: V4 = @floatFromInt(@as(@Vector(4, u8), dr[xi * 4 ..][0..4].*));
                                avg = orig * (@as(V4, @splat(1.0)) - cf) + avg * cf;
                            }
                            const cl = @max(z0, @min(avg + half, z255));
                            dr[xi * 4 ..][0..4].* = @as(@Vector(4, u8), @intFromFloat(cl));
                        }
                    }
                }
            }
        };
        var job = Job{ .dst = dst, .fills = fills, .lines = lines, .fe = fe.items, .fo = fo, .cnt = cnt, .idx = idx, .bh = BH, .ss = S, .ss_u = Su, .clip = clip, .bufs = bufs };
        // pocos rellenos (un trazo suelto entre texto, p. ej.): en este hilo, sin despertar a nadie
        if (fills.len < 8) {
            for (0..nb) |bi| Job.run(&job, 0, bi);
        } else parallel.forEachWorker(nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Filas de `region` de un relleno por centros de píxel (raster.fillCenterSmall con las
    /// aristas ya ordenadas por y mínima): activas son las de ymin <= cy < ymax, y los tramos
    /// salen igual sea cual sea el orden de dos cortes con la misma x. De ocho en ocho filas,
    /// arista por arista: las filas con dos cortes (casi todas) son el tramo entre el menor y el
    /// mayor, sin ordenar ni contar vueltas; las demás, como siempre.
    fn centerFloat(es: []const FEdge, rule: raster.FillRule, region: IRect, sink: *const canvas.FloatSink) void {
        if (es.len < 2) return;
        const V = @Vector(8, f32);
        const fw: f32 = @floatFromInt(region.w());
        const rx0: f32 = @floatFromInt(region.x0);
        const iota: @Vector(8, i32) = std.simd.iota(i32, 8);
        // (con una y que no es un número, el orden de activación del camino general es el que
        // decide qué aristas cuentan: todas las filas por ese camino)
        for (es) |e| if (std.math.isNan(e.ymin) or std.math.isNan(e.ymax)) {
            var yy = region.y0;
            while (yy < region.y1) : (yy += 1) centerRow(es, rule, yy, @as(f32, @floatFromInt(yy)) + 0.5, rx0, fw, region.x0, sink);
            return;
        };
        var y = region.y0;
        while (y < region.y1) : (y += 8) {
            const n: usize = @intCast(@min(8, region.y1 - y));
            const cy = @as(V, @floatFromInt(@as(@Vector(8, i32), @splat(y)) + iota)) + @as(V, @splat(0.5));
            var lo: V = @splat(std.math.inf(f32));
            var hi: V = @splat(-std.math.inf(f32));
            var cnt: @Vector(8, u32) = @splat(0);
            var odd: @Vector(8, bool) = @splat(false);
            for (es) |e| {
                const m = (@as(V, @splat(e.ymin)) <= cy) & (cy < @as(V, @splat(e.ymax)));
                if (!@reduce(.Or, m)) {
                    if (e.ymin > cy[n - 1]) break;
                    continue;
                }
                const x = @as(V, @splat(e.x0)) + (cy - @as(V, @splat(e.ymin))) * @as(V, @splat(e.dxdy));
                cnt += @select(u32, m, @as(@Vector(8, u32), @splat(1)), @as(@Vector(8, u32), @splat(0)));
                odd = odd | (m & (x != x));
                lo = @select(f32, m, @min(lo, x), lo);
                hi = @select(f32, m, @max(hi, x), hi);
            }
            for (0..n) |k| {
                const yk = y + @as(i32, @intCast(k));
                if (cnt[k] < 2) continue;
                if (cnt[k] > 2 or odd[k]) {
                    centerRow(es, rule, yk, cy[k], rx0, fw, region.x0, sink);
                    continue;
                }
                const ia: usize = @intFromFloat(std.math.clamp(@ceil(lo[k] - 0.5) - rx0, 0, fw));
                const ib: usize = @intFromFloat(std.math.clamp(@ceil(hi[k] - 0.5) - rx0, 0, fw));
                if (ib <= ia) continue;
                _ = sink.spanFull(yk, region.x0 + @as(i32, @intCast(ia)), ib - ia);
            }
        }
    }

    /// Una fila de centerFloat por el camino general (cortes ordenados y regla de relleno).
    fn centerRow(es: []const FEdge, rule: raster.FillRule, y: i32, cy: f32, rx0: f32, fw: f32, x0: i32, sink: *const canvas.FloatSink) void {
        const X = struct { x: f32, d: i32 };
        var xs: [raster.SMALL_EDGES]X = undefined;
        var nx: usize = 0;
        for (es) |e| {
            if (!(e.ymin <= cy)) break;
            if (e.ymax <= cy) continue;
            const v = X{ .x = e.x0 + (cy - e.ymin) * e.dxdy, .d = e.dir };
            var z = nx;
            while (z > 0 and xs[z - 1].x > v.x) : (z -= 1) xs[z] = xs[z - 1];
            xs[z] = v;
            nx += 1;
        }
        if (nx < 2) return;
        var wind: i32 = 0;
        for (xs[0 .. nx - 1], 0..) |c, i| {
            wind += c.d;
            const inside = if (rule == .nonzero) wind != 0 else (wind & 1) != 0;
            if (!inside) continue;
            const ia: usize = @intFromFloat(std.math.clamp(@ceil(c.x - 0.5) - rx0, 0, fw));
            const ib: usize = @intFromFloat(std.math.clamp(@ceil(xs[i + 1].x - 0.5) - rx0, 0, fw));
            if (ib <= ia) continue;
            _ = sink.spanFull(y, x0 + @as(i32, @intCast(ia)), ib - ia);
        }
    }

    /// Pone en la cola la tinta de un splat ya resuelto (alfas por píxel, 0 fuera de la zona).
    /// false: no cabe (sin memoria); entonces hay que dibujarlo directamente.
    pub fn queueSplat(r: *Renderer, x: i32, y: i32, a: [4]f32, rgb: [3]f32) bool {
        const dst = r.splat_dst orelse return false;
        // filas dentro del lienzo y con tinta (fuera de la zona las alfas ya son 0)
        const top_ok = y >= dst.r.y0 and y < dst.r.y1 and (a[0] > 0 or a[1] > 0);
        const bot_ok = y + 1 >= dst.r.y0 and y + 1 < dst.r.y1 and (a[2] > 0 or a[3] > 0);
        if (!top_ok and !bot_ok) return true;
        var e = Splat{ .x = x, .y = y, .a = a, .col = 0 };
        if (!top_ok) e.a = .{ 0, 0, a[2], a[3] };
        if (!bot_ok) e.a = .{ a[0], a[1], 0, 0 };
        // Tinta muy tenue (< 0,04, p. ej. texto diminuto acumulado): activar acumulador de 16 bits
        // para que alfas sub-1/510 no se pierdan al redondear a u8. Si había rellenos pequeños
        // en la cola (`sq.fills`), vaciarlos antes para que `endSplatHi` no los sobrescriba.
        const need_hi = (e.a[0] > 0 and e.a[0] < 0.04) or (e.a[1] > 0 and e.a[1] < 0.04) or (e.a[2] > 0 and e.a[2] < 0.04) or (e.a[3] > 0 and e.a[3] < 0.04);
        if (need_hi and r.sq.fills.items.len > 0) r.flushSplats();
        const items = r.sq.cols.items;
        if (items.len == 0 or !std.mem.eql(f32, &items[items.len - 1], &rgb)) {
            r.sq.cols.append(r.gpa, rgb) catch return false;
        }
        e.col = @intCast(r.sq.cols.items.len - 1);
        if (need_hi) r.splat_use_hi = true;
        r.sq.q.append(r.gpa, e) catch return false;
        r.splat_n += 1;
        if (r.splat_n >= SPLAT_MAX) r.kickSplats();
        return true;
    }

    /// Pone en la cola un relleno pequeño de color liso (véase QFill). false: no cabe.
    fn queueFill(r: *Renderer, path: *const Path, f_in: QFill) bool {
        if (r.splat_use_hi or r.splat_hi_on or r.splat_sub_on) r.flushSplats();
        const b = &r.sq;
        var f = f_in;
        f.v0 = @intCast(b.verbs.items.len);
        f.p0 = @intCast(b.pts.items.len);
        f.v1 = f.v0 + @as(u32, @intCast(path.verbs.items.len));
        f.p1 = f.p0 + @as(u32, @intCast(path.pts.items.len));
        b.verbs.ensureUnusedCapacity(r.gpa, path.verbs.items.len) catch return false;
        b.pts.ensureUnusedCapacity(r.gpa, path.pts.items.len) catch return false;
        b.fills.ensureUnusedCapacity(r.gpa, 1) catch return false;
        b.q.ensureUnusedCapacity(r.gpa, 1) catch return false;
        b.verbs.appendSliceAssumeCapacity(path.verbs.items);
        b.pts.appendSliceAssumeCapacity(path.pts.items);
        b.q.appendAssumeCapacity(.{ .x = @intCast(b.fills.items.len), .y = f.y0, .a = .{ 0, 0, 0, 0 }, .col = SPLAT_FILL });
        b.fills.appendAssumeCapacity(f);
        r.splat_n += SPLAT_FILL_W;
        if (r.splat_n >= SPLAT_MAX) r.kickSplats();
        return true;
    }

    /// Cola llena: se compone en el pool mientras sigue la interpretación (una a la vez y en
    /// orden; flushSplats la espera).
    fn kickSplats(r: *Renderer) void {
        const dst = r.splat_dst orelse return;
        r.waitSplatBg();
        r.canvasReady(dst);
        if (r.splat_use_hi and r.sq.fills.items.len == 0) r.beginSplatHi(dst);
        r.prepareSplatSub(dst, &r.sq);
        if (parallel.threadCount() <= 2) {
            if (r.splat_n == 0) return;
            r.splat_n = 0;
            defer r.sq.clear();
            compositeBuf(dst, &r.sq, if (r.splat_hi_on) r.splat_hi else null, if (r.splat_sub_on) r.splat_sub else null, if (r.splat_sub_on) r.splat_sub_touched else null, &r.splat_sub_pal);
            return;
        }
        std.mem.swap(SplatBuf, &r.sq, &r.sq_bg);
        r.splat_n = 0;
        r.splat_bg_dst = dst;
        r.splat_bg_hi = if (r.splat_hi_on) r.splat_hi else null;
        r.splat_bg_sub = if (r.splat_sub_on) r.splat_sub else null;
        r.splat_bg_touched = if (r.splat_sub_on) r.splat_sub_touched else null;
        r.splat_bg_on = true;
        r.splat_bg.start();
    }

    fn splatBgRun(a: *parallel.Async) void {
        const r: *Renderer = @alignCast(@fieldParentPtr("splat_bg", a));
        compositeBuf(r.splat_bg_dst.?, &r.sq_bg, r.splat_bg_hi, r.splat_bg_sub, r.splat_bg_touched, &r.splat_sub_pal);
    }

    fn waitSplatBg(r: *Renderer) void {
        if (!r.splat_bg_on) return;
        const tw = tnow();
        r.splat_bg.wait();
        if (prof_on) _ = qstat[4].fetchAdd(@intCast(tnow() - tw), .monotonic);
        r.splat_bg_on = false;
        r.splat_bg_hi = null;
        r.splat_bg_sub = null;
        r.splat_bg_touched = null;
        r.sq_bg.clear();
    }

    /// ¿Hay tinta en la cola o componiéndose?
    pub inline fn splatPending(r: *const Renderer) bool {
        return r.splat_n != 0 or r.splat_bg_on or r.splat_hi_on or r.splat_sub_on;
    }

    fn prepareSplatSub(r: *Renderer, dst: *Pixmap, b: *SplatBuf) void {
        b.pal_map.clearRetainingCapacity();
        if (!b.has_dots) return;
        const area = dst.r.area();
        if (area == 0 or area > (2 << 20)) return;
        if (!r.splat_sub_on and b.q.items.len < 4096) return;
        if (r.splat_sub_on and r.splat_sub_dst != dst) r.endSplatSub();
        if (!r.splat_sub_on) {
            const need_sub = area * 64;
            if (r.splat_sub.len < need_sub) {
                r.splat_sub = r.gpa.realloc(r.splat_sub, need_sub) catch return;
                parallelSet(r.splat_sub[0..need_sub], 0);
            }
            if (r.splat_sub_touched.len < area) {
                r.splat_sub_touched = r.gpa.realloc(r.splat_sub_touched, area) catch return;
                @memset(r.splat_sub_touched[0..area], 0);
            }
            r.splat_sub_npal = 0;
            r.splat_sub_on = true;
            r.splat_sub_dst = dst;
        }
        const cols = b.cols.items;
        b.pal_map.resize(r.gpa, cols.len) catch return;
        @memset(b.pal_map.items, 0);
        // Comprobar si caben los nuevos colores de este lote en los 255 huecos de paleta.
        var attempts: usize = 0;
        while (attempts < 2) : (attempts += 1) {
            var overflow = false;
            for (cols, 0..) |rgb, ci| {
                const c8 = [3]u8{ to8(rgb[0]), to8(rgb[1]), to8(rgb[2]) };
                var found: u8 = 0;
                for (1..@as(usize, r.splat_sub_npal) + 1) |pi| {
                    if (std.mem.eql(u8, &r.splat_sub_pal[pi], &c8)) {
                        found = @intCast(pi);
                        break;
                    }
                }
                if (found != 0) {
                    b.pal_map.items[ci] = found;
                } else if (r.splat_sub_npal < 255) {
                    r.splat_sub_npal += 1;
                    r.splat_sub_pal[r.splat_sub_npal] = c8;
                    b.pal_map.items[ci] = @intCast(r.splat_sub_npal);
                } else {
                    overflow = true;
                    break;
                }
            }
            if (!overflow) break;
            if (attempts == 0) {
                r.endSplatSub();
                // Reactivar con paleta limpia para este lote
                r.splat_sub_npal = 0;
                r.splat_sub_on = true;
                r.splat_sub_dst = dst;
                @memset(b.pal_map.items, 0);
            }
        }
    }

    fn endSplatSub(r: *Renderer) void {
        if (!r.splat_sub_on) return;
        const dst = r.splat_sub_dst orelse {
            r.splat_sub_on = false;
            return;
        };
        const w = dst.r.w();
        const h = dst.r.h();
        const hi: ?[]u16 = if (r.splat_hi_on and r.splat_hi_dst == dst) r.splat_hi else null;
        const Job = struct {
            dst: *Pixmap,
            hi: ?[]u16,
            sub: []u8,
            touched: []u8,
            pal: *const [256][3]u8,
            w: usize,
            fn run(j: *const @This(), yi: usize) void {
                const row_off = yi * j.w;
                const t_row = j.touched[row_off..][0..j.w];
                var any = false;
                for (t_row, 0..) |*tv, xi| {
                    if (tv.* == 0) continue;
                    tv.* = 0;
                    any = true;
                    const pi = row_off + xi;
                    const sb = j.sub[pi * 64 ..][0..64];
                    var sr: u32 = 0;
                    var sg: u32 = 0;
                    var sb_sum: u32 = 0;
                    var n0: u32 = 0;
                    for (sb) |*v| {
                        const idx = v.*;
                        if (idx == 0) {
                            n0 += 1;
                        } else {
                            v.* = 0;
                            const c = j.pal[idx];
                            sr += c[0];
                            sg += c[1];
                            sb_sum += c[2];
                        }
                    }
                    if (j.hi) |hbuf| {
                        const d = hbuf[pi * 4 ..][0..4];
                        const r16 = (@as(u32, d[0]) * n0 + sr * 257 + 32) >> 6;
                        const g16 = (@as(u32, d[1]) * n0 + sg * 257 + 32) >> 6;
                        const b16 = (@as(u32, d[2]) * n0 + sb_sum * 257 + 32) >> 6;
                        const a16 = (@as(u32, d[3]) * n0 + (64 - n0) * 65535 + 32) >> 6;
                        d[0] = @intCast(@min(65535, r16));
                        d[1] = @intCast(@min(65535, g16));
                        d[2] = @intCast(@min(65535, b16));
                        d[3] = @intCast(@min(65535, a16));
                    } else {
                        const d = j.dst.data[pi * 4 ..][0..4];
                        d[0] = @intCast(@min(255, (@as(u32, d[0]) * n0 + sr + 32) >> 6));
                        d[1] = @intCast(@min(255, (@as(u32, d[1]) * n0 + sg + 32) >> 6));
                        d[2] = @intCast(@min(255, (@as(u32, d[2]) * n0 + sb_sum + 32) >> 6));
                        d[3] = @intCast(@min(255, (@as(u32, d[3]) * n0 + (64 - n0) * 255 + 32) >> 6));
                    }
                }
                if (any) if (j.dst.dirty) |drt| {
                    drt[yi] = 1;
                };
            }
        };
        const job = Job{ .dst = dst, .hi = hi, .sub = r.splat_sub, .touched = r.splat_sub_touched, .pal = &r.splat_sub_pal, .w = w };
        parallel.forEach(h, &job, Job.run);
        r.splat_sub_on = false;
        r.splat_sub_dst = null;
        r.splat_sub_npal = 0;
    }

    fn beginSplatHi(r: *Renderer, dst: *Pixmap) void {
        if (r.splat_hi_on and r.splat_hi_dst == dst) return;
        if (r.splat_hi_on) r.endSplatHi();
        const area = dst.r.area();
        if (area == 0 or area > (4 << 20)) return;
        const need = area * 4;
        if (r.splat_hi.len < need) {
            r.splat_hi = r.gpa.realloc(r.splat_hi, need) catch return;
        }
        const CH: usize = 1 << 18;
        const Job = struct {
            src: []const u8,
            hi: []u16,
            fn run(j: *const @This(), ci: usize) void {
                const a = ci * CH;
                const b = @min(j.src.len, a + CH);
                for (j.src[a..b], j.hi[a..b]) |v, *o| o.* = @as(u16, v) * 257;
            }
        };
        const job = Job{ .src = dst.data[0..need], .hi = r.splat_hi[0..need] };
        parallel.forEach((need + CH - 1) / CH, &job, Job.run);
        r.splat_hi_on = true;
        r.splat_hi_dst = dst;
    }

    fn endSplatHi(r: *Renderer) void {
        if (!r.splat_hi_on) return;
        const dst = r.splat_hi_dst orelse {
            r.splat_hi_on = false;
            return;
        };
        const need = dst.r.area() * 4;
        const CH: usize = 1 << 18;
        const Job = struct {
            hi: []const u16,
            dst: []u8,
            fn run(j: *const @This(), ci: usize) void {
                const a = ci * CH;
                const b = @min(j.dst.len, a + CH);
                for (j.hi[a..b], j.dst[a..b]) |v, *o| o.* = @intCast((@as(u32, v) * 255 + 32768) >> 16);
            }
        };
        const job = Job{ .hi = r.splat_hi[0..need], .dst = dst.data[0..need] };
        parallel.forEach((need + CH - 1) / CH, &job, Job.run);
        r.splat_hi_on = false;
        r.splat_hi_dst = null;
    }

    /// Con las tandas cortadas donde las cortaría queueSplat una a una (el redondeo al lienzo
    /// depende de ello). `dot`: entrada desde la que hay puntos (queueSplatDirect), si los hay.
    pub fn queueSplats(r: *Renderer, q_in: []const Splat, cols: []const [3]f32, dot: ?usize) bool {
        if (q_in.len == 0) {
            if (dot != null) r.splat_use_hi = true;
            return true;
        }
        if (r.splat_dst == null) return false;
        if (dot != null and r.sq.fills.items.len > 0) r.flushSplats();
        // (sitio para todo antes de empezar: a medias no se podría deshacer)
        r.sq.cols.ensureUnusedCapacity(r.gpa, cols.len) catch return false;
        r.sq.q.ensureUnusedCapacity(r.gpa, @min(q_in.len, SPLAT_MAX)) catch return false;
        if (r.splat_n + q_in.len >= SPLAT_MAX) {
            // habrá que cambiar de cola: la otra, cuando ya no la use nadie (kickSplats también espera)
            r.waitSplatBg();
            r.sq_bg.cols.ensureTotalCapacity(r.gpa, cols.len) catch return false;
            r.sq_bg.q.ensureTotalCapacity(r.gpa, @min(q_in.len, SPLAT_MAX)) catch return false;
        }
        var i: usize = 0;
        while (i < q_in.len) {
            const e = @min(q_in.len, i + (SPLAT_MAX - r.splat_n));
            const b = &r.sq;
            const n0 = b.cols.items.len;
            const same_col = n0 > 0 and std.mem.eql(f32, &b.cols.items[n0 - 1], &cols[0]);
            const base: u32 = @intCast(if (same_col) n0 - 1 else n0);
            b.cols.appendSliceAssumeCapacity(cols[@intFromBool(same_col)..]);
            for (q_in[i..e]) |x0| {
                var x = x0;
                if ((x.col & SPLAT_DOT_BIT) != 0) b.has_dots = true;
                x.col += base;
                b.q.appendAssumeCapacity(x);
            }
            r.splat_n += e - i;
            i = e;
            if (dot) |d| if (d < e) {
                r.splat_use_hi = true;
            };
            if (r.splat_n >= SPLAT_MAX) r.kickSplats();
        }
        if (dot != null) r.splat_use_hi = true;
        return true;
    }

    pub fn queueSplatDirect(r: *Renderer, x: i32, y: i32, a: [4]f32, rgb: [3]f32) void {
        r.queueSplatDirectEx(x, y, a, rgb, false);
    }

    pub fn queueSplatDirectEx(r: *Renderer, x: i32, y: i32, a: [4]f32, rgb: [3]f32, is_dot_sub: bool) void {
        if (r.splat_dst == null) return;
        if (r.sq.fills.items.len > 0) r.flushSplats();
        r.splat_use_hi = true;
        const b = &r.sq;
        const n0 = b.cols.items.len;
        const same_col = n0 > 0 and std.mem.eql(f32, &b.cols.items[n0 - 1], &rgb);
        if (!same_col) b.cols.append(r.gpa, rgb) catch return;
        var col: u32 = @intCast(b.cols.items.len - 1);
        if (is_dot_sub) {
            col |= SPLAT_DOT_BIT;
            b.has_dots = true;
        }
        b.q.append(r.gpa, .{ .x = x, .y = y, .a = a, .col = col }) catch return;
        r.splat_n += 1;
        if (r.splat_n >= SPLAT_MAX) r.kickSplats();
    }

    /// `dst` se va a leer o escribir: si es el lienzo que se está pintando de blanco, se espera.
    pub inline fn canvasReady(r: *Renderer, dst: *const Pixmap) void {
        if (r.white) |w| {
            const a = @intFromPtr(dst.data.ptr);
            const b = @intFromPtr(w.data.ptr);
            if (a >= b and a < b + w.data.len) r.waitWhite();
        }
    }

    fn waitWhite(r: *Renderer) void {
        const w = r.white orelse return;
        r.white = null;
        w.wait();
    }

    /// Empieza a dibujar el objeto `num` (formulario o mosaico). false: ya se está dibujando más
    /// afuera. Cortar solo por profundidad no basta: con dos llamadas a sí mismo son 2^n dibujos.
    fn enter(r: *Renderer, num: u32) bool {
        if (r.nactive == r.active.len) return false;
        if (std.mem.indexOfScalar(u32, r.active[0..r.nactive], num) != null) return false;
        r.active[r.nactive] = num;
        r.nactive += 1;
        return true;
    }

    fn leave(r: *Renderer) void {
        r.nactive -= 1;
    }

    /// Compone la tinta pendiente sobre splat_dst, por bandas en paralelo (y espera a la que se
    /// esté componiendo en el pool).
    pub fn flushSplats(r: *Renderer) void {
        r.waitSplatBg();
        if (r.splat_n != 0) {
            r.splat_n = 0;
            if (r.splat_dst) |dst| {
                r.canvasReady(dst);
                const qlen = r.sq.q.items.len;
                if (r.splat_use_hi and !r.splat_hi_on and !r.splat_sub_on and qlen < 64 and r.sq.fills.items.len == 0) {
                    const tw = tnow();
                    if (qlen == 1) {
                        compositeBuf(dst, &r.sq, null, null, null, &r.splat_sub_pal);
                    } else {
                        compositeSmallHi(dst, &r.sq);
                    }
                    if (prof_on) _ = qstat[5].fetchAdd(@intCast(tnow() - tw), .monotonic);
                } else {
                    if (r.splat_use_hi and r.sq.fills.items.len == 0) r.beginSplatHi(dst);
                    r.prepareSplatSub(dst, &r.sq);
                    const tw = tnow();
                    compositeBuf(dst, &r.sq, if (r.splat_hi_on) r.splat_hi else null, if (r.splat_sub_on) r.splat_sub else null, if (r.splat_sub_on) r.splat_sub_touched else null, &r.splat_sub_pal);
                    if (prof_on) _ = qstat[5].fetchAdd(@intCast(tnow() - tw), .monotonic);
                }
            }
            r.sq.clear();
        }
        if (r.splat_sub_on) r.endSplatSub();
        if (r.splat_hi_on) r.endSplatHi();
        r.splat_use_hi = false;
    }

    /// Acumulación exacta en 16 bits para lotes pequeños (< 64 splats) sin copiar el lienzo entero.
    fn compositeSmallHi(dst: *Pixmap, b: *SplatBuf) void {
        const Q = b.q.items;
        if (Q.len == 0) return;
        if (prof_on) {
            _ = qstat[0].fetchAdd(Q.len, .monotonic);
            _ = qstat[1].fetchAdd(Q.len, .monotonic);
            _ = qstat[3].fetchAdd(1, .monotonic);
        }
        const V4 = @Vector(4, f32);
        const zero: V4 = @splat(0);
        const maxv: V4 = @splat(65535.0);
        const half: V4 = @splat(0.5);
        const N = 512;
        const EMPTY: usize = std.math.maxInt(usize);
        var keys: [N]usize = .{EMPTY} ** N;
        var vals: [N][4]u16 = undefined;
        var used: [256]u16 = undefined;
        var n_used: usize = 0;
        const w = dst.r.w();
        const cols = b.cols.items;
        for (Q) |e0| {
            const e = if ((e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
            const rgb = cols[e.col];
            const src_v: V4 = .{ rgb[0] * 65535.0, rgb[1] * 65535.0, rgb[2] * 65535.0, 65535.0 };
            inline for (0..4) |k| {
                const a = e.a[k];
                const py = e.y + @as(i32, k / 2);
                const px = e.x + @as(i32, k % 2);
                if (a > 0 and py >= dst.r.y0 and py < dst.r.y1 and px >= dst.r.x0 and px < dst.r.x1) {
                    const yi: usize = @intCast(py - dst.r.y0);
                    if (dst.dirty) |drt| drt[yi] = 1;
                    const pix_i = yi * w + @as(usize, @intCast(px - dst.r.x0));
                    var slot: usize = (@as(u64, pix_i) *% 0x9e3779b97f4a7c15) >> 55;
                    while (keys[slot] != EMPTY and keys[slot] != pix_i) {
                        slot = (slot + 1) & (N - 1);
                    }
                    if (keys[slot] == EMPTY) {
                        keys[slot] = pix_i;
                        const sp = dst.data[pix_i * 4 ..][0..4];
                        vals[slot] = .{ @as(u16, sp[0]) * 257, @as(u16, sp[1]) * 257, @as(u16, sp[2]) * 257, @as(u16, sp[3]) * 257 };
                        used[n_used] = @intCast(slot);
                        n_used += 1;
                    }
                    const d = &vals[slot];
                    if (a >= 1) {
                        const out = @min(@max(src_v + half, zero), maxv);
                        d.* = @as(@Vector(4, u16), @intFromFloat(out));
                    } else {
                        const dv: V4 = @floatFromInt(@as(@Vector(4, u16), d.*));
                        const va: V4 = @splat(a);
                        const vi: V4 = @splat(1 - a);
                        const out = @min(@max(src_v * va + dv * vi + half, zero), maxv);
                        d.* = @as(@Vector(4, u16), @intFromFloat(out));
                    }
                }
            }
        }
        for (used[0..n_used]) |slot| {
            const off = keys[slot] * 4;
            const v = vals[slot];
            const dp = dst.data[off..][0..4];
            inline for (0..4) |q| dp[q] = @intCast((@as(u32, v[q]) * 255 + 32768) >> 16);
        }
    }

    /// Convierte un disco subpíxel (`SPLAT_DOT_BIT`) en su `Splat` equivalente de 4 alfas
    /// (cuando no está activo el búfer subpíxel 8×8 o el color no cupo en la paleta).
    pub inline fn dotToAlphas(e: Splat) Splat {
        const cx = e.a[0];
        const cy = e.a[1];
        const rad = e.a[2];
        const wdev = rad * 2.0;
        const x_min = cx - rad;
        const x_max = cx + rad;
        const y_min = cy - rad;
        const y_max = cy + rad;
        const fx0 = if (x_max < 1.0) @as(f32, 1.0) else std.math.clamp((1.0 - x_min) / wdev, 0.0, 1.0);
        const fx1 = 1.0 - fx0;
        const fy0 = if (y_max < 1.0) @as(f32, 1.0) else std.math.clamp((1.0 - y_min) / wdev, 0.0, 1.0);
        const fy1 = 1.0 - fy0;
        const area: f32 = if (e.a[3] != 0)
            (wdev * wdev)
        else
            @floatCast(std.math.pi * @as(f64, rad) * @as(f64, rad));
        return .{
            .x = e.x,
            .y = e.y,
            .a = .{
                std.math.clamp(area * fx0 * fy0, 0.0, 1.0),
                std.math.clamp(area * fx1 * fy0, 0.0, 1.0),
                std.math.clamp(area * fx0 * fy1, 0.0, 1.0),
                std.math.clamp(area * fx1 * fy1, 0.0, 1.0),
            },
            .col = e.col & ~SPLAT_DOT_BIT,
        };
    }

    /// Compone un disco opaco (`SPLAT_DOT_BIT`) en la rejilla subpíxel 8×8 dentro de `cell`.
    /// Devuelve `false` si el color no está en la paleta (el llamador hace fallback a `dotToAlphas`).
    inline fn compositeDotSub(dst: *Pixmap, sub: []u8, touched: []u8, pal_map: []const u8, e: Splat, cell: IRect) bool {
        const ci = e.col & ~SPLAT_DOT_BIT;
        if (ci >= pal_map.len) return false;
        const pidx = pal_map[ci];
        if (pidx == 0) return false;
        const cx: f32 = @as(f32, @floatFromInt(e.x)) + e.a[0];
        const cy: f32 = @as(f32, @floatFromInt(e.y)) + e.a[1];
        const rad = e.a[2];
        const is_sq = e.a[3] != 0;
        if (!std.math.isFinite(cx) or !std.math.isFinite(cy) or !std.math.isFinite(rad)) return false;
        // Por debajo de 1/32 px (cuadrado < 1/16 px) o 0.089 px (disco), cae a `dotToAlphas`.
        // Para cuadrados entre 1/16 y 1/8 px (0.03125 <= rad < 0.0625), una teselación cubre el
        // 100 % de los centros 8×8; si un cuadrado concreto cae entre centros (`!any_hit`),
        // devuelve `false` para hacer fallback a `dotToAlphas` y no desaparecer nunca.
        if (if (is_sq) !(rad >= 0.03125) else !(rad >= 0.089)) return false;
        const r2 = rad * rad;
        const c_x0 = @max(cell.x0, dst.r.x0);
        const c_y0 = @max(cell.y0, dst.r.y0);
        const c_x1 = @min(cell.x1, dst.r.x1);
        const c_y1 = @min(cell.y1, dst.r.y1);
        if (c_x0 >= c_x1 or c_y0 >= c_y1) return true;
        const sx0 = @max(c_x0 * 8, @as(i32, @intFromFloat(@floor((cx - rad) * 8.0))));
        const sx1 = @min(c_x1 * 8 - 1, @as(i32, @intFromFloat(@floor((cx + rad) * 8.0))));
        const sy0 = @max(c_y0 * 8, @as(i32, @intFromFloat(@floor((cy - rad) * 8.0))));
        const sy1 = @min(c_y1 * 8 - 1, @as(i32, @intFromFloat(@floor((cy + rad) * 8.0))));
        if (sx0 > sx1 or sy0 > sy1) return true;
        const w = dst.r.w();
        var any_hit = false;
        var sy = sy0;
        while (sy <= sy1) : (sy += 1) {
            const dy = (@as(f32, @floatFromInt(sy)) + 0.5) * 0.125 - cy;
            if (is_sq) {
                if (@abs(dy) > rad) continue;
            } else {
                if (dy * dy > r2) continue;
            }
            const dy2 = dy * dy;
            const py = sy >> 3;
            const row_base = @as(usize, @intCast(py - dst.r.y0)) * w;
            const sub_y: usize = @intCast((sy & 7) << 3);
            var sx = sx0;
            while (sx <= sx1) : (sx += 1) {
                const dx = (@as(f32, @floatFromInt(sx)) + 0.5) * 0.125 - cx;
                const hit = if (is_sq) (@abs(dx) <= rad) else (dx * dx + dy2 <= r2);
                if (hit) {
                    const px = sx >> 3;
                    const pi = row_base + @as(usize, @intCast(px - dst.r.x0));
                    sub[pi * 64 + sub_y + @as(usize, @intCast(sx & 7))] = pidx;
                    touched[pi] = 1;
                    any_hit = true;
                }
            }
        }
        if (is_sq and rad < 0.0625 and !any_hit) {
            // Si algún píxel cubierto ya acumula subpíxeles (p. ej. teselación densa de micro-motas),
            // evitar vaciar `sub` antes de tiempo (lo que filtraría fondo por composición parcial);
            // solo caer a `dotToAlphas` si ningún píxel tocado tiene subpíxeles pendientes.
            const px0 = @max(c_x0, @as(i32, @intFromFloat(@floor(cx - rad))));
            const px1 = @min(c_x1 - 1, @as(i32, @intFromFloat(@floor(cx + rad))));
            const py0 = @max(c_y0, @as(i32, @intFromFloat(@floor(cy - rad))));
            const py1 = @min(c_y1 - 1, @as(i32, @intFromFloat(@floor(cy + rad))));
            var py = py0;
            while (py <= py1) : (py += 1) {
                const rb = @as(usize, @intCast(py - dst.r.y0)) * w;
                var px = px0;
                while (px <= px1) : (px += 1) {
                    if (touched[rb + @as(usize, @intCast(px - dst.r.x0))] != 0) return true;
                }
            }
            return false;
        }
        return true;
    }

    /// Resuelve un único píxel del búfer subpíxel 8×8 sobre `hi` (o `dst`) antes de componer
    /// encima un splat no-subpíxel en la misma casilla.
    inline fn resolveSubPixel(dst: *Pixmap, hi: ?[]u16, sub: []u8, touched: []u8, pal: *const [256][3]u8, pi: usize) void {
        if (touched[pi] == 0) return;
        touched[pi] = 0;
        const sb = sub[pi * 64 ..][0..64];
        var sr: u32 = 0;
        var sg: u32 = 0;
        var sb_sum: u32 = 0;
        var n0: u32 = 0;
        for (sb) |*v| {
            const idx = v.*;
            if (idx == 0) {
                n0 += 1;
            } else {
                v.* = 0;
                const c = pal[idx];
                sr += c[0];
                sg += c[1];
                sb_sum += c[2];
            }
        }
        if (hi) |hbuf| {
            const d = hbuf[pi * 4 ..][0..4];
            d[0] = @intCast(@min(65535, (@as(u32, d[0]) * n0 + sr * 257 + 32) >> 6));
            d[1] = @intCast(@min(65535, (@as(u32, d[1]) * n0 + sg * 257 + 32) >> 6));
            d[2] = @intCast(@min(65535, (@as(u32, d[2]) * n0 + sb_sum * 257 + 32) >> 6));
            d[3] = @intCast(@min(65535, (@as(u32, d[3]) * n0 + (64 - n0) * 65535 + 32) >> 6));
        } else {
            const d = dst.data[pi * 4 ..][0..4];
            d[0] = @intCast(@min(255, (@as(u32, d[0]) * n0 + sr + 32) >> 6));
            d[1] = @intCast(@min(255, (@as(u32, d[1]) * n0 + sg + 32) >> 6));
            d[2] = @intCast(@min(255, (@as(u32, d[2]) * n0 + sb_sum + 32) >> 6));
            d[3] = @intCast(@min(255, (@as(u32, d[3]) * n0 + (64 - n0) * 255 + 32) >> 6));
        }
    }

    /// Compone una cola sobre `dst`, por bandas en paralelo (cada banda en el orden de llegada).
    fn compositeBuf(dst: *Pixmap, b: *SplatBuf, hi: ?[]u16, sub: ?[]u8, touched: ?[]u8, pal: *const [256][3]u8) void {
        const Q = b.q.items;
        if (Q.len == 0) return;
        // Pocas entradas: componerlas en este hilo evita poner a cero la tabla de casillas
        // (hasta 8000 en 4000×4000 px) y despertar el pool de hilos por un solo elemento.
        if (Q.len < 64 and b.fills.items.len < 16) {
            if (prof_on) {
                _ = qstat[0].fetchAdd(Q.len, .monotonic);
                _ = qstat[1].fetchAdd(Q.len, .monotonic);
                _ = qstat[2].fetchAdd(b.fills.items.len, .monotonic);
                _ = qstat[3].fetchAdd(1, .monotonic);
            }
            const big = std.math.maxInt(i32);
            var edges = raster.Edges{};
            defer edges.deinit(@import("../heap.zig").gpa);
            var sfa = std.heap.stackFallback(16 << 10, @import("../heap.zig").gpa);
            const sgpa = sfa.get();
            const all = IRect{ .x0 = -big, .y0 = -big, .x1 = big, .y1 = big };
            for (Q) |e0| {
                if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) {
                    if (sub) |sb| if (touched) |tc| {
                        if (compositeDotSub(dst, sb, tc, b.pal_map.items, e0, all)) continue;
                    };
                }
                const e = if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
                if (sub) |sb| if (touched) |tc| if (e.col != SPLAT_FILL) {
                    const dw = dst.r.w();
                    inline for (0..4) |k| {
                        const py = e.y + @as(i32, k / 2);
                        const px = e.x + @as(i32, k % 2);
                        if (e.a[k] > 0 and py >= dst.r.y0 and py < dst.r.y1 and px >= dst.r.x0 and px < dst.r.x1) {
                            const pi = @as(usize, @intCast(py - dst.r.y0)) * dw + @as(usize, @intCast(px - dst.r.x0));
                            resolveSubPixel(dst, hi, sb, tc, pal, pi);
                        }
                    }
                };
                if (hi) |h| {
                    if (e.col != SPLAT_FILL) {
                        compositeSplatHi(dst, h, b.cols.items, e, all);
                        continue;
                    }
                }
                compositeEntry(dst, b, e, all, &edges, sgpa);
            }
            return;
        }
        const off = b.off;
        const nb = off.len - 1;
        const ntx = splatCols(dst.r.w());
        const nby = nb / ntx;
        // reparto por casillas (en orden): una entrada que cae en varias va en todas, y cada
        // casilla compone solo sus píxeles
        const Tile = struct {
            fn of(e: Splat, fills: []const QFill, r: IRect, ny: usize, nx: usize) [4]usize {
                const mx: i32 = @intCast(nx - 1);
                const my: i32 = @intCast(ny - 1);
                if (e.col == SPLAT_FILL) {
                    const f = fills[@intCast(e.x)];
                    return .{
                        @intCast(std.math.clamp(@divFloor(f.y0 - r.y0, SPLAT_BH), 0, my)),
                        @intCast(std.math.clamp(@divFloor(f.y1 - 1 - r.y0, SPLAT_BH), 0, my)),
                        @intCast(std.math.clamp(@divFloor(f.x0 - r.x0, SPLAT_TW), 0, mx)),
                        @intCast(std.math.clamp(@divFloor(f.x1 - 1 - r.x0, SPLAT_TW), 0, mx)),
                    };
                }
                if ((e.col & SPLAT_DOT_BIT) != 0) {
                    const ya = e.y;
                    const yb = e.y + @as(i32, @intFromBool(e.a[1] + e.a[2] >= 1.0));
                    const xa = e.x;
                    const xb = e.x + @as(i32, @intFromBool(e.a[0] + e.a[2] >= 1.0));
                    return .{
                        @intCast(std.math.clamp(@divFloor(ya - r.y0, SPLAT_BH), 0, my)),
                        @intCast(std.math.clamp(@divFloor(yb - r.y0, SPLAT_BH), 0, my)),
                        @intCast(std.math.clamp(@divFloor(xa - r.x0, SPLAT_TW), 0, mx)),
                        @intCast(std.math.clamp(@divFloor(xb - r.x0, SPLAT_TW), 0, mx)),
                    };
                }
                const top = e.a[0] > 0 or e.a[1] > 0;
                const bot = e.a[2] > 0 or e.a[3] > 0;
                const left = e.a[0] > 0 or e.a[2] > 0;
                const right = e.a[1] > 0 or e.a[3] > 0;
                const ya = if (top) e.y else e.y + 1;
                const yb = if (bot) e.y + 1 else e.y;
                const xa = if (left) e.x else e.x + 1;
                const xb = if (right) e.x + 1 else e.x;
                return .{
                    @intCast(std.math.clamp(@divFloor(ya - r.y0, SPLAT_BH), 0, my)),
                    @intCast(std.math.clamp(@divFloor(yb - r.y0, SPLAT_BH), 0, my)),
                    @intCast(std.math.clamp(@divFloor(xa - r.x0, SPLAT_TW), 0, mx)),
                    @intCast(std.math.clamp(@divFloor(xb - r.x0, SPLAT_TW), 0, mx)),
                };
            }
        };
        const fills = b.fills.items;
        const hgpa = @import("../heap.zig").gpa;
        @memset(off, 0);
        var total: usize = 0;
        const can_tag = nb < 0xFFFF;
        const have_tags = can_tag and (b.tags.resize(hgpa, Q.len) catch null) != null;
        const rx0 = dst.r.x0;
        const ry0 = dst.r.y0;
        const rx1m1 = dst.r.x1 - 1;
        const ry1m1 = dst.r.y1 - 1;
        const tw_sh = @ctz(@as(u32, SPLAT_TW));
        const bh_sh = @ctz(@as(u32, SPLAT_BH));
        if (have_tags) {
            const tags = b.tags.items;
            for (Q, 0..) |e, i| {
                if (e.col != SPLAT_FILL and e.x >= rx0 and e.x < rx1m1 and e.y >= ry0 and e.y < ry1m1) {
                    const dx: u32 = @intCast(e.x - rx0);
                    const dy: u32 = @intCast(e.y - ry0);
                    if ((dx & (SPLAT_TW - 1)) < SPLAT_TW - 1 and (dy & (SPLAT_BH - 1)) < SPLAT_BH - 1) {
                        const k = (@as(usize, dy) >> bh_sh) * ntx + (@as(usize, dx) >> tw_sh);
                        tags[i] = @intCast(k);
                        off[k + 1] += 1;
                        total += 1;
                        continue;
                    }
                }
                tags[i] = 0xFFFF;
                const t = Tile.of(e, fills, dst.r, nby, ntx);
                for (t[0]..t[1] + 1) |ty| {
                    for (t[2]..t[3] + 1) |tx| off[ty * ntx + tx + 1] += 1;
                }
                total += (t[1] + 1 - t[0]) * (t[3] + 1 - t[2]);
            }
        } else {
            for (Q) |e| {
                const t = Tile.of(e, fills, dst.r, nby, ntx);
                for (t[0]..t[1] + 1) |ty| {
                    for (t[2]..t[3] + 1) |tx| off[ty * ntx + tx + 1] += 1;
                }
                total += (t[1] + 1 - t[0]) * (t[3] + 1 - t[2]);
            }
        }
        for (0..nb) |k| off[k + 1] += off[k];
        if (prof_on) {
            _ = qstat[0].fetchAdd(Q.len, .monotonic);
            _ = qstat[1].fetchAdd(total, .monotonic);
            _ = qstat[2].fetchAdd(fills.len, .monotonic);
            _ = qstat[3].fetchAdd(1, .monotonic);
        }
        const big = std.math.maxInt(i32);
        b.idx.resize(hgpa, total) catch {
            // sin memoria para los índices: todo en este hilo, en orden
            var edges = raster.Edges{};
            defer edges.deinit(hgpa);
            const all = IRect{ .x0 = -big, .y0 = -big, .x1 = big, .y1 = big };
            for (Q) |e0| {
                if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) {
                    if (sub) |sb| if (touched) |tc| {
                        if (compositeDotSub(dst, sb, tc, b.pal_map.items, e0, all)) continue;
                    };
                }
                const e = if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
                if (sub) |sb| if (touched) |tc| if (e.col != SPLAT_FILL) {
                    const dw = dst.r.w();
                    inline for (0..4) |k| {
                        const py = e.y + @as(i32, k / 2);
                        const px = e.x + @as(i32, k % 2);
                        if (e.a[k] > 0 and py >= dst.r.y0 and py < dst.r.y1 and px >= dst.r.x0 and px < dst.r.x1) {
                            const pi = @as(usize, @intCast(py - dst.r.y0)) * dw + @as(usize, @intCast(px - dst.r.x0));
                            resolveSubPixel(dst, hi, sb, tc, pal, pi);
                        }
                    }
                };
                if (hi) |h| {
                    if (e.col != SPLAT_FILL) {
                        compositeSplatHi(dst, h, b.cols.items, e, all);
                        continue;
                    }
                }
                compositeEntry(dst, b, e, all, &edges, hgpa);
            }
            return;
        };
        // posiciones de llenado: off[k] avanza y luego se rehace restando
        if (have_tags) {
            const tags = b.tags.items;
            const idxs = b.idx.items;
            for (Q, 0..) |e, i| {
                const tg = tags[i];
                if (tg != 0xFFFF) {
                    idxs[off[tg]] = @intCast(i);
                    off[tg] += 1;
                    continue;
                }
                const t = Tile.of(e, fills, dst.r, nby, ntx);
                for (t[0]..t[1] + 1) |ty| {
                    for (t[2]..t[3] + 1) |tx| {
                        const k = ty * ntx + tx;
                        idxs[off[k]] = @intCast(i);
                        off[k] += 1;
                    }
                }
            }
        } else {
            for (Q, 0..) |e, i| {
                const t = Tile.of(e, fills, dst.r, nby, ntx);
                for (t[0]..t[1] + 1) |ty| {
                    for (t[2]..t[3] + 1) |tx| {
                        const k = ty * ntx + tx;
                        b.idx.items[off[k]] = @intCast(i);
                        off[k] += 1;
                    }
                }
            }
        }
        var k = nb;
        while (k > 0) : (k -= 1) off[k] = off[k - 1];
        off[0] = 0;
        const Job = struct {
            dst: *Pixmap,
            hi: ?[]u16,
            sub: ?[]u8,
            touched: ?[]u8,
            pal: *const [256][3]u8,
            b: *const SplatBuf,
            ntx: usize,
            fn run(j: *const @This(), ti: usize) void {
                const seg = j.b.idx.items[j.b.off[ti]..j.b.off[ti + 1]];
                if (seg.len == 0) return;
                const y0 = j.dst.r.y0 + @as(i32, @intCast((ti / j.ntx) * SPLAT_BH));
                const x0 = j.dst.r.x0 + @as(i32, @intCast((ti % j.ntx) * SPLAT_TW));
                const cell = IRect{ .x0 = x0, .y0 = y0, .x1 = x0 + SPLAT_TW, .y1 = y0 + SPLAT_BH };
                var edges = raster.Edges{};
                defer edges.deinit(@import("../heap.zig").gpa);
                // memoria de paso de cada relleno (pequeña: en la pila)
                var sfa = std.heap.stackFallback(16 << 10, @import("../heap.zig").gpa);
                const sgpa = sfa.get();
                if (j.sub) |sb| if (j.touched) |tc| {
                    const w = j.dst.r.w();
                    for (seg) |i| {
                        const e0 = j.b.q.items[i];
                        if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) {
                            if (compositeDotSub(j.dst, sb, tc, j.b.pal_map.items, e0, cell)) continue;
                        }
                        const e = if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
                        if (e.col != SPLAT_FILL) {
                            inline for (0..4) |kk| {
                                if (e.a[kk] > 0) {
                                    const py = e.y + @as(i32, kk / 2);
                                    const px = e.x + @as(i32, kk % 2);
                                    if (py >= cell.y0 and py < cell.y1 and px >= cell.x0 and px < cell.x1 and
                                        py >= j.dst.r.y0 and py < j.dst.r.y1 and px >= j.dst.r.x0 and px < j.dst.r.x1)
                                    {
                                        const pi = @as(usize, @intCast(py - j.dst.r.y0)) * w + @as(usize, @intCast(px - j.dst.r.x0));
                                        resolveSubPixel(j.dst, j.hi, sb, tc, j.pal, pi);
                                    }
                                }
                            }
                            if (j.hi) |h| {
                                compositeSplatHi(j.dst, h, j.b.cols.items, e, cell);
                            } else {
                                compositeSplat(j.dst, j.b.cols.items, e, cell);
                            }
                        } else {
                            compositeEntry(j.dst, j.b, e, cell, &edges, sgpa);
                        }
                    }
                    return;
                };
                if (j.hi) |h| {
                    for (seg) |i| {
                        const e0 = j.b.q.items[i];
                        const e = if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
                        if (e.col != SPLAT_FILL) {
                            compositeSplatHi(j.dst, h, j.b.cols.items, e, cell);
                        } else {
                            compositeEntry(j.dst, j.b, e, cell, &edges, sgpa);
                        }
                    }
                } else {
                    for (seg) |i| {
                        const e0 = j.b.q.items[i];
                        const e = if (e0.col != SPLAT_FILL and (e0.col & SPLAT_DOT_BIT) != 0) dotToAlphas(e0) else e0;
                        compositeEntry(j.dst, j.b, e, cell, &edges, sgpa);
                    }
                }
            }
        };
        const job = Job{ .dst = dst, .hi = hi, .sub = sub, .touched = touched, .pal = pal, .b = b, .ntx = ntx };
        parallel.forEach(nb, &job, Job.run);
    }

    /// Columnas de casillas de la cola de tinta para un lienzo de `w` píxeles.
    fn splatCols(w: usize) usize {
        return @max(1, (w + SPLAT_TW - 1) / SPLAT_TW);
    }

    /// Compone una entrada de la cola (splat o relleno) en sus píxeles dentro de `cell`.
    fn compositeEntry(dst: *Pixmap, b: *const SplatBuf, e: Splat, cell: IRect, edges: *raster.Edges, sgpa: Allocator) void {
        if (e.col != SPLAT_FILL) return compositeSplat(dst, b.cols.items, e, cell);
        // lo mismo que paint (flattenPath) y fillEdges/fillWith con color liso, sin recorte,
        // máscara ni fusión: el relleno se calcula entero (las mismas cuentas) y se escriben
        // solo las filas de la banda
        const f = b.fills.items[@intCast(e.x)];
        const gpa = @import("../heap.zig").gpa;
        const path = Path{
            .verbs = .{ .items = b.verbs.items[f.v0..f.v1], .capacity = f.v1 - f.v0 },
            .pts = .{ .items = b.pts.items[f.p0..f.p1], .capacity = f.p1 - f.p0 },
        };
        edges.reset();
        raster.flattenPath(gpa, &path, f.ctm, edges) catch return;
        if (edges.lines.items.len == 0 or !(f.alpha > 0)) return;
        if (f.clip.intersect(edges.bbox()).isEmpty()) return;
        const mode: raster.CovMode = if (edges.isThinCloud()) .solape else .normal;
        const sink = canvas.FillSink{ .dst = dst, .paint = .{ .solid = f.rgb }, .alpha = @floatCast(f.alpha) };
        const rs = RowSink{ .inner = &sink, .y0 = cell.y0, .y1 = cell.y1, .xa = cell.x0, .xb = cell.x1 };
        raster.fill(sgpa, edges, f.rule, mode, f.clip, &rs) catch {};
    }

    /// Compone un splat de la cola en sus píxeles dentro de `cell`.
    fn compositeSplat(dst: *Pixmap, cols: []const [3]f32, e: Splat, cell: IRect) void {
        inline for (0..4) |k| {
            const py = e.y + @as(i32, k / 2);
            const px = e.x + @as(i32, k % 2);
            if (e.a[k] > 0 and py >= cell.y0 and py < cell.y1 and px >= cell.x0 and px < cell.x1) {
                const off: usize = @intCast((px - dst.r.x0) * 4);
                const a = [1]f32{e.a[k]};
                canvas.compositeSolid(dst.row(py)[off .. off + 4], cols[e.col], &a, .normal);
            }
        }
    }

    /// Compone un splat en el acumulador de 16 bits por canal (evita el estancamiento de redondeo
    /// de 8 bits cuando se superponen muchos puntos de baja opacidad).
    inline fn compositeSplatHi(dst: *Pixmap, hi: []u16, cols: []const [3]f32, e: Splat, cell: IRect) void {
        const V4 = @Vector(4, f32);
        const rgb = cols[e.col];
        const src_v: V4 = .{ rgb[0] * 65535.0, rgb[1] * 65535.0, rgb[2] * 65535.0, 65535.0 };
        const zero: V4 = @splat(0);
        const maxv: V4 = @splat(65535.0);
        const half: V4 = @splat(0.5);
        const w = dst.r.w();
        const drt_opt = dst.dirty;
        inline for (0..4) |k| {
            const a = e.a[k];
            const py = e.y + @as(i32, k / 2);
            const px = e.x + @as(i32, k % 2);
            if (a > 0 and py >= cell.y0 and py < cell.y1 and px >= cell.x0 and px < cell.x1) {
                const yi: usize = @intCast(py - dst.r.y0);
                if (drt_opt) |drt| {
                    if (@atomicLoad(u8, &drt[yi], .monotonic) == 0) @atomicStore(u8, &drt[yi], 1, .monotonic);
                }
                const off = (yi * w + @as(usize, @intCast(px - dst.r.x0))) * 4;
                const d = hi[off..][0..4];
                if (a >= 1) {
                    const out = @min(@max(src_v + half, zero), maxv);
                    d.* = @as(@Vector(4, u16), @intFromFloat(out));
                } else {
                    const dv: V4 = @floatFromInt(@as(@Vector(4, u16), d.*));
                    const va: V4 = @splat(a);
                    const vi: V4 = @splat(1 - a);
                    const out = @min(@max(src_v * va + dv * vi + half, zero), maxv);
                    d.* = @as(@Vector(4, u16), @intFromFloat(out));
                }
            }
        }
    }

    fn initOC(r: *Renderer) void {
        if (r.oc_init) return;
        r.oc_init = true;
        const cat = r.doc.catalog();
        const ocp = r.doc.resolve(cat.get("OCProperties") orelse return).getDict() orelse return;
        const d = r.doc.resolve(ocp.get("D") orelse return).getDict() orelse return;
        if (r.doc.getDictKey(d, "BaseState").isName("OFF")) r.oc_base_off = true;
        if (r.doc.getDictKey(d, "OFF").getArray()) |arr| {
            for (arr) |it| {
                if (it == .ref) r.oc_off.put(r.gpa, it.ref.num, {}) catch {};
            }
        }
        if (r.doc.getDictKey(d, "ON").getArray()) |arr| {
            for (arr) |it| {
                if (it == .ref) r.oc_on.put(r.gpa, it.ref.num, {}) catch {};
            }
        }
    }

    fn ocgNumVisible(r: *const Renderer, num: u32) bool {
        if (r.oc_off.contains(num)) return false;
        if (r.oc_base_off) return r.oc_on.contains(num);
        return true;
    }

    pub fn ocVisible(r: *Renderer, obj: Obj) bool {
        r.initOC();
        const ro = r.doc.resolve(obj);
        if (ro.getDict()) |d| {
            if (r.doc.getDictKey(d, "Type").isName("OCMD")) {
                if (d.get("VE")) |ve| {
                    var ctx = VeCtx{ .r = r };
                    defer ctx.deinit();
                    return ctx.eval(ve, 0);
                }
                const pol = r.doc.getDictKey(d, "P").getName() orelse "AnyOn";
                const ocgs_raw = d.get("OCGs") orelse return true;
                var total: usize = 0;
                var on_cnt: usize = 0;
                var off_cnt: usize = 0;
                if (ocgs_raw == .ref and r.doc.resolve(ocgs_raw).getArray() == null) {
                    total = 1;
                    if (r.ocgNumVisible(ocgs_raw.ref.num)) on_cnt += 1 else off_cnt += 1;
                } else if (r.doc.resolve(ocgs_raw).getArray()) |arr| {
                    for (arr) |it| {
                        if (it == .ref) {
                            total += 1;
                            if (r.ocgNumVisible(it.ref.num)) on_cnt += 1 else off_cnt += 1;
                        }
                    }
                }
                if (total == 0) return true;
                if (std.mem.eql(u8, pol, "AllOn")) return off_cnt == 0;
                if (std.mem.eql(u8, pol, "AnyOff")) return off_cnt > 0;
                if (std.mem.eql(u8, pol, "AllOff")) return on_cnt == 0;
                return on_cnt > 0;
            }
        }
        if (!r.oc_base_off and r.oc_off.count() == 0) return true;
        if (obj == .ref) return r.ocgNumVisible(obj.ref.num);
        return true;
    }

    const VeCtx = struct {
        r: *Renderer,
        visits_left: usize = 4096,
        memo: std.AutoHashMapUnmanaged(u32, bool) = .empty,
        active: std.AutoHashMapUnmanaged(u32, void) = .empty,

        fn deinit(self: *VeCtx) void {
            self.memo.deinit(self.r.gpa);
            self.active.deinit(self.r.gpa);
        }

        fn eval(self: *VeCtx, obj: Obj, depth: u32) bool {
            if (depth > 64 or self.visits_left == 0) return true;
            self.visits_left -= 1;
            const ref_num: u32 = if (obj == .ref) obj.ref.num else 0;
            if (ref_num != 0) {
                if (self.memo.get(ref_num)) |cached| return cached;
                if (self.active.contains(ref_num)) return true; // corta ciclos
            }
            const res = self.r.doc.resolve(obj);
            if (res.getArray()) |arr| {
                if (arr.len == 0) return true;
                if (ref_num != 0) self.active.put(self.r.gpa, ref_num, {}) catch {};
                defer if (ref_num != 0) {
                    _ = self.active.remove(ref_num);
                };
                const op = self.r.doc.resolve(arr[0]).getName() orelse return true;
                var val: bool = true;
                if (std.mem.eql(u8, op, "Not")) {
                    val = if (arr.len >= 2) !self.eval(arr[1], depth + 1) else true;
                } else if (std.mem.eql(u8, op, "And")) {
                    val = true;
                    for (arr[1..]) |it| {
                        if (!self.eval(it, depth + 1)) {
                            val = false;
                            break;
                        }
                    }
                } else if (std.mem.eql(u8, op, "Or")) {
                    val = false;
                    for (arr[1..]) |it| {
                        if (self.eval(it, depth + 1)) {
                            val = true;
                            break;
                        }
                    }
                }
                if (ref_num != 0) self.memo.put(self.r.gpa, ref_num, val) catch {};
                return val;
            }
            if (ref_num != 0) return self.r.ocgNumVisible(ref_num);
            return true;
        }
    };

    pub fn getContent(r: *Renderer, s: *const Stream) []const u8 {
        if (s.ref.num != 0) {
            if (r.contents.get(s.ref.num)) |c| return c;
        }
        if (isUncompressed(r.doc, s.dict)) return s.raw;
        const data = r.doc.decodeStreamRaw(s, r.arena(), CONTENT_MEM_CAP) catch return "";
        if (s.ref.num != 0) r.contents.put(r.gpa, s.ref.num, data) catch {};
        return data;
    }

    /// Devuelve el contenido decodificado en memoria, o `null` si debe ejecutarse en streaming
    /// (por tamaño comprimido grande o porque al descomprimir alcanza el tope CONTENT_MEM_CAP).
    fn getContentOrStream(r: *Renderer, s: *const Stream) ?[]const u8 {
        if (isStreamable(r.doc, s)) return null;
        if (isUncompressed(r.doc, s.dict)) return s.raw;
        if (s.ref.num != 0) {
            if (r.stream_contents.contains(s.ref.num)) return null;
            if (r.contents.get(s.ref.num)) |c| return c;
        }
        const streamable = isStreamableFilter(r.doc, s);
        const tmp = r.doc.decodeStreamRaw(s, r.gpa, CONTENT_MEM_CAP) catch {
            if (streamable) {
                if (s.ref.num != 0) r.stream_contents.put(r.gpa, s.ref.num, {}) catch {};
                return null;
            }
            return "";
        };
        defer r.gpa.free(tmp);
        if (streamable and tmp.len >= CONTENT_MEM_CAP) {
            if (s.ref.num != 0) r.stream_contents.put(r.gpa, s.ref.num, {}) catch {};
            return null;
        }
        const data = r.arena().dupe(u8, tmp) catch return "";
        if (s.ref.num != 0) r.contents.put(r.gpa, s.ref.num, data) catch {};
        return data;
    }

    /// Antes de cargar un mosaico de la página: los contenidos de los mosaicos anidados que
    /// alcanza (por sus /Resources /Pattern) se descomprimen a la vez, en paralelo; cargarlos
    /// al ir bajando de nivel es una cadena en serie. Solo Flate sin parámetros ni cifrado (lo
    /// demás, como siempre, al cargarlo); el resultado es el de getContent.
    fn prefetchTilings(r: *Renderer, o0: Obj) void {
        const MAXN = 4096;
        if (r.doc.crypt != null) return;
        const hgpa = @import("../heap.zig").gpa;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(hgpa);
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(hgpa);
        var jobs: std.ArrayList(struct { num: u32, raw: []const u8, out: ?[]u8 = null }) = .empty;
        defer jobs.deinit(hgpa);
        seen.put(hgpa, o0.ref.num, {}) catch return;
        queue.append(hgpa, o0.ref.num) catch return;
        var qi: usize = 0;
        while (qi < queue.items.len and queue.items.len < MAXN) : (qi += 1) {
            const num = queue.items[qi];
            const so = r.doc.resolve(.{ .ref = .{ .num = num } });
            const st = switch (so) {
                .stream => |st| st,
                else => continue,
            };
            const d = st.dict;
            if (r.doc.getInt(d, "PatternType", 0) != 1) continue;
            // (los grandes van solos, con su propio Deflate en paralelo)
            if (!r.contents.contains(num) and st.ref.num == num and st.raw.len < (1 << 20) and d.get("DecodeParms") == null and d.get("DP") == null) {
                const f = r.doc.resolve(d.get("Filter") orelse d.get("F") orelse Obj.null);
                const fname: ?[]const u8 = switch (f) {
                    .name => f.getName(),
                    .array => |a| if (a.len == 1) r.doc.resolve(a[0]).getName() else null,
                    else => null,
                };
                if (fname) |fnm| if (std.mem.eql(u8, fnm, "FlateDecode") or std.mem.eql(u8, fnm, "Fl")) {
                    jobs.append(hgpa, .{ .num = num, .raw = st.raw }) catch return;
                };
            }
            const res = r.doc.resolve(d.get("Resources") orelse continue).getDict() orelse continue;
            const pats = r.doc.resolve(res.get("Pattern") orelse continue).getDict() orelse continue;
            for (pats.entries) |e| {
                if (e.val != .ref) continue;
                const gop = seen.getOrPut(hgpa, e.val.ref.num) catch return;
                if (gop.found_existing) continue;
                queue.append(hgpa, e.val.ref.num) catch return;
            }
        }
        if (jobs.items.len < 2) return;
        const MAX_TILE_OUT: usize = 16 << 20;
        const MAX_PREFETCH_TOTAL: usize = 64 << 20;
        const J = struct {
            items: @TypeOf(jobs.items),
            total: *std.atomic.Value(usize),
            fn run(j: *const @This(), k: usize) void {
                if (j.total.load(.monotonic) >= MAX_PREFETCH_TOTAL) return;
                const it = &j.items[k];
                const out = filters.flate(@import("../heap.zig").gpa, it.raw, 0, MAX_TILE_OUT) catch return;
                // Si llegó al tope de prefetch, descartar para no cachear un flujo truncado:
                // el patrón se ejecutará luego por el camino de streaming normal.
                if (out.len >= MAX_TILE_OUT) {
                    @import("../heap.zig").gpa.free(out);
                    return;
                }
                const prev = j.total.fetchAdd(out.len, .monotonic);
                if (prev +| out.len > MAX_PREFETCH_TOTAL) {
                    @import("../heap.zig").gpa.free(out);
                    return;
                }
                it.out = out;
            }
        };
        var total = std.atomic.Value(usize).init(0);
        const job = J{ .items = jobs.items, .total = &total };
        parallel.forEach(jobs.items.len, &job, J.run);
        for (jobs.items) |it| {
            const out = it.out orelse continue;
            defer hgpa.free(out);
            const data = r.arena().dupe(u8, out) catch continue;
            r.contents.put(r.gpa, it.num, data) catch {};
        }
    }

    pub fn getPredefinedCMap(r: *Renderer, name: []const u8) ?*const predefined_cmap.CMap {
        return r.predefined_cmaps.get(r.gpa, r.arena(), name);
    }

    pub fn getFont(r: *Renderer, o: Obj) ?*text.Font {
        if (o == .ref) {
            if (r.fonts.get(o.ref.num)) |v| return v;
            r.fonts.put(r.gpa, o.ref.num, null) catch return null;
            const v = text.Font.load(r, r.doc.resolve(o)) catch null;
            r.fonts.put(r.gpa, o.ref.num, v) catch {};
            return v;
        }
        const ro = r.doc.resolve(o);
        const key: usize = if (ro.getDict()) |d| (if (d.entries.len > 0) @intFromPtr(d.entries.ptr) else 0) else 0;
        if (key != 0) {
            if (r.fonts_direct_map.get(key)) |v| return v;
            r.fonts_direct_map.put(r.gpa, key, null) catch return null;
        }
        const f = text.Font.load(r, ro) catch return null;
        r.fonts_direct.append(r.gpa, f) catch {
            f.deinit();
            return null;
        };
        if (key != 0) r.fonts_direct_map.put(r.gpa, key, f) catch {};
        return f;
    }

    /// Carga un espacio de color con caché por objeto indirecto, stream ICCBased o array directo de recursos.
    pub fn loadColorSpace(r: *Renderer, cso: Obj, res_cs: ?Dict) *const color.CS {
        const has_def = if (res_cs) |d|
            (d.get("DefaultGray") != null or d.get("DefaultRGB") != null or d.get("DefaultCMYK") != null)
        else
            false;
        var target = cso;
        var from_res = false;
        if (target == .name) {
            const nm = target.name;
            if (!has_def) {
                if (std.mem.eql(u8, nm, "DeviceRGB")) return &color.rgb_cs;
                if (std.mem.eql(u8, nm, "DeviceGray")) return &color.gray_cs;
                if (std.mem.eql(u8, nm, "DeviceCMYK")) return &color.cmyk_cs;
            }
            if (res_cs) |d| {
                if (d.get(nm)) |entry| {
                    target = entry;
                    from_res = true;
                }
            }
        }
        var cache_key: u32 = 0;
        if (!has_def) {
            if (target == .ref and target.ref.num != 0 and target.ref.num < 0x8000_0000) {
                cache_key = target.ref.num;
            } else if (target == .array and target.array.len >= 2 and target.array[0].isName("ICCBased") and
                target.array[1] == .ref and target.array[1].ref.num != 0 and target.array[1].ref.num < 0x8000_0000)
            {
                cache_key = target.array[1].ref.num | 0x8000_0000;
            }
        }
        if (cache_key != 0) {
            if (r.cspaces.get(cache_key)) |cached| return cached;
        }
        // Solo cachear arrays directos venidos de `/Resources /ColorSpace` (viven toda la vida del Doc,
        // evitando aliasing de punteros con diccionarios temporales de imágenes inline `BI`).
        var direct_key: ?DirectCsKey = null;
        if (cache_key == 0 and from_res and target == .array and target.array.len > 0) {
            const dk = DirectCsKey{
                .ptr = @intFromPtr(target.array.ptr),
                .len = target.array.len,
                .res = if (res_cs) |d| @intFromPtr(d.entries.ptr) else 0,
            };
            if (r.cspaces_direct.get(dk)) |cached| return cached;
            direct_key = dk;
        }
        const loaded = color.load(r.doc, r.arena(), cso, res_cs, 0) catch &color.gray_cs;
        if (cache_key != 0) {
            r.cspaces.put(r.gpa, cache_key, loaded) catch {};
        } else if (direct_key) |dk| {
            if (r.cspaces_direct.count() < 65_536) r.cspaces_direct.put(r.gpa, dk, loaded) catch {};
        }
        return loaded;
    }

    pub fn getTiling(r: *Renderer, o: Obj) ?*pattern.Tiling {
        if (o == .ref) {
            if (r.patterns.get(o.ref.num)) |v| return v;
            if (r.depth == 0) r.prefetchTilings(o);
            r.patterns.put(r.gpa, o.ref.num, null) catch return null;
            const v = pattern.Tiling.load(r, o) catch null;
            r.patterns.put(r.gpa, o.ref.num, v) catch {};
            return v;
        }
        return pattern.Tiling.load(r, o) catch null;
    }

    /// Matriz de la página a píxeles (y hacia abajo), con giro.
    pub fn pageMatrix(page: docm.PageInfo, wpx: u32, hpx: u32) Matrix {
        const x0 = @min(page.crop[0], page.crop[2]);
        const y0 = @min(page.crop[1], page.crop[3]);
        const pw = @abs(page.crop[2] - page.crop[0]);
        const ph = @abs(page.crop[3] - page.crop[1]);
        const rot = @mod(page.rotate, 360);
        const dw: f64 = if (rot == 90 or rot == 270) ph else pw;
        const dh: f64 = if (rot == 90 or rot == 270) pw else ph;
        const wf: f64 = @floatFromInt(wpx);
        const hf: f64 = @floatFromInt(hpx);
        var sx = wf / @max(dw, 1e-300);
        var sy = hf / @max(dh, 1e-300);
        // Si las medidas solo difieren de las proporciones de la página por el redondeo del lado menor a
        // píxeles, la escala es la del mayor en los dos ejes: la página no se estira.
        if (wf >= hf) {
            if (@abs(dh * sx - hf) < 1) sy = sx;
        } else if (@abs(dw * sy - wf) < 1) sx = sy;
        const t = Matrix.translate(-x0, -y0);
        const m: Matrix = switch (rot) {
            90 => .{ .a = 0, .b = sy, .c = sx, .d = 0, .e = 0, .f = 0 },
            180 => .{ .a = -sx, .b = 0, .c = 0, .d = sy, .e = pw * sx, .f = 0 },
            270 => .{ .a = 0, .b = -sy, .c = -sx, .d = 0, .e = ph * sx, .f = pw * sy },
            else => .{ .a = sx, .b = 0, .c = 0, .d = -sy, .e = 0, .f = ph * sy },
        };
        return t.mul(m);
    }

    /// Contenido grande (Flate o ASCII85+Flate): se ejecuta por bloques mientras otro hilo descomprime.
    /// false: no aplica (pequeño, cifrado u otros filtros), que se use el camino normal.
    fn runStreamed(r: *Renderer, ctx: *Ctx, c: Obj) !bool {
        return r.runStreamedMin(ctx, c, 2 << 20);
    }

    fn runStreamedMin(r: *Renderer, ctx: *Ctx, c: Obj, min_raw: usize) !bool {
        const doc = r.doc;
        if (doc.crypt != null) return false;
        var list: [1]Obj = undefined;
        var items: []const Obj = undefined;
        switch (c) {
            .stream => {
                list[0] = c;
                items = list[0..1];
            },
            .array => |a| items = a,
            else => return false,
        }
        var raw_total: usize = 0;
        var a85_count: usize = 0;
        var a85_total: usize = 0;
        var ahx_count: usize = 0;
        var ahx_total: usize = 0;
        for (items) |it| {
            const so = doc.resolve(it);
            if (so != .stream) continue;
            const s = so.stream;
            raw_total +|= s.raw.len;
            if (isAscii85Flate(doc, s.dict)) {
                a85_count += 1;
                a85_total +|= s.raw.len;
            } else if (isAsciiHexFlate(doc, s.dict)) {
                ahx_count += 1;
                ahx_total +|= s.raw.len;
            }
        }
        if (raw_total < min_raw) return false;
        const gpa = r.gpa;
        var pieces: std.ArrayList(cstream.Piece) = .empty;
        defer pieces.deinit(gpa);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |o| gpa.free(o);
            owned.deinit(gpa);
        }
        // Si hay varios trozos ASCII85+Flate o ASCIIHex+Flate grandes (acotados en memoria),
        // descodificar la capa ASCII en paralelo antes de pasar el flujo Flate comprimido a cstream.
        const A85_BUDGET: usize = 256 << 20;
        const AHX_BUDGET: usize = 256 << 20;
        var par_a85: ?[]?[]u8 = null;
        defer if (par_a85) |pa| {
            const hgpa = @import("../heap.zig").gpa;
            for (pa) |maybe| if (maybe) |buf| hgpa.free(buf);
            gpa.free(pa);
        };
        if (a85_count >= 2 and a85_total >= (1 << 20) and a85_total <= A85_BUDGET) {
            const raw_a85 = try gpa.alloc(?[]const u8, items.len);
            defer gpa.free(raw_a85);
            const out_a85 = try gpa.alloc(?[]u8, items.len);
            @memset(out_a85, null);
            par_a85 = out_a85;
            const per_lim: usize = @max(@as(usize, 1 << 20), A85_BUDGET / a85_count);
            for (items, 0..) |it, idx| {
                const so = doc.resolve(it);
                if (so == .stream and isAscii85Flate(doc, so.stream.dict)) {
                    raw_a85[idx] = so.stream.raw;
                } else {
                    raw_a85[idx] = null;
                }
            }
            const A85Job = struct {
                raws: []const ?[]const u8,
                outs: []?[]u8,
                lim: usize,
                fn run(j: *const @This(), k: usize) void {
                    const src = j.raws[k] orelse return;
                    j.outs[k] = filters.ascii85Limit(@import("../heap.zig").gpa, src, j.lim) catch null;
                }
            };
            const job = A85Job{ .raws = raw_a85, .outs = out_a85, .lim = per_lim };
            parallel.forEach(items.len, &job, A85Job.run);
        }
        var par_ahx: ?[]?[]u8 = null;
        defer if (par_ahx) |ph| {
            const hgpa = @import("../heap.zig").gpa;
            for (ph) |maybe| if (maybe) |buf| hgpa.free(buf);
            gpa.free(ph);
        };
        if (ahx_count >= 2 and ahx_total >= (1 << 20) and ahx_total <= AHX_BUDGET * 2) {
            const raw_ahx = try gpa.alloc(?[]const u8, items.len);
            defer gpa.free(raw_ahx);
            const out_ahx = try gpa.alloc(?[]u8, items.len);
            @memset(out_ahx, null);
            par_ahx = out_ahx;
            const per_lim: usize = @max(@as(usize, 1 << 20), AHX_BUDGET / ahx_count);
            for (items, 0..) |it, idx| {
                const so = doc.resolve(it);
                if (so == .stream and isAsciiHexFlate(doc, so.stream.dict)) {
                    raw_ahx[idx] = so.stream.raw;
                } else {
                    raw_ahx[idx] = null;
                }
            }
            const AhxJob = struct {
                raws: []const ?[]const u8,
                outs: []?[]u8,
                lim: usize,
                fn run(j: *const @This(), k: usize) void {
                    const src = j.raws[k] orelse return;
                    j.outs[k] = filters.asciiHexLimit(@import("../heap.zig").gpa, src, j.lim) catch null;
                }
            };
            const job = AhxJob{ .raws = raw_ahx, .outs = out_ahx, .lim = per_lim };
            parallel.forEach(items.len, &job, AhxJob.run);
        }
        var a85_used: usize = 0;
        var ahx_used: usize = 0;
        for (items, 0..) |it, idx| {
            const so = doc.resolve(it);
            if (so != .stream) continue;
            const s = so.stream;
            if (isPlainFlate(doc, s.dict)) {
                const z = s.raw[inflate.skipZlibHeader(s.raw)..];
                try pieces.append(gpa, .{ .flate = z });
            } else if (flateChainDepth(doc, s.dict) >= 2) {
                const depth = flateChainDepth(doc, s.dict);
                var cur_data: []const u8 = s.raw;
                var prev_owned: ?[]u8 = null;
                var ok_chain = true;
                var layer: usize = 0;
                while (layer + 1 < depth) : (layer += 1) {
                    const next_d = filters.flate(gpa, cur_data, 0, 32 << 20) catch {
                        ok_chain = false;
                        break;
                    };
                    if (prev_owned) |po| gpa.free(po);
                    prev_owned = next_d;
                    cur_data = next_d;
                }
                if (!ok_chain) {
                    if (prev_owned) |po| gpa.free(po);
                    continue;
                }
                if (prev_owned) |po| {
                    errdefer gpa.free(po);
                    try owned.append(gpa, po);
                    const z = po[inflate.skipZlibHeader(po)..];
                    try pieces.append(gpa, .{ .flate = z });
                }
            } else if (isAscii85Flate(doc, s.dict)) {
                if (par_a85) |pa| {
                    if (pa[idx]) |dec| {
                        const z = dec[inflate.skipZlibHeader(dec)..];
                        try pieces.append(gpa, .{ .flate = z });
                        a85_used +|= dec.len;
                        continue;
                    }
                }
                if (a85_used >= A85_BUDGET) continue;
                const dec = filters.ascii85Limit(gpa, s.raw, A85_BUDGET - a85_used) catch continue;
                errdefer gpa.free(dec);
                a85_used +|= dec.len;
                try owned.append(gpa, dec);
                const z = dec[inflate.skipZlibHeader(dec)..];
                try pieces.append(gpa, .{ .flate = z });
            } else if (isAsciiHexFlate(doc, s.dict)) {
                if (par_ahx) |ph| {
                    if (ph[idx]) |dec| {
                        const z = dec[inflate.skipZlibHeader(dec)..];
                        try pieces.append(gpa, .{ .flate = z });
                        ahx_used +|= dec.len;
                        continue;
                    }
                }
                if (ahx_used >= AHX_BUDGET) continue;
                const dec = filters.asciiHexLimit(gpa, s.raw, AHX_BUDGET - ahx_used) catch continue;
                errdefer gpa.free(dec);
                ahx_used +|= dec.len;
                try owned.append(gpa, dec);
                const z = dec[inflate.skipZlibHeader(dec)..];
                try pieces.append(gpa, .{ .flate = z });
            } else if (isUncompressed(doc, s.dict)) {
                try pieces.append(gpa, .{ .plain = s.raw });
            } else {
                const d = doc.decodeStreamRaw(s, gpa, 512 << 20) catch continue;
                errdefer gpa.free(d);
                try owned.append(gpa, d);
                try pieces.append(gpa, .{ .plain = d });
            }
        }
        try cstream.run(ctx, pieces.items);
        return true;
    }

    fn isPlainFlate(doc: *Doc, d: Dict) bool {
        const fo = doc.resolve(d.get("Filter") orelse d.get("F") orelse return false);
        const name = fo.getName() orelse blk: {
            const a = fo.getArray() orelse return false;
            if (a.len != 1) return false;
            break :blk doc.resolve(a[0]).getName() orelse return false;
        };
        if (!std.mem.eql(u8, name, "FlateDecode") and !std.mem.eql(u8, name, "Fl")) return false;
        const pa = doc.resolve(d.get("DecodeParms") orelse d.get("DP") orelse return true);
        const parms = if (pa.getArray()) |pp| (if (pp.len > 0) doc.resolve(pp[0]).getDict() else null) else pa.getDict();
        if (parms) |p| {
            if (doc.getInt(p, "Predictor", 1) > 1) return false;
        }
        return true;
    }

    fn isAscii85Flate(doc: *Doc, d: Dict) bool {
        const fo = doc.resolve(d.get("Filter") orelse d.get("F") orelse return false);
        const a = fo.getArray() orelse return false;
        if (a.len != 2) return false;
        const n0 = doc.resolve(a[0]).getName() orelse return false;
        const n1 = doc.resolve(a[1]).getName() orelse return false;
        if (!std.mem.eql(u8, n0, "ASCII85Decode") and !std.mem.eql(u8, n0, "A85")) return false;
        if (!std.mem.eql(u8, n1, "FlateDecode") and !std.mem.eql(u8, n1, "Fl")) return false;
        const pa = doc.resolve(d.get("DecodeParms") orelse d.get("DP") orelse return true);
        const parms = if (pa.getArray()) |pp| (if (pp.len > 1) doc.resolve(pp[1]).getDict() else null) else null;
        if (parms) |p| {
            if (doc.getInt(p, "Predictor", 1) > 1) return false;
        }
        return true;
    }

    fn isAsciiHexFlate(doc: *Doc, d: Dict) bool {
        const fo = doc.resolve(d.get("Filter") orelse d.get("F") orelse return false);
        const a = fo.getArray() orelse return false;
        if (a.len != 2) return false;
        const n0 = doc.resolve(a[0]).getName() orelse return false;
        const n1 = doc.resolve(a[1]).getName() orelse return false;
        if (!std.mem.eql(u8, n0, "ASCIIHexDecode") and !std.mem.eql(u8, n0, "AHx")) return false;
        if (!std.mem.eql(u8, n1, "FlateDecode") and !std.mem.eql(u8, n1, "Fl")) return false;
        const pa = doc.resolve(d.get("DecodeParms") orelse d.get("DP") orelse return true);
        const parms = if (pa.getArray()) |pp| (if (pp.len > 1) doc.resolve(pp[1]).getDict() else null) else null;
        if (parms) |p| {
            if (doc.getInt(p, "Predictor", 1) > 1) return false;
        }
        return true;
    }

    fn isUncompressed(doc: *Doc, d: Dict) bool {
        if (doc.crypt != null) return false;
        const fo = doc.resolve(d.get("Filter") orelse d.get("F") orelse return true);
        return switch (fo) {
            .null => true,
            .array => |a| a.len == 0,
            else => false,
        };
    }

    fn flateChainDepth(doc: *Doc, d: Dict) usize {
        const fo = doc.resolve(d.get("Filter") orelse d.get("F") orelse return 0);
        const a = fo.getArray() orelse return 0;
        if (a.len < 2 or a.len > 4) return 0;
        for (a) |it| {
            const nm = doc.resolve(it).getName() orelse return 0;
            if (!std.mem.eql(u8, nm, "FlateDecode") and !std.mem.eql(u8, nm, "Fl")) return 0;
        }
        const pa = doc.resolve(d.get("DecodeParms") orelse d.get("DP") orelse return a.len);
        if (pa.getArray()) |pp| {
            for (pp) |pi| {
                if (doc.resolve(pi).getDict()) |pd| {
                    if (doc.getInt(pd, "Predictor", 1) > 1) return 0;
                }
            }
        } else if (pa.getDict()) |pd| {
            if (doc.getInt(pd, "Predictor", 1) > 1) return 0;
        }
        return a.len;
    }

    fn isStreamableFilter(doc: *Doc, s: *const Stream) bool {
        return doc.crypt == null and (isPlainFlate(doc, s.dict) or flateChainDepth(doc, s.dict) >= 2 or isAscii85Flate(doc, s.dict) or isAsciiHexFlate(doc, s.dict));
    }

    fn isStreamable(doc: *Doc, s: *const Stream) bool {
        return s.raw.len >= (2 << 20) and isStreamableFilter(doc, s);
    }

    fn setSplatDst(r: *Renderer, dst: ?*Pixmap) void {
        r.flushSplats();
        r.splat_dst = null;
        const d = dst orelse return;
        if (d.fdata != null) return;
        const nb: usize = @as(usize, @intCast(@divTrunc(d.r.h() + SPLAT_BH - 1, SPLAT_BH))) * splatCols(d.r.w());
        if (nb == 0) return;
        r.waitSplatBg();
        for ([2]*SplatBuf{ &r.sq, &r.sq_bg }) |sb| {
            if (sb.off.len != nb + 1) {
                if (r.gpa.alloc(u32, nb + 1)) |off| {
                    r.gpa.free(sb.off);
                    sb.off = off;
                } else |_| {}
            }
        }
        if (r.sq.off.len == nb + 1 and r.sq_bg.off.len == nb + 1) r.splat_dst = d;
    }

    pub fn renderPage(r: *Renderer, page: docm.PageInfo, wpx: u32, hpx: u32) !Pixmap {
        return r.renderRect(page, wpx, hpx, .{ .x1 = @intCast(wpx), .y1 = @intCast(hpx) });
    }

    /// Solo el trozo `rect` (en píxeles del dispositivo) de la página dibujada a wpx×hpx:
    /// mosaicos de zoom grande. El Pixmap tiene `r` = rect.
    pub fn renderRect(r: *Renderer, page: docm.PageInfo, wpx: u32, hpx: u32, rect: geom.IRect) !Pixmap {
        r.ops_count = 0;
        r.forms_left = MAX_FORMS;
        r.nested_forms_left = MAX_NESTED_FORMS;
        r.nested_px_budget = @min(@as(usize, 256 << 20), @max(@as(usize, 64 << 20), rect.area() *| 64));
        r.smask_px_budget = @min(@as(usize, 128 << 20), @max(@as(usize, 64 << 20), rect.area() *| 64));
        r.group_px_budget = @min(@as(usize, 256 << 20), @max(@as(usize, 128 << 20), rect.area() *| 128));
        r.onion_px_budget = 32 << 20;
        r.nube_px_budget = 4 << 20;
        r.inline_eod_budget = 128 << 20;
        r.text_ko_px_budget = 128 << 20;
        r.smask_nactive = 0;
        r.point_blend = false;
        r.point_in_tex = false;
        r.point_ss = 1;
        r.point_root_depth = 0;
        r.point_blend_budget = 1800 << 20;
        r.point_blend_work = 24_000_000_000;
        r.patterns_left = MAX_PATTERNS;
        r.tile_evals_left = MAX_TILE_EVALS;
        r.flat_tile_evals_left = MAX_FLAT_TILE_EVALS;
        r.t3_left = MAX_T3_GLYPHS;
        r.smasks_left = MAX_SMASKS;
        r.freeSmaskCache();
        r.group_pix_left = MAX_GROUP_PIX;
        r.tile_copies = 0;
        r.tile_branch_depth = 0;
        // Reiniciar los contadores de uso de la caché de grupos por página: así un segundo dibujo
        // de la misma página con el documento abierto toma exactamente el mismo camino (1.ª vez
        // directa, 2.ª+ en textura) mientras conserva las texturas ya construidas.
        var git = r.groups.valueIterator();
        while (git.next()) |ge| ge.count = 0;
        const in_target = if (r.target) |t| t.len == rect.area() * 4 else false;
        // (sin el borrado a cero de Pixmap.init: se pinta de blanco entero justo después)
        var pix = if (in_target) Pixmap{ .r = rect, .data = r.target.? } else Pixmap{ .r = rect, .data = try r.gpa.alloc(u8, rect.area() * 4) };
        errdefer if (!in_target) pix.deinit(r.gpa);
        // en blanco, en paralelo y sin esperar (véase WhiteJob)
        var white = WhiteJob{ .data = pix.data };
        if (r.white == null) {
            white.start();
            r.white = &white;
        } else parallelSet(pix.data, 255);
        defer r.waitWhite();
        const m = pageMatrix(page, wpx, hpx);
        {
            const x0 = @min(page.crop[0], page.crop[2]);
            const y0 = @min(page.crop[1], page.crop[3]);
            const pw = @abs(page.crop[2] - page.crop[0]);
            const ph = @abs(page.crop[3] - page.crop[1]);
            const rot = @mod(page.rotate, 360);
            const wf: f64 = @floatFromInt(wpx);
            const hf: f64 = @floatFromInt(hpx);
            r.page_ctm = m;
            r.page_x0 = x0;
            r.page_y0 = y0;
            r.page_w = pw;
            r.page_h = ph;
            r.page_wpx = wf;
            r.page_hpx = hf;
            r.page_exact_ok = rot == 0 and pw > 0 and ph > 0 and wf > 0 and hf > 0 and
                @abs(m.a - wf / pw) == 0 and @abs(m.d + hf / ph) == 0 and m.b == 0 and m.c == 0;
        }
        // La página es un grupo aislado: su fondo es transparente, y el papel se pone al final (ISO
        // 32000-1, 11.4.7). Solo se nota si se mezcla con un modo en el que el blanco no es neutro.
        const iso = r.pageBlends(page.resources, 0);
        var top_slot: ?GroupBuf = null;
        var top = if (iso) blk: {
            const g = try r.borrowGroupPix(rect);
            top_slot = g.slot;
            break :blk g.pix;
        } else pix;
        defer if (top_slot) |s| r.returnGroupPix(&top, s);
        // (a partir de aquí, el lienzo es `cv`: todas las rutas rápidas llevan también el alfa)
        const cv = if (iso) &top else &pix;
        var ctx = Ctx.init(r, cv, page.resources, m);
        defer ctx.finish();
        ctx.gs.clip_box = pix.r;
        // cola de tinta sobre este lienzo (se vacía al salir)
        const nb: usize = @as(usize, @intCast(@divTrunc(rect.h() + SPLAT_BH - 1, SPLAT_BH))) * splatCols(rect.w());
        r.waitSplatBg();
        for ([2]*SplatBuf{ &r.sq, &r.sq_bg }) |sb| {
            if (sb.off.len != nb + 1 and nb > 0) {
                if (r.gpa.alloc(u32, nb + 1)) |off| {
                    r.gpa.free(sb.off);
                    sb.off = off;
                } else |_| {}
            }
        }
        if (r.sq.off.len == nb + 1 and r.sq_bg.off.len == nb + 1 and nb > 0) r.splat_dst = cv;
        defer {
            r.flushSplats();
            r.splat_dst = null;
        }
        const c = r.doc.resolve(page.dict.get("Contents") orelse Obj.null);
        r.page_pix = cv;
        r.page_box = m.transformRect(.{
            .x0 = @min(page.crop[0], page.crop[2]),
            .y0 = @min(page.crop[1], page.crop[3]),
            .x1 = @max(page.crop[0], page.crop[2]),
            .y1 = @max(page.crop[1], page.crop[3]),
        });
        r.first_clip.valid = false;
        defer {
            // (también si hay error: nada aplazado debe sobrevivir a la página)
            r.first_clip.valid = false;
            r.path.reset();
            if (r.big) |b| {
                r.big = null;
                b.destroy();
            }
            if (r.defer_lazy) {
                r.defer_lazy = false;
                r.defer_dst = null;
                r.clearDeferred();
            }
            r.page_pix = null;
        }
        if (!try r.runStreamed(&ctx, c)) switch (c) {
            .stream => |s| {
                if (r.getContentOrStream(s)) |data| {
                    if (data.len < (256 << 10) or parallel.threadCount() <= 1) {
                        image.prefetchPage(r, page.resources, m, pix.r, data);
                    }
                    try ctx.run(data);
                } else {
                    _ = try r.runStreamedMin(&ctx, c, 0);
                }
            },
            .array => |a| {
                // los trozos se unen con un separador (los cortes caen entre tokens)
                var all: std.ArrayList(u8) = .empty;
                defer all.deinit(r.gpa);
                const td = tnow();
                // los trozos Flate sin más, a la vez en el pool (el resultado es el de
                // decodeStreamRaw; un error también descarta el trozo); los demás, aquí
                const hgpa = @import("../heap.zig").gpa;
                const MAXP = 16;
                const P = struct {
                    raw: [MAXP][]const u8 = undefined,
                    out: [MAXP]?[]u8 = .{null} ** MAXP,
                    fl: [MAXP]bool = .{false} ** MAXP,
                    fn run(p: *@This(), k: usize) void {
                        if (p.fl[k]) p.out[k] = filters.flate(@import("../heap.zig").gpa, p.raw[k], 0, CONTENT_MEM_CAP) catch null;
                    }
                };
                var pp = P{};
                defer for (pp.out) |o| if (o) |d| hgpa.free(d);
                if (a.len >= 2 and a.len <= MAXP and r.doc.crypt == null) {
                    var tot: usize = 0;
                    for (a, 0..) |item, k| {
                        const so = r.doc.resolve(item);
                        if (so != .stream or !isPlainFlate(r.doc, so.stream.dict)) continue;
                        pp.raw[k] = so.stream.raw;
                        pp.fl[k] = true;
                        tot += so.stream.raw.len;
                    }
                    if (tot >= (16 << 10)) parallel.forEach(a.len, &pp, P.run) else pp.fl = .{false} ** MAXP;
                }
                var need_stream = false;
                for (a, 0..) |item, k| {
                    const so = r.doc.resolve(item);
                    if (so == .stream) {
                        if (k < MAXP and pp.fl[k]) {
                            const chunk = pp.out[k] orelse {
                                need_stream = true;
                                break;
                            };
                            if (chunk.len >= CONTENT_MEM_CAP or all.items.len +| chunk.len > CONTENT_MEM_CAP) {
                                need_stream = true;
                                break;
                            }
                            try all.appendSlice(r.gpa, chunk);
                            try all.append(r.gpa, '\n');
                            continue;
                        }
                        if (isUncompressed(r.doc, so.stream.dict)) {
                            if (all.items.len +| so.stream.raw.len > CONTENT_MEM_CAP) {
                                need_stream = true;
                                break;
                            }
                            try all.appendSlice(r.gpa, so.stream.raw);
                            try all.append(r.gpa, '\n');
                            continue;
                        }
                        const d = r.doc.decodeStreamRaw(so.stream, r.gpa, CONTENT_MEM_CAP) catch {
                            if (isStreamableFilter(r.doc, so.stream)) {
                                need_stream = true;
                                break;
                            }
                            continue;
                        };
                        defer r.gpa.free(d);
                        if (d.len >= CONTENT_MEM_CAP or all.items.len +| d.len > CONTENT_MEM_CAP) {
                            if (r.doc.crypt == null) {
                                need_stream = true;
                                break;
                            }
                        }
                        try all.appendSlice(r.gpa, d);
                        try all.append(r.gpa, '\n');
                    }
                }
                profAdd(7, tnow() - td);
                if (need_stream and r.doc.crypt == null) {
                    all.deinit(r.gpa);
                    all = .empty;
                    for (&pp.out) |*o| {
                        if (o.*) |d| {
                            hgpa.free(d);
                            o.* = null;
                        }
                    }
                    _ = try r.runStreamedMin(&ctx, c, 0);
                } else {
                    if (all.items.len < (256 << 10) or parallel.threadCount() <= 1) {
                        image.prefetchPage(r, page.resources, m, pix.r, all.items);
                    }
                    try ctx.run(all.items);
                }
            },
            else => {},
        };
        try ctx.preDirect();
        if (iso) {
            r.canvasReady(&pix);
            var paper = Ctx.init(r, &pix, page.resources, m);
            defer paper.finish();
            paper.gs.clip_box = pix.r;
            paper.compositeTexture(&top, Matrix{}, pix.r, 1);
        }
        r.drawAnnots(&pix, page, m);
        return pix;
    }

    /// ¿Hay a mano de la página (en sus recursos, los de sus formularios no aislados y sus fuentes
    /// Type3) algún modo de mezcla que no dé el color de la fuente sobre blanco? (Multiply sí lo da,
    /// también con el fondo a medias.)
    fn pageBlends(r: *Renderer, res: Dict, depth: u32) bool {
        var left: usize = 4096;
        var truncated = false;
        const v = r.pageBlendsRec(res, depth, &left, &truncated);
        // Si se alcanzó el tope de profundidad o presupuesto, no retener falsos negativos entre páginas.
        if (truncated) r.blend_seen.clearRetainingCapacity();
        return v;
    }

    fn pageBlendsRec(r: *Renderer, res: Dict, depth: u32, left: *usize, truncated: *bool) bool {
        if (depth > 16 or left.* == 0) {
            truncated.* = true;
            return false;
        }
        left.* -= 1;
        const doc = r.doc;
        if (doc.getDictKey(res, "ExtGState").getDict()) |egs| for (egs.entries) |e| {
            const gd = doc.resolve(e.val).getDict() orelse continue;
            const k = Ctx.blendMode(doc, doc.getDictKey(gd, "BM")) orelse continue;
            if (k != .normal and k != .multiply) return true;
        };
        if (doc.getDictKey(res, "XObject").getDict()) |xo| for (xo.entries) |e| {
            if (left.* == 0) {
                truncated.* = true;
                return false;
            }
            const s = switch (doc.resolve(e.val)) {
                .stream => |x| x,
                else => continue,
            };
            if (!doc.getDictKey(s.dict, "Subtype").isName("Form")) continue;
            if (doc.getDictKey(s.dict, "Group").getDict()) |g| {
                if (doc.getDictKey(g, "S").isName("Transparency") and Ctx.isolatedGroup(doc, g)) continue;
            }
            const fr = doc.getDictKey(s.dict, "Resources").getDict() orelse continue;
            if (fr.entries.len == 0) continue;
            const key = @intFromPtr(fr.entries.ptr);
            const seen = r.blend_seen.getOrPut(r.gpa, key) catch continue;
            if (!seen.found_existing) {
                seen.value_ptr.* = false; // (corta ciclos)
                const v = r.pageBlendsRec(fr, depth + 1, left, truncated);
                r.blend_seen.put(r.gpa, key, v) catch {};
                if (v) return true;
            } else if (seen.value_ptr.*) return true;
        };
        if (doc.getDictKey(res, "Font").getDict()) |fd| for (fd.entries) |e| {
            if (left.* == 0) {
                truncated.* = true;
                return false;
            }
            const f = doc.resolve(e.val).getDict() orelse continue;
            if (!doc.getDictKey(f, "Subtype").isName("Type3")) continue;
            const fr = doc.getDictKey(f, "Resources").getDict() orelse continue;
            if (fr.entries.len == 0) continue;
            const key = @intFromPtr(fr.entries.ptr);
            const seen = r.blend_seen.getOrPut(r.gpa, key) catch continue;
            if (!seen.found_existing) {
                seen.value_ptr.* = false; // (corta ciclos y DAGs exponenciales en Type3)
                const v = r.pageBlendsRec(fr, depth + 1, left, truncated);
                r.blend_seen.put(r.gpa, key, v) catch {};
                if (v) return true;
            } else if (seen.value_ptr.*) return true;
        };
        if (doc.getDictKey(res, "Pattern").getDict()) |pd| for (pd.entries) |e| {
            if (left.* == 0) {
                truncated.* = true;
                return false;
            }
            const pdict = doc.resolve(e.val).getDict() orelse continue;
            const ptype = doc.getInt(pdict, "PatternType", 1);
            if (ptype == 2) {
                if (doc.getDictKey(pdict, "ExtGState").getDict()) |gd| {
                    if (Ctx.blendMode(doc, doc.getDictKey(gd, "BM"))) |k| {
                        if (k != .normal and k != .multiply) return true;
                    }
                }
                continue;
            }
            const pr = doc.getDictKey(pdict, "Resources").getDict() orelse continue;
            if (pr.entries.len == 0) continue;
            const key = @intFromPtr(pr.entries.ptr);
            const seen = r.blend_seen.getOrPut(r.gpa, key) catch continue;
            if (!seen.found_existing) {
                seen.value_ptr.* = false;
                const v = r.pageBlendsRec(pr, depth + 1, left, truncated);
                r.blend_seen.put(r.gpa, key, v) catch {};
                if (v) return true;
            } else if (seen.value_ptr.*) return true;
        };
        return false;
    }

    /// Apariencias (/AP /N) de las anotaciones de la página, encima del contenido y en su orden
    /// (ISO 32000-1, 12.5.5). Un fallo en una no impide las demás. Las que no traen apariencia no
    /// se dibujan.
    pub fn drawAnnots(r: *Renderer, pix: *Pixmap, page: docm.PageInfo, m: Matrix) void {
        const MAX_ANNOTS: usize = 65_536;
        const list = r.doc.getDictKey(page.dict, "Annots").getArray() orelse return;
        const n = @min(list.len, MAX_ANNOTS);
        for (list[0..n]) |ao| {
            if (r.forms_left == 0) break;
            const a = r.doc.resolve(ao).getDict() orelse continue;
            r.drawAnnot(pix, page, m, a) catch |e| dbg("anotación: {s}", .{@errorName(e)});
        }
    }

    fn drawAnnot(r: *Renderer, pix: *Pixmap, page: docm.PageInfo, m: Matrix, a: Dict) !void {
        const doc = r.doc;
        // Hidden (2) y NoView (32); las ventanas emergentes no son parte de la página
        if (doc.getInt(a, "F", 0) & (2 | 32) != 0) return;
        if (doc.getDictKey(a, "Subtype").isName("Popup")) return;
        if (a.get("OC")) |oc| if (!r.ocVisible(oc)) return;
        const ap = doc.getDictKey(a, "AP").getDict() orelse return;
        var n = doc.getDictKey(ap, "N");
        if (n == .dict) {
            // una apariencia por estado: la de /AS
            const st = doc.getDictKey(a, "AS").getName() orelse return;
            n = doc.getDictKey(n.dict, st);
        }
        const s = switch (n) {
            .stream => |x| x,
            else => return,
        };
        if (s.dict.get("OC")) |oc| if (!r.ocVisible(oc)) return;
        const rect = Ctx.readRect(doc, a.get("Rect") orelse return) orelse return;
        const bbox = Ctx.readRect(doc, s.dict.get("BBox") orelse return) orelse return;
        var ctx = Ctx.init(r, pix, page.resources, m);
        defer ctx.finish();
        ctx.gs.clip_box = pix.r;
        // la caja que envuelve a la BBox ya transformada por la matriz de la forma se lleva a
        // /Rect; drawForm aplica después esa misma matriz
        const q = ctx.formMatrix(s.dict).transformRect(bbox);
        const w = q.x1 - q.x0;
        const h = q.y1 - q.y0;
        if (!(w > 0) or !(h > 0)) return;
        const fit = Matrix.translate(-q.x0, -q.y0)
            .mul(Matrix.scaling((rect.x1 - rect.x0) / w, (rect.y1 - rect.y0) / h))
            .mul(Matrix.translate(rect.x0, rect.y0));
        ctx.gs.ctm = fit.mul(m);
        if (!ctx.gs.ctm.isFinite()) return;
        try ctx.drawForm(s);
        try ctx.preDirect();
    }
};

const MAXARGS = 48;

const Arg = union(enum) {
    num: f64,
    name: []const u8, // en bruto
    lit: []const u8,
    hex: []const u8,
    obj: Obj,
};

const TextObj = struct {
    tm: Matrix = .{},
    tlm: Matrix = .{},
};

pub const Ctx = struct {
    const StackEntry = struct {
        gs: GState,
        repeat: u32 = 1,
    };

    const ClipEdgePx = struct {
        x: i32,
        y: i32,
        m: u8,
        bg: [4]u8,
    };

    const ClipEdgeScope = struct {
        q_depth: usize,
        dst: *Pixmap,
        clip_mask: *Mask,
        edges: []ClipEdgePx,
    };

    const MAX_CLIP_SCOPE_EDGES: usize = 65_536;
    const MAX_CLIP_SCOPE_TOTAL: usize = 262_144;

    r: *Renderer,
    dst: *Pixmap,
    res: Dict,
    gs: GState,
    stack: std.ArrayList(StackEntry) = .empty,
    /// Profundidad lógica de `q/Q` (contando repeticiones RLE de `StackEntry.repeat`).
    q_depth: usize = 0,
    /// Ámbitos de borde de recorte activo para evitar conflación de antialiasing entre múltiples pintados.
    clip_scopes: std.ArrayList(ClipEdgeScope) = .empty,
    clip_edge_total: usize = 0,
    /// `q` que superaron MAX_Q_DEPTH (para emparejar los `Q` correspondientes sin perder el equilibrio)
    q_overflow: u32 = 0,
    base: Matrix,
    t: TextObj = .{},
    /// contornos de los glifos mostrados con los modos de texto 4 a 7 desde BT (text.clipGlyph)
    text_clip: ?raster.Edges = null,
    pending_clip: ?raster.FillRule = null,
    scratch: std.heap.ArenaAllocator,
    args: [MAXARGS]Arg = undefined,
    nargs: usize = 0,
    /// Fuente Type 3 en curso (para no recursar sin fin).
    t3_depth: u32 = 0,
    center_mode: bool = false,
    /// rectángulo (usuario, con gs.ctm) del relleno en curso, si lo es
    fill_rect: ?Rect = null,
    /// recortes por centro de píxel (sin suavizar): copias de mosaico contiguas sin costuras
    clip_center: bool = false,
    /// recortes que encogen con rellenos opacos entre ellos, sin q/Q (recorte.zig); lo que no
    /// sea eso lo termina antes (onionEnd)
    onion: ?*recorte.Onion = null,
    /// caché de Tf: último nombre de fuente y su fuente
    tf_name: [32]u8 = undefined,
    tf_len: usize = std.math.maxInt(usize),
    tf_res: usize = 0,
    tf_font: ?*text.Font = null,
    /// Repeticiones contiguas idénticas de un mismo pintado sólido `.normal` colapsadas en `execTokens`.
    paint_repeat: u32 = 1,
    mc_depth: u32 = 0,
    oc_hide_at: u32 = 0,
    /// caché de /DefaultGray, /DefaultRGB y /DefaultCMYK de `c.res` (ISO 32000-1 §8.6.5.6)
    has_default_cs: bool = false,
    /// ¿define `c.res /ExtGState` algún estado con transparencia, mezcla o SMask?
    has_transp_gs: bool = false,
    /// Dentro del `BT..ET` en curso, ¿puede aparecer `gs`, `Q` o `Do`? (Por defecto `true`.)
    bt_has_gs: bool = true,
    def_gray: ?*const CS = null,
    def_rgb: ?*const CS = null,
    def_cmyk: ?*const CS = null,
    /// el contenido es de un grupo de transparencia con /K true (knockout.zig)
    ko: ?*knockout.Ko = null,
    /// dentro de un objeto de texto BT..ET
    in_text: bool = false,
    /// fuerza rasterización `.solape` en trazos finos repasados sobre sí mismos
    force_solape: bool = false,
    /// color CMYK de origen para `FillSink` dentro de un grupo aislado `/CS /DeviceCMYK`
    cmyk_fill: ?[4]f32 = null,
    /// grupo de knockout implícito de objeto de texto (/TK true con transparencia o mezcla, §9.3.8)
    text_ko: ?TextKo = null,
    /// knockout completo de objeto de texto (/TK true con cambios de opacidad/mezcla dentro de BT..ET)
    text_ko_full: ?TextKoFull = null,

    const TextKoFull = struct {
        back: Pixmap,
        slot: Renderer.GroupBuf,
        ko: knockout.Ko,
    };

    const TextKo = struct {
        dst: *Pixmap,
        pix: Pixmap,
        slot: Renderer.GroupBuf,
        dev: IRect,
        ca: f64,
        CA: f64,
        blend: Blend,
        tr: u8,
        smask: ?*Clip,
        smask_pend: ?SmaskPend,
        clip: ?*Clip,
        clip_pend: ?*ClipPend,
        clip_rect: ?Rect,
        cvx: ?*const Cvx,
    };

    pub inline fn ocHidden(c: *const Ctx) bool {
        return c.oc_hide_at != 0;
    }

    fn beginMarkedContent(c: *Ctx) void {
        c.mc_depth += 1;
        if (c.oc_hide_at != 0 or c.nargs < 2) return;
        if (c.args[c.nargs - 2] != .name) return;
        const tag = c.decodeName(c.args[c.nargs - 2].name);
        if (!std.mem.eql(u8, tag, "OC")) return;
        const prop_obj: Obj = switch (c.args[c.nargs - 1]) {
            .name => |raw| c.resource("Properties", c.decodeName(raw)) orelse return,
            .obj => |o| o,
            else => return,
        };
        if (!c.r.ocVisible(prop_obj)) c.oc_hide_at = c.mc_depth;
    }

    pub fn resHasTranspGs(doc: *Doc, res: Dict) bool {
        if (res.entries.len == 0) return false;
        const o = res.get("ExtGState") orelse return false;
        const egs = doc.resolve(o).getDict() orelse return false;
        for (egs.entries) |e| {
            const gd = doc.resolve(e.val).getDict() orelse continue;
            if (doc.getDictKey(gd, "ca").asNum()) |v| if (v < 1.0) return true;
            if (doc.getDictKey(gd, "CA").asNum()) |v| if (v < 1.0) return true;
            if (setsBlend(doc, gd)) return true;
            if (doc.getDictKey(gd, "SMask").getDict() != null) return true;
        }
        return false;
    }

    pub fn init(r: *Renderer, dst: *Pixmap, res: Dict, ctm: Matrix) Ctx {
        var has_def = false;
        const has_tr_gs = resHasTranspGs(r.doc, res);
        if (res.entries.len > 0) {
            if (res.get("ColorSpace")) |o| {
                if (r.doc.resolve(o).getDict()) |rcs| {
                    has_def = rcs.get("DefaultGray") != null or rcs.get("DefaultRGB") != null or rcs.get("DefaultCMYK") != null;
                }
            }
        }
        return .{
            .r = r,
            .dst = dst,
            .res = res,
            .gs = .{ .ctm = ctm, .clip_box = dst.r },
            .base = ctm,
            .scratch = std.heap.ArenaAllocator.init(r.gpa),
            .has_default_cs = has_def,
            .has_transp_gs = has_tr_gs,
        };
    }

    /// Libera todo lo que retiene el contexto.
    pub fn finish(c: *Ctx) void {
        c.dropTextKo();
        c.onionEnd() catch {};
        c.dropTextClip();
        c.resolveAllClipScopes();
        c.q_overflow = 0;
        while (c.stack.items.len > 0) c.popState();
        c.releaseState(&c.gs);
        c.clip_scopes.deinit(c.r.gpa);
        c.stack.deinit(c.r.gpa);
        c.scratch.deinit();
    }

    fn dropTextKo(c: *Ctx) void {
        c.endTextKoFull();
        if (c.text_ko) |*tk| {
            c.flushSplats();
            c.dst = tk.dst;
            c.gs.ca = tk.ca;
            c.gs.CA = tk.CA;
            c.gs.blend = tk.blend;
            c.gs.smask = tk.smask;
            c.gs.smask_pend = tk.smask_pend;
            c.gs.clip = tk.clip;
            c.gs.clip_pend = tk.clip_pend;
            c.gs.clip_rect = tk.clip_rect;
            c.gs.cvx = tk.cvx;
            c.r.returnGroupPix(&tk.pix, tk.slot);
            c.text_ko = null;
        }
    }

    noinline fn beginTextKoFull(c: *Ctx, dev: IRect) !void {
        const r = c.r;
        if (r.text_ko_px_budget < dev.area()) return;
        try c.onionEnd();
        try c.preDirect();
        c.flushSplats();
        c.recBad();
        c.dst.markFBad();
        r.canvasReady(c.dst);
        var bp = try r.borrowBackdropPix(dev);
        errdefer r.returnBackdropPix(&bp.pix, bp.slot);
        r.text_ko_px_budget -|= dev.area();
        const x0: usize = @intCast((dev.x0 - c.dst.r.x0) * 4);
        const wb = dev.w() * 4;
        var y = dev.y0;
        while (y < dev.y1) : (y += 1) @memcpy(bp.pix.row(y), c.dst.row(y)[x0..][0..wb]);
        c.text_ko_full = .{ .back = bp.pix, .slot = bp.slot, .ko = .{} };
        c.text_ko_full.?.ko.back = &c.text_ko_full.?.back;
        c.ko = &c.text_ko_full.?.ko;
    }

    noinline fn endTextKoFull(c: *Ctx) void {
        if (c.text_ko_full) |*tkf| {
            c.flushSplats();
            if (c.ko == &tkf.ko) c.ko = null;
            tkf.ko.deinit(c.r.gpa);
            c.r.returnBackdropPix(&tkf.back, tkf.slot);
            c.text_ko_full = null;
        }
    }

    noinline fn upgradeTextKoToFull(c: *Ctx) void {
        if (c.text_ko == null) return;
        const r = c.r;
        const dev = c.text_ko.?.dev;
        if (c.text_ko_full != null or r.text_ko_px_budget < dev.area()) {
            c.flushTextKo();
            return;
        }
        // `tk.dst` aún guarda el fondo previo al BT; copiarlo antes de volcar `tk.pix`.
        const orig_dst = c.text_ko.?.dst;
        r.canvasReady(orig_dst);
        var bp = r.borrowBackdropPix(dev) catch {
            c.flushTextKo();
            return;
        };
        r.text_ko_px_budget -|= dev.area();
        const x0: usize = @intCast((dev.x0 - orig_dst.r.x0) * 4);
        const wb = dev.w() * 4;
        var y = dev.y0;
        while (y < dev.y1) : (y += 1) @memcpy(bp.pix.row(y), orig_dst.row(y)[x0..][0..wb]);
        c.flushTextKo();
        c.text_ko_full = .{ .back = bp.pix, .slot = bp.slot, .ko = .{} };
        c.text_ko_full.?.ko.back = &c.text_ko_full.?.back;
        c.ko = &c.text_ko_full.?.ko;
    }

    noinline fn beginTextKo(c: *Ctx, dev: IRect) !void {
        if (c.r.group_pix_left == 0 or c.r.group_px_budget == 0) return;
        try c.onionEnd();
        try c.preDirect();
        c.flushSplats();
        c.recBad();
        const gp = try c.r.borrowGroupPix(dev);
        c.r.group_pix_left -= 1;
        c.r.group_px_budget -|= @max(dev.area() / 16, 1024);
        c.text_ko = .{
            .dst = c.dst,
            .pix = gp.pix,
            .slot = gp.slot,
            .dev = dev,
            .ca = c.gs.ca,
            .CA = c.gs.CA,
            .blend = c.gs.blend,
            .tr = c.gs.tr,
            .smask = c.gs.smask,
            .smask_pend = c.gs.smask_pend,
            .clip = c.gs.clip,
            .clip_pend = c.gs.clip_pend,
            .clip_rect = c.gs.clip_rect,
            .cvx = c.gs.cvx,
        };
        c.dst = &c.text_ko.?.pix;
        c.gs.ca = 1;
        c.gs.CA = 1;
        c.gs.blend = .normal;
        c.gs.smask = null;
        c.gs.smask_pend = null;
        c.gs.clip = null;
        c.gs.clip_pend = null;
        c.gs.clip_rect = null;
        c.gs.cvx = null;
    }

    noinline fn flushTextKo(c: *Ctx) void {
        if (c.text_ko == null) return;
        c.flushSplats();
        var tk = c.text_ko.?;
        c.text_ko = null;
        c.dst = tk.dst;
        c.gs.ca = tk.ca;
        c.gs.CA = tk.CA;
        c.gs.blend = tk.blend;
        c.gs.smask = tk.smask;
        c.gs.smask_pend = tk.smask_pend;
        c.gs.clip = tk.clip;
        c.gs.clip_pend = tk.clip_pend;
        c.gs.clip_rect = tk.clip_rect;
        c.gs.cvx = tk.cvx;
        const alpha = if (tk.tr == 1 or tk.tr == 5) tk.CA else tk.ca;
        c.r.canvasReady(c.dst);
        c.compositeTexture(&tk.pix, Matrix{}, tk.dev, alpha);
        c.r.returnGroupPix(&tk.pix, tk.slot);
    }

    fn dropTextClip(c: *Ctx) void {
        if (c.text_clip) |*e| e.deinit(c.r.gpa);
        c.text_clip = null;
    }

    inline fn beginText(c: *Ctx) void {
        if (c.text_ko != null) {
            @branchHint(.unlikely);
            c.flushTextKo();
        }
        if (c.text_ko_full != null) {
            @branchHint(.unlikely);
            c.endTextKoFull();
        }
        c.in_text = true;
        c.bt_has_gs = true;
        c.t = .{};
        if (c.text_clip != null) {
            @branchHint(.unlikely);
            c.dropTextClip();
        }
    }

    inline fn endText(c: *Ctx) !void {
        c.in_text = false;
        if (c.text_ko != null) {
            @branchHint(.unlikely);
            c.flushTextKo();
        }
        if (c.text_ko_full != null) {
            @branchHint(.unlikely);
            c.endTextKoFull();
        }
        if (c.text_clip != null) {
            @branchHint(.unlikely);
            try c.applyTextClip();
        }
    }

    /// ET tras glifos en los modos 4 a 7: el recorte se corta con la unión de sus contornos. Si
    /// ninguno tenía contorno (espacios) no hay text_clip y, como dice la norma (ISO 32000,
    /// 9.3.6), no se recorta.
    noinline fn applyTextClip(c: *Ctx) !void {
        defer c.dropTextClip();
        try c.onionEnd();
        c.r.first_clip.valid = false;
        try c.clipEdges(&c.text_clip.?, .nonzero);
    }

    fn retainState(g: *GState) void {
        if (g.clip) |k| k.rc += 1;
        if (g.clip_pend) |p| p.rc += 1;
        if (g.smask) |k| k.rc += 1;
    }

    pub fn releaseClip(c: *Ctx, k: ?*Clip) void {
        const cl = k orelse return;
        cl.rc -= 1;
        if (cl.rc == 0) {
            cl.mask.deinit(c.r.gpa);
            c.r.gpa.destroy(cl);
        }
    }

    pub fn releaseClipPend(c: *Ctx, p: ?*ClipPend) void {
        const cp = p orelse return;
        cp.rc -= 1;
        if (cp.rc == 0) {
            cp.edges.deinit(c.r.gpa);
            if (cp.mask) |m| m.deinit(c.r.gpa);
            c.releaseClip(cp.full_clip);
            c.r.gpa.destroy(cp);
        }
    }

    fn releaseState(c: *Ctx, g: *GState) void {
        c.releaseClip(g.clip);
        c.releaseClipPend(g.clip_pend);
        c.releaseClip(g.smask);
        g.clip = null;
        g.clip_pend = null;
        g.clip_rect = null;
        g.clip_rect_center = false;
        g.smask = null;
        g.smask_pend = null;
    }

    /// Algo se dibuja en el destino sin pasar por un relleno liso: la grabación no sirve.
    pub fn recBad(c: *Ctx) void {
        var it = c.r.rec;
        while (it) |rc| : (it = rc.parent) {
            if (rc.dst == c.dst) rc.bad = true;
        }
    }

    /// ¿Se está grabando lo que se pinta en c.dst?
    fn recording(c: *const Ctx) bool {
        var it = c.r.rec;
        while (it) |rc| : (it = rc.parent) {
            if (rc.dst == c.dst) return true;
        }
        return false;
    }

    /// ¿Hay máscara suave (dibujada o pendiente)?
    pub fn hasSmask(c: *const Ctx) bool {
        return c.gs.smask != null or c.gs.smask_pend != null;
    }

    /// Máscara suave válida al menos en `need` (dispositivo). La primera vez se dibuja solo esa
    /// zona; si luego hace falta otra, se dibuja la región entera (dos veces como mucho).
    pub fn smaskFor(c: *Ctx, need_in: IRect) ?*const canvas.Mask {
        const p = c.gs.smask_pend orelse return if (c.gs.smask) |k| k.mask else null;
        const need = need_in.intersect(p.region);
        var reg = need;
        if (c.gs.smask) |k| {
            if (need.isEmpty() or k.mask.r.containsRect(need)) return k.mask;
            reg = p.region;
        }
        const tsm = tnow();
        defer profAdd(5, tnow() - tsm);
        const r = c.r;
        const sm_key = if (r.os == 1.0 and !r.point_blend and !c.center_mode and r.depth <= 4)
            smaskCacheKey(r.doc, p.smd, p.ctm, p.res, r.ss, r.avg_all, r.alpha_only, r.shape_only)
        else
            null;
        var nk: ?*Clip = null;
        if (sm_key) |key| {
            for (r.smask_cache[0..r.smask_cache_n]) |ent| {
                if (std.meta.eql(ent.key, key) and ent.clip.mask.r.containsRect(reg)) {
                    ent.clip.rc += 1;
                    nk = ent.clip;
                    break;
                }
            }
        }
        if (nk == null) {
            nk = c.makeSoftMask(p.smd, p.ctm, reg, p.res) catch null;
            if (nk) |built| {
                const budgets_ok = r.forms_left > 0 and r.nested_px_budget > 0 and r.smask_px_budget > 0 and r.group_px_budget > 0 and r.smasks_left > 0;
                if (sm_key) |key| if (!built.mask.r.isEmpty() and budgets_ok) {
                    const sz = built.mask.data.len;
                    var replaced = false;
                    for (r.smask_cache[0..r.smask_cache_n]) |*ent| {
                        if (std.meta.eql(ent.key, key)) {
                            const old_sz = ent.clip.mask.data.len;
                            if (r.smask_cache_bytes -| old_sz +| sz <= (16 << 20)) {
                                if (ent.clip.rc <= 1) {
                                    ent.clip.mask.deinit(r.gpa);
                                    r.gpa.destroy(ent.clip);
                                } else {
                                    ent.clip.rc -= 1;
                                }
                                built.rc += 1;
                                ent.clip = built;
                                r.smask_cache_bytes = r.smask_cache_bytes -| old_sz +| sz;
                            }
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced and r.smask_cache_n < r.smask_cache.len and r.smask_cache_bytes +| sz <= (16 << 20)) {
                        built.rc += 1;
                        r.smask_cache[r.smask_cache_n] = .{ .key = key, .clip = built };
                        r.smask_cache_n += 1;
                        r.smask_cache_bytes +|= sz;
                    }
                };
            }
        }
        c.releaseClip(c.gs.smask);
        c.gs.smask = nk;
        // región entera dibujada, fallo o presupuesto agotado: nada más pendiente
        if (nk == null or reg.eql(p.region) or (nk.?.mask.r.isEmpty() and !reg.isEmpty())) c.gs.smask_pend = null;
        return if (nk) |k| k.mask else null;
    }

    fn f64BitEql(a: f64, b: f64) bool {
        return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
    }

    fn matrixBitEql(a: Matrix, b: Matrix) bool {
        return f64BitEql(a.a, b.a) and f64BitEql(a.b, b.b) and f64BitEql(a.c, b.c) and
            f64BitEql(a.d, b.d) and f64BitEql(a.e, b.e) and f64BitEql(a.f, b.f);
    }

    fn paintStateBitEql(a: *const PaintState, b: *const PaintState) bool {
        if (a.cs != b.cs) return false;
        if (a.pat != .null or b.pat != .null) return false;
        for (a.c, b.c) |x, y| if (!f64BitEql(x, y)) return false;
        return true;
    }

    fn rectOptBitEql(a: ?Rect, b: ?Rect) bool {
        if (a == null or b == null) return a == null and b == null;
        const ra = a.?;
        const rb = b.?;
        return f64BitEql(ra.x0, rb.x0) and f64BitEql(ra.y0, rb.y0) and f64BitEql(ra.x1, rb.x1) and f64BitEql(ra.y1, rb.y1);
    }

    fn gstateBitEql(a: *const GState, b: *const GState) bool {
        if (!matrixBitEql(a.ctm, b.ctm)) return false;
        if (a.clip != b.clip or a.clip_pend != b.clip_pend or a.clip_rect_center != b.clip_rect_center) return false;
        if (!a.clip_box.eql(b.clip_box) or !rectOptBitEql(a.clip_rect, b.clip_rect)) return false;
        if (!paintStateBitEql(&a.fill, &b.fill) or !paintStateBitEql(&a.stroke, &b.stroke)) return false;
        if (!f64BitEql(a.lw, b.lw) or a.cap != b.cap or a.join != b.join or !f64BitEql(a.miter, b.miter)) return false;
        if (a.dash.ptr != b.dash.ptr or a.dash.len != b.dash.len or !f64BitEql(a.dash_phase, b.dash_phase)) return false;
        if (!f64BitEql(a.ca, b.ca) or !f64BitEql(a.CA, b.CA) or a.ais != b.ais or a.blend != b.blend) return false;
        if (a.smask != b.smask or a.smask_pend != null or b.smask_pend != null or a.cvx != b.cvx) return false;
        if (a.font != b.font or !f64BitEql(a.fsize, b.fsize) or !f64BitEql(a.tc, b.tc) or !f64BitEql(a.tw, b.tw) or
            !f64BitEql(a.th, b.th) or !f64BitEql(a.tl, b.tl) or !f64BitEql(a.rise, b.rise) or a.tr != b.tr) return false;
        return true;
    }

    fn pushState(c: *Ctx) !void {
        var g = c.gs;
        retainState(&g);
        try c.stack.append(c.r.gpa, .{ .gs = g, .repeat = 1 });
        c.q_depth += 1;
    }

    fn popState(c: *Ctx) void {
        const entry = c.stack.pop() orelse return;
        c.q_depth -|= 1;
        if (c.clip_scopes.items.len > 0) c.resolveClipScopes(c.q_depth);
        c.releaseState(&c.gs);
        c.gs = entry.gs;
    }

    fn pushStatePdf(c: *Ctx) !void {
        if (c.q_overflow == 0 and c.stack.items.len > 0) {
            const top = &c.stack.items[c.stack.items.len - 1];
            if (top.repeat < std.math.maxInt(u32) and gstateBitEql(&top.gs, &c.gs)) {
                top.repeat += 1;
                c.q_depth += 1;
                return;
            }
        }
        if (c.stack.items.len >= MAX_Q_DEPTH) {
            c.q_overflow +|= 1;
            return;
        }
        try c.pushState();
    }

    fn popStatePdf(c: *Ctx) void {
        if (c.q_overflow > 0) {
            c.q_overflow -= 1;
            return;
        }
        if (c.stack.items.len > 0) {
            const top = &c.stack.items[c.stack.items.len - 1];
            if (top.repeat > 1) {
                top.repeat -= 1;
                c.q_depth -|= 1;
                if (c.clip_scopes.items.len > 0) c.resolveClipScopes(c.q_depth);
                var g = top.gs;
                retainState(&g);
                c.releaseState(&c.gs);
                c.gs = g;
                return;
            }
        }
        c.popState();
    }

    noinline fn activateClipEdgeScope(c: *Ctx, k: *Clip) !bool {
        if (k.scope_ctx != c) return false;
        k.scope_ctx = null;
        const r = c.r;
        if (k.scope_dst != c.dst or k.scope_active) return false;
        if (c.onion != null or c.text_ko != null or c.ko != null) return false;
        if (r.alpha_only or r.shape_only or r.ss != 1 or r.avg_all) return false;
        if (c.center_mode or c.clip_center or r.rec != null or c.dst.fdata != null or c.dst.dither) return false;
        const m = k.mask;
        const ov = m.r.intersect(c.dst.r);
        if (ov.isEmpty()) return false;
        const mw = m.r.w();
        const ovw = ov.w();
        var cnt: usize = 0;
        var y = ov.y0;
        while (y < ov.y1) : (y += 1) {
            const my: usize = @intCast(y - m.r.y0);
            const mx0: usize = @intCast(ov.x0 - m.r.x0);
            const row = m.data[my * mw + mx0 ..][0..ovw];
            for (row) |v| {
                if (v > 0 and v < 255) cnt += 1;
            }
            if (cnt > MAX_CLIP_SCOPE_EDGES) return false;
        }
        if (cnt == 0 or c.clip_edge_total + cnt > MAX_CLIP_SCOPE_TOTAL) return false;
        r.canvasReady(c.dst);
        c.flushSplats();
        if (r.defer_dst) |dd| {
            if (dd == c.dst) try r.flushDeferred();
        }
        const edges = try r.gpa.alloc(ClipEdgePx, cnt);
        errdefer r.gpa.free(edges);
        try c.clip_scopes.ensureUnusedCapacity(r.gpa, 1);
        var idx: usize = 0;
        y = ov.y0;
        while (y < ov.y1) : (y += 1) {
            const my: usize = @intCast(y - m.r.y0);
            const mx0: usize = @intCast(ov.x0 - m.r.x0);
            const mrow = m.data[my * mw + mx0 ..][0..ovw];
            const drow = c.dst.row(y);
            const dx0: usize = @intCast((ov.x0 - c.dst.r.x0) * 4);
            for (mrow, 0..) |*vp, i| {
                const v = vp.*;
                if (v > 0 and v < 255) {
                    const doff = dx0 + i * 4;
                    edges[idx] = .{
                        .x = ov.x0 + @as(i32, @intCast(i)),
                        .y = y,
                        .m = v,
                        .bg = drow[doff..][0..4].*,
                    };
                    idx += 1;
                    vp.* = 255;
                }
            }
        }
        c.clip_scopes.appendAssumeCapacity(.{
            .q_depth = k.scope_q,
            .dst = c.dst,
            .clip_mask = m,
            .edges = edges,
        });
        c.clip_edge_total += cnt;
        k.scope_active = true;
        return true;
    }

    fn resolveOneClipScope(c: *Ctx, sc: ClipEdgeScope) void {
        defer {
            c.clip_edge_total -|= sc.edges.len;
            c.r.gpa.free(sc.edges);
        }
        c.r.canvasReady(sc.dst);
        c.flushSplats();
        if (c.r.defer_dst) |dd| {
            if (dd == sc.dst) c.r.flushDeferred() catch {};
        }
        for (sc.edges) |e| {
            if (sc.dst.dirty) |drt| drt[@intCast(e.y - sc.dst.r.y0)] = 1;
            const drow = sc.dst.row(e.y);
            const doff: usize = @intCast((e.x - sc.dst.r.x0) * 4);
            const m: u32 = e.m;
            const im: u32 = 255 - m;
            inline for (0..4) |ch| {
                const fg: u32 = drow[doff + ch];
                const bg: u32 = e.bg[ch];
                drow[doff + ch] = @intCast((fg * m + bg * im + 127) / 255);
            }
        }
    }

    noinline fn resolveClipScopes(c: *Ctx, target_q: usize) void {
        while (c.clip_scopes.items.len > 0) {
            const last = c.clip_scopes.items[c.clip_scopes.items.len - 1];
            if (last.q_depth <= target_q) break;
            _ = c.clip_scopes.pop();
            c.resolveOneClipScope(last);
        }
    }

    noinline fn resolveAllClipScopes(c: *Ctx) void {
        while (c.clip_scopes.pop()) |sc| {
            c.resolveOneClipScope(sc);
        }
    }

    noinline fn rollbackClipEdgeScope(c: *Ctx, mask: *Mask) void {
        if (c.clip_scopes.items.len == 0) return;
        const last = c.clip_scopes.items[c.clip_scopes.items.len - 1];
        if (last.clip_mask != mask) return;
        _ = c.clip_scopes.pop();
        const mw = mask.r.w();
        for (last.edges) |e| {
            const my: usize = @intCast(e.y - mask.r.y0);
            const mx: usize = @intCast(e.x - mask.r.x0);
            mask.data[my * mw + mx] = e.m;
        }
        c.resolveOneClipScope(last);
    }

    fn fillClipMaskSolid(dst: *Pixmap, mask: ?*const Mask, reg: IRect, rgb: [3]f32) void {
        const px = [4]u8{
            if (std.math.isFinite(rgb[0])) @intFromFloat(std.math.clamp(rgb[0] * 255 + 0.5, 0, 255)) else 0,
            if (std.math.isFinite(rgb[1])) @intFromFloat(std.math.clamp(rgb[1] * 255 + 0.5, 0, 255)) else 0,
            if (std.math.isFinite(rgb[2])) @intFromFloat(std.math.clamp(rgb[2] * 255 + 0.5, 0, 255)) else 0,
            255,
        };
        const u32_val: u32 = @bitCast(px);
        const ov = if (mask) |m| reg.intersect(m.r) else reg;
        if (ov.isEmpty()) return;
        if (dst.dirty) |drt| {
            const y0i: usize = @intCast(ov.y0 - dst.r.y0);
            @memset(drt[y0i .. y0i + ov.h()], 1);
        }
        const ovw = ov.w();
        var y = ov.y0;
        if (mask) |m| {
            const mw = m.r.w();
            while (y < ov.y1) : (y += 1) {
                const my: usize = @intCast(y - m.r.y0);
                const mx0: usize = @intCast(ov.x0 - m.r.x0);
                const mrow = m.data[my * mw + mx0 ..][0..ovw];
                const drow = dst.row(y);
                const dx0: usize = @intCast((ov.x0 - dst.r.x0) * 4);
                var i: usize = 0;
                while (i < ovw) : (i += 1) {
                    const mv = mrow[i];
                    if (mv == 0) continue;
                    const doff = dx0 + i * 4;
                    if (mv == 255) {
                        drow[doff..][0..4].* = px;
                    } else {
                        const mu: u32 = mv;
                        const im: u32 = 255 - mu;
                        inline for (0..4) |ch| {
                            drow[doff + ch] = @intCast((@as(u32, px[ch]) * mu + @as(u32, drow[doff + ch]) * im + 127) / 255);
                        }
                    }
                }
            }
        } else {
            while (y < ov.y1) : (y += 1) {
                const drow = dst.row(y);
                const dx0: usize = @intCast((ov.x0 - dst.r.x0) * 4);
                const words: []align(1) u32 = std.mem.bytesAsSlice(u32, drow[dx0 .. dx0 + ovw * 4]);
                @memset(words, u32_val);
            }
        }
    }

    /// Estado heredado por un contexto hijo (formularios): copia con referencias propias.
    pub fn childState(c: *Ctx) GState {
        var g = c.gs;
        retainState(&g);
        return g;
    }

    // ------------------------------------------------------------ operandos

    fn push(c: *Ctx, a: Arg) void {
        if (c.nargs == MAXARGS) {
            std.mem.copyForwards(Arg, c.args[0 .. MAXARGS - 1], c.args[1..MAXARGS]);
            c.nargs -= 1;
        }
        c.args[c.nargs] = a;
        c.nargs += 1;
    }

    fn num(c: *Ctx, i: usize) f64 {
        if (i >= c.nargs) return 0;
        return switch (c.args[i]) {
            .num => |v| v,
            .obj => |o| o.asNum() orelse 0,
            else => 0,
        };
    }

    /// Operando i contando desde el final (0 = el último).
    fn numBack(c: *Ctx, k: usize, of: usize) f64 {
        if (c.nargs < of) return 0;
        return c.num(c.nargs - of + k);
    }

    pub fn lastName(c: *Ctx) ?[]const u8 {
        var i = c.nargs;
        while (i > 0) {
            i -= 1;
            if (c.args[i] == .name) return c.decodeName(c.args[i].name);
        }
        return null;
    }

    fn decodeName(c: *Ctx, raw: []const u8) []const u8 {
        if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
        return syn.decodeName(c.scratch.allocator(), raw) catch raw;
    }

    fn argString(c: *Ctx, a: Arg) []const u8 {
        switch (a) {
            .lit => |raw| {
                if (std.mem.indexOfAny(u8, raw, "\\\r") == null) return raw;
                const buf = c.scratch.allocator().alloc(u8, raw.len) catch return "";
                return buf[0..syn.decodeLiteral(buf, raw)];
            },
            .hex => |raw| {
                const buf = c.scratch.allocator().alloc(u8, raw.len / 2 + 1) catch return "";
                return buf[0..syn.decodeHex(buf, raw)];
            },
            .obj => |o| return o.getString() orelse "",
            else => return "",
        }
    }

    /// La fuente que pondría Tf con el nombre `raw` (en bruto): found = false si la deja como
    /// está. Sin tocar la caché de Tf.
    pub fn resolveFontRaw(c: *Ctx, raw: []const u8) struct { found: bool, font: ?*text.Font } {
        if (c.tf_len == raw.len and raw.len <= c.tf_name.len and c.tf_res == @intFromPtr(c.res.entries.ptr) and std.mem.eql(u8, c.tf_name[0..c.tf_len], raw))
            return .{ .found = true, .font = c.tf_font };
        const fo = c.resource("Font", c.decodeName(raw)) orelse return .{ .found = false, .font = null };
        return .{ .found = true, .font = c.r.getFont(fo) };
    }

    pub fn resource(c: *Ctx, cat: []const u8, name: []const u8) ?Obj {
        const d = c.r.doc.resolve(c.res.get(cat) orelse return null).getDict() orelse return null;
        return d.get(name);
    }

    // ------------------------------------------------------------ bucle principal

    /// Antes de escribir en c.dst sin pasar por fillWith.
    pub fn preDirect(c: *Ctx) !void {
        c.r.first_clip.valid = false;
        try c.onionEnd();
        c.r.canvasReady(c.dst);
        c.flushSplats();
        if (c.r.defer_dst) |dd| {
            if (dd == c.dst) try c.r.flushDeferred();
        }
    }

    pub fn run(c: *Ctx, data: []const u8) anyerror!void {
        const r = c.r;
        // Flujos medianos/grandes sin knockout (p. ej. Forms vectoriales de 1-2 MB o páginas densas):
        // tokenizar en paralelo por trozos de líneas y ejecutar vía `execTokens` (`fastOp` + `pathRun`).
        const t_lex = tnow();
        if (data.len >= (32 << 10) and data.len <= (16 << 20) and c.ko == null and !r.lex_only) {
            if (data.len >= (256 << 10) and parallel.threadCount() > 1) {
                if (try c.runParallelLex(data)) {
                    profAdd(15, tnow() - t_lex);
                    return;
                }
                if (r.depth == 0) image.prefetchPage(r, c.res, c.gs.ctm, c.dst.r, data);
            }
            var list: std.ArrayList(Tok) = .empty;
            defer list.deinit(r.gpa);
            var arena = std.heap.ArenaAllocator.init(r.gpa);
            defer arena.deinit();
            if (lexWindow(r.gpa, data, true, &list, arena.allocator())) |res| {
                if (!res.stop) {
                    try c.execTokens(data, list.items);
                    profAdd(15, tnow() - t_lex);
                    return;
                }
            } else |_| {}
        }
        _ = try c.runWindow(data, true);
        profAdd(15, tnow() - t_lex);
    }

    /// Divide `data` en trozos en saltos de línea, los tokeniza en paralelo con `lexFrom` y los
    /// ejecuta en orden con `execTokens` (resincronizando si algún token cruzó el corte).
    fn runParallelLex(c: *Ctx, data: []const u8) anyerror!bool {
        const MAX_CHUNKS = 8;
        const nchunks: usize = @min(MAX_CHUNKS, @min(parallel.threadCount(), data.len / (128 << 10)));
        if (nchunks < 2) return false;
        var cuts: [MAX_CHUNKS + 1]usize = undefined;
        cuts[0] = 0;
        var nc: usize = 1;
        for (1..nchunks) |k| {
            const target = (data.len * k) / nchunks;
            const nl = std.mem.indexOfAnyPos(u8, data, target, "\n\r") orelse break;
            if (nl + 1 >= data.len) break;
            if (nl + 1 <= cuts[nc - 1]) continue;
            cuts[nc] = nl + 1;
            nc += 1;
        }
        cuts[nc] = data.len;
        if (nc < 2) return false;

        const hgpa = @import("../heap.zig").gpa;
        const Chunk = struct {
            toks: std.ArrayList(Tok) = .empty,
            arena: std.heap.ArenaAllocator = undefined,
            res: LexRes = undefined,
            err: bool = false,
            inited: bool = false,
        };
        var chunks: [MAX_CHUNKS]Chunk = [_]Chunk{.{}} ** MAX_CHUNKS;
        for (0..nc) |k| {
            chunks[k].arena = std.heap.ArenaAllocator.init(hgpa);
            chunks[k].inited = true;
        }
        defer for (0..nc) |k| {
            if (chunks[k].inited) {
                chunks[k].toks.deinit(hgpa);
                chunks[k].arena.deinit();
            }
        };

        const LexJob = struct {
            data: []const u8,
            cuts: *const [MAX_CHUNKS + 1]usize,
            nc: usize,
            chunks: *[MAX_CHUNKS]Chunk,
            fn run(j: *const @This(), k: usize) void {
                const win = j.data[0..j.cuts[k + 1]];
                const ch = &j.chunks[k];
                const g = @import("../heap.zig").gpa;
                const span = j.cuts[k + 1] - j.cuts[k];
                ch.toks.ensureTotalCapacity(g, span / 6) catch {};
                ch.res = lexFrom(g, win, j.cuts[k], null, k + 1 == j.nc, &ch.toks, ch.arena.allocator(), null) catch {
                    ch.err = true;
                    return;
                };
            }
        };
        const job = LexJob{ .data = data, .cuts = &cuts, .nc = nc, .chunks = &chunks };
        parallel.forEach(nc, &job, LexJob.run);

        // Si el primer trozo falló o tiene imagen inline (BI), caer al camino secuencial limpio
        if (chunks[0].err or chunks[0].res.stop) return false;
        if (c.r.depth == 0) {
            var slices: [MAX_CHUNKS][]const Tok = undefined;
            var ns: usize = 0;
            for (0..nc) |k| {
                if (!chunks[k].err and !chunks[k].res.stop) {
                    slices[ns] = chunks[k].toks.items;
                    ns += 1;
                }
            }
            if (ns > 0) image.prefetchFromTokens(c.r, c.res, c.gs.ctm, c.dst.r, data, slices[0..ns]);
        }
        var head: std.ArrayList(Tok) = .empty;
        defer head.deinit(hgpa);
        var harena = std.heap.ArenaAllocator.init(hgpa);
        defer harena.deinit();

        var cur_pos: usize = 0;
        for (0..nc) |k| {
            const ch = &chunks[k];
            const end_k = cuts[k + 1];
            const win = data[0..end_k];
            const is_last = (k + 1 == nc);
            if (cur_pos == cuts[k]) {
                if (ch.err or ch.res.stop) {
                    _ = try c.runWindow(data[cur_pos..], true);
                    return true;
                }
                if (is_last or ch.res.has_op) {
                    try c.execTokens(data, ch.toks.items);
                    cur_pos = if (is_last) end_k else ch.res.safe;
                }
                continue;
            }
            head.clearRetainingCapacity();
            _ = harena.reset(.retain_capacity);
            const soft: ?usize = if (!ch.err) cuts[k] else null;
            const h = try lexFrom(hgpa, win, cur_pos, soft, is_last, &head, harena.allocator(), null);
            if (h.stop) {
                _ = try c.runWindow(data[cur_pos..], true);
                return true;
            }
            if (soft != null and h.next != null and h.next.? == ch.res.first and !ch.res.stop) {
                if (is_last or ch.res.has_op) {
                    try c.execTokens(data, head.items);
                    try c.execTokens(data, ch.toks.items);
                    cur_pos = if (is_last) end_k else ch.res.safe;
                } else if (h.has_op) {
                    try c.execTokens(data, head.items[0..h.safe_n]);
                    cur_pos = h.safe;
                }
            } else if (h.next) |q| {
                const r2 = try lexFrom(hgpa, win, q, null, is_last, &head, harena.allocator(), null);
                if (r2.stop) {
                    _ = try c.runWindow(data[cur_pos..], true);
                    return true;
                }
                if (is_last or r2.has_op) {
                    try c.execTokens(data, head.items);
                    cur_pos = if (is_last) end_k else r2.safe;
                } else if (h.has_op) {
                    try c.execTokens(data, head.items[0..h.safe_n]);
                    cur_pos = h.safe;
                }
            } else if (is_last or h.has_op) {
                try c.execTokens(data, head.items);
                cur_pos = if (is_last) end_k else h.safe;
            }
        }
        if (cur_pos < data.len) {
            _ = try c.runWindow(data[cur_pos..], true);
        }
        return true;
    }

    inline fn checkCancel(c: *Ctx) !void {
        if (c.r.cancel) |cf| {
            c.r.ops_count +%= 1;
            if (c.r.ops_count & 1023 == 0 and cf.load(.monotonic)) return error.Cancelled;
        }
    }

    /// Como run, para contenidos de getContent que se repiten: desde la segunda vez se ejecutan
    /// sus tokens ya leídos.
    pub fn runCached(c: *Ctx, data: []const u8) anyerror!void {
        const r = c.r;
        // (en un grupo de knockout todos los operadores pasan por opK)
        if (data.len < 16 or data.len > (16 << 20) or c.ko != null) return c.run(data);
        const gop = r.tok_cache.getOrPut(r.gpa, @intFromPtr(data.ptr)) catch return c.run(data);
        if (!gop.found_existing or gop.value_ptr.len != data.len) gop.value_ptr.* = .{ .len = data.len };
        const e = gop.value_ptr;
        if (e.toks == null and !e.bad) {
            e.runs += 1;
            if (e.runs >= 2) {
                var list: std.ArrayList(Tok) = .empty;
                var arena = std.heap.ArenaAllocator.init(r.gpa);
                defer arena.deinit();
                const res = lexWindow(r.gpa, data, true, &list, arena.allocator()) catch null;
                if (res == null or res.?.stop) {
                    list.deinit(r.gpa);
                    e.bad = true;
                } else {
                    e.toks = list.toOwnedSlice(r.gpa) catch blk: {
                        list.deinit(r.gpa);
                        e.bad = true;
                        break :blk null;
                    };
                }
            }
        }
        // (e puede quedar inválido durante la ejecución: el mapa crece con contenidos anidados)
        if (e.toks) |t| return c.execTokens(data, t);
        return c.run(data);
    }

    /// Ejecuta `data`. Si no es el final del contenido (`final` = false), se para antes del
    /// primer token que pueda estar cortado y devuelve hasta dónde se ejecutó (justo después del
    /// último operador); los operandos pendientes se descartan y se volverán a leer.
    pub fn runWindow(c: *Ctx, data: []const u8, final: bool) anyerror!usize {
        const lex_only = c.r.lex_only;
        const has_w = !lex_only and std.mem.indexOfScalar(u8, data, 'W') != null;
        var lex = syn.Lexer.init(data);
        var safe: usize = 0;
        const lim = if (data.len > 0) data.len - 1 else 0;
        while (true) {
            if (c.nargs == 0) {
                var ws = lex.pos;
                while (ws < data.len) {
                    if (syn.isWs(data[ws])) {
                        ws += 1;
                    } else if (data[ws] == '%') {
                        const nl = std.mem.indexOfAnyPos(u8, data, ws + 1, "\r\n") orelse break;
                        ws = nl + 1;
                    } else break;
                }
                lex.pos = ws;
                if (!final) safe = @min(ws, lim);
            }
            const t = lex.next();
            if (!final and (t == .eof or lex.pos >= lim)) {
                c.nargs = 0;
                return safe;
            }
            switch (t) {
                .eof => break,
                .int => |i| c.push(.{ .num = @floatFromInt(i) }),
                .real => |v| c.push(.{ .num = v }),
                .name => |n| c.push(.{ .name = n }),
                .lit_string => |s| c.push(.{ .lit = s }),
                .hex_string => |s| c.push(.{ .hex = s }),
                .array_open, .dict_open => {
                    var p = syn.Parser.init(data, c.scratch.allocator());
                    p.lex.pos = lex.pos;
                    const o = p.parseFrom(t) catch {
                        if (!final and p.lex.pos >= lim) {
                            c.nargs = 0;
                            return safe;
                        }
                        lex.pos = @max(p.lex.pos, lex.pos + 1);
                        c.nargs = 0;
                        continue;
                    };
                    if (!final and p.lex.pos >= lim) {
                        c.nargs = 0;
                        return safe;
                    }
                    lex.pos = p.lex.pos;
                    c.push(.{ .obj = o });
                },
                .array_close, .dict_close, .brace_open, .brace_close => {},
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "true")) {
                        c.push(.{ .obj = .{ .boolean = true } });
                        continue;
                    }
                    if (std.mem.eql(u8, kw, "false")) {
                        c.push(.{ .obj = .{ .boolean = false } });
                        continue;
                    }
                    if (std.mem.eql(u8, kw, "null")) {
                        c.push(.{ .obj = .null });
                        continue;
                    }
                    if (lex_only) {
                        c.nargs = 0;
                        safe = lex.pos;
                        continue;
                    }
                    if (std.mem.eql(u8, kw, "BI")) {
                        try c.flushCvx();
                        try c.preDirect();
                        // imagen en línea: tiene que estar entera en la ventana
                        if (!final and !inlineImageComplete(data, lex.pos)) {
                            c.nargs = 0;
                            return safe;
                        }
                        (if (c.ko != null) knockout.inlineImage(c, data, &lex) else c.inlineImage(data, &lex)) catch {};
                    } else if (has_w and c.nargs == 0 and kw.len == 1 and kw[0] == 'q' and c.canClipBlockSS()) {
                        if (try c.tryClipBlockSSBytes(data[lex.pos..])) |consumed| {
                            lex.pos += consumed;
                            try c.checkCancel();
                            safe = lex.pos;
                            c.resetScratch();
                            continue;
                        }
                        c.op(kw) catch |e| switch (e) {
                            error.OutOfMemory => return e,
                            else => dbg("op {s}: {s}", .{ kw, @errorName(e) }),
                        };
                    } else {
                        c.op(kw) catch |e| switch (e) {
                            error.OutOfMemory => return e,
                            else => dbg("op {s}: {s}", .{ kw, @errorName(e) }),
                        };
                        if (kw.len == 2 and kw[0] == 'B' and kw[1] == 'T' and c.has_transp_gs and c.in_text) {
                            var look = syn.Lexer.init(data[lex.pos..]);
                            var steps: usize = 0;
                            while (steps < 4096) : (steps += 1) {
                                switch (look.next()) {
                                    .eof => break,
                                    .keyword => |k2| {
                                        if (std.mem.eql(u8, k2, "ET")) {
                                            c.bt_has_gs = false;
                                            break;
                                        }
                                        if (std.mem.eql(u8, k2, "gs") or std.mem.eql(u8, k2, "Q") or std.mem.eql(u8, k2, "Do") or std.mem.eql(u8, k2, "BT") or std.mem.eql(u8, k2, "BI")) break;
                                    },
                                    else => {},
                                }
                            }
                        }
                    }
                    try c.checkCancel();
                    c.nargs = 0;
                    safe = lex.pos;
                    c.resetScratch();
                },
            }
        }
        return data.len;
    }

    /// Ejecuta lo que preparó `lexWindow` sobre `data` (la misma ventana).
    fn isPathOpKey(k: u32) bool {
        return k == K("m") or k == K("l") or k == K("c") or k == K("v") or k == K("y") or k == K("h") or k == K("re");
    }

    fn toksPathPaintEql(a: []const Tok, b: []const Tok) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (x.kind != y.kind) return false;
            switch (x.kind) {
                .num => if (x.val != y.val) return false,
                .op => if (x.len != y.len) return false,
                else => return false,
            }
        }
        return true;
    }

    /// Comprueba si el pintado actual (`S`, `s`, `f`, `F`, `f*`) admite colapso analítico exacto
    /// de `rep` repeticiones idénticas: `α_total(cov) = 1 - (1 - α * cov)^rep`.
    inline fn canClipBlockSS(c: *const Ctx) bool {
        const r = c.r;
        return !c.ocHidden() and r.ss == 1 and !r.avg_all and !c.center_mode and !c.clip_center and
            !r.alpha_only and !r.shape_only and c.ko == null and c.onion == null and c.text_ko == null and
            r.rec == null and r.defer_dst != c.dst and !c.dst.dither and c.dst.fdata == null and c.dst.cmyk_data == null and
            c.gs.cvx == null and c.gs.blend == .normal and c.gs.ca >= 1.0 and c.gs.CA >= 1.0 and
            !c.hasSmask() and c.gs.clip == null and c.gs.clip_pend == null and c.gs.clip_rect == null and
            c.gs.fill.cs.* != .pattern and r.path.isEmpty() and c.pending_clip == null and r.depth < 32 and
            c.clip_scopes.items.len == 0;
    }

    const ClipBlockScan = struct {
        body: []const u8,
        end: usize,
        clip_bb: Rect,
    };

    fn scanClipBlockSS(slice: []const u8, init_ctm: Matrix) ?ClipBlockScan {
        const lim = @min(slice.len, 8192);
        var lex = syn.Lexer.init(slice[0..lim]);
        var ctm = init_ctm;
        var nums: [6]f64 = undefined;
        var nnum: usize = 0;
        var n_clip: u32 = 0;
        var n_fill: u32 = 0;
        var path_bb = Rect.empty;
        var cur_clip_bb = Rect.empty;
        var has_clip_bb = false;
        var paint_bb = Rect.empty;
        var cur_pt = [2]f64{ 0, 0 };
        var has_cur = false;
        var last_pos: usize = 0;
        while (true) {
            last_pos = lex.pos;
            const tok = lex.next();
            switch (tok) {
                .eof => return null,
                .int => |iv| {
                    if (nnum < 6) {
                        nums[nnum] = @floatFromInt(iv);
                        nnum += 1;
                    } else {
                        for (0..5) |k| nums[k] = nums[k + 1];
                        nums[5] = @floatFromInt(iv);
                    }
                },
                .real => |rv| {
                    if (nnum < 6) {
                        nums[nnum] = rv;
                        nnum += 1;
                    } else {
                        for (0..5) |k| nums[k] = nums[k + 1];
                        nums[5] = rv;
                    }
                },
                .name => |nm| {
                    if (!std.mem.eql(u8, nm, "DeviceRGB") and !std.mem.eql(u8, nm, "DeviceGray") and !std.mem.eql(u8, nm, "DeviceCMYK")) return null;
                    nnum = 0;
                },
                .keyword => |kw| {
                    defer nnum = 0;
                    if (kw.len == 1) {
                        switch (kw[0]) {
                            'Q' => {
                                if (paint_bb.isEmpty()) return null;
                                if (!(n_clip >= 2 and n_fill >= 1)) return null;
                                return .{ .body = slice[0..last_pos], .end = lex.pos, .clip_bb = paint_bb };
                            },
                            'm', 'l' => {
                                if (nnum < 2) return null;
                                const px = nums[nnum - 2];
                                const py = nums[nnum - 1];
                                cur_pt = .{ px, py };
                                has_cur = true;
                                const p = ctm.apply(px, py);
                                path_bb.include(p[0], p[1]);
                            },
                            'c' => {
                                if (nnum < 6) return null;
                                var k: usize = 0;
                                while (k < 6) : (k += 2) {
                                    const p = ctm.apply(nums[k], nums[k + 1]);
                                    path_bb.include(p[0], p[1]);
                                }
                                cur_pt = .{ nums[4], nums[5] };
                                has_cur = true;
                            },
                            'v', 'y' => {
                                if (nnum < 4) return null;
                                if (has_cur) {
                                    const p0 = ctm.apply(cur_pt[0], cur_pt[1]);
                                    path_bb.include(p0[0], p0[1]);
                                }
                                const p1 = ctm.apply(nums[nnum - 4], nums[nnum - 3]);
                                const p2 = ctm.apply(nums[nnum - 2], nums[nnum - 1]);
                                path_bb.include(p1[0], p1[1]);
                                path_bb.include(p2[0], p2[1]);
                                cur_pt = .{ nums[nnum - 2], nums[nnum - 1] };
                                has_cur = true;
                            },
                            'h' => {},
                            'W' => {
                                if (path_bb.isEmpty()) return null;
                                n_clip += 1;
                                if (!has_clip_bb) {
                                    cur_clip_bb = path_bb;
                                    has_clip_bb = true;
                                } else {
                                    cur_clip_bb = .{
                                        .x0 = @max(cur_clip_bb.x0, path_bb.x0),
                                        .y0 = @max(cur_clip_bb.y0, path_bb.y0),
                                        .x1 = @min(cur_clip_bb.x1, path_bb.x1),
                                        .y1 = @min(cur_clip_bb.y1, path_bb.y1),
                                    };
                                }
                            },
                            'n' => {
                                path_bb = Rect.empty;
                                has_cur = false;
                            },
                            'f', 'F' => {
                                if (!has_clip_bb) return null;
                                n_fill += 1;
                                if (!cur_clip_bb.isEmpty()) {
                                    paint_bb.include(cur_clip_bb.x0, cur_clip_bb.y0);
                                    paint_bb.include(cur_clip_bb.x1, cur_clip_bb.y1);
                                }
                                path_bb = Rect.empty;
                                has_cur = false;
                            },
                            'g', 'k' => {},
                            else => return null,
                        }
                    } else if (kw.len == 2) {
                        if (kw[0] == 'c' and kw[1] == 'm') {
                            if (nnum < 6) return null;
                            ctm = (Matrix{ .a = nums[0], .b = nums[1], .c = nums[2], .d = nums[3], .e = nums[4], .f = nums[5] }).mul(ctm);
                            if (!ctm.isFinite()) return null;
                        } else if (kw[0] == 'r' and kw[1] == 'e') {
                            if (nnum < 4) return null;
                            const rx = nums[nnum - 4];
                            const ry = nums[nnum - 3];
                            const rw = nums[nnum - 2];
                            const rh = nums[nnum - 1];
                            for ([_][2]f64{ .{ rx, ry }, .{ rx + rw, ry }, .{ rx, ry + rh }, .{ rx + rw, ry + rh } }) |pt| {
                                const p = ctm.apply(pt[0], pt[1]);
                                path_bb.include(p[0], p[1]);
                            }
                            cur_pt = .{ rx, ry };
                            has_cur = true;
                        } else if (kw[0] == 'W' and kw[1] == '*') {
                            if (path_bb.isEmpty()) return null;
                            n_clip += 1;
                            if (!has_clip_bb) {
                                cur_clip_bb = path_bb;
                                has_clip_bb = true;
                            } else {
                                cur_clip_bb = .{
                                    .x0 = @max(cur_clip_bb.x0, path_bb.x0),
                                    .y0 = @max(cur_clip_bb.y0, path_bb.y0),
                                    .x1 = @min(cur_clip_bb.x1, path_bb.x1),
                                    .y1 = @min(cur_clip_bb.y1, path_bb.y1),
                                };
                            }
                        } else if (kw[0] == 'f' and kw[1] == '*') {
                            if (!has_clip_bb) return null;
                            n_fill += 1;
                            if (!cur_clip_bb.isEmpty()) {
                                paint_bb.include(cur_clip_bb.x0, cur_clip_bb.y0);
                                paint_bb.include(cur_clip_bb.x1, cur_clip_bb.y1);
                            }
                            path_bb = Rect.empty;
                            has_cur = false;
                        } else if ((kw[0] == 'r' and kw[1] == 'g') or (kw[0] == 'c' and kw[1] == 's') or (kw[0] == 's' and kw[1] == 'c')) {
                            // estado de color seguro
                        } else return null;
                    } else if (kw.len == 3 and std.mem.eql(u8, kw, "scn")) {
                        // color sólido en Device*
                    } else return null;
                },
                else => return null,
            }
        }
    }

    noinline fn runClipBlockSS(c: *Ctx, body: []const u8, clip_bb: Rect) anyerror!bool {
        if (clip_bb.isEmpty() or !std.math.isFinite(clip_bb.x0 + clip_bb.y0 + clip_bb.x1 + clip_bb.y1)) return false;
        const r = c.r;
        const bb = IRect.fromRect(clip_bb).outset(2).intersect(c.gs.clip_box).intersect(c.dst.r);
        if (bb.isEmpty()) return true;
        if (bb.w() > 512 or bb.h() > 512 or bb.area() *| 16 > r.group_px_budget) return false;
        if (bb.x0 < -(1 << 24) or bb.x1 > (1 << 24) or bb.y0 < -(1 << 24) or bb.y1 > (1 << 24)) return false;
        const S: i32 = 4;
        const ms = c.gs.ctm.mul(Matrix.scaling(@floatFromInt(S), @floatFromInt(S)));
        if (!ms.isFinite()) return false;
        const hi_r = IRect{ .x0 = bb.x0 * S, .y0 = bb.y0 * S, .x1 = bb.x1 * S, .y1 = bb.y1 * S };
        r.group_px_budget -|= bb.area() * 16;
        var hi = try Pixmap.init(r.gpa, hi_r);
        defer hi.deinit(r.gpa);
        {
            const sub = try r.gpa.create(Ctx);
            defer r.gpa.destroy(sub);
            sub.* = Ctx.init(r, &hi, c.res, ms);
            defer sub.finish();
            sub.gs = c.childState();
            sub.gs.ctm = ms;
            sub.gs.clip_box = hi_r;
            sub.center_mode = true;
            sub.clip_center = true;
            r.depth += 1;
            defer r.depth -= 1;
            try sub.run(body);
            try sub.onionEnd();
            sub.flushSplats();
        }
        var lo = try Pixmap.init(r.gpa, bb);
        defer lo.deinit(r.gpa);
        const bw = bb.w();
        const bh = bb.h();
        const hw = hi_r.w();
        for (0..bh) |py| {
            for (0..bw) |px| {
                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var sa: u32 = 0;
                for (0..4) |sy| {
                    const row_off = ((py * 4 + sy) * hw + px * 4) * 4;
                    for (0..4) |sx| {
                        const off = row_off + sx * 4;
                        sr += hi.data[off];
                        sg += hi.data[off + 1];
                        sb += hi.data[off + 2];
                        sa += hi.data[off + 3];
                    }
                }
                const dst_off = (py * bw + px) * 4;
                lo.data[dst_off] = @intCast((sr + 8) >> 4);
                lo.data[dst_off + 1] = @intCast((sg + 8) >> 4);
                lo.data[dst_off + 2] = @intCast((sb + 8) >> 4);
                lo.data[dst_off + 3] = @intCast((sa + 8) >> 4);
            }
        }
        c.flushSplats();
        c.compositeTexture(&lo, Matrix{}, bb, 1.0);
        return true;
    }

    fn tryClipBlockSSBytes(c: *Ctx, slice: []const u8) anyerror!?usize {
        const sc = scanClipBlockSS(slice, c.gs.ctm) orelse return null;
        if (try c.runClipBlockSS(sc.body, sc.clip_bb)) return sc.end;
        return null;
    }

    fn tryClipBlockSSToks(c: *Ctx, data: []const u8, toks: []const Tok, qi: usize) anyerror!?usize {
        const q_pos: usize = @intCast(toks[qi].val);
        if (q_pos + 1 >= data.len) return null;
        var j = qi + 1;
        const j_lim = @min(toks.len, j + 384);
        var close_q: ?usize = null;
        var n_clip: u32 = 0;
        var n_fill: u32 = 0;
        while (j < j_lim) : (j += 1) {
            const tk = toks[j];
            if (tk.kind == .op) {
                const k = tk.len;
                if (k == K("Q")) {
                    close_q = j;
                    break;
                }
                if (k == K("W") or k == K("W*")) {
                    n_clip += 1;
                } else if (k == K("f") or k == K("F") or k == K("f*")) {
                    if (n_clip == 0) return null;
                    n_fill += 1;
                } else if (k == K("q") or k == K("Do") or k == K("gs") or k == K("sh") or k == K("BT") or k == K("S") or k == K("s") or k == K("B") or k == K("B*") or k == K("b") or k == K("b*")) {
                    return null;
                }
            } else if (tk.kind == .path) return null;
        }
        if (n_clip < 2 or n_fill == 0) return null;
        const cq = close_q orelse return null;
        const end_q: usize = @intCast(toks[cq].val);
        if (end_q <= q_pos + 1 or end_q >= data.len) return null;
        const sc = scanClipBlockSS(data[q_pos + 1 .. end_q + 1], c.gs.ctm) orelse return null;
        if (try c.runClipBlockSS(sc.body, sc.clip_bb)) return cq;
        return null;
    }

    fn canCollapseRepeatPaint(c: *const Ctx, k: u32) bool {
        if (c.ko != null or c.pending_clip != null or c.gs.blend != .normal or c.hasSmask()) return false;
        // Con máscara de recorte suavizada, `(1 - (1 - a*cov)^k) * clip` difiere de `1 - (1 - a*cov*clip)^k`.
        if (c.gs.clip != null or c.gs.clip_rect != null or c.gs.clip_pend != null) return false;
        if (c.gs.cvx != null or c.r.rec != null or c.r.ss != 1 or c.r.avg_all) return false;
        if (c.dst.dither or c.dst.fdata != null or c.r.defer_dst != null or c.center_mode) return false;
        if (c.onion != null or c.r.alpha_only or c.r.shape_only) return false;
        const is_stroke = k == K("S") or k == K("s");
        if (is_stroke) {
            if (c.gs.stroke.cs.* == .pattern or c.gs.dash.len != 0) return false;
            return c.gs.CA > 0.0 and c.gs.CA <= 1.0;
        }
        if (c.gs.fill.cs.* == .pattern) return false;
        return c.gs.ca > 0.0 and c.gs.ca <= 1.0;
    }

    pub fn execTokens(c: *Ctx, data: []const u8, toks: []const Tok) anyerror!void {
        const lex_only = c.r.lex_only;
        const has_w = !lex_only and std.mem.indexOfScalar(u8, data, 'W') != null;
        // Los operandos se quedan en `toks` hasta su operador: los operadores más frecuentes con
        // operandos numéricos se ejecutan desde ahí (fastOp); los demás pasan por c.args.
        var a0: usize = 0;
        var path_start: ?usize = null;
        var i: usize = 0;
        while (i < toks.len) : (i += 1) {
            const t = toks[i];
            // (operandos: todo lo que va antes de `.op` en Tok.Kind)
            if (@intFromEnum(t.kind) < @intFromEnum(Tok.Kind.op)) continue;
            if (t.kind == .path) {
                @branchHint(.unlikely);
                path_start = null;
                if (!lex_only) try c.execRun(data, toks[a0..i], t);
                a0 = i + 1;
                continue;
            }
            const ops = toks[a0..i];
            const op_a0 = a0;
            a0 = i + 1;
            if (lex_only) {
                c.nargs = 0;
                path_start = null;
                continue;
            }
            if (c.nargs == 0 and isPathOpKey(t.len)) {
                if (path_start == null and c.r.path.isEmpty() and c.r.big == null) path_start = op_a0;
            } else if (!(c.nargs == 0 and ops.len == 0 and (t.len == K("S") or t.len == K("s") or t.len == K("f") or t.len == K("F") or t.len == K("f*")))) {
                path_start = null;
            }
            if (has_w and c.nargs == 0 and ops.len == 0 and t.len == K("q") and c.canClipBlockSS()) {
                if (try c.tryClipBlockSSToks(data, toks, i)) |close_q| {
                    i = close_q;
                    a0 = close_q + 1;
                    path_start = null;
                    try c.checkCancel();
                    continue;
                }
            }
            if (c.nargs == 0 and try c.fastOp(t.len, ops)) {
                try c.checkCancel();
                if (t.len == K("BT") and c.has_transp_gs and c.in_text) {
                    // Mirar hasta el `ET` correspondiente: si el objeto de texto no cambia de estado
                    // gráfico (`gs`, `Q`) ni invoca XObjects (`Do`), no puede activar transparencia
                    // a mitad del `BT..ET` y evita `beginTextKoFull` cuando ya entra opaco.
                    var j = i + 1;
                    const j_lim = @min(toks.len, j + 4096);
                    while (j < j_lim) : (j += 1) {
                        const tk = toks[j];
                        if (tk.kind != .op) continue;
                        if (tk.len == K("ET")) {
                            c.bt_has_gs = false;
                            break;
                        }
                        if (tk.len == K("gs") or tk.len == K("Q") or tk.len == K("Do") or tk.len == K("BT") or tk.len == K("BI")) break;
                    }
                } else if (t.len == K("l") or t.len == K("m") or t.len == K("h") or t.len == K("c")) {
                    // racha de trazado: sigue aquí mismo
                    a0 = try c.pathRun(toks, a0);
                    i = a0 - 1;
                }
                continue;
            }
            // Colapso analítico exacto de rachas contiguas de trazado+pintado idénticos
            // (p. ej. 40.000 trazos translúcidos idénticos `0 0 m 500 500 l S`).
            var rep_count: u32 = 1;
            if (path_start) |p0| {
                if (c.nargs == 0 and ops.len == 0 and (t.len == K("S") or t.len == K("s") or t.len == K("f") or t.len == K("F") or t.len == K("f*"))) {
                    const pat = toks[p0 .. i + 1];
                    if (pat.len >= 3 and pat.len <= 32 and i + 1 + pat.len <= toks.len and
                        toksPathPaintEql(toks[i + 1 .. i + 1 + pat.len], pat) and c.canCollapseRepeatPaint(t.len))
                    {
                        var next_pos = i + 1 + pat.len;
                        rep_count = 2;
                        while (rep_count < 1_000_000 and next_pos + pat.len <= toks.len and
                            toksPathPaintEql(toks[next_pos .. next_pos + pat.len], pat))
                        {
                            next_pos += pat.len;
                            rep_count += 1;
                        }
                        i = next_pos - 1;
                        a0 = next_pos;
                    }
                }
            }
            path_start = null;
            if (c.nargs == 0 and ops.len == 0 and t.len == K("f")) {
                // relleno sin operandos (miles de polígonos diminutos): directo, como en opK
                c.paint_repeat = rep_count;
                defer c.paint_repeat = 1;
                c.paint(.nonzero, false, false) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => dbg("op f: {s}", .{@errorName(e)}),
                };
                try c.checkCancel();
                c.resetScratch();
                continue;
            }
            if (c.nargs == 0 and ops.len == 1 and (t.len == K("Tj") or t.len == K("TJ")) and
                c.ko == null and
                !(c.in_text and c.gs.tk and c.text_ko == null and c.text_ko_full == null and
                    ((c.has_transp_gs and c.bt_has_gs) or c.gs.tr == 2 or c.gs.tr == 6 or (if (c.gs.font) |ff| ff.kind == .type3 else false))))
            {
                c.r.first_clip.valid = false;
                try c.onionEnd();
                const done = c.textFast(data, t.len, ops[0]) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => blk: {
                        dbg("op {s}: {s}", .{ data[@intCast(t.val)..][0..@min(t.len & 0xFF, 3)], @errorName(e) });
                        break :blk true;
                    },
                };
                if (done) {
                    try c.checkCancel();
                    c.resetScratch();
                    continue;
                }
            }
            for (ops) |o| c.pushTok(data, o);
            c.paint_repeat = rep_count;
            defer c.paint_repeat = 1;
            c.opK(t.len) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => dbg("op {s}: {s}", .{ data[@intCast(t.val)..][0..@min(t.len & 0xFF, 3)], @errorName(e) }),
            };
            try c.checkCancel();
            c.nargs = 0;
            c.resetScratch();
        }
        // operandos sin operador (final de la ventana): quedan pendientes, como siempre
        for (toks[a0..]) |o| c.pushTok(data, o);
    }

    fn pushTok(c: *Ctx, data: []const u8, t: Tok) void {
        switch (t.kind) {
            .num => c.push(.{ .num = @bitCast(t.val) }),
            .name => c.push(.{ .name = data[@intCast(t.val)..][0..t.len] }),
            .lit => c.push(.{ .lit = data[@intCast(t.val)..][0..t.len] }),
            .hex => c.push(.{ .hex = data[@intCast(t.val)..][0..t.len] }),
            .true_ => c.push(.{ .obj = .{ .boolean = true } }),
            .false_ => c.push(.{ .obj = .{ .boolean = false } }),
            .null_ => c.push(.{ .obj = .null }),
            .complex => {
                var p = syn.Parser.init(data, c.scratch.allocator());
                p.lex.pos = @intCast(t.val);
                const first = p.lex.next();
                const o = p.parseFrom(first) catch {
                    c.nargs = 0;
                    return;
                };
                c.push(.{ .obj = o });
            },
            .op, .path => {},
        }
    }

    /// Token de una racha de trazado ya construida, con los operandos pendientes ante él.
    noinline fn execRun(c: *Ctx, data: []const u8, pending: []const Tok, t: Tok) anyerror!void {
        const prun: *const PathRun = @ptrFromInt(@as(usize, @intCast(t.val)));
        if (pending.len == 0 and c.nargs == 0) return c.appendRun(prun);
        // con operandos pendientes (no debería pasar: la racha empieza justo tras un operador):
        // sus operadores, uno a uno
        for (pending) |o| c.pushTok(data, o);
        try c.execRunSlow(data, prun);
    }

    /// Añade al path una racha ya construida por el lector, como si se ejecutaran sus
    /// operadores uno a uno: un move final del path lo sustituye el primero de la racha (que
    /// empieza con un m o un re) y el path sale por bloques en los mismos puntos, tras el
    /// primer operador que lo deja con bigpath.SPILL_PTS puntos o más (h no lo mira).
    fn appendRun(c: *Ctx, prun: *const PathRun) !void {
        const r = c.r;
        const gpa = r.gpa;
        const p = &r.path;
        const V = prun.path.verbs.items;
        const P = prun.path.pts.items;
        if (V.len == 0) return;
        if (c.r.cancel) |cf| {
            c.r.ops_count +%= @truncate(V.len);
            if (cf.load(.monotonic)) return error.Cancelled;
        }
        if (p.verbs.items.len > 0 and p.verbs.items[p.verbs.items.len - 1] == .move) {
            _ = p.verbs.pop();
            _ = p.pts.pop();
        }
        const rects = prun.rects.items;
        var ri: usize = 0;
        var vi: usize = 0;
        var pi: usize = 0;
        while (vi < V.len) {
            const base = p.pts.items.len;
            if (base + (P.len - pi) < bigpath.SPILL_PTS) {
                // lo que queda no llega al corte
                try p.verbs.appendSlice(gpa, V[vi..]);
                try p.pts.appendSlice(gpa, P[pi..]);
                break;
            }
            // hasta el primer operador que llega al corte (ese incluido)
            var cnt = base;
            var e = vi;
            var ep = pi;
            var cut = false;
            if (rects.len == 0) {
                while (e < V.len) {
                    const v = V[e];
                    e += 1;
                    if (v == .close) continue;
                    const np: usize = if (v == .curve) 3 else 1;
                    ep += np;
                    cnt += np;
                    if (cnt >= bigpath.SPILL_PTS) {
                        cut = true;
                        break;
                    }
                }
            } else {
                while (e < V.len) {
                    while (ri < rects.len and rects[ri] < e) ri += 1;
                    if (ri < rects.len and rects[ri] == e) {
                        e += 5;
                        ep += 4;
                        cnt += 4;
                    } else {
                        const v = V[e];
                        e += 1;
                        if (v == .close) continue;
                        const np: usize = if (v == .curve) 3 else 1;
                        ep += np;
                        cnt += np;
                    }
                    if (cnt >= bigpath.SPILL_PTS) {
                        cut = true;
                        break;
                    }
                }
            }
            try p.verbs.ensureUnusedCapacity(gpa, e - vi);
            try p.pts.ensureUnusedCapacity(gpa, ep - pi);
            p.verbs.appendSliceAssumeCapacity(V[vi..e]);
            p.pts.appendSliceAssumeCapacity(P[pi..ep]);
            vi = e;
            pi = ep;
            if (cut) try c.spillPath();
        }
        p.cur = prun.path.cur;
        p.start = prun.path.start;
        p.has_cur = true;
    }

    /// Los operadores de una racha, leídos otra vez y ejecutados uno a uno.
    fn execRunSlow(c: *Ctx, data: []const u8, prun: *const PathRun) anyerror!void {
        const gpa = c.r.gpa;
        var list: std.ArrayList(Tok) = .empty;
        defer list.deinit(gpa);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        _ = try lexRange(gpa, data[0..prun.src1], prun.src0, null, true, &list, arena.allocator(), null);
        try c.execTokens(data, list.items);
    }

    /// Operadores frecuentes con exactamente sus operandos numéricos (o ninguno), sin copiarlos a
    /// c.args. Hace lo mismo que opK; false: no aplica (se va por el camino general).
    inline fn fastOp(c: *Ctx, k: u32, ops: []const Tok) !bool {
        const r = c.r;
        const gpa = r.gpa;
        var v: [6]f64 = undefined;
        if (ops.len > 6) return false;
        for (ops, 0..) |o, j| {
            if (o.kind != .num) return false;
            v[j] = @bitCast(o.val);
        }
        switch (ops.len) {
            0 => switch (k) {
                K("h") => try r.path.close(gpa),
                K("BT") => c.beginText(),
                K("ET") => try c.endText(),
                else => return false,
            },
            2 => switch (k) {
                K("l") => {
                    try r.path.lineTo(gpa, v[0], v[1]);
                    if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                },
                K("sc"), K("scn") => @memcpy(c.gs.fill.c[0..2], v[0..2]),
                K("SC"), K("SCN") => @memcpy(c.gs.stroke.c[0..2], v[0..2]),
                K("m") => {
                    try r.path.moveTo(gpa, v[0], v[1]);
                    if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                },
                K("Td") => c.textMove(v[0], v[1]),
                else => return false,
            },
            1 => switch (k) {
                K("w") => c.gs.lw = v[0],
                K("sc"), K("scn") => c.gs.fill.c[0] = v[0],
                K("SC"), K("SCN") => c.gs.stroke.c[0] = v[0],
                K("g") => c.setDeviceV(&c.gs.fill, &color.gray_cs, v[0..1]),
                K("G") => c.setDeviceV(&c.gs.stroke, &color.gray_cs, v[0..1]),
                else => return false,
            },
            3 => switch (k) {
                K("sc"), K("scn") => @memcpy(c.gs.fill.c[0..3], v[0..3]),
                K("SC"), K("SCN") => @memcpy(c.gs.stroke.c[0..3], v[0..3]),
                K("RG") => c.setDeviceV(&c.gs.stroke, &color.rgb_cs, v[0..3]),
                K("rg") => c.setDeviceV(&c.gs.fill, &color.rgb_cs, v[0..3]),
                else => return false,
            },
            4 => switch (k) {
                K("re") => {
                    try r.path.rect(gpa, v[0], v[1], v[2], v[3]);
                    if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                },
                K("sc"), K("scn") => @memcpy(c.gs.fill.c[0..4], v[0..4]),
                K("SC"), K("SCN") => @memcpy(c.gs.stroke.c[0..4], v[0..4]),
                K("k") => c.setDeviceV(&c.gs.fill, &color.cmyk_cs, v[0..4]),
                K("K") => c.setDeviceV(&c.gs.stroke, &color.cmyk_cs, v[0..4]),
                else => return false,
            },
            6 => switch (k) {
                K("c") => {
                    try r.path.cubicOrLine(gpa, v[0], v[1], v[2], v[3], v[4], v[5]);
                    if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                },
                K("Tm") => {
                    c.t.tlm = .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
                    c.t.tm = c.t.tlm;
                },
                K("cm") => {
                    const m = Matrix{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
                    c.gs.ctm = m.mul(c.gs.ctm);
                },
                else => return false,
            },
            else => return false,
        }
        return true;
    }

    /// Rachas de m, l y h (casi todo en los contenidos enormes), una tras otra sin pasar por el
    /// reparto general: lo mismo que fastOp con cada una. Devuelve el primer token sin usar.
    fn pathRun(c: *Ctx, toks: []const Tok, start: usize) !usize {
        const r = c.r;
        const gpa = r.gpa;
        const p = &r.path;
        var j = start;
        while (true) {
            if (j + 6 < toks.len and toks[j + 6].kind == .op and toks[j + 6].len == K("c") and
                toks[j].kind == .num and toks[j + 1].kind == .num and toks[j + 2].kind == .num and
                toks[j + 3].kind == .num and toks[j + 4].kind == .num and toks[j + 5].kind == .num)
            {
                try p.cubicOrLine(
                    gpa,
                    @bitCast(toks[j].val),
                    @bitCast(toks[j + 1].val),
                    @bitCast(toks[j + 2].val),
                    @bitCast(toks[j + 3].val),
                    @bitCast(toks[j + 4].val),
                    @bitCast(toks[j + 5].val),
                );
                if (p.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                try c.checkCancel();
                j += 7;
            } else if (j + 2 < toks.len and toks[j].kind == .num and toks[j + 1].kind == .num and toks[j + 2].kind == .op) {
                const k = toks[j + 2].len;
                const x: f64 = @bitCast(toks[j].val);
                const y: f64 = @bitCast(toks[j + 1].val);
                if (k == K("l")) {
                    try p.lineTo(gpa, x, y);
                } else if (k == K("m")) {
                    try p.moveTo(gpa, x, y);
                } else break;
                if (p.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
                try c.checkCancel();
                j += 3;
            } else if (j < toks.len and toks[j].kind == .op and toks[j].len == K("h")) {
                try p.close(gpa);
                try c.checkCancel();
                j += 1;
            } else break;
        }
        return j;
    }

    /// Tj y TJ con su único operando tal cual en el flujo: las cadenas se decodifican en la pila
    /// y el arreglo se recorre sin construir objetos (la memoria de paso cuesta luego vaciarla).
    /// Hace lo mismo que opK; false: no aplica y no se ha hecho nada.
    noinline fn textFast(c: *Ctx, data: []const u8, k: u32, o: Tok) !bool {
        c.r.canvasReady(c.dst);
        var buf: [1024]u8 = undefined;
        if (k == K("Tj")) {
            if ((o.kind != .lit and o.kind != .hex) or o.len >= buf.len) return false;
            const raw = data[@intCast(o.val)..][0..o.len];
            const s = buf[0..if (o.kind == .lit) syn.decodeLiteral(&buf, raw) else syn.decodeHex(&buf, raw)];
            if (c.r.defer_dst != null) try c.preDirect();
            try c.flushCvx();
            try c.showText(s);
            return true;
        }
        if (o.kind != .complex) return false;
        var lex = syn.Lexer.init(data);
        lex.pos = @intCast(o.val);
        if (lex.next() != .array_open) return false;
        // solo cadenas y números, como los deja el analizador general; si no, el camino general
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
        if (c.r.defer_dst != null) try c.preDirect();
        try c.flushCvx();
        for (items[0..n]) |it| try c.tjItem(it);
        return true;
    }

    /// Un elemento del arreglo de TJ: cadena o desplazamiento.
    fn tjItem(c: *Ctx, item: Obj) !void {
        switch (item) {
            .string => |s| try c.showText(s),
            .int, .real => {
                const v = item.asNum().?;
                const tx = -v / 1000 * c.gs.fsize * c.gs.th;
                if (c.gs.font) |f| {
                    if (f.vertical) {
                        c.t.tm = Matrix.translate(0, -v / 1000 * c.gs.fsize).mul(c.t.tm);
                        return;
                    }
                }
                c.t.tm = Matrix.translate(tx, 0).mul(c.t.tm);
            },
            else => {},
        }
    }

    /// ¿Hay un "EI" (entre separadores) después de `pos`, con algo detrás?
    fn inlineImageComplete(data: []const u8, pos: usize) bool {
        var i = pos;
        while (std.mem.indexOfPos(u8, data, i, "EI")) |k| {
            if (k + 3 >= data.len) return false;
            if (k > 0 and syn.isWs(data[k - 1]) and (syn.isWs(data[k + 2]) or syn.isDelim(data[k + 2]))) return true;
            i = k + 1;
        }
        return false;
    }

    pub fn K(comptime s: []const u8) u32 {
        var k: u32 = s.len;
        for (s, 0..) |ch, i| k |= @as(u32, ch) << @intCast(8 * (i + 1));
        return k;
    }

    /// Antes de escribir en c.dst sin pasar por text.splat: la tinta aplazada va antes.
    pub inline fn flushSplats(c: *Ctx) void {
        if (c.r.splatPending() and c.r.splat_dst == c.dst) c.r.flushSplats();
    }

    /// ¿Puede ir a la cola de tinta un splat ahora?
    pub fn canQueueSplat(c: *const Ctx) bool {
        const r = c.r;
        return r.splat_dst == c.dst and c.gs.clip == null and c.gs.clip_pend == null and c.gs.clip_rect == null and !c.hasSmask() and c.gs.blend == .normal and r.rec == null and r.defer_dst != c.dst;
    }

    /// ¿El recorte rectangular analítico cubre por completo la caja `reg`?
    pub inline fn clipRectCovers(c: *const Ctx, reg: IRect) bool {
        const cr = c.gs.clip_rect orelse return true;
        return @as(f64, @floatFromInt(reg.x0)) >= cr.x0 and
            @as(f64, @floatFromInt(reg.x1)) <= cr.x1 and
            @as(f64, @floatFromInt(reg.y0)) >= cr.y0 and
            @as(f64, @floatFromInt(reg.y1)) <= cr.y1;
    }

    /// Vacía la memoria de paso del operador, si la usó (reset cuesta aunque esté vacía).
    inline fn resetScratch(c: *Ctx) void {
        const st = &c.scratch.state;
        if (st.end_index != 0 or (st.buffer_list.first != null and st.buffer_list.first.?.next != null))
            _ = c.scratch.reset(.retain_capacity);
    }

    fn op(c: *Ctx, kw: []const u8) !void {
        return c.opK(opKey(kw));
    }

    fn opK(c: *Ctx, k: u32) anyerror!void {
        if (c.in_text and c.gs.tk and (k == K("Tj") or k == K("TJ") or k == K("'") or k == K("\"")) and
            !c.r.shape_only and !c.r.alpha_only and c.r.ss == 1 and !c.r.avg_all)
        {
            if (c.gs.font) |f| {
                if (c.text_ko != null and (f.kind == .type3 or c.gs.tr == 2 or c.gs.tr == 6)) {
                    c.upgradeTextKoToFull();
                } else if (c.ko == null and c.text_ko == null and c.text_ko_full == null) {
                    const has_tr_now = c.gs.ca < 1.0 or c.gs.CA < 1.0 or c.gs.blend != .normal or c.hasSmask();
                    const maybe_tr_later = c.has_transp_gs and c.bt_has_gs;
                    const need_full = if (f.kind == .type3)
                        (has_tr_now or maybe_tr_later or f.t3MayTranspGs(c.r, c.has_transp_gs))
                    else if (c.gs.tr == 2 or c.gs.tr == 6)
                        (has_tr_now or maybe_tr_later)
                    else
                        (maybe_tr_later and !has_tr_now);
                    if (need_full) {
                        const dev = c.gs.clip_box.intersect(c.dst.r);
                        if (!dev.isEmpty() and dev.area() <= (4 << 20)) try c.beginTextKoFull(dev);
                    }
                }
            }
        }
        if (c.ko != null) return knockout.op(c, k);
        return c.opPlain(k);
    }

    /// ¿Puede seguir en curso el recorte incremental (c.onion, r.first_clip) tras el operador `k`?
    /// Sí con los que no escriben en el lienzo ni cambian de recorte: estado gráfico y de texto,
    /// contenido marcado y trazados (de los rellenos y los recortes se ocupan paint y clipPath).
    fn keepsClip(c: *const Ctx, k: u32) bool {
        return switch (k) {
            K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("cm"), K("w"), K("J"), K("j"), K("M"), K("d"), K("ri"), K("i"), K("gs"), K("W"), K("W*"), K("n"), K("f"), K("F"), K("f*") => true,
            K("CS"), K("cs"), K("SC"), K("SCN"), K("sc"), K("scn"), K("G"), K("g"), K("RG"), K("rg"), K("K"), K("k") => true,
            K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX") => true,
            K("BT"), K("ET"), K("Tc"), K("Tw"), K("Tz"), K("TL"), K("Ts"), K("Tr"), K("Tf"), K("Td"), K("TD"), K("Tm"), K("T*") => true,
            // q no cambia nada; lo que se pinte dentro sigue valiendo, y un recorte de dentro
            // necesita máscara propia (onionOk)
            K("q") => true,
            // Q, solo si deja el recorte que ya hay
            K("Q") => blk: {
                if (c.q_overflow > 0) break :blk true;
                const st = c.stack.items;
                break :blk st.len == 0 or (st[st.len - 1].gs.clip == c.gs.clip and st[st.len - 1].gs.clip_pend == c.gs.clip_pend and
                    std.meta.eql(st[st.len - 1].gs.clip_rect, c.gs.clip_rect) and st[st.len - 1].gs.clip_box.eql(c.gs.clip_box));
            },
            else => false,
        };
    }

    pub fn opPlain(c: *Ctx, k: u32) !void {
        if (k == 0xFF) return;
        const r = c.r;
        const gpa = r.gpa;
        const n = c.nargs;
        if ((c.onion != null or r.first_clip.valid) and !c.keepsClip(k)) {
            try c.onionEnd();
            r.first_clip.valid = false;
        }
        if (r.splatPending()) switch (k) {
            // no escriben, o vacían la cola ellos mismos antes de escribir sin text.splat
            K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("q"), K("Q"), K("cm"), K("w"), K("J"), K("j"), K("M"), K("d"), K("ri"), K("i"), K("gs"), K("W"), K("W*"), K("n"), K("f"), K("F"), K("f*"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("CS"), K("cs"), K("SC"), K("SCN"), K("sc"), K("scn"), K("G"), K("g"), K("RG"), K("rg"), K("K"), K("k"), K("BT"), K("ET"), K("Tc"), K("Tw"), K("Tz"), K("TL"), K("Ts"), K("Tr"), K("Tf"), K("Td"), K("TD"), K("Tm"), K("T*"), K("Tj"), K("TJ"), K("'"), K("\""), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX") => {},
            else => c.flushSplats(),
        };
        if (r.white != null) switch (k) {
            // no tocan el lienzo, o esperan ellos mismos justo antes (paint y lo que sigue)
            K("m"), K("l"), K("c"), K("v"), K("y"), K("h"), K("re"), K("q"), K("Q"), K("cm"), K("w"), K("J"), K("j"), K("M"), K("d"), K("ri"), K("i"), K("gs"), K("W"), K("W*"), K("n"), K("f"), K("F"), K("f*"), K("S"), K("s"), K("B"), K("B*"), K("b"), K("b*"), K("CS"), K("cs"), K("SC"), K("SCN"), K("sc"), K("scn"), K("G"), K("g"), K("RG"), K("rg"), K("K"), K("k"), K("BT"), K("ET"), K("Tc"), K("Tw"), K("Tz"), K("TL"), K("Ts"), K("Tr"), K("Tf"), K("Td"), K("TD"), K("Tm"), K("T*"), K("d0"), K("d1"), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX") => {},
            else => r.canvasReady(c.dst),
        };
        if (c.text_ko != null) switch (k) {
            K("Tc"), K("Tw"), K("Tz"), K("TL"), K("Ts"), K("Tf"), K("Td"), K("TD"), K("Tm"), K("T*"), K("Tj"), K("TJ"), K("'"), K("\""), K("CS"), K("cs"), K("SC"), K("SCN"), K("sc"), K("scn"), K("G"), K("g"), K("RG"), K("rg"), K("K"), K("k"), K("BMC"), K("BDC"), K("EMC"), K("MP"), K("DP"), K("BX"), K("EX") => {},
            K("gs"), K("Tr"), K("cm"), K("q"), K("Q") => c.upgradeTextKoToFull(),
            else => c.flushTextKo(),
        };
        if (r.defer_dst != null) switch (k) {
            K("Do"), K("sh"), K("Tj"), K("TJ"), K("'"), K("\""), K("ID"), K("EI") => try c.preDirect(),
            else => {},
        };
        switch (k) {
            // estado gráfico
            K("q") => try c.pushStatePdf(),
            K("Q") => c.popStatePdf(),
            K("cm") => {
                if (n < 6) return;
                const m = Matrix{ .a = c.numBack(0, 6), .b = c.numBack(1, 6), .c = c.numBack(2, 6), .d = c.numBack(3, 6), .e = c.numBack(4, 6), .f = c.numBack(5, 6) };
                c.gs.ctm = m.mul(c.gs.ctm);
            },
            K("w") => c.gs.lw = c.numBack(0, 1),
            K("J") => {
                const v = c.numBack(0, 1);
                c.gs.cap = @enumFromInt(if (std.math.isFinite(v)) @as(u8, @intFromFloat(std.math.clamp(@trunc(v), 0.0, 2.0))) else 0);
            },
            K("j") => {
                const v = c.numBack(0, 1);
                c.gs.join = @enumFromInt(if (std.math.isFinite(v)) @as(u8, @intFromFloat(std.math.clamp(@trunc(v), 0.0, 2.0))) else 0);
            },
            K("M") => c.gs.miter = c.numBack(0, 1),
            K("d") => {
                if (n < 2) return;
                const a = c.args[n - 2];
                c.gs.dash_phase = c.num(n - 1);
                if (a == .obj) {
                    if (a.obj.getArray()) |arr| {
                        const d = try r.arena().alloc(f64, arr.len);
                        for (arr, 0..) |v, i| d[i] = r.doc.resolve(v).asNum() orelse 0;
                        c.gs.dash = d;
                    }
                }
            },
            K("ri"), K("i") => {},
            K("gs") => {
                const nm = c.lastName() orelse return;
                const o = c.resource("ExtGState", nm) orelse return;
                try c.applyExtGState(r.doc.resolve(o).getDict() orelse return);
            },
            // paths
            K("m") => {
                try r.path.moveTo(gpa, c.numBack(0, 2), c.numBack(1, 2));
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            K("l") => {
                try r.path.lineTo(gpa, c.numBack(0, 2), c.numBack(1, 2));
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            K("c") => {
                try r.path.cubicOrLine(gpa, c.numBack(0, 6), c.numBack(1, 6), c.numBack(2, 6), c.numBack(3, 6), c.numBack(4, 6), c.numBack(5, 6));
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            K("v") => {
                const p0 = r.path.cur;
                try r.path.cubicOrLine(gpa, p0[0], p0[1], c.numBack(0, 4), c.numBack(1, 4), c.numBack(2, 4), c.numBack(3, 4));
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            K("y") => {
                const x3 = c.numBack(2, 4);
                const y3 = c.numBack(3, 4);
                try r.path.cubicOrLine(gpa, c.numBack(0, 4), c.numBack(1, 4), x3, y3, x3, y3);
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            K("h") => try r.path.close(gpa),
            K("re") => {
                try r.path.rect(gpa, c.numBack(0, 4), c.numBack(1, 4), c.numBack(2, 4), c.numBack(3, 4));
                if (r.path.pts.items.len >= bigpath.SPILL_PTS) try c.spillPath();
            },
            // pintado
            K("S") => try c.paint(null, true, false),
            K("s") => try c.paint(null, true, true),
            K("f"), K("F") => try c.paint(.nonzero, false, false),
            K("f*") => try c.paint(.evenodd, false, false),
            K("B"), K("B*"), K("b"), K("b*") => {
                // con transparencia, un solo objeto (un path gigante, que ha salido por bloques, se rehace)
                if (knockout.oneObject(c) and !c.ocHidden() and try c.wholePath()) return knockout.fillStroke(c, k);
                try c.paint(if (k == K("B") or k == K("b")) .nonzero else .evenodd, true, k == K("b") or k == K("b*"));
            },
            K("n") => try c.paint(null, false, false),
            K("W") => c.pending_clip = .nonzero,
            K("W*") => c.pending_clip = .evenodd,
            // color
            K("CS") => try c.setCS(&c.gs.stroke),
            K("cs") => try c.setCS(&c.gs.fill),
            K("SC"), K("SCN") => c.setColor(&c.gs.stroke),
            K("sc"), K("scn") => c.setColor(&c.gs.fill),
            K("G") => c.setDevice(&c.gs.stroke, &color.gray_cs, 1),
            K("g") => c.setDevice(&c.gs.fill, &color.gray_cs, 1),
            K("RG") => c.setDevice(&c.gs.stroke, &color.rgb_cs, 3),
            K("rg") => c.setDevice(&c.gs.fill, &color.rgb_cs, 3),
            K("K") => c.setDevice(&c.gs.stroke, &color.cmyk_cs, 4),
            K("k") => c.setDevice(&c.gs.fill, &color.cmyk_cs, 4),
            // objetos
            K("sh") => {
                try c.flushCvx();
                const nm = c.lastName() orelse return;
                const o = c.resource("Shading", nm) orelse return;
                try c.paintShading(o);
            },
            K("Do") => {
                try c.flushCvx();
                const nm = c.lastName() orelse return;
                const o = c.resource("XObject", nm) orelse return;
                try c.doXObject(o);
            },
            // texto
            K("BT") => c.beginText(),
            K("ET") => try c.endText(),
            K("Tc") => c.gs.tc = c.numBack(0, 1),
            K("Tw") => c.gs.tw = c.numBack(0, 1),
            K("Tz") => c.gs.th = c.numBack(0, 1) / 100,
            K("TL") => c.gs.tl = c.numBack(0, 1),
            K("Ts") => c.gs.rise = c.numBack(0, 1),
            K("Tr") => {
                const v = c.numBack(0, 1);
                c.gs.tr = if (std.math.isFinite(v)) @intFromFloat(std.math.clamp(@trunc(v), 0.0, 7.0)) else 0;
            },
            K("Tf") => {
                c.gs.fsize = c.numBack(0, 1);
                // caché del último nombre (mismo diccionario de recursos)
                if (n >= 2 and c.args[n - 2] == .name) {
                    const raw = c.args[n - 2].name;
                    if (c.tf_len == raw.len and raw.len <= c.tf_name.len and c.tf_res == @intFromPtr(c.res.entries.ptr) and std.mem.eql(u8, c.tf_name[0..c.tf_len], raw)) {
                        c.gs.font = c.tf_font;
                        return;
                    }
                }
                var nm: ?[]const u8 = null;
                if (n >= 2 and c.args[n - 2] == .name) nm = c.decodeName(c.args[n - 2].name);
                if (nm) |name| {
                    if (c.resource("Font", name)) |fo| {
                        c.gs.font = r.getFont(fo);
                        const raw = c.args[n - 2].name;
                        if (raw.len <= c.tf_name.len) {
                            @memcpy(c.tf_name[0..raw.len], raw);
                            c.tf_len = raw.len;
                            c.tf_res = @intFromPtr(c.res.entries.ptr);
                            c.tf_font = c.gs.font;
                        }
                    }
                }
            },
            K("Td") => c.textMove(c.numBack(0, 2), c.numBack(1, 2)),
            K("TD") => {
                c.gs.tl = -c.numBack(1, 2);
                c.textMove(c.numBack(0, 2), c.numBack(1, 2));
            },
            K("Tm") => {
                if (n < 6) return;
                c.t.tlm = .{ .a = c.numBack(0, 6), .b = c.numBack(1, 6), .c = c.numBack(2, 6), .d = c.numBack(3, 6), .e = c.numBack(4, 6), .f = c.numBack(5, 6) };
                c.t.tm = c.t.tlm;
            },
            K("T*") => c.textMove(0, -c.gs.tl),
            K("Tj") => {
                try c.flushCvx();
                if (n < 1) return;
                try c.showText(c.argString(c.args[n - 1]));
            },
            K("'") => {
                try c.flushCvx();
                c.textMove(0, -c.gs.tl);
                if (n < 1) return;
                try c.showText(c.argString(c.args[n - 1]));
            },
            K("\"") => {
                try c.flushCvx();
                if (n < 3) return;
                c.gs.tw = c.num(n - 3);
                c.gs.tc = c.num(n - 2);
                c.textMove(0, -c.gs.tl);
                try c.showText(c.argString(c.args[n - 1]));
            },
            K("TJ") => {
                try c.flushCvx();
                if (n < 1 or c.args[n - 1] != .obj) return;
                const arr = c.args[n - 1].obj.getArray() orelse return;
                for (arr) |item| try c.tjItem(item);
            },
            K("d0"), K("d1") => {},
            K("BMC") => c.mc_depth += 1,
            K("BDC") => c.beginMarkedContent(),
            K("EMC") => {
                if (c.mc_depth > 0) {
                    c.mc_depth -= 1;
                    if (c.mc_depth < c.oc_hide_at) c.oc_hide_at = 0;
                }
            },
            K("MP"), K("DP"), K("BX"), K("EX") => {},
            else => {},
        }
    }

    // ------------------------------------------------------------ ExtGState

    fn applyExtGState(c: *Ctx, d: Dict) !void {
        const doc = c.r.doc;
        if (doc.getDictKey(d, "AIS").getBool()) |b| c.gs.ais = b;
        if (doc.getDictKey(d, "TK").getBool()) |b| c.gs.tk = b;
        const no_opacity = c.r.shape_only and !c.gs.ais;
        for (d.entries) |e| {
            const v = doc.resolve(e.val);
            const key = e.key;
            if (no_opacity and (std.mem.eql(u8, key, "CA") or std.mem.eql(u8, key, "ca") or std.mem.eql(u8, key, "SMask"))) continue;
            if (std.mem.eql(u8, key, "LW")) {
                c.gs.lw = v.asNum() orelse c.gs.lw;
            } else if (std.mem.eql(u8, key, "LC")) {
                c.gs.cap = @enumFromInt(@as(u8, @intCast(std.math.clamp(v.asInt() orelse 0, 0, 2))));
            } else if (std.mem.eql(u8, key, "LJ")) {
                c.gs.join = @enumFromInt(@as(u8, @intCast(std.math.clamp(v.asInt() orelse 0, 0, 2))));
            } else if (std.mem.eql(u8, key, "ML")) {
                c.gs.miter = v.asNum() orelse c.gs.miter;
            } else if (std.mem.eql(u8, key, "D")) {
                if (v.getArray()) |a| {
                    if (a.len == 2) {
                        if (doc.resolve(a[0]).getArray()) |da| {
                            const dkey = @intFromPtr(da.ptr);
                            if (da.len == 0) {
                                c.gs.dash = &.{};
                            } else if (c.r.dash_cache.get(dkey)) |cached| {
                                c.gs.dash = cached;
                            } else {
                                const dd = try c.r.arena().alloc(f64, da.len);
                                for (da, 0..) |x, i| dd[i] = doc.resolve(x).asNum() orelse 0;
                                c.r.dash_cache.put(c.r.gpa, dkey, dd) catch {};
                                c.gs.dash = dd;
                            }
                        }
                        c.gs.dash_phase = doc.resolve(a[1]).asNum() orelse 0;
                    }
                }
            } else if (std.mem.eql(u8, key, "CA")) {
                c.gs.CA = std.math.clamp(v.asNum() orelse 1, 0, 1);
            } else if (std.mem.eql(u8, key, "ca")) {
                c.gs.ca = std.math.clamp(v.asNum() orelse 1, 0, 1);
            } else if (std.mem.eql(u8, key, "BM")) {
                if (blendMode(doc, v)) |b| c.gs.blend = b;
            } else if (std.mem.eql(u8, key, "SMask")) {
                c.releaseClip(c.gs.smask);
                c.gs.smask = null;
                c.gs.smask_pend = null;
                // se dibuja cuando se pinte algo, y solo donde haga falta (matriz y región de ahora)
                if (v.getDict()) |smd| c.gs.smask_pend = .{ .smd = smd, .ctm = c.gs.ctm, .region = c.gs.clip_box.intersect(c.dst.r), .res = c.res };
            } else if (std.mem.eql(u8, key, "Font")) {
                if (v.getArray()) |a| {
                    if (a.len == 2) {
                        c.gs.font = c.r.getFont(a[0]);
                        c.gs.fsize = doc.resolve(a[1]).asNum() orelse c.gs.fsize;
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------ color

    /// ¿Definen los recursos actuales algún espacio por defecto (§8.6.5.6)?
    pub inline fn hasDefaultCS(c: *const Ctx) bool {
        return c.has_default_cs;
    }

    /// Sustituye un espacio de dispositivo directo por /DefaultGray, /DefaultRGB o /DefaultCMYK si
    /// está definido en el diccionario /ColorSpace de los recursos actuales (ISO 32000-1 §8.6.5.6).
    pub inline fn defaultCS(c: *Ctx, fallback: *const CS) *const CS {
        if (!c.has_default_cs) return fallback;
        return c.defaultCSSlow(fallback);
    }

    fn defaultCSSlow(c: *Ctx, fallback: *const CS) *const CS {
        const slot: *?*const CS, const def_name: []const u8 = if (fallback == &color.gray_cs)
            .{ &c.def_gray, "DefaultGray" }
        else if (fallback == &color.rgb_cs)
            .{ &c.def_rgb, "DefaultRGB" }
        else if (fallback == &color.cmyk_cs)
            .{ &c.def_cmyk, "DefaultCMYK" }
        else
            return fallback;
        if (slot.*) |cached| return cached;
        const res_cs = if (c.res.get("ColorSpace")) |o| c.r.doc.resolve(o).getDict() else null;
        const rcs = res_cs orelse {
            slot.* = fallback;
            return fallback;
        };
        const def_obj = rcs.get(def_name) orelse {
            slot.* = fallback;
            return fallback;
        };
        const loaded = color.loadEx(c.r.doc, c.r.arena(), def_obj, rcs, 0, false) catch fallback;
        // ISO 32000-1 §8.6.5.6: /Default* no puede ser Pattern ni Indexed, y debe tener el mismo
        // número de componentes que el espacio de dispositivo al que sustituye.
        const valid = loaded.* != .pattern and loaded.* != .indexed and loaded.ncomps() == fallback.ncomps();
        const out = if (valid) loaded else fallback;
        slot.* = out;
        return out;
    }

    /// Resuelve un espacio de color de nivel superior (p. ej. de una imagen), aplicando §8.6.5.6
    /// solo cuando se nombra un espacio de dispositivo directamente.
    pub fn resolveDirectCS(c: *Ctx, cso: Obj) *const CS {
        const doc = c.r.doc;
        const ro = doc.resolve(cso);
        if (ro.getName()) |nm| {
            if (std.mem.eql(u8, nm, "DeviceGray")) return c.defaultCS(&color.gray_cs);
            if (std.mem.eql(u8, nm, "DeviceRGB")) return c.defaultCS(&color.rgb_cs);
            if (std.mem.eql(u8, nm, "DeviceCMYK")) return c.defaultCS(&color.cmyk_cs);
        } else if (ro.getArray()) |arr| {
            if (arr.len == 1) {
                if (doc.resolve(arr[0]).getName()) |nm| {
                    if (std.mem.eql(u8, nm, "DeviceGray")) return c.defaultCS(&color.gray_cs);
                    if (std.mem.eql(u8, nm, "DeviceRGB")) return c.defaultCS(&color.rgb_cs);
                    if (std.mem.eql(u8, nm, "DeviceCMYK")) return c.defaultCS(&color.cmyk_cs);
                }
            }
        }
        const res_cs = if (c.res.get("ColorSpace")) |o| doc.resolve(o).getDict() else null;
        return c.r.loadColorSpace(cso, res_cs);
    }

    fn setCS(c: *Ctx, ps: *PaintState) !void {
        const nm = c.lastName() orelse return;
        const cs = if (std.mem.eql(u8, nm, "DeviceRGB"))
            c.defaultCS(&color.rgb_cs)
        else if (std.mem.eql(u8, nm, "DeviceGray"))
            c.defaultCS(&color.gray_cs)
        else if (std.mem.eql(u8, nm, "DeviceCMYK"))
            c.defaultCS(&color.cmyk_cs)
        else blk: {
            const res_cs = if (c.res.get("ColorSpace")) |o| c.r.doc.resolve(o).getDict() else null;
            break :blk c.r.loadColorSpace(.{ .name = nm }, res_cs);
        };
        ps.cs = cs;
        ps.pat = .null;
        cs.initial(ps.c[0..]);
    }

    fn setColor(c: *Ctx, ps: *PaintState) void {
        var k: usize = 0;
        for (c.args[0..c.nargs]) |a| {
            switch (a) {
                .num => |v| {
                    if (k < color.MAX_COMPS) ps.c[k] = v;
                    k += 1;
                },
                .name => |nm| {
                    if (ps.cs.* == .pattern) {
                        ps.pat = c.resource("Pattern", c.decodeName(nm)) orelse .null;
                        ps.pat_base = c.base;
                    }
                },
                else => {},
            }
        }
    }

    fn setDeviceV(c: *Ctx, ps: *PaintState, cs: *const CS, v: []const f64) void {
        ps.cs = c.defaultCS(cs);
        ps.pat = .null;
        @memcpy(ps.c[0..v.len], v);
    }

    fn setDevice(c: *Ctx, ps: *PaintState, cs: *const CS, nc: usize) void {
        ps.cs = c.defaultCS(cs);
        ps.pat = .null;
        for (0..nc) |i| ps.c[i] = c.numBack(i, nc);
    }

    /// Prepara la pintura de un relleno. `holder` guarda el estado del sombreador.
    fn resolvePaint(c: *Ctx, ps: *const PaintState, holder: *PaintHolder) ?canvas.Paint {
        if (ps.cs.* != .pattern) return .{ .solid = ps.cs.toRGB(ps.c[0..]) };
        const po = ps.pat;
        if (po == .null) return null;
        const pd = c.r.doc.resolve(po).getDict() orelse return null;
        const ptype = c.r.doc.getInt(pd, "PatternType", 1);
        var pm = Matrix{};
        if (c.r.doc.getDictKey(pd, "Matrix").getArray()) |a| {
            if (a.len == 6) {
                var v: [6]f64 = undefined;
                for (a, 0..) |x, i| v[i] = c.r.doc.resolve(x).asNum() orelse 0;
                pm = Matrix.fromArray(v);
            }
        }
        const m = pm.mul(ps.pat_base);
        if (ptype == 2) {
            const sho = pd.get("Shading") orelse return null;
            const sh = c.r.getShading(sho) orelse return null;
            if (sh.cs.* == .sep and sh.cs.sep.none) return null;
            if (sh.constantColor()) |rgb| return .{ .solid = rgb };
            holder.inst = shading.Inst.init(c.r, sh, m, c.gs.clip_box.intersect(c.dst.r), true) catch return null;
            holder.has_inst = true;
            return .{ .shader = holder.inst.shader() };
        }
        const tl = c.r.getTiling(po) orelse return null;
        const under: ?[3]f32 = if (ps.cs.pattern) |u| u.toRGB(ps.c[0..]) else null;
        holder.tile = pattern.Inst.init(c, tl, m, under) catch return null;
        holder.has_tile = true;
        return .{ .shader = holder.tile.shader() };
    }

    // ------------------------------------------------------------ pintado de paths

    noinline fn paint(c: *Ctx, fill: ?raster.FillRule, stroke: bool, close: bool) !void {
        const r = c.r;
        if (c.ocHidden()) {
            if (r.big) |b| {
                r.big = null;
                b.destroy();
            }
            r.path.reset();
            c.pending_clip = null;
            return;
        }
        if (c.onion != null and (r.big != null or stroke)) try c.onionEnd();
        if (r.big != null or stroke) r.first_clip.valid = false;
        if (r.big) |b| {
            r.big = null;
            const f_eff = if (c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none) null else fill;
            const s_eff = stroke and !(c.gs.stroke.cs.* == .sep and c.gs.stroke.cs.sep.none);
            return c.paintBig(b, f_eff, s_eff, close);
        }
        defer r.path.reset();
        if (close) try r.path.close(r.gpa);
        // (el blanco en curso: solo los trazos y los mosaicos esperan más adentro, al pintar)
        if (fill != null and c.gs.fill.cs.* != .pattern) r.canvasReady(c.dst);
        var same_clip_fill = false;
        var same_clip_rgb: [3]f32 = .{ 0, 0, 0 };
        if (!r.path.isEmpty() and fill != null and c.pending_clip != null and fill.? == c.pending_clip.? and
            !stroke and c.gs.clip == null and c.gs.clip_pend == null and c.gs.clip_rect == null and
            c.gs.fill.cs.* != .pattern and !(c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none) and
            @as(f32, @floatCast(c.gs.ca)) == 1 and c.gs.blend == .normal and !c.hasSmask() and
            !r.alpha_only and !r.shape_only and c.ko == null and r.ss == 1 and !r.avg_all and
            !c.clip_center and !c.center_mode and c.gs.cvx == null and r.rec == null and
            !c.dst.dither and c.text_ko == null)
        {
            same_clip_fill = true;
            same_clip_rgb = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]);
            // `W f` / `W* f*` no rectangular sobre el mismo trazado: recortar primero y
            // activar `ClipEdgeScope` para que el relleno y lo que se pinte dentro compongan
            // el borde antialiasado del recorte una sola vez al salir de `q/Q` (sin conflación).
            if (c.onion == null and r.path.asRect() == null) {
                const rule = c.pending_clip.?;
                c.pending_clip = null;
                r.first_clip.valid = false;
                try c.clipPath(&r.path, rule);
                if (c.gs.clip_pend != null) try c.materializeClipPend();
                if (c.gs.clip) |k| _ = try c.activateClipEdgeScope(k);
                const reg = c.gs.clip_box.intersect(c.dst.r);
                if (!reg.isEmpty()) {
                    r.canvasReady(c.dst);
                    c.flushSplats();
                    if (r.defer_dst) |dd| {
                        if (dd == c.dst) try r.flushDeferred();
                    }
                    fillClipMaskSolid(c.dst, if (c.gs.clip) |k| k.mask else null, reg, same_clip_rgb);
                }
                if (r.first_clip.valid) {
                    r.first_clip.filled = true;
                    r.first_clip.fill_rgb = same_clip_rgb;
                }
                return;
            }
        }
        if (!r.path.isEmpty()) {
            if (fill) |rule| fill_blk: {
                if (c.gs.fill.cs.* == .sep and c.gs.fill.cs.sep.none) {
                    same_clip_fill = false;
                    break :fill_blk;
                }
                if (c.onion != null) {
                    if (try c.onionFill(rule)) break :fill_blk;
                    try c.onionEnd();
                }
                var rec_fc_fill = false;
                var rec_fc_rgb: [3]f32 = .{ 0, 0, 0 };
                if (c.onion == null and r.first_clip.valid) {
                    const fc = &r.first_clip;
                    const match_clip = (c.gs.clip != null and fc.mask != null and c.gs.clip.?.mask == fc.mask.?) or
                        (c.gs.clip_pend != null and fc.pend != null and c.gs.clip_pend.? == fc.pend.?);
                    if (!fc.filled and !stroke and match_clip and c.dst == fc.dst and
                        c.gs.fill.cs.* != .pattern and @as(f32, @floatCast(c.gs.ca)) == 1 and c.gs.blend == .normal and !c.hasSmask())
                    {
                        if (try c.pathCoverage(rule, c.gs.clip_box.intersect(c.dst.r)) == .full) {
                            rec_fc_fill = true;
                            rec_fc_rgb = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]);
                        } else fc.valid = false;
                    } else fc.valid = false;
                }
                defer if (rec_fc_fill) {
                    r.first_clip.filled = true;
                    r.first_clip.fill_rgb = rec_fc_rgb;
                };
                if (c.paint_repeat == 1 and c.fillTiny()) {
                    same_clip_fill = false;
                    break :fill_blk;
                }
                if (c.paint_repeat == 1 and !stroke and c.queueSmallFill(rule)) {
                    same_clip_fill = false;
                    break :fill_blk;
                }
                c.flushSplats();
                r.edges.reset();
                if (r.path.asRect()) |ur| {
                    if ((r.point_blend and !r.point_in_tex) or r.inNestedFanout()) {
                        const reg_b = c.gs.clip_box.intersect(c.dst.r);
                        const pb = reg_b.intersect(IRect.fromRect(c.gs.ctm.transformRect(ur)));
                        if (pb.isEmpty()) {
                            same_clip_fill = false;
                            break :fill_blk;
                        }
                        if (r.point_blend and !r.point_in_tex) {
                            if (r.point_blend_work == 0) {
                                same_clip_fill = false;
                                break :fill_blk;
                            }
                            r.point_blend_work -|= pb.area();
                        }
                        if (r.inNestedFanout() and c.gs.fill.cs.* != .pattern) {
                            if (r.nested_px_budget == 0) {
                                same_clip_fill = false;
                                break :fill_blk;
                            }
                            const ss_div: usize = if (r.point_blend and !r.point_in_tex) 16 else blk: {
                                const si: usize = @intFromFloat(@max(1.0, r.ss));
                                break :blk si * si;
                            };
                            r.nested_px_budget -|= @max(pb.area() / ss_div, 1);
                        }
                    }
                    if (c.paint_repeat == 1 and try c.fillSolidRect(ur, c.gs.ca)) break :fill_blk;
                    const reg = c.gs.clip_box.intersect(c.dst.r);
                    switch (rectCoverage(ur, c.gs.ctm, reg)) {
                        .none => {
                            same_clip_fill = false;
                            break :fill_blk;
                        },
                        .full => {
                            // la zona entera, con aristas exactas
                            var p = Path{};
                            defer p.deinit(r.gpa);
                            const q = reg.toRect();
                            try p.rect(r.gpa, q.x0, q.y0, q.x1 - q.x0, q.y1 - q.y0);
                            try raster.flattenPath(r.gpa, &p, .{}, &r.edges);
                            try c.fillEdges(&r.edges, rule, &c.gs.fill, c.gs.ca);
                            break :fill_blk;
                        },
                        .partial => {},
                    }
                }
                // nube de agujas (miles de triángulos finísimos que se solapan): su unión
                if (rule == .nonzero and r.path.verbs.items.len >= 4000 and r.ss == 1 and !r.point_blend and c.gs.cvx == null and c.gs.fill.cs.* != .pattern) {
                    const reg = c.gs.clip_box.intersect(c.dst.r);
                    if (r.nube_px_budget >= reg.area()) {
                        const cl_mask: ?*const Mask = switch (try c.clipMaskFor(reg)) {
                            .none => break :fill_blk,
                            .full => null,
                            .mask => |m| m,
                        };
                        const sink = canvas.FillSink{
                            .dst = c.dst,
                            .paint = .{ .solid = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]) },
                            .alpha = @floatCast(c.gs.ca),
                            .clip = cl_mask,
                            .clip_rect = if (c.clipRectCovers(reg)) null else c.gs.clip_rect,
                            .clip_rect_center = c.gs.clip_rect_center,
                            .smask = c.smaskFor(reg),
                            .blend = c.gs.blend,
                        };
                        try c.preDirect();
                        c.recBad();
                        const tn = tnow();
                        r.nube_px_budget -|= @max(reg.area(), 4096);
                        const done = try nube.fill(r.gpa, &r.path, c.gs.ctm, reg, &sink);
                        profAdd(4, tnow() - tn);
                        if (done) break :fill_blk;
                    }
                }
                if (c.r.os > 1.0 or c.r.avg_all or c.r.ss > 1) {
                    try raster.flattenPathTol(r.gpa, &r.path, c.gs.ctm, &r.edges, 0.03);
                } else {
                    try raster.flattenPath(r.gpa, &r.path, c.gs.ctm, &r.edges);
                }
                c.fill_rect = r.path.asRect();
                defer c.fill_rect = null;
                try c.fillEdges(&r.edges, rule, &c.gs.fill, c.gs.ca);
            }
            if (stroke) stroke_blk: {
                if (c.gs.stroke.cs.* == .sep and c.gs.stroke.cs.sep.none) break :stroke_blk;
                if (c.paint_repeat == 1 and c.gs.stroke.cs.* != .pattern and c.gs.dash.len == 0 and c.gs.blend == .normal and
                    c.gs.cvx == null and c.gs.clip_pend == null and !c.hasSmask() and c.r.ss == 1 and c.r.rec == null and c.r.splat_dst == c.dst)
                {
                    if (c.gs.clip) |k| if (k.scope_ctx == c) {
                        _ = c.activateClipEdgeScope(k) catch false;
                    };
                    const box = c.gs.clip_box.intersect(c.dst.r);
                    const mk = if (c.gs.clip) |k| k.mask else null;
                    switch (dotSplat(&r.path, c.gs.ctm, c.gs.lw, c.gs.cap, c.gs.CA, box, mk)) {
                        .skip => break :stroke_blk,
                        .ok => |ds_in| {
                            if (c.r.defer_dst) |dd| {
                                if (dd == c.dst) try c.r.flushDeferred();
                            }
                            if (ds_in.sub) |sub| {
                                const ok_cr = if (c.gs.clip_rect) |cr| blk: {
                                    if (c.gs.clip_rect_center) break :blk false;
                                    const cx = @as(f64, @floatFromInt(ds_in.x)) + sub[0];
                                    const cy = @as(f64, @floatFromInt(ds_in.y)) + sub[1];
                                    const r64: f64 = sub[2];
                                    break :blk cx - r64 >= cr.x0 and cx + r64 <= cr.x1 and cy - r64 >= cr.y0 and cy + r64 <= cr.y1;
                                } else true;
                                if (ok_cr) {
                                    r.canvasReady(c.dst);
                                    r.queueSplatDirectEx(ds_in.x, ds_in.y, .{ sub[0], sub[1], sub[2], 0 }, c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]), true);
                                    break :stroke_blk;
                                }
                            }
                            var ds = ds_in;
                            if (c.gs.clip_rect) |cr| {
                                var any = false;
                                for (&ds.a, 0..) |*av, qi| {
                                    if (av.* > 0) {
                                        av.* *= canvas.rectCovAt(cr, c.gs.clip_rect_center, ds.x + @as(i32, @intCast(qi & 1)), ds.y + @as(i32, @intCast(qi >> 1)));
                                        if (av.* > 0) any = true;
                                    }
                                }
                                if (!any) break :stroke_blk;
                            }
                            r.canvasReady(c.dst);
                            r.queueSplatDirect(ds.x, ds.y, ds.a, c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]));
                            break :stroke_blk;
                        },
                        .no => {
                            switch (tinySegSplat(&r.path, c.gs.ctm, c.gs.lw, c.gs.cap, c.gs.CA, box, mk, if (c.gs.clip_rect_center) null else c.gs.clip_rect)) {
                                .skip => break :stroke_blk,
                                .ok => |ds_in| {
                                    if (c.r.defer_dst) |dd| {
                                        if (dd == c.dst) try c.r.flushDeferred();
                                    }
                                    if (ds_in.sub) |sub| if (!c.gs.clip_rect_center or c.gs.clip_rect == null) {
                                        r.canvasReady(c.dst);
                                        r.queueSplatDirectEx(ds_in.x, ds_in.y, .{ sub[0], sub[1], sub[2], 0 }, c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]), true);
                                        break :stroke_blk;
                                    };
                                    var ds = ds_in;
                                    if (c.gs.clip_rect) |cr| {
                                        var any = false;
                                        for (&ds.a, 0..) |*av, qi| {
                                            if (av.* > 0) {
                                                av.* *= canvas.rectCovAt(cr, c.gs.clip_rect_center, ds.x + @as(i32, @intCast(qi & 1)), ds.y + @as(i32, @intCast(qi >> 1)));
                                                if (av.* > 0) any = true;
                                            }
                                        }
                                        if (!any) break :stroke_blk;
                                    }
                                    r.canvasReady(c.dst);
                                    r.queueSplatDirect(ds.x, ds.y, ds.a, c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]));
                                    break :stroke_blk;
                                },
                                .no => {},
                            }
                        },
                    }
                }
                if (c.paint_repeat == 1 and try c.strokeTiny()) break :stroke_blk;
                c.flushSplats();
                const lw = c.strokeWidth();
                // trazo muy fino con color liso: tinta directa, sin polígonos.
                // En trazados medianos (64..THIN_PAR_MIN verbos) cuyos segmentos se cruzan en
                // varias orientaciones (p. ej. cuadrículas de 500×500 líneas de 0,2 px), sumar
                // tinta linealmente satura a negro: se rasterizan con strokePath + solape (unión exacta).
                const wdev = lw * c.gs.ctm.scale();
                const retrace = wdev < 2.0 and raster.Edges.pathHasRetrace(&r.path, c.gs.ctm);
                const use_thin = !retrace and c.paint_repeat == 1 and lw > 0 and wdev < c.thinLimit() and !c.center_mode and c.gs.stroke.cs.* != .pattern and c.gs.dash.len == 0 and c.r.ss == 1 and blk: {
                    const nv = r.path.verbs.items.len;
                    if (nv < 64 or nv >= raster.THIN_PAR_MIN) break :blk true;
                    var ds = raster.DirStats{};
                    ds.addPath(&r.path, c.gs.ctm);
                    break :blk ds.isHatch();
                };
                if (use_thin) {
                    const region = c.gs.clip_box.intersect(c.dst.r);
                    const cl_mask: ?*const Mask = switch (try c.clipMaskFor(region)) {
                        .none => break :stroke_blk,
                        .full => null,
                        .mask => |m| m,
                    };
                    const sink = canvas.FillSink{
                        .dst = c.dst,
                        .paint = .{ .solid = c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]) },
                        .alpha = @floatCast(c.gs.CA),
                        .clip = cl_mask,
                        .clip_rect = if (c.clipRectCovers(region)) null else c.gs.clip_rect,
                        .clip_rect_center = c.gs.clip_rect_center,
                        .smask = c.smaskFor(region),
                        .blend = c.gs.blend,
                    };
                    try c.preDirect();
                    c.recBad();
                    const tps = tnow();
                    try raster.thinStroke(r.gpa, &r.path, c.gs.ctm, wdev, c.gs.cap, region, &sink);
                    profAdd(6, tnow() - tps);
                    break :stroke_blk;
                }
                r.edges.reset();
                const style = raster.StrokeStyle{
                    .width = lw,
                    .cap = c.gs.cap,
                    .join = c.gs.join,
                    .miter_limit = c.gs.miter,
                    .dash = c.gs.dash,
                    .dash_phase = c.gs.dash_phase,
                    // (lo que se graba se repite en otros sitios: entero)
                    .view = if (r.rec == null) c.gs.clip_box.intersect(c.dst.r) else null,
                    .flat_tol = if (c.r.os > 1.0 or c.r.avg_all or c.r.ss > 1) 0.03 else raster.FLAT_TOL,
                };
                const tps = tnow();
                const ink = try raster.strokePath(r.gpa, &r.path, c.gs.ctm, style, &r.edges);
                profAdd(6, tnow() - tps);
                // guiones menores que un píxel: el tono ya es la media. El muestreo por centro
                // evita costuras entre tiras contiguas gruesas, pero en trazos finos (< 1,5 px)
                // saltaría centros de píxel y los dejaría demasiado claros o invisibles.
                const old_cm = c.center_mode;
                if (!old_cm) c.center_mode = ink < 1 and wdev >= 1.5;
                defer c.center_mode = old_cm;
                // guiones de la página: aplazados y compuestos en coma flotante (las capas
                // semitransparentes de tinta se suman sin redondeos intermedios)
                if (ink < 1 and r.defer_dst == null and !r.no_defer and r.page_pix == c.dst and r.ss == 1) {
                    r.defer_dst = c.dst;
                    r.defer_lazy = true;
                }
                const old_fs = c.force_solape;
                if (retrace and wdev < 2.0) c.force_solape = true;
                defer c.force_solape = old_fs;
                try c.fillEdges(&r.edges, .nonzero, &c.gs.stroke, c.gs.CA * ink);
            }
        }
        if (c.pending_clip) |rule| {
            c.pending_clip = null;
            if (same_clip_fill) r.first_clip.valid = false;
            try c.clipPath(&r.path, rule);
            if (same_clip_fill and r.first_clip.valid) {
                r.first_clip.filled = true;
                r.first_clip.fill_rgb = same_clip_rgb;
            }
        }
    }

    /// Grosor del trazo: `0 w` es el trazo más fino del dispositivo (1 px de dispositivo, ISO
    /// 32000-1 §8.4.3.2), escalado por `r.os * r.ss` dentro de texturas/muestras sobremuestreadas;
    /// cualquier `lw > 0` va sin mínimo para no engordar trazos finos acumulados.
    pub fn strokeWidth(c: *const Ctx) f64 {
        if (c.gs.lw <= 0) {
            const sc = c.gs.ctm.scale();
            if (sc > 0 and std.math.isFinite(sc)) return (c.r.os * c.r.ss) / sc;
        }
        return c.gs.lw;
    }

    /// Anchura (píxeles del lienzo) por debajo de la cual el trazo va como tinta directa: un
    /// cuarto de píxel de dispositivo; en texturas sobremuestreadas, hasta un texel.
    fn thinLimit(c: *const Ctx) f64 {
        return @max(0.25, @min(1, 0.25 * c.r.os));
    }

    // ------------------------------------------------------------ paths gigantes (bigpath.zig)

    /// El path pasa de bigpath.SPILL_PTS puntos: lo construido sale por bloques. El estado gráfico
    /// (que no cambia hasta el operador de pintado) decide a dónde van.
    fn spillPath(c: *Ctx) !void {
        const r = c.r;
        if (c.ko != null) return; // (se puede pintar varias veces: hace falta entero)
        if (r.big == null) {
            const region = c.gs.clip_box.intersect(c.dst.r);
            const lw = c.strokeWidth();
            const wdev = lw * c.gs.ctm.scale();
            const fill_solid = c.gs.fill.cs.* != .pattern;
            const retrace_big = wdev < 2.0 and raster.Edges.pathHasRetrace(&r.path, c.gs.ctm);
            r.big = try bigpath.Big.create(r.gpa, .{
                .m = c.gs.ctm,
                .region = region,
                .wdev = wdev,
                .cap = c.gs.cap,
                // las mismas condiciones que en paint (con transparencia puede hacer falta entero: wholePath)
                .thin_ok = !retrace_big and !knockout.oneObject(c) and lw > 0 and wdev < c.thinLimit() and !c.center_mode and c.gs.stroke.cs.* != .pattern and c.gs.dash.len == 0 and r.ss == 1 and c.gs.cvx == null,
                .area_ok = r.ss == 1 and c.gs.cvx == null and !c.center_mode and !c.clip_center and fill_solid and r.rec == null and !r.avg_all,
                .needle_ok = r.ss == 1 and c.gs.cvx == null and fill_solid and !region.isEmpty() and region.area() <= nube.MAX_AREA,
            });
        }
        try r.big.?.spill(&r.path);
    }

    /// Deja en r.path el path entero aunque haya salido por bloques. false: ya no se puede (va por
    /// acumuladores, que solo se eligen sin transparencia al empezar el path).
    fn wholePath(c: *Ctx) !bool {
        const r = c.r;
        const b = r.big orelse return true;
        if (b.p.thin_ok) return false;
        b.finishBuild(&r.path) catch |e| {
            r.big = null;
            b.destroy();
            r.path.reset();
            return e;
        };
        r.big = null;
        defer b.destroy();
        try b.materialize(&r.path);
        return true;
    }

    /// Pintado de un path gigante: lo mismo que paint con el path entero.
    fn paintBig(c: *Ctx, b: *bigpath.Big, fill: ?raster.FillRule, stroke: bool, close: bool) anyerror!void {
        const r = c.r;
        if (c.gs.clip_pend != null) try c.materializeClipPend();
        r.canvasReady(c.dst);
        defer b.destroy();
        defer if (prof_on) std.debug.print("bigpath {s}: espera {d} ms, preparar {d} ms, bandas {d} ms\n", .{ @tagName(b.mode), bigpath.prof_wait.load(.monotonic) / 1000000, bigpath.prof_prep.load(.monotonic) / 1000000, bigpath.prof_bands.load(.monotonic) / 1000000 });
        if (close) try r.path.close(r.gpa);
        b.finishBuild(&r.path) catch |e| {
            r.path.reset();
            return e;
        };
        const region = c.gs.clip_box.intersect(c.dst.r);
        const same = region.eql(b.p.region) and std.meta.eql(c.gs.ctm, b.p.m);
        const needles_now = r.ss == 1 and !r.point_blend and c.gs.cvx == null and c.gs.fill.cs.* != .pattern and r.nube_px_budget >= region.area();
        if (b.mode == .store) {
            // nube de agujas que solo se rellena: sus muestras ya están encendidas
            if (fill == .nonzero and !stroke and c.pending_clip == null and b.hasNeedles() and same and needles_now) {
                defer r.path.reset();
                c.flushSplats();
                r.edges.reset();
                r.nube_px_budget -|= @max(region.area(), 4096);
                try c.paintNeedlesBig(b, region);
                return;
            }
            // trazo fino puro (sin relleno ni recorte pendiente): su tinta ya se acumuló por bloques
            const thin_now = r.ss == 1 and c.gs.cvx == null and c.gs.stroke.cs.* != .pattern and c.gs.dash.len == 0 and c.gs.cap == b.p.cap and c.strokeWidth() * c.gs.ctm.scale() == b.p.wdev;
            if (fill == null and stroke and c.pending_clip == null and b.hasThin() and same and thin_now) {
                defer r.path.reset();
                c.flushSplats();
                const sink = canvas.FillSink{
                    .dst = c.dst,
                    .paint = .{ .solid = c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]) },
                    .alpha = @floatCast(c.gs.CA),
                    .clip = if (c.gs.clip) |k| k.mask else null,
                    .clip_rect = if (c.clipRectCovers(b.p.region)) null else c.gs.clip_rect,
                    .clip_rect_center = c.gs.clip_rect_center,
                    .smask = c.smaskFor(b.p.region),
                    .blend = c.gs.blend,
                };
                try c.preDirect();
                c.recBad();
                const tps = tnow();
                try b.emitThin(&sink);
                profAdd(6, tnow() - tps);
                return;
            }
            // lo demás, con el path entero, como siempre
            try b.materialize(&r.path);
            return c.paint(fill, stroke, false);
        }
        defer r.path.reset();
        if (!same) {
            // (contenido anómalo: el estado cambió a mitad del path; se pinta con el del principio)
            dbg("path gigante: el estado gráfico cambió al construirlo", .{});
            if (!c.dst.r.containsRect(b.p.region)) return;
        }
        if (fill) |rule| fill_blk: {
            c.flushSplats();
            r.edges.reset();
            if (rule == .nonzero and b.hasNeedles() and needles_now and r.nube_px_budget >= b.p.region.area()) {
                r.nube_px_budget -|= @max(b.p.region.area(), 4096);
                try c.paintNeedlesBig(b, b.p.region);
                break :fill_blk;
            }
            try c.fillBig(b, rule);
        }
        if (stroke) {
            c.flushSplats();
            const sink = canvas.FillSink{
                .dst = c.dst,
                .paint = .{ .solid = c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]) },
                .alpha = @floatCast(c.gs.CA),
                .clip = if (c.gs.clip) |k| k.mask else null,
                .clip_rect = if (c.clipRectCovers(b.p.region)) null else c.gs.clip_rect,
                .clip_rect_center = c.gs.clip_rect_center,
                .smask = c.smaskFor(b.p.region),
                .blend = c.gs.blend,
            };
            try c.preDirect();
            c.recBad();
            const tps = tnow();
            try b.emitThin(&sink);
            profAdd(6, tnow() - tps);
        }
        if (c.pending_clip) |rule| {
            c.pending_clip = null;
            try c.clipBig(b, rule);
        }
    }

    fn paintNeedlesBig(c: *Ctx, b: *bigpath.Big, reg: IRect) !void {
        const sink = canvas.FillSink{
            .dst = c.dst,
            .paint = .{ .solid = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]) },
            .alpha = @floatCast(c.gs.ca),
            .clip = if (c.gs.clip) |k| k.mask else null,
            .clip_rect = if (c.clipRectCovers(reg)) null else c.gs.clip_rect,
            .clip_rect_center = c.gs.clip_rect_center,
            .smask = c.smaskFor(reg),
            .blend = c.gs.blend,
        };
        try c.preDirect();
        c.recBad();
        const tn = tnow();
        b.emitNeedles(&sink);
        profAdd(4, tnow() - tn);
    }

    /// Relleno liso desde el acumulador de área: como fillEdges → fillWith → raster.fill.
    fn fillBig(c: *Ctx, b: *bigpath.Big, rule: raster.FillRule) !void {
        const r = c.r;
        const st = b.edgeStats();
        const alpha = c.gs.ca;
        if (b.lineCount() == 0 or !(alpha > 0)) return;
        const region = c.gs.clip_box.intersect(c.dst.r).intersect(b.p.region);
        if (region.intersect(st.bbox()).isEmpty()) return;
        // (sin aristas que grabar: la copia de mosaico en curso no se puede repetir)
        if (r.rec != null) c.recBad();
        if (r.defer_dst) |dd| {
            if (dd == c.dst) try r.flushDeferred();
        }
        const sm_need = region.intersect(IRect.fromRect(.{ .x0 = st.minx, .y0 = st.miny, .x1 = st.maxx, .y1 = st.maxy }).outset(1));
        const sink = canvas.FillSink{
            .dst = c.dst,
            .paint = .{ .solid = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]) },
            .alpha = @floatCast(alpha),
            .clip = if (c.gs.clip) |k| k.mask else null,
            .clip_rect = if (c.clipRectCovers(region)) null else c.gs.clip_rect,
            .clip_rect_center = c.gs.clip_rect_center,
            .smask = c.smaskFor(sm_need),
            .blend = c.gs.blend,
        };
        const t0 = tnow();
        try b.emitArea(rule, region.intersect(st.bbox()), &sink);
        profAdd(4, tnow() - t0);
    }

    /// Recorte desde el acumulador de área: como clipPath → clipEdges.
    fn clipBig(c: *Ctx, b: *bigpath.Big, rule: raster.FillRule) !void {
        try c.materializeClips();
        const r = c.r;
        const st = b.edgeStats();
        const region = c.gs.clip_box.intersect(c.dst.r).intersect(b.p.region).intersect(st.bbox());
        if (region.isEmpty() or b.lineCount() == 0) {
            c.gs.clip_box = .{};
            return;
        }
        const tp = tnow();
        defer profAdd(5, tnow() - tp);
        const m = try Mask.init(r.gpa, region, 0);
        errdefer m.deinit(r.gpa);
        const sink = canvas.MaskSink{ .m = m };
        try b.emitArea(rule, region, &sink);
        if (c.gs.clip) |old| {
            // intersección con el recorte anterior
            const w = region.w();
            var y = region.y0;
            while (y < region.y1) : (y += 1) {
                const row = m.data[@as(usize, @intCast(y - region.y0)) * w ..][0..w];
                for (row, 0..) |*v, i| {
                    if (v.* == 0) continue;
                    const o = old.mask.at(region.x0 + @as(i32, @intCast(i)), y);
                    v.* = @intCast((@as(u32, v.*) * o + 127) / 255);
                }
            }
        }
        const k = try r.gpa.create(Clip);
        k.* = .{ .mask = m };
        c.releaseClip(c.gs.clip);
        c.gs.clip = k;
        c.gs.clip_box = region;
    }

    /// Polígono (solo rectas) más pequeño que un píxel con color liso: su tinta (área) en el
    /// centroide, como los glifos diminutos. false: no aplica.
    /// Relleno pequeño de color liso sobre el lienzo de la cola de tinta: a la cola (se aplana
    /// y se rellena al componerla, por bandas en paralelo, con las mismas cuentas que aquí).
    fn queueSmallFill(c: *Ctx, rule: raster.FillRule) bool {
        const r = c.r;
        const path = &r.path;
        const nv = path.verbs.items.len;
        if (nv == 0 or nv > 256 or r.ss != 1 or c.gs.cvx != null or c.center_mode or r.avg_all or c.dst.cmyk_data != null) return false;
        if (c.gs.fill.cs.* == .pattern or !(c.gs.ca > 0)) return false;
        if (r.splat_dst != c.dst or c.gs.clip != null or c.gs.clip_pend != null or c.hasSmask() or
            c.gs.blend != .normal or r.rec != null or r.defer_dst == c.dst) return false;
        const m = c.gs.ctm;
        var minx: f64 = std.math.inf(f64);
        var maxx: f64 = -std.math.inf(f64);
        var miny: f64 = std.math.inf(f64);
        var maxy: f64 = -std.math.inf(f64);
        for (path.pts.items) |p| {
            const q = m.apply(p[0], p[1]);
            minx = @min(minx, q[0]);
            maxx = @max(maxx, q[0]);
            miny = @min(miny, q[1]);
            maxy = @max(maxy, q[1]);
        }
        // pequeño (sin el camino de bandas de fillWith ni el de raster.fill) y con coordenadas
        // normales
        if (!(maxx - minx <= 64 and maxy - miny <= 64)) return false;
        if (!(@abs(minx) < 1e6 and @abs(maxx) < 1e6 and @abs(miny) < 1e6 and @abs(maxy) < 1e6)) return false;
        const clip = c.gs.clip_box.intersect(c.dst.r);
        if (clip.isEmpty()) return true;
        // un rectángulo que cubre la zona entera (o nada) va por su camino propio en paint
        if (path.asRect()) |ur| {
            if (rectCoverage(ur, m, clip) != .partial) return false;
        }
        // filas que puede tocar (las aristas quedan dentro de la caja de los puntos)
        const y0 = @max(@as(i32, @intFromFloat(@floor(miny))) - 1, clip.y0);
        const y1 = @min(@as(i32, @intFromFloat(@floor(maxy))) + 2, clip.y1);
        const x0 = @max(@as(i32, @intFromFloat(@floor(minx))) - 1, clip.x0);
        const x1 = @min(@as(i32, @intFromFloat(@floor(maxx))) + 2, clip.x1);
        if (y1 <= y0 or x1 <= x0) return true;
        if (c.gs.clip_rect != null and !c.clipRectCovers(.{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 })) return false;
        return r.queueFill(path, .{
            .v0 = 0,
            .v1 = 0,
            .p0 = 0,
            .p1 = 0,
            .ctm = m,
            .clip = clip,
            .rule = rule,
            .rgb = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]),
            .alpha = c.gs.ca,
            .y0 = y0,
            .y1 = y1,
            .x0 = x0,
            .x1 = x1,
        });
    }

    /// Trazo que cabe en un píxel: su área, como tinta en la cola. De uno en uno, miles de trazos de
    /// milésimas de píxel se redondearían todos a nada en un lienzo de 8 bits.
    fn strokeTiny(c: *Ctx) !bool {
        const r = c.r;
        const pts = r.path.pts.items;
        if (pts.len < 2 or pts.len > 8 or r.ss != 1 or c.gs.cvx != null or c.gs.dash.len != 0 or c.gs.stroke.cs.* == .pattern) return false;
        if (r.splat_dst != c.dst or r.rec != null or c.gs.blend != .normal or c.hasSmask()) return false;
        const lw = c.strokeWidth();
        const wd = lw * c.gs.ctm.maxScale();
        if (!(lw > 0) or !(wd < 1)) return false;
        const a = c.gs.ctm.apply(pts[0][0], pts[0][1]);
        var lo = a;
        var hi = a;
        for (pts[1..]) |p| {
            const q = c.gs.ctm.apply(p[0], p[1]);
            for (0..2) |k| {
                lo[k] = @min(lo[k], q[k]);
                hi[k] = @max(hi[k], q[k]);
            }
        }
        if (!(hi[0] - lo[0] + wd < 1) or !(hi[1] - lo[1] + wd < 1)) return false;
        var area: f64 = 0;
        var mid = [2]f64{ (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2 };
        const vb = r.path.verbs.items;
        if (pts.len == 2 and vb.len == 2 and vb[0] == .move and vb[1] == .line) {
            // un segmento: rectángulo y remates en espacio de usuario, por el determinante
            const len = std.math.hypot(pts[1][0] - pts[0][0], pts[1][1] - pts[0][1]);
            const caps: f64 = switch (c.gs.cap) {
                .butt => 0,
                .round => std.math.pi / 4.0,
                .square => if (len > 0) 1 else 0,
            };
            area = (len * lw + caps * lw * lw) * @abs(c.gs.ctm.det());
        } else {
            r.edges.reset();
            const ink = try raster.strokePath(r.gpa, &r.path, c.gs.ctm, .{
                .width = lw,
                .cap = c.gs.cap,
                .join = c.gs.join,
                .miter_limit = c.gs.miter,
                .flat_tol = if (c.r.os > 1.0 or c.r.avg_all or c.r.ss > 1) 0.03 else raster.FLAT_TOL,
            }, &r.edges);
            const e = &r.edges;
            defer e.reset();
            if (!(e.abs_area > 0)) return true;
            // (las piezas de un trazo se pisan en las esquinas: como mucho, su caja)
            area = @min(e.abs_area, @as(f64, e.maxx - e.minx) * (e.maxy - e.miny)) * ink;
            mid = .{ (e.minx + e.maxx) / 2, (e.miny + e.maxy) / 2 };
        }
        if (!(area > 0)) return true;
        if (c.r.defer_dst) |dd| {
            if (dd == c.dst) try c.r.flushDeferred();
        }
        const g = text.splatGeom(mid[0], mid[1], area) orelse return true;
        var al = text.splatAlphas(g, area, c.gs.CA, c.gs.clip_box.intersect(c.dst.r)) orelse return true;
        const cl_res = try c.clipMaskFor(.{ .x0 = g.x0, .y0 = g.y0, .x1 = g.x0 + 2, .y1 = g.y0 + 2 });
        if (cl_res == .none) return true;
        if (cl_res == .mask) {
            const mk = cl_res.mask;
            for (&al, 0..) |*v, i| {
                if (v.* > 0) v.* *= @as(f32, @floatFromInt(mk.at(g.x0 + @as(i32, @intCast(i & 1)), g.y0 + @as(i32, @intCast(i >> 1))))) * (1.0 / 255.0);
            }
        }
        if (c.gs.clip_rect) |cr| for (&al, 0..) |*v, i| {
            if (v.* > 0) v.* *= canvas.rectCovAt(cr, c.gs.clip_rect_center, g.x0 + @as(i32, @intCast(i & 1)), g.y0 + @as(i32, @intCast(i >> 1)));
        };
        r.canvasReady(c.dst);
        r.queueSplatDirect(g.x0, g.y0, al, c.gs.stroke.cs.toRGB(c.gs.stroke.c[0..]));
        return true;
    }

    fn fillTiny(c: *Ctx) bool {
        const r = c.r;
        const path = &r.path;
        const pts = path.pts.items;
        if (pts.len < 3 or pts.len > 64 or r.ss != 1 or c.gs.cvx != null or c.center_mode or c.dst.cmyk_data != null) return false;
        if (c.gs.fill.cs.* == .pattern) return false;
        const t = switch (tinyPoly(path, c.gs.ctm)) {
            .no => return false,
            .empty => return true, // sin área: no pinta
            .ok => |t| t,
        };
        // los rellenos aplazados van antes (la cola de tinta la gestiona el propio splat: vaciarla
        // aquí, uno a uno, la hundiría)
        if (c.r.defer_dst) |dd| {
            if (dd == c.dst) c.r.flushDeferred() catch return false;
        }
        const rgb = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]);
        if (c.r.splat_dst == c.dst and !c.hasSmask() and c.gs.blend == .normal and c.r.rec == null and c.r.defer_dst != c.dst and c.gs.clip_pend == null and !c.gs.clip_rect_center) {
            if (c.gs.clip) |k| if (k.scope_ctx == c) {
                _ = c.activateClipEdgeScope(k) catch false;
            };
            const box = c.gs.clip_box.intersect(c.dst.r);
            const mk = if (c.gs.clip) |k| k.mask else null;
            if (tinyPolySub(t.x, t.y, t.area, c.gs.ca, box, c.gs.clip_rect, mk)) |ps| {
                r.canvasReady(c.dst);
                r.queueSplatDirectEx(ps.x, ps.y, ps.a, rgb, true);
                return true;
            }
        }
        text.splat(c, t.x, t.y, t.area, rgb, c.gs.ca);
        return true;
    }

    pub fn fillEdges(c: *Ctx, edges_in: *raster.Edges, rule: raster.FillRule, ps: *const PaintState, alpha: f64) !void {
        if (edges_in.lines.items.len == 0 or !(alpha > 0)) return;
        const region = c.gs.clip_box.intersect(c.dst.r).intersect(edges_in.bbox());
        if (region.isEmpty()) return;
        // Un patrón ejecuta contenido anidado, que usa el trazado y las aristas del renderizador:
        // mientras tanto, los del relleno en curso quedan aparte.
        const r = c.r;
        var own_edges: raster.Edges = undefined;
        var edges = edges_in;
        const swap = ps.cs.* == .pattern;
        var saved_path: Path = undefined;
        if (swap) {
            saved_path = r.path;
            r.path = .{};
            if (edges_in == &r.edges) {
                own_edges = r.edges;
                r.edges = .{};
                edges = &own_edges;
            }
        }
        defer if (swap) {
            r.path.deinit(r.gpa);
            r.path = saved_path;
            if (edges != edges_in) {
                r.edges.deinit(r.gpa);
                r.edges = own_edges;
            }
        };
        if (ps.cs.* == .pattern and ps.pat == .ref) {
            // (un mosaico no puede pintarse consigo mismo)
            if (!r.enter(ps.pat.ref.num)) return;
        }
        defer if (ps.cs.* == .pattern and ps.pat == .ref) r.leave();
        if (ps.cs.* == .pattern and ps.pat == .ref) {
            if (try c.fillTiling(edges, rule, ps, alpha, region)) return;
        }
        // ISO 32000-1 Tabla 76: un patrón de sombreado (PatternType 2) puede definir /ExtGState
        // propio (p. ej. /BM /Multiply, /ca, /SMask) que aplica al pintado del sombreado.
        var p2_gs_pushed = false;
        var eff_alpha = alpha;
        if (ps.cs.* == .pattern and ps.pat != .null) {
            if (r.doc.resolve(ps.pat).getDict()) |pd| {
                if (r.doc.getInt(pd, "PatternType", 1) == 2) {
                    if (pd.get("ExtGState")) |egso| {
                        if (r.doc.resolve(egso).getDict()) |egsd| {
                            try c.pushState();
                            p2_gs_pushed = true;
                            try c.applyExtGState(egsd);
                            if (!(r.shape_only and !c.gs.ais)) {
                                if (r.doc.getDictKey(egsd, "ca").asNum()) |pat_ca| {
                                    eff_alpha *= std.math.clamp(pat_ca, 0, 1);
                                }
                            }
                        }
                    }
                }
            }
        }
        defer if (p2_gs_pushed) c.popState();
        var holder = PaintHolder{};
        defer holder.deinit(c.r.gpa);
        const p = c.resolvePaint(ps, &holder) orelse return;
        const old_cmyk = c.cmyk_fill;
        c.cmyk_fill = if (c.dst.cmyk_data != null and p == .solid) ps.cs.toCMYK(ps.c[0..]) else null;
        defer c.cmyk_fill = old_cmyk;
        try c.fillWith(edges, rule, p, eff_alpha);
    }

    /// Celdas de hasta un píxel se pintan con su color medio: en cada píxel cabe al menos una entera, así
    /// que su media es la del mosaico. Las mayores se muestrean (fillTilingSS: 4 muestras por celda o más).
    const TILE_AVG_PX = 1.0;
    const TILE_AVG_MULTI_PX = 0.25;
    /// Copias como máximo para dibujar un mosaico directamente (sin textura).
    const TILE_DIRECT_MAX = 4096;

    fn patternMatrix(c: *Ctx, pd: Dict, base: Matrix) Matrix {
        var pm = Matrix{};
        if (c.r.doc.getDictKey(pd, "Matrix").getArray()) |a| {
            if (a.len == 6) {
                var v: [6]f64 = undefined;
                for (a, 0..) |x, i| v[i] = c.r.doc.resolve(x).asNum() orelse 0;
                pm = Matrix.fromArray(v);
            }
        }
        return pm.mul(base);
    }

    /// ¿Tiene `res /Pattern` algún patrón de mosaico (PatternType 1)? Los sombreados (tipo 2)
    /// no son mosaicos anidados y no requieren sobremuestreo de varias pasadas.
    fn hasNestedTiling(doc: *Doc, res: Dict) bool {
        const pd = doc.getDictKey(res, "Pattern").getDict() orelse return false;
        for (pd.entries) |e| {
            const p = doc.resolve(e.val).getDict() orelse continue;
            if (doc.getInt(p, "PatternType", 1) == 1) return true;
        }
        return false;
    }

    /// Mosaico de una sola copia visible y sin mosaicos anidados: no hay copias contiguas que
    /// puedan dejar costuras, así que se dibuja a 1× directamente (16× menos trabajo que 4×4).
    fn fillTilingSingle(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        const cr = tileCopyRange(tl, m, region) orelse return false;
        if (cr.count() != 1) return false;
        const w: usize = @intCast(region.w());
        const h: usize = @intCast(region.h());
        var small = try Pixmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) });
        defer small.deinit(gpa);
        const to_small = Matrix.translate(-@as(f64, @floatFromInt(region.x0)), -@as(f64, @floatFromInt(region.y0)));
        const ctm = Matrix.translate(@as(f64, @floatFromInt(cr.ib)) * tl.xstep, @as(f64, @floatFromInt(cr.j0)) * tl.ystep).mul(m).mul(to_small);
        {
            const old_defer = r.defer_dst;
            r.defer_dst = null;
            defer r.defer_dst = old_defer;
            const sub = try gpa.create(Ctx);
            defer gpa.destroy(sub);
            sub.* = Ctx.init(r, &small, tl.res, ctm);
            defer sub.finish();
            sub.gs.clip_box = small.r;
            sub.t3_depth = c.t3_depth;
            r.depth += 1;
            defer r.depth -= 1;
            try sub.clipRect(tl.bbox);
            if (!sub.gs.clip_box.isEmpty() and r.takeTileEval(r.depth >= 2, tl.content.len)) {
                _ = copies_drawn.fetchAdd(1, .monotonic);
                r.tile_copies += 1;
                try sub.runCached(tl.content);
                try sub.onionEnd();
                sub.flushSplats();
            }
        }
        r.canvasReady(c.dst);
        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        try c.compositeSmall(&small, region.x0, region.y0, w, h, alpha, if (full_cov) null else edges, rule);
        return true;
    }

    /// Patrón de mosaico con modos de mezcla internos (ISO 32000-1 §11.6.7): el mosaico se
    /// comporta como un grupo de transparencia NO AISLADO respecto al fondo actual `c.dst`.
    noinline fn fillTilingBackdrop(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        if (r.depth > 256 or !r.hasTileEval(r.depth >= 1)) return true;
        const cr = tileCopyRange(tl, m, region) orelse return false;
        if (cr.count() == 0) return true;
        if (cr.count() > TILE_DIRECT_MAX * 4) return false;
        if (region.area() > (4 << 20)) return false;
        try c.onionEnd();
        try c.preDirect();
        c.flushSplats();
        c.recBad();
        c.dst.markFBad();
        r.canvasReady(c.dst);

        const Helper = struct {
            fn renderCopies(ctx: *Ctx, dst_pix: *Pixmap, tiling: *const pattern.Tiling, mat: Matrix, range: CopyRange) !void {
                const rr = ctx.r;
                const g = rr.gpa;
                const old_defer = rr.defer_dst;
                rr.defer_dst = null;
                defer rr.defer_dst = old_defer;
                rr.depth += 1;
                defer rr.depth -= 1;
                const sub = try g.create(Ctx);
                defer g.destroy(sub);
                const cst = try g.create(Cvx);
                defer g.destroy(cst);
                var j = range.j0;
                while (j <= range.j1) : (j += 1) {
                    var i = range.ib;
                    while (i <= range.i1) : (i += 1) {
                        const ctm = Matrix.translate(@as(f64, @floatFromInt(i)) * tiling.xstep, @as(f64, @floatFromInt(j)) * tiling.ystep).mul(mat);
                        if (rectCoverage(tiling.bbox, ctm, dst_pix.r) == .none) continue;
                        sub.* = Ctx.init(rr, dst_pix, tiling.res, ctm);
                        defer sub.finish();
                        sub.gs.clip_box = dst_pix.r;
                        sub.t3_depth = ctx.t3_depth;
                        cst.* = .{};
                        try sub.pushCvxRect(cst, tiling.bbox, ctm);
                        if (sub.gs.clip_box.isEmpty()) continue;
                        if (!rr.takeTileEval(rr.depth >= 2, tiling.content.len)) return;
                        _ = copies_drawn.fetchAdd(1, .monotonic);
                        rr.tile_copies += 1;
                        try sub.runCached(tiling.content);
                        try sub.onionEnd();
                        sub.flushSplats();
                    }
                }
            }
        };

        var bp = try r.borrowBackdropPix(region);
        defer r.returnBackdropPix(&bp.pix, bp.slot);
        const x0: usize = @intCast((region.x0 - c.dst.r.x0) * 4);
        const wb = region.w() * 4;
        var y = region.y0;
        while (y < region.y1) : (y += 1) {
            @memcpy(bp.pix.row(y), c.dst.row(y)[x0..][0..wb]);
        }
        try Helper.renderCopies(c, &bp.pix, tl, m, cr);

        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        if (c.gs.blend == .normal and c.gs.cvx == null) {
            const cl_mask: ?*const Mask = if (c.gs.clip == null and c.gs.clip_pend == null) null else switch (try c.clipMaskFor(region)) {
                .none => return true,
                .full => null,
                .mask => |mk| mk,
            };
            var edge_mask_owned: ?*Mask = null;
            defer if (edge_mask_owned) |emk| emk.deinit(gpa);
            if (!full_cov) {
                const emk = try Mask.init(gpa, region, 0);
                errdefer emk.deinit(gpa);
                const msink = canvas.MaskSink{ .m = emk };
                try raster.fill(gpa, edges, rule, .normal, region, &msink);
                edge_mask_owned = emk;
            }
            const cr_active = if (c.gs.clip_rect == null or c.clipRectCovers(region)) null else c.gs.clip_rect;
            const sm = c.smaskFor(region);
            const dw = region.w();
            const dh = region.h();
            if (c.dst.dirty) |drt| {
                const y0i: usize = @intCast(region.y0 - c.dst.r.y0);
                @memset(drt[y0i .. y0i + dh], 1);
            }
            var cov: [256]f32 = undefined;
            for (0..dh) |yi| {
                if (bp.pix.dirty) |d| if (d[yi] == 0) continue;
                const yy = region.y0 + @as(i32, @intCast(yi));
                const dst_row = c.dst.row(yy)[x0..][0..wb];
                const src_row = bp.pix.data[yi * wb ..][0..wb];
                var xi: usize = 0;
                while (xi < dw) : (xi += 256) {
                    const k: usize = @min(256, dw - xi);
                    const dchunk = dst_row[xi * 4 ..][0 .. k * 4];
                    const schunk = src_row[xi * 4 ..][0 .. k * 4];
                    if (std.mem.eql(u8, dchunk, schunk)) continue;
                    const px = region.x0 + @as(i32, @intCast(xi));
                    @memset(cov[0..k], @floatCast(alpha));
                    if (edge_mask_owned) |emk| emk.apply(yy, px, cov[0..k]);
                    if (cl_mask) |cl| cl.apply(yy, px, cov[0..k]);
                    if (cr_active) |cr_r| canvas.applyRectClip(cr_r, c.gs.clip_rect_center, yy, px, cov[0..k]);
                    if (sm) |smk| smk.apply(yy, px, cov[0..k]);
                    canvas.lerpPremul(dchunk, schunk, cov[0..k]);
                }
            }
            return true;
        }
        // Modo de fusión externo distinto de Normal (o recorte convexo): extraer la contribución
        // sin fondo mediante pasada alpha_only + removeBackdrop (ISO 32000-1 §11.4.4 / §11.6.7).
        var ogp = try r.borrowGroupPix(region);
        defer r.returnGroupPix(&ogp.pix, ogp.slot);
        {
            r.alpha_only = true;
            defer r.alpha_only = false;
            try Helper.renderCopies(c, &ogp.pix, tl, m, cr);
        }
        const dw = region.w();
        const dh = region.h();
        for (0..dh) |yi| {
            if (ogp.pix.dirty) |d| if (d[yi] == 0) continue;
            const yy = region.y0 + @as(i32, @intCast(yi));
            canvas.removeBackdrop(ogp.pix.data[yi * dw * 4 ..][0 .. dw * 4], bp.pix.data[yi * dw * 4 ..][0 .. dw * 4], c.dst.row(yy)[x0..][0..wb]);
        }
        try c.compositeSmall(&ogp.pix, region.x0, region.y0, dw, dh, alpha, if (full_cov) null else edges, rule);
        return true;
    }

    /// Mosaicos: celdas diminutas con su color medio; pocas copias grandes, dibujadas
    /// directamente con el recorte del relleno. false: que se encargue la textura.
    noinline fn fillTiling(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, ps: *const PaintState, alpha: f64, region: IRect) !bool {
        const r = c.r;
        const tft = tnow();
        const depth0 = r.depth;
        defer if (depth0 == 21) {
            profAdd(11, tnow() - tft);
        };
        const tex_small = r.tex_small;
        const po = ps.pat;
        const pd = r.doc.resolve(po).getDict() orelse return false;
        if (r.doc.getInt(pd, "PatternType", 1) != 1) return false;
        const tl = r.getTiling(po) orelse return false;
        if (r.depth > 0) r.nested_tile_used = true;
        const m = c.patternMatrix(pd, ps.pat_base);
        if (!m.isFinite()) return false;
        const vx = m.applyVec(tl.xstep, 0);
        const vy = m.applyVec(0, tl.ystep);
        const lx = @sqrt(vx[0] * vx[0] + vx[1] * vx[1]);
        const ly = @sqrt(vy[0] * vy[0] + vy[1] * vy[1]);
        if (!(lx > 0 and ly > 0)) return false;
        const under: ?[3]f32 = if (tl.colored) null else if (ps.cs.pattern) |u| u.toRGB(ps.c[0..]) else .{ 0, 0, 0 };
        // (al dibujar en varias pasadas hay muestras de sobra para celdas de un píxel o menos)
        const fine = r.tile_multi and @max(lx, ly) >= TILE_AVG_MULTI_PX * r.ss and
            (if (tileCopyRange(tl, m, region)) |n| n.count() <= TILE_DIRECT_MAX else false);
        // Dentro de tileAverage (`r.avg_all`), un mosaico anidado cuya celda en el lienzo de la
        // media (16×16) mide >= 1 texel NO se promedia ciegamente: puede cubrir solo una parte
        // de su celda (p. ej. la mitad roja) y promediarlo mezclaría lo que no cae en la zona.
        const avg_inner_draw = r.avg_all and under == null and @max(lx, ly) >= TILE_AVG_PX and r.depth <= 24 and
            alpha >= 1 and c.gs.blend == .normal and !c.hasSmask() and
            (if (tileCopyRange(tl, m, region)) |nc| nc.count() <= 64 else false);
        if ((r.avg_all and !avg_inner_draw) or (!r.avg_all and @max(lx, ly) < TILE_AVG_PX * r.ss * r.avg_k and !fine)) {
            const avg = c.tileAverage(po.ref.num, tl) orelse return r.avg_all;
            if (!(avg[3] > 0)) return true;
            const rgb: [3]f32 = under orelse .{ avg[0] / avg[3], avg[1] / avg[3], avg[2] / avg[3] };
            try c.fillWith(edges, rule, .{ .solid = rgb }, alpha * avg[3]);
            return true;
        }
        // dibujo directo: opaco, sin mezcla especial ni máscara suave
        if (under != null) return false;
        const has_blend = resMayHaveBlend(r, tl.res);
        if (has_blend and !r.avg_all and r.ss == 1 and !r.alpha_only and !r.shape_only) {
            if (try c.fillTilingBackdrop(edges, rule, tl, m, region, alpha)) return true;
        }
        const n = tileCopyRange(tl, m, region) orelse {
            dbg("mosaico {d}: sin rango (celda {d}x{d} px)", .{ po.ref.num, lx, ly });
            return false;
        };
        dbg("mosaico {d}: celda {d}x{d} px, {d} copias, region {d},{d}-{d},{d} ss {d}", .{ po.ref.num, lx, ly, n.count(), region.x0, region.y0, region.x1, region.y1, r.ss });
        if (n.count() == 0) return true;
        if (n.count() > TILE_DIRECT_MAX) return false;
        // Mosaicos profundamente anidados con ramificación real (>= 2 copias/nivel en >= 5 niveles):
        // delegar a la textura periódica cacheada (`pattern.Inst` / `r.tile_tex`) convierte O(b^D)
        // en O(D) sin afectar a mosaicos telescópicos que descienden por una copia o promedian rápido.
        const has_nested = hasNestedTiling(r.doc, tl.res);
        if (has_nested and n.count() >= 2 and !has_blend and !r.avg_all and
            r.tile_branch_depth >= 5) return false;
        // Patrón con sombreado y muchas copias solapadas sobre la región: construir la textura
        // periódica una sola vez en `r.tile_tex` evita re-evaluar decenas de sombreados por relleno.
        if (r.ss == 1 and !r.avg_all and n.count() >= 16 and lx <= 1024 and ly <= 1024 and
            tl.res.get("Shading") != null and !has_nested) return false;
        if (r.ss > 1 and tex_small and @max(lx, ly) <= 64 and n.count() > 8) return false;
        if (r.depth > 256 or !r.hasTileEval(r.depth >= 1)) return true;
        if (!r.avg_all and r.ss == 1 and !r.no_ss and n.count() == 1 and !has_nested) {
            if (try c.fillTilingSingle(edges, rule, tl, m, region, alpha)) return true;
        }
        if (!r.avg_all and r.ss == 1 and !r.no_ss) return try c.fillTilingSS(edges, rule, tl, m, region, alpha);
        r.canvasReady(c.dst);
        if (alpha < 1 or c.gs.blend != .normal or c.hasSmask()) return false;
        try c.pushState();
        defer c.popState();
        const cst = try r.gpa.create(Cvx);
        defer r.gpa.destroy(cst);
        cst.* = .{};
        if (c.fill_rect) |fr| {
            try c.pushCvxRect(cst, fr, c.gs.ctm);
        } else {
            try c.clipEdges(edges, rule);
        }
        if (c.gs.clip_box.isEmpty()) return true;
        const tdc = tnow();
        try c.drawTileCopies(tl, m);
        if (r.depth < 30) dbg("copias {d} px prof {d}: {d} us", .{ lx, r.depth, @divTrunc(tnow() - tdc, 1000) });
        return true;
    }

    const CopyRange = struct {
        ib: i64,
        i1: i64,
        j0: i64,
        j1: i64,
        fn count(cr: CopyRange) i64 {
            return (cr.i1 - cr.ib + 1) * (cr.j1 - cr.j0 + 1);
        }
    };

    /// Copias del mosaico (índices de periodo) que pueden tocar `region` (dispositivo).
    fn tileCopyRange(tl: *const pattern.Tiling, m: Matrix, region: IRect) ?CopyRange {
        const inv = m.invert() orelse return null;
        var umin: f64 = std.math.inf(f64);
        var umax: f64 = -std.math.inf(f64);
        var vmin: f64 = std.math.inf(f64);
        var vmax: f64 = -std.math.inf(f64);
        const rr = region.toRect();
        for ([_][2]f64{ .{ rr.x0, rr.y0 }, .{ rr.x1, rr.y0 }, .{ rr.x0, rr.y1 }, .{ rr.x1, rr.y1 } }) |pt| {
            const q = inv.apply(pt[0], pt[1]);
            umin = @min(umin, q[0]);
            umax = @max(umax, q[0]);
            vmin = @min(vmin, q[1]);
            vmax = @max(vmax, q[1]);
        }
        const bb = tl.bbox;
        const ia = (umin - bb.x1) / tl.xstep;
        const ib = (umax - bb.x0) / tl.xstep;
        const ja = (vmin - bb.y1) / tl.ystep;
        const jb = (vmax - bb.y0) / tl.ystep;
        const fi0 = @floor(@min(ia, ib) + 1e-9) + 1;
        const fi1 = @ceil(@max(ia, ib) - 1e-9) - 1;
        const fj0 = @floor(@min(ja, jb) + 1e-9) + 1;
        const fj1 = @ceil(@max(ja, jb) - 1e-9) - 1;
        if (!std.math.isFinite(fi0 + fi1 + fj0 + fj1)) return null;
        if (fi0 > fi1 or fj0 > fj1) return .{ .ib = 1, .i1 = 0, .j0 = 1, .j1 = 0 };
        if ((fi1 - fi0 + 1) * (fj1 - fj0 + 1) > 1e9) return null;
        return .{ .ib = @intFromFloat(fi0), .i1 = @intFromFloat(fi1), .j0 = @intFromFloat(fj0), .j1 = @intFromFloat(fj1) };
    }

    /// Dibuja las copias del mosaico que caen en el recorte actual (cada una recortada a su BBox
    /// por centro de píxel: las contiguas no dejan costuras).
    fn drawTileCopies(c: *Ctx, tl: *const pattern.Tiling, m: Matrix) !void {
        const r = c.r;
        if (!r.hasTileEval(r.depth >= 1)) return;
        const cr = tileCopyRange(tl, m, c.gs.clip_box) orelse return;
        if (cr.count() > TILE_DIRECT_MAX * 4) return;
        r.depth += 1;
        defer r.depth -= 1;
        const branched = cr.count() >= 2;
        if (branched) r.tile_branch_depth += 1;
        defer if (branched) {
            r.tile_branch_depth -= 1;
        };
        if (r.ss > 1 and cr.count() >= 3 and !(r.multi_shift and r.defer_virtual)) {
            if (try c.stampTileCopies(tl, m, cr)) return;
        }
        // Grabación: la primera copia entera dentro del recorte se dibuja grabando sus
        // rellenos; las demás copias interiores los repiten desplazados (son la misma copia
        // movida), sin interpretar ni recortar. Las del borde también, recortadas por el estado
        // de `c`, si lo grabado no se sale de la BBox de su copia.
        var rec = Recording{ .dst = c.dst, .clip = c.gs.clip, .clip_box = c.gs.clip_box, .clip_rect = c.gs.clip_rect, .clip_rect_center = c.gs.clip_rect_center };
        defer rec.deinit(r.gpa);
        // (la repetición usa el estado de `c`: debe pintar como el de una copia recién creada)
        const can_rec = !r.no_rec and !r.avg_all and cr.count() >= 4 and !c.center_mode and c.gs.blend == .normal and !c.hasSmask();
        var rec_state: enum { none, ok, bad } = .none;
        var rec_ij = [2]i64{ 0, 0 };
        var rec_edge = false;
        const sub = try r.gpa.create(Ctx);
        defer r.gpa.destroy(sub);
        const cst = try r.gpa.create(Cvx);
        defer r.gpa.destroy(cst);
        var j = cr.j0;
        while (j <= cr.j1) : (j += 1) {
            var i = cr.ib;
            while (i <= cr.i1) : (i += 1) {
                // (una grabación con copias de otras solo se puede repetir como referencia: si ya
                // no se puede, p. ej. porque se ha creado el lienzo, las demás copias van enteras)
                if (rec_state == .ok and rec.has_inst and c.instMode() == null) rec_state = .bad;
                const ctm = Matrix.translate(@as(f64, @floatFromInt(i)) * tl.xstep, @as(f64, @floatFromInt(j)) * tl.ystep).mul(m);
                const interior = can_rec and rec_state != .bad and c.copyInterior(ctm, tl.bbox);
                if (interior and rec_state == .ok and rec_edge) {
                    const off = m.applyVec(@as(f64, @floatFromInt(i - rec_ij[0])) * tl.xstep, @as(f64, @floatFromInt(j - rec_ij[1])) * tl.ystep);
                    _ = copies_drawn.fetchAdd(1, .monotonic);
                    r.tile_copies += 1;
                    try c.replay(&rec, off, false);
                    continue;
                }
                if (rectCoverage(tl.bbox, ctm, c.gs.clip_box) == .none) continue;
                const big = @abs(ctm.a) + @abs(ctm.b) + @abs(ctm.c) + @abs(ctm.d) > 1e6;
                if (!big) {
                    const dr = IRect.fromRect(ctm.transformRect(tl.bbox)).intersect(c.gs.clip_box);
                    if (dr.isEmpty()) continue;
                    // fuera de algún semiplano del recorte convexo
                    if (c.gs.cvx) |cv| {
                        const bb = tl.bbox;
                        const cs = [4][2]f64{ ctm.apply(bb.x0, bb.y0), ctm.apply(bb.x1, bb.y0), ctm.apply(bb.x0, bb.y1), ctm.apply(bb.x1, bb.y1) };
                        var out = false;
                        for (cv.p[0..cv.n]) |q| {
                            var all = true;
                            for (cs) |pt| {
                                if (q[0] * pt[0] + q[1] * pt[1] + q[2] > 1e-6) {
                                    all = false;
                                    break;
                                }
                            }
                            if (all) {
                                out = true;
                                break;
                            }
                        }
                        if (out) continue;
                    }
                }
                if (can_rec and rec_state == .none and !interior and c.gs.clip == null and c.gs.clip_rect == null and c.gs.clip_pend == null) {
                    // Primera copia y del borde: se graba aparte (pintando en un lienzo de
                    // usar y tirar del tamaño de la copia, sin el recorte de `c`) para poder
                    // repetirla ya en esta y en las demás.
                    try c.recordAside(tl, ctm, &rec);
                    if (rec.fills.items.len > 0 or rec.bad) {
                        rec_state = if (rec.bad) .bad else .ok;
                        rec_ij = .{ i, j };
                        if (rec_state == .ok) rec_edge = recWithin(&rec, ctm.transformRect(tl.bbox));
                        if (rec_state == .ok and rec.has_inst and c.instMode() == null) rec_state = .bad;
                    }
                }
                if (rec_edge and rec_state == .ok) {
                    const off = m.applyVec(@as(f64, @floatFromInt(i - rec_ij[0])) * tl.xstep, @as(f64, @floatFromInt(j - rec_ij[1])) * tl.ystep);
                    _ = copies_drawn.fetchAdd(1, .monotonic);
                    r.tile_copies += 1;
                    try c.replay(&rec, off, true);
                    continue;
                }
                if (rec_state == .ok and can_rec and !rec_edge) {
                    // Copia del borde con una grabación cuya caja se sale de la de su copia (el
                    // recorte por semiplanos no la ajusta en y): se repite igual, añadiendo al
                    // recorte de `c` el de la BBox de esta copia.
                    try c.pushState();
                    defer c.popState();
                    const k0 = c.gs.clip;
                    const p0 = c.gs.clip_pend;
                    const r0 = c.gs.clip_rect;
                    cst.* = .{};
                    try c.pushCvxRect(cst, tl.bbox, ctm);
                    if (c.gs.clip == k0 and c.gs.clip_pend == p0 and std.meta.eql(c.gs.clip_rect, r0)) {
                        if (c.gs.clip_box.isEmpty()) continue;
                        const off = m.applyVec(@as(f64, @floatFromInt(i - rec_ij[0])) * tl.xstep, @as(f64, @floatFromInt(j - rec_ij[1])) * tl.ystep);
                        _ = copies_drawn.fetchAdd(1, .monotonic);
                        r.tile_copies += 1;
                        try c.replay(&rec, off, true);
                        continue;
                    }
                }
                sub.* = Ctx.init(r, c.dst, tl.res, ctm);
                defer sub.finish();
                sub.gs.clip_box = c.gs.clip_box;
                if (c.gs.clip) |k| {
                    k.rc += 1;
                    sub.gs.clip = k;
                }
                if (c.gs.clip_pend) |p| {
                    p.rc += 1;
                    sub.gs.clip_pend = p;
                }
                sub.gs.clip_rect = c.gs.clip_rect;
                sub.gs.clip_rect_center = c.gs.clip_rect_center;
                sub.gs.cvx = c.gs.cvx;
                sub.t3_depth = c.t3_depth;
                cst.* = .{};
                try sub.pushCvxRect(cst, tl.bbox, ctm);
                if (sub.gs.clip_box.isEmpty()) continue;
                if (!r.takeTileEval(r.depth >= 2, tl.content.len)) return;
                _ = copies_drawn.fetchAdd(1, .monotonic);
                r.tile_copies += 1;
                if (interior and rec_state == .none) {
                    rec.clip_box = sub.gs.clip_box;
                    rec.parent = r.rec;
                    r.rec = &rec;
                    defer r.rec = rec.parent;
                    try sub.runCached(tl.content);
                    try sub.onionEnd();
                    rec_state = if (rec.bad) .bad else .ok;
                    rec_ij = .{ i, j };
                    // ¿todo lo grabado dentro de la caja de la copia? (entonces ya va recortado a
                    // su BBox y vale también para las copias del borde)
                    if (rec_state == .ok) rec_edge = recWithin(&rec, ctm.transformRect(tl.bbox));
                } else {
                    try sub.runCached(tl.content);
                    try sub.onionEnd();
                }
            }
        }
    }

    /// ¿La copia con matriz `ctm` (y BBox `bb`) queda entera dentro del recorte (caja y
    /// semiplanos), con margen? Entonces el recorte no la toca y sus rellenos solo dependen de
    /// la propia copia.
    fn copyInterior(c: *Ctx, ctm: Matrix, bb: Rect) bool {
        const dr = ctm.transformRect(bb);
        const box = c.gs.clip_box.intersect(c.dst.r).toRect();
        if (!(dr.x0 >= box.x0 + 1 and dr.y0 >= box.y0 + 1 and dr.x1 <= box.x1 - 1 and dr.y1 <= box.y1 - 1)) return false;
        if (c.gs.cvx) |cv| {
            const cs = [4][2]f64{ ctm.apply(bb.x0, bb.y0), ctm.apply(bb.x1, bb.y0), ctm.apply(bb.x0, bb.y1), ctm.apply(bb.x1, bb.y1) };
            for (cv.p[0..cv.n]) |q| {
                for (cs) |pt| {
                    if (q[0] * pt[0] + q[1] * pt[1] + q[2] < 1) return false;
                }
            }
        }
        return true;
    }

    /// ¿Todos los rellenos grabados dentro de la caja `cb` de su copia?
    fn recWithin(rec: *const Recording, cb: Rect) bool {
        for (rec.fills.items) |f| {
            if (f.bb[0] < cb.x0 - 0.01 or f.bb[1] < cb.y0 - 0.01 or f.bb[2] > cb.x1 + 0.01 or f.bb[3] > cb.y1 + 0.01) return false;
        }
        return true;
    }

    /// Graba los rellenos de la copia de matriz `ctm` dibujándola en un lienzo aparte (que se
    /// tira): con el recorte de su BBox, sin el de `c`. Si la copia es enorme no graba nada.
    fn recordAside(c: *Ctx, tl: *const pattern.Tiling, ctm: Matrix, rec: *Recording) !void {
        const r = c.r;
        const dr = ctm.transformRect(tl.bbox);
        if (!(dr.x1 - dr.x0 < 1024 and dr.y1 - dr.y0 < 1024 and @abs(dr.x0) < 1e7 and @abs(dr.y0) < 1e7)) return;
        const R = IRect.fromRect(dr).outset(1);
        if (R.isEmpty()) return;
        // Los rellenos solo se graban (dry): el lienzo es para lo demás, que invalida la
        // grabación; páginas nuevas del sistema, sin tocar (no ocupan memoria si nadie escribe).
        const big_alloc = @import("../heap.zig").page;
        var scratch = Pixmap{ .r = R, .data = try big_alloc.alloc(u8, R.area() * 4) };
        defer scratch.deinit(big_alloc);
        scratch.dither = c.dst.dither;
        rec.dst = &scratch;
        rec.dry = true;
        defer {
            rec.dst = c.dst;
            rec.dry = false;
        }
        const sub = try r.gpa.create(Ctx);
        defer r.gpa.destroy(sub);
        sub.* = Ctx.init(r, &scratch, tl.res, ctm);
        defer sub.finish();
        sub.gs.clip_box = R;
        sub.t3_depth = c.t3_depth;
        const cst = try r.gpa.create(Cvx);
        defer r.gpa.destroy(cst);
        cst.* = .{};
        try sub.pushCvxRect(cst, tl.bbox, ctm);
        if (sub.gs.clip_box.isEmpty()) return;
        const old_cb = rec.clip_box;
        rec.clip_box = sub.gs.clip_box;
        defer rec.clip_box = old_cb;
        rec.parent = r.rec;
        r.rec = rec;
        defer r.rec = rec.parent;
        try sub.runCached(tl.content);
        try sub.onionEnd();
    }

    fn replayDeferred(c: *Ctx, rec: *Recording, off: [2]f64, clipped: bool) !void {
        const r = c.r;
        const region = c.gs.clip_box.intersect(c.dst.r);
        if (region.isEmpty()) return;
        // las aristas de la grabación se copian una vez a la lista aplazada; cada copia solo
        // lleva su desplazamiento
        if (rec.dgen != r.dgen) {
            rec.dbase = @intCast(r.dlines.items.len);
            try r.dlines.appendSlice(r.gpa, rec.lines.items);
            rec.dgen = r.dgen;
        }
        const dx: f32 = @floatCast(off[0]);
        const dy: f32 = @floatCast(off[1]);
        const planes: []const [3]f64 = if (!clipped) &.{} else if (c.gs.cvx) |cv| cv.p[0..cv.n] else &.{};
        fills: for (rec.fills.items) |f| {
            const minx = f.bb[0] + dx;
            const miny = f.bb[1] + dy;
            const maxx = f.bb[2] + dx;
            const maxy = f.bb[3] + dy;
            // semiplanos que cortan la caja (véase fillWith)
            var cut: [32][3]f64 = undefined;
            var ncut: usize = 0;
            const cs = [4][2]f64{ .{ minx, miny }, .{ maxx, miny }, .{ minx, maxy }, .{ maxx, maxy } };
            for (planes) |q| {
                var nin: u32 = 0;
                for (cs) |pt| {
                    if (q[0] * pt[0] + q[1] * pt[1] + q[2] >= 1e-6) nin += 1;
                }
                if (nin == 0) continue :fills;
                if (nin < 4) {
                    cut[ncut] = q;
                    ncut += 1;
                }
            }
            const p0: u32 = @intCast(r.dplanes.items.len);
            try r.dplanes.appendSlice(r.gpa, cut[0..ncut]);
            try r.dfills.append(r.gpa, .{
                .l0 = rec.dbase + f.l0,
                .l1 = rec.dbase + f.l1,
                .dx = dx,
                .dy = dy,
                .minx = minx,
                .miny = miny,
                .maxx = maxx,
                .maxy = maxy,
                .rule = f.rule,
                .rgb = f.rgb,
                .alpha = @floatCast(f.alpha),
                .region = region,
                .p0 = p0,
                .p1 = @intCast(r.dplanes.items.len),
            });
            try r.deferredGrew();
            // (una vuelta de lote cambia dlines: lo que queda se vuelve a copiar)
            if (rec.dgen != r.dgen) {
                rec.dbase = @intCast(r.dlines.items.len);
                try r.dlines.appendSlice(r.gpa, rec.lines.items);
                rec.dgen = r.dgen;
            }
        }
    }

    /// ¿Puede ir una copia entera como referencia a su grabación (replayInst)? null: no; si
    /// no, si además se pinta (false: solo se graba, en un lienzo aparte que se tira).
    fn instMode(c: *const Ctx) ?bool {
        const r = c.r;
        if (!r.defer_virtual or r.ss <= 1 or c.center_mode or c.gs.clip != null or c.gs.clip_rect != null or c.gs.clip_pend != null or c.gs.blend != .normal or c.hasSmask()) return null;
        var dry = false;
        var it = r.rec;
        while (it) |rc| : (it = rc.parent) {
            if (rc.dst != c.dst) continue;
            if (rc.clip != null) return null;
            if (rc.dry) dry = true;
        }
        if (dry) return false;
        if (!((if (r.defer_dst) |dd| dd == c.dst else false) and !r.defer_lazy)) return null;
        return true;
    }

    /// Lienzo virtual: la copia entera va como una referencia a su grabación (compartida), a la
    /// lista aplazada si se pinta y a las grabaciones en curso sobre este lienzo; los hilos que
    /// pintan la despliegan (drawItems) con los mismos recortes que replayDeferred. false: no
    /// se puede.
    fn replayInst(c: *Ctx, rec: *Recording, off: [2]f64, clipped: bool) !bool {
        const r = c.r;
        const draws = c.instMode() orelse return false;
        const region = c.gs.clip_box.intersect(c.dst.r);
        if (region.isEmpty() or rec.fills.items.len == 0) return true;
        try r.shareRec(rec);
        const dx: f32 = @floatCast(off[0]);
        const dy: f32 = @floatCast(off[1]);
        const rb = rec.box();
        const bb = [4]f32{ rb[0] + dx, rb[1] + dy, rb[2] + dx, rb[3] + dy };
        // semiplanos del recorte que cortan la copia (si alguno la deja fuera entera, nada)
        var cut: [32][3]f64 = undefined;
        var ncut: usize = 0;
        if (clipped) if (c.gs.cvx) |cv| {
            const cs = [4][2]f64{ .{ bb[0], bb[1] }, .{ bb[2], bb[1] }, .{ bb[0], bb[3] }, .{ bb[2], bb[3] } };
            for (cv.p[0..cv.n]) |q| {
                var nin: u32 = 0;
                for (cs) |pt| {
                    if (q[0] * pt[0] + q[1] * pt[1] + q[2] >= 1e-6) nin += 1;
                }
                if (nin == 0) return true;
                if (nin < 4) {
                    cut[ncut] = q;
                    ncut += 1;
                }
            }
        };
        const w_child: u64 = @max(1, if (rec.weight > 0) rec.weight else @as(u64, rec.fills.items.len));
        var it = r.rec;
        while (it) |rc| : (it = rc.parent) {
            if (rc.dst != c.dst or rc.bad) continue;
            if (rc.weight >= Renderer.MAX_REC_WEIGHT) continue;
            rc.weight +|= w_child;
            const p0: u32 = @intCast(rc.planes.items.len);
            try rc.planes.appendSlice(r.gpa, cut[0..ncut]);
            try rc.fills.append(r.gpa, .{ .l0 = rec.g0, .l1 = rec.g1, .rule = .nonzero, .rgb = .{ 0, 0, 0 }, .alpha = 1, .bb = bb, .subpaths = 0, .abs_area = 0, .perim = 0, .inst = true, .dx = dx, .dy = dy, .p0 = p0, .p1 = @intCast(rc.planes.items.len) });
            rc.has_inst = true;
        }
        if (!draws) return true;
        const p0: u32 = @intCast(r.dplanes.items.len);
        try r.dplanes.appendSlice(r.gpa, cut[0..ncut]);
        try r.dfills.append(r.gpa, .{ .l0 = rec.g0, .l1 = rec.g1, .inst = true, .dx = dx, .dy = dy, .minx = bb[0], .miny = bb[1], .maxx = bb[2], .maxy = bb[3], .rule = .nonzero, .rgb = .{ 0, 0, 0 }, .alpha = 1, .region = region, .p0 = p0, .p1 = @intCast(r.dplanes.items.len) });
        try r.deferredGrew();
        return true;
    }

    /// Repite los rellenos grabados desplazados `off` (dispositivo), con el estado de `c`
    /// (con su recorte convexo si `clipped`: copias del borde).
    fn replay(c: *Ctx, rec: *Recording, off: [2]f64, clipped: bool) !void {
        const r = c.r;
        if (try c.replayInst(rec, off, clipped)) return;
        // (una grabación con copias de otras solo se repite así: drawTileCopies lo comprueba)
        std.debug.assert(!rec.has_inst);
        // lo normal en un lienzo de muestras: directamente a la lista aplazada (lo mismo que
        // haría fillWith con cada relleno, sin rehacer sus comprobaciones una a una)
        const direct = (c.center_mode or r.ss > 1) and c.gs.clip == null and c.gs.clip_rect == null and c.gs.clip_pend == null and c.gs.blend == .normal and !c.hasSmask() and
            (if (r.defer_dst) |dd| dd == c.dst else false) and !r.defer_lazy and !c.recording();
        if (direct) return c.replayDeferred(rec, off, clipped);
        var e = raster.Edges{};
        defer e.deinit(r.gpa);
        const dx: f32 = @floatCast(off[0]);
        const dy: f32 = @floatCast(off[1]);
        const old_cvx = c.gs.cvx;
        if (!clipped) c.gs.cvx = null; // la copia es interior: el recorte convexo no la toca
        defer c.gs.cvx = old_cvx;
        for (rec.fills.items) |f| {
            e.reset();
            try e.lines.ensureTotalCapacity(r.gpa, f.l1 - f.l0);
            for (rec.lines.items[f.l0..f.l1]) |ln| e.lines.appendAssumeCapacity(.{ .x0 = ln.x0 + dx, .y0 = ln.y0 + dy, .x1 = ln.x1 + dx, .y1 = ln.y1 + dy });
            e.minx = f.bb[0] + dx;
            e.miny = f.bb[1] + dy;
            e.maxx = f.bb[2] + dx;
            e.maxy = f.bb[3] + dy;
            e.subpaths = f.subpaths;
            e.abs_area = f.abs_area;
            e.pos_area = f.pos_area;
            e.neg_area = f.neg_area;
            e.perim = f.perim;
            try c.fillWith(&e, f.rule, .{ .solid = f.rgb }, f.alpha);
        }
    }

    /// Si el periodo del mosaico es un número entero de píxeles, una copia dibujada vale para
    /// todas: se dibuja una vez y se estampa (los recortes son binarios en el modo por muestras,
    /// así que el resultado es el mismo que dibujando cada copia). false: no se puede.
    fn stampTileCopies(c: *Ctx, tl: *const pattern.Tiling, m: Matrix, cr: CopyRange) !bool {
        const r = c.r;
        const tp = tnow();
        defer profAdd(2, tnow() - tp);
        const vx = m.applyVec(tl.xstep, 0);
        const vy = m.applyVec(0, tl.ystep);
        const near = struct {
            fn int(v: f64) ?i64 {
                if (!(@abs(v) < 1e7)) return null;
                const k = @round(v);
                if (@abs(v - k) > 1e-6) return null;
                return @intFromFloat(k);
            }
        };
        const dxi = near.int(vx[0]) orelse return false;
        const dxj = near.int(vx[1]) orelse return false;
        const dyi = near.int(vy[0]) orelse return false;
        const dyj = near.int(vy[1]) orelse return false;
        // la copia (0, 0), con su recorte de BBox
        const cell_r = m.transformRect(tl.bbox);
        if (!(cell_r.x1 - cell_r.x0 < 4096 and cell_r.y1 - cell_r.y0 < 4096 and @abs(cell_r.x0) < 1e7 and @abs(cell_r.y0) < 1e7)) return false;
        const R0 = IRect.fromRect(cell_r);
        if (R0.isEmpty()) return false;
        try c.flushCvx();
        try c.materializeClips();
        var tex = try Pixmap.init(r.gpa, R0);
        defer tex.deinit(r.gpa);
        tex.dither = r.ss == 4;
        {
            var sub = Ctx.init(r, &tex, tl.res, m);
            defer sub.finish();
            sub.t3_depth = c.t3_depth;
            sub.clip_center = true;
            try sub.clipRect(tl.bbox);
            sub.clip_center = false;
            try sub.runCached(tl.content);
            try sub.onionEnd();
        }
        try c.preDirect();
        if (c.dst.fdata != null) c.dst.markFBad();
        const clip = if (c.gs.clip) |k| k.mask else null;
        const box = c.gs.clip_box.intersect(c.dst.r);
        const tw = R0.w();
        var j = cr.j0;
        while (j <= cr.j1) : (j += 1) {
            var i = cr.ib;
            while (i <= cr.i1) : (i += 1) {
                const ox: i32 = @intCast(i * dxi + j * dyi);
                const oy: i32 = @intCast(i * dxj + j * dyj);
                const dr = IRect{ .x0 = R0.x0 + ox, .y0 = R0.y0 + oy, .x1 = R0.x1 + ox, .y1 = R0.y1 + oy };
                const ir = dr.intersect(box);
                if (ir.isEmpty()) continue;
                var y = ir.y0;
                while (y < ir.y1) : (y += 1) {
                    const src = tex.data[(@as(usize, @intCast(y - oy - R0.y0)) * tw + @as(usize, @intCast(ir.x0 - ox - R0.x0))) * 4 ..][0 .. ir.w() * 4];
                    const drow = c.dst.row(y)[@as(usize, @intCast(ir.x0 - c.dst.r.x0)) * 4 ..][0 .. ir.w() * 4];
                    var x: usize = 0;
                    while (x < ir.w()) : (x += 1) {
                        const sa: u32 = src[x * 4 + 3];
                        if (sa == 0) continue;
                        var cov: u32 = 255;
                        if (clip) |mk| cov = mk.at(ir.x0 + @as(i32, @intCast(x)), y);
                        if (cov == 0) continue;
                        if (cov == 255 and sa == 255) {
                            @memcpy(drow[x * 4 ..][0..4], src[x * 4 ..][0..4]);
                            continue;
                        }
                        const a = (sa * cov + 127) / 255;
                        inline for (0..4) |q| {
                            const sv = (@as(u32, src[x * 4 + q]) * cov + 127) / 255;
                            const dv: u32 = drow[x * 4 + q];
                            drow[x * 4 + q] = @intCast(@min(255, sv + (dv * (255 - a) + 127) / 255));
                        }
                    }
                }
            }
        }
        return true;
    }

    /// Mosaico dibujado a 4x4 muestras por píxel, cada muestra por su centro (sin suavizado):
    /// cada muestra cae en una sola copia, como en la geometría exacta, y la media de las 16 da
    /// el borde suavizado sin las costuras de componer copias semitransparentes.
    ///
    /// Con 16 muestras por píxel, los motivos menores que un píxel (mosaicos dentro de mosaicos)
    /// salen con ruido. Así que se dibuja varias veces, cada una con las muestras un poco corridas
    /// (`sample_shift`), y se promedia: 16 pasadas son 256 muestras por píxel, todas distintas.
    fn fillTilingSS(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        const w: usize = @intCast(region.w());
        const h: usize = @intCast(region.h());
        // (solo los mosaicos con otros mosaicos dentro tienen motivos menores que una muestra)
        const nested = hasNestedTiling(r.doc, tl.res);
        const passes: usize = if (!nested and !r.tile_multi) 1 else if (w * h <= TILE_PASS_AREA) 16 else if (w * h <= 4 * TILE_PASS_AREA) 4 else 1;
        if (passes == 1) return c.fillTilingPass(edges, rule, tl, m, region, alpha, null, .{ 0, 0 });
        if (try c.fillTilingSSFast(edges, rule, tl, m, region, alpha, passes)) return true;
        var small = Pixmap{ .r = .{ .x1 = @intCast(w), .y1 = @intCast(h) }, .data = try gpa.alloc(u8, w * h * 4) };
        defer small.deinit(gpa);
        const acc = try gpa.alloc(u16, w * h * 4);
        defer gpa.free(acc);
        @memset(acc, 0);
        const side: usize = if (passes == 16) 4 else 2;
        // Un mosaico muy pesado no se repite 16 veces. Se cuenta el trabajo de la primera pasada, no el
        // tiempo: el dibujo no puede depender de lo ocupada que esté la máquina. (El reloj solo corta
        // los que, repetidos, tardarían minutos.)
        const t0 = std.time.nanoTimestamp();
        const work0 = r.ops_count + r.tile_copies;
        var limit = passes;
        const was_multi = r.tile_multi;
        r.tile_multi = true;
        defer r.tile_multi = was_multi;
        const prev_nested = r.nested_tile_used;
        r.nested_tile_used = false;
        defer r.nested_tile_used = prev_nested or r.nested_tile_used;
        var done: usize = 0;
        while (done < limit) {
            // (salteadas: si hay que parar antes, las hechas siguen bien repartidas)
            const k = if (passes == 16) TILE_ORDER[done] else ([4]u8{ 0, 3, 1, 2 })[done];
            const sh = [2]f64{ (@as(f64, @floatFromInt(k % side)) + 0.5) / @as(f64, @floatFromInt(side)) - 0.5, (@as(f64, @floatFromInt(k / side)) + 0.5) / @as(f64, @floatFromInt(side)) - 0.5 };
            if (!try c.fillTilingPass(edges, rule, tl, m, region, alpha, &small, sh)) return false;
            for (acc, small.data[0 .. w * h * 4]) |*a, v| a.* += v;
            done += 1;
            if (done == 1) {
                if (!r.nested_tile_used) {
                    // /Pattern estaba en /Resources (p. ej. recursos compartidos de la página),
                    // pero la celda no ha pintado ningún mosaico anidado: basta una pasada.
                    limit = 1;
                } else {
                    const work = (r.ops_count + r.tile_copies) -| work0;
                    if (prof_on) std.debug.print("mosaico: trabajo de una pasada {d}\n", .{work});
                    limit = @min(passes, std.math.clamp(TILE_PASS_WORK / @max(work, 1), 1, 16));
                }
            }
            if (!r.hasTileEval(r.depth >= 1) or std.time.nanoTimestamp() - t0 > 20 * std.time.ns_per_s) break;
        }
        const n: u32 = @intCast(done);
        for (small.data[0 .. w * h * 4], acc) |*v, a| v.* = @intCast((@as(u32, a) + n / 2) / n);
        r.canvasReady(c.dst);
        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        try c.compositeSmall(&small, region.x0, region.y0, w, h, alpha, if (full_cov) null else edges, rule);
        return true;
    }

    /// Camino rápido de fillTilingSS: graba la escena virtual una sola vez (con margen de 1
    /// muestra) y evalúa todos los desplazamientos subpíxel en una sola pasada paralela por bandas
    /// (`drawReduceMulti`), fundiendo las pasadas horizontales (HX=4 o HX=2). false: usar el bucle
    /// multipasada normal.
    fn fillTilingSSFast(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64, passes: usize) !bool {
        const r = c.r;
        const gpa = r.gpa;
        const S = 4;
        if (r.defer_dst != null or r.no_defer) return false;
        const w: usize = @intCast(region.w());
        const h: usize = @intCast(region.h());
        if (w == 0 or h == 0 or w * h > (1 << 20)) return false;
        const big_alloc = @import("../heap.zig").page;
        var big = Pixmap{
            .r = .{ .x0 = -1, .y0 = -1, .x1 = @intCast(w * S + 1), .y1 = @intCast(h * S + 1) },
            .data = &.{},
            .dither = true,
        };
        defer big.deinit(big_alloc);
        const work0 = r.ops_count + r.tile_copies;
        const was_multi = r.tile_multi;
        r.tile_multi = true;
        defer r.tile_multi = was_multi;
        const prev_nested = r.nested_tile_used;
        r.nested_tile_used = false;
        defer r.nested_tile_used = prev_nested or r.nested_tile_used;
        r.defer_dst = &big;
        r.defer_virtual = true;
        r.multi_shift = true;
        r.multi_shift_ok = true;
        defer {
            r.multi_shift = false;
            r.defer_virtual = false;
            r.waitDeferred() catch {};
            r.clearDeferred();
            r.gfills.clearRetainingCapacity();
            r.glines.clearRetainingCapacity();
            r.gplanes.clearRetainingCapacity();
            r.gtraps.clearRetainingCapacity();
            r.gty0.clearRetainingCapacity();
            r.gty1.clearRetainingCapacity();
            r.gdith.clearRetainingCapacity();
            r.gdith_rgb.clearRetainingCapacity();
            r.gsegs.clearRetainingCapacity();
            r.ggen +%= 1;
            r.defer_dst = null;
        }
        const ox = region.x0;
        const oy = region.y0;
        const sf: f64 = S;
        const to_big = Matrix.translate(-@as(f64, @floatFromInt(ox)), -@as(f64, @floatFromInt(oy))).mul(Matrix.scaling(sf, sf));
        {
            var sub = Ctx.init(r, &big, tl.res, to_big);
            defer sub.finish();
            sub.gs.clip_box = big.r;
            sub.t3_depth = c.t3_depth;
            const old_ss = r.ss;
            r.ss = S;
            defer r.ss = old_ss;
            try sub.drawTileCopies(tl, m.mul(to_big));
            try sub.onionEnd();
        }
        if (!r.defer_virtual or !r.multi_shift_ok) return false;
        const work = (r.ops_count + r.tile_copies) -| work0;
        const limit: usize = if (!r.nested_tile_used) 1 else blk: {
            if (prof_on) std.debug.print("mosaico: trabajo de una pasada {d}\n", .{work});
            break :blk @min(passes, std.math.clamp(TILE_PASS_WORK / @max(work, 1), 1, 16));
        };
        try r.prepTraps();
        r.canvasReady(c.dst);
        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        const direct = full_cov and c.directOut(alpha);
        var small = Pixmap{ .r = .{ .x1 = @intCast(w), .y1 = @intCast(h) }, .data = if (direct) &.{} else try gpa.alloc(u8, w * h * 4) };
        defer if (!direct) small.deinit(gpa);
        const rout: RedOut = if (direct) .{ .dst = c.dst, .clip = c.gs.clip_box.intersect(c.dst.r), .ox = ox, .oy = oy } else .{ .small = &small };
        const vr = IRect{ .x0 = 0, .y0 = 0, .x1 = @intCast(w * S), .y1 = @intCast(h * S) };
        const tq = tnow();
        if (limit == 16) {
            const sh4 = [_][2]f32{ .{ 0, -0.375 }, .{ 0, -0.125 }, .{ 0, 0.125 }, .{ 0, 0.375 } };
            try Renderer.drawReduceMulti(4, gpa, vr, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared(), &sh4, rout);
        } else if (limit == 4) {
            const sh2 = [_][2]f32{ .{ 0, -0.25 }, .{ 0, 0.25 } };
            try Renderer.drawReduceMulti(2, gpa, vr, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared(), &sh2, rout);
        } else if (limit == 1) {
            const sh1 = [_][2]f32{.{ 0, 0 }};
            try Renderer.drawReduceMulti(1, gpa, vr, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared(), &sh1, rout);
        } else {
            const side: usize = if (passes == 16) 4 else 2;
            var shs: [16][2]f32 = undefined;
            for (0..limit) |di| {
                const k = if (passes == 16) TILE_ORDER[di] else ([4]u8{ 0, 3, 1, 2 })[di];
                shs[di] = .{
                    @floatCast((@as(f64, @floatFromInt(k % side)) + 0.5) / @as(f64, @floatFromInt(side)) - 0.5),
                    @floatCast((@as(f64, @floatFromInt(k / side)) + 0.5) / @as(f64, @floatFromInt(side)) - 0.5),
                };
            }
            try Renderer.drawReduceMulti(1, gpa, vr, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared(), shs[0..limit], rout);
        }
        dbg("ss-fast ({d} pasadas): dibujar y reducir {d} ms", .{ limit, @divTrunc(tnow() - tq, 1000000) });
        if (!direct) try c.compositeSmall(&small, ox, oy, w, h, alpha, if (full_cov) null else edges, rule);
        return true;
    }

    /// Una pasada: 4x4 muestras por píxel, corridas `sample_shift` (en muestras). Con `into` (del
    /// tamaño de la zona) deja ahí el resultado en vez de pintarlo.
    fn fillTilingPass(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64, into: ?*Pixmap, sample_shift: [2]f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        const S = 4;
        if (into == null and try c.stampTiling1x(edges, rule, tl, m, region, alpha)) return true;
        if (into == null and try c.stampTilingFast(edges, rule, tl, m, region, alpha)) return true;
        const w: usize = @intCast(region.w());
        const h_all: usize = @intCast(region.h());
        const hs: usize = std.math.clamp((1 << 20) / @max(w, 1), 1, h_all);
        // Páginas nuevas del sistema: ya vienen a cero (la primera banda no se borra y las
        // faltas de página se reparten entre los hilos que pintan); las demás bandas se borran.
        const big_alloc = @import("../heap.zig").page;
        // con rellenos aplazados propios el lienzo empieza virtual, sin memoria (véase drawReduce)
        const virt = r.defer_dst == null and !r.no_defer;
        var big = Pixmap{ .r = .{ .x1 = @intCast(w * S), .y1 = @intCast(hs * S) }, .data = if (virt) &.{} else try big_alloc.alloc(u8, w * S * hs * S * 4), .dither = true };
        defer big.deinit(big_alloc);
        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        // el resultado va directamente al lienzo si componerlo es copiar
        const direct = into == null and full_cov and c.directOut(alpha);
        var small = Pixmap{ .r = .{ .x1 = @intCast(w), .y1 = @intCast(hs) }, .data = if (direct) &.{} else try gpa.alloc(u8, w * hs * 4) };
        defer if (!direct) small.deinit(gpa);
        var y0: usize = 0;
        while (y0 < h_all) : (y0 += hs) {
            const hh = @min(hs, h_all - y0);
            const tq0 = tnow();
            if ((y0 > 0 or !@import("../heap.zig").pageFreshZero()) and big.data.len > 0) parallelZero(big.data);
            const tq1 = tnow();
            const oy = region.y0 + @as(i32, @intCast(y0));
            const ox = region.x0;
            const sf: f64 = S;
            const to_big = Matrix.translate(-@as(f64, @floatFromInt(ox)), -@as(f64, @floatFromInt(oy))).mul(Matrix.scaling(sf, sf)).mul(Matrix.translate(sample_shift[0], sample_shift[1]));
            // rellenos aplazados y dibujados por bandas en paralelo (si no hay ya otro lienzo así)
            const own_defer = r.defer_dst == null and !r.no_defer;
            if (own_defer) {
                r.defer_dst = &big;
                r.defer_virtual = true;
            }
            defer if (own_defer) {
                r.defer_virtual = false;
                r.waitDeferred() catch {};
                r.clearDeferred();
                r.gfills.clearRetainingCapacity();
                r.glines.clearRetainingCapacity();
                r.gplanes.clearRetainingCapacity();
                r.gtraps.clearRetainingCapacity();
                r.gty0.clearRetainingCapacity();
                r.gty1.clearRetainingCapacity();
                r.gdith.clearRetainingCapacity();
                r.gdith_rgb.clearRetainingCapacity();
                r.gsegs.clearRetainingCapacity();
                r.ggen +%= 1;
                r.defer_dst = null;
            };
            {
                var sub = Ctx.init(r, &big, tl.res, to_big);
                defer sub.finish();
                sub.gs.clip_box = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w * S), .y1 = @intCast(hh * S) };
                sub.t3_depth = c.t3_depth;
                const old_ss = r.ss;
                r.ss = S;
                defer r.ss = old_ss;
                try sub.drawTileCopies(tl, m.mul(to_big));
                try sub.onionEnd();
            }
            var reduced = false;
            r.canvasReady(c.dst);
            const rout: RedOut = if (direct) .{ .dst = c.dst, .clip = c.gs.clip_box.intersect(c.dst.r), .ox = ox, .oy = oy } else .{ .small = &small };
            if (own_defer and r.defer_virtual) {
                // todo aplazado: se pinta por bandas y se reduce ya (a `small` o al lienzo)
                try r.prepTraps();
                try Renderer.drawReduce(gpa, .{ .x1 = @intCast(w * S), .y1 = @intCast(hh * S) }, r.dfills.items, r.dlines.items, r.dplanes.items, r.shared(), rout);
                reduced = true;
            } else if (own_defer) try r.flushDeferred();
            const tq2 = tnow();
            defer dbg("ss: borrar {d} ms, dibujar {d} ms, reducir y componer {d} ms", .{ @divTrunc(tq1 - tq0, 1000000), @divTrunc(tq2 - tq1, 1000000), @divTrunc(tnow() - tq2, 1000000) });
            // reducción 4x4 (premultiplicada), por filas en paralelo
            const Red = struct {
                big: *const Pixmap,
                out: RedOut,
                w: usize,
                fn run(j: *const @This(), yy: usize) void {
                    const bw = j.w * S;
                    j.out.putReduced(yy, j.w, j.big.data[yy * S * bw * 4 ..], bw * 4);
                }
            };
            const red = Red{ .big = &big, .out = rout, .w = w };
            if (!reduced) parallel.forEach(hh, &red, Red.run);
            if (into) |p| {
                @memcpy(p.data[y0 * w * 4 ..][0 .. hh * w * 4], small.data[0 .. hh * w * 4]);
            } else if (!direct) try c.compositeSmall(&small, ox, oy, w, hh, alpha, if (full_cov) null else edges, rule);
        }
        return true;
    }

    /// ¿Componer el resultado de un mosaico por muestras es copiar (RedOut, putPx)? Opaco, modo
    /// Normal, sin recorte (salvo el de caja) ni máscara, sin copia en coma flotante ni grabación
    /// ni aplazamiento sobre este lienzo: lo que hace fillWith con el sombreador de compositeSmall.
    fn directOut(c: *Ctx, alpha: f64) bool {
        return alpha >= 1 and c.gs.clip == null and c.gs.clip_rect == null and c.gs.clip_pend == null and c.gs.cvx == null and !c.hasSmask() and c.gs.blend == .normal and c.dst.fdata == null and
            c.r.rec == null and !(if (c.r.defer_dst) |dd| dd == c.dst else false) and !c.r.defer_lazy;
    }

    /// Compone el resultado ya reducido (`small`, w×hh píxeles con origen ox, oy) con el estado
    /// actual (recorte, alfa, fusión, máscara suave).
    fn compositeSmall(c: *Ctx, small: *const Pixmap, ox: i32, oy: i32, w: usize, hh: usize, alpha: f64, mask_edges: ?*raster.Edges, mask_rule: raster.FillRule) !void {
        const gpa = c.r.gpa;
        const Sh = struct {
            pix: *const Pixmap,
            ox: i32,
            oy: i32,
            fn row(ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void {
                const sh: *const @This() = @ptrCast(@alignCast(ctx));
                const pw: usize = @intCast(sh.pix.r.w());
                const yy: usize = @intCast(y - sh.oy);
                for (out, 0..) |*o, k| {
                    const xx: usize = @intCast(x0 + @as(i32, @intCast(k)) - sh.ox);
                    const px = sh.pix.data[(yy * pw + xx) * 4 ..][0..4];
                    if (px[3] == 0) {
                        o.* = .{ 0, 0, 0, 0 };
                        continue;
                    }
                    const ia: f32 = 1.0 / @as(f32, @floatFromInt(px[3]));
                    o.* = .{ @as(f32, @floatFromInt(px[0])) * ia, @as(f32, @floatFromInt(px[1])) * ia, @as(f32, @floatFromInt(px[2])) * ia, @as(f32, @floatFromInt(px[3])) / 255.0 };
                }
            }
        };
        const old_cb = c.gs.clip_box;
        c.gs.clip_box = old_cb.intersect(.{ .x0 = ox, .y0 = oy, .x1 = ox + @as(i32, @intCast(w)), .y1 = oy + @as(i32, @intCast(hh)) });
        defer c.gs.clip_box = old_cb;
        const shd = Sh{ .pix = small, .ox = ox, .oy = oy };
        if (mask_edges) |me| {
            return c.fillWith(me, mask_rule, .{ .shader = .{ .ctx = &shd, .rowFn = Sh.row } }, alpha);
        }
        var re = raster.Edges{};
        defer re.deinit(gpa);
        var p = Path{};
        defer p.deinit(gpa);
        try p.rect(gpa, @floatFromInt(ox), @floatFromInt(oy), @floatFromInt(w), @floatFromInt(hh));
        try raster.flattenPath(gpa, &p, .{}, &re);
        try c.fillWith(&re, .nonzero, .{ .shader = .{ .ctx = &shd, .rowFn = Sh.row } }, alpha);
    }

    /// Mosaico de periodo entero en píxeles, sin giro, que cubre todas las muestras de la zona:
    /// la copia (0, 0) se dibuja a 4x4 muestras y se reduce a sumas por píxel, y cada píxel suma
    /// las de las copias que lo tocan (no se solapan). Es lo mismo que estampar las copias en el
    /// lienzo de muestras y reducirlo, sin ese lienzo (16 veces la zona). false: no aplica.
    fn stampTiling1x(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        const S = 4;
        const near = struct {
            fn int(v: f64) ?i64 {
                if (!(@abs(v) < 1e6)) return null;
                const k = @round(v);
                if (@abs(v - k) > 1e-6) return null;
                return @intFromFloat(k);
            }
        };
        const vx = m.applyVec(tl.xstep, 0);
        const vy = m.applyVec(0, tl.ystep);
        if (!(@abs(vx[1]) < 1e-9 and @abs(vy[0]) < 1e-9)) return false;
        const dx = near.int(vx[0]) orelse return false;
        const dy = near.int(vy[1]) orelse return false;
        if (dx == 0 or dy == 0) return false;
        const full_cov = raster.regionCoverage(edges, rule, region) == .full;
        const cr = tileCopyRange(tl, m, region) orelse return false;
        if (cr.count() > TILE_DIRECT_MAX * 4) return false;
        // la copia (0, 0) en muestras, con bordes en múltiplos de 4 (píxeles enteros)
        const m4 = m.mul(Matrix.scaling(S, S));
        const cell = m4.transformRect(tl.bbox);
        if (!(cell.x1 - cell.x0 < 4096 and cell.y1 - cell.y0 < 4096 and @abs(cell.x0) < 1e7 and @abs(cell.y0) < 1e7)) return false;
        const cb = IRect.fromRect(cell);
        if (cb.isEmpty()) return false;
        const R0 = IRect{ .x0 = @divFloor(cb.x0, S) * S, .y0 = @divFloor(cb.y0, S) * S, .x1 = @divFloor(cb.x1 + S - 1, S) * S, .y1 = @divFloor(cb.y1 + S - 1, S) * S };
        var tex = try Pixmap.init(gpa, R0);
        defer tex.deinit(gpa);
        tex.dither = true;
        {
            const own_defer = r.defer_dst == null and !r.no_defer;
            if (own_defer) r.defer_dst = &tex;
            defer if (own_defer) {
                r.waitDeferred() catch {};
                r.clearDeferred();
                r.defer_dst = null;
            };
            {
                var sub = Ctx.init(r, &tex, tl.res, m4);
                defer sub.finish();
                sub.t3_depth = c.t3_depth;
                const old_ss = r.ss;
                r.ss = S;
                defer r.ss = old_ss;
                r.depth += 1;
                defer r.depth -= 1;
                sub.clip_center = true;
                try sub.clipRect(tl.bbox);
                sub.clip_center = false;
                try sub.runCached(tl.content);
                try sub.onionEnd();
            }
            if (own_defer) try r.flushDeferred();
        }
        // sumas de las 16 muestras de cada píxel, y extensión de lo pintado (en muestras)
        const tw: usize = @intCast(@divExact(R0.w(), S));
        const th: usize = @intCast(@divExact(R0.h(), S));
        const sums = try gpa.alloc(u16, tw * th * 4);
        defer gpa.free(sums);
        @memset(sums, 0);
        const bw = tw * S;
        var mnx: usize = bw;
        var mxx: usize = 0;
        var mny: usize = th * S;
        var mxy: usize = 0;
        for (0..th * S) |sy| {
            const row = tex.data[sy * bw * 4 ..][0 .. bw * 4];
            const srow = sums[(sy / S) * tw * 4 ..][0 .. tw * 4];
            var any = false;
            for (0..bw) |sx| {
                const px = row[sx * 4 ..][0..4];
                if (px[3] == 0) continue;
                any = true;
                mnx = @min(mnx, sx);
                mxx = @max(mxx, sx);
                inline for (0..4) |q| srow[(sx / S) * 4 + q] += px[q];
            }
            if (any) {
                mny = @min(mny, sy);
                mxy = @max(mxy, sy);
            }
        }
        if (mxx < mnx) return true; // la celda no pinta nada
        // las copias no se solapan: lo pintado cabe en un periodo
        if (mxx - mnx + 1 > @abs(dx) * S or mxy - mny + 1 > @abs(dy) * S) return false;
        const w: usize = @intCast(region.w());
        const h: usize = @intCast(region.h());
        r.canvasReady(c.dst);
        const direct = full_cov and c.directOut(alpha);
        var small = Pixmap{ .r = region, .data = if (direct) &.{} else try gpa.alloc(u8, w * h * 4) };
        defer if (!direct) small.deinit(gpa);
        const tx0 = @divExact(R0.x0, S);
        const ty0 = @divExact(R0.y0, S);
        const BH = 32;
        // Lo pintado de una copia, en píxeles, cabe en un periodo: cada píxel es de una sola
        // copia (o de ninguna). Se divide una vez y se copia fila a fila, sin sumar.
        const qx0 = mnx / S;
        const qx1 = mxx / S + 1;
        const qy0 = mny / S;
        const qy1 = mxy / S + 1;
        if (direct and qx1 - qx0 <= @abs(dx) and qy1 - qy0 <= @abs(dy)) {
            const cw = qx1 - qx0;
            const ch = qy1 - qy0;
            const tpx = try gpa.alloc(u8, cw * ch * 4);
            defer gpa.free(tpx);
            for (0..ch) |ty| {
                const sr = sums[((qy0 + ty) * tw + qx0) * 4 ..][0 .. cw * 4];
                for (tpx[ty * cw * 4 ..][0 .. cw * 4], sr) |*d, sv| d.* = @intCast((@as(u32, sv) + S * S / 2) / (S * S));
            }
            const Cp = struct {
                out: RedOut,
                tpx: []const u8,
                cw: usize,
                ch: usize,
                qx0: i64,
                qy0: i64,
                tx0: i64,
                ty0: i64,
                dx: i64,
                dy: i64,
                cr: CopyRange,
                region: IRect,
                fn run(j: *const @This(), bi: usize) void {
                    const reg = j.region;
                    const y0: i64 = reg.y0 + @as(i64, @intCast(bi * BH));
                    const y1: i64 = @min(@as(i64, reg.y1), y0 + BH);
                    var cj = j.cr.j0;
                    while (cj <= j.cr.j1) : (cj += 1) {
                        const cy0 = j.ty0 + cj * j.dy + j.qy0;
                        const ya = @max(y0, cy0);
                        const yb = @min(y1, cy0 + @as(i64, @intCast(j.ch)));
                        if (yb <= ya) continue;
                        var ci = j.cr.ib;
                        while (ci <= j.cr.i1) : (ci += 1) {
                            const cx0 = j.tx0 + ci * j.dx + j.qx0;
                            const xa = @max(@as(i64, reg.x0), cx0);
                            const xb = @min(@as(i64, reg.x1), cx0 + @as(i64, @intCast(j.cw)));
                            if (xb <= xa) continue;
                            const n: usize = @intCast(xb - xa);
                            var yy = ya;
                            while (yy < yb) : (yy += 1) {
                                const src = j.tpx[(@as(usize, @intCast(yy - cy0)) * j.cw + @as(usize, @intCast(xa - cx0))) * 4 ..][0 .. n * 4];
                                j.out.putRow(@intCast(yy - reg.y0), @intCast(xa - reg.x0), src);
                            }
                        }
                    }
                }
            };
            const cp = Cp{ .out = .{ .dst = c.dst, .clip = c.gs.clip_box.intersect(c.dst.r), .ox = region.x0, .oy = region.y0 }, .tpx = tpx, .cw = cw, .ch = ch, .qx0 = @intCast(qx0), .qy0 = @intCast(qy0), .tx0 = tx0, .ty0 = ty0, .dx = dx, .dy = dy, .cr = cr, .region = region };
            parallel.forEach((h + BH - 1) / BH, &cp, Cp.run);
            return true;
        }
        const Job = struct {
            out: RedOut,
            accs: [][]u16,
            failed: std.atomic.Value(bool) = .init(false),
            sums: []const u16,
            tw: usize,
            th: usize,
            tx0: i64,
            ty0: i64,
            dx: i64,
            dy: i64,
            cr: CopyRange,
            region: IRect,
            fn run(j: *@This(), wk: usize, bi: usize) void {
                const reg = j.region;
                const y0: i64 = reg.y0 + @as(i64, @intCast(bi * BH));
                const y1: i64 = @min(@as(i64, reg.y1), y0 + BH);
                const rw: usize = @intCast(reg.w());
                const nrow: usize = @intCast(y1 - y0);
                // (sumas de la banda en un búfer del hilo)
                if (j.accs[wk].len == 0) j.accs[wk] = @import("../heap.zig").gpa.alloc(u16, BH * rw * 4) catch {
                    j.failed.store(true, .monotonic);
                    return;
                };
                const acc = j.accs[wk][0 .. nrow * rw * 4];
                @memset(acc, 0);
                var cj = j.cr.j0;
                while (cj <= j.cr.j1) : (cj += 1) {
                    const cy0 = j.ty0 + cj * j.dy;
                    const ya = @max(y0, cy0);
                    const yb = @min(y1, cy0 + @as(i64, @intCast(j.th)));
                    if (yb <= ya) continue;
                    var ci = j.cr.ib;
                    while (ci <= j.cr.i1) : (ci += 1) {
                        const cx0 = j.tx0 + ci * j.dx;
                        const xa = @max(@as(i64, reg.x0), cx0);
                        const xb = @min(@as(i64, reg.x1), cx0 + @as(i64, @intCast(j.tw)));
                        if (xb <= xa) continue;
                        const n: usize = @intCast((xb - xa) * 4);
                        var yy = ya;
                        while (yy < yb) : (yy += 1) {
                            const src = j.sums[(@as(usize, @intCast(yy - cy0)) * j.tw + @as(usize, @intCast(xa - cx0))) * 4 ..][0..n];
                            const dst = acc[(@as(usize, @intCast(yy - y0)) * rw + @as(usize, @intCast(xa - reg.x0))) * 4 ..][0..n];
                            for (dst, src) |*d, sv| d.* += sv;
                        }
                    }
                }
                const yr: usize = @intCast(y0 - reg.y0);
                for (0..nrow) |ry| {
                    const a = acc[ry * rw * 4 ..][0 .. rw * 4];
                    for (0..rw) |xx| {
                        var px: [4]u8 = undefined;
                        inline for (0..4) |q| px[q] = @intCast((@as(u32, a[xx * 4 + q]) + S * S / 2) / (S * S));
                        j.out.put(xx, yr + ry, px);
                    }
                }
            }
        };
        const accs = try gpa.alloc([]u16, parallel.threadCount());
        defer gpa.free(accs);
        @memset(accs, &.{});
        defer for (accs) |a| if (a.len > 0) @import("../heap.zig").gpa.free(a);
        const rout: RedOut = if (direct) .{ .dst = c.dst, .clip = c.gs.clip_box.intersect(c.dst.r), .ox = region.x0, .oy = region.y0 } else .{ .small = &small };
        var job = Job{ .out = rout, .accs = accs, .sums = sums, .tw = tw, .th = th, .tx0 = tx0, .ty0 = ty0, .dx = dx, .dy = dy, .cr = cr, .region = region };
        parallel.forEachWorker((h + BH - 1) / BH, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        if (!direct) try c.compositeSmall(&small, region.x0, region.y0, w, h, alpha, if (full_cov) null else edges, rule);
        return true;
    }

    /// Mosaico alineado con los ejes, sin solape entre copias y de periodo no entero: se dibuja
    /// una sola celda (4x siempre que quepa; 2x o 1x en celdas enormes) y se muestrea con
    /// filtrado bilineal periódico por bandas en paralelo, evitando el lienzo 4x4 de toda la
    /// página solo cuando `fillTilingPass` sería costoso (regiones >= 2 M px, celdas enormes
    /// en regiones >= 1 M px, o >= 256 copias).
    fn stampTilingFast(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule, tl: *const pattern.Tiling, m: Matrix, region: IRect, alpha: f64) !bool {
        const r = c.r;
        const gpa = r.gpa;
        // los mosaicos potencialmente anidados siguen en fillTilingPass
        if (hasNestedTiling(r.doc, tl.res)) return false;
        const area = region.area();
        if (area < 4096) return false;
        const vx = m.applyVec(tl.xstep, 0);
        const vy = m.applyVec(0, tl.ystep);
        if (!(@abs(vx[1]) < 1e-6 and @abs(vy[0]) < 1e-6)) return false;
        const sx_dev = @abs(vx[0]);
        const sy_dev = @abs(vy[1]);
        if (!(sx_dev >= 2.0 and sy_dev >= 2.0 and sx_dev < 4096 and sy_dev < 4096)) return false;
        const cell = m.transformRect(tl.bbox);
        if (!std.math.isFinite(cell.x0 + cell.y0 + cell.x1 + cell.y1)) return false;
        const cell_w = cell.x1 - cell.x0;
        const cell_h = cell.y1 - cell.y0;
        if (!(cell_w > 0 and cell_h > 0)) return true;
        // solo sin solape entre copias adyacentes
        if (cell_w > sx_dev + 1e-3 or cell_h > sy_dev + 1e-3) return false;
        const cr = tileCopyRange(tl, m, region) orelse return false;
        const ncopies = cr.count();
        if (ncopies == 0 or ncopies > TILE_DIRECT_MAX * 4) return false;
        // Los mosaicos de solo vectores ya van en ~10 ms y con 4x4 exacto vía fillTilingPass
        // (Recording + defer_virtual); stampTilingFast solo entra cuando la celda contiene
        // imágenes, sombreados, texto o flujos grandes que Recording no puede repetir.
        const has_heavy = tl.res.get("XObject") != null or tl.res.get("Shading") != null or
            tl.res.get("Pattern") != null or tl.res.get("ExtGState") != null;
        const non_recordable = has_heavy or
            tl.res.get("Font") != null or tl.content.len > 4096 or
            std.mem.indexOf(u8, tl.content, "BI") != null;
        if (!non_recordable) return false;
        const huge_cell = area >= (1 << 19) and sx_dev * sy_dev >= 65536.0 and ncopies >= 2;
        const huge_region = area >= (1 << 21) and ncopies >= 4;
        const many_copies = area >= 65536 and ((area >= (1 << 18) and ncopies >= 16) or ncopies >= 64);
        const big_heavy_cell = has_heavy and sx_dev >= 64.0 and sy_dev >= 64.0;
        if (!huge_cell and !huge_region and !many_copies and !big_heavy_cell) return false;
        // Preferir 4x (16 muestras/px) siempre que la textura quepa; bajar a 2x o 1x en celdas grandes.
        // Con celdas muy grandes (>=64 px de lado) sobre zonas enormes (>=4M px) o con sombreados/máscaras/XObjects,
        // 1x con bilineal ahorra 4x-16x sin pérdida apreciable.
        const prefer_1x = sx_dev >= 64.0 and sy_dev >= 64.0 and
            (area >= (4 << 20) or tl.res.get("XObject") != null or tl.res.get("Shading") != null or tl.res.get("Pattern") != null or tl.res.get("ExtGState") != null);
        const S: usize = blk: {
            if (prefer_1x) break :blk 1;
            if (sx_dev * 4.0 <= 4096.0 and sy_dev * 4.0 <= 4096.0 and (sx_dev * 4.0) * (sy_dev * 4.0) <= @as(f64, 4 << 20)) break :blk 4;
            if (sx_dev * 2.0 <= 4096.0 and sy_dev * 2.0 <= 4096.0 and (sx_dev * 2.0) * (sy_dev * 2.0) <= @as(f64, 4 << 20)) break :blk 2;
            break :blk 1;
        };
        const Sf: f64 = @floatFromInt(S);
        const cw: usize = @intFromFloat(@max(2.0, @round(sx_dev * Sf)));
        const ch: usize = @intFromFloat(@max(2.0, @round(sy_dev * Sf)));
        const max_tex_px: usize = if (S == 1) (8 << 20) else (4 << 20);
        if (cw > 4096 or ch > 4096 or cw * ch > max_tex_px) return false;
        const kx = @as(f64, @floatFromInt(cw)) / sx_dev;
        const ky = @as(f64, @floatFromInt(ch)) / sy_dev;
        const exact_step = @abs(sx_dev * Sf - @as(f64, @floatFromInt(cw))) < 1e-4 and
            @abs(sy_dev * Sf - @as(f64, @floatFromInt(ch))) < 1e-4;
        const ox = cell.x0;
        const oy = cell.y0;
        const to_tex = Matrix.translate(-ox, -oy).mul(Matrix.scaling(kx, ky));
        var tex = try Pixmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = @intCast(cw), .y1 = @intCast(ch) });
        defer tex.deinit(gpa);
        {
            const old_defer = r.defer_dst;
            r.defer_dst = null;
            defer r.defer_dst = old_defer;
            var sub = Ctx.init(r, &tex, tl.res, m.mul(to_tex));
            defer sub.finish();
            sub.t3_depth = c.t3_depth;
            // Si el paso escalado no es entero, rasterizar la celda con antialiasing analítico
            // (r.ss = 1) y muestrear con bilineal evita el desplazamiento de 1 subpíxel (64/255)
            // que producía el doble redondeo (fillCenter + vecino más cercano).
            const use_ss = S == 4 and exact_step;
            const old_ss = r.ss;
            r.ss = if (use_ss) Sf else 1.0;
            defer r.ss = old_ss;
            r.depth += 1;
            defer r.depth -= 1;
            sub.clip_center = use_ss;
            try sub.clipRect(tl.bbox);
            sub.clip_center = false;
            _ = copies_drawn.fetchAdd(1, .monotonic);
            r.tile_copies += 1;
            try sub.runCached(tl.content);
            try sub.onionEnd();
        }
        // ¿celda vacía o totalmente opaca?
        var any_ink = false;
        var all_opaque = true;
        var bi: usize = 3;
        while (bi < tex.data.len) : (bi += 4) {
            const av = tex.data[bi];
            if (av != 0) any_ink = true;
            if (av != 255) all_opaque = false;
        }
        if (!any_ink) return true;
        // Camino rápido directo en enteros (S == 1, región cubierta al 100 %, soportando clip_mask):
        // evita FillSink.span ([512][4]f32), división 1/alpha y reconversión f32->u8.
        if (S == 1 and alpha >= 1.0 and c.gs.blend == .normal and
            !c.hasSmask() and c.gs.cvx == null and r.rec == null and r.defer_dst != c.dst and
            !c.dst.dither and c.dst.fdata == null and c.clipRectCovers(region) and
            raster.regionCoverage(edges, rule, region) == .full)
        {
            const clip_mask: ?*const Mask = if (c.gs.clip == null and c.gs.clip_pend == null) null else switch (try c.clipMaskFor(region)) {
                .none => return true,
                .full => null,
                .mask => |mk| mk,
            };
            const cwf: f64 = @floatFromInt(cw);
            const step_d = @mod(kx, cwf);
            if (std.math.isFinite(step_d) and step_d >= 0 and step_d < cwf and
                std.math.isFinite(ox) and std.math.isFinite(oy) and cw <= (1 << 20) and ch <= (1 << 20))
            {
                c.flushSplats();
                r.canvasReady(c.dst);
                if (c.dst.dirty) |drt| {
                    const y0i: usize = @intCast(region.y0 - c.dst.r.y0);
                    @memset(drt[y0i .. y0i + region.h()], 1);
                }
                const cw_fp: u64 = @as(u64, cw) << 32;
                const scale32: f64 = 4294967296.0;
                var step_fp: u64 = @intFromFloat(step_d * scale32 + 0.5);
                if (step_fp >= cw_fp) step_fp -= cw_fp;
                const BH: i32 = 32;
                const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(region.h())) + BH - 1, BH));
                const DirectJob = struct {
                    dst: *Pixmap,
                    tex: *const Pixmap,
                    clip_mask: ?*const Mask,
                    region: IRect,
                    cw: usize,
                    ch: usize,
                    cw_fp: u64,
                    step_fp: u64,
                    ox: f64,
                    oy: f64,
                    kx: f64,
                    ky: f64,
                    all_opaque: bool,
                    fn run(j: *const @This(), b_idx: usize) void {
                        const V4 = @Vector(4, u32);
                        const y_start = j.region.y0 + @as(i32, @intCast(b_idx)) * BH;
                        const y_end = @min(j.region.y1, y_start + BH);
                        const w = j.region.w();
                        const dx_off: usize = @intCast((j.region.x0 - j.dst.r.x0) * 4);
                        const stride = j.cw * 4;
                        const cwf_: f64 = @floatFromInt(j.cw);
                        const chf_: f64 = @floatFromInt(j.ch);
                        const x0f: f64 = @floatFromInt(j.region.x0);
                        var px0_d = @mod((x0f + 0.5 - j.ox) * j.kx - 0.5, cwf_);
                        if (!(px0_d >= 0 and px0_d < cwf_)) px0_d = 0;
                        const px0_fp: u64 = @intFromFloat(std.math.clamp(px0_d * 4294967296.0, 0.0, @as(f64, @floatFromInt(j.cw_fp - 1))));
                        var y = y_start;
                        while (y < y_end) : (y += 1) {
                            const yf: f64 = @floatFromInt(y);
                            var py = @mod((yf + 0.5 - j.oy) * j.ky - 0.5, chf_);
                            if (!(py >= 0 and py < chf_)) py = 0;
                            const fy0 = @floor(py);
                            const ty = py - fy0;
                            const wy1: u32 = @intFromFloat(std.math.clamp(ty * 256.0 + 0.5, 0.0, 256.0));
                            const wy0: u32 = 256 - wy1;
                            const wy0v: V4 = @splat(wy0);
                            const wy1v: V4 = @splat(wy1);
                            const iy0: usize = @min(j.ch - 1, @as(usize, @intFromFloat(fy0)));
                            const iy1: usize = if (iy0 + 1 >= j.ch) 0 else iy0 + 1;
                            const r0 = j.tex.data[iy0 * stride ..][0..stride];
                            const r1 = j.tex.data[iy1 * stride ..][0..stride];
                            const drow = j.dst.row(y)[dx_off .. dx_off + w * 4];
                            var px_fp = px0_fp;
                            if (j.all_opaque and j.clip_mask == null) {
                                for (0..w) |xi| {
                                    const ix0: usize = @intCast(px_fp >> 32);
                                    const ix1: usize = if (ix0 + 1 >= j.cw) 0 else ix0 + 1;
                                    const wx1: u32 = @intCast(((px_fp & 0xFFFFFFFF) + (1 << 23)) >> 24);
                                    const wx0: u32 = 256 - wx1;
                                    px_fp += j.step_fp;
                                    if (px_fp >= j.cw_fp) px_fp -= j.cw_fp;
                                    const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                                    const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                                    const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                                    const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                                    const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                                    const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                                    const v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                                    drow[xi * 4 ..][0..4].* = .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 };
                                }
                            } else {
                                for (0..w) |xi| {
                                    const cur_fp = px_fp;
                                    px_fp += j.step_fp;
                                    if (px_fp >= j.cw_fp) px_fp -= j.cw_fp;
                                    const cm_u: u32 = if (j.clip_mask) |cm| cm.at(j.region.x0 + @as(i32, @intCast(xi)), y) else 255;
                                    if (cm_u == 0) continue;
                                    const ix0: usize = @intCast(cur_fp >> 32);
                                    const ix1: usize = if (ix0 + 1 >= j.cw) 0 else ix0 + 1;
                                    const wx1: u32 = @intCast(((cur_fp & 0xFFFFFFFF) + (1 << 23)) >> 24);
                                    const wx0: u32 = 256 - wx1;
                                    const p00: V4 = @as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*);
                                    const p10: V4 = @as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*);
                                    const p01: V4 = @as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*);
                                    const p11: V4 = @as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*);
                                    const top = p00 * @as(V4, @splat(wx0)) + p10 * @as(V4, @splat(wx1));
                                    const bot = p01 * @as(V4, @splat(wx0)) + p11 * @as(V4, @splat(wx1));
                                    var v4 = (top * wy0v + bot * wy1v + @as(V4, @splat(32768))) >> @as(@Vector(4, u5), @splat(16));
                                    if (cm_u < 255) {
                                        const cm_t = v4 * @as(V4, @splat(cm_u)) + @as(V4, @splat(128));
                                        v4 = (cm_t + (cm_t >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                    }
                                    const sa = v4[3];
                                    if (sa == 0) continue;
                                    const dp = drow[xi * 4 ..][0..4];
                                    if (sa >= 255) {
                                        dp.* = .{ @intCast(v4[0]), @intCast(v4[1]), @intCast(v4[2]), 255 };
                                    } else {
                                        const inv: V4 = @splat(255 - sa);
                                        const dv: V4 = @as(@Vector(4, u8), dp.*);
                                        const t = dv * inv + @as(V4, @splat(128));
                                        const o = @min(@as(V4, @splat(255)), v4 + ((t + (t >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                                        dp.* = .{ @intCast(o[0]), @intCast(o[1]), @intCast(o[2]), @intCast(o[3]) };
                                    }
                                }
                            }
                        }
                    }
                };
                const djob = DirectJob{
                    .dst = c.dst,
                    .tex = &tex,
                    .clip_mask = clip_mask,
                    .region = region,
                    .cw = cw,
                    .ch = ch,
                    .cw_fp = cw_fp,
                    .step_fp = step_fp,
                    .ox = ox,
                    .oy = oy,
                    .kx = kx,
                    .ky = ky,
                    .all_opaque = all_opaque,
                };
                const t0_dir = tnow();
                if (nb > 1 and parallel.threadCount() > 1 and region.area() >= (1 << 16)) {
                    parallel.forEach(nb, &djob, DirectJob.run);
                } else {
                    for (0..nb) |b_idx| djob.run(b_idx);
                }
                profAdd(4, tnow() - t0_dir);
                return true;
            }
        }
        const Sh = struct {
            const V = @Vector(4, f32);
            tex: *const Pixmap,
            cw: usize,
            ch: usize,
            ox: f64,
            oy: f64,
            kx: f64,
            ky: f64,
            S: usize,
            exact_step: bool,
            inline fn bilinVec(r0: []const u8, r1: []const u8, ix0: usize, ix1: usize, wx0: V, wx1: V, wy0: V, wy1: V) V {
                const p00: V = @floatFromInt(@as(@Vector(4, u8), r0[ix0 * 4 ..][0..4].*));
                const p10: V = @floatFromInt(@as(@Vector(4, u8), r0[ix1 * 4 ..][0..4].*));
                const p01: V = @floatFromInt(@as(@Vector(4, u8), r1[ix0 * 4 ..][0..4].*));
                const p11: V = @floatFromInt(@as(@Vector(4, u8), r1[ix1 * 4 ..][0..4].*));
                return (p00 * wx0 + p10 * wx1) * wy0 + (p01 * wx0 + p11 * wx1) * wy1;
            }
            fn row(ctx: *const anyopaque, y: i32, x0: i32, out: [][4]f32) void {
                const sh: *const @This() = @ptrCast(@alignCast(ctx));
                const cwf: f64 = @floatFromInt(sh.cw);
                const chf: f64 = @floatFromInt(sh.ch);
                const stride = sh.cw * 4;
                const yf: f64 = @floatFromInt(y);
                const x0f: f64 = @floatFromInt(x0);
                const W = struct {
                    inline fn wrap(v: f64, lim: f64) f64 {
                        var r_ = @mod(v, lim);
                        if (!(r_ >= 0 and r_ < lim)) r_ = 0;
                        return r_;
                    }
                    inline fn step(v: f64, s: f64, lim: f64) f64 {
                        var r_ = v + s;
                        if (r_ >= lim) r_ -= lim;
                        if (!(r_ >= 0 and r_ < lim)) r_ = 0;
                        return r_;
                    }
                };
                const px_step = W.wrap(sh.kx, cwf);
                if (sh.S == 1) {
                    const py = W.wrap((yf + 0.5 - sh.oy) * sh.ky - 0.5, chf);
                    const fy0 = @floor(py);
                    const ty: f32 = @floatCast(py - fy0);
                    const wy0: V = @splat(1.0 - ty);
                    const wy1: V = @splat(ty);
                    const iy0: usize = @min(sh.ch - 1, @as(usize, @intFromFloat(fy0)));
                    const iy1: usize = if (iy0 + 1 >= sh.ch) 0 else iy0 + 1;
                    const r0 = sh.tex.data[iy0 * stride ..][0..stride];
                    const r1 = sh.tex.data[iy1 * stride ..][0..stride];
                    const inv255: f32 = 1.0 / 255.0;
                    var px = W.wrap((x0f + 0.5 - sh.ox) * sh.kx - 0.5, cwf);
                    for (out) |*o| {
                        const fx0 = @floor(px);
                        const tx: f32 = @floatCast(px - fx0);
                        const ix0: usize = @min(sh.cw - 1, @as(usize, @intFromFloat(fx0)));
                        const ix1: usize = if (ix0 + 1 >= sh.cw) 0 else ix0 + 1;
                        px = W.step(px, px_step, cwf);
                        const s = bilinVec(r0, r1, ix0, ix1, @splat(1.0 - tx), @splat(tx), wy0, wy1);
                        if (!(s[3] > 0)) {
                            o.* = .{ 0, 0, 0, 0 };
                            continue;
                        }
                        const ia: f32 = 1.0 / s[3];
                        o.* = .{ @min(1.0, s[0] * ia), @min(1.0, s[1] * ia), @min(1.0, s[2] * ia), @min(1.0, s[3] * inv255) };
                    }
                    return;
                }
                if (sh.S == 2) {
                    var r0s: [2][]const u8 = undefined;
                    var r1s: [2][]const u8 = undefined;
                    var wy0s: [2]V = undefined;
                    var wy1s: [2]V = undefined;
                    inline for (0..2) |sy| {
                        const py = W.wrap((yf + (@as(f64, @floatFromInt(sy)) + 0.5) * 0.5 - sh.oy) * sh.ky - 0.5, chf);
                        const fy0 = @floor(py);
                        const ty: f32 = @floatCast(py - fy0);
                        wy0s[sy] = @splat(1.0 - ty);
                        wy1s[sy] = @splat(ty);
                        const iy0: usize = @min(sh.ch - 1, @as(usize, @intFromFloat(fy0)));
                        const iy1: usize = if (iy0 + 1 >= sh.ch) 0 else iy0 + 1;
                        r0s[sy] = sh.tex.data[iy0 * stride ..][0..stride];
                        r1s[sy] = sh.tex.data[iy1 * stride ..][0..stride];
                    }
                    const inv_a: f32 = 1.0 / (4.0 * 255.0);
                    var px0 = W.wrap((x0f + 0.25 - sh.ox) * sh.kx - 0.5, cwf);
                    var px1 = W.wrap((x0f + 0.75 - sh.ox) * sh.kx - 0.5, cwf);
                    for (out) |*o| {
                        const fx0 = @floor(px0);
                        const tx0: f32 = @floatCast(px0 - fx0);
                        const ix00: usize = @min(sh.cw - 1, @as(usize, @intFromFloat(fx0)));
                        const ix01: usize = if (ix00 + 1 >= sh.cw) 0 else ix00 + 1;
                        const wx00: V = @splat(1.0 - tx0);
                        const wx01: V = @splat(tx0);
                        px0 = W.step(px0, px_step, cwf);

                        const fx1 = @floor(px1);
                        const tx1: f32 = @floatCast(px1 - fx1);
                        const ix10: usize = @min(sh.cw - 1, @as(usize, @intFromFloat(fx1)));
                        const ix11: usize = if (ix10 + 1 >= sh.cw) 0 else ix10 + 1;
                        const wx10: V = @splat(1.0 - tx1);
                        const wx11: V = @splat(tx1);
                        px1 = W.step(px1, px_step, cwf);

                        const sum = bilinVec(r0s[0], r1s[0], ix00, ix01, wx00, wx01, wy0s[0], wy1s[0]) +
                            bilinVec(r0s[0], r1s[0], ix10, ix11, wx10, wx11, wy0s[0], wy1s[0]) +
                            bilinVec(r0s[1], r1s[1], ix00, ix01, wx00, wx01, wy0s[1], wy1s[1]) +
                            bilinVec(r0s[1], r1s[1], ix10, ix11, wx10, wx11, wy0s[1], wy1s[1]);
                        if (!(sum[3] > 0)) {
                            o.* = .{ 0, 0, 0, 0 };
                            continue;
                        }
                        const ia: f32 = 1.0 / sum[3];
                        o.* = .{
                            @min(1.0, sum[0] * ia),
                            @min(1.0, sum[1] * ia),
                            @min(1.0, sum[2] * ia),
                            @min(1.0, sum[3] * inv_a),
                        };
                    }
                } else if (sh.exact_step) {
                    var rows: [4][]const u8 = undefined;
                    inline for (0..4) |sy| {
                        const py = W.wrap((yf + (@as(f64, @floatFromInt(sy)) + 0.5) * 0.25 - sh.oy) * sh.ky, chf);
                        const iy: usize = @min(sh.ch - 1, @as(usize, @intFromFloat(@floor(py))));
                        rows[sy] = sh.tex.data[iy * stride ..][0..stride];
                    }
                    const inv_a: f32 = 1.0 / (16.0 * 255.0);
                    var pxs: [4]f64 = undefined;
                    inline for (0..4) |sx| pxs[sx] = W.wrap((x0f + (@as(f64, @floatFromInt(sx)) + 0.5) * 0.25 - sh.ox) * sh.kx, cwf);
                    for (out) |*o| {
                        var ixs: [4]usize = undefined;
                        inline for (0..4) |sx| {
                            ixs[sx] = @min(sh.cw - 1, @as(usize, @intFromFloat(@floor(pxs[sx]))));
                            pxs[sx] = W.step(pxs[sx], px_step, cwf);
                        }
                        var sum: @Vector(4, u32) = @splat(0);
                        inline for (0..4) |sy| {
                            const rw = rows[sy];
                            inline for (0..4) |sx| {
                                sum += @as(@Vector(4, u32), @as(@Vector(4, u8), rw[ixs[sx] * 4 ..][0..4].*));
                            }
                        }
                        if (sum[3] == 0) {
                            o.* = .{ 0, 0, 0, 0 };
                            continue;
                        }
                        const ia: f32 = 1.0 / @as(f32, @floatFromInt(sum[3]));
                        o.* = .{ @as(f32, @floatFromInt(sum[0])) * ia, @as(f32, @floatFromInt(sum[1])) * ia, @as(f32, @floatFromInt(sum[2])) * ia, @as(f32, @floatFromInt(sum[3])) * inv_a };
                    }
                } else {
                    var r0s: [4][]const u8 = undefined;
                    var r1s: [4][]const u8 = undefined;
                    var wy0s: [4]V = undefined;
                    var wy1s: [4]V = undefined;
                    inline for (0..4) |sy| {
                        const py = W.wrap((yf + (@as(f64, @floatFromInt(sy)) + 0.5) * 0.25 - sh.oy) * sh.ky - 0.5, chf);
                        const fy0 = @floor(py);
                        const ty: f32 = @floatCast(py - fy0);
                        wy0s[sy] = @splat(1.0 - ty);
                        wy1s[sy] = @splat(ty);
                        const iy0: usize = @min(sh.ch - 1, @as(usize, @intFromFloat(fy0)));
                        const iy1: usize = if (iy0 + 1 >= sh.ch) 0 else iy0 + 1;
                        r0s[sy] = sh.tex.data[iy0 * stride ..][0..stride];
                        r1s[sy] = sh.tex.data[iy1 * stride ..][0..stride];
                    }
                    const inv_a: f32 = 1.0 / (16.0 * 255.0);
                    var pxs: [4]f64 = undefined;
                    inline for (0..4) |sx| pxs[sx] = W.wrap((x0f + (@as(f64, @floatFromInt(sx)) + 0.5) * 0.25 - sh.ox) * sh.kx - 0.5, cwf);
                    for (out) |*o| {
                        var ix0s: [4]usize = undefined;
                        var ix1s: [4]usize = undefined;
                        var wx0s: [4]V = undefined;
                        var wx1s: [4]V = undefined;
                        inline for (0..4) |sx| {
                            const fx0 = @floor(pxs[sx]);
                            const tx: f32 = @floatCast(pxs[sx] - fx0);
                            ix0s[sx] = @min(sh.cw - 1, @as(usize, @intFromFloat(fx0)));
                            ix1s[sx] = if (ix0s[sx] + 1 >= sh.cw) 0 else ix0s[sx] + 1;
                            wx0s[sx] = @splat(1.0 - tx);
                            wx1s[sx] = @splat(tx);
                            pxs[sx] = W.step(pxs[sx], px_step, cwf);
                        }
                        var sum: V = @splat(0);
                        inline for (0..4) |sy| {
                            inline for (0..4) |sx| {
                                sum += bilinVec(r0s[sy], r1s[sy], ix0s[sx], ix1s[sx], wx0s[sx], wx1s[sx], wy0s[sy], wy1s[sy]);
                            }
                        }
                        if (!(sum[3] > 0)) {
                            o.* = .{ 0, 0, 0, 0 };
                            continue;
                        }
                        const ia: f32 = 1.0 / sum[3];
                        o.* = .{ @min(1.0, sum[0] * ia), @min(1.0, sum[1] * ia), @min(1.0, sum[2] * ia), @min(1.0, sum[3] * inv_a) };
                    }
                }
            }
        };
        const shd = Sh{ .tex = &tex, .cw = cw, .ch = ch, .ox = ox, .oy = oy, .kx = kx, .ky = ky, .S = S, .exact_step = exact_step };
        try c.fillWith(edges, rule, .{ .shader = .{ .ctx = &shd, .rowFn = Sh.row } }, alpha);
        return true;
    }

    /// Relleno liso de un rectángulo alineado con los ejes directamente sobre `c.dst`, sin aplanar
    /// aristas ni rasterizar (cobertura analítica exacta en bordes, memset en paralelo en interior).
    fn fillSolidRect(c: *Ctx, ur: Rect, alpha: f64) !bool {
        const r = c.r;
        if (c.gs.fill.cs.* == .pattern or c.gs.blend != .normal or c.hasSmask() or c.gs.cvx != null) return false;
        if (r.ss != 1 or c.center_mode or r.rec != null or r.avg_all or c.dst.fdata != null or c.dst.cmyk_data != null or c.dst.dither) return false;
        if (if (r.defer_dst) |dd| dd == c.dst else false) return false;
        const m = c.gs.ctm;
        if (!((m.b == 0 and m.c == 0) or (m.a == 0 and m.d == 0))) return false;
        var dr = m.transformRect(ur);
        if (!std.math.isFinite(dr.x0 + dr.y0 + dr.x1 + dr.y1)) return false;
        if (!(@abs(dr.x0) < 1e8 and @abs(dr.y0) < 1e8 and @abs(dr.x1) < 1e8 and @abs(dr.y1) < 1e8)) return false;
        if (c.gs.clip_rect) |cr| {
            if (c.gs.clip_rect_center) {
                const reg0 = c.gs.clip_box.intersect(c.dst.r).intersect(IRect.fromRect(dr));
                if (reg0.isEmpty()) return true;
                if (!c.clipRectCovers(reg0)) return false;
            } else {
                dr = dr.intersect(cr);
            }
        }
        if (!(dr.x1 > dr.x0 and dr.y1 > dr.y0)) return true;
        if (!(alpha > 0)) return true;
        const reg = c.gs.clip_box.intersect(c.dst.r).intersect(IRect.fromRect(dr));
        if (reg.isEmpty()) return true;
        switch (try c.clipMaskFor(reg)) {
            .none => return true,
            .mask => return false,
            .full => {},
        }
        c.flushSplats();
        r.canvasReady(c.dst);
        const rgb = c.gs.fill.cs.toRGB(c.gs.fill.c[0..]);
        const af: f32 = @floatCast(alpha);
        const px = [4]u8{
            if (std.math.isFinite(rgb[0])) @intFromFloat(std.math.clamp(rgb[0] * 255 + 0.5, 0, 255)) else 0,
            if (std.math.isFinite(rgb[1])) @intFromFloat(std.math.clamp(rgb[1] * 255 + 0.5, 0, 255)) else 0,
            if (std.math.isFinite(rgb[2])) @intFromFloat(std.math.clamp(rgb[2] * 255 + 0.5, 0, 255)) else 0,
            255,
        };
        const u32_val: u32 = @bitCast(px);
        const rx0f: f64 = @floatFromInt(reg.x0);
        const rx1f: f64 = @floatFromInt(reg.x1);
        const ix0: i32 = if (std.math.isFinite(dr.x0)) @intFromFloat(std.math.clamp(@ceil(dr.x0), rx0f, rx1f)) else reg.x0;
        const ix1: i32 = if (std.math.isFinite(dr.x1)) @intFromFloat(std.math.clamp(@floor(dr.x1), rx0f, rx1f)) else reg.x1;
        const Job = struct {
            dst: *Pixmap,
            reg: IRect,
            dr: Rect,
            ix0: i32,
            ix1: i32,
            rgb: [3]f32,
            af: f32,
            u32_val: u32,
            fn doRow(j: *const @This(), y: i32) void {
                const fy: f64 = @floatFromInt(y);
                const cy: f32 = @floatCast(std.math.clamp(@min(fy + 1.0, j.dr.y1) - @max(fy, j.dr.y0), 0.0, 1.0));
                if (!(cy > 0)) return;
                const drow = j.dst.row(y);
                const dst_x0 = j.dst.r.x0;
                const row_a = cy * j.af;
                if (j.ix0 >= j.ix1) {
                    var x = j.reg.x0;
                    while (x < j.reg.x1) : (x += 1) {
                        const fx: f64 = @floatFromInt(x);
                        const cx: f32 = @floatCast(std.math.clamp(@min(fx + 1.0, j.dr.x1) - @max(fx, j.dr.x0), 0.0, 1.0));
                        if (!(cx > 0)) continue;
                        const a = [1]f32{cx * row_a};
                        const off: usize = @intCast((x - dst_x0) * 4);
                        canvas.compositeSolid(drow[off .. off + 4], j.rgb, &a, .normal);
                    }
                    return;
                }
                // borde izquierdo
                var x = j.reg.x0;
                while (x < j.ix0) : (x += 1) {
                    const fx: f64 = @floatFromInt(x);
                    const cx: f32 = @floatCast(std.math.clamp(@min(fx + 1.0, j.dr.x1) - @max(fx, j.dr.x0), 0.0, 1.0));
                    if (!(cx > 0)) continue;
                    const a = [1]f32{cx * row_a};
                    const off: usize = @intCast((x - dst_x0) * 4);
                    canvas.compositeSolid(drow[off .. off + 4], j.rgb, &a, .normal);
                }
                // tramo interior
                const n: usize = @intCast(j.ix1 - j.ix0);
                const off0: usize = @intCast((j.ix0 - dst_x0) * 4);
                if (row_a >= 1.0) {
                    const words: []align(1) u32 = std.mem.bytesAsSlice(u32, drow[off0 .. off0 + n * 4]);
                    @memset(words, j.u32_val);
                } else {
                    var abuf: [256]f32 = undefined;
                    var rem = n;
                    var off = off0;
                    while (rem > 0) {
                        const k: usize = @min(256, rem);
                        @memset(abuf[0..k], row_a);
                        canvas.compositeSolid(drow[off .. off + k * 4], j.rgb, abuf[0..k], .normal);
                        off += k * 4;
                        rem -= k;
                    }
                }
                // borde derecho
                x = j.ix1;
                while (x < j.reg.x1) : (x += 1) {
                    const fx: f64 = @floatFromInt(x);
                    const cx: f32 = @floatCast(std.math.clamp(@min(fx + 1.0, j.dr.x1) - @max(fx, j.dr.x0), 0.0, 1.0));
                    if (!(cx > 0)) continue;
                    const a = [1]f32{cx * row_a};
                    const off: usize = @intCast((x - dst_x0) * 4);
                    canvas.compositeSolid(drow[off .. off + 4], j.rgb, &a, .normal);
                }
            }
            fn band(j: *const @This(), bi: usize) void {
                const BH: i32 = 32;
                const y0 = j.reg.y0 + @as(i32, @intCast(bi)) * BH;
                const y1 = @min(j.reg.y1, y0 + BH);
                var y = y0;
                while (y < y1) : (y += 1) j.doRow(y);
            }
        };
        const t0 = tnow();
        const job = Job{ .dst = c.dst, .reg = reg, .dr = dr, .ix0 = ix0, .ix1 = ix1, .rgb = rgb, .af = af, .u32_val = u32_val };
        if (reg.area() >= (1 << 17) and parallel.threadCount() > 1) {
            const BH: usize = 32;
            parallel.forEach((reg.h() + BH - 1) / BH, &job, Job.band);
        } else {
            var y = reg.y0;
            while (y < reg.y1) : (y += 1) job.doRow(y);
        }
        profAdd(4, tnow() - t0);
        return true;
    }

    /// Pone a cero un búfer grande por trozos en paralelo (también reparte las faltas de página
    /// de la primera escritura).
    fn parallelZero(data: []u8) void {
        const CH = 1 << 20;
        const Z = struct {
            d: []u8,
            fn run(z: *const @This(), i: usize) void {
                const a = i * CH;
                @memset(z.d[a..@min(z.d.len, a + CH)], 0);
            }
        };
        const z = Z{ .d = data };
        parallel.forEach((data.len + CH - 1) / CH, &z, Z.run);
    }

    /// Color medio (premultiplicado) de una celda: se dibuja un periodo en 16x16 píxeles
    /// (los patrones de dentro, aún más pequeños, usan a su vez su color medio).
    fn tileAverage(c: *Ctx, pnum: u32, tl: *const pattern.Tiling) ?[4]f32 {
        const r = c.r;
        if (r.tile_avg.get(pnum)) |a| return a;
        const tp = tnow();
        // (solo la media de fuera: las de dentro se calculan dentro de ella)
        const outer = !r.avg_all;
        defer if (outer) {
            profAdd(0, tnow() - tp);
        };
        if (r.depth > 256) return null;
        if (r.patterns_left == 0) return null;
        r.patterns_left -= 1;
        // (con áreas exactas por trapecios y la copia en coma flotante la media no depende del
        // tamaño del lienzo, pero 64×64 reduce el error de cuantización de bordes y curvas finas)
        const S: i32 = if (r.depth <= 64) 64 else 16;
        const Su: usize = @intCast(S);
        var pix = Pixmap.init(r.gpa, .{ .x1 = S, .y1 = S }) catch return null;
        // copia en coma flotante: la media sin redondeos a 8 bits en cada relleno (se acumulan
        // nivel a nivel en los mosaicos anidados)
        const fbuf = r.gpa.alloc(f32, Su * Su * 4) catch null;
        defer if (fbuf) |fb| r.gpa.free(fb);
        if (fbuf) |fb| {
            @memset(fb, 0);
            pix.fdata = fb;
        }
        // la media se calcula con cobertura exacta (suavizado normal), no por muestras
        const old_ss = r.ss;
        const old_all = r.avg_all;
        r.ss = 1;
        r.avg_all = true;
        defer {
            r.ss = old_ss;
            r.avg_all = old_all;
        }
        defer pix.deinit(r.gpa);
        const ax = @abs(tl.xstep);
        const ay = @abs(tl.ystep);
        const Sf: f64 = @floatFromInt(S);
        const sx = Sf / ax;
        const sy = Sf / ay;
        const to_tex = Matrix.translate(-tl.bbox.x0, -tl.bbox.y0).mul(Matrix.scaling(sx, sy));
        r.depth += 1;
        defer r.depth -= 1;
        const sub = r.gpa.create(Ctx) catch return null;
        defer r.gpa.destroy(sub);
        const bw_u = tl.bbox.x1 - tl.bbox.x0;
        const bh_u = tl.bbox.y1 - tl.bbox.y0;
        const cell_wf = @ceil(@max(0.0, bw_u) * sx);
        const cell_hf = @ceil(@max(0.0, bh_u) * sy);
        const span_x: i64 = if (std.math.isFinite(bw_u) and bw_u > 0) @intFromFloat(@min(@ceil(bw_u / ax), 1e7)) else 1;
        const span_y: i64 = if (std.math.isFinite(bh_u) and bh_u > 0) @intFromFloat(@min(@ceil(bh_u / ay), 1e7)) else 1;
        const ix0: i64 = if (tl.xstep > 0) -(span_x - 1) else 0;
        const ix1: i64 = if (tl.xstep > 0) 0 else (span_x - 1);
        const jy0: i64 = if (tl.ystep > 0) -(span_y - 1) else 0;
        const jy1: i64 = if (tl.ystep > 0) 0 else (span_y - 1);
        const n_ex = @as(u128, @intCast(@max(0, ix1 - ix0 + 1))) * @as(u128, @intCast(@max(0, jy1 - jy0 + 1)));
        if (n_ex > 16 and std.math.isFinite(cell_wf) and std.math.isFinite(cell_hf) and
            cell_wf >= 1 and cell_hf >= 1 and cell_wf <= 4096 and cell_hf <= 4096 and
            cell_wf * cell_hf <= @as(f64, 16 << 20) and !resMayHaveBlend(r, tl.res))
        {
            const cw: i32 = @intFromFloat(cell_wf);
            const ch: i32 = @intFromFloat(cell_hf);
            var cell_pix = Pixmap.init(r.gpa, .{ .x1 = cw, .y1 = ch }) catch return null;
            defer cell_pix.deinit(r.gpa);
            sub.* = Ctx.init(r, &cell_pix, tl.res, to_tex);
            defer sub.finish();
            sub.clipRect(tl.bbox) catch {};
            sub.runCached(tl.content) catch {};
            sub.onionEnd() catch {};
            sub.flushSplats();
            pix.fbad = true;
            const sx_sign: i64 = if (tl.xstep > 0) 1 else -1;
            const sy_sign: i64 = if (tl.ystep > 0) 1 else -1;
            const S_i: i64 = S;
            const cw_u: usize = @intCast(cw);
            var j: i64 = jy0;
            while (j <= jy1) : (j += 1) {
                const oy = -j * sy_sign * S_i;
                if (oy >= ch or oy + S_i <= 0) continue;
                const dy0: usize = @intCast(@max(@as(i64, 0), -oy));
                const dy1: usize = @intCast(@min(S_i, ch - oy));
                var i: i64 = ix0;
                while (i <= ix1) : (i += 1) {
                    const ox = -i * sx_sign * S_i;
                    if (ox >= cw or ox + S_i <= 0) continue;
                    const dx0: usize = @intCast(@max(@as(i64, 0), -ox));
                    const dx1: usize = @intCast(@min(S_i, cw - ox));
                    var dy = dy0;
                    while (dy < dy1) : (dy += 1) {
                        const sy_u: usize = @intCast(@as(i64, @intCast(dy)) + oy);
                        const srow = cell_pix.data[sy_u * cw_u * 4 ..];
                        const drow = pix.data[dy * Su * 4 ..];
                        var dx = dx0;
                        while (dx < dx1) : (dx += 1) {
                            const sx_u: usize = @intCast(@as(i64, @intCast(dx)) + ox);
                            const sp = srow[sx_u * 4 ..][0..4];
                            const sa: u32 = sp[3];
                            if (sa == 0) continue;
                            const dp = drow[dx * 4 ..][0..4];
                            if (sa == 255) {
                                dp.* = sp.*;
                            } else {
                                const inv_a = 255 - sa;
                                inline for (0..4) |q| {
                                    dp[q] = @intCast(@min(255, @as(u32, sp[q]) + (@as(u32, dp[q]) * inv_a + 127) / 255));
                                }
                            }
                        }
                    }
                }
            }
        } else {
            // copias vecinas que caen en el periodo (contenido que se sale de la BBox de una copia)
            const nx, const ny = tl.reach();
            const ii0 = @max(ix0, -nx);
            const ii1 = @min(ix1, nx);
            const jj0 = @max(jy0, -ny);
            const jj1 = @min(jy1, ny);
            var j: i64 = jj0;
            while (j <= jj1) : (j += 1) {
                var i: i64 = ii0;
                while (i <= ii1) : (i += 1) {
                    const ctm = Matrix.translate(@as(f64, @floatFromInt(i)) * tl.xstep, @as(f64, @floatFromInt(j)) * tl.ystep).mul(to_tex);
                    const br = ctm.transformRect(tl.bbox);
                    // (también las que solo rozan el lienzo por redondeo: no aportan nada a la media)
                    const eps = 1e-9;
                    if (br.x1 <= eps or br.y1 <= eps or br.x0 >= Sf - eps or br.y0 >= Sf - eps) continue;
                    if (!r.takeTileEval(r.depth >= 2, tl.content.len)) break;
                    sub.* = Ctx.init(r, &pix, tl.res, ctm);
                    defer sub.finish();
                    sub.clipRect(tl.bbox) catch continue;
                    sub.runCached(tl.content) catch {};
                    sub.onionEnd() catch {};
                    sub.flushSplats();
                }
            }
        }
        var acc = [4]f64{ 0, 0, 0, 0 };
        for (0..Su * Su) |k| {
            inline for (0..4) |q| acc[q] += @floatFromInt(pix.data[k * 4 + q]);
        }
        if (pix.fdata) |fd| if (!pix.fbad) {
            // se usa la copia exacta si cuadra con la de 8 bits (si no, algo pintó sin pasar por
            // FillSink y solo la de 8 bits lo tiene)
            var facc = [4]f64{ 0, 0, 0, 0 };
            for (0..Su * Su) |k| {
                inline for (0..4) |q| facc[q] += fd[k * 4 + q];
            }
            var ok = true;
            inline for (0..4) |q| {
                if (!(@abs(facc[q] - acc[q]) <= Sf * Sf)) ok = false;
            }
            if (ok) acc = facc;
        };
        var a: [4]f32 = undefined;
        inline for (0..4) |q| a[q] = @floatCast(acc[q] / (255.0 * Sf * Sf));
        r.tile_avg.put(r.gpa, pnum, a) catch {};
        return a;
    }

    /// ¿El relleno cubre de verdad mucho (no solo su caja)? Área del polígono (con signo, en
    /// valor absoluto, o suma de áreas absolutas de subpaths para marcos/anillos) recortada a la región.
    fn bigArea(edges: *const raster.Edges, region: IRect) bool {
        var a: f64 = 0;
        for (edges.lines.items) |l| a += @as(f64, l.x0) * l.y1 - @as(f64, l.x1) * l.y0;
        const area = @max(@abs(a) * 0.5, edges.abs_area);
        return @min(area, @as(f64, @floatFromInt(region.area()))) >= (1 << 17);
    }

    pub noinline fn fillWith(c: *Ctx, edges_in: *raster.Edges, rule_in: raster.FillRule, p: canvas.Paint, alpha: f64) !void {
        var region = c.gs.clip_box.intersect(c.dst.r);
        if (region.isEmpty()) return;
        if ((c.r.point_blend and !c.r.point_in_tex) or c.r.inNestedFanout()) {
            const paint_box = region.intersect(edges_in.bbox());
            if (paint_box.isEmpty()) return;
            const area_px: usize = if (std.math.isFinite(edges_in.abs_area) and edges_in.abs_area > 0) @intFromFloat(@min(edges_in.abs_area, 1e12)) else 0;
            const work_px = @min(paint_box.area(), @max(area_px, edges_in.lines.items.len *| 16));
            if (c.r.point_blend and !c.r.point_in_tex) {
                if (c.r.point_blend_work == 0) return;
                c.r.point_blend_work -|= work_px;
            }
            if (c.r.inNestedFanout()) {
                if (c.r.nested_px_budget == 0) return;
                const ss_div: usize = if (c.r.point_blend and !c.r.point_in_tex) 16 else blk: {
                    const si: usize = @intFromFloat(@max(1.0, c.r.ss));
                    break :blk si * si;
                };
                c.r.nested_px_budget -|= @max(work_px / ss_div, 1);
            }
        }
        // (construido en su sitio: devolverlo por valor copiaba los 8 KB en cada relleno)
        var sfa: std.heap.StackFallbackAllocator(8192) = undefined;
        sfa.fallback_allocator = c.r.gpa;
        if (std.debug.runtime_safety) sfa.get_called = false;
        const sgpa = sfa.get();
        var clipped = raster.Edges{};
        defer clipped.deinit(sgpa);
        var edges = edges_in;
        // ¿irá aplazado (y entonces el recorte convexo se hace al pintar, en paralelo)?
        const to_defer = (c.center_mode or c.r.ss > 1) and p == .solid and c.gs.clip == null and c.gs.clip_rect == null and c.gs.clip_pend == null and c.gs.blend == .normal and !c.hasSmask() and
            (if (c.r.defer_dst) |dd| dd == c.dst else false) and !c.r.defer_lazy and !c.recording();
        var cut: [32][3]f64 = undefined;
        var ncut: usize = 0;
        var late_cut = false;
        if (c.gs.cvx) |cv| cvx_blk: {
            const tcv = tnow();
            defer profAdd(8, tnow() - tcv);
            // caja de las aristas entera dentro de todos los semiplanos: no hay que recortar;
            // entera fuera de alguno: no se pinta nada
            const e = edges_in;
            const cs = [4][2]f64{ .{ e.minx, e.miny }, .{ e.maxx, e.miny }, .{ e.minx, e.maxy }, .{ e.maxx, e.maxy } };
            // (solo cuentan los semiplanos que cortan la caja: con los demás no cambia nada)
            for (cv.p[0..cv.n]) |q| {
                var nin: u32 = 0;
                for (cs) |pt| {
                    if (q[0] * pt[0] + q[1] * pt[1] + q[2] >= 1e-6) nin += 1;
                }
                if (nin == 0) return;
                if (nin < 4) {
                    cut[ncut] = q;
                    ncut += 1;
                }
            }
            if (ncut == 0) break :cvx_blk;
            if (to_defer) {
                late_cut = true;
                break :cvx_blk;
            }
            try raster.clipHalfPlanes(sgpa, edges_in, cut[0..ncut], &clipped);
            edges = &clipped;
            region = region.intersect(clipped.bbox());
            if (region.isEmpty() or clipped.lines.items.len == 0) return;
        }
        const mode: raster.CovMode = if (c.center_mode or c.r.ss > 1) .center else if (c.force_solape or edges.isThinCloud()) .solape else .normal;
        // media de una celda: área exacta de cada relleno (véase raster.toTrapezoids)
        var trap = raster.Edges{};
        defer trap.deinit(sgpa);
        var rule = rule_in;
        if (c.r.avg_all and mode == .normal) {
            if (try raster.toTrapezoids(sgpa, edges, rule, &trap)) {
                if (trap.lines.items.len == 0) return;
                edges = &trap;
                rule = .nonzero;
            }
        }
        var rit = c.r.rec;
        var dry = false;
        while (rit) |rc| : (rit = rc.parent) {
            if (rc.dst == c.dst and rc.dry) dry = true;
            if (rc.dst == c.dst and !rc.bad) {
                if (p != .solid or c.gs.blend != .normal or c.hasSmask() or c.gs.clip != rc.clip or c.gs.clip_pend != null or !c.gs.clip_box.eql(rc.clip_box) or !std.meta.eql(c.gs.clip_rect, rc.clip_rect) or c.gs.clip_rect_center != rc.clip_rect_center or c.center_mode) {
                    rc.bad = true;
                } else {
                    const l0: u32 = @intCast(rc.lines.items.len);
                    try rc.lines.appendSlice(c.r.gpa, edges.lines.items);
                    try rc.fills.append(c.r.gpa, .{ .l0 = l0, .l1 = @intCast(rc.lines.items.len), .rule = rule, .rgb = p.solid, .alpha = alpha, .bb = .{ edges.minx, edges.miny, edges.maxx, edges.maxy }, .subpaths = edges.subpaths, .abs_area = edges.abs_area, .pos_area = edges.pos_area, .neg_area = edges.neg_area, .perim = edges.perim });
                }
            }
        }
        if (dry) return;
        if (c.r.defer_dst) |dd| {
            if (dd == c.dst) {
                if (c.r.defer_lazy and p == .solid and mode == .center and c.gs.clip_rect == null and !c.hasSmask() and c.gs.blend == .normal) {
                    if (c.gs.clip_pend != null) try c.materializeClipPend();
                    if (c.r.dfills.items.len == 0 or c.r.defer_clip == c.gs.clip) {
                        if (c.r.dfills.items.len == 0) {
                            c.r.defer_clip = c.gs.clip;
                            if (c.gs.clip) |cl| cl.rc += 1;
                        }
                        const tdf = tnow();
                        defer profAdd(9, tnow() - tdf);
                        return c.r.deferFill(edges, rule, p.solid, alpha, region, if (late_cut) cut[0..ncut] else &.{});
                    }
                    try c.r.flushDeferred();
                } else if (!c.r.defer_lazy and p == .solid and mode == .center and c.gs.clip == null and c.gs.clip_rect == null and c.gs.clip_pend == null and !c.hasSmask() and c.gs.blend == .normal) {
                    const tdf = tnow();
                    defer profAdd(9, tnow() - tdf);
                    return c.r.deferFill(edges, rule, p.solid, alpha, region, if (late_cut) cut[0..ncut] else &.{});
                } else {
                    try c.r.flushDeferred();
                }
            }
        }
        c.r.canvasReady(c.dst);
        if (late_cut) {
            // (no debería pasar: no se ha aplazado; se recorta aquí)
            try raster.clipHalfPlanes(sgpa, edges, cut[0..ncut], &clipped);
            edges = &clipped;
            region = region.intersect(clipped.bbox());
            if (region.isEmpty() or clipped.lines.items.len == 0) return;
        }
        const sm_need = region.intersect(IRect.fromRect(.{ .x0 = edges.minx, .y0 = edges.miny, .x1 = edges.maxx, .y1 = edges.maxy }).outset(1));
        if (sm_need.isEmpty()) return;
        const cl_mask: ?*const Mask = switch (try c.clipMaskFor(sm_need)) {
            .none => return,
            .full => null,
            .mask => |m| m,
        };
        const sink = canvas.FillSink{
            .dst = c.dst,
            .paint = p,
            .alpha = @floatCast(alpha),
            .clip = cl_mask,
            .clip_rect = if (c.clipRectCovers(sm_need)) null else c.gs.clip_rect,
            .clip_rect_center = c.gs.clip_rect_center,
            .smask = c.smaskFor(sm_need),
            .blend = c.gs.blend,
            .cmyk_src = c.cmyk_fill,
        };
        const t0 = tnow();
        if (c.paint_repeat > 1 and p == .solid and c.gs.blend == .normal and !c.hasSmask()) {
            // Composición analítica exacta de `rep` pasadas idénticas sobre la misma cobertura:
            // α_total(cov) = 1 - (1 - alpha * cov)^rep.
            const rep_f: f64 = @floatFromInt(c.paint_repeat);
            const a_full: f32 = @floatCast(1.0 - std.math.pow(f64, 1.0 - alpha, rep_f));
            var inner = sink;
            inner.alpha = 1.0;
            const RepeatSink = struct {
                inner: canvas.FillSink,
                a: f64,
                a_full: f32,
                rep: f64,
                pub fn span(s: *const @This(), y: i32, x0: i32, cov: []const f32) void {
                    var buf: [512]f32 = undefined;
                    var off: usize = 0;
                    while (off < cov.len) {
                        const n = @min(buf.len, cov.len - off);
                        for (0..n) |j| {
                            const cv = cov[off + j];
                            buf[j] = if (cv <= 0) 0 else if (cv >= 1) s.a_full else @floatCast(1.0 - std.math.pow(f64, 1.0 - s.a * @as(f64, cv), s.rep));
                        }
                        s.inner.span(y, x0 + @as(i32, @intCast(off)), buf[0..n]);
                        off += n;
                    }
                }
            };
            const rsink = RepeatSink{ .inner = inner, .a = alpha, .a_full = a_full, .rep = rep_f };
            try raster.fill(c.r.gpa, edges, rule, mode, region, &rsink);
            profAdd(4, tnow() - t0);
            return;
        }
        // zona que de verdad toca el relleno (las bandas fuera de ella no pintan nada)
        const ereg = region.intersect(IRect.fromRect(.{ .x0 = edges.minx, .y0 = edges.miny, .x1 = edges.maxx, .y1 = edges.maxy }).outset(1));
        const par_big = edges.lines.items.len <= 256 and
            (if (p == .shader) (region.area() >= (1 << 14) and ereg.area() >= (1 << 14)) else (region.area() >= (1 << 17) and bigArea(edges, region)));
        // relleno de muchas aristas sobre una zona grande (las rosetas de una página a 4000 px):
        // también por bandas; cada banda recorre todas las aristas, así que solo si la zona
        // compensa ese recorrido repetido
        const par_many = mode == .normal and edges.lines.items.len > 256 and ereg.area() >= (1 << 16) and
            ereg.area() >= edges.lines.items.len * 64 and parallel.threadCount() > 1;
        if (!c.r.no_defer and !ereg.isEmpty() and mode != .solape and (par_big or par_many)) {
            // relleno grande (composición de grupos, sombreados, fondos, paths densos): por bandas
            // de filas en paralelo (cada fila se calcula sola; los sombreadores son puros)
            const region_p = if (par_big) region else ereg;
            const BH: i32 = if (par_big) 32 else 16;
            const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(region_p.h())) + BH - 1, BH));
            const exact = !par_big and mode != .center;
            const hg = @import("../heap.zig").gpa;
            var buckets: ?raster.BandBuckets = if (exact and edges.lines.items.len *| nb >= 65536)
                raster.BandBuckets.init(hg, edges, region_p, @intCast(BH)) catch null
            else
                null;
            defer if (buckets) |*bk| bk.deinit(hg);
            const Job = struct {
                edges: *const raster.Edges,
                buckets: ?*const raster.BandBuckets,
                rule: raster.FillRule,
                mode: raster.CovMode,
                region: IRect,
                bh: i32,
                exact: bool,
                sink: *const canvas.FillSink,
                failed: std.atomic.Value(bool) = .init(false),
                fn run(j: *@This(), bi: usize) void {
                    const y0 = j.region.y0 + @as(i32, @intCast(bi)) * j.bh;
                    const band = IRect{ .x0 = j.region.x0, .y0 = y0, .x1 = j.region.x1, .y1 = @min(j.region.y1, y0 + j.bh) };
                    // (las bandas de un relleno de muchas aristas, con las cuentas del relleno
                    // entero: los mismos píxeles que en un solo hilo)
                    const hga = @import("../heap.zig").gpa;
                    if (j.exact) {
                        const idxs = if (j.buckets) |bk| bk.band(bi) else null;
                        raster.fillRowsIndexed(hga, j.edges, idxs, j.rule, j.mode, j.region, band.y0, band.y1, j.sink) catch j.failed.store(true, .monotonic);
                    } else raster.fill(hga, j.edges, j.rule, j.mode, band, j.sink) catch j.failed.store(true, .monotonic);
                }
            };
            var job = Job{ .edges = edges, .buckets = if (buckets) |*bk| bk else null, .rule = rule, .mode = mode, .region = region_p, .bh = BH, .exact = exact, .sink = &sink };
            parallel.forEach(nb, &job, Job.run);
            if (job.failed.load(.monotonic)) return error.OutOfMemory;
        } else {
            try raster.fill(c.r.gpa, edges, rule, mode, region, &sink);
        }
        const dt = tnow() - t0;
        profAdd(4, dt);
        if (dt > 2_000_000) dbg("fill lento {d} ms: {d} aristas, region {d},{d}-{d},{d} alfa {d} modo {s}", .{ @divTrunc(dt, 1000000), edges.lines.items.len, region.x0, region.y0, region.x1, region.y1, alpha, @tagName(mode) });
    }

    // ------------------------------------------------------------ recortes

    /// ¿Se puede llevar el recorte (y los rellenos) con recorte.Onion?
    fn onionOk(c: *const Ctx) bool {
        // (con la máscara compartida con un estado guardado solo se permite clonar una vez si
        // corresponde al primer recorte exacto: evita abrir/cerrar Onion en bucles q…clip…Q)
        const k = c.gs.clip orelse return false;
        const ok_rc = k.rc == 1 or (c.r.first_clip.valid and c.r.first_clip.mask == k.mask);
        return ok_rc and c.r.onion_px_budget >= k.mask.r.area() and c.onionPaintOk();
    }

    /// Si `c.gs.clip` está compartida (`rc > 1`, p. ej. tras `q`), la clona (COW) para que
    /// `Onion` no modifique el recorte guardado; devuelve el puntero de máscara original para
    /// emparejar `first_clip`.
    fn ensureOnionMask(c: *Ctx) !*Mask {
        const k = c.gs.clip.?;
        const orig_mask = k.mask;
        if (k.rc > 1) {
            const nm = try Mask.init(c.r.gpa, orig_mask.r, orig_mask.outside);
            errdefer nm.deinit(c.r.gpa);
            @memcpy(nm.data, orig_mask.data);
            const nk = try c.r.gpa.create(Clip);
            nk.* = .{ .mask = nm, .depth = k.depth };
            c.releaseClip(k);
            c.gs.clip = nk;
        }
        return orig_mask;
    }

    /// Lo mismo, solo para pintar: vale también dentro de q ... Q y grupos de transparencia.
    fn onionPaintOk(c: *const Ctx) bool {
        const r = c.r;
        const k = c.gs.clip orelse return false;
        return k.mask.outside == 0 and k.mask.r.area() <= (4 << 20) and !r.alpha_only and !r.shape_only and c.ko == null and
            r.ss == 1 and !r.avg_all and !c.clip_center and !c.center_mode and c.gs.cvx == null and r.rec == null and
            r.defer_dst == null and !c.dst.dither;
    }

    fn takeInitClip(c: *Ctx, mask: *Mask) ?recorte.InitClip {
        const fc = &c.r.first_clip;
        defer fc.valid = false;
        if (!fc.valid or fc.mask != mask or fc.dst != c.dst) return null;
        return .{
            .verbs = fc.verbs[0..fc.nverbs],
            .pts = fc.pts[0..fc.npts],
            .m = fc.m,
            .rule = fc.rule,
            .filled = fc.filled,
            .fill_rgb = fc.fill_rgb,
        };
    }

    /// ¿Sigue valiendo el recorte incremental en curso para el estado de ahora?
    fn onionSame(c: *const Ctx, o: *const recorte.Onion) bool {
        const k = c.gs.clip orelse return false;
        return k.rc == 1 and c.onionSamePaint(o);
    }

    fn onionSamePaint(c: *const Ctx, o: *const recorte.Onion) bool {
        const k = c.gs.clip orelse return false;
        return k.mask == o.mask and c.gs.clip_box.eql(o.box) and c.dst == o.dst and c.onionPaintOk();
    }

    noinline fn onionEndSlow(c: *Ctx, o: *recorte.Onion) error{OutOfMemory}!void {
        c.onion = null;
        const tb = try o.destroy();
        c.gs.clip_box = c.gs.clip_box.intersect(tb);
        if (c.gs.clip) |k| if (k.rc == 1 and !k.scope_active) {
            k.scope_ctx = c;
            k.scope_dst = c.dst;
            k.scope_q = c.q_depth;
        };
    }

    /// Termina el recorte incremental: escribe lo pendiente; la máscara queda como recorte normal.
    pub fn onionEnd(c: *Ctx) error{OutOfMemory}!void {
        const o = c.onion orelse return;
        return c.onionEndSlow(o);
    }

    /// Recorte con cobertura normal dentro de otro recorte nuestro: en su sitio y por los bordes
    /// (recorte.zig). false: se hace como siempre.
    fn onionClip(c: *Ctx, edges: *const raster.Edges, rule: raster.FillRule, region: IRect, mode: raster.CovMode) !bool {
        // (raster.fill reparte por bandas a partir de 20000 aristas: otras cuentas)
        // Rendijas finas (< 1 px de grosor): la rejilla 4×4 de Onion (paso 0,25 px) puede
        // saltarlas y hacerlas desaparecer; se resuelven con cobertura exacta por área.
        const thin_slit = (edges.maxx - edges.minx < 1.5) or (edges.maxy - edges.miny < 1.5) or
            (edges.perim > 0 and 2.0 * edges.abs_area < edges.perim);
        const ok = mode == .normal and !thin_slit and edges.lines.items.len <= recorte.MAX_CLIP_EDGES;
        if (c.onion) |o| {
            if (!ok or !c.onionSame(o)) {
                try c.onionEnd();
                return false;
            }
        } else {
            if (!ok or !c.onionOk()) return false;
            const k = c.gs.clip.?;
            const box = c.gs.clip_box.intersect(c.dst.r);
            if (box.isEmpty() or !k.mask.r.containsRect(box) or !c.dst.r.containsRect(k.mask.r)) return false;
            // (lee el lienzo aquí y lo reescribe al terminar: el blanco de la página y splats pendientes tienen que estar)
            c.r.canvasReady(c.dst);
            c.flushSplats();
            if (k.scope_active) {
                c.rollbackClipEdgeScope(k.mask);
                k.scope_active = false;
            }
            k.scope_ctx = null;
            const orig_mask = try c.ensureOnionMask();
            c.onion = try recorte.Onion.create(c.r.gpa, c.gs.clip.?.mask, c.dst, c.gs.clip_box, c.takeInitClip(orig_mask));
            c.r.onion_px_budget -|= c.gs.clip.?.mask.r.area();
        }
        try c.onion.?.clip(edges, rule, region);
        c.gs.clip_box = region;
        return true;
    }

    /// ¿El trazado en curso, relleno con `rule`, cubre entera la zona `reg`, nada o una parte?
    fn pathCoverage(c: *Ctx, rule: raster.FillRule, reg: IRect) !raster.Coverage {
        const r = c.r;
        if (r.path.asRect()) |ur| return rectCoverage(ur, c.gs.ctm, reg);
        // otra forma cualquiera: por sus aristas, si son pocas
        if (r.path.verbs.items.len > 32) return .partial;
        r.edges.reset();
        defer r.edges.reset();
        try raster.flattenPath(r.gpa, &r.path, c.gs.ctm, &r.edges);
        return raster.regionCoverage(&r.edges, rule, reg);
    }

    /// Relleno liso opaco que cubre todo el recorte incremental en curso (o que no lo toca).
    fn onionFill(c: *Ctx, rule: raster.FillRule) !bool {
        const o = c.onion orelse return false;
        if (!c.onionSamePaint(o)) return false;
        if (c.gs.fill.cs.* == .pattern or @as(f32, @floatCast(c.gs.ca)) != 1 or c.gs.blend != .normal or c.hasSmask()) return false;
        switch (try c.pathCoverage(rule, c.gs.clip_box.intersect(c.dst.r))) {
            .full => {},
            .none => return true,
            .partial => return false,
        }
        c.flushSplats();
        try o.fill(c.gs.fill.cs.toRGB(c.gs.fill.c[0..]));
        return true;
    }

    fn clipPath(c: *Ctx, path: *const Path, rule: raster.FillRule) !void {
        const r = c.r;
        if (r.multi_shift and !r.avg_all) r.multi_shift_ok = false;
        const had_clip = c.gs.clip != null or c.gs.clip_pend != null or c.gs.clip_rect != null;
        if (path.asRect()) |ur| {
            if (c.coversPage(ur)) return;
            switch (rectCoverage(ur, c.gs.ctm, c.gs.clip_box.intersect(c.dst.r))) {
                .full => return,
                .none => {
                    r.first_clip.valid = false;
                    c.gs.clip_box = .{};
                    c.gs.clip_rect = null;
                    return;
                },
                .partial => {},
            }
        }
        // rectángulo alineado con los ejes: si los bordes son enteros basta clip_box; si no,
        // recorte rectangular analítico (clip_rect), sin reservar ni rasterizar ninguna máscara.
        if (path.asRect()) |ur| {
            const m = c.gs.ctm;
            if (c.onion == null and ((m.b == 0 and m.c == 0) or (m.a == 0 and m.d == 0))) {
                const dr = m.transformRect(ur);
                if (std.math.isFinite(dr.x0 + dr.y0 + dr.x1 + dr.y1) and
                    @abs(dr.x0) < 1e8 and @abs(dr.y0) < 1e8 and @abs(dr.x1) < 1e8 and @abs(dr.y1) < 1e8)
                {
                    const ir = IRect.fromRect(dr);
                    const is_int = (@as(f64, @floatFromInt(ir.x0)) == dr.x0 and @as(f64, @floatFromInt(ir.x1)) == dr.x1 and
                        @as(f64, @floatFromInt(ir.y0)) == dr.y0 and @as(f64, @floatFromInt(ir.y1)) == dr.y1);
                    r.first_clip.valid = false;
                    c.gs.clip_box = c.gs.clip_box.intersect(ir);
                    if (c.gs.clip_box.isEmpty()) {
                        c.gs.clip_rect = null;
                        return;
                    }
                    if (is_int) return;
                    const center = c.clip_center or c.r.ss > 1;
                    if (c.gs.clip_rect) |old| {
                        if (c.gs.clip_rect_center != center) {
                            try c.materializeClipRect();
                        } else {
                            const nx0 = @max(old.x0, dr.x0);
                            const ny0 = @max(old.y0, dr.y0);
                            const nx1 = @min(old.x1, dr.x1);
                            const ny1 = @min(old.y1, dr.y1);
                            if (!(nx1 > nx0 and ny1 > ny0)) {
                                c.gs.clip_box = .{};
                                c.gs.clip_rect = null;
                                return;
                            }
                            c.gs.clip_rect = .{ .x0 = nx0, .y0 = ny0, .x1 = nx1, .y1 = ny1 };
                            return;
                        }
                    }
                    c.gs.clip_rect = dr;
                    c.gs.clip_rect_center = center;
                    return;
                }
            }
        }
        // Si ya había un recorte pendiente y llega otro no rectangular, se materializa antes
        // para que Onion (cebolla) pueda arrancar con el primer recorte exacto.
        if (c.gs.clip_pend != null) try c.materializeClipPend();
        if (path.verbs.items.len > 0 and path.verbs.items.len <= 128 and path.pts.items.len <= 256) {
            const ok = if (c.onion) |o| c.onionSame(o) else blk: {
                if (!c.onionOk()) break :blk false;
                const k = c.gs.clip.?;
                const box = c.gs.clip_box.intersect(c.dst.r);
                break :blk !box.isEmpty() and k.mask.r.containsRect(box) and c.dst.r.containsRect(k.mask.r);
            };
            if (ok) {
                var minx = std.math.inf(f64);
                var miny = std.math.inf(f64);
                var maxx = -std.math.inf(f64);
                var maxy = -std.math.inf(f64);
                var finite = true;
                for (path.pts.items) |pt| {
                    const p = c.gs.ctm.apply(pt[0], pt[1]);
                    if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) {
                        finite = false;
                        break;
                    }
                    minx = @min(minx, p[0]);
                    miny = @min(miny, p[1]);
                    maxx = @max(maxx, p[0]);
                    maxy = @max(maxy, p[1]);
                }
                if (finite and maxx >= minx and maxy >= miny and maxx - minx >= 1.5 and maxy - miny >= 1.5) {
                    // Cota superior exacta de aristas tras aplanar con ONION_FLAT_TOL, más
                    // comprobación de rendija fina (incluso diagonal) para no perderla en 4×4.
                    var est_edges: usize = 0;
                    var pi: usize = 0;
                    var cur: [2]f64 = .{ 0, 0 };
                    var start: [2]f64 = .{ 0, 0 };
                    var sub_area2: f64 = 0;
                    var abs_area2: f64 = 0;
                    var perim: f64 = 0;
                    var has_curve = false;
                    var has_sub = false;
                    const pts = path.pts.items;
                    for (path.verbs.items) |v| {
                        switch (v) {
                            .move => {
                                if (has_sub) {
                                    sub_area2 += cur[0] * start[1] - start[0] * cur[1];
                                    perim += std.math.hypot(start[0] - cur[0], start[1] - cur[1]);
                                    abs_area2 += @abs(sub_area2);
                                }
                                cur = c.gs.ctm.apply(pts[pi][0], pts[pi][1]);
                                start = cur;
                                sub_area2 = 0;
                                has_sub = true;
                                pi += 1;
                            },
                            .line => {
                                const q = c.gs.ctm.apply(pts[pi][0], pts[pi][1]);
                                pi += 1;
                                if (!has_sub) {
                                    start = cur;
                                    sub_area2 = 0;
                                    has_sub = true;
                                }
                                sub_area2 += cur[0] * q[1] - q[0] * cur[1];
                                perim += std.math.hypot(q[0] - cur[0], q[1] - cur[1]);
                                cur = q;
                                est_edges += 1;
                            },
                            .curve => {
                                const p1 = c.gs.ctm.apply(pts[pi][0], pts[pi][1]);
                                const p2 = c.gs.ctm.apply(pts[pi + 1][0], pts[pi + 1][1]);
                                const p3 = c.gs.ctm.apply(pts[pi + 2][0], pts[pi + 2][1]);
                                pi += 3;
                                if (!has_sub) {
                                    start = cur;
                                    sub_area2 = 0;
                                    has_sub = true;
                                }
                                has_curve = true;
                                est_edges += raster.cubicSegments(cur[0], cur[1], p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], recorte.ONION_FLAT_TOL);
                                cur = p3;
                            },
                            .close => {
                                if (has_sub) {
                                    sub_area2 += cur[0] * start[1] - start[0] * cur[1];
                                    perim += std.math.hypot(start[0] - cur[0], start[1] - cur[1]);
                                    abs_area2 += @abs(sub_area2);
                                    sub_area2 = 0;
                                    has_sub = false;
                                }
                                cur = start;
                                est_edges += 1;
                            },
                        }
                        if (est_edges > recorte.MAX_CLIP_EDGES) break;
                    }
                    if (has_sub) {
                        sub_area2 += cur[0] * start[1] - start[0] * cur[1];
                        perim += std.math.hypot(start[0] - cur[0], start[1] - cur[1]);
                        abs_area2 += @abs(sub_area2);
                    }
                    const thin_slit = !has_curve and perim > 0 and abs_area2 < perim;
                    if (!thin_slit and est_edges <= recorte.MAX_CLIP_EDGES) {
                        const bb = IRect.fromRect(.{ .x0 = minx, .y0 = miny, .x1 = maxx, .y1 = maxy });
                        const region = c.gs.clip_box.intersect(c.dst.r).intersect(bb.outset(1));
                        if (region.isEmpty()) {
                            c.gs.clip_box = .{};
                            return;
                        }
                        if (c.onion == null) {
                            // (como en onionClip)
                            r.canvasReady(c.dst);
                            c.flushSplats();
                            if (c.gs.clip) |ck| {
                                if (ck.scope_active) {
                                    c.rollbackClipEdgeScope(ck.mask);
                                    ck.scope_active = false;
                                }
                                ck.scope_ctx = null;
                            }
                            const orig_mask = try c.ensureOnionMask();
                            c.onion = try recorte.Onion.create(r.gpa, c.gs.clip.?.mask, c.dst, c.gs.clip_box, c.takeInitClip(orig_mask));
                            r.onion_px_budget -|= c.gs.clip.?.mask.r.area();
                        }
                        try c.onion.?.clipRaw(path, c.gs.ctm, rule, region);
                        c.gs.clip_box = region;
                        return;
                    }
                }
            }
        }
        var edges = raster.Edges{};
        defer edges.deinit(r.gpa);
        if (r.os > 1.0 or r.avg_all or r.ss > 1) {
            try raster.flattenPathTol(r.gpa, path, c.gs.ctm, &edges, 0.03);
        } else {
            try raster.flattenPath(r.gpa, path, c.gs.ctm, &edges);
        }
        try c.clipEdges(&edges, rule);
        if (!had_clip and c.onion == null and
            path.verbs.items.len > 0 and path.verbs.items.len <= 128 and path.pts.items.len <= 256)
        {
            if (c.gs.clip != null and c.onionOk()) {
                const fc = &r.first_clip;
                fc.valid = true;
                fc.filled = false;
                fc.mask = c.gs.clip.?.mask;
                fc.pend = null;
                fc.dst = c.dst;
                fc.nverbs = @intCast(path.verbs.items.len);
                fc.npts = @intCast(path.pts.items.len);
                @memcpy(fc.verbs[0..fc.nverbs], path.verbs.items);
                @memcpy(fc.pts[0..fc.npts], path.pts.items);
                fc.m = c.gs.ctm;
                fc.rule = rule;
            } else if (c.gs.clip_pend) |cp| {
                if (cp.rc == 1 and cp.region.area() <= (4 << 20) and !r.alpha_only and !r.shape_only and c.ko == null and
                    r.ss == 1 and !r.avg_all and !c.clip_center and !c.center_mode and c.gs.cvx == null and r.rec == null and
                    r.defer_dst == null and !c.dst.dither)
                {
                    const fc = &r.first_clip;
                    fc.valid = true;
                    fc.filled = false;
                    fc.mask = null;
                    fc.pend = cp;
                    fc.dst = c.dst;
                    fc.nverbs = @intCast(path.verbs.items.len);
                    fc.npts = @intCast(path.pts.items.len);
                    @memcpy(fc.verbs[0..fc.nverbs], path.verbs.items);
                    @memcpy(fc.pts[0..fc.npts], path.pts.items);
                    fc.m = c.gs.ctm;
                    fc.rule = rule;
                }
            }
        }
    }

    /// ¿El rectángulo de usuario `ur` contiene toda la página que se ve en la zona de recorte? Entonces
    /// no recorta nada. Con la página sin estirar, su lado menor puede acabar a mitad del último píxel
    /// (2827,87 de 2828): por esa fracción, que ya no es página, el recorte a la página entera de un
    /// formulario no debe costar una máscara del tamaño del lienzo.
    fn coversPage(c: *const Ctx, ur: Rect) bool {
        const r = c.r;
        if (r.page_pix != c.dst or r.ss != 1) return false;
        const reg = c.gs.clip_box.intersect(c.dst.r);
        if (reg.isEmpty()) return false;
        const z = reg.toRect();
        const b = r.page_box;
        const seen = Rect{ .x0 = @max(z.x0, b.x0), .y0 = @max(z.y0, b.y0), .x1 = @min(z.x1, b.x1), .y1 = @min(z.y1, b.y1) };
        // solo la fracción del redondeo: si falta un píxel o más, no es eso
        if (seen.x0 - z.x0 >= 1 or seen.y0 - z.y0 >= 1 or z.x1 - seen.x1 >= 1 or z.y1 - seen.y1 >= 1) return false;
        if (!(seen.x1 > seen.x0 and seen.y1 > seen.y0)) return false;
        return coverageOf(ur, c.gs.ctm, seen) == .full;
    }

    /// ¿El rectángulo de usuario `ur` (con la matriz `m`) cubre entera la zona `reg`, nada de
    /// ella, o en parte? Se decide en espacio de usuario: con escalas enormes las coordenadas
    /// de dispositivo pierden precisión, las de usuario no.
    pub fn rectCoverage(ur: Rect, m: Matrix, reg: IRect) raster.Coverage {
        if (reg.isEmpty()) return .none;
        return coverageOf(ur, m, reg.toRect());
    }

    fn coverageOf(ur: Rect, m: Matrix, rr: Rect) raster.Coverage {
        const inv = m.invert() orelse return .partial;
        // Una millonésima de píxel de margen: un fondo de 0 a 1000 en una página de 1000 a 992 px
        // acaba en el borde justo, y la vuelta a usuario da 1000,0000000001.
        const ex = 1e-6 * (@abs(inv.a) + @abs(inv.c));
        const ey = 1e-6 * (@abs(inv.b) + @abs(inv.d));
        var inside: u32 = 0;
        var lx: u32 = 0;
        var rx: u32 = 0;
        var ly: u32 = 0;
        var ry: u32 = 0;
        for ([_][2]f64{ .{ rr.x0, rr.y0 }, .{ rr.x1, rr.y0 }, .{ rr.x0, rr.y1 }, .{ rr.x1, rr.y1 } }) |pt| {
            const q = inv.apply(pt[0], pt[1]);
            if (!std.math.isFinite(q[0]) or !std.math.isFinite(q[1])) return .partial;
            if (q[0] >= ur.x0 - ex and q[0] <= ur.x1 + ex and q[1] >= ur.y0 - ey and q[1] <= ur.y1 + ey) inside += 1;
            if (q[0] < ur.x0) lx += 1;
            if (q[0] > ur.x1) rx += 1;
            if (q[1] < ur.y0) ly += 1;
            if (q[1] > ur.y1) ry += 1;
        }
        if (inside == 4) return .full;
        if (lx == 4 or rx == 4 or ly == 4 or ry == 4) return .none;
        return .partial;
    }

    pub fn clipEdges(c: *Ctx, edges: *raster.Edges, rule: raster.FillRule) !void {
        const r = c.r;
        const region = c.gs.clip_box.intersect(c.dst.r).intersect(edges.bbox());
        if (region.isEmpty() or edges.lines.items.len == 0) {
            c.gs.clip_box = .{};
            return;
        }
        // ¿ninguna arista cruza la zona recortada? Entonces el recorte la cubre entera o nada.
        switch (raster.regionCoverage(edges, rule, c.gs.clip_box.intersect(c.dst.r))) {
            .full => return,
            .none => {
                c.gs.clip_box = .{};
                return;
            },
            .partial => {},
        }
        const tp = tnow();
        defer profAdd(5, tnow() - tp);
        const mode: raster.CovMode = if (c.clip_center or c.r.ss > 1) .center else if (edges.isThinCloud()) .solape else .normal;
        if (c.gs.clip_pend != null) try c.materializeClipPend();
        if (try c.onionClip(edges, rule, region, mode)) return;
        r.first_clip.valid = false;
        // Recorte no rectangular sin máscara previa: aplazar su rasterización hasta que algo se
        // pinte dentro (y entonces solo sobre la caja de lo pintado).
        if (c.onion == null and c.gs.clip == null and mode != .solape and edges.lines.items.len <= 8192) {
            const cp = try r.gpa.create(ClipPend);
            errdefer r.gpa.destroy(cp);
            var ce = raster.Edges{};
            errdefer ce.deinit(r.gpa);
            try ce.lines.appendSlice(r.gpa, edges.lines.items);
            ce.minx = edges.minx;
            ce.miny = edges.miny;
            ce.maxx = edges.maxx;
            ce.maxy = edges.maxy;
            ce.subpaths = edges.subpaths;
            ce.abs_area = edges.abs_area;
            ce.pos_area = edges.pos_area;
            ce.neg_area = edges.neg_area;
            ce.perim = edges.perim;
            cp.* = .{
                .edges = ce,
                .rule = rule,
                .mode = mode,
                .region = region,
                .scope_ctx = if (mode == .normal) c else null,
                .scope_dst = if (mode == .normal) c.dst else null,
                .scope_q = c.q_depth,
            };
            c.gs.clip_pend = cp;
            c.gs.clip_box = region;
            return;
        }
        const m = try Mask.init(r.gpa, region, 0);
        errdefer m.deinit(r.gpa);
        const sink = canvas.MaskSink{ .m = m };
        try raster.fill(r.gpa, edges, rule, mode, region, &sink);
        if (c.gs.clip) |old| {
            intersectMask(m, old.mask);
            // Si el nuevo recorte no restringe nada la máscara actual, conservar `old` evita
            // multiplicar máscaras en la pila y permite a la RLE de `q`/`Q` comprimir el estado.
            if (m.r.eql(old.mask.r) and std.mem.eql(u8, m.data, old.mask.data)) {
                m.deinit(r.gpa);
                return;
            }
        }
        const k = try r.gpa.create(Clip);
        k.* = .{
            .mask = m,
            .depth = if (c.gs.clip) |old| old.depth +| 1 else 1,
            .scope_ctx = if (mode == .normal) c else null,
            .scope_dst = if (mode == .normal) c.dst else null,
            .scope_q = c.q_depth,
        };
        c.releaseClip(c.gs.clip);
        c.gs.clip = k;
        c.gs.clip_box = region;
    }

    /// Interseca `m` con `old` en su sitio: `v = (v * o + 127) / 255`, vectorizado y en paralelo.
    fn intersectMask(m: *Mask, old: *const Mask) void {
        const reg = m.r;
        const w = reg.w();
        const h = reg.h();
        if (w == 0 or h == 0) return;
        const ov = reg.intersect(old.r);
        const BH: usize = 64;
        const nb = (h + BH - 1) / BH;
        const Job = struct {
            m: *Mask,
            old: *const Mask,
            ov: IRect,
            fn run(j: *const @This(), bi: usize) void {
                const w_m = j.m.r.w();
                const w_o = j.old.r.w();
                const ya = bi * BH;
                const yb = @min(j.m.r.h(), ya + BH);
                const out_v = j.old.outside;
                const mulSlice = struct {
                    inline fn withConst(dst: []u8, cval: u8) void {
                        if (cval == 0) {
                            @memset(dst, 0);
                            return;
                        }
                        if (cval == 255) return;
                        const vc: @Vector(16, u16) = @splat(cval);
                        const v128: @Vector(16, u16) = @splat(128);
                        var i: usize = 0;
                        while (i + 16 <= dst.len) : (i += 16) {
                            const va: @Vector(16, u16) = @as(@Vector(16, u8), dst[i..][0..16].*);
                            const t = va * vc + v128;
                            const out_v16: @Vector(16, u8) = @truncate((t + (t >> @splat(8))) >> @splat(8));
                            dst[i..][0..16].* = out_v16;
                        }
                        while (i < dst.len) : (i += 1) {
                            const t: u32 = @as(u32, dst[i]) * cval + 128;
                            dst[i] = @intCast((t + (t >> 8)) >> 8);
                        }
                    }
                    inline fn withSlice(dst: []u8, src: []const u8) void {
                        const v128: @Vector(16, u16) = @splat(128);
                        var i: usize = 0;
                        while (i + 16 <= dst.len) : (i += 16) {
                            const va: @Vector(16, u16) = @as(@Vector(16, u8), dst[i..][0..16].*);
                            const vb: @Vector(16, u16) = @as(@Vector(16, u8), src[i..][0..16].*);
                            const t = va * vb + v128;
                            const out_v16: @Vector(16, u8) = @truncate((t + (t >> @splat(8))) >> @splat(8));
                            dst[i..][0..16].* = out_v16;
                        }
                        while (i < dst.len) : (i += 1) {
                            const t: u32 = @as(u32, dst[i]) * src[i] + 128;
                            dst[i] = @intCast((t + (t >> 8)) >> 8);
                        }
                    }
                };
                for (ya..yb) |yi| {
                    const y = j.m.r.y0 + @as(i32, @intCast(yi));
                    const row = j.m.data[yi * w_m ..][0..w_m];
                    if (j.ov.isEmpty() or y < j.ov.y0 or y >= j.ov.y1) {
                        mulSlice.withConst(row, out_v);
                        continue;
                    }
                    const lx: usize = @intCast(j.ov.x0 - j.m.r.x0);
                    const rx: usize = @intCast(j.ov.x1 - j.m.r.x0);
                    if (lx > 0) mulSlice.withConst(row[0..lx], out_v);
                    const oyi: usize = @intCast(y - j.old.r.y0);
                    const ox0: usize = @intCast(j.ov.x0 - j.old.r.x0);
                    const orow = j.old.data[oyi * w_o + ox0 ..][0 .. rx - lx];
                    mulSlice.withSlice(row[lx..rx], orow);
                    if (rx < w_m) mulSlice.withConst(row[rx..w_m], out_v);
                }
            }
        };
        const job = Job{ .m = m, .old = old, .ov = ov };
        if (w * h >= (1 << 16) and nb > 1 and parallel.threadCount() > 1) {
            parallel.forEach(nb, &job, Job.run);
        } else {
            for (0..nb) |bi| job.run(bi);
        }
    }

    pub const ClipRes = union(enum) { none, full, mask: *const Mask };

    /// Máscara de recorte válida al menos en `need_in` (dispositivo). Si el recorte está pendiente,
    /// comprueba primero si cubre entera o deja fuera `need_in` sin reservar memoria; si no, lo
    /// rasteriza solo en `need_in` la primera vez y en toda su región la segunda (como smaskFor).
    pub fn clipMaskFor(c: *Ctx, need_in: IRect) !ClipRes {
        if (c.gs.clip) |k| {
            if (k.scope_ctx == c and !(c.r.first_clip.valid and c.r.first_clip.mask == k.mask)) {
                _ = try c.activateClipEdgeScope(k);
            }
            return .{ .mask = k.mask };
        }
        const cp = c.gs.clip_pend orelse return .full;
        const need = need_in.intersect(cp.region);
        if (need.isEmpty()) return .none;
        if (cp.full_clip) |fc| {
            if (fc.scope_ctx == c and !(c.r.first_clip.valid and c.r.first_clip.mask == fc.mask)) {
                _ = try c.activateClipEdgeScope(fc);
            }
            return .{ .mask = fc.mask };
        }
        if (cp.mask) |m| {
            if (m.r.containsRect(need)) return .{ .mask = m };
        }
        if (cp.mask == null and cp.edges.lines.items.len <= 64) {
            switch (raster.regionCoverage(&cp.edges, cp.rule, need)) {
                .full => return .full,
                .none => return .none,
                .partial => {},
            }
        }
        if (cp.scope_ctx == c and cp.scope_dst == c.dst and cp.mode == .normal and
            !(c.r.first_clip.valid and c.r.first_clip.pend == cp) and
            cp.region.area() <= (4 << 20) and (cp.mask != null or cp.region.area() <= 65_536 or need.area() *| 4 >= cp.region.area()))
        {
            try c.materializeClipPend();
            if (c.gs.clip) |k| {
                if (k.scope_ctx == c) _ = try c.activateClipEdgeScope(k);
                return .{ .mask = k.mask };
            }
            return if (c.gs.clip_box.isEmpty()) .none else .full;
        }
        const tp = tnow();
        defer profAdd(5, tnow() - tp);
        const reg = if (cp.mask == null) need else cp.region;
        const m = try Mask.init(c.r.gpa, reg, 0);
        errdefer m.deinit(c.r.gpa);
        const sink = canvas.MaskSink{ .m = m };
        try raster.fill(c.r.gpa, &cp.edges, cp.rule, cp.mode, reg, &sink);
        if (cp.mask) |old| old.deinit(c.r.gpa);
        cp.mask = m;
        if (reg.eql(cp.region)) cp.full = true;
        return .{ .mask = m };
    }

    pub fn materializeClipPend(c: *Ctx) !void {
        const cp = c.gs.clip_pend orelse return;
        const r = c.r;
        const region = c.gs.clip_box.intersect(c.dst.r).intersect(cp.region);
        c.gs.clip_pend = null;
        defer c.releaseClipPend(cp);
        if (region.isEmpty()) {
            c.gs.clip_box = .{};
            if (r.first_clip.valid and r.first_clip.pend == cp) r.first_clip.valid = false;
            return;
        }
        if (c.gs.clip == null) {
            if (cp.full_clip) |fc| {
                if (fc.mask.r.containsRect(region)) {
                    fc.rc += 1;
                    c.gs.clip = fc;
                    c.gs.clip_box = region;
                    if (r.first_clip.valid and r.first_clip.pend == cp) {
                        r.first_clip.mask = fc.mask;
                        r.first_clip.pend = null;
                    }
                    return;
                }
            }
        }
        cp.mat_count +|= 1;
        // Si el recorte diferido está compartido (p. ej. un recorte exterior con muchos q…W n…Q dentro),
        // se rasteriza una sola vez sobre su región entera y se guarda en `cp.full_clip` para reutilizarlo
        // en O(1) en los siguientes q…Q.
        const cache_full = c.gs.clip == null and cp.rc > 1 and (region.eql(cp.region) or cp.mat_count >= 2);
        const build_reg = if (cache_full) cp.region else region;
        var m: *Mask = undefined;
        if (cp.rc == 1 and cp.full and cp.mask != null and cp.mask.?.r.eql(build_reg) and c.gs.clip == null) {
            m = cp.mask.?;
            cp.mask = null;
        } else {
            const tp = tnow();
            defer profAdd(5, tnow() - tp);
            m = try Mask.init(r.gpa, build_reg, 0);
            errdefer m.deinit(r.gpa);
            const sink = canvas.MaskSink{ .m = m };
            try raster.fill(r.gpa, &cp.edges, cp.rule, cp.mode, build_reg, &sink);
            if (c.gs.clip) |old| intersectMask(m, old.mask);
        }
        const k = try r.gpa.create(Clip);
        const inherit_scope = cp.mode == .normal and cp.scope_ctx == c and cp.scope_dst == c.dst and (cp.rc == 1 or (cache_full and cp.full_clip == null));
        k.* = .{
            .mask = m,
            .depth = if (c.gs.clip) |old| old.depth +| 1 else 1,
            .scope_ctx = if (inherit_scope) c else null,
            .scope_dst = if (inherit_scope) c.dst else null,
            .scope_q = if (inherit_scope) cp.scope_q else c.q_depth,
        };
        if (inherit_scope) cp.scope_ctx = null;
        if (cache_full and cp.full_clip == null) {
            k.rc += 1;
            cp.full_clip = k;
            if (cp.mask) |old_m| {
                old_m.deinit(r.gpa);
                cp.mask = null;
            }
        }
        c.releaseClip(c.gs.clip);
        c.gs.clip = k;
        c.gs.clip_box = region;
        if (r.first_clip.valid and r.first_clip.pend == cp) {
            r.first_clip.mask = m;
            r.first_clip.pend = null;
        }
    }

    fn materializeClipRect(c: *Ctx) !void {
        const cr = c.gs.clip_rect orelse return;
        const center = c.gs.clip_rect_center;
        c.gs.clip_rect = null;
        c.gs.clip_rect_center = false;
        const region = c.gs.clip_box.intersect(c.dst.r);
        if (region.isEmpty()) {
            c.gs.clip_box = .{};
            return;
        }
        if (@as(f64, @floatFromInt(region.x0)) >= cr.x0 and @as(f64, @floatFromInt(region.x1)) <= cr.x1 and
            @as(f64, @floatFromInt(region.y0)) >= cr.y0 and @as(f64, @floatFromInt(region.y1)) <= cr.y1) return;
        const tp = tnow();
        defer profAdd(5, tnow() - tp);
        const r = c.r;
        const m = try Mask.init(r.gpa, region, 0);
        errdefer m.deinit(r.gpa);
        const w = region.w();
        const h = region.h();
        const old_m = if (c.gs.clip) |k| k.mask else null;
        const BH: usize = 64;
        const nb = (h + BH - 1) / BH;
        const Job = struct {
            m: *Mask,
            cr: Rect,
            center: bool,
            old_m: ?*const Mask,
            fn run(j: *const @This(), bi: usize) void {
                const reg = j.m.r;
                const wm = reg.w();
                const ya = bi * BH;
                const yb = @min(reg.h(), ya + BH);
                for (ya..yb) |yi| {
                    const y = reg.y0 + @as(i32, @intCast(yi));
                    const fy: f64 = @floatFromInt(y);
                    const cy: f32 = if (j.center)
                        (if (fy + 0.5 >= j.cr.y0 and fy + 0.5 < j.cr.y1) 1.0 else 0.0)
                    else
                        @floatCast(std.math.clamp(@min(fy + 1.0, j.cr.y1) - @max(fy, j.cr.y0), 0.0, 1.0));
                    if (!(cy > 0)) continue;
                    const row = j.m.data[yi * wm ..][0..wm];
                    for (row, 0..) |*dst_v, i| {
                        const x = reg.x0 + @as(i32, @intCast(i));
                        const cov = canvas.rectCovAt(j.cr, j.center, x, y);
                        if (!(cov > 0)) continue;
                        var v: u8 = @intFromFloat(std.math.clamp(cov * 255.0 + 0.5, 0.0, 255.0));
                        if (j.old_m) |om| v = @intCast((@as(u32, v) * om.at(x, y) + 127) / 255);
                        dst_v.* = v;
                    }
                }
            }
        };
        const job = Job{ .m = m, .cr = cr, .center = center, .old_m = old_m };
        if (w * h >= (1 << 16) and nb > 1 and parallel.threadCount() > 1) {
            parallel.forEach(nb, &job, Job.run);
        } else {
            for (0..nb) |bi| job.run(bi);
        }
        const k = try r.gpa.create(Clip);
        k.* = .{ .mask = m };
        c.releaseClip(c.gs.clip);
        c.gs.clip = k;
        c.gs.clip_box = region;
    }

    /// Convierte cualquier recorte diferido (clip_pend o clip_rect) en máscara en `c.gs.clip`.
    pub fn materializeClips(c: *Ctx) !void {
        if (c.gs.clip_pend != null) try c.materializeClipPend();
        if (c.gs.clip_rect != null) try c.materializeClipRect();
    }

    /// Añade al recorte el rectángulo de usuario `ur` (con la matriz `m`) como semiplanos, sin
    /// máscara; `st` guarda la lista y debe vivir mientras se use este estado.
    pub fn pushCvxRect(c: *Ctx, st: *Cvx, ur: Rect, m: Matrix) !void {
        const reg = c.gs.clip_box.intersect(c.dst.r);
        switch (rectCoverage(ur, m, reg)) {
            .full => return,
            .none => {
                c.gs.clip_box = .{};
                return;
            },
            .partial => {},
        }
        const pl = rectPlanes(ur, m) orelse return c.clipRectWith(ur, m);
        const dr = m.transformRect(ur);
        if (@abs(dr.x0) < 1e9 and @abs(dr.y0) < 1e9 and @abs(dr.x1) < 1e9 and @abs(dr.y1) < 1e9) {
            const ir = IRect.fromRect(dr);
            c.gs.clip_box = c.gs.clip_box.intersect(if (c.r.multi_shift and !c.r.avg_all) ir.outset(1) else ir);
        }
        const box = c.gs.clip_box.intersect(c.dst.r);
        if (box.isEmpty()) return;
        const b = box.toRect();
        const Red = struct {
            fn redundant(q: [3]f64, bb: Rect) bool {
                for ([_][2]f64{ .{ bb.x0, bb.y0 }, .{ bb.x1, bb.y0 }, .{ bb.x0, bb.y1 }, .{ bb.x1, bb.y1 } }) |pt| {
                    if (q[0] * pt[0] + q[1] * pt[1] + q[2] < 0) return false;
                }
                return true;
            }
        };
        var tmp = Cvx{};
        if (c.gs.cvx) |old| {
            for (old.p[0..old.n]) |q| {
                if (Red.redundant(q, b)) continue;
                tmp.p[tmp.n] = q;
                tmp.n += 1;
            }
        }
        for (pl) |q| {
            if (Red.redundant(q, b)) continue;
            if (tmp.n == tmp.p.len) {
                // demasiados: se hace máscara con lo pendiente y se sigue con la máscara
                try c.flushCvx();
                return c.clipRectWith(ur, m);
            }
            tmp.p[tmp.n] = q;
            tmp.n += 1;
        }
        st.* = tmp;
        c.gs.cvx = if (st.n == 0) null else st;
    }

    /// Convierte el recorte convexo pendiente en máscara (para lo que no se pinta con aristas).
    pub fn flushCvx(c: *Ctx) !void {
        const cv = c.gs.cvx orelse return;
        c.gs.cvx = null;
        const box = c.gs.clip_box.intersect(c.dst.r);
        if (box.isEmpty()) return;
        var e = raster.Edges{};
        defer e.deinit(c.r.gpa);
        var p = Path{};
        defer p.deinit(c.r.gpa);
        const b = box.toRect();
        try p.rect(c.r.gpa, b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0);
        var full = raster.Edges{};
        defer full.deinit(c.r.gpa);
        try raster.flattenPath(c.r.gpa, &p, .{}, &full);
        try raster.clipHalfPlanes(c.r.gpa, &full, cv.p[0..cv.n], &e);
        const save = c.clip_center;
        c.clip_center = true;
        defer c.clip_center = save;
        try c.clipEdges(&e, .nonzero);
    }

    fn clipRectWith(c: *Ctx, ur: Rect, m: Matrix) !void {
        const save = c.gs.ctm;
        c.gs.ctm = m;
        defer c.gs.ctm = save;
        const sc = c.clip_center;
        c.clip_center = true;
        defer c.clip_center = sc;
        try c.clipRect(ur);
    }

    /// Recorta a un rectángulo en espacio de usuario (BBox de formularios y patrones).
    pub fn clipRect(c: *Ctx, ur: Rect) !void {
        var p = Path{};
        defer p.deinit(c.r.gpa);
        try p.rect(c.r.gpa, ur.x0, ur.y0, ur.x1 - ur.x0, ur.y1 - ur.y0);
        try c.clipPath(&p, .nonzero);
    }

    // ------------------------------------------------------------ sombreados

    noinline fn paintShading(c: *Ctx, o: Obj) !void {
        if (c.ocHidden()) return;
        const tsh = tnow();
        defer profAdd(14, tnow() - tsh);
        const sh = c.r.getShading(o) orelse return;
        if (sh.cs.* == .sep and sh.cs.sep.none) return;
        var region = c.gs.clip_box.intersect(c.dst.r);
        if (sh.bbox) |bb| region = region.intersect(IRect.fromRect(c.gs.ctm.transformRect(bb)));
        dbg("sh tipo {d} region {d},{d}-{d},{d} m {d} {d} {d} {d} {d} {d} funcs {d}", .{ sh.kind, region.x0, region.y0, region.x1, region.y1, sh.matrix.a, sh.matrix.b, sh.matrix.c, sh.matrix.d, sh.matrix.e, sh.matrix.f, sh.funcs.len });
        if (region.isEmpty()) return;
        if ((c.r.point_blend and !c.r.point_in_tex) or c.r.inNestedFanout()) {
            if (c.r.point_blend and !c.r.point_in_tex) {
                if (c.r.point_blend_work == 0) return;
                c.r.point_blend_work -|= region.area();
            }
            if (c.r.inNestedFanout()) {
                if (c.r.nested_px_budget == 0) return;
                const ss_div: usize = if (c.r.point_blend and !c.r.point_in_tex) 16 else blk: {
                    const si: usize = @intFromFloat(@max(1.0, c.r.ss));
                    break :blk si * si;
                };
                c.r.nested_px_budget -|= @max(region.area() / ss_div, 1);
            }
        }
        var inst = try shading.Inst.init(c.r, sh, c.gs.ctm, region, false);
        defer inst.deinit(c.r.gpa);
        // Camino rápido directo en paralelo para sombreados axiales/radiales sin /BBox sobre
        // regiones grandes: evita construir Path/Edges y rasterizar el rectángulo completo.
        if ((sh.kind == 2 or sh.kind == 3) and sh.bbox == null and region.area() >= (1 << 14) and
            parallel.threadCount() > 1 and !c.r.no_defer and c.ko == null and c.onion == null and
            c.gs.cvx == null and c.r.rec == null and (c.r.defer_dst == null or c.r.defer_dst.? != c.dst) and
            c.paint_repeat == 1 and !c.r.avg_all)
        {
            c.flushSplats();
            c.r.canvasReady(c.dst);
            const cl_mask: ?*const Mask = switch (try c.clipMaskFor(region)) {
                .none => return,
                .full => null,
                .mask => |m| m,
            };
            const sink = canvas.FillSink{
                .dst = c.dst,
                .paint = .{ .shader = inst.shader() },
                .alpha = @floatCast(c.gs.ca),
                .clip = cl_mask,
                .clip_rect = if (c.clipRectCovers(region)) null else c.gs.clip_rect,
                .clip_rect_center = c.gs.clip_rect_center,
                .smask = c.smaskFor(region),
                .blend = c.gs.blend,
            };
            const BH: i32 = 16;
            const nb: usize = @intCast(@divTrunc(@as(i32, @intCast(region.h())) + BH - 1, BH));
            const ShJob = struct {
                region: IRect,
                bh: i32,
                sink: *const canvas.FillSink,
                fn run(j: *const @This(), bi: usize) void {
                    const ones = [_]f32{1.0} ** 512;
                    const y0 = j.region.y0 + @as(i32, @intCast(bi)) * j.bh;
                    const y1 = @min(j.region.y1, y0 + j.bh);
                    var y = y0;
                    while (y < y1) : (y += 1) {
                        var x = j.region.x0;
                        while (x < j.region.x1) {
                            const n: usize = @min(ones.len, @as(usize, @intCast(j.region.x1 - x)));
                            j.sink.span(y, x, ones[0..n]);
                            x += @intCast(n);
                        }
                    }
                }
            };
            const shj = ShJob{ .region = region, .bh = BH, .sink = &sink };
            parallel.forEach(nb, &shj, ShJob.run);
            return;
        }
        var edges = raster.Edges{};
        defer edges.deinit(c.r.gpa);
        // contorno: el dominio (tipo 1), la BBox, o la región entera
        var p = Path{};
        defer p.deinit(c.r.gpa);
        if (sh.domainRect()) |dr| {
            try p.rect(c.r.gpa, dr.x0, dr.y0, dr.x1 - dr.x0, dr.y1 - dr.y0);
            try raster.flattenPath(c.r.gpa, &p, sh.matrix.mul(c.gs.ctm), &edges);
        } else {
            const rr = region.toRect();
            try p.rect(c.r.gpa, rr.x0, rr.y0, rr.x1 - rr.x0, rr.y1 - rr.y0);
            try raster.flattenPath(c.r.gpa, &p, .{}, &edges);
        }
        // (la región ya deja fuera lo que no es de la /BBox, si no está girada)
        inst.clip_bbox = sh.bbox != null and !((c.gs.ctm.b == 0 and c.gs.ctm.c == 0) or (c.gs.ctm.a == 0 and c.gs.ctm.d == 0));
        try c.fillWith(&edges, .nonzero, .{ .shader = inst.shader() }, c.gs.ca);
    }

    // ------------------------------------------------------------ XObjects

    fn doXObject(c: *Ctx, o: Obj) !void {
        if (c.ocHidden()) return;
        const so = c.r.doc.resolve(o);
        const s = switch (so) {
            .stream => |s| s,
            else => return,
        };
        if (s.dict.get("OC")) |oc| if (!c.r.ocVisible(oc)) return;
        const st = c.r.doc.getDictKey(s.dict, "Subtype").getName() orelse "";
        if (std.mem.eql(u8, st, "Image")) {
            try image.draw(c, s.dict, s, null);
        } else if (std.mem.eql(u8, st, "Form")) {
            try c.drawForm(s);
        }
    }

    fn formMatrix(c: *Ctx, d: Dict) Matrix {
        if (c.r.doc.getDictKey(d, "Matrix").getArray()) |a| {
            if (a.len == 6) {
                var v: [6]f64 = undefined;
                for (a, 0..) |x, i| v[i] = c.r.doc.resolve(x).asNum() orelse 0;
                return Matrix.fromArray(v);
            }
        }
        return .{};
    }

    pub fn readRect(doc: *Doc, o: Obj) ?Rect {
        const a = doc.resolve(o).getArray() orelse return null;
        if (a.len != 4) return null;
        var v: [4]f64 = undefined;
        for (a, 0..) |x, i| v[i] = doc.resolve(x).asNum() orelse return null;
        return .{ .x0 = @min(v[0], v[2]), .y0 = @min(v[1], v[3]), .x1 = @max(v[0], v[2]), .y1 = @max(v[1], v[3]) };
    }

    /// Si `content` es exactamente un único `/Nombre Do` (rodeado de espacios, sin `#`), devuelve
    /// el nombre del XObject para poder iterar cadenas profundas de envoltorios sin crecer la pila.
    fn singleDoName(content: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < content.len and syn.isWs(content[i])) i += 1;
        if (i >= content.len or content[i] != '/') return null;
        i += 1;
        const n0 = i;
        while (i < content.len and !syn.isWs(content[i]) and !syn.isDelim(content[i])) : (i += 1) {
            if (content[i] == '#') return null;
        }
        if (i == n0 or i - n0 > 64) return null;
        const nm = content[n0..i];
        while (i < content.len and syn.isWs(content[i])) i += 1;
        if (i + 2 > content.len or content[i] != 'D' or content[i + 1] != 'o') return null;
        i += 2;
        while (i < content.len and syn.isWs(content[i])) i += 1;
        if (i != content.len) return null;
        return nm;
    }

    fn drawForm(c: *Ctx, s_in: *const Stream) !void {
        const r = c.r;
        // Tope de recursión real en pila C (5000 grupos aislados anidados no trampolinables
        // desbordarían la pila de 8 MiB con ASan; los Forms trampolinables siguen en el bucle).
        if (r.call_depth >= 64) return;
        r.call_depth += 1;
        defer r.call_depth -= 1;
        var s = s_in;
        var cur_ctm = c.gs.ctm;
        var cur_res = c.res;
        var cur_clip_box = c.gs.clip_box;
        var entered: usize = 0;
        var depth_added: u32 = 0;
        var unwrapped_group = false;
        defer {
            var k: usize = 0;
            while (k < entered) : (k += 1) r.leave();
            r.depth -= depth_added;
        }
        const no_partial_clip = c.gs.clip == null and c.gs.clip_pend == null and c.gs.cvx == null and
            (c.gs.clip_rect == null or c.clipRectCovers(c.gs.clip_box.intersect(c.dst.r)));
        const can_elide_base = c.gs.ca >= 1.0 and c.gs.blend == .normal and !c.hasSmask() and c.ko == null and
            no_partial_clip and !r.alpha_only and !r.shape_only and c.dst.fdata == null and c.dst.cmyk_data == null and
            r.rec == null and r.defer_dst == null and r.ss == 1;

        while (true) {
            if (r.depth >= 512) return;
            if (r.forms_left == 0) return;
            if (r.inNestedFanout() and r.nested_px_budget == 0) return;
            if (r.depth >= 2) {
                if (r.nested_forms_left == 0) return;
                r.nested_forms_left -= 1;
            }
            r.forms_left -= 1;
            // (ISO 32000-1, 8.10.1: un formulario no puede contenerse, ni a través de otros)
            const onum = s.ref.num;
            if (onum != 0) {
                if (!r.enter(onum)) return;
                entered += 1;
            }
            r.depth += 1;
            depth_added += 1;
            const d = s.dict;
            const m = c.formMatrix(d).mul(cur_ctm);
            if (!m.isFinite()) return;
            const bbox = readRect(r.doc, d.get("BBox") orelse .null) orelse return;
            const res = if (d.get("Resources")) |ro| (r.doc.resolve(ro).getDict() orelse cur_res) else cur_res;
            const content_opt = r.getContentOrStream(s);
            const stream_big = content_opt == null;
            const grp = r.doc.getDictKey(d, "Group").getDict();
            const is_transp_grp = if (grp) |g| r.doc.getDictKey(g, "S").isName("Transparency") else false;
            const is_ko = is_transp_grp and knockout.isKnockout(r.doc, d);

            // Trampolín iterativo para cadenas de envoltorios `/F Do` (Forms simples o Grupos
            // elidibles cuyo BBox cubre el recorte): evita desbordar la pila con 500+ niveles.
            if (content_opt) |content| {
                const elidable_step = !is_transp_grp or (can_elide_base and !is_ko and blk: {
                    const iso = isolatedGroup(r.doc, grp.?);
                    break :blk !iso or !needsBackdrop(r, s, res, 0);
                });
                if (elidable_step and rectCoverage(bbox, m, cur_clip_box.intersect(c.dst.r)) == .full) {
                    if (singleDoName(content)) |child_nm| {
                        if (r.doc.getDictKey(res, "XObject").getDict()) |xo| {
                            if (xo.get(child_nm)) |co| {
                                const child_obj = r.doc.resolve(co);
                                if (child_obj == .stream and r.doc.getDictKey(child_obj.stream.dict, "Subtype").isName("Form")) {
                                    const child_s = child_obj.stream;
                                    const oc_ok = if (child_s.dict.get("OC")) |oc| r.ocVisible(oc) else true;
                                    if (!oc_ok) return;
                                    if (is_transp_grp) unwrapped_group = true;
                                    s = child_s;
                                    cur_ctm = m;
                                    cur_res = res;
                                    cur_clip_box = IRect.fromRect(m.transformRect(bbox)).intersect(cur_clip_box).intersect(c.dst.r);
                                    if (cur_clip_box.isEmpty()) return;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }

            if (is_transp_grp) {
                const g = grp.?;
                const iso = isolatedGroup(r.doc, g);
                // no aislado y con mezclas dentro: hace falta el fondo (y no vale la caché)
                const need_bd = if (stream_big) resMayHaveBlend(r, res) else needsBackdrop(r, s, res, 0);
                if (!iso and need_bd) {
                    try c.drawGroupBackdrop(s, m, bbox, res, content_opt, is_ko);
                    return;
                }
                try c.drawGroup(s, m, bbox, res, content_opt, iso);
                return;
            }
            // Reservar `sub` en el montón evita desbordar la pila (1 MiB en Windows) con cientos de Forms anidados.
            const sub = try r.gpa.create(Ctx);
            defer r.gpa.destroy(sub);
            sub.* = Ctx.init(r, c.dst, res, m);
            defer sub.finish();
            sub.gs = c.childState();
            if (unwrapped_group) c.resetGroupState(sub);
            sub.gs.ctm = m;
            sub.gs.clip_box = cur_clip_box;
            sub.t3_depth = c.t3_depth;
            sub.ko = c.ko;
            sub.center_mode = c.center_mode;
            sub.clip_center = c.clip_center;
            try sub.clipRect(bbox);
            if (content_opt) |content| {
                try sub.runCached(content);
            } else {
                _ = try r.runStreamedMin(sub, .{ .stream = s }, 0);
            }
            try sub.onionEnd();
            return;
        }
    }

    /// Comprobación conservadora sin descomprimir flujos grandes: ¿puede haber un modo de mezcla
    /// distinto de Normal en `res` o en los formularios no aislados que cuelgan de él?
    pub fn resMayHaveBlend(r: *Renderer, res: Dict) bool {
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(r.gpa);
        var left: usize = 4096;
        return resMayHaveBlendRec(r, res, 0, &seen, &left);
    }

    fn resMayHaveBlendRec(r: *Renderer, res: Dict, depth: u32, seen: *std.AutoHashMapUnmanaged(usize, void), left: *usize) bool {
        if (depth > 256 or left.* == 0) return true;
        left.* -= 1;
        const key = @intFromPtr(res.entries.ptr);
        if (key != 0) {
            const gop = seen.getOrPut(r.gpa, key) catch return true;
            if (gop.found_existing) return false;
        }
        if (anyBlendCached(r, res)) return true;
        const doc = r.doc;
        if (doc.getDictKey(res, "Font").getDict()) |fd| for (fd.entries) |e| {
            const f = doc.resolve(e.val).getDict() orelse continue;
            if (!doc.getDictKey(f, "Subtype").isName("Type3")) continue;
            const fr = doc.getDictKey(f, "Resources").getDict() orelse continue;
            if (resMayHaveBlendRec(r, fr, depth + 1, seen, left)) return true;
        };
        if (doc.getDictKey(res, "Pattern").getDict()) |pd| for (pd.entries) |e| {
            const po = doc.resolve(e.val);
            const pdict = po.getDict() orelse continue;
            const ptype = doc.getInt(pdict, "PatternType", 0);
            if (ptype == 2) {
                if (doc.getDictKey(pdict, "ExtGState").getDict()) |gd| {
                    if (setsBlend(doc, gd)) return true;
                }
                continue;
            }
            if (ptype != 1) continue;
            const pres = if (pdict.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse continue) else continue;
            if (resMayHaveBlendRec(r, pres, depth + 1, seen, left)) return true;
        };
        if (doc.getDictKey(res, "XObject").getDict()) |xo| for (xo.entries) |e| {
            const fs = switch (doc.resolve(e.val)) {
                .stream => |x| x,
                else => continue,
            };
            if (!doc.getDictKey(fs.dict, "Subtype").isName("Form")) continue;
            if (doc.getDictKey(fs.dict, "Group").getDict()) |g| {
                if (doc.getDictKey(g, "S").isName("Transparency") and isolatedGroup(doc, g)) continue;
            }
            const fres = if (fs.dict.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse continue) else continue;
            if (resMayHaveBlendRec(r, fres, depth + 1, seen, left)) return true;
        };
        return false;
    }

    fn hasDo(content: []const u8) bool {
        return std.mem.indexOf(u8, content, "Do") != null;
    }

    fn hasTwoDo(content: []const u8) bool {
        const p = std.mem.indexOf(u8, content, "Do") orelse return false;
        return std.mem.indexOfPos(u8, content, p + 2, "Do") != null;
    }

    fn hasChildGroupForm(r: *Renderer, res: Dict) bool {
        const doc = r.doc;
        const xo = doc.getDictKey(res, "XObject").getDict() orelse return false;
        for (xo.entries) |e| {
            const fs = switch (doc.resolve(e.val)) {
                .stream => |x| x,
                else => continue,
            };
            if (!doc.getDictKey(fs.dict, "Subtype").isName("Form")) continue;
            if (doc.getDictKey(fs.dict, "Group").getDict()) |g| {
                if (doc.getDictKey(g, "S").isName("Transparency")) return true;
            }
        }
        return false;
    }

    /// ¿El dibujo del formulario `s` es independiente de la caché de grupos? Lo es si en su
    /// árbol no hay grupos de transparencia (que se dibujan directos o con textura según
    /// cuántas veces se hayan pedido) ni nada que pueda llegar a ellos: fuentes (Type3),
    /// patrones, máscaras suaves que llamen a otros formularios.
    fn countFree(r: *Renderer, s: *const Stream, depth: u32) bool {
        const onum = s.ref.num;
        if (onum == 0 or depth > 64) return false;
        if (r.count_free.get(onum)) |v| return v;
        // (falso mientras se calcula: corta ciclos)
        r.count_free.put(r.gpa, onum, false) catch return false;
        const v = countFreeCalc(r, s, depth);
        r.count_free.put(r.gpa, onum, v) catch return false;
        return v;
    }

    fn noCallsRes(r: *Renderer, res: Dict) bool {
        const doc = r.doc;
        if (res.get("Font") != null or res.get("Pattern") != null) return false;
        const egs = doc.getDictKey(res, "ExtGState").getDict() orelse return true;
        for (egs.entries) |e| {
            const gd = doc.resolve(e.val).getDict() orelse continue;
            if (gd.get("Font") != null) return false;
            const smd = doc.getDictKey(gd, "SMask").getDict() orelse continue;
            const g = switch (doc.resolve(smd.get("G") orelse continue)) {
                .stream => |gs_| gs_,
                else => continue,
            };
            if (hasDo(r.getContent(g))) return false;
            if (doc.getDictKey(g.dict, "Resources").getDict()) |gr| {
                if (gr.get("Font") != null or gr.get("Pattern") != null) return false;
            }
        }
        return true;
    }

    fn countFreeCalc(r: *Renderer, s: *const Stream, depth: u32) bool {
        const doc = r.doc;
        // sin recursos propios heredaría los de quien lo llama: no se sabe
        const res = doc.resolve(s.dict.get("Resources") orelse return false).getDict() orelse return false;
        if (!noCallsRes(r, res)) return false;
        const content = r.getContent(s);
        if (!hasDo(content)) return true;
        const xo = doc.getDictKey(res, "XObject").getDict() orelse return false;
        var lx = syn.Lexer.init(content);
        var last_name: ?[]const u8 = null;
        while (true) {
            switch (lx.next()) {
                .eof => break,
                .name => |nm| last_name = nm,
                .keyword => |kw| {
                    // (imágenes en línea: el lector no sabe saltar sus datos)
                    if (std.mem.eql(u8, kw, "BI") or std.mem.eql(u8, kw, "ID")) return false;
                    if (std.mem.eql(u8, kw, "Do")) {
                        const nm = last_name orelse return false;
                        if (std.mem.indexOfScalar(u8, nm, '#') != null) return false;
                        const fs = switch (doc.resolve(xo.get(nm) orelse return false)) {
                            .stream => |x| x,
                            else => return false,
                        };
                        if (doc.getDictKey(fs.dict, "Subtype").isName("Form")) {
                            if (doc.getDictKey(fs.dict, "Group").getDict()) |g| {
                                if (doc.getDictKey(g, "S").isName("Transparency")) return false;
                            }
                            if (!countFree(r, fs, depth + 1)) return false;
                        }
                    }
                    last_name = null;
                },
                else => {},
            }
        }
        return true;
    }

    const MIN_TEX = 64.0;
    /// Las texturas de grupo van hasta 2^(TEX_OS_Q/4) = 4 texeles por píxel de dispositivo...
    const TEX_OS_Q: i32 = 8;
    const TEX_OS = 4.0;
    /// ...sin pasar por ello de este lado (texeles): en grupos grandes el coste del
    /// sobremuestreo (área) pesa más que el emborronado, que es menor en proporción.
    const TEX_OS_MAX = 1600.0;
    /// Clave de escala de las texturas que quedan al tamaño mínimo (fuera del rango de quantScale).
    const TEX_MIN_Q: i32 = -100000;

    /// Escala de la textura de un grupo: la de `q`, o TEX_MIN_Q si buildTexture la subiría al
    /// tamaño mínimo (mismo cálculo que allí, así que la textura es idéntica).
    fn texQuant(q: i32, bbox: Rect) i32 {
        const sq = std.math.pow(f64, 2, @as(f64, @floatFromInt(q)) / 4);
        const big = @max(bbox.x1 - bbox.x0, bbox.y1 - bbox.y0);
        if (big > 0 and big * sq < MIN_TEX) return TEX_MIN_Q;
        return q;
    }

    fn quantScale(s: f64) i32 {
        // pasos de 2^(1/4), redondeando hacia arriba (la textura nunca es más pequeña)
        return @intFromFloat(std.math.clamp(@ceil(@log2(s) * 4), -400, 400));
    }

    /// Resuelve un grupo aislado con mezclas internas y sub-formularios componiendo por bandas
    /// en rejilla puntual S×S (sin pre-filtrar entre niveles de mezcla, ISO 32000-1 §11.3) y
    /// promediando las S×S muestras solo al escribir sobre `c.dst`.
    noinline fn drawPointBlendGroup(c: *Ctx, m: Matrix, bbox: Rect, res: Dict, content: []const u8, dev: IRect, S: i32) !void {
        const r = c.r;
        if (r.group_pix_left == 0 or r.group_px_budget == 0) return;
        r.group_pix_left -= 1;
        r.group_px_budget -|= @max(dev.area(), 1024);
        try c.preDirect();
        const su: usize = @intCast(S);
        const w_out = dev.w();
        const h_out = dev.h();
        const row_tex = @max(@as(usize, 1), w_out * su * su);
        const bh_out: i32 = @intCast(@min(h_out, @max(@as(usize, 1), (5 << 20) / row_tex)));
        const bh_u: usize = @intCast(bh_out);
        const max_band_px = w_out * su * bh_u * su;
        const band_u8 = try r.gpa.alloc(u8, max_band_px * 4);
        defer r.gpa.free(band_u8);
        @memset(band_u8, 0);
        const band_f32 = try r.gpa.alloc(f32, max_band_px * 4);
        defer r.gpa.free(band_f32);
        const out_u8 = try r.gpa.alloc(u8, w_out * bh_u * 4);
        defer r.gpa.free(out_u8);
        const out_f32 = try r.gpa.alloc(f32, w_out * bh_u * 4);
        defer r.gpa.free(out_f32);

        const old_pb = r.point_blend;
        const old_ps = r.point_ss;
        const old_prd = r.point_root_depth;
        const old_os = r.os;
        r.point_blend = true;
        r.point_ss = @intCast(S);
        r.point_root_depth = r.depth;
        r.os = @floatFromInt(S);
        defer {
            r.point_blend = old_pb;
            r.point_ss = old_ps;
            r.point_root_depth = old_prd;
            r.os = old_os;
        }
        const m_s = m.mul(Matrix.scaling(@floatFromInt(S), @floatFromInt(S)));
        const bw_tex = w_out * su;
        const inv_s2: f32 = 1.0 / @as(f32, @floatFromInt(su * su));

        const can_fonly = res.get("Font") == null and res.get("Pattern") == null;
        var by = dev.y0;
        while (by < dev.y1) : (by += bh_out) {
            if (r.cancel) |cc| if (cc.load(.monotonic)) return error.Cancelled;
            if (r.point_blend_work == 0) break;
            const by1 = @min(dev.y1, by + bh_out);
            const bh: usize = @intCast(by1 - by);
            const ntex = bw_tex * bh * su * 4;
            if (ntex >= (1 << 19) and parallel.threadCount() > 1) {
                const ZJob = struct {
                    u: []u8,
                    f: []f32,
                    clear_u: bool,
                    chunks: usize,
                    fn run(j: *const @This(), ci: usize) void {
                        const n = j.f.len;
                        const a = n * ci / j.chunks;
                        const b = n * (ci + 1) / j.chunks;
                        if (j.clear_u) @memset(j.u[a..b], 0);
                        @memset(j.f[a..b], 0);
                    }
                };
                const nc = parallel.threadCount();
                const zj = ZJob{ .u = band_u8[0..ntex], .f = band_f32[0..ntex], .clear_u = !can_fonly, .chunks = nc };
                parallel.forEach(nc, &zj, ZJob.run);
            } else {
                if (!can_fonly) @memset(band_u8[0..ntex], 0);
                @memset(band_f32[0..ntex], 0);
            }
            var band_pix = Pixmap{
                .r = .{ .x0 = dev.x0 * S, .y0 = by * S, .x1 = dev.x1 * S, .y1 = by1 * S },
                .data = band_u8[0..ntex],
                .fdata = band_f32[0..ntex],
                .fonly = can_fonly,
            };
            {
                const sub = try r.gpa.create(Ctx);
                defer r.gpa.destroy(sub);
                sub.* = Ctx.init(r, &band_pix, res, m_s);
                defer sub.finish();
                sub.gs = c.childState();
                c.resetGroupState(sub);
                sub.gs.ctm = m_s;
                sub.gs.clip_box = band_pix.r;
                sub.t3_depth = c.t3_depth;
                sub.center_mode = true;
                sub.clip_center = true;
                try sub.clipRect(bbox);
                try sub.runCached(content);
                try sub.onionEnd();
            }
            const nout = w_out * bh * 4;
            const ResolveJob = struct {
                src: []const f32,
                src_u: []const u8,
                use_f: bool,
                dst_f: []f32,
                dst_u: []u8,
                w_out: usize,
                bw_tex: usize,
                su: usize,
                inv_s2: f32,
                ntiles: usize,
                fn run(j: *const @This(), ti: usize) void {
                    const ry = ti / j.ntiles;
                    const tx = ti % j.ntiles;
                    const rx0 = j.w_out * tx / j.ntiles;
                    const rx1 = j.w_out * (tx + 1) / j.ntiles;
                    const y_base = ry * j.su;
                    for (rx0..rx1) |rx| {
                        const x_base = rx * j.su;
                        var acc: @Vector(4, f32) = @splat(0);
                        for (0..j.su) |sy| {
                            const row_off = ((y_base + sy) * j.bw_tex + x_base) * 4;
                            if (j.use_f) {
                                for (0..j.su) |sx| {
                                    const off = row_off + sx * 4;
                                    acc += @as(@Vector(4, f32), j.src[off..][0..4].*);
                                }
                            } else {
                                for (0..j.su) |sx| {
                                    const off = row_off + sx * 4;
                                    acc += @as(@Vector(4, f32), @floatFromInt(@as(@Vector(4, u8), j.src_u[off..][0..4].*)));
                                }
                            }
                        }
                        const avg = acc * @as(@Vector(4, f32), @splat(j.inv_s2));
                        const ooff = (ry * j.w_out + rx) * 4;
                        j.dst_f[ooff..][0..4].* = avg;
                        inline for (0..4) |q| {
                            j.dst_u[ooff + q] = @intFromFloat(std.math.clamp(avg[q] + 0.5, 0, 255));
                        }
                    }
                }
            };
            const nt_r = parallel.threadCount();
            const ntiles: usize = if (nt_r > 1 and bh < nt_r and w_out >= 128) @min(@as(usize, 8), (nt_r + bh - 1) / bh) else 1;
            const rjob = ResolveJob{
                .src = band_f32[0..ntex],
                .src_u = band_u8[0..ntex],
                .use_f = !band_pix.fbad,
                .dst_f = out_f32[0..nout],
                .dst_u = out_u8[0..nout],
                .w_out = w_out,
                .bw_tex = bw_tex,
                .su = su,
                .inv_s2 = inv_s2,
                .ntiles = ntiles,
            };
            const ntasks = bh * ntiles;
            if (ntasks >= 2 and w_out * bh * su * su >= (1 << 16) and nt_r > 1) {
                parallel.forEach(ntasks, &rjob, ResolveJob.run);
            } else {
                for (0..ntasks) |ti| rjob.run(ti);
            }
            const band_dev = IRect{ .x0 = dev.x0, .y0 = by, .x1 = dev.x1, .y1 = by1 };
            var out_pix = Pixmap{ .r = band_dev, .data = out_u8[0..nout], .fdata = out_f32[0..nout] };
            r.point_blend = false;
            r.os = old_os;
            c.compositeTexture(&out_pix, Matrix{}, band_dev, c.gs.ca);
            r.point_blend = true;
            r.os = @floatFromInt(S);
            if (band_pix.fbad) @memset(band_u8[0..ntex], 0);
        }
    }

    fn drawGroup(c: *Ctx, s: *const Stream, m: Matrix, bbox: Rect, res: Dict, content_opt: ?[]const u8, isolated: bool) !void {
        const r = c.r;
        const dev = IRect.fromRect(m.transformRect(bbox)).intersect(c.gs.clip_box).intersect(c.dst.r);
        if (dev.isEmpty()) return;
        const has_iso_blend_pre = if (isolated) (if (content_opt == null) resMayHaveBlend(r, res) else needsBackdrop(r, s, res, 0)) else false;
        const is_cmyk_iso = isolated and has_iso_blend_pre and !knockout.isKnockout(r.doc, s.dict) and
            (if (r.doc.getDictKey(s.dict, "Group").getDict()) |gd| isCmykGroupCS(r.doc, gd, res) else false) and
            !r.alpha_only and !r.shape_only and dev.area() <= (2 << 20);
        const is_blend_nest = isolated and !is_cmyk_iso and content_opt != null and content_opt.?.len <= 16384 and hasTwoDo(content_opt.?) and needsBackdrop(r, s, res, 0);
        if (is_blend_nest and !r.point_blend and r.group_cache and r.os == 1.0 and r.ss == 1 and
            !r.alpha_only and !r.shape_only and c.ko == null and !knockout.isKnockout(r.doc, s.dict) and
            dev.area() <= (2 << 20) and dev.w() <= 4096 and dev.h() <= 4096 and
            dev.x0 >= -(1 << 24) and dev.x1 <= (1 << 24) and dev.y0 >= -(1 << 24) and dev.y1 <= (1 << 24) and
            hasChildGroupForm(r, res))
        {
            const want_s: i32 = if (dev.w() <= 2048 and dev.h() <= 2048 and dev.area() <= 1_150_000 and dev.area() *| 1600 <= r.point_blend_budget)
                40
            else if (dev.w() <= 2048 and dev.h() <= 2048 and dev.area() <= 1_150_000 and dev.area() *| 1024 <= r.point_blend_budget)
                32
            else if (dev.area() <= 1_150_000 and dev.area() *| 256 <= r.point_blend_budget)
                16
            else if (dev.area() *| 64 <= r.point_blend_budget)
                8
            else
                0;
            if (want_s > 0 and m.mul(Matrix.scaling(@floatFromInt(want_s), @floatFromInt(want_s))).isFinite()) {
                const pb_cost = dev.area() *| @as(usize, @intCast(want_s * want_s));
                r.point_blend_budget -|= if (want_s >= 32) @max(pb_cost, 1500 << 20) else pb_cost;
                try c.drawPointBlendGroup(m, bbox, res, content_opt.?, dev, want_s);
                return;
            }
        }
        // Caché por escala proyectada: la segunda vez que se pide el mismo grupo a la misma
        // escala se dibuja una vez en una textura alineada con sus ejes y se reutiliza. La
        // textura va sobremuestreada (TEX_OS_Q) para que el remuestreo no emborrone: cada
        // nivel de grupos anidados lo vuelve a remuestrear.
        if (!is_cmyk_iso and r.group_cache and s.ref.num != 0 and content_opt != null) {
            const content = content_opt.?;
            const sc = m.maxScale();
            if (sc > 0 and std.math.isFinite(sc)) {
                // (escala de dispositivo: dentro de otra textura el lienzo ya va sobremuestreado)
                const big_user = @max(1e-6, @max(bbox.x1 - bbox.x0, bbox.y1 - bbox.y0));
                const big_dev = @max(1e-6, big_user * sc / r.os);
                // Grupos aislados compactos con mezclas internas y sub-objetos repetidos (árboles
                // recursivos de transparencia anidada): sobremuestrear hasta 4x (tope 4096 px,
                // solo en lienzos <= 1100 px) y cachear desde el primer uso. Evita construir
                // texturas 4x gigantes para formularios grandes de un solo uso (p. ej. PDF incrustado).
                const max_os_dev: f64 = if (is_blend_nest) 1100.0 else 512.0;
                const os_max: f64 = if (is_blend_nest) 4096.0 else TEX_OS_MAX;
                const q_base = quantScale(sc / r.os);
                const up_raw: i32 = if (big_dev >= max_os_dev) 0 else @intFromFloat(std.math.clamp(@floor(4 * @log2(os_max / big_dev)), 0, @as(f64, TEX_OS_Q)));
                const q_lim: i32 = if (std.math.isFinite(big_user))
                    @intFromFloat(std.math.clamp(@floor(4.0 * @log2(4096.0 / big_user)), -400.0, 400.0))
                else
                    -400;
                const big_pt = big_user * sc;
                const q_final: i32 = if (r.point_blend) blk: {
                    const max_pb_tex: f64 = if (r.point_ss >= 24) 4096.0 else 2200.0;
                    const min_pb_tex: f64 = if (r.point_ss >= 24) 2000.0 else 1024.0;
                    const target_px: f64 = std.math.clamp(big_pt, min_pb_tex, max_pb_tex);
                    break :blk @min(q_lim, @as(i32, @intFromFloat(std.math.clamp(@ceil(4.0 * @log2(target_px / big_user) - 1e-6), -400.0, 400.0))));
                } else if (is_blend_nest and big_dev < max_os_dev) blk: {
                    if (r.os <= 1.0) {
                        const q_want: i32 = @intFromFloat(std.math.clamp(@ceil(@log2(sc * 4.0) - 1e-6) * 4.0, -400.0, 400.0));
                        break :blk @min(q_want, q_lim);
                    } else {
                        const q_child: i32 = @intFromFloat(std.math.clamp(@ceil(@log2(sc) - 1e-6) * 4.0, -400.0, 400.0));
                        break :blk @min(q_child, q_lim);
                    }
                } else q_base + up_raw;
                const up: i32 = @max(0, q_final - q_base);
                var key = GroupKey{ .num = s.ref.num, .q = q_final, .pb = r.point_blend };
                const gop = try r.groups.getOrPut(r.gpa, key);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.count += 1;
                var e = gop.value_ptr.*;
                const min_count: u32 = if (is_blend_nest or r.point_blend) 1 else 2;
                // si usa el color, el grosor... de quien lo llama, una textura por cada estado
                if (e.count >= min_count) if (c.inheritedState(s, res)) |st| {
                    if (st != 0) {
                        key.st = st;
                        const sg = try r.groups.getOrPut(r.gpa, key);
                        if (!sg.found_existing) sg.value_ptr.* = .{};
                        sg.value_ptr.count += 1;
                        e = sg.value_ptr.*;
                    }
                } else {
                    e.failed = true; // (un patrón heredado va anclado a la página)
                };
                // Si el grupo sin recortar es mucho mayor que el área visible (`dev`) y solo se ha
                // pedido 2-3 veces, construir la textura entera cuesta más que dibujarlo recortado.
                const est_tex_area = (bbox.x1 - bbox.x0) * (bbox.y1 - bbox.y0) * (sc / r.os) * (sc / r.os);
                const pb_cut: f64 = if (r.point_ss >= 24) 4096.0 else 2200.0;
                const oversized_few = if (r.point_blend)
                    (big_pt > pb_cut and r.depth <= r.point_root_depth + 3)
                else if (is_blend_nest)
                    (est_tex_area > (4 << 20) and est_tex_area > 4.0 * @as(f64, @floatFromInt(dev.area())))
                else
                    (e.count < 4 and est_tex_area > 512_000.0 and est_tex_area > 3.0 * @as(f64, @floatFromInt(dev.area())));
                if (e.count >= min_count and !e.failed and !oversized_few) {
                    // Por debajo del tamaño mínimo la textura de un grupo sale igual a cualquier
                    // escala; si además su dibujo no depende de la caché (countFree: dentro no
                    // hay grupos que unas veces se dibujen directos y otras con textura), esas
                    // escalas comparten una sola textura (clave TEX_MIN_Q), idéntica a la que
                    // se construiría para cada una. La cuenta de usos sigue siendo por escala.
                    var tkey = key;
                    const tq = if (r.point_blend) key.q else texQuant(key.q, bbox);
                    if (tq != key.q and r.ss == 1 and !r.avg_all and countFree(r, s, 0)) {
                        tkey.q = tq;
                        const tg = try r.groups.getOrPut(r.gpa, tkey);
                        if (!tg.found_existing) tg.value_ptr.* = .{};
                    }
                    const te = r.groups.getPtr(tkey).?;
                    if (te.tex == null and !te.failed) {
                        const tbt = tnow();
                        defer profAdd(10, tnow() - tbt);
                        // la construcción dibuja grupos anidados que insertan en `r.groups`:
                        // `e` puede quedar invalidado, hay que volver a buscar la entrada
                        const built = c.buildTexture(tkey.q, up, bbox, res, content, knockout.isKnockout(r.doc, s.dict), is_blend_nest or r.point_blend or r.os > 1.0) catch null;
                        if (r.groups.getPtr(tkey)) |e3| {
                            if (e3.tex) |old| {
                                // (no debería pasar: un grupo no se contiene a sí mismo)
                                if (built) |b| {
                                    b.deinit(r.gpa);
                                    r.gpa.destroy(b);
                                }
                                _ = old;
                            } else {
                                e3.tex = built;
                                if (built == null) e3.failed = true;
                            }
                        }
                    }
                    if (r.groups.get(tkey)) |e2| {
                        if (e2.tex) |t| {
                            if (c.ko == null and t.ink_empty) return;
                            const dst_dev = if (c.ko == null) blk: {
                                const iu = t.ink_user orelse break :blk dev;
                                const mapped = dev.intersect(IRect.fromRect(m.transformRect(iu)).outset(2));
                                if (mapped.isEmpty()) return;
                                break :blk mapped;
                            } else dev;
                            const inv = m.invert() orelse return;
                            var map = inv.mul(t.to_tex);
                            if (r.point_blend) {
                                const tct = tnow();
                                defer profAdd(9, tnow() - tct);
                                c.compositeTextureOpt(&t.pix, map, dst_dev, c.gs.ca, 0);
                                return;
                            }
                            // texeles por píxel de dispositivo: se baja de nivel en la pirámide
                            const fp = @sqrt(@abs(map.det()));
                            if (t.pix.fdata != null and !t.pix.fbad and fp > 1.25 and std.math.isFinite(fp)) {
                                // Texturas f32: sobremuestreo exacto en espacio de dispositivo (2×2 o 4×4)
                                // directo sobre el nivel adecuado de la pirámide, evitando el doble
                                // emborronado de `prefiltered` y la desalineación en grupos girados.
                                if (fp <= 2.2) {
                                    const tct = tnow();
                                    defer profAdd(9, tnow() - tct);
                                    c.compositeTextureOpt(&t.pix, map, dst_dev, c.gs.ca, 2);
                                    return;
                                } else if (fp <= 8.5) {
                                    const tct = tnow();
                                    defer profAdd(9, tnow() - tct);
                                    c.compositeTextureOpt(&t.pix, map, dst_dev, c.gs.ca, 4);
                                    return;
                                } else {
                                    const ls: usize = @intFromFloat(@min(13, @max(1, @floor(@log2(fp / 4.25)))));
                                    const lv = t.level(r.gpa, ls);
                                    var mp = map;
                                    if (lv != &t.pix) {
                                        const k_lvl = @min(ls, t.nmips);
                                        const sc_lvl = std.math.ldexp(@as(f64, 1.0), -@as(i32, @intCast(k_lvl)));
                                        mp = mp.mul(Matrix.scaling(sc_lvl, sc_lvl));
                                    }
                                    const tct = tnow();
                                    defer profAdd(9, tnow() - tct);
                                    c.compositeTextureOpt(lv, mp, dst_dev, c.gs.ca, 4);
                                    return;
                                }
                            }
                            if (fp > 1.5 and std.math.isFinite(fp)) pre: {
                                // textura más fina que el píxel: nivel con 1.5..3 texeles por
                                // píxel y caja de 2x2 texeles (~ el área del píxel) antes de la
                                // bilineal; muestrear sin filtrar dejaría escalones y moiré
                                const lp: usize = @intFromFloat(@min(13, @max(0, @ceil(@log2(fp / 3)))));
                                const pv = t.prefiltered(r.gpa, lp) orelse break :pre;
                                const lv = t.level(r.gpa, lp);
                                var mp = map;
                                if (lv != &t.pix) {
                                    const k_lvl = @min(lp, t.nmips);
                                    const sc_lvl = std.math.ldexp(@as(f64, 1.0), -@as(i32, @intCast(k_lvl)));
                                    mp = mp.mul(Matrix.scaling(sc_lvl, sc_lvl));
                                }
                                // (el texel i de la filtrada está centrado en la esquina i del nivel)
                                mp = mp.mul(Matrix.translate(0.5, 0.5));
                                const tct = tnow();
                                defer profAdd(9, tnow() - tct);
                                c.compositeTexture(pv, mp, dst_dev, c.gs.ca);
                                return;
                            }
                            var l: usize = 0;
                            if (fp > 1.5 and std.math.isFinite(fp)) l = @intFromFloat(@min(13, @floor(@log2(fp / 1.5)) + 1));
                            const lv = t.level(r.gpa, l);
                            if (lv != &t.pix) {
                                const k_lvl = @min(l, t.nmips);
                                const sc_lvl = std.math.ldexp(@as(f64, 1.0), -@as(i32, @intCast(k_lvl)));
                                map = map.mul(Matrix.scaling(sc_lvl, sc_lvl));
                            }
                            const tct = tnow();
                            defer profAdd(9, tnow() - tct);
                            c.compositeTexture(lv, map, dst_dev, c.gs.ca);
                            return;
                        }
                    }
                }
            }
        }
        const is_ko = knockout.isKnockout(r.doc, s.dict);
        // Elisión de grupo directo (ISO 32000-1 §11.4.5): con Normal, ca=1, sin máscara suave,
        // sin knockout, sin recorte parcial y sin mezclas dentro (si es aislado), componer el
        // grupo sobre `c.dst` es matemáticamente idéntico a dibujar directamente en `c.dst`
        // recortado a `bbox`, ahorrando el lienzo intermedio y su composición.
        const no_partial_clip = c.gs.clip == null and c.gs.clip_pend == null and c.gs.cvx == null and
            (c.gs.clip_rect == null or c.clipRectCovers(dev));
        const has_iso_blend = if (isolated) (if (content_opt == null) resMayHaveBlend(r, res) else needsBackdrop(r, s, res, 0)) else false;
        // En `shape_only` (cálculo de forma de knockout.zig), la forma de un grupo es la unión de
        // las formas de sus hijos recortada a `bbox`: dibujar directo evita O(N²) lienzos intermedios.
        const shape_elide = r.shape_only and c.gs.blend == .normal and !c.hasSmask() and
            no_partial_clip and c.dst.fdata == null and r.rec == null and r.defer_dst == null and r.ss == 1;
        if (shape_elide or (c.gs.ca >= 1.0 and c.gs.blend == .normal and !c.hasSmask() and !is_ko and c.ko == null and
            no_partial_clip and !r.alpha_only and !r.shape_only and c.dst.fdata == null and
            r.rec == null and r.defer_dst == null and r.ss == 1 and !has_iso_blend))
        {
            const sub = try r.gpa.create(Ctx);
            defer r.gpa.destroy(sub);
            sub.* = Ctx.init(r, c.dst, res, m);
            defer sub.finish();
            sub.gs = c.childState();
            c.resetGroupState(sub);
            sub.gs.ctm = m;
            sub.gs.clip_box = dev;
            sub.t3_depth = c.t3_depth;
            sub.center_mode = c.center_mode;
            sub.clip_center = c.clip_center;
            try sub.clipRect(bbox);
            if (content_opt) |content| {
                try sub.runCached(content);
            } else {
                _ = try r.runStreamedMin(sub, .{ .stream = s }, 0);
            }
            try sub.onionEnd();
            return;
        }
        if (r.group_pix_left == 0 or r.group_px_budget == 0) return;
        if (r.point_blend and !r.point_in_tex) {
            if (r.point_blend_work == 0) return;
            const pb_div: usize = @max(@as(usize, 16), (@as(usize, r.point_ss) * @as(usize, r.point_ss)) / 16);
            r.point_blend_work -|= dev.area();
            r.group_pix_left -= 1;
            r.group_px_budget -|= @max(dev.area() / pb_div, 1024);
        } else {
            r.group_pix_left -= 1;
            r.group_px_budget -|= @max(dev.area(), 1024);
        }
        const tpi = tnow();
        var gp = try r.borrowGroupPix(dev);
        profAdd(8, tnow() - tpi);
        defer r.returnGroupPix(&gp.pix, gp.slot);
        // Grupos aislados anidados con mezclas internas: acumular también en f32 para no arrastrar
        // redondeos de 8 bits al componer árboles recursivos (p. ej. fractales). Grupos aislados de
        // primer nivel se quedan en u8 para habilitar el camino SIMD 1:1 en `compositeTextureOpt`.
        const gp_fbuf_lim: usize = if (r.point_blend) (5 << 20) else (2 << 20);
        const max_f32_bytes: usize = if (r.point_blend) (768 << 20) else (512 << 20);
        const gp_fbuf_bytes: usize = dev.area() *| 16;
        const gp_fbuf: ?[]f32 = if (isolated and !is_ko and !is_cmyk_iso and (r.point_blend or (has_iso_blend and (is_blend_nest or r.os > 1.0))) and dev.area() <= gp_fbuf_lim and r.group_f32_bytes +| gp_fbuf_bytes <= max_f32_bytes)
            r.gpa.alloc(f32, dev.area() * 4) catch null
        else
            null;
        if (gp_fbuf != null) r.group_f32_bytes +|= gp_fbuf_bytes;
        defer if (gp_fbuf) |fb| {
            r.group_f32_bytes -|= gp_fbuf_bytes;
            gp.pix.fdata = null;
            gp.pix.fbad = false;
            gp.pix.fonly = false;
            r.gpa.free(fb);
        };
        if (gp_fbuf) |fb| {
            @memset(fb, 0);
            gp.pix.fdata = fb;
            gp.pix.fbad = false;
            if (r.point_blend and res.get("Font") == null and res.get("Pattern") == null) gp.pix.fonly = true;
        }
        const gp_cmyk: ?[]f32 = if (is_cmyk_iso)
            r.gpa.alloc(f32, dev.area() * 5) catch null
        else
            null;
        defer if (gp_cmyk) |cb| {
            gp.pix.cmyk_data = null;
            r.gpa.free(cb);
        };
        if (gp_cmyk) |cb| {
            @memset(cb, 0);
            gp.pix.cmyk_data = cb;
        }
        {
            const prev_splat = r.splat_dst;
            const use_splat = !is_ko and gp.pix.fdata == null and gp.pix.cmyk_data == null and (content_opt == null or content_opt.?.len >= (32 << 10));
            if (use_splat) r.setSplatDst(&gp.pix);
            defer if (use_splat) r.setSplatDst(prev_splat);
            var ko = knockout.Ko{};
            defer ko.deinit(r.gpa);
            const sub = try r.gpa.create(Ctx);
            defer r.gpa.destroy(sub);
            sub.* = Ctx.init(r, &gp.pix, res, m);
            defer sub.finish();
            if (is_ko) sub.ko = &ko;
            sub.gs = c.childState();
            c.resetGroupState(sub);
            sub.gs.ctm = m;
            sub.gs.clip_box = dev;
            sub.t3_depth = c.t3_depth;
            sub.center_mode = c.center_mode;
            sub.clip_center = c.clip_center;
            try sub.clipRect(bbox);
            if (content_opt) |content| {
                try sub.runCached(content);
            } else {
                _ = try r.runStreamedMin(sub, .{ .stream = s }, 0);
            }
            try sub.onionEnd();
        }
        if (gp_cmyk) |cb| {
            const npix = dev.area();
            for (0..npix) |pi| {
                const a = std.math.clamp(cb[pi * 5 + 4], @as(f32, 0), @as(f32, 1));
                const dpx = gp.pix.data[pi * 4 ..][0..4];
                if (!(a > 0)) {
                    dpx.* = .{ 0, 0, 0, 0 };
                    continue;
                }
                const rgb = color.cmykToRGB(cb[pi * 5], cb[pi * 5 + 1], cb[pi * 5 + 2], cb[pi * 5 + 3]);
                dpx[0] = to8(rgb[0] * a);
                dpx[1] = to8(rgb[1] * a);
                dpx[2] = to8(rgb[2] * a);
                dpx[3] = to8(a);
            }
            if (gp.pix.dirty) |drt| @memset(drt, 1);
            gp.pix.cmyk_data = null;
        }
        const tct = tnow();
        defer profAdd(9, tnow() - tct);
        c.compositeTexture(&gp.pix, Matrix{}, dev, c.gs.ca);
    }

    // ------------------------------------------------------------ grupos no aislados

    fn isolatedGroup(doc: *Doc, g: Dict) bool {
        return doc.getDictKey(g, "I").getBool() orelse false;
    }

    fn isCmykGroupCS(doc: *Doc, g: Dict, res: Dict) bool {
        const cso = doc.getDictKey(g, "CS");
        if (cso == .null) return false;
        if (cso.getName()) |nm| {
            if (std.mem.eql(u8, nm, "DeviceCMYK")) return true;
            if (doc.getDictKey(res, "ColorSpace").getDict()) |rcs| {
                const resolved = doc.getDictKey(rcs, nm);
                if (resolved.getName()) |rn| return std.mem.eql(u8, rn, "DeviceCMYK");
                if (resolved.getArray()) |a| {
                    if (a.len >= 2 and std.mem.eql(u8, doc.resolve(a[0]).getName() orelse "", "ICCBased")) {
                        if (doc.resolve(a[1]).getDict()) |id| return doc.getInt(id, "N", 3) == 4;
                    }
                }
            }
            return false;
        }
        if (cso.getArray()) |a| {
            if (a.len >= 2 and std.mem.eql(u8, doc.resolve(a[0]).getName() orelse "", "ICCBased")) {
                if (doc.resolve(a[1]).getDict()) |id| return doc.getInt(id, "N", 3) == 4;
            }
        }
        return false;
    }

    /// ¿El estado gráfico `gd` pone un modo de mezcla distinto de Normal?
    fn setsBlend(doc: *Doc, gd: Dict) bool {
        return (blendMode(doc, doc.getDictKey(gd, "BM")) orelse .normal) != .normal;
    }

    /// El modo de un /BM ya resuelto: un nombre o una lista, de la que vale el primero que se conozca
    /// (ISO 32000-1, 11.6.3). Si no se conoce ninguno, Normal. null: no es ni una cosa ni la otra.
    fn blendMode(doc: *Doc, bm: Obj) ?Blend {
        switch (bm) {
            .name => |nm| return Blend.fromName(nm),
            .array => |a| {
                for (a) |x| if (doc.resolve(x).getName()) |nm| {
                    if (Blend.known(nm)) |b| return b;
                };
                return .normal;
            },
            else => return null,
        }
    }

    fn anyBlend(doc: *Doc, res: Dict) bool {
        const egs = doc.getDictKey(res, "ExtGState").getDict() orelse return false;
        for (egs.entries) |e| {
            const gd = doc.resolve(e.val).getDict() orelse continue;
            if (setsBlend(doc, gd)) return true;
        }
        return false;
    }

    /// ¿El resultado de `s` (ejecutado con `res`) depende de lo que haya debajo? Solo si pinta
    /// con un modo distinto de Normal, él o los formularios que llama, sin contar lo que quede
    /// dentro de grupos aislados. Con todo en Normal, un grupo no aislado da lo mismo que uno
    /// aislado (ISO 32000-1, 11.4.8).
    fn needsBackdrop(r: *Renderer, s: *const Stream, res: Dict, depth: u32) bool {
        if (depth > 48) return false;
        const key = BackdropKey{ .num = s.ref.num, .res = @intFromPtr(res.entries.ptr) };
        if (key.num != 0) {
            if (r.backdrop_dep.get(key)) |v| return v;
            // (falso mientras se calcula: corta ciclos)
            r.backdrop_dep.put(r.gpa, key, false) catch return false;
        }
        const v = needsBackdropCalc(r, s, res, depth);
        if (key.num != 0) r.backdrop_dep.put(r.gpa, key, v) catch {};
        return v;
    }

    fn anyBlendCached(r: *Renderer, res: Dict) bool {
        const k = @intFromPtr(res.entries.ptr);
        if (k != 0) {
            if (r.res_blend.get(k)) |v| return v;
        }
        const v = anyBlend(r.doc, res);
        if (k != 0) r.res_blend.put(r.gpa, k, v) catch {};
        return v;
    }

    fn needsBackdropCalc(r: *Renderer, s: *const Stream, res: Dict, depth: u32) bool {
        const doc = r.doc;
        const egs = if (anyBlendCached(r, res)) doc.getDictKey(res, "ExtGState").getDict() else null;
        const xo = doc.getDictKey(res, "XObject").getDict();
        // fuentes Type3 y patrones de mosaico con mezclas en sus recursos (sin mirar qué glifos/celdas las usan)
        if (doc.getDictKey(res, "Font").getDict()) |fd| for (fd.entries) |e| {
            const f = doc.resolve(e.val).getDict() orelse continue;
            if (!doc.getDictKey(f, "Subtype").isName("Type3")) continue;
            const fr = doc.getDictKey(f, "Resources").getDict() orelse continue;
            if (resMayHaveBlend(r, fr)) return true;
        };
        if (doc.getDictKey(res, "Pattern").getDict()) |pd| for (pd.entries) |e| {
            const po = doc.resolve(e.val);
            const pdict = po.getDict() orelse continue;
            if (doc.getInt(pdict, "PatternType", 0) != 1) continue;
            const pres = if (pdict.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse continue) else continue;
            if (resMayHaveBlend(r, pres)) return true;
        };
        if (egs == null and xo == null) return false;
        // solo cuenta lo que el contenido usa: los recursos suelen ser compartidos
        const content = r.getContent(s);
        if (egs == null and !hasDo(content)) return false;
        var lx = syn.Lexer.init(content);
        var last: ?[]const u8 = null;
        var nbuf: [128]u8 = undefined;
        while (true) {
            switch (lx.next()) {
                .eof => return false,
                .name => |nm| last = nm,
                .keyword => |kw| {
                    defer last = null;
                    if (std.mem.eql(u8, kw, "ID")) {
                        // datos de una imagen en línea: hasta su EI
                        var i = lx.pos;
                        lx.pos = while (std.mem.indexOfPos(u8, content, i, "EI")) |k| : (i = k + 1) {
                            if (k > 0 and syn.isWs(content[k - 1]) and (k + 2 >= content.len or syn.isWs(content[k + 2]))) break k + 2;
                        } else content.len;
                        continue;
                    }
                    const is_gs = std.mem.eql(u8, kw, "gs");
                    if (!is_gs and !std.mem.eql(u8, kw, "Do")) continue;
                    const raw = last orelse continue;
                    var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                    const nm = if (std.mem.indexOfScalar(u8, raw, '#') == null) raw else syn.decodeName(fba.allocator(), raw) catch raw;
                    if (is_gs) {
                        const gd = doc.resolve((egs orelse continue).get(nm) orelse continue).getDict() orelse continue;
                        if (setsBlend(doc, gd)) return true;
                        continue;
                    }
                    const fs = switch (doc.resolve((xo orelse continue).get(nm) orelse continue)) {
                        .stream => |x| x,
                        else => continue,
                    };
                    if (!doc.getDictKey(fs.dict, "Subtype").isName("Form")) continue;
                    if (doc.getDictKey(fs.dict, "Group").getDict()) |g| {
                        if (doc.getDictKey(g, "S").isName("Transparency") and isolatedGroup(doc, g)) continue;
                    }
                    const fres = if (fs.dict.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse res) else res;
                    if (needsBackdrop(r, fs, fres, depth + 1)) return true;
                },
                else => {},
            }
        }
    }

    /// Huella de la parte del estado actual de la que depende el dibujo del grupo `s`: 0 si de
    /// ninguna o si toda está como al empezar una página, null si pinta con un patrón heredado.
    fn inheritedState(c: *Ctx, s: *const Stream, res: Dict) ?u64 {
        var need = inheritsOf(c.r, s, res, 0);
        const g = &c.gs;
        const own_res = s.dict.get("Resources") != null;
        if (need & Inh.text != 0 and g.tr != 0) need |= Inh.pen;
        const ini = GState{};
        var same: u16 = 0;
        if (samePaint(&g.fill, &ini.fill)) same |= Inh.fill;
        if (samePaint(&g.stroke, &ini.stroke)) same |= Inh.stroke;
        if (g.lw == ini.lw) same |= Inh.lw;
        if (g.cap == ini.cap) same |= Inh.cap;
        if (g.join == ini.join) same |= Inh.join;
        if (g.miter == ini.miter) same |= Inh.miter;
        if (g.dash.len == 0) same |= Inh.dash;
        if (g.font == null) same |= Inh.font;
        if (g.tc == 0 and g.tw == 0 and g.th == 1 and g.tl == 0 and g.rise == 0 and g.tr == 0) same |= Inh.text;
        if (need & ~same == 0 and own_res) return 0;
        var h = std.hash.Wyhash.init(need);
        const add = struct {
            fn f(w: *std.hash.Wyhash, v: anytype) void {
                w.update(std.mem.asBytes(&v));
            }
        }.f;
        // sin recursos propios usa los de quien lo llama
        if (!own_res) add(&h, @intFromPtr(res.entries.ptr));
        for ([_]*const PaintState{ &g.fill, &g.stroke }, [_]u16{ Inh.fill, Inh.stroke }) |p, bit| {
            if (need & bit == 0) continue;
            if (p.pat != .null) return null;
            add(&h, @intFromPtr(p.cs));
            h.update(std.mem.asBytes(&p.c));
        }
        if (need & Inh.lw != 0) add(&h, g.lw);
        if (need & Inh.cap != 0) add(&h, @as(u32, @intFromEnum(g.cap)));
        if (need & Inh.join != 0) add(&h, @as(u32, @intFromEnum(g.join)));
        if (need & Inh.miter != 0) add(&h, g.miter);
        if (need & Inh.dash != 0) {
            h.update(std.mem.sliceAsBytes(g.dash));
            add(&h, g.dash_phase);
        }
        if (need & Inh.font != 0) {
            add(&h, if (g.font) |f| @intFromPtr(f) else 0);
            add(&h, g.fsize);
        }
        if (need & Inh.text != 0) {
            for ([_]f64{ g.tc, g.tw, g.th, g.tl, g.rise, @floatFromInt(g.tr) }) |v| add(&h, v);
        }
        return h.final() | 1;
    }

    fn samePaint(a: *const PaintState, b: *const PaintState) bool {
        return a.cs == b.cs and a.pat == .null and std.mem.eql(f64, &a.c, &b.c);
    }

    /// Qué usa `s` (ejecutado con `res`) del estado gráfico de quien lo llama, él o los
    /// formularios a los que llama. Ante la duda, de más: solo cuesta aciertos de la caché.
    fn inheritsOf(r: *Renderer, s: *const Stream, res: Dict, depth: u32) u16 {
        if (depth > 48) return Inh.all;
        const key = BackdropKey{ .num = s.ref.num, .res = @intFromPtr(res.entries.ptr) };
        if (key.num != 0) {
            if (r.inherits.get(key)) |v| return v;
            // (todo mientras se calcula: corta ciclos)
            r.inherits.put(r.gpa, key, Inh.all) catch return Inh.all;
        }
        const v = inheritsCalc(r, s, res, depth);
        if (key.num != 0) r.inherits.put(r.gpa, key, v) catch {};
        return v;
    }

    fn inheritsCalc(r: *Renderer, s: *const Stream, res: Dict, depth: u32) u16 {
        const doc = r.doc;
        const content = r.getContent(s);
        const egs = doc.getDictKey(res, "ExtGState").getDict();
        const xo = doc.getDictKey(res, "XObject").getDict();
        // con qué se pinta el texto: si puede ir trazado o ser Type3, también con el trazo
        var txt: u16 = Inh.fill | Inh.font | Inh.text;
        var tr_seen = false;
        if (doc.getDictKey(res, "Font").getDict()) |fd| for (fd.entries) |e| {
            const f = doc.resolve(e.val).getDict() orelse continue;
            if (doc.getDictKey(f, "Subtype").isName("Type3")) txt |= Inh.pen;
        };
        var need: u16 = 0;
        var set: u16 = 0; // lo que ya ha fijado él
        var stack: [64]u16 = undefined;
        var sp: usize = 0;
        var lx = syn.Lexer.init(content);
        var last: ?[]const u8 = null;
        var nbuf: [128]u8 = undefined;
        while (need != Inh.all) {
            switch (lx.next()) {
                .eof => break,
                .name => |nm| last = nm,
                .keyword => |kw| {
                    defer last = null;
                    const k = opKey(kw);
                    switch (k) {
                        K("q") => {
                            if (sp == stack.len) return Inh.all;
                            stack[sp] = set;
                            sp += 1;
                        },
                        K("Q") => if (sp > 0) {
                            sp -= 1;
                            set = stack[sp];
                        },
                        K("g"), K("rg"), K("k"), K("cs") => set |= Inh.fill,
                        K("G"), K("RG"), K("K"), K("CS") => set |= Inh.stroke,
                        // (el espacio de color puede ser el heredado)
                        K("f"), K("F"), K("f*"), K("sc"), K("scn") => need |= Inh.fill & ~set,
                        K("SC"), K("SCN") => need |= Inh.stroke & ~set,
                        K("S"), K("s") => need |= Inh.pen & ~set,
                        K("B"), K("B*"), K("b"), K("b*") => need |= (Inh.fill | Inh.pen) & ~set,
                        K("w") => set |= Inh.lw,
                        K("J") => set |= Inh.cap,
                        K("j") => set |= Inh.join,
                        K("M") => set |= Inh.miter,
                        K("d") => set |= Inh.dash,
                        K("Tf") => set |= Inh.font,
                        K("Tr") => {
                            tr_seen = true;
                            txt |= Inh.pen;
                        },
                        K("Tj"), K("TJ"), K("'"), K("\"") => need |= txt & ~set,
                        K("ID") => {
                            // imagen en línea (puede ser una máscara): sus datos, hasta su EI
                            need |= Inh.fill & ~set;
                            var i = lx.pos;
                            lx.pos = while (std.mem.indexOfPos(u8, content, i, "EI")) |at| : (i = at + 1) {
                                if (at > 0 and syn.isWs(content[at - 1]) and (at + 2 >= content.len or syn.isWs(content[at + 2]))) break at + 2;
                            } else content.len;
                        },
                        K("gs"), K("Do") => {
                            const raw = last orelse continue;
                            var fba = std.heap.FixedBufferAllocator.init(&nbuf);
                            const nm = if (std.mem.indexOfScalar(u8, raw, '#') == null) raw else syn.decodeName(fba.allocator(), raw) catch return Inh.all;
                            var o: Obj = undefined;
                            if (k == K("gs")) {
                                const gd = doc.resolve((egs orelse continue).get(nm) orelse continue).getDict() orelse continue;
                                const sm = doc.getDictKey(gd, "SMask").getDict() orelse continue;
                                o = doc.resolve(sm.get("G") orelse continue);
                            } else o = doc.resolve((xo orelse continue).get(nm) orelse continue);
                            const fs = switch (o) {
                                .stream => |x| x,
                                else => continue,
                            };
                            if (!doc.getDictKey(fs.dict, "Subtype").isName("Form")) {
                                if (doc.getDictKey(fs.dict, "ImageMask") != .null) need |= Inh.fill & ~set;
                                continue;
                            }
                            const fres = if (fs.dict.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse res) else res;
                            var sub = inheritsOf(r, fs, fres, depth + 1);
                            if (tr_seen and sub & Inh.text != 0) sub |= Inh.pen;
                            need |= sub & ~set;
                        },
                        else => {},
                    }
                },
                else => {},
            }
        }
        return need;
    }

    /// Dibuja el contenido de un grupo en `pix` (transparente, o con el fondo ya puesto).
    fn groupInto(c: *Ctx, pix: *Pixmap, s: *const Stream, m: Matrix, bbox: Rect, res: Dict, content_opt: ?[]const u8, ko: ?*knockout.Ko) !void {
        const r = c.r;
        const prev_splat = r.splat_dst;
        if (content_opt == null and ko == null) r.setSplatDst(pix);
        defer if (content_opt == null and ko == null) r.setSplatDst(prev_splat);
        const sub = try r.gpa.create(Ctx);
        defer r.gpa.destroy(sub);
        sub.* = Ctx.init(r, pix, res, m);
        defer sub.finish();
        sub.gs = c.childState();
        sub.ko = ko;
        c.resetGroupState(sub);
        sub.gs.ctm = m;
        sub.gs.clip_box = pix.r;
        sub.t3_depth = c.t3_depth;
        sub.center_mode = c.center_mode;
        sub.clip_center = c.clip_center;
        try sub.clipRect(bbox);
        if (content_opt) |content| {
            try sub.runCached(content);
        } else {
            _ = try r.runStreamedMin(sub, .{ .stream = s }, 0);
        }
        try sub.onionEnd();
    }

    /// Grupo no aislado cuyo contenido se funde con lo de debajo: se dibuja sobre una copia del
    /// fondo. Si el grupo se compone en modo Normal con peso k (ca, recorte y máscara), quitar
    /// la contribución del fondo (11.4.8) y componer se reduce, en premultiplicado, a
    ///     k·Pn + (1−k)·P0
    /// con P0 el fondo y Pn el lienzo del grupo; en los demás modos hacen falta el color sin
    /// fondo y el alfa propio del grupo, que se saca dibujándolo otra vez aislado (el alfa no
    /// depende de los modos de mezcla).
    noinline fn drawGroupBackdrop(c: *Ctx, s: *const Stream, m: Matrix, bbox: Rect, res: Dict, content_opt: ?[]const u8, is_ko: bool) !void {
        const r = c.r;
        // (solo alfa: sin fondo, que no cambia el alfa propio del grupo)
        var ko = knockout.Ko{};
        defer ko.deinit(r.gpa);
        const pko: ?*knockout.Ko = if (is_ko) &ko else null;
        const dev = IRect.fromRect(m.transformRect(bbox)).intersect(c.gs.clip_box).intersect(c.dst.r);
        if (dev.isEmpty()) return;
        if (r.alpha_only) {
            if (r.group_pix_left == 0 or r.group_px_budget == 0) return;
            r.group_pix_left -= 1;
            r.group_px_budget -|= @max(dev.area(), 1024);
            var gp = try r.borrowGroupPix(dev);
            defer r.returnGroupPix(&gp.pix, gp.slot);
            try c.groupInto(&gp.pix, s, m, bbox, res, content_opt, pko);
            c.compositeTexture(&gp.pix, Matrix{}, dev, c.gs.ca);
            return;
        }
        // Grupo no aislado con Normal, ca=1, sin máscara suave, sin knockout y sin recorte parcial:
        // k = 1 en toda la caja (1·Pn + 0·P0 = Pn), así que dibujar directamente sobre `c.dst`
        // (que ya es el fondo P0) da el mismo resultado sin copiar ni recorrer el lienzo.
        const no_partial_clip = c.gs.clip == null and c.gs.clip_pend == null and c.gs.cvx == null and
            (c.gs.clip_rect == null or c.clipRectCovers(dev));
        if (c.gs.blend == .normal and c.gs.ca >= 1.0 and !c.hasSmask() and !is_ko and c.ko == null and
            no_partial_clip and !r.shape_only and c.dst.fdata == null and r.rec == null and
            r.defer_dst == null and r.ss == 1)
        {
            try c.preDirect();
            c.recBad();
            c.dst.markFBad();
            const sub = try r.gpa.create(Ctx);
            defer r.gpa.destroy(sub);
            sub.* = Ctx.init(r, c.dst, res, m);
            defer sub.finish();
            sub.gs = c.childState();
            c.resetGroupState(sub);
            sub.gs.ctm = m;
            sub.gs.clip_box = dev;
            sub.t3_depth = c.t3_depth;
            sub.center_mode = c.center_mode;
            sub.clip_center = c.clip_center;
            try sub.clipRect(bbox);
            if (content_opt) |content| {
                try sub.runCached(content);
            } else {
                _ = try r.runStreamedMin(sub, .{ .stream = s }, 0);
            }
            try sub.onionEnd();
            return;
        }
        if (r.group_pix_left == 0 or r.group_px_budget == 0) return;
        r.group_pix_left -= 1;
        r.group_px_budget -|= @max(dev.area(), 1024);
        // se lee el lienzo: nada puede quedar aplazado
        try c.preDirect();
        c.recBad();
        c.dst.markFBad();
        const x0: usize = @intCast((dev.x0 - c.dst.r.x0) * 4);
        const wb = dev.w() * 4;
        var bp = try r.borrowBackdropPix(dev);
        defer r.returnBackdropPix(&bp.pix, bp.slot);
        if (dev.area() >= (1 << 16) and dev.h() >= 64 and parallel.threadCount() > 1) {
            const BH: usize = 64;
            const CJob = struct {
                bp: *Pixmap,
                dst: *const Pixmap,
                dev: IRect,
                x0: usize,
                wb: usize,
                fn run(j: *const @This(), bi: usize) void {
                    const ya = bi * BH;
                    const yb = @min(j.dev.h(), ya + BH);
                    for (ya..yb) |yi| {
                        const yy = j.dev.y0 + @as(i32, @intCast(yi));
                        @memcpy(j.bp.data[yi * j.wb ..][0..j.wb], j.dst.row(yy)[j.x0..][0..j.wb]);
                    }
                }
            };
            const cjob = CJob{ .bp = &bp.pix, .dst = c.dst, .dev = dev, .x0 = x0, .wb = wb };
            parallel.forEach((dev.h() + BH - 1) / BH, &cjob, CJob.run);
        } else {
            var y = dev.y0;
            while (y < dev.y1) : (y += 1) @memcpy(bp.pix.row(y), c.dst.row(y)[x0..][0..wb]);
        }
        @memset(bp.slot.dirty[0..dev.h()], 0);
        bp.pix.dirty = bp.slot.dirty[0..dev.h()];
        {
            // el lienzo de debajo no cambia hasta componer el grupo: es el fondo inicial
            ko.back = c.dst;
            defer ko.back = null;
            try c.groupInto(&bp.pix, s, m, bbox, res, content_opt, pko);
        }
        if (c.gs.blend == .normal) {
            const cl_mask: ?*const Mask = switch (try c.clipMaskFor(dev)) {
                .none => return,
                .full => null,
                .mask => |mk| mk,
            };
            const cr_active = if (c.clipRectCovers(dev)) null else c.gs.clip_rect;
            const Job = struct {
                c: *Ctx,
                pix: *const Pixmap,
                clip_mask: ?*const canvas.Mask,
                clip_rect: ?Rect,
                clip_rect_center: bool,
                smask: ?*const canvas.Mask,
                x0: usize,
                fn run(j: *const @This(), yi: usize) void {
                    if (j.pix.dirty) |d| if (d[yi] == 0) return;
                    const yy = j.pix.r.y0 + @as(i32, @intCast(yi));
                    const w = j.pix.r.w();
                    const src = j.pix.data[yi * w * 4 ..][0 .. w * 4];
                    const dst = j.c.dst.row(yy)[j.x0..][0..src.len];
                    const n = src.len / 4;
                    // Camino rápido entero SIMD para modo Normal sin recorte por centro ni fdata
                    if (j.c.dst.fdata == null and !j.clip_rect_center) {
                        var eff_alpha: f64 = j.c.gs.ca;
                        if (j.clip_rect) |cr| {
                            if (!std.math.isFinite(cr.x0) or !std.math.isFinite(cr.y0) or !std.math.isFinite(cr.x1) or !std.math.isFinite(cr.y1)) return;
                            const fy: f64 = @floatFromInt(yy);
                            const cy_f = std.math.clamp(@min(fy + 1.0, cr.y1) - @max(fy, cr.y0), 0.0, 1.0);
                            if (!(cy_f > 0.0)) return;
                            eff_alpha *= cy_f;
                        }
                        const alpha_u: u32 = @intFromFloat(std.math.clamp(eff_alpha * 255.0 + 0.5, 0.0, 255.0));
                        if (alpha_u == 0) return;
                        const V4 = @Vector(4, u32);
                        var i: usize = 0;
                        while (i < n) : (i += 64) {
                            const k: usize = @min(64, n - i);
                            const dchunk = dst[i * 4 ..][0 .. k * 4];
                            const schunk = src[i * 4 ..][0 .. k * 4];
                            if (std.mem.eql(u8, dchunk, schunk)) continue;
                            if (alpha_u == 255 and j.clip_mask == null and j.clip_rect == null and j.smask == null) {
                                @memcpy(dchunk, schunk);
                                continue;
                            }
                            const base_x = j.pix.r.x0 + @as(i32, @intCast(i));
                            for (0..k) |q| {
                                const off = q * 4;
                                const sp = schunk[off..][0..4];
                                const dp = dchunk[off..][0..4];
                                if (@as(u32, @bitCast(sp.*)) == @as(u32, @bitCast(dp.*))) continue;
                                const px = base_x + @as(i32, @intCast(q));
                                var cov_u: u32 = alpha_u;
                                if (j.clip_rect) |cr| {
                                    const fx: f64 = @floatFromInt(px);
                                    const cx_u: u32 = @intFromFloat(std.math.clamp((@min(fx + 1.0, cr.x1) - @max(fx, cr.x0)) * 255.0 + 0.5, 0.0, 255.0));
                                    if (cx_u == 0) continue;
                                    if (cx_u < 255) {
                                        const t = cov_u * cx_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (j.clip_mask) |cm| {
                                    const cm_u: u32 = cm.at(px, yy);
                                    if (cm_u == 0) continue;
                                    if (cm_u < 255) {
                                        const t = cov_u * cm_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (j.smask) |sm| {
                                    const sm_u: u32 = sm.at(px, yy);
                                    if (sm_u == 0) continue;
                                    if (sm_u < 255) {
                                        const t = cov_u * sm_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (cov_u == 0) continue;
                                if (cov_u >= 255) {
                                    dp.* = sp.*;
                                } else {
                                    const inv_c: u32 = 255 - cov_u;
                                    const sv: V4 = @as(@Vector(4, u8), sp.*);
                                    const dv: V4 = @as(@Vector(4, u8), dp.*);
                                    const bl = dv * @as(V4, @splat(inv_c)) + sv * @as(V4, @splat(cov_u)) + @as(V4, @splat(128));
                                    dp.* = @as(@Vector(4, u8), @intCast((bl + (bl >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8))));
                                }
                            }
                        }
                        return;
                    }
                    var cov: [256]f32 = undefined;
                    var i: usize = 0;
                    while (i < n) : (i += 256) {
                        const k: usize = @min(256, n - i); // (con tipo: @min lo estrecharía a u9)
                        const dchunk = dst[i * 4 ..][0 .. k * 4];
                        const schunk = src[i * 4 ..][0 .. k * 4];
                        if (std.mem.eql(u8, dchunk, schunk)) continue;
                        const x = j.pix.r.x0 + @as(i32, @intCast(i));
                        @memset(cov[0..k], @floatCast(j.c.gs.ca));
                        if (j.clip_mask) |cl| cl.apply(yy, x, cov[0..k]);
                        if (j.clip_rect) |cr| canvas.applyRectClip(cr, j.clip_rect_center, yy, x, cov[0..k]);
                        if (j.smask) |sm| sm.apply(yy, x, cov[0..k]);
                        canvas.lerpPremul(dchunk, schunk, cov[0..k]);
                    }
                }
            };
            const job = Job{ .c = c, .pix = &bp.pix, .clip_mask = cl_mask, .clip_rect = cr_active, .clip_rect_center = c.gs.clip_rect_center, .smask = c.smaskFor(dev), .x0 = x0 };
            if (dev.area() > 8192 and parallel.threadCount() > 1) {
                parallel.forEach(dev.h(), &job, Job.run);
            } else for (0..dev.h()) |yi| Job.run(&job, yi);
            return;
        }
        var ogp = try r.borrowGroupPix(dev);
        defer r.returnGroupPix(&ogp.pix, ogp.slot);
        {
            r.alpha_only = true;
            defer r.alpha_only = false;
            try c.groupInto(&ogp.pix, s, m, bbox, res, content_opt, pko);
        }
        const dw = dev.w();
        const dh = dev.h();
        if (dev.area() >= (1 << 16) and dh >= 64 and parallel.threadCount() > 1) {
            const BH: usize = 64;
            const RJob = struct {
                ogp: *Pixmap,
                bp: *const Pixmap,
                dst: *const Pixmap,
                dev: IRect,
                x0: usize,
                wb: usize,
                dw: usize,
                fn run(j: *const @This(), bi: usize) void {
                    const ya = bi * BH;
                    const yb = @min(j.dev.h(), ya + BH);
                    for (ya..yb) |yi| {
                        if (j.ogp.dirty) |d| if (d[yi] == 0) continue;
                        const yy = j.dev.y0 + @as(i32, @intCast(yi));
                        canvas.removeBackdrop(j.ogp.data[yi * j.dw * 4 ..][0 .. j.dw * 4], j.bp.data[yi * j.dw * 4 ..][0 .. j.dw * 4], j.dst.row(yy)[j.x0..][0..j.wb]);
                    }
                }
            };
            const rjob = RJob{ .ogp = &ogp.pix, .bp = &bp.pix, .dst = c.dst, .dev = dev, .x0 = x0, .wb = wb, .dw = dw };
            parallel.forEach((dh + BH - 1) / BH, &rjob, RJob.run);
        } else {
            for (0..dh) |yi| {
                if (ogp.pix.dirty) |d| if (d[yi] == 0) continue;
                const yy = dev.y0 + @as(i32, @intCast(yi));
                canvas.removeBackdrop(ogp.pix.data[yi * dw * 4 ..][0 .. dw * 4], bp.pix.data[yi * dw * 4 ..][0 .. dw * 4], c.dst.row(yy)[x0..][0..wb]);
            }
        }
        c.compositeTexture(&ogp.pix, Matrix{}, dev, c.gs.ca);
    }

    fn resetGroupState(c: *Ctx, sub: *Ctx) void {
        c.releaseClip(sub.gs.clip);
        c.releaseClipPend(sub.gs.clip_pend);
        c.releaseClip(sub.gs.smask);
        sub.gs.clip = null;
        sub.gs.clip_pend = null;
        sub.gs.clip_rect = null;
        sub.gs.clip_rect_center = false;
        sub.gs.smask = null;
        sub.gs.smask_pend = null;
        sub.gs.ca = 1;
        sub.gs.CA = 1;
        sub.gs.blend = .normal;
    }

    noinline fn buildTexture(c: *Ctx, q: i32, up: i32, bbox: Rect, res: Dict, content: []const u8, is_ko: bool, want_f32: bool) !*Texture {
        const r = c.r;
        var sq = std.math.pow(f64, 2, @as(f64, @floatFromInt(q)) / 4);
        // resolución mínima: el contenido diminuto se dibuja con detalle y luego se reduce
        // con la pirámide, que conserva la tinta media
        const big = @max(bbox.x1 - bbox.x0, bbox.y1 - bbox.y0);
        if (big > 0 and big * sq < MIN_TEX) sq = MIN_TEX / big;
        const wf = @ceil((bbox.x1 - bbox.x0) * sq);
        const hf = @ceil((bbox.y1 - bbox.y0) * sq);
        if (!(wf >= 1 and hf >= 1) or wf * hf > 4096 * 4096) return error.TooBig;
        const w: i32 = @intFromFloat(wf);
        const h: i32 = @intFromFloat(hf);
        const tex_bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        // Contabilizar x2 para cubrir también la pirámide de mipmaps + prefiltered (en point_blend no hay mipmaps).
        const budget_bytes = if (r.point_blend) tex_bytes else tex_bytes *| 2;
        if (r.group_tex_bytes +| budget_bytes > (256 << 20)) return error.TooBig;
        const to_tex = Matrix.translate(-bbox.x0, -bbox.y1).mul(Matrix.scaling(sq, -sq));
        const t = try r.gpa.create(Texture);
        errdefer r.gpa.destroy(t);
        t.* = .{ .pix = try Pixmap.init(r.gpa, .{ .x1 = w, .y1 = h }), .to_tex = to_tex };
        errdefer t.pix.deinit(r.gpa);
        // Copia en f32 para texturas de grupos reutilizables sin knockout: evita acumular errores de
        // redondeo de 8 bits al anidar varios niveles de grupos/mezclas.
        const px_cnt: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
        const f32_budget = if (r.point_blend) tex_bytes *| 4 else tex_bytes *| 6;
        const max_f32_bytes: usize = if (r.point_blend) (768 << 20) else (512 << 20);
        if (want_f32 and !is_ko and px_cnt <= (17 << 20) and r.group_f32_bytes +| f32_budget <= max_f32_bytes) {
            t.pix.attachFloat(r.gpa);
            if (r.point_blend and t.pix.fdata != null and res.get("Font") == null and res.get("Pattern") == null) t.pix.fonly = true;
        }
        const f32_used = if (t.pix.fdata != null) f32_budget else 0;
        // Reservar presupuesto ANTES de ejecutar hijos anidados (evita picos multi-GB en cadenas).
        r.group_tex_bytes +|= budget_bytes;
        errdefer r.group_tex_bytes -|= budget_bytes;
        r.group_f32_bytes +|= f32_used;
        errdefer r.group_f32_bytes -|= f32_used;
        // sobremuestreo de la textura: lo que excede la escala de dispositivo del cubo de la
        // clave (las compartidas de tamaño mínimo valen para cualquier escala menor: el nominal)
        const old_ao = r.alpha_only;
        r.alpha_only = false; // (la textura se guarda: con sus colores)
        defer r.alpha_only = old_ao;
        const old_in_tex = r.point_in_tex;
        r.point_in_tex = true;
        defer r.point_in_tex = old_in_tex;
        const old_os = r.os;
        if (!r.point_blend) {
            r.os = if (q == TEX_MIN_Q) TEX_OS else @max(1, sq / std.math.pow(f64, 2, @as(f64, @floatFromInt(q - up)) / 4));
        }
        defer r.os = old_os;
        var ko = knockout.Ko{};
        defer ko.deinit(r.gpa);
        const sub = try r.gpa.create(Ctx);
        defer r.gpa.destroy(sub);
        sub.* = Ctx.init(r, &t.pix, res, to_tex);
        defer sub.finish();
        if (is_ko) sub.ko = &ko;
        sub.gs = c.childState();
        c.resetGroupState(sub);
        sub.gs.ctm = to_tex;
        sub.gs.clip_box = t.pix.r;
        if (r.point_blend) {
            sub.center_mode = true;
            sub.clip_center = true;
        }
        try sub.runCached(content);
        try sub.onionEnd();
        // Calcular la caja apretada con tinta (alfa > 0) para no componer texeles transparentes.
        {
            const tw: usize = @intCast(w);
            const th: usize = @intCast(h);
            var min_x: usize = tw;
            var max_x: usize = 0;
            var min_y: usize = th;
            var max_y: usize = 0;
            if (t.pix.fdata) |fd| {
                for (0..th) |yi| {
                    const row = fd[yi * tw * 4 ..][0 .. tw * 4];
                    var row_hit = false;
                    for (0..tw) |xi| {
                        if (row[xi * 4 + 3] > 0.0) {
                            if (xi < min_x) min_x = xi;
                            if (xi > max_x) max_x = xi;
                            row_hit = true;
                        }
                    }
                    if (row_hit) {
                        if (yi < min_y) min_y = yi;
                        if (yi > max_y) max_y = yi;
                    }
                }
            } else {
                for (0..th) |yi| {
                    const row = t.pix.data[yi * tw * 4 ..][0 .. tw * 4];
                    var row_hit = false;
                    for (0..tw) |xi| {
                        if (row[xi * 4 + 3] != 0) {
                            if (xi < min_x) min_x = xi;
                            if (xi > max_x) max_x = xi;
                            row_hit = true;
                        }
                    }
                    if (row_hit) {
                        if (yi < min_y) min_y = yi;
                        if (yi > max_y) max_y = yi;
                    }
                }
            }
            if (tw == 0 or th == 0 or min_x > max_x or min_y > max_y) {
                t.ink_empty = true;
            } else if (to_tex.invert()) |inv_tex| {
                const ink_r = inv_tex.transformRect(.{
                    .x0 = @floatFromInt(min_x),
                    .y0 = @floatFromInt(min_y),
                    .x1 = @floatFromInt(max_x + 1),
                    .y1 = @floatFromInt(max_y + 1),
                });
                if (std.math.isFinite(ink_r.x0 + ink_r.y0 + ink_r.x1 + ink_r.y1)) {
                    t.ink_user = ink_r;
                }
            }
        }
        return t;
    }

    /// Compone `tex` sobre el destino en la región `dev`. `map` lleva coordenadas de dispositivo
    /// a coordenadas de la textura (relativas a su origen r.x0, r.y0).
    pub fn compositeTexture(c: *Ctx, tex: *const Pixmap, map: Matrix, dev: IRect, alpha: f64) void {
        c.compositeTextureOpt(tex, map, dev, alpha, 1);
    }

    fn compositeTextureOpt(c: *Ctx, tex: *const Pixmap, map: Matrix, dev: IRect, alpha: f64, ss_n: u8) void {
        const cl_mask: ?*const canvas.Mask = switch (c.clipMaskFor(dev) catch .full) {
            .none => return,
            .full => null,
            .mask => |mk| mk,
        };
        const cr_active = if (c.clipRectCovers(dev)) null else c.gs.clip_rect;
        const Job = struct {
            c: *Ctx,
            tex: *const Pixmap,
            map: Matrix,
            dev: IRect,
            alpha: f32,
            exact: bool,
            /// remuestreo bicúbico (texturas que se componen casi a su escala, ver abajo)
            cubic: bool,
            /// sobremuestreo en espacio de dispositivo (1, 2 o 4 muestras por eje)
            ss_n: u8,
            clip_mask: ?*const canvas.Mask,
            clip_rect: ?Rect,
            clip_rect_center: bool,
            smask: ?*const canvas.Mask,
            fn rowJob(j: *const @This(), yi: usize) void {
                const y = j.dev.y0 + @as(i32, @intCast(yi));
                if (j.exact) {
                    const ty = y - j.tex.r.y0;
                    if (ty < 0 or ty >= j.tex.r.h()) return;
                    if (j.tex.dirty) |d| {
                        if (d[@intCast(ty)] == 0) return;
                    }
                    // Camino rápido entero para composición directa 1:1 en modo Normal (con o sin opacidad/máscaras)
                    if (j.tex.fdata == null and j.c.dst.fdata == null and j.c.gs.blend == .normal) {
                        const x0 = @max(j.dev.x0, j.tex.r.x0);
                        const x1 = @min(j.dev.x1, j.tex.r.x1);
                        if (x1 <= x0) return;
                        const n: usize = @intCast(x1 - x0);
                        const tx0: usize = @intCast(x0 - j.tex.r.x0);
                        const dx0: usize = @intCast(x0 - j.c.dst.r.x0);
                        const srow = j.tex.data[(@as(usize, @intCast(ty)) * j.tex.r.w() + tx0) * 4 ..][0 .. n * 4];
                        const drow = j.c.dst.row(y)[dx0 * 4 ..][0 .. n * 4];
                        const V4 = @Vector(4, u32);
                        if (j.alpha >= 1.0 and j.clip_mask == null and j.clip_rect == null and j.smask == null) {
                            var i: usize = 0;
                            while (i + 16 <= n) : (i += 16) {
                                const v8: @Vector(8, u64) = @bitCast(srow[i * 4 ..][0..64].*);
                                if (@reduce(.Or, v8) == 0) continue;
                                for (0..16) |k| {
                                    const off = (i + k) * 4;
                                    const sp = srow[off..][0..4];
                                    const pa = sp[3];
                                    if (pa == 0) continue;
                                    const dp = drow[off..][0..4];
                                    if (pa == 255) {
                                        dp.* = sp.*;
                                    } else {
                                        const pv: V4 = @as(@Vector(4, u8), sp.*);
                                        const inv_a: u32 = 255 - pa;
                                        const dv: V4 = @as(@Vector(4, u8), dp.*);
                                        const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                        const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                        dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                                    }
                                }
                            }
                            while (i < n) : (i += 1) {
                                const off = i * 4;
                                const sp = srow[off..][0..4];
                                const pa = sp[3];
                                if (pa == 0) continue;
                                const dp = drow[off..][0..4];
                                if (pa == 255) {
                                    dp.* = sp.*;
                                } else {
                                    const pv: V4 = @as(@Vector(4, u8), sp.*);
                                    const inv_a: u32 = 255 - pa;
                                    const dv: V4 = @as(@Vector(4, u8), dp.*);
                                    const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                    const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                    dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                                }
                            }
                            return;
                        } else if (!j.clip_rect_center) {
                            var eff_alpha: f32 = j.alpha;
                            var eff_x0 = x0;
                            var eff_x1 = x1;
                            var ix0_in = x0;
                            var ix1_in = x1;
                            if (j.clip_rect) |cr| {
                                if (!std.math.isFinite(cr.x0) or !std.math.isFinite(cr.y0) or !std.math.isFinite(cr.x1) or !std.math.isFinite(cr.y1)) return;
                                const fy: f64 = @floatFromInt(y);
                                const cy_f = std.math.clamp(@min(fy + 1.0, cr.y1) - @max(fy, cr.y0), 0.0, 1.0);
                                if (!(cy_f > 0.0)) return;
                                eff_alpha *= @floatCast(cy_f);
                                const cx0_i: i32 = @intFromFloat(std.math.clamp(@floor(cr.x0), @as(f64, @floatFromInt(x0)), @as(f64, @floatFromInt(x1))));
                                const cx1_i: i32 = @intFromFloat(std.math.clamp(@ceil(cr.x1), @as(f64, @floatFromInt(x0)), @as(f64, @floatFromInt(x1))));
                                eff_x0 = @max(x0, cx0_i);
                                eff_x1 = @min(x1, cx1_i);
                                if (eff_x1 <= eff_x0) return;
                                ix0_in = @intFromFloat(std.math.clamp(@ceil(cr.x0), @as(f64, @floatFromInt(eff_x0)), @as(f64, @floatFromInt(eff_x1))));
                                ix1_in = @intFromFloat(std.math.clamp(@floor(cr.x1), @as(f64, @floatFromInt(eff_x0)), @as(f64, @floatFromInt(eff_x1))));
                            }
                            const alpha_u: u32 = @intFromFloat(std.math.clamp(eff_alpha * 255.0 + 0.5, 0.0, 255.0));
                            if (alpha_u == 0) return;
                            const s_off: usize = @intCast(eff_x0 - x0);
                            const en: usize = @intCast(eff_x1 - eff_x0);
                            const esrow = srow[s_off * 4 ..][0 .. en * 4];
                            const edrow = drow[s_off * 4 ..][0 .. en * 4];
                            const has_cr_edge = j.clip_rect != null and (ix0_in > eff_x0 or ix1_in < eff_x1);
                            var i: usize = 0;
                            while (i + 16 <= en) : (i += 16) {
                                const v8: @Vector(8, u64) = @bitCast(esrow[i * 4 ..][0..64].*);
                                if (@reduce(.Or, v8) == 0) continue;
                                for (0..16) |k| {
                                    const idx = i + k;
                                    const off = idx * 4;
                                    const sp = esrow[off..][0..4];
                                    if (sp[3] == 0) continue;
                                    const px = eff_x0 + @as(i32, @intCast(idx));
                                    var cov_u: u32 = alpha_u;
                                    if (has_cr_edge and (px < ix0_in or px >= ix1_in)) {
                                        const cr = j.clip_rect.?;
                                        const fx: f64 = @floatFromInt(px);
                                        const cx_u: u32 = @intFromFloat(std.math.clamp((@min(fx + 1.0, cr.x1) - @max(fx, cr.x0)) * 255.0 + 0.5, 0.0, 255.0));
                                        if (cx_u == 0) continue;
                                        if (cx_u < 255) {
                                            const t = cov_u * cx_u + 128;
                                            cov_u = (t + (t >> 8)) >> 8;
                                        }
                                    }
                                    if (j.clip_mask) |cm| {
                                        const cm_u: u32 = cm.at(px, y);
                                        if (cm_u == 0) continue;
                                        if (cm_u < 255) {
                                            const t = cov_u * cm_u + 128;
                                            cov_u = (t + (t >> 8)) >> 8;
                                        }
                                    }
                                    if (j.smask) |sm| {
                                        const sm_u: u32 = sm.at(px, y);
                                        if (sm_u == 0) continue;
                                        if (sm_u < 255) {
                                            const t = cov_u * sm_u + 128;
                                            cov_u = (t + (t >> 8)) >> 8;
                                        }
                                    }
                                    if (cov_u == 0) continue;
                                    var pv: V4 = @as(@Vector(4, u8), sp.*);
                                    if (cov_u < 255) {
                                        const ts = pv * @as(V4, @splat(cov_u)) + @as(V4, @splat(128));
                                        pv = (ts + (ts >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                    }
                                    const pa = pv[3];
                                    if (pa == 0) continue;
                                    const dp = edrow[off..][0..4];
                                    if (pa >= 255) {
                                        dp.* = @as(@Vector(4, u8), @intCast(pv));
                                    } else {
                                        const inv_a: u32 = 255 - pa;
                                        const dv: V4 = @as(@Vector(4, u8), dp.*);
                                        const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                        const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                        dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                                    }
                                }
                            }
                            while (i < en) : (i += 1) {
                                const off = i * 4;
                                const sp = esrow[off..][0..4];
                                if (sp[3] == 0) continue;
                                const px = eff_x0 + @as(i32, @intCast(i));
                                var cov_u: u32 = alpha_u;
                                if (has_cr_edge and (px < ix0_in or px >= ix1_in)) {
                                    const cr = j.clip_rect.?;
                                    const fx: f64 = @floatFromInt(px);
                                    const cx_u: u32 = @intFromFloat(std.math.clamp((@min(fx + 1.0, cr.x1) - @max(fx, cr.x0)) * 255.0 + 0.5, 0.0, 255.0));
                                    if (cx_u == 0) continue;
                                    if (cx_u < 255) {
                                        const t = cov_u * cx_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (j.clip_mask) |cm| {
                                    const cm_u: u32 = cm.at(px, y);
                                    if (cm_u == 0) continue;
                                    if (cm_u < 255) {
                                        const t = cov_u * cm_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (j.smask) |sm| {
                                    const sm_u: u32 = sm.at(px, y);
                                    if (sm_u == 0) continue;
                                    if (sm_u < 255) {
                                        const t = cov_u * sm_u + 128;
                                        cov_u = (t + (t >> 8)) >> 8;
                                    }
                                }
                                if (cov_u == 0) continue;
                                var pv: V4 = @as(@Vector(4, u8), sp.*);
                                if (cov_u < 255) {
                                    const ts = pv * @as(V4, @splat(cov_u)) + @as(V4, @splat(128));
                                    pv = (ts + (ts >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                }
                                const pa = pv[3];
                                if (pa == 0) continue;
                                const dp = edrow[off..][0..4];
                                if (pa >= 255) {
                                    dp.* = @as(@Vector(4, u8), @intCast(pv));
                                } else {
                                    const inv_a: u32 = 255 - pa;
                                    const dv: V4 = @as(@Vector(4, u8), dp.*);
                                    const bg = dv * @as(V4, @splat(inv_a)) + @as(V4, @splat(128));
                                    const bg8 = (bg + (bg >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
                                    dp.* = @as(@Vector(4, u8), @intCast(@min(pv + bg8, @as(V4, @splat(255)))));
                                }
                            }
                            return;
                        }
                    }
                }
                const CH = 256;
                var pl: [4][CH]f32 align(32) = undefined;
                var cov: [CH]f32 align(32) = undefined;
                var x = j.dev.x0;
                var xend = j.dev.x1;
                if (!j.exact) {
                    // solo el tramo de la fila cuyas muestras tocan la textura (lo demás es
                    // transparente y no cambia el destino en ningún modo)
                    const sp = j.texSpan(y) orelse return;
                    x = @max(x, sp[0]);
                    xend = @min(xend, sp[1]);
                }
                while (x < xend) {
                    const n: usize = @intCast(@min(CH, xend - x));
                    if (j.sample(y, x, n, &pl)) {
                        @memset(cov[0..n], j.alpha);
                        if (j.clip_mask) |k| k.apply(y, x, cov[0..n]);
                        if (j.clip_rect) |cr| canvas.applyRectClip(cr, j.clip_rect_center, y, x, cov[0..n]);
                        if (j.smask) |k| k.apply(y, x, cov[0..n]);
                        const off: usize = @intCast((x - j.c.dst.r.x0) * 4);
                        const drow = j.c.dst.row(y)[off .. off + n * 4];
                        if (j.c.dst.fdata) |dfd| {
                            if (!j.c.dst.fbad) {
                                const foff = @as(usize, @intCast(y - j.c.dst.r.y0)) * j.c.dst.r.w() * 4 + off;
                                if (j.c.dst.fonly) {
                                    canvas.compositePremulFOnly(dfd[foff .. foff + n * 4], pl[0][0..n], pl[1][0..n], pl[2][0..n], pl[3][0..n], cov[0..n], j.c.gs.blend);
                                } else {
                                    canvas.compositePremulF(drow, dfd[foff .. foff + n * 4], pl[0][0..n], pl[1][0..n], pl[2][0..n], pl[3][0..n], cov[0..n], j.c.gs.blend);
                                }
                            } else {
                                canvas.compositePremul(drow, pl[0][0..n], pl[1][0..n], pl[2][0..n], pl[3][0..n], cov[0..n], j.c.gs.blend);
                            }
                        } else {
                            canvas.compositePremul(drow, pl[0][0..n], pl[1][0..n], pl[2][0..n], pl[3][0..n], cov[0..n], j.c.gs.blend);
                        }
                    }
                    x += @intCast(n);
                }
            }

            /// Píxeles [x0, x1) de la fila `y` cuyas muestras pueden caer en la textura.
            fn texSpan(j: *const @This(), y: i32) ?[2]i32 {
                const m = j.map;
                const py = @as(f64, @floatFromInt(y)) + 0.5;
                // margen: el radio del filtro y lo que se mueve la muestra en un píxel
                const r_mg: f64 = if (j.cubic) 2 else 1;
                const mg_x = r_mg + @abs(m.a) + @abs(m.c);
                const mg_y = r_mg + @abs(m.b) + @abs(m.d);
                var lo: f64 = @floatFromInt(j.dev.x0);
                var hi: f64 = @floatFromInt(j.dev.x1);
                const lims = [2][4]f64{
                    .{ m.a, m.c * py + m.e, -mg_x, @as(f64, @floatFromInt(j.tex.r.w())) + mg_x },
                    .{ m.b, m.d * py + m.f, -mg_y, @as(f64, @floatFromInt(j.tex.r.h())) + mg_y },
                };
                for (lims) |l| {
                    // l[1] + l[0]*(x + 0.5) dentro de (l[2], l[3])
                    const k = l[0];
                    const b0 = l[1] + 0.5 * k;
                    if (k == 0) {
                        if (!(b0 > l[2] and b0 < l[3])) return null;
                        continue;
                    }
                    const t1 = (l[2] - b0) / k;
                    const t2 = (l[3] - b0) / k;
                    lo = @max(lo, @min(t1, t2));
                    hi = @min(hi, @max(t1, t2));
                }
                if (!(hi > lo)) return null;
                const x0: i32 = @intFromFloat(@floor(lo));
                const x1: i32 = @intFromFloat(@ceil(hi));
                if (x1 <= x0) return null;
                return .{ x0, x1 };
            }

            /// Muestras premultiplicadas (0..1) en planos de la fila `y` desde `x`; falso si
            /// todas son transparentes.
            fn sample(j: *const @This(), y: i32, x: i32, n: usize, pl: *[4][256]f32) bool {
                const LF = @Vector(8, f32);
                const t = j.tex;
                if (j.exact) {
                    // misma rejilla: lectura directa
                    const ty = y - t.r.y0;
                    const tx0 = x - t.r.x0;
                    if (t.fdata) |tfd| if (!t.fbad) {
                        if (ty >= 0 and ty < t.r.h() and tx0 >= 0 and tx0 + @as(i32, @intCast(n)) <= t.r.w()) {
                            const row = tfd[(@as(usize, @intCast(ty)) * t.r.w() + @as(usize, @intCast(tx0))) * 4 ..][0 .. n * 4];
                            const inv255_v: @Vector(4, f32) = @splat(1.0 / 255.0);
                            var i: usize = 0;
                            var mx: LF = @splat(0);
                            while (i + 8 <= n) : (i += 8) {
                                var px: [8]@Vector(4, f32) = undefined;
                                inline for (0..8) |l| px[l] = @as(@Vector(4, f32), row[(i + l) * 4 ..][0..4].*) * inv255_v;
                                const pv = planes8(px);
                                inline for (0..4) |q| pl[q][i..][0..8].* = pv[q];
                                mx = @max(mx, pv[3]);
                            }
                            var any = @reduce(.Max, mx) > 0;
                            while (i < n) : (i += 1) {
                                const px = row[i * 4 ..][0..4];
                                inline for (0..4) |q| pl[q][i] = px[q] * (1.0 / 255.0);
                                if (px[3] > 0) any = true;
                            }
                            return any;
                        }
                        var any = false;
                        for (0..n) |i| {
                            const tx = tx0 + @as(i32, @intCast(i));
                            if (ty < 0 or ty >= t.r.h() or tx < 0 or tx >= t.r.w()) {
                                inline for (0..4) |q| pl[q][i] = 0;
                                continue;
                            }
                            const px = tfd[(@as(usize, @intCast(ty)) * t.r.w() + @as(usize, @intCast(tx))) * 4 ..][0..4];
                            inline for (0..4) |q| pl[q][i] = px[q] * (1.0 / 255.0);
                            if (px[3] > 0) any = true;
                        }
                        return any;
                    };
                    if (ty >= 0 and ty < t.r.h() and tx0 >= 0 and tx0 + @as(i32, @intCast(n)) <= t.r.w()) {
                        const row = t.data[(@as(usize, @intCast(ty)) * t.r.w() + @as(usize, @intCast(tx0))) * 4 ..][0 .. n * 4];
                        // Salto rápido SIMD de tramos completamente transparentes (64 bytes = 16 píxeles)
                        var z_any: u64 = 0;
                        var zi: usize = 0;
                        while (zi + 64 <= row.len) : (zi += 64) {
                            const v: @Vector(8, u64) = @bitCast(row[zi..][0..64].*);
                            const o = @reduce(.Or, v);
                            if (o != 0) {
                                z_any = o;
                                break;
                            }
                        }
                        if (z_any == 0) {
                            while (zi + 8 <= row.len) : (zi += 8) {
                                const w8 = std.mem.readInt(u64, row[zi..][0..8], .little);
                                if (w8 != 0) {
                                    z_any = w8;
                                    break;
                                }
                            }
                            if (z_any == 0) {
                                while (zi < row.len) : (zi += 1) z_any |= row[zi];
                            }
                            if (z_any == 0) return false;
                        }
                        var i: usize = 0;
                        var mx: LF = @splat(0);
                        while (i + 8 <= n) : (i += 8) {
                            // píxel a píxel y luego a planos (ver planes8)
                            var px: [8]@Vector(4, f32) = undefined;
                            inline for (0..8) |l| px[l] = @as(@Vector(4, f32), @floatFromInt(@as(@Vector(4, u8), row[(i + l) * 4 ..][0..4].*))) * @as(@Vector(4, f32), @splat(1.0 / 255.0));
                            const pv = planes8(px);
                            inline for (0..4) |q| pl[q][i..][0..8].* = pv[q];
                            mx = @max(mx, pv[3]);
                        }
                        var any = @reduce(.Max, mx) > 0;
                        while (i < n) : (i += 1) {
                            inline for (0..4) |q| pl[q][i] = @as(f32, @floatFromInt(row[i * 4 + q])) * (1.0 / 255.0);
                            if (row[i * 4 + 3] > 0) any = true;
                        }
                        return any;
                    }
                    var any = false;
                    for (0..n) |i| {
                        const tx = tx0 + @as(i32, @intCast(i));
                        if (ty < 0 or ty >= t.r.h() or tx < 0 or tx >= t.r.w()) {
                            inline for (0..4) |q| pl[q][i] = 0;
                            continue;
                        }
                        const px = t.data[(@as(usize, @intCast(ty)) * t.r.w() + @as(usize, @intCast(tx))) * 4 ..][0..4];
                        inline for (0..4) |q| pl[q][i] = @as(f32, @floatFromInt(px[q])) * (1.0 / 255.0);
                        if (px[3] > 0) any = true;
                    }
                    return any;
                }
                var anyv: LF = @splat(0);
                const py = @as(f64, @floatFromInt(y)) + 0.5;
                // Salto rápido SIMD de tramos completamente transparentes en texturas alineadas a ejes (solo u8 sin SS)
                if (j.ss_n == 1 and (t.fdata == null or t.fbad) and j.map.b == 0 and j.map.c == 0 and t.r.w() > 0 and t.r.h() > 0) {
                    const pad: f64 = if (j.cubic) 2.5 else 1.5;
                    const fy = j.map.d * py + j.map.f;
                    const fx0 = j.map.a * (@as(f64, @floatFromInt(x)) + 0.5) + j.map.e;
                    const fx1 = j.map.a * (@as(f64, @floatFromInt(x + @as(i32, @intCast(n)) - 1)) + 0.5) + j.map.e;
                    if (std.math.isFinite(fy) and std.math.isFinite(fx0) and std.math.isFinite(fx1)) {
                        const ylo_f = @floor(fy - pad);
                        const yhi_f = @ceil(fy + pad);
                        const tw_i: i32 = @intCast(t.r.w());
                        const th_i: i32 = @intCast(t.r.h());
                        const ty0: i32 = @max(0, @as(i32, @intFromFloat(std.math.clamp(ylo_f, -1e7, 1e7))));
                        const ty1: i32 = @min(th_i, @as(i32, @intFromFloat(std.math.clamp(yhi_f, -1e7, 1e7))) + 1);
                        if (ty1 <= ty0) return false;
                        const tx0: i32 = @max(0, @as(i32, @intFromFloat(std.math.clamp(@floor(@min(fx0, fx1) - pad), -1e7, 1e7))));
                        const tx1: i32 = @min(tw_i, @as(i32, @intFromFloat(std.math.clamp(@ceil(@max(fx0, fx1) + pad), -1e7, 1e7))) + 1);
                        if (tx1 <= tx0) return false;
                        const tw: usize = t.r.w();
                        const xlen: usize = @as(usize, @intCast(tx1 - tx0)) * 4;
                        var non_zero: u64 = 0;
                        var ty = ty0;
                        outer_chk: while (ty < ty1) : (ty += 1) {
                            const row = t.data[(@as(usize, @intCast(ty)) * tw + @as(usize, @intCast(tx0))) * 4 ..][0..xlen];
                            var zi: usize = 0;
                            while (zi + 64 <= row.len) : (zi += 64) {
                                const v8: @Vector(8, u64) = @bitCast(row[zi..][0..64].*);
                                const o = @reduce(.Or, v8);
                                if (o != 0) {
                                    non_zero = o;
                                    break :outer_chk;
                                }
                            }
                            while (zi + 8 <= row.len) : (zi += 8) {
                                const w8 = std.mem.readInt(u64, row[zi..][0..8], .little);
                                if (w8 != 0) {
                                    non_zero = w8;
                                    break :outer_chk;
                                }
                            }
                            while (zi < row.len) : (zi += 1) {
                                if (row[zi] != 0) {
                                    non_zero = 1;
                                    break :outer_chk;
                                }
                            }
                        }
                        if (non_zero == 0) return false;
                    }
                }
                if (j.ss_n == 0) {
                    const tw_u: usize = t.r.w();
                    const tw_f: f64 = @floatFromInt(tw_u);
                    const th_f: f64 = @floatFromInt(t.r.h());
                    const use_f = t.fdata != null and !t.fbad;
                    const inv255: f32 = 1.0 / 255.0;
                    const ma = j.map.a;
                    const mb = j.map.b;
                    const p0 = j.map.apply(@as(f64, @floatFromInt(x)) + 0.5, py);
                    var ux = p0[0];
                    var vy = p0[1];
                    const n_m1: f64 = @floatFromInt(n -| 1);
                    const ux_end = ux + ma * n_m1;
                    const vy_end = vy + mb * n_m1;
                    // Margen 1e-6: absorbe la deriva de hasta 255 sumas `ux += ma` en f64 y garantiza
                    // matemáticamente que `@intFromFloat` jamás recibe negativo ni alcanza `tw_u`/`th_u`.
                    const eps: f64 = 1e-6;
                    const all_in = n > 0 and tw_f > 2 * eps and th_f > 2 * eps and
                        ux >= eps and ux <= tw_f - eps and vy >= eps and vy <= th_f - eps and
                        ux_end >= eps and ux_end <= tw_f - eps and vy_end >= eps and vy_end <= th_f - eps;
                    var any = false;
                    if (all_in) {
                        if (use_f) {
                            const fdata = t.fdata.?;
                            for (0..n) |i| {
                                const tx: usize = @intFromFloat(ux);
                                const ty: usize = @intFromFloat(vy);
                                const off = (ty * tw_u + tx) * 4;
                                const a_val = fdata[off + 3];
                                if (a_val > 0) {
                                    pl[0][i] = fdata[off] * inv255;
                                    pl[1][i] = fdata[off + 1] * inv255;
                                    pl[2][i] = fdata[off + 2] * inv255;
                                    pl[3][i] = a_val * inv255;
                                    any = true;
                                } else {
                                    pl[0][i] = 0;
                                    pl[1][i] = 0;
                                    pl[2][i] = 0;
                                    pl[3][i] = 0;
                                }
                                ux += ma;
                                vy += mb;
                            }
                        } else {
                            const udata = t.data;
                            for (0..n) |i| {
                                const tx: usize = @intFromFloat(ux);
                                const ty: usize = @intFromFloat(vy);
                                const off = (ty * tw_u + tx) * 4;
                                const a_val = udata[off + 3];
                                if (a_val != 0) {
                                    pl[0][i] = @as(f32, @floatFromInt(udata[off])) * inv255;
                                    pl[1][i] = @as(f32, @floatFromInt(udata[off + 1])) * inv255;
                                    pl[2][i] = @as(f32, @floatFromInt(udata[off + 2])) * inv255;
                                    pl[3][i] = @as(f32, @floatFromInt(a_val)) * inv255;
                                    any = true;
                                } else {
                                    pl[0][i] = 0;
                                    pl[1][i] = 0;
                                    pl[2][i] = 0;
                                    pl[3][i] = 0;
                                }
                                ux += ma;
                                vy += mb;
                            }
                        }
                        return any;
                    }
                    const fdata = if (use_f) t.fdata.? else &[_]f32{};
                    for (0..n) |i| {
                        if (ux >= 0 and ux < tw_f and vy >= 0 and vy < th_f) {
                            const tx: usize = @intFromFloat(ux);
                            const ty: usize = @intFromFloat(vy);
                            const off = (ty * tw_u + tx) * 4;
                            if (use_f) {
                                const a_val = fdata[off + 3];
                                if (a_val > 0) {
                                    pl[0][i] = fdata[off] * inv255;
                                    pl[1][i] = fdata[off + 1] * inv255;
                                    pl[2][i] = fdata[off + 2] * inv255;
                                    pl[3][i] = a_val * inv255;
                                    any = true;
                                } else {
                                    inline for (0..4) |q| pl[q][i] = 0;
                                }
                            } else {
                                const a_val = t.data[off + 3];
                                if (a_val != 0) {
                                    pl[0][i] = @as(f32, @floatFromInt(t.data[off])) * inv255;
                                    pl[1][i] = @as(f32, @floatFromInt(t.data[off + 1])) * inv255;
                                    pl[2][i] = @as(f32, @floatFromInt(t.data[off + 2])) * inv255;
                                    pl[3][i] = @as(f32, @floatFromInt(a_val)) * inv255;
                                    any = true;
                                } else {
                                    inline for (0..4) |q| pl[q][i] = 0;
                                }
                            }
                        } else {
                            inline for (0..4) |q| pl[q][i] = 0;
                        }
                        ux += ma;
                        vy += mb;
                    }
                    return any;
                }
                if (j.ss_n > 1) {
                    const yf: f64 = @floatFromInt(y);
                    const s: usize = j.ss_n;
                    const inv_s: f64 = 1.0 / @as(f64, @floatFromInt(s));
                    const wt: f32 = @floatCast(1.0 / @as(f64, @floatFromInt(s * s)));
                    const wv: LF = @splat(wt);
                    var ib: usize = 0;
                    while (ib < n) {
                        if (ib + 8 <= n) {
                            const x0f: f64 = @floatFromInt(x + @as(i32, @intCast(ib)));
                            var acc = [4]LF{ @splat(0), @splat(0), @splat(0), @splat(0) };
                            var ok_all = true;
                            var sj: usize = 0;
                            while (sj < s and ok_all) : (sj += 1) {
                                const oy = (@as(f64, @floatFromInt(sj)) + 0.5) * inv_s;
                                var si: usize = 0;
                                while (si < s) : (si += 1) {
                                    const ox = (@as(f64, @floatFromInt(si)) + 0.5) * inv_s;
                                    const p0 = j.map.apply(x0f + ox, yf + oy);
                                    if (bilinRow8(t, p0[0], p0[1], j.map.a, j.map.b)) |ch| {
                                        inline for (0..4) |q| acc[q] += ch[q] * wv;
                                    } else {
                                        ok_all = false;
                                        break;
                                    }
                                }
                            }
                            if (ok_all) {
                                inline for (0..4) |q| pl[q][ib..][0..8].* = acc[q];
                                anyv += acc[3];
                                ib += 8;
                                continue;
                            }
                        }
                        const e = @min(n, ib + 8);
                        for (ib..e) |i| {
                            const xf: f64 = @floatFromInt(x + @as(i32, @intCast(i)));
                            var sv: @Vector(4, f32) = @splat(0);
                            for (0..s) |sj| {
                                const oy = (@as(f64, @floatFromInt(sj)) + 0.5) * inv_s;
                                for (0..s) |si| {
                                    const ox = (@as(f64, @floatFromInt(si)) + 0.5) * inv_s;
                                    const p = j.map.apply(xf + ox, yf + oy);
                                    sv += sampleBilinearV(t, p[0], p[1]);
                                }
                            }
                            sv *= @splat(wt);
                            inline for (0..4) |q| pl[q][i] = sv[q];
                            if (sv[3] > 0) anyv[0] = 1;
                        }
                        ib = e;
                    }
                    return @reduce(.Max, anyv) > 0;
                }
                if (j.cubic) {
                    var ic: usize = 0;
                    while (ic < n) {
                        if (ic + 8 <= n) {
                            const p0 = j.map.apply(@as(f64, @floatFromInt(x + @as(i32, @intCast(ic)))) + 0.5, py);
                            if (cubicRow8(t, p0[0], p0[1], j.map.a, j.map.b)) |ch| {
                                inline for (0..4) |q| pl[q][ic..][0..8].* = ch[q];
                                anyv += ch[3];
                                ic += 8;
                                continue;
                            }
                        }
                        const e = @min(n, ic + 8);
                        for (ic..e) |i| {
                            const p = j.map.apply(@as(f64, @floatFromInt(x + @as(i32, @intCast(i)))) + 0.5, py);
                            const sv = sampleCubic(t, p[0], p[1]);
                            inline for (0..4) |q| pl[q][i] = sv[q];
                            if (sv[3] > 0) anyv[0] = 1;
                        }
                        ic = e;
                    }
                    return @reduce(.Max, anyv) > 0;
                }
                var ib: usize = 0;
                while (ib < n) {
                    // de 8 en 8 si las ocho muestras caen dentro de la textura
                    if (ib + 8 <= n) {
                        const p0 = j.map.apply(@as(f64, @floatFromInt(x + @as(i32, @intCast(ib)))) + 0.5, py);
                        if (bilinRow8(t, p0[0], p0[1], j.map.a, j.map.b)) |ch| {
                            inline for (0..4) |q| pl[q][ib..][0..8].* = ch[q];
                            anyv += ch[3];
                            ib += 8;
                            continue;
                        }
                    }
                    // (en el borde: una a una)
                    const e = @min(n, ib + 8);
                    for (ib..e) |i| {
                        const p = j.map.apply(@as(f64, @floatFromInt(x + @as(i32, @intCast(i)))) + 0.5, py);
                        const sv = sampleBilinearV(t, p[0], p[1]);
                        inline for (0..4) |q| pl[q][i] = sv[q];
                        if (sv[3] > 0) anyv[0] = 1;
                    }
                    ib = e;
                }
                return @reduce(.Max, anyv) > 0;
            }
        };
        const region = dev.intersect(c.dst.r).intersect(c.gs.clip_box);
        if (region.isEmpty()) return;
        c.recBad();
        const exact = map.a == 1 and map.b == 0 and map.c == 0 and map.d == 1 and map.e == 0 and map.f == 0;
        // Textura sobremuestreada compuesta en otra (o ampliada): Catmull-Rom en texturas u8;
        // en texturas f32 con pirámide exacta, bilineal sin lóbulos negativos.
        const cubic = !exact and ss_n == 1 and (tex.fdata == null or tex.fbad) and @sqrt(@abs(map.det())) < 1.5;
        const job = Job{ .c = c, .tex = tex, .map = map, .dev = region, .alpha = @floatCast(alpha), .exact = exact, .cubic = cubic, .ss_n = ss_n, .clip_mask = cl_mask, .clip_rect = cr_active, .clip_rect_center = c.gs.clip_rect_center, .smask = c.smaskFor(region) };
        // (desde 8K píxeles ya compensa repartir: los grupos anidados componen muchas texturas medianas)
        if (region.area() > @as(usize, if (cubic) 2048 else 8192) and parallel.threadCount() > 1) {
            const BH: usize = 8;
            const BandJob = struct {
                inner: *const Job,
                h: usize,
                fn run(bj: *const @This(), bi: usize) void {
                    const y0 = bi * BH;
                    const y1 = @min(y0 + BH, bj.h);
                    for (y0..y1) |yi| bj.inner.rowJob(yi);
                }
            };
            const h = region.h();
            const bjob = BandJob{ .inner = &job, .h = h };
            parallel.forEach((h + BH - 1) / BH, &bjob, BandJob.run);
        } else {
            for (0..region.h()) |yi| job.rowJob(yi);
        }
    }

    // ------------------------------------------------------------ máscaras suaves

    /// Máscara suave de `smd` dibujada en `region`, con la matriz `ctm` y los recursos `res`
    /// que había al fijarla.
    fn makeSoftMask(c: *Ctx, smd: Dict, ctm: Matrix, region: IRect, cres: Dict) !*Clip {
        const r = c.r;
        const doc = r.doc;
        const go = doc.resolve(smd.get("G") orelse return error.Bad);
        const gs_ = switch (go) {
            .stream => |s| s,
            else => return error.Bad,
        };
        // Cortar ciclos directos o mutuos de /SMask (/G -> /SMask -> /G) y limitar anidamiento.
        if (r.smask_nactive >= 8) return error.Bad;
        if (gs_.ref.num != 0) {
            for (r.smask_active[0..r.smask_nactive]) |sn| {
                if (sn == gs_.ref.num) return error.Bad;
            }
        }
        r.smask_active[r.smask_nactive] = gs_.ref.num;
        r.smask_nactive += 1;
        defer r.smask_nactive -= 1;
        const lum = !doc.getDictKey(smd, "S").isName("Alpha");
        const pb_band = r.point_blend and !r.point_in_tex;
        const budget_out = r.smasks_left == 0 or (!region.isEmpty() and (r.smask_px_budget == 0 or (pb_band and r.point_blend_work == 0)));
        const d = gs_.dict;
        const res = if (d.get("Resources")) |ro| (doc.resolve(ro).getDict() orelse cres) else cres;
        var bc = [3]f32{ 0, 0, 0 };
        if (lum) {
            if (doc.getDictKey(smd, "BC").getArray()) |a| {
                var v: [color.MAX_COMPS]f64 = [_]f64{0} ** color.MAX_COMPS;
                const nn = @min(a.len, color.MAX_COMPS);
                for (0..nn) |i| v[i] = doc.resolve(a[i]).asNum() orelse 0;
                // espacio del grupo (ISO 32000-1 §11.6.5.2)
                var cs: *const CS = switch (nn) {
                    1 => &color.gray_cs,
                    4 => &color.cmyk_cs,
                    else => &color.rgb_cs,
                };
                if (doc.getDictKey(d, "Group").getDict()) |g| {
                    if (g.get("CS")) |cso| cs = r.loadColorSpace(cso, res);
                }
                const nc = @min(cs.ncomps(), color.MAX_COMPS);
                if (nc > 0 and nn >= nc) {
                    bc = cs.toRGB(v[0..nn]);
                } else if (nn == 1) {
                    bc = color.gray_cs.toRGB(v[0..1]);
                } else if (nc > 0 and nn > 0) {
                    bc = cs.toRGB(v[0..nc]);
                }
            }
        }
        const tr = if (smd.get("TR")) |t| (if (doc.resolve(t).isName("Identity")) null else r.getFunction(t)) else null;
        const outside: u8 = if (lum) maskVal(.{ to8(bc[0]), to8(bc[1]), to8(bc[2]) }, tr) else maskAlpha(0, tr);
        // Si se agota el presupuesto de máscaras suaves (conteo o píxeles), devolver una máscara 0×0
        // uniforme con `outside` antes de reservar `region` (evita OOM y nunca revela contenido tapado).
        if (budget_out) {
            const empty_m = try Mask.init(r.gpa, .{}, outside);
            errdefer empty_m.deinit(r.gpa);
            const k = try r.gpa.create(Clip);
            k.* = .{ .mask = empty_m };
            return k;
        }
        r.smasks_left -= 1;
        if (!region.isEmpty()) {
            if (pb_band) {
                const pb_div: usize = @max(@as(usize, 16), (@as(usize, r.point_ss) * @as(usize, r.point_ss)) / 16);
                r.point_blend_work -|= region.area();
                r.smask_px_budget -|= @max(region.area() / pb_div, 1024);
            } else {
                r.smask_px_budget -|= @max(region.area(), 1024);
            }
        }
        const mask = try Mask.init(r.gpa, region, outside);
        errdefer mask.deinit(r.gpa);
        if (!region.isEmpty()) {
            const m = c.formMatrix(d).mul(ctm);
            const bbox = readRect(doc, d.get("BBox") orelse .null) orelse Rect{ .x0 = -1e9, .y0 = -1e9, .x1 = 1e9, .y1 = 1e9 };
            if (lum and r.depth < 48 and try c.shadingMask(mask, gs_, m, bbox, res, bc, tr)) {
                const k = try r.gpa.create(Clip);
                k.* = .{ .mask = mask };
                return k;
            }
            // Fuera del /BBox del grupo de la máscara el valor es exactamente `outside` (ya
            // escrito por `Mask.init`): solo hace falta rasterizar y convertir `work_reg`.
            const tb = m.transformRect(bbox);
            const work_reg = if (std.math.isFinite(tb.x0 + tb.y0 + tb.x1 + tb.y1))
                region.intersect(IRect.fromRect(tb).outset(1))
            else
                region;
            if (work_reg.isEmpty()) {
                const k = try r.gpa.create(Clip);
                k.* = .{ .mask = mask };
                return k;
            }
            // (el lienzo, solo si hay que dibujar el grupo: la vía del sombreado no lo usa)
            var gp = try r.borrowGroupPix(work_reg);
            defer r.returnGroupPix(&gp.pix, gp.slot);
            if (lum) gp.pix.fill(.{ to8(bc[0]), to8(bc[1]), to8(bc[2]), 255 });
            {
                // La máscara se dibuja en mitad de un relleno (smaskFor): el trazado y las aristas
                // de ese relleno siguen en `r` y no pueden mezclarse con los de la máscara.
                const own_path = r.path;
                const own_edges = r.edges;
                // (y la máscara va siempre con sus colores y opacidades)
                const old_only = .{ r.alpha_only, r.shape_only };
                r.alpha_only = false;
                r.shape_only = false;
                defer {
                    r.alpha_only = old_only[0];
                    r.shape_only = old_only[1];
                }
                r.path = .{};
                r.edges = .{};
                defer {
                    r.path.deinit(r.gpa);
                    r.edges.deinit(r.gpa);
                    r.path = own_path;
                    r.edges = own_edges;
                }
                var ko = knockout.Ko{};
                defer ko.deinit(r.gpa);
                if (lum) ko.bg = .{ @floatFromInt(to8(bc[0])), @floatFromInt(to8(bc[1])), @floatFromInt(to8(bc[2])), 255 };
                var sub = Ctx.init(r, &gp.pix, res, m);
                defer sub.finish();
                if (knockout.isKnockout(doc, gs_.dict)) sub.ko = &ko;
                sub.gs.ctm = m;
                sub.gs.clip_box = work_reg;
                sub.center_mode = c.center_mode;
                sub.clip_center = c.clip_center;
                r.depth += 1;
                defer r.depth -= 1;
                // ISO 32000-1 §11.6.5.2: la máscara suave evalúa su propio grupo independiente;
                // puede volver a dibujar el mismo Form que se está enmascarando sin que sea bucle.
                // Guardamos y restauramos la pila `r.active` completa para no corromperla al volver.
                const old_nactive = r.nactive;
                const saved_active = try r.gpa.alloc(u32, old_nactive);
                defer r.gpa.free(saved_active);
                @memcpy(saved_active, r.active[0..old_nactive]);
                r.nactive = 0;
                defer {
                    @memcpy(r.active[0..old_nactive], saved_active);
                    r.nactive = old_nactive;
                }
                const entered_sm = gs_.ref.num != 0 and r.enter(gs_.ref.num);
                defer if (entered_sm) r.leave();
                if (r.depth < 48) {
                    try sub.clipRect(bbox);
                    if (r.getContentOrStream(gs_)) |sm_content| {
                        try sub.runCached(sm_content);
                    } else {
                        _ = try r.runStreamedMin(&sub, .{ .stream = gs_ }, 0);
                    }
                    try sub.onionEnd();
                }
            }
            const mw = region.w();
            const ww = work_reg.w();
            const wh = work_reg.h();
            const wx0: usize = @intCast(work_reg.x0 - region.x0);
            const wy0: usize = @intCast(work_reg.y0 - region.y0);
            const dirty_rows = gp.pix.dirty;
            const MJob = struct {
                mask: *Mask,
                pix: *const Pixmap,
                dirty_rows: ?[]const u8,
                mw: usize,
                ww: usize,
                wh: usize,
                wx0: usize,
                wy0: usize,
                lum: bool,
                tr: ?*const function.Function,
                fn run(j: *const @This(), bi: usize) void {
                    const BH: usize = 64;
                    const ya = bi * BH;
                    const yb = @min(j.wh, ya + BH);
                    for (ya..yb) |yi| {
                        if (!j.lum and j.tr == null) {
                            if (j.dirty_rows) |dr| if (dr[yi] == 0) continue;
                        }
                        const mrow = j.mask.data[(j.wy0 + yi) * j.mw + j.wx0 ..][0..j.ww];
                        const prow = j.pix.data[yi * j.ww * 4 ..][0 .. j.ww * 4];
                        if (j.tr == null) {
                            if (j.lum) {
                                for (mrow, 0..) |*v, xi| {
                                    const p = prow[xi * 4 ..][0..4];
                                    // 0.30 * R + 0.59 * G + 0.11 * B en punto fijo 16 bits (19661 + 38666 + 7209 = 65536)
                                    v.* = @intCast((@as(u32, p[0]) * 19661 + @as(u32, p[1]) * 38666 + @as(u32, p[2]) * 7209 + 32768) >> 16);
                                }
                            } else {
                                for (mrow, 0..) |*v, xi| v.* = prow[xi * 4 + 3];
                            }
                        } else {
                            const f = j.tr.?;
                            for (mrow, 0..) |*v, xi| {
                                const p = prow[xi * 4 ..][0..4];
                                var val: f32 = if (j.lum)
                                    (0.3 * @as(f32, @floatFromInt(p[0])) + 0.59 * @as(f32, @floatFromInt(p[1])) + 0.11 * @as(f32, @floatFromInt(p[2]))) / 255.0
                                else
                                    @as(f32, @floatFromInt(p[3])) / 255.0;
                                var o = [_]f64{0} ** function.MAX_IO;
                                if (f.m == 1 and f.n >= 1) {
                                    f.eval(&.{val}, &o);
                                    val = @floatCast(o[0]);
                                }
                                v.* = to8(val);
                            }
                        }
                    }
                }
            };
            const mjob = MJob{ .mask = mask, .pix = &gp.pix, .dirty_rows = dirty_rows, .mw = mw, .ww = ww, .wh = wh, .wx0 = wx0, .wy0 = wy0, .lum = lum, .tr = tr };
            const nb_m = (wh + 63) / 64;
            if (ww * wh >= (1 << 16) and nb_m > 1 and parallel.threadCount() > 1) {
                parallel.forEach(nb_m, &mjob, MJob.run);
            } else {
                for (0..nb_m) |bi| mjob.run(bi);
            }
        }
        const k = try r.gpa.create(Clip);
        k.* = .{ .mask = mask };
        return k;
    }

    /// Máscara de luminosidad cuyo grupo solo pinta un sombreado (`[q] /nombre sh [Q]`, el
    /// degradado de fundido de siempre) con matriz sin giro: luminosidad directa del sombreado
    /// sobre el fondo BC, por filas y en paralelo, sin pixmap intermedio. false: no es el caso.
    fn shadingMask(c: *Ctx, mask: *Mask, gs_: *const Stream, m: Matrix, bbox: Rect, res: Dict, bc: [3]f32, tr: ?*const function.Function) !bool {
        const center = c.center_mode;
        if (!center and (@abs(m.b) > 1e-9 or @abs(m.c) > 1e-9)) return false;
        const r = c.r;
        const doc = r.doc;
        const inv = m.invert() orelse return false;
        // gradientes de x e y de la forma por píxel de dispositivo: distancia a los bordes de la caja
        const gx = @sqrt(inv.a * inv.a + inv.c * inv.c);
        const gy = @sqrt(inv.b * inv.b + inv.d * inv.d);
        if (!(gx > 0) or !(gy > 0) or !std.math.isFinite(gx) or !std.math.isFinite(gy)) return false;
        const content = r.getContentOrStream(gs_) orelse return false;
        var lx = syn.Lexer.init(content);
        var t = lx.next();
        if (t == .keyword and std.mem.eql(u8, t.keyword, "q")) t = lx.next();
        const raw_name = switch (t) {
            .name => |n| n,
            else => return false,
        };
        t = lx.next();
        if (!(t == .keyword and std.mem.eql(u8, t.keyword, "sh"))) return false;
        t = lx.next();
        if (t == .keyword and std.mem.eql(u8, t.keyword, "Q")) t = lx.next();
        if (t != .eof) return false;
        const shd = doc.getDictKey(res, "Shading").getDict() orelse return false;
        const name = c.decodeName(raw_name);
        const sho = shd.get(name) orelse return false;
        const sh = r.getShading(sho) orelse return false;
        // Solo sombreados evaluables por fila (tipos 1..3); las mallas (4..7) requieren el grupo general.
        if (sh.kind > 3) return false;
        // (`Mask.init` ya ha rellenado `mask.data` con `outside == maskVal(bc, tr)`)
        // caja de la forma en dispositivo: cobertura exacta por píxel (o puntual en center_mode)
        const db = m.transformRect(bbox);
        if (!std.math.isFinite(db.x0 + db.y0 + db.x1 + db.y1)) return false;
        var reg = mask.r.intersect(IRect.fromRect(db));
        if (sh.bbox) |bb| {
            const sb = m.transformRect(bb);
            if (!std.math.isFinite(sb.x0 + sb.y0 + sb.x1 + sb.y1)) return false;
            reg = reg.intersect(IRect.fromRect(sb));
        }
        if (reg.isEmpty()) return true;
        var inst = try shading.Inst.init(r, sh, m, reg, false);
        defer inst.deinit(r.gpa);
        const Job = struct {
            inst: *const shading.Inst,
            mask: *Mask,
            reg: IRect,
            inv: Matrix,
            bbox: Rect,
            gx: f64,
            gy: f64,
            bc: [3]f32,
            tr: ?*const function.Function,
            center: bool,
            fn run(j: *const @This(), yi: usize) void {
                const y = j.reg.y0 + @as(i32, @intCast(yi));
                const py = @as(f64, @floatFromInt(y)) + 0.5;
                const mw = j.mask.r.w();
                const row_off = @as(usize, @intCast(y - j.mask.r.y0)) * mw;
                var x = j.reg.x0;
                var buf: [256][4]f32 = undefined;
                while (x < j.reg.x1) {
                    const n: usize = @intCast(@min(256, j.reg.x1 - x));
                    j.inst.row(y, x, buf[0..n]);
                    var ib: usize = 0;
                    if (j.tr == null) {
                        // de 8 en 8 con vectores: mismas operaciones por píxel que abajo
                        const L = 8;
                        const F64 = @Vector(L, f64);
                        const F32 = @Vector(L, f32);
                        while (ib + L <= n) : (ib += L) {
                            var pxv: F64 = undefined;
                            var c0: F32 = undefined;
                            var c1: F32 = undefined;
                            var c2: F32 = undefined;
                            var c3: F32 = undefined;
                            inline for (0..L) |k| {
                                pxv[k] = @as(f64, @floatFromInt(x + @as(i32, @intCast(ib + k)))) + 0.5;
                                c0[k] = buf[ib + k][0];
                                c1[k] = buf[ib + k][1];
                                c2[k] = buf[ib + k][2];
                                c3[k] = buf[ib + k][3];
                            }
                            const pyv: F64 = @splat(py);
                            const q0 = @as(F64, @splat(j.inv.a)) * pxv + @as(F64, @splat(j.inv.c)) * pyv + @as(F64, @splat(j.inv.e));
                            const q1 = @as(F64, @splat(j.inv.b)) * pxv + @as(F64, @splat(j.inv.d)) * pyv + @as(F64, @splat(j.inv.f));
                            const one: F32 = @splat(1);
                            const k255: F32 = @splat(255);
                            const h32: F32 = @splat(0.5);
                            const z32: F32 = @splat(0);
                            const a: F32 = if (j.center) blk: {
                                const f_v: @Vector(L, bool) = @splat(false);
                                const in_x = @select(bool, q0 >= @as(F64, @splat(j.bbox.x0)), q0 <= @as(F64, @splat(j.bbox.x1)), f_v);
                                const in_y = @select(bool, q1 >= @as(F64, @splat(j.bbox.y0)), q1 <= @as(F64, @splat(j.bbox.y1)), f_v);
                                const in_b = @select(bool, in_x, in_y, f_v);
                                break :blk @select(f32, in_b, c3, z32);
                            } else blk: {
                                const z64: F64 = @splat(0);
                                const o64: F64 = @splat(1);
                                const h64: F64 = @splat(0.5);
                                const cx = @max(z64, @min(@min(q0 - @as(F64, @splat(j.bbox.x0)), @as(F64, @splat(j.bbox.x1)) - q0) / @as(F64, @splat(j.gx)) + h64, o64));
                                const cy = @max(z64, @min(@min(q1 - @as(F64, @splat(j.bbox.y0)), @as(F64, @splat(j.bbox.y1)) - q1) / @as(F64, @splat(j.gy)) + h64, o64));
                                break :blk c3 * @as(F32, @floatCast(cx * cy));
                            };
                            // to8 por canal: clamp(v*255 + 0.5, 0, 255) y truncar
                            const r8: F32 = @floor(@max(z32, @min((@as(F32, @splat(j.bc[0])) * (one - a) + c0 * a) * k255 + h32, k255)));
                            const g8: F32 = @floor(@max(z32, @min((@as(F32, @splat(j.bc[1])) * (one - a) + c1 * a) * k255 + h32, k255)));
                            const b8: F32 = @floor(@max(z32, @min((@as(F32, @splat(j.bc[2])) * (one - a) + c2 * a) * k255 + h32, k255)));
                            // maskVal sin función de transferencia
                            const val = (@as(F32, @splat(0.3)) * r8 + @as(F32, @splat(0.59)) * g8 + @as(F32, @splat(0.11)) * b8) / k255;
                            const mv: @Vector(L, u8) = @intFromFloat(@max(z32, @min(val * k255 + h32, k255)));
                            const off = row_off + @as(usize, @intCast(x + @as(i32, @intCast(ib)) - j.mask.r.x0));
                            j.mask.data[off..][0..L].* = mv;
                        }
                    }
                    for (ib..n) |i| {
                        const xx = x + @as(i32, @intCast(i));
                        // cobertura de la caja: puntual en center_mode o distancia del centro a cada borde
                        const q = j.inv.apply(@as(f64, @floatFromInt(xx)) + 0.5, py);
                        const a: f32 = if (j.center)
                            (if (q[0] >= j.bbox.x0 and q[0] <= j.bbox.x1 and q[1] >= j.bbox.y0 and q[1] <= j.bbox.y1) buf[i][3] else 0)
                        else blk: {
                            const cx = std.math.clamp(@min(q[0] - j.bbox.x0, j.bbox.x1 - q[0]) / j.gx + 0.5, 0, 1);
                            const cy = std.math.clamp(@min(q[1] - j.bbox.y0, j.bbox.y1 - q[1]) / j.gy + 0.5, 0, 1);
                            break :blk buf[i][3] * @as(f32, @floatCast(cx * cy));
                        };
                        const rgb = [3]u8{
                            to8(j.bc[0] * (1 - a) + buf[i][0] * a),
                            to8(j.bc[1] * (1 - a) + buf[i][1] * a),
                            to8(j.bc[2] * (1 - a) + buf[i][2] * a),
                        };
                        j.mask.data[row_off + @as(usize, @intCast(xx - j.mask.r.x0))] = maskVal(rgb, j.tr);
                    }
                    x += @intCast(n);
                }
            }
        };
        const job = Job{ .inst = &inst, .mask = mask, .reg = reg, .inv = inv, .bbox = bbox, .gx = gx, .gy = gy, .bc = bc, .tr = tr, .center = center };
        if (reg.area() >= 16384 and parallel.threadCount() > 1) {
            const BH: usize = 8;
            const BandJob = struct {
                inner: *const Job,
                h: usize,
                fn run(bj: *const @This(), bi: usize) void {
                    const y0 = bi * BH;
                    const y1 = @min(y0 + BH, bj.h);
                    for (y0..y1) |yi| bj.inner.run(yi);
                }
            };
            const h = reg.h();
            const bjob = BandJob{ .inner = &job, .h = h };
            parallel.forEach((h + BH - 1) / BH, &bjob, BandJob.run);
        } else {
            for (0..reg.h()) |yi| job.run(yi);
        }
        return true;
    }

    /// Valor de máscara de luminosidad de un píxel (como en el camino general).
    fn maskVal(p: [3]u8, tr: ?*const function.Function) u8 {
        var val: f32 = (0.3 * @as(f32, @floatFromInt(p[0])) + 0.59 * @as(f32, @floatFromInt(p[1])) + 0.11 * @as(f32, @floatFromInt(p[2]))) / 255.0;
        if (tr) |f| {
            var o = [_]f64{0} ** function.MAX_IO;
            if (f.m == 1 and f.n >= 1) {
                f.eval(&.{val}, &o);
                val = @floatCast(o[0]);
            }
        }
        return to8(val);
    }

    fn maskAlpha(a: u8, tr: ?*const function.Function) u8 {
        var val: f32 = @as(f32, @floatFromInt(a)) / 255.0;
        if (tr) |f| {
            var o = [_]f64{0} ** function.MAX_IO;
            if (f.m == 1 and f.n >= 1) {
                f.eval(&.{val}, &o);
                val = @floatCast(o[0]);
            }
        }
        return to8(val);
    }

    // ------------------------------------------------------------ texto

    fn textMove(c: *Ctx, tx: f64, ty: f64) void {
        c.t.tlm = Matrix.translate(tx, ty).mul(c.t.tlm);
        c.t.tm = c.t.tlm;
    }

    fn showText(c: *Ctx, s: []const u8) !void {
        const f = c.gs.font orelse return;
        if (c.ocHidden()) {
            // lo oculto no se pinta, pero sus efectos en el estado (avance y recorte) valen
            const old = c.gs.tr;
            c.gs.tr = if (old >= 4) 7 else 3;
            defer c.gs.tr = old;
            try text.show(c, f, s);
            return;
        }
        if (c.text_ko != null and (f.kind == .type3 or c.gs.tr == 2 or c.gs.tr == 6)) c.upgradeTextKoToFull();
        if (c.in_text and c.text_ko == null and c.gs.tk and c.ko == null and
            !c.r.shape_only and !c.r.alpha_only and c.r.ss == 1 and !c.r.avg_all)
        {
            if (f.kind == .type3) {
                const need_t3_ko = c.gs.ca < 1.0 or c.gs.CA < 1.0 or c.gs.blend != .normal or c.hasSmask() or
                    (c.has_transp_gs and c.bt_has_gs) or f.t3MayTranspGs(c.r, c.has_transp_gs);
                if (need_t3_ko) {
                    const dev = c.gs.clip_box.intersect(c.dst.r);
                    if (!dev.isEmpty() and dev.area() <= (4 << 20)) try c.beginTextKoFull(dev);
                }
            } else {
                const fill_ko = (c.gs.tr == 0 or c.gs.tr == 4) and (c.gs.ca < 1.0 or c.gs.blend != .normal or c.hasSmask());
                const stroke_ko = (c.gs.tr == 1 or c.gs.tr == 5) and (c.gs.CA < 1.0 or c.gs.blend != .normal or c.hasSmask());
                if (fill_ko or stroke_ko) {
                    const dev = c.gs.clip_box.intersect(c.dst.r);
                    if (!dev.isEmpty() and dev.area() <= (4 << 20)) try c.beginTextKo(dev);
                }
            }
        }
        try text.show(c, f, s);
    }

    // ------------------------------------------------------------ imágenes en línea

    pub noinline fn inlineImage(c: *Ctx, data: []const u8, lex: *syn.Lexer) !void {
        const alloc = c.scratch.allocator();
        var entries: std.ArrayList(syn.Entry) = .empty;
        var p = syn.Parser.init(data, alloc);
        p.lex.pos = lex.pos;
        while (true) {
            const t = p.lex.next();
            switch (t) {
                .eof => {
                    lex.pos = p.lex.pos;
                    return;
                },
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "ID")) break;
                    continue;
                },
                .name => |raw| {
                    const key = expandKey(syn.decodeName(alloc, raw) catch raw);
                    const v = p.parseObj() catch {
                        lex.pos = p.lex.pos;
                        return;
                    };
                    try entries.append(alloc, .{ .key = key, .val = expandVal(alloc, key, v) });
                },
                else => {},
            }
        }
        var pos = p.lex.pos;
        const dict = Dict{ .entries = entries.items };
        if (pos < data.len and syn.isWs(data[pos])) {
            // ID y un solo espacio, pero hay quien termina la línea con CR LF: con filtro se nota
            // (ningún dato filtrado empieza así), y sin él podría ser ya la primera muestra
            const crlf = data[pos] == '\r' and pos + 1 < data.len and data[pos + 1] == '\n';
            pos += if (crlf and dict.get("Filter") != null) 2 else 1;
        }
        // longitud: sin filtro se puede calcular; con filtro se busca primero el EOD del filtro
        // antes de buscar "EI" (ISO 32000-1 §8.9.7: los datos binarios pueden contener " EI ").
        var end: usize = data.len;
        const doc = c.r.doc;
        const filt_obj = dict.get("Filter");
        const has_filter = filt_obj != null and !(filt_obj.? == .array and filt_obj.?.array.len == 0);
        const w_in: usize = @intCast(std.math.clamp(doc.getInt(dict, "Width", 0), 0, 1 << 20));
        const h_in: usize = @intCast(std.math.clamp(doc.getInt(dict, "Height", 0), 0, 1 << 20));
        const bpc_in: usize = @intCast(std.math.clamp(doc.getInt(dict, "BitsPerComponent", 1), 1, 16));
        var nc_in: usize = 1;
        if (!(doc.getDictKey(dict, "ImageMask").getBool() orelse false)) {
            const cso = dict.get("ColorSpace") orelse Obj{ .name = "DeviceGray" };
            const res_cs = if (c.res.get("ColorSpace")) |o| doc.resolve(o).getDict() else null;
            const cs = c.r.loadColorSpace(cso, res_cs);
            nc_in = cs.ncomps();
        }
        const uncomp_len = (w_in *| nc_in *| bpc_in +| 7) / 8 *| h_in;
        if (!has_filter) {
            if (uncomp_len <= data.len - pos) end = pos + uncomp_len;
        } else if (filt_obj) |fo| {
            const first_f: ?[]const u8 = if (fo.getName()) |fnm| fnm else if (fo.getArray()) |fa| (if (fa.len > 0) doc.resolve(fa[0]).getName() else null) else null;
            // Ventana acotada (tope duro 32 MiB + presupuesto por página) para buscar el EOD del filtro:
            // soporta imágenes en línea grandes (p. ej. 9 MiB Flate almacenado) evitando O(N²) en hostiles.
            const eod_win = @min(@as(usize, 32 << 20), @max(@as(usize, 512), uncomp_len *| 2 +| 4096));
            const scan_end = @min(data.len, pos +| @min(eod_win, c.r.inline_eod_budget));
            if (first_f) |fnm| if (scan_end > pos) {
                if (std.mem.eql(u8, fnm, "RunLengthDecode") or std.mem.eql(u8, fnm, "RL")) {
                    var q = pos;
                    while (q < scan_end) {
                        const b = data[q];
                        q += 1;
                        if (b == 128) {
                            end = q;
                            break;
                        } else if (b < 128) {
                            q +|= @as(usize, b) + 1;
                        } else {
                            q +|= 1;
                        }
                    }
                    c.r.inline_eod_budget -|= @min(q, scan_end) - pos;
                } else if (std.mem.eql(u8, fnm, "ASCIIHexDecode") or std.mem.eql(u8, fnm, "AHx")) {
                    if (std.mem.indexOfScalarPos(u8, data[0..scan_end], pos, '>')) |q| {
                        end = q + 1;
                        c.r.inline_eod_budget -|= end - pos;
                    } else c.r.inline_eod_budget -|= scan_end - pos;
                } else if (std.mem.eql(u8, fnm, "ASCII85Decode") or std.mem.eql(u8, fnm, "A85")) {
                    if (std.mem.indexOfPos(u8, data[0..scan_end], pos, "~>")) |q| {
                        end = q + 2;
                        c.r.inline_eod_budget -|= end - pos;
                    } else c.r.inline_eod_budget -|= scan_end - pos;
                } else if (std.mem.eql(u8, fnm, "CCITTFaxDecode") or std.mem.eql(u8, fnm, "CCF")) {
                    var cp = ccitt.Params{
                        .columns = @intCast(std.math.clamp(if (w_in > 0) w_in else 1728, 1, 1 << 20)),
                        .rows = @intCast(std.math.clamp(h_in, 0, 1 << 20)),
                    };
                    const dp_raw = doc.resolve(dict.get("DecodeParms") orelse .null);
                    const dp_opt: ?Dict = if (dp_raw.getArray()) |da| (if (da.len > 0) doc.resolve(da[0]).getDict() else null) else dp_raw.getDict();
                    if (dp_opt) |dp| {
                        cp.k = @intCast(std.math.clamp(doc.getInt(dp, "K", 0), -1000, 1000));
                        cp.columns = @intCast(std.math.clamp(doc.getInt(dp, "Columns", @intCast(cp.columns)), 1, 1 << 20));
                        cp.rows = @intCast(std.math.clamp(doc.getInt(dp, "Rows", @intCast(cp.rows)), 0, 1 << 20));
                        cp.end_of_line = doc.getDictKey(dp, "EndOfLine").getBool() orelse false;
                        cp.encoded_byte_align = doc.getDictKey(dp, "EncodedByteAlign").getBool() orelse false;
                        cp.end_of_block = doc.getDictKey(dp, "EndOfBlock").getBool() orelse true;
                    }
                    const col_cap: usize = @as(usize, @min(cp.columns, 65536)) + 8;
                    const alloc_cost = col_cap * 8;
                    if (alloc_cost <= c.r.inline_eod_budget) {
                        if (ccitt.scanEnd(c.r.gpa, data[pos..scan_end], cp)) |consumed| {
                            end = @min(pos + consumed, data.len);
                            c.r.inline_eod_budget -|= @max(consumed, alloc_cost);
                        } else {
                            c.r.inline_eod_budget -|= @max(scan_end - pos, alloc_cost);
                        }
                    } else {
                        c.r.inline_eod_budget = 0;
                    }
                } else if (std.mem.eql(u8, fnm, "FlateDecode") or std.mem.eql(u8, fnm, "Fl")) {
                    const inflate_m = @import("../inflate.zig");
                    const st_off = inflate_m.skipZlibHeader(data[pos..scan_end]);
                    var inf = inflate_m.Inflater(u8).init(data[pos + st_off .. scan_end]);
                    const WIN: usize = 32768;
                    const CHUNK: usize = 65536;
                    const max_out: usize = @min(@max(uncomp_len +| 65536, @as(usize, 1 << 20)), c.r.inline_eod_budget);
                    const max_steps: usize = max_out / 1024 + 256;
                    var total_out: usize = 0;
                    if (c.r.gpa.alloc(u8, WIN + CHUNK)) |sbuf| {
                        defer c.r.gpa.free(sbuf);
                        var o_pos: usize = 0;
                        var steps: usize = 0;
                        while (steps < max_steps and total_out < max_out) : (steps += 1) {
                            const ir = inf.run(sbuf, o_pos, null, false) catch break;
                            total_out +|= ir.o -| o_pos;
                            if (ir.status == .done) {
                                var q = pos + st_off + @as(usize, @intCast((inf.bitPos() + 7) / 8));
                                // Saltar Adler-32 de 4 bytes solo si no precede ya directamente a "EI"
                                // (algunos PDFs válidos omiten el tráiler Adler-32 en imágenes en línea).
                                if (st_off > 0 and q + 4 <= data.len) {
                                    var tq = q;
                                    while (tq < data.len and syn.isWs(data[tq])) tq += 1;
                                    const ei_here = tq + 2 <= data.len and data[tq] == 'E' and data[tq + 1] == 'I' and
                                        (tq + 2 == data.len or syn.isWs(data[tq + 2]) or syn.isDelim(data[tq + 2]));
                                    if (!ei_here) q += 4;
                                }
                                end = @min(q, data.len);
                                break;
                            }
                            if (ir.o > WIN) {
                                std.mem.copyForwards(u8, sbuf[0..WIN], sbuf[ir.o - WIN .. ir.o]);
                                o_pos = WIN;
                            } else o_pos = ir.o;
                            if (ir.status != .out_full) break;
                        }
                    } else |_| {}
                    const consumed_in: usize = st_off + @as(usize, @intCast((inf.bitPos() + 7) / 8));
                    c.r.inline_eod_budget -|= @max(total_out, consumed_in);
                } else {
                    c.r.inline_eod_budget -|= scan_end - pos;
                }
            };
        }
        var ei_after: usize = data.len;
        if (end == data.len) {
            const fb_lim = @min(data.len, pos +| @max(@as(usize, 4096), c.r.inline_eod_budget));
            var i = pos;
            while (std.mem.indexOfPos(u8, data[0..fb_lim], i, "EI")) |k| : (i = k + 1) {
                if ((k == 0 or syn.isWs(data[k - 1])) and (k + 2 == data.len or syn.isWs(data[k + 2]) or syn.isDelim(data[k + 2]))) {
                    end = k;
                    ei_after = k + 2;
                    break;
                }
            }
            c.r.inline_eod_budget -|= (if (ei_after < data.len) ei_after else fb_lim) -| pos;
            if (end > pos and syn.isWs(data[end - 1]) and end != data.len) end -= 1;
        } else {
            const ei_lim = @min(data.len, end +| @max(@as(usize, 4096), c.r.inline_eod_budget));
            var i = end;
            while (std.mem.indexOfPos(u8, data[0..ei_lim], i, "EI")) |k| : (i = k + 1) {
                if ((k == end or k == 0 or syn.isWs(data[k - 1]) or syn.isDelim(data[k - 1])) and (k + 2 == data.len or syn.isWs(data[k + 2]) or syn.isDelim(data[k + 2]))) {
                    ei_after = k + 2;
                    break;
                }
            }
            if (ei_after == data.len) c.r.inline_eod_budget -|= ei_lim -| end;
        }
        const img = data[pos..@min(end, data.len)];
        lex.pos = @min(ei_after, data.len);
        const st = Stream{ .dict = dict, .raw = img };
        if (!c.ocHidden()) image.draw(c, dict, &st, null) catch {};
    }
};

fn expandKey(k: []const u8) []const u8 {
    const map = .{
        .{ "BPC", "BitsPerComponent" }, .{ "CS", "ColorSpace" }, .{ "D", "Decode" },
        .{ "DP", "DecodeParms" },       .{ "F", "Filter" },      .{ "H", "Height" },
        .{ "IM", "ImageMask" },         .{ "I", "Interpolate" }, .{ "W", "Width" },
        .{ "L", "Length" },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, k, e[0])) return e[1];
    }
    return k;
}

fn expandCsName(n: []const u8) []const u8 {
    if (std.mem.eql(u8, n, "G")) return "DeviceGray";
    if (std.mem.eql(u8, n, "RGB")) return "DeviceRGB";
    if (std.mem.eql(u8, n, "CMYK")) return "DeviceCMYK";
    if (std.mem.eql(u8, n, "I")) return "Indexed";
    return n;
}

fn expandFilterName(n: []const u8) []const u8 {
    if (std.mem.eql(u8, n, "AHx")) return "ASCIIHexDecode";
    if (std.mem.eql(u8, n, "A85")) return "ASCII85Decode";
    if (std.mem.eql(u8, n, "LZW")) return "LZWDecode";
    if (std.mem.eql(u8, n, "Fl")) return "FlateDecode";
    if (std.mem.eql(u8, n, "RL")) return "RunLengthDecode";
    if (std.mem.eql(u8, n, "CCF")) return "CCITTFaxDecode";
    if (std.mem.eql(u8, n, "DCT")) return "DCTDecode";
    return n;
}

fn expandVal(alloc: Allocator, key: []const u8, v: Obj) Obj {
    if (std.mem.eql(u8, key, "ColorSpace")) {
        if (v.getName()) |n| return .{ .name = expandCsName(n) };
        if (v.getArray()) |a| {
            const out = alloc.alloc(Obj, a.len) catch return v;
            const head: []const u8 = if (a.len > 0 and a[0] == .name) expandCsName(a[0].name) else "";
            const is_indexed = std.mem.eql(u8, head, "Indexed");
            const is_sep = std.mem.eql(u8, head, "Separation");
            for (a, 0..) |item, idx| {
                const do_exp = (idx == 0) or (idx == 1 and is_indexed) or (idx == 2 and is_sep);
                out[idx] = if (do_exp and item == .name) .{ .name = expandCsName(item.name) } else item;
            }
            return .{ .array = out };
        }
    } else if (std.mem.eql(u8, key, "Filter")) {
        if (v.getName()) |n| return .{ .name = expandFilterName(n) };
        if (v.getArray()) |a| {
            const out = alloc.alloc(Obj, a.len) catch return v;
            for (a, 0..) |item, idx| {
                out[idx] = if (item == .name) .{ .name = expandFilterName(item.name) } else item;
            }
            return .{ .array = out };
        }
    }
    return v;
}

/// Guarda el estado de un sombreador o patrón mientras dura un relleno.
pub const PaintHolder = struct {
    inst: shading.Inst = undefined,
    has_inst: bool = false,
    tile: pattern.Inst = undefined,
    has_tile: bool = false,
    fn deinit(h: *PaintHolder, gpa: Allocator) void {
        if (h.has_inst) h.inst.deinit(gpa);
        if (h.has_tile) h.tile.deinit(gpa);
    }
};

inline fn to8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
}

fn lumByte(c: [3]f32) u8 {
    return to8(0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2]);
}

/// Ocho muestras bilineales seguidas de una fila del dispositivo: la primera en (ux, vy) de la
/// textura y cada una (du, dv) más allá. Premultiplicadas en planos (0..1); null si alguna
/// cae fuera (el llamador las toma una a una). Pesos de 8 bits y aritmética entera: el error
/// es menor que medio nivel.
inline fn bilinRow8(p: *const Pixmap, ux: f64, vy: f64, du: f64, dv: f64) ?[4]@Vector(8, f32) {
    const w = p.r.w();
    const h = p.r.h();
    if (w < 2 or h < 2 or w * h >= (1 << 31)) return null;
    const fx0 = ux - 0.5;
    const fy0 = vy - 0.5;
    const fx7 = fx0 + 7 * du;
    const fy7 = fy0 + 7 * dv;
    // la fila es recta: basta mirar los extremos
    if (!(@min(fx0, fx7) >= 0 and @min(fy0, fy7) >= 0 and @max(fx0, fx7) < @as(f64, @floatFromInt(w - 1)) and @max(fy0, fy7) < @as(f64, @floatFromInt(h - 1)))) return null;
    const F = @Vector(8, f32);
    const kk = F{ 0, 1, 2, 3, 4, 5, 6, 7 };
    // (desplazamientos pequeños en f32 sobre la base en f64)
    const bx = @floor(fx0);
    const by = @floor(fy0);
    const rx = @as(F, @splat(@floatCast(fx0 - bx))) + kk * @as(F, @splat(@floatCast(du)));
    const ry = @as(F, @splat(@floatCast(fy0 - by))) + kk * @as(F, @splat(@floatCast(dv)));
    const flx = @floor(rx);
    const fly = @floor(ry);
    const I = @Vector(8, i32);
    const xi: I = @as(I, @intFromFloat(flx)) + @as(I, @splat(@intFromFloat(bx)));
    const yi: I = @as(I, @intFromFloat(fly)) + @as(I, @splat(@intFromFloat(by)));
    // (el redondeo en f32 puede dejar un índice justo fuera: se recorta)
    const xc = @max(@as(I, @splat(0)), @min(xi, @as(I, @splat(@intCast(w - 2)))));
    const yc = @max(@as(I, @splat(0)), @min(yi, @as(I, @splat(@intCast(h - 2)))));
    const wx: @Vector(8, u16) = @intFromFloat(@max(@as(F, @splat(0)), @min(@round((rx - flx) * @as(F, @splat(256))), @as(F, @splat(256)))));
    const wy: @Vector(8, u32) = @intFromFloat(@max(@as(F, @splat(0)), @min(@round((ry - fly) * @as(F, @splat(256))), @as(F, @splat(256)))));
    const idx = @as(@Vector(8, u32), @intCast(yc)) * @as(@Vector(8, u32), @splat(@intCast(w))) + @as(@Vector(8, u32), @splat(@as(u32, 0))) + @as(@Vector(8, u32), @intCast(xc));
    if (p.fdata) |fd| if (!p.fbad) {
        const fbase = fd.ptr;
        const V4 = @Vector(4, f32);
        const ftx = @max(@as(F, @splat(0)), @min(rx - flx, @as(F, @splat(1))));
        const fty = @max(@as(F, @splat(0)), @min(ry - fly, @as(F, @splat(1))));
        var px: [8]V4 = undefined;
        inline for (0..8) |i| {
            const k: usize = idx[i] * 4;
            const p00: V4 = fbase[k..][0..4].*;
            const p01: V4 = fbase[k + 4 ..][0..4].*;
            const p10: V4 = fbase[k + w * 4 ..][0..4].*;
            const p11: V4 = fbase[k + w * 4 + 4 ..][0..4].*;
            const tx: f32 = ftx[i];
            const ty: f32 = fty[i];
            const r0 = p00 * @as(V4, @splat(1 - tx)) + p01 * @as(V4, @splat(tx));
            const r1 = p10 * @as(V4, @splat(1 - tx)) + p11 * @as(V4, @splat(tx));
            px[i] = (r0 * @as(V4, @splat(1 - ty)) + r1 * @as(V4, @splat(ty))) * @as(V4, @splat(1.0 / 255.0));
        }
        return planes8(px);
    };
    // Píxel a píxel, con los cuatro canales en un vector: los dos texeles de cada fila en una
    // lectura de 8 bytes. (Sacar bytes sueltos de vectores de 64 bytes, como antes, va canal a
    // canal por registros generales en NEON.) Aritmética entera exacta: el mismo resultado.
    const base = p.data.ptr;
    const U8 = @Vector(8, u16);
    const U4 = @Vector(4, u32);
    var px: [8]@Vector(4, f32) = undefined;
    inline for (0..8) |i| {
        const k: usize = idx[i] * 4;
        const t0: U8 = @as(@Vector(8, u8), base[k..][0..8].*);
        const t1: U8 = @as(@Vector(8, u8), base[k + w * 4 ..][0..8].*);
        const wl: u16 = wx[i];
        const wv = U8{ 256 - wl, 256 - wl, 256 - wl, 256 - wl, wl, wl, wl, wl };
        const m0 = t0 * wv;
        const m1 = t1 * wv;
        const row0: U4 = @shuffle(u16, m0, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(u16, m0, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
        const row1: U4 = @shuffle(u16, m1, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(u16, m1, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
        const v: U4 = row0 * @as(U4, @splat(256 - wy[i])) + row1 * @as(U4, @splat(wy[i]));
        px[i] = @as(@Vector(4, f32), @floatFromInt(v)) * @as(@Vector(4, f32), @splat(1.0 / (65536.0 * 255.0)));
    }
    return planes8(px);
}

/// Ocho píxeles RGBA (un vector por píxel) en cuatro planos de ocho.
inline fn planes8(px: [8]@Vector(4, f32)) [4]@Vector(8, f32) {
    const V4 = @Vector(4, f32);
    var h: [2][4]V4 = undefined;
    inline for (0..2) |g| {
        const p0 = px[g * 4];
        const p1 = px[g * 4 + 1];
        const p2 = px[g * 4 + 2];
        const p3 = px[g * 4 + 3];
        const t0 = @shuffle(f32, p0, p1, @Vector(4, i32){ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
        const t1 = @shuffle(f32, p2, p3, @Vector(4, i32){ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
        const t2 = @shuffle(f32, p0, p1, @Vector(4, i32){ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
        const t3 = @shuffle(f32, p2, p3, @Vector(4, i32){ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
        h[g] = .{
            @shuffle(f32, t0, t1, @Vector(4, i32){ 0, 1, ~@as(i32, 0), ~@as(i32, 1) }),
            @shuffle(f32, t0, t1, @Vector(4, i32){ 2, 3, ~@as(i32, 2), ~@as(i32, 3) }),
            @shuffle(f32, t2, t3, @Vector(4, i32){ 0, 1, ~@as(i32, 0), ~@as(i32, 1) }),
            @shuffle(f32, t2, t3, @Vector(4, i32){ 2, 3, ~@as(i32, 2), ~@as(i32, 3) }),
        };
    }
    var out: [4]@Vector(8, f32) = undefined;
    inline for (0..4) |q| out[q] = @shuffle(f32, h[0][q], h[1][q], @Vector(8, i32){ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) });
    return out;
}

/// Como sampleBilinear, con los cuatro canales en un vector. Si las cuatro muestras caen
/// dentro no hace comprobaciones: un peso nulo suma +0, así que el resultado es el mismo.
inline fn sampleBilinearV(p: *const Pixmap, x: f64, y: f64) @Vector(4, f32) {
    const V4 = @Vector(4, f32);
    const w = p.r.w();
    const h = p.r.h();
    const fx = x - 0.5;
    const fy = y - 0.5;
    if (fx >= 0 and fy >= 0 and fx < @as(f64, @floatFromInt(w -| 1)) and fy < @as(f64, @floatFromInt(h -| 1))) {
        const x0f = @floor(fx);
        const y0f = @floor(fy);
        const tx: f32 = @floatCast(fx - x0f);
        const ty: f32 = @floatCast(fy - y0f);
        const x0: usize = @intFromFloat(x0f);
        const y0: usize = @intFromFloat(y0f);
        var p00: V4 = undefined;
        var p01: V4 = undefined;
        var p10: V4 = undefined;
        var p11: V4 = undefined;
        if (p.fdata) |fd| if (!p.fbad) {
            const o0 = (y0 * w + x0) * 4;
            const o1 = ((y0 + 1) * w + x0) * 4;
            p00 = fd[o0..][0..4].*;
            p01 = fd[o0 + 4 ..][0..4].*;
            p10 = fd[o1..][0..4].*;
            p11 = fd[o1 + 4 ..][0..4].*;
        } else {
            const r0 = p.data[(y0 * w + x0) * 4 ..][0..8];
            const r1 = p.data[((y0 + 1) * w + x0) * 4 ..][0..8];
            p00 = @floatFromInt(@as(@Vector(4, u8), r0[0..4].*));
            p01 = @floatFromInt(@as(@Vector(4, u8), r0[4..8].*));
            p10 = @floatFromInt(@as(@Vector(4, u8), r1[0..4].*));
            p11 = @floatFromInt(@as(@Vector(4, u8), r1[4..8].*));
        } else {
            const r0 = p.data[(y0 * w + x0) * 4 ..][0..8];
            const r1 = p.data[((y0 + 1) * w + x0) * 4 ..][0..8];
            p00 = @floatFromInt(@as(@Vector(4, u8), r0[0..4].*));
            p01 = @floatFromInt(@as(@Vector(4, u8), r0[4..8].*));
            p10 = @floatFromInt(@as(@Vector(4, u8), r1[0..4].*));
            p11 = @floatFromInt(@as(@Vector(4, u8), r1[4..8].*));
        }
        // mismos pesos y mismo orden de suma que sampleBilinear
        const w00: f32 = (1 - tx) * (1 - ty) * (1.0 / 255.0);
        const w01: f32 = tx * (1 - ty) * (1.0 / 255.0);
        const w10: f32 = (1 - tx) * ty * (1.0 / 255.0);
        const w11: f32 = tx * ty * (1.0 / 255.0);
        var acc = p00 * @as(V4, @splat(w00));
        acc = acc + p01 * @as(V4, @splat(w01));
        acc = acc + p10 * @as(V4, @splat(w10));
        acc = acc + p11 * @as(V4, @splat(w11));
        return acc;
    }
    const s = sampleBilinear(p, x, y);
    return .{ s[0], s[1], s[2], s[3] };
}

/// Pesos de Catmull-Rom de los cuatro texeles alrededor (fracción `t`).
inline fn crWeights(t: f32) [4]f32 {
    const t2 = t * t;
    const t3 = t2 * t;
    return .{ -0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2 };
}

/// Como sampleCubic para ocho píxeles seguidos de una fila (la primera muestra en (ux, vy) y
/// cada una (du, dv) más allá), en planos; null si alguna toca el borde.
inline fn cubicRow8(p: *const Pixmap, ux: f64, vy: f64, du: f64, dv: f64) ?[4]@Vector(8, f32) {
    const w = p.r.w();
    const h = p.r.h();
    if (w < 4 or h < 4 or w * h >= (1 << 31)) return null;
    const fx0 = ux - 0.5;
    const fy0 = vy - 0.5;
    const fx7 = fx0 + 7 * du;
    const fy7 = fy0 + 7 * dv;
    // (los cuatro texeles van de floor-1 a floor+2; la fila es recta: basta con los extremos)
    if (!(@min(fx0, fx7) >= 1 and @min(fy0, fy7) >= 1 and @max(fx0, fx7) < @as(f64, @floatFromInt(w - 3)) and @max(fy0, fy7) < @as(f64, @floatFromInt(h - 3)))) return null;
    const F = @Vector(8, f32);
    const kk = F{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const bx = @floor(fx0);
    const by = @floor(fy0);
    const rx = @as(F, @splat(@floatCast(fx0 - bx))) + kk * @as(F, @splat(@floatCast(du)));
    const ry = @as(F, @splat(@floatCast(fy0 - by))) + kk * @as(F, @splat(@floatCast(dv)));
    const flx = @floor(rx);
    const fly = @floor(ry);
    const I = @Vector(8, i32);
    const xi: I = @as(I, @intFromFloat(flx)) + @as(I, @splat(@as(i32, @intFromFloat(bx)) - 1));
    const yi: I = @as(I, @intFromFloat(fly)) + @as(I, @splat(@as(i32, @intFromFloat(by)) - 1));
    const xc = @max(@as(I, @splat(0)), @min(xi, @as(I, @splat(@intCast(w - 4)))));
    const yc = @max(@as(I, @splat(0)), @min(yi, @as(I, @splat(@intCast(h - 4)))));
    // pesos de Catmull-Rom de los ocho píxeles a la vez
    const tx = rx - flx;
    const ty = ry - fly;
    const tx2 = tx * tx;
    const ty2 = ty * ty;
    const tx3 = tx2 * tx;
    const ty3 = ty2 * ty;
    const hf: F = @splat(0.5);
    const wx = [4]F{ -hf * tx3 + tx2 - hf * tx, @as(F, @splat(1.5)) * tx3 - @as(F, @splat(2.5)) * tx2 + @as(F, @splat(1)), @as(F, @splat(-1.5)) * tx3 + @as(F, @splat(2)) * tx2 + hf * tx, hf * tx3 - hf * tx2 };
    const wy = [4]F{ -hf * ty3 + ty2 - hf * ty, @as(F, @splat(1.5)) * ty3 - @as(F, @splat(2.5)) * ty2 + @as(F, @splat(1)), @as(F, @splat(-1.5)) * ty3 + @as(F, @splat(2)) * ty2 + hf * ty, hf * ty3 - hf * ty2 };
    const idx = @as(@Vector(8, u32), @intCast(yc)) * @as(@Vector(8, u32), @splat(@intCast(w))) + @as(@Vector(8, u32), @intCast(xc));
    const V16 = @Vector(16, f32);
    const V4 = @Vector(4, f32);
    var px: [8]V4 = undefined;
    if (p.fdata) |fd| if (!p.fbad) {
        const fbase = fd.ptr;
        inline for (0..8) |l| {
            var col: V16 = @splat(0);
            inline for (0..4) |jj| {
                const k: usize = (idx[l] + jj * w) * 4;
                const fv: V16 = fbase[k..][0..16].*;
                col += fv * @as(V16, @splat(wy[jj][l]));
            }
            const c0 = @shuffle(f32, col, undefined, @Vector(4, i32){ 0, 1, 2, 3 });
            const c1 = @shuffle(f32, col, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
            const c2 = @shuffle(f32, col, undefined, @Vector(4, i32){ 8, 9, 10, 11 });
            const c3 = @shuffle(f32, col, undefined, @Vector(4, i32){ 12, 13, 14, 15 });
            px[l] = c0 * @as(V4, @splat(wx[0][l])) + c1 * @as(V4, @splat(wx[1][l])) + c2 * @as(V4, @splat(wx[2][l])) + c3 * @as(V4, @splat(wx[3][l]));
        }
    } else {
        const base = p.data.ptr;
        inline for (0..8) |l| {
            var col: V16 = @splat(0);
            inline for (0..4) |jj| {
                const k: usize = (idx[l] + jj * w) * 4;
                const b: @Vector(16, u8) = base[k..][0..16].*;
                col += @as(V16, @floatFromInt(b)) * @as(V16, @splat(wy[jj][l]));
            }
            const c0 = @shuffle(f32, col, undefined, @Vector(4, i32){ 0, 1, 2, 3 });
            const c1 = @shuffle(f32, col, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
            const c2 = @shuffle(f32, col, undefined, @Vector(4, i32){ 8, 9, 10, 11 });
            const c3 = @shuffle(f32, col, undefined, @Vector(4, i32){ 12, 13, 14, 15 });
            px[l] = c0 * @as(V4, @splat(wx[0][l])) + c1 * @as(V4, @splat(wx[1][l])) + c2 * @as(V4, @splat(wx[2][l])) + c3 * @as(V4, @splat(wx[3][l]));
        }
    } else {
        const base = p.data.ptr;
        inline for (0..8) |l| {
            var col: V16 = @splat(0);
            inline for (0..4) |jj| {
                const k: usize = (idx[l] + jj * w) * 4;
                const b: @Vector(16, u8) = base[k..][0..16].*;
                col += @as(V16, @floatFromInt(b)) * @as(V16, @splat(wy[jj][l]));
            }
            const c0 = @shuffle(f32, col, undefined, @Vector(4, i32){ 0, 1, 2, 3 });
            const c1 = @shuffle(f32, col, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
            const c2 = @shuffle(f32, col, undefined, @Vector(4, i32){ 8, 9, 10, 11 });
            const c3 = @shuffle(f32, col, undefined, @Vector(4, i32){ 12, 13, 14, 15 });
            px[l] = c0 * @as(V4, @splat(wx[0][l])) + c1 * @as(V4, @splat(wx[1][l])) + c2 * @as(V4, @splat(wx[2][l])) + c3 * @as(V4, @splat(wx[3][l]));
        }
    }
    const out = planes8(px);
    // a 0..1 y a un color premultiplicado válido (los lóbulos negativos se salen)
    const s255: F = @splat(1.0 / 255.0);
    const z: F = @splat(0);
    const a = @max(z, @min(out[3] * s255, @as(F, @splat(1))));
    return .{ @max(z, @min(out[0] * s255, a)), @max(z, @min(out[1] * s255, a)), @max(z, @min(out[2] * s255, a)), a };
}

/// Muestra bicúbica (Catmull-Rom, premultiplicada, 0..1) en coordenadas relativas al origen
/// del pixmap; fuera, transparente. El resultado se recorta a un color premultiplicado válido
/// (los lóbulos negativos pueden salirse).
fn sampleCubic(p: *const Pixmap, x: f64, y: f64) @Vector(4, f32) {
    const V4 = @Vector(4, f32);
    const V16 = @Vector(16, f32);
    const w: i64 = @intCast(p.r.w());
    const h: i64 = @intCast(p.r.h());
    const fx = x - 0.5;
    const fy = y - 0.5;
    if (!(fx > -2 and fy > -2 and fx < @as(f64, @floatFromInt(w + 1)) and fy < @as(f64, @floatFromInt(h + 1)))) return @splat(0);
    const x0f = @floor(fx);
    const y0f = @floor(fy);
    const wx = crWeights(@floatCast(fx - x0f));
    const wy = crWeights(@floatCast(fy - y0f));
    const xa: i64 = @as(i64, @intFromFloat(x0f)) - 1;
    const ya: i64 = @as(i64, @intFromFloat(y0f)) - 1;
    var acc: V4 = @splat(0);
    const use_f = p.fdata != null and !p.fbad;
    if (xa >= 0 and xa + 4 <= w and ya >= 0 and ya + 4 <= h) {
        // dentro: cuatro texeles seguidos por fila
        const wxv = V16{ wx[0], wx[0], wx[0], wx[0], wx[1], wx[1], wx[1], wx[1], wx[2], wx[2], wx[2], wx[2], wx[3], wx[3], wx[3], wx[3] };
        var a16: V16 = @splat(0);
        inline for (0..4) |jj| {
            const off: usize = @intCast(((ya + jj) * w + xa) * 4);
            const fv: V16 = if (use_f) p.fdata.?[off..][0..16].* else @floatFromInt(@as(@Vector(16, u8), p.data[off..][0..16].*));
            a16 += fv * wxv * @as(V16, @splat(wy[jj]));
        }
        acc = @shuffle(f32, a16, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) + @shuffle(f32, a16, undefined, @Vector(4, i32){ 4, 5, 6, 7 }) +
            @shuffle(f32, a16, undefined, @Vector(4, i32){ 8, 9, 10, 11 }) + @shuffle(f32, a16, undefined, @Vector(4, i32){ 12, 13, 14, 15 });
    } else {
        for (0..4) |jj| {
            const yy = ya + @as(i64, @intCast(jj));
            if (yy < 0 or yy >= h) continue;
            for (0..4) |ii| {
                const xx = xa + @as(i64, @intCast(ii));
                if (xx < 0 or xx >= w) continue;
                const off = @as(usize, @intCast(yy * w + xx)) * 4;
                const qv: V4 = if (use_f) p.fdata.?[off..][0..4].* else @floatFromInt(@as(@Vector(4, u8), p.data[off..][0..4].*));
                acc += qv * @as(V4, @splat(wx[ii] * wy[jj]));
            }
        }
    }
    acc *= @as(V4, @splat(1.0 / 255.0));
    const a = std.math.clamp(acc[3], 0, 1);
    return .{ std.math.clamp(acc[0], 0, a), std.math.clamp(acc[1], 0, a), std.math.clamp(acc[2], 0, a), a };
}

/// Muestra bilineal (premultiplicada, 0..1) de un pixmap en coordenadas relativas a su origen.
/// Fuera del pixmap, transparente.
pub fn sampleBilinear(p: *const Pixmap, x: f64, y: f64) [4]f32 {
    const w: i64 = @intCast(p.r.w());
    const h: i64 = @intCast(p.r.h());
    const fx = x - 0.5;
    const fy = y - 0.5;
    if (!(fx > -1 and fy > -1 and fx < @as(f64, @floatFromInt(w)) and fy < @as(f64, @floatFromInt(h)))) return .{ 0, 0, 0, 0 };
    const x0f = @floor(fx);
    const y0f = @floor(fy);
    const tx: f32 = @floatCast(fx - x0f);
    const ty: f32 = @floatCast(fy - y0f);
    const x0: i64 = @intFromFloat(x0f);
    const y0: i64 = @intFromFloat(y0f);
    var acc = [4]f32{ 0, 0, 0, 0 };
    const ws = [2]f32{ 1 - tx, tx };
    const hs = [2]f32{ 1 - ty, ty };
    const use_f = p.fdata != null and !p.fbad;
    for (0..2) |j| {
        const yy = y0 + @as(i64, @intCast(j));
        if (yy < 0 or yy >= h or hs[j] == 0) continue;
        const row_off = @as(usize, @intCast(yy)) * @as(usize, @intCast(w)) * 4;
        for (0..2) |i| {
            const xx = x0 + @as(i64, @intCast(i));
            if (xx < 0 or xx >= w or ws[i] == 0) continue;
            const wt = ws[i] * hs[j] * (1.0 / 255.0);
            const off = row_off + @as(usize, @intCast(xx)) * 4;
            if (use_f) {
                const px = p.fdata.?[off..][0..4];
                inline for (0..4) |k| acc[k] += px[k] * wt;
            } else {
                const px = p.data[off..][0..4];
                inline for (0..4) |k| acc[k] += @as(f32, @floatFromInt(px[k])) * wt;
            }
        }
    }
    return acc;
}

pub const TinyPoly = union(enum) {
    no,
    empty,
    ok: struct { x: f64, y: f64, area: f64 },
};

/// tinyPoly de un solo subtrayecto de rectas, con sus puntos ya en dispositivo (tres o más).
pub fn tinyLoop(dp: []const [2]f64) TinyPoly {
    const V = @Vector(2, f64);
    var lo: V = dp[0];
    var hi: V = dp[0];
    for (dp[1..]) |q| {
        lo = @min(lo, @as(V, q));
        hi = @max(hi, @as(V, q));
    }
    if (!(hi[0] - lo[0] < 1 and hi[1] - lo[1] < 1)) return .no;
    var a: f64 = 0;
    var s: V = @splat(0);
    var p0 = dp[0];
    for (1..dp.len + 1) |i| {
        const p1 = if (i < dp.len) dp[i] else dp[0];
        const cr = p0[0] * p1[1] - p1[0] * p0[1];
        a += cr;
        s += (@as(V, p0) + @as(V, p1)) * @as(V, @splat(cr));
        p0 = p1;
    }
    if (a < 0) {
        a = -a;
        s = -s;
    }
    if (!(a > 0)) return .empty;
    return .{ .ok = .{ .x = s[0] / (3 * a), .y = s[1] / (3 * a), .area = a * 0.5 } };
}

/// Polígono (solo rectas, de 3 a 64 puntos) que cabe en menos de un píxel con `m`: su tinta
/// como un splat (lo que hace Ctx.fillTiny). No toca nada.
pub fn tinyPoly(path: *const Path, m: Matrix) TinyPoly {
    const pts = path.pts.items;
    var dp: [64][2]f64 = undefined;
    var minx: f64 = std.math.inf(f64);
    var maxx: f64 = -std.math.inf(f64);
    var miny: f64 = std.math.inf(f64);
    var maxy: f64 = -std.math.inf(f64);
    for (pts, 0..) |p, i| {
        const q = m.apply(p[0], p[1]);
        dp[i] = q;
        minx = @min(minx, q[0]);
        maxx = @max(maxx, q[0]);
        miny = @min(miny, q[1]);
        maxy = @max(maxy, q[1]);
    }
    if (!(maxx - minx < 1 and maxy - miny < 1)) return .no;
    var area: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var pi: usize = 0;
    var start: usize = 0;
    var sub_a: f64 = 0;
    var sub_x: f64 = 0;
    var sub_y: f64 = 0;
    var open = false;
    const Acc = struct {
        fn close(a: *f64, x: *f64, y: *f64, sa: f64, sxx: f64, syy: f64) void {
            if (sa == 0) return;
            const k: f64 = if (sa < 0) -1 else 1;
            a.* += sa * k;
            x.* += sxx * k;
            y.* += syy * k;
        }
    };
    for (path.verbs.items) |v| {
        switch (v) {
            .move => {
                if (open) {
                    const p0 = dp[pi - 1];
                    const p1 = dp[start];
                    const cr = p0[0] * p1[1] - p1[0] * p0[1];
                    sub_a += cr;
                    sub_x += (p0[0] + p1[0]) * cr;
                    sub_y += (p0[1] + p1[1]) * cr;
                    Acc.close(&area, &sx, &sy, sub_a, sub_x, sub_y);
                }
                start = pi;
                pi += 1;
                sub_a = 0;
                sub_x = 0;
                sub_y = 0;
                open = true;
            },
            .line => {
                if (!open or pi == 0) return .no;
                const p0 = dp[pi - 1];
                const p1 = dp[pi];
                const cr = p0[0] * p1[1] - p1[0] * p0[1];
                sub_a += cr;
                sub_x += (p0[0] + p1[0]) * cr;
                sub_y += (p0[1] + p1[1]) * cr;
                pi += 1;
            },
            .curve => return .no,
            .close => {},
        }
    }
    if (open) {
        const p0 = dp[pi - 1];
        const p1 = dp[start];
        const cr = p0[0] * p1[1] - p1[0] * p0[1];
        sub_a += cr;
        sub_x += (p0[0] + p1[0]) * cr;
        sub_y += (p0[1] + p1[1]) * cr;
        Acc.close(&area, &sx, &sy, sub_a, sub_x, sub_y);
    }
    if (!(area > 0)) return .empty;
    return .{ .ok = .{ .x = sx / (3 * area), .y = sy / (3 * area), .area = area * 0.5 } };
}

pub const DotSplat = union(enum) {
    no,
    skip,
    ok: struct { x: i32, y: i32, a: [4]f32, sub: ?[3]f32 = null },
};

/// Trazo de un único subtrayecto de longitud cero (ISO 32000-1 §8.4.3.3).
/// Solo .round pinta un punto; .square y .butt no pintan nada.
pub fn dotSplat(path: *const Path, m: Matrix, lw: f64, cap: raster.Cap, alpha: f64, box: IRect, clip_mask: ?*const canvas.Mask) DotSplat {
    const verbs = path.verbs.items;
    const pts = path.pts.items;
    const is_dot = switch (verbs.len) {
        2 => verbs[0] == .move and ((verbs[1] == .line and pts.len >= 2 and pts[0][0] == pts[1][0] and pts[0][1] == pts[1][1]) or (verbs[1] == .close and pts.len >= 1)),
        3 => verbs[0] == .move and verbs[1] == .line and verbs[2] == .close and pts.len >= 2 and pts[0][0] == pts[1][0] and pts[0][1] == pts[1][1],
        else => false,
    };
    if (!is_dot) return .no;
    if (cap != .round) return .skip;
    const wdev = lw * m.scale();
    const max_d = lw * m.maxScale();
    if (!(wdev > 0) or !(max_d < 1.0) or !std.math.isFinite(max_d)) return .no;
    const p = m.apply(pts[0][0], pts[0][1]);
    if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return .skip;
    const rad = wdev * 0.5;
    const area = std.math.pi * rad * rad;
    const x_min = p[0] - rad;
    const x_max = p[0] + rad;
    const y_min = p[1] - rad;
    const y_max = p[1] + rad;
    const x0_f = @floor(x_min);
    const y0_f = @floor(y_min);
    if (!std.math.isFinite(x0_f) or !std.math.isFinite(y0_f) or x0_f < -1e9 or x0_f > 1e9 or y0_f < -1e9 or y0_f > 1e9) return .skip;
    const x0: i32 = @intFromFloat(x0_f);
    const y0: i32 = @intFromFloat(y0_f);
    const x1: i32 = @intFromFloat(@floor(x_max));
    const y1: i32 = @intFromFloat(@floor(y_max));
    const fx0 = if (x1 == x0) 1.0 else std.math.clamp((@as(f64, @floatFromInt(x1)) - x_min) / wdev, 0.0, 1.0);
    const fx1 = 1.0 - fx0;
    const fy0 = if (y1 == y0) 1.0 else std.math.clamp((@as(f64, @floatFromInt(y1)) - y_min) / wdev, 0.0, 1.0);
    const fy1 = 1.0 - fy0;
    const base_a = area * alpha;
    var a = [4]f32{
        @floatCast(std.math.clamp(base_a * fx0 * fy0, 0.0, 1.0)),
        @floatCast(std.math.clamp(base_a * fx1 * fy0, 0.0, 1.0)),
        @floatCast(std.math.clamp(base_a * fx0 * fy1, 0.0, 1.0)),
        @floatCast(std.math.clamp(base_a * fx1 * fy1, 0.0, 1.0)),
    };
    var full_cov = alpha >= 1.0 and x_min >= @as(f64, @floatFromInt(box.x0)) and x_max <= @as(f64, @floatFromInt(box.x1)) and
        y_min >= @as(f64, @floatFromInt(box.y0)) and y_max <= @as(f64, @floatFromInt(box.y1));
    inline for (0..4) |q| {
        const px = x0 + @as(i32, @intCast(q & 1));
        const py = y0 + @as(i32, @intCast(q >> 1));
        if (px < box.x0 or px >= box.x1 or py < box.y0 or py >= box.y1) {
            a[q] = 0;
        } else if (clip_mask) |mk| {
            const mv = mk.at(px, py);
            if (a[q] > 0 and mv != 255) full_cov = false;
            a[q] *= @as(f32, @floatFromInt(mv)) * (1.0 / 255.0);
        }
    }
    if (a[0] == 0 and a[1] == 0 and a[2] == 0 and a[3] == 0) return .skip;
    const sub: ?[3]f32 = if (full_cov and rad >= 0.095) .{ @floatCast(p[0] - x0_f), @floatCast(p[1] - y0_f), @floatCast(rad) } else null;
    return .{ .ok = .{ .x = x0, .y = y0, .a = a, .sub = sub } };
}

pub const PolySub = struct { x: i32, y: i32, a: [4]f32 };

/// Para polígonos opacos diminutos (`area < 1`), devuelve su descriptor subpíxel (`SPLAT_DOT_BIT`,
/// `a[3] = 1.0` = cuadrado) si cae por completo dentro de `box`, `clip_rect` y `clip_mask`.
pub fn tinyPolySub(x: f64, y: f64, area: f64, alpha: f64, box: IRect, clip_rect: ?Rect, clip_mask: ?*const canvas.Mask) ?PolySub {
    if (!(alpha >= 1.0 and area > 0 and area < 1.0 and std.math.isFinite(x) and std.math.isFinite(y))) return null;
    const half = @sqrt(area) * 0.5;
    // Admitir cuadrados hasta lado >= 1/16 px (semilado >= 0.03125): las teselaciones cubren el
    // 100 % de la rejilla 8×8, y cualquier cuadrado aislado entre centros hace fallback en `compositeDotSub`.
    if (!(half >= 0.03125)) return null;
    const x_min = x - half;
    const x_max = x + half;
    const y_min = y - half;
    const y_max = y + half;
    const x0_f = @floor(x_min);
    const y0_f = @floor(y_min);
    if (!std.math.isFinite(x0_f) or !std.math.isFinite(y0_f) or x0_f < -1e9 or x0_f > 1e9 or y0_f < -1e9 or y0_f > 1e9) return null;
    if (!(x_min >= @as(f64, @floatFromInt(box.x0)) and x_max <= @as(f64, @floatFromInt(box.x1)) and
        y_min >= @as(f64, @floatFromInt(box.y0)) and y_max <= @as(f64, @floatFromInt(box.y1)))) return null;
    if (clip_rect) |cr| {
        const eps = 1e-5;
        if (!(x_min >= cr.x0 - eps and x_max <= cr.x1 + eps and y_min >= cr.y0 - eps and y_max <= cr.y1 + eps)) return null;
    }
    const x0: i32 = @intFromFloat(x0_f);
    const y0: i32 = @intFromFloat(y0_f);
    if (clip_mask) |mk| {
        const x1: i32 = @intFromFloat(@floor(x_max));
        const y1: i32 = @intFromFloat(@floor(y_max));
        var py = y0;
        while (py <= y1) : (py += 1) {
            var px = x0;
            while (px <= x1) : (px += 1) {
                if (mk.at(px, py) != 255) return null;
            }
        }
    }
    return .{ .x = x0, .y = y0, .a = .{ @floatCast(x - x0_f), @floatCast(y - y0_f), @floatCast(half), 1.0 } };
}

/// Trazo de un único segmento diminuto (< 1 px de caja con grosor): misma fórmula que `strokeTiny`.
pub fn tinySegSplat(path: *const Path, m: Matrix, lw: f64, cap: raster.Cap, alpha: f64, box: IRect, clip_mask: ?*const canvas.Mask, clip_rect: ?Rect) DotSplat {
    const verbs = path.verbs.items;
    const pts = path.pts.items;
    if (pts.len != 2 or verbs.len != 2 or verbs[0] != .move or verbs[1] != .line) return .no;
    const wd = lw * m.maxScale();
    if (!(lw > 0) or !(wd < 1) or !std.math.isFinite(wd)) return .no;
    const a = m.apply(pts[0][0], pts[0][1]);
    const b = m.apply(pts[1][0], pts[1][1]);
    const lo0 = @min(a[0], b[0]);
    const hi0 = @max(a[0], b[0]);
    const lo1 = @min(a[1], b[1]);
    const hi1 = @max(a[1], b[1]);
    if (!(hi0 - lo0 + wd < 1) or !(hi1 - lo1 + wd < 1)) return .no;
    const len = std.math.hypot(pts[1][0] - pts[0][0], pts[1][1] - pts[0][1]);
    const caps: f64 = switch (cap) {
        .butt => 0,
        .round => std.math.pi / 4.0,
        .square => if (len > 0) 1 else 0,
    };
    const area = (len * lw + caps * lw * lw) * @abs(m.det());
    if (!(area > 0)) return .skip;
    const g = text.splatGeom((lo0 + hi0) / 2, (lo1 + hi1) / 2, area) orelse return .skip;
    var al = text.splatAlphas(g, area, alpha, box) orelse return .skip;
    if (clip_mask) |mk| {
        for (&al, 0..) |*v, i| {
            if (v.* > 0) v.* *= @as(f32, @floatFromInt(mk.at(g.x0 + @as(i32, @intCast(i & 1)), g.y0 + @as(i32, @intCast(i >> 1))))) * (1.0 / 255.0);
        }
    }
    if (al[0] == 0 and al[1] == 0 and al[2] == 0 and al[3] == 0) return .skip;
    var sub: ?[3]f32 = null;
    if (alpha >= 1.0 and cap == .round) {
        const cx = (lo0 + hi0) * 0.5;
        const cy = (lo1 + hi1) * 0.5;
        const len_dev = std.math.hypot(b[0] - a[0], b[1] - a[1]);
        if (len_dev <= 0.15 * wd) {
            const rad = @sqrt(area / std.math.pi);
            if (rad >= 0.095) {
                const x_min = cx - rad;
                const x_max = cx + rad;
                const y_min = cy - rad;
                const y_max = cy + rad;
                const x0_f = @floor(x_min);
                const y0_f = @floor(y_min);
                const ok_cr = if (clip_rect) |cr|
                    (x_min >= cr.x0 - 1e-5 and x_max <= cr.x1 + 1e-5 and y_min >= cr.y0 - 1e-5 and y_max <= cr.y1 + 1e-5)
                else
                    true;
                if (ok_cr and std.math.isFinite(x0_f) and std.math.isFinite(y0_f) and
                    x_min >= @as(f64, @floatFromInt(box.x0)) and x_max <= @as(f64, @floatFromInt(box.x1)) and
                    y_min >= @as(f64, @floatFromInt(box.y0)) and y_max <= @as(f64, @floatFromInt(box.y1)))
                {
                    const sx0: i32 = @intFromFloat(x0_f);
                    const sy0: i32 = @intFromFloat(y0_f);
                    var ok_mk = true;
                    if (clip_mask) |mk| {
                        const sx1: i32 = @intFromFloat(@floor(x_max));
                        const sy1: i32 = @intFromFloat(@floor(y_max));
                        var py = sy0;
                        while (py <= sy1) : (py += 1) {
                            var px = sx0;
                            while (px <= sx1) : (px += 1) {
                                if (mk.at(px, py) != 255) ok_mk = false;
                            }
                        }
                    }
                    if (ok_mk) {
                        sub = .{ @floatCast(cx - @as(f64, @floatFromInt(g.x0))), @floatCast(cy - @as(f64, @floatFromInt(g.y0))), @floatCast(rad) };
                        return .{ .ok = .{ .x = g.x0, .y = g.y0, .a = al, .sub = sub } };
                    }
                }
            }
        }
    }
    return .{ .ok = .{ .x = g.x0, .y = g.y0, .a = al, .sub = sub } };
}

test "interp: 16-bit dot splat accumulation avoids 8-bit stall" {
    const gpa = std.testing.allocator;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try stream.appendSlice(gpa, "1 J 0.24 w 0.72 0 0 RG\n");
    for (0..200) |_| try stream.appendSlice(gpa, "50.5 50.5 m 50.5 50.5 l S\n");

    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    var offsets: [5]usize = undefined;
    try pdf.appendSlice(gpa, "%PDF-1.4\n");
    offsets[1] = pdf.items.len;
    try pdf.appendSlice(gpa, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    offsets[2] = pdf.items.len;
    try pdf.appendSlice(gpa, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    offsets[3] = pdf.items.len;
    try pdf.appendSlice(gpa, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R /Resources << >> >>\nendobj\n");
    offsets[4] = pdf.items.len;
    var hdr: [64]u8 = undefined;
    const h = try std.fmt.bufPrint(&hdr, "4 0 obj\n<< /Length {d} >>\nstream\n", .{stream.items.len});
    try pdf.appendSlice(gpa, h);
    try pdf.appendSlice(gpa, stream.items);
    try pdf.appendSlice(gpa, "\nendstream\nendobj\n");
    const xref_off = pdf.items.len;
    try pdf.appendSlice(gpa, "xref\n0 5\n0000000000 65535 f \n");
    for (1..5) |i| {
        var line: [24]u8 = undefined;
        const l = try std.fmt.bufPrint(&line, "{d:0>10} 00000 n \n", .{offsets[i]});
        try pdf.appendSlice(gpa, l);
    }
    var trl: [96]u8 = undefined;
    const t = try std.fmt.bufPrint(&trl, "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});
    try pdf.appendSlice(gpa, t);

    const doc = try Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 100, 100);
    defer pix.deinit(gpa);

    const c_off = (49 * 100 + 50) * 4;
    const center = pix.data[c_off..][0..4];
    try std.testing.expect(@abs(@as(i32, center[0]) - 184) <= 1);
    try std.testing.expect(center[1] <= 1);
    try std.testing.expect(center[2] <= 1);
    try std.testing.expectEqual(@as(u8, 255), center[3]);

    const corner = pix.data[(5 * 100 + 5) * 4 ..][0..4];
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, corner);
}

test "interp: un fondo que acaba justo en el borde cubre la zona entera" {
    const ur = Rect{ .x0 = 0, .y0 = 0, .x1 = 1000, .y1 = 1000 };
    for (100..3000) |n| {
        const k = @as(f64, @floatFromInt(n)) / 1000;
        const px: i32 = @intCast(n);
        const reg = IRect{ .x0 = 0, .y0 = 0, .x1 = px, .y1 = px };
        for ([_]Matrix{ .{ .a = k, .d = -k, .f = @floatFromInt(n) }, .{ .a = k, .d = k }, .{ .b = k, .c = k, .a = 0, .d = 0 } }) |m| {
            try std.testing.expectEqual(raster.Coverage.full, Ctx.rectCoverage(ur, m, reg));
            // lo que falta de verdad, aunque sea poco, se nota
            const less = Rect{ .x0 = 0, .y0 = 0, .x1 = 1000 - 0.001 / k, .y1 = 1000 };
            try std.testing.expectEqual(raster.Coverage.partial, Ctx.rectCoverage(less, m, reg));
        }
    }
}

test "la página no se estira al redondear sus medidas" {
    var page = std.mem.zeroInit(docm.PageInfo, .{});
    page.crop = .{ 0, 0, 612, 792 };
    const m = Renderer.pageMatrix(page, 767, 992); // 766,5 de ancho
    try std.testing.expectApproxEqAbs(@as(f64, 992.0 / 792.0), m.a, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -992.0 / 792.0), m.d, 1e-12);
    // si se pide estirada, se estira
    try std.testing.expectApproxEqAbs(@as(f64, 2), Renderer.pageMatrix(page, 1224, 792).a, 1e-12);
}

test "loadColorSpace cachea arrays directos de recursos y resMayHaveBlend inspecciona Pattern" {
    const gpa = std.testing.allocator;
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << " ++
        "/ColorSpace << /CS1 [/Indexed /DeviceRGB 1 <FF000000FF00>] >> " ++
        "/Pattern << /P1 4 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10 " ++
        "/Resources << /ExtGState << /G1 << /BM /Multiply >> >> >> /Length 0 >> stream\n\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const doc = try Doc.openMemory(gpa, pdf);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();

    const res_cs = doc.getDictKey(page.resources, "ColorSpace").getDict();
    const cs1 = r.loadColorSpace(.{ .name = "CS1" }, res_cs);
    const cs2 = r.loadColorSpace(.{ .name = "CS1" }, res_cs);
    try std.testing.expectEqual(cs1, cs2);
    try std.testing.expectEqual(@as(usize, 1), r.cspaces_direct.count());
    try std.testing.expect(Ctx.resMayHaveBlend(&r, page.resources));
}

test "min165: mosaico dentro de grupo dentro de otro mosaico no desaparece y puntos 0.12pt son visibles" {
    const gpa = std.testing.allocator;
    // 1) Mosaico exterior (P1) -> Grupo transparencia (G1) -> Mosaico interior (P2)
    const pdf1 =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 80 80] /Contents 4 0 R /Resources << /Pattern << /P1 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 31 >> stream\n/Pattern cs /P1 scn 0 0 80 80 re f\nendstream endobj\n" ++
        "5 0 obj << /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 40 40] /XStep 40 /YStep 40 " ++
        "/Resources << /XObject << /G1 6 0 R >> >> /Length 7 >> stream\n/G1 Do\nendstream endobj\n" ++
        "6 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 40 40] /Group << /S /Transparency /I true >> " ++
        "/Resources << /Pattern << /P2 7 0 R >> >> /Length 31 >> stream\n/Pattern cs /P2 scn 0 0 40 40 re f\nendstream endobj\n" ++
        "7 0 obj << /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10 " ++
        "/Resources << >> /Length 25 >> stream\n1 0 0 rg 0 0 10 10 re f\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    {
        const doc = try Doc.openMemory(gpa, pdf1);
        defer doc.close();
        const page = try doc.getPage(0);
        var r = Renderer.init(gpa, doc);
        defer r.deinit();
        var pix = try r.renderPage(page, 80, 80);
        defer pix.deinit(gpa);
        // El centro debe ser rojo (255, 0, 0), no blanco (255, 255, 255)
        const off = (40 * 80 + 40) * 4;
        try std.testing.expect(pix.data[off] > 240);
        try std.testing.expect(pix.data[off + 1] < 20);
        try std.testing.expect(pix.data[off + 2] < 20);
    }

    // 2) 5000 cuadraditos de 0.12 pt justo entre centros de la rejilla 8x8 (50.125, 50.125): no desaparecen
    var strm: std.ArrayList(u8) = .empty;
    defer strm.deinit(gpa);
    try strm.appendSlice(gpa, "0 0 0 rg\n");
    for (0..5000) |_| {
        try strm.appendSlice(gpa, "50.065 50.065 0.12 0.12 re f\n");
    }
    var pdf2: std.ArrayList(u8) = .empty;
    defer pdf2.deinit(gpa);
    try pdf2.appendSlice(gpa, "%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R /Resources << >> >> endobj\n");
    var hdr: [64]u8 = undefined;
    try pdf2.appendSlice(gpa, try std.fmt.bufPrint(&hdr, "4 0 obj << /Length {d} >> stream\n", .{strm.items.len}));
    try pdf2.appendSlice(gpa, strm.items);
    try pdf2.appendSlice(gpa, "\nendstream endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n");
    {
        const doc = try Doc.openMemory(gpa, pdf2.items);
        defer doc.close();
        const page = try doc.getPage(0);
        var r = Renderer.init(gpa, doc);
        defer r.deinit();
        var pix = try r.renderPage(page, 100, 100);
        defer pix.deinit(gpa);
        const off = (49 * 100 + 50) * 4;
        // Debe haber tinta negra visible (<< 255), no desaparecer a 255
        try std.testing.expect(pix.data[off] < 100);
    }

    // 3) SMask sin presupuesto restante no quita la máscara (tapa con `outside` = 0 en Alpha)
    const pdf3 =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 32 32] /Contents 4 0 R /Resources << /ExtGState << /GS1 << /SMask << /Type /Mask /S /Alpha /G 5 0 R >> >> >> >> >> endobj\n" ++
        "4 0 obj << /Length 31 >> stream\n/GS1 gs 1 0 0 rg 0 0 32 32 re f\nendstream endobj\n" ++
        "5 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 32 32] /Group << /S /Transparency >> /Length 0 >> stream\n\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    {
        const doc = try Doc.openMemory(gpa, pdf3);
        defer doc.close();
        const page = try doc.getPage(0);
        var r = Renderer.init(gpa, doc);
        defer r.deinit();
        var pix = try Pixmap.init(gpa, .{ .x1 = 32, .y1 = 32 });
        defer pix.deinit(gpa);
        pix.fill(.{ 255, 255, 255, 255 });
        r.smasks_left = 0;
        var ctx = Ctx.init(&r, &pix, page.resources, Renderer.pageMatrix(page, 32, 32));
        defer ctx.finish();
        ctx.gs.clip_box = pix.r;
        const cobj = doc.getDictKey(page.dict, "Contents");
        try ctx.run(r.getContent(cobj.stream));
        // Al estar sin presupuesto, la máscara Alpha devuelve outside=0 y NO revela el rectángulo rojo
        const off = (16 * 32 + 16) * 4;
        try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, pix.data[off..][0..4]);
    }
}

test "point_blend: diferencia puntual sobre franjas subpíxel evita sesgo de pre-promediado" {
    const gpa = std.testing.allocator;
    // Hoja 100×100 con mitad izquierda blanca (1,1,1) y mitad derecha negra (0,0,0).
    // El grupo raíz dibuja dos copias idénticas con /BM /Difference: punto a punto |c - c| = 0
    // (negro en todo el cuadrado), mientras que promediar a gris 0.5 antes de mezclar daría
    // resultados erróneos si una copia se desplaza o atenúa; además verifica 0 fugas y presupuesto.
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] /Contents 4 0 R /Resources << /XObject << /Top 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 28 >> stream\n0.16 0 0 0.16 0 0 cm /Top Do\nendstream endobj\n" ++
        "5 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true /CS /DeviceRGB >> " ++
        "/Resources << /XObject << /Leaf 6 0 R >> /ExtGState << /GD << /BM /Difference >> >> >> /Length 31 >> stream\nq /Leaf Do Q q /GD gs /Leaf Do Q\nendstream endobj\n" ++
        "6 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true /CS /DeviceRGB >> " ++
        "/Resources << >> /Length 49 >> stream\n1 1 1 rg 0 0 50 100 re f 0 0 0 rg 50 0 50 100 re f\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const doc = try Doc.openMemory(gpa, pdf);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 16, 16);
    defer pix.deinit(gpa);
    // Difference(c, c) = 0 en toda la zona (8, 8)
    const off = (8 * 16 + 8) * 4;
    try std.testing.expect(pix.data[off] <= 2);
    try std.testing.expect(pix.data[off + 1] <= 2);
    try std.testing.expect(pix.data[off + 2] <= 2);
}

test "interp: RLE de q/Q y /DefaultRGB (ISO 32000 §8.6.5.6)" {
    const gpa = std.testing.allocator;
    // 5000 q idénticos (> MAX_Q_DEPTH) seguidos de cambio de color y Q deben restaurar el color previo,
    // y /DefaultRGB debe sustituir a /DeviceRGB (rg).
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "0 0 0 rg ");
    for (0..5000) |_| try buf.appendSlice(gpa, "q ");
    try buf.appendSlice(gpa, "1 1 1 rg Q 0 0 16 16 re f ");
    for (0..4999) |_| try buf.appendSlice(gpa, "Q ");

    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    try pdf.appendSlice(gpa, "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] /Contents 4 0 R " ++
        "/Resources << /ColorSpace << /DefaultRGB [/DeviceN [/X /Y /Z] /DeviceRGB 5 0 R] >> >> >> endobj\n");
    try pdf.writer(gpa).print("4 0 obj << /Length {d} >> stream\n", .{buf.items.len});
    try pdf.appendSlice(gpa, buf.items);
    try pdf.appendSlice(gpa, "\nendstream endobj\n" ++
        "5 0 obj << /FunctionType 4 /Domain [0 1 0 1 0 1] /Range [0 1 0 1 0 1] /Length 21 >> stream\n" ++
        "{ pop pop pop 0 1 0 }\nendstream endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n");

    const doc = try Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 16, 16);
    defer pix.deinit(gpa);
    const off = (8 * 16 + 8) * 4;
    // Debe pintar verde (0, 255, 0) gracias a /DefaultRGB + restauración exacta tras 5000 q
    try std.testing.expectEqual(@as(u8, 0), pix.data[off]);
    try std.testing.expectEqual(@as(u8, 255), pix.data[off + 1]);
    try std.testing.expectEqual(@as(u8, 0), pix.data[off + 2]);
}

test "interp: 350 grupos de transparencia aislados anidados sin desbordar pila" {
    const gpa = std.testing.allocator;
    const N: usize = 350;
    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    const w = pdf.writer(gpa);
    try w.print("%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] /Contents 4 0 R " ++
        "/Resources << /XObject << /F0 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 7 >> stream\n/F0 Do\nendstream endobj\n", .{});
    // Cadena de N grupos aislados anidados: F0 -> F1 -> ... -> F{N-1}
    for (0..N) |i| {
        const obj_id = 5 + i;
        if (i + 1 < N) {
            try w.print("{d} 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 16 16] " ++
                "/Group << /S /Transparency /I true >> " ++
                "/Resources << /XObject << /F {d} 0 R >> >> /Length 6 >> stream\n/F Do\nendstream endobj\n", .{ obj_id, obj_id + 1 });
        } else {
            try w.print("{d} 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 16 16] " ++
                "/Group << /S /Transparency /I true >> /Length 21 >> stream\n0 1 0 rg 0 0 16 16 re f\nendstream endobj\n", .{obj_id});
        }
    }
    try w.print("trailer << /Root 1 0 R >>\n%%EOF\n", .{});

    const doc = try Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 16, 16);
    defer pix.deinit(gpa);
    const off = (8 * 16 + 8) * 4;
    try std.testing.expectEqual(@as(u8, 0), pix.data[off]);
    try std.testing.expectEqual(@as(u8, 255), pix.data[off + 1]);
    try std.testing.expectEqual(@as(u8, 0), pix.data[off + 2]);
}

test "interp: ClipEdgeScope evita conflación en W* f* y no fuga con q sin cerrar" {
    const gpa = std.testing.allocator;
    // Fondo rojo (255,0,0), recorte diagonal con W* f* en blanco (255,255,255) y relleno verde (0,255,0):
    // sin conflación, en los píxeles de la diagonal (x == y, m ≈ 0.5) el canal azul debe ser 0 (no ~64).
    // Además deja un segundo `q` con recorte abierto al final del flujo para verificar Ctx.finish().
    const stream =
        "1 0 0 rg 0 0 16 16 re f\n" ++
        "q\n" ++
        "1 1 1 rg 0 0 m 16 0 l 16 16 l h W* f*\n" ++
        "0 1 0 rg 0 0 16 16 re f\n" ++
        "Q\n" ++
        "q\n" ++
        "0 0 m 8 0 l 8 8 l h W n\n" ++
        "q 0 0 1 rg 0 0 4 4 re f Q\n" ++
        "0 1 0 rg 0 0 8 8 re f\n";
    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    try pdf.writer(gpa).print(
        "%PDF-1.4\n" ++
            "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
            "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
            "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 16 16] /Contents 4 0 R >> endobj\n" ++
            "4 0 obj << /Length {d} >> stream\n{s}endstream endobj\n" ++
            "trailer << /Root 1 0 R >>\n%%EOF\n",
        .{ stream.len, stream },
    );

    const doc = try Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 16, 16);
    defer pix.deinit(gpa);
    // En (12, 3) (diagonal superior derecha x + y = 15 en dispositivo), m = 0.5 exacto entre rojo y verde:
    // canal azul debe ser 0 (cero halo blanco de W* f*).
    const off = (3 * 16 + 12) * 4;
    try std.testing.expect(pix.data[off + 2] <= 2);
    try std.testing.expect(pix.data[off] >= 120 and pix.data[off] <= 135);
    try std.testing.expect(pix.data[off + 1] >= 120 and pix.data[off + 1] <= 135);
}

test "interp: accumReducedIdx4 acumula paleta u16 exacta sin tramado" {
    const pal = [_]@Vector(4, f32){
        .{ 0, 0, 0, 0 },
        .{ 100.0, 200.0, 50.0, 255.0 },
        .{ 200.0, 40.0, 150.0, 255.0 },
    };
    // 2 píxeles de ancho (32 muestras u16 por fila × 4 filas):
    // píxel 0: uniforme índice 1 (64 muestras -> 64 * pal[1])
    // píxel 1: mitad índice 1 y mitad índice 2 por fila (32 * pal[1] + 32 * pal[2])
    var buf: [4 * 32]u16 = undefined;
    for (0..4) |ry| {
        const row = buf[ry * 32 ..][0..32];
        @memset(row[0..16], 1);
        @memset(row[16..24], 1);
        @memset(row[24..32], 2);
    }
    var acc = [_][4]f32{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } };
    Renderer.accumReducedIdx4(&buf, 32, 2, &pal, &acc);
    try std.testing.expectApproxEqAbs(@as(f32, 6400.0), acc[0][0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 12800.0), acc[0][1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 3200.0), acc[0][2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 9600.0), acc[1][0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 7680.0), acc[1][1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6400.0), acc[1][2], 0.01);
}

test "interp: runWindow lookahead BT..ET respeta gs translúcido y evita knockout en BT opaco" {
    const gpa = std.testing.allocator;
    // Página corta (< 32 KB -> usa runWindow) con /GS1 translúcido en /Resources y un Type 3 d1.
    // Primer BT opaco (sin /GS1): debe dibujar sólido negro sin activar text_ko_full innecesario.
    // Segundo BT con /GS1 dentro: dos rectángulos solapados en mismo BT con /TK true deben
    // mantener alfa 0.5 uniforme (knockout activo), no 0.75 en el solape.
    const cs =
        "BT /F3 10 Tf 1 0 0 1 2 2 Tm (A) Tj ET\n" ++
        "BT /GS1 gs /F3 10 Tf 1 0 0 1 20 2 Tm (A) Tj 1 0 0 1 20 2 Tm (A) Tj ET\n";
    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    try pdf.writer(gpa).print(
        "%PDF-1.4\n" ++
            "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
            "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
            "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 40 20] /Contents 4 0 R " ++
            "/Resources << /ExtGState << /GS1 << /ca 0.5 /CA 0.5 /TK true >> >> /Font << /F3 5 0 R >> >> >> endobj\n" ++
            "4 0 obj << /Length {d} >> stream\n{s}endstream endobj\n" ++
            "5 0 obj << /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] " ++
            "/FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /A 6 0 R >> " ++
            "/Encoding << /Type /Encoding /Differences [65 /A] >> /FirstChar 65 /LastChar 65 /Widths [1000] >> endobj\n" ++
            "6 0 obj << /Length 36 >> stream\n1000 0 0 0 1000 1000 d1 0 0 1000 1000 re f\nendstream endobj\n" ++
            "trailer << /Root 1 0 R >>\n%%EOF\n",
        .{ cs.len, cs },
    );
    const doc = try Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    const page = try doc.getPage(0);
    var r = Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(page, 40, 20);
    defer pix.deinit(gpa);
    // Primer glifo opaco en (6, 12): negro sólido (0, 0, 0)
    const p1 = (12 * 40 + 6) * 4;
    try std.testing.expectEqual(@as(u8, 0), pix.data[p1]);
    // Segundo glifo solapado con /GS1 (ca=0.5, TK=true) en (25, 12): gris ~128 (knockout evita doble oscurecimiento ~64)
    const p2 = (12 * 40 + 25) * 4;
    try std.testing.expect(pix.data[p2] >= 120 and pix.data[p2] <= 136);
}
