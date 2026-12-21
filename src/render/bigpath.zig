//! Paths gigantes en flujo. Cuando un path pasa de SPILL_PTS puntos deja de guardarse entero: sus
//! segmentos salen por bloques (sin copias por crecimiento) hacia acumuladores del tamaño de la
//! región o hacia un almacén por trozos.
//!
//! El operador de pintado (S, f, f*, B, W n...) no se conoce hasta el final, pero mientras se
//! construye el path el estado gráfico no cambia. Lo decide el primer bloque:
//!  - acumuladores, si sus segmentos son cortos, el trazo es fino (raster.thinStroke) y el relleno
//!    liso y sin recorte convexo: tinta del trazo fino, área con signo del relleno (como
//!    raster.fill, por bandas de 32 filas) y, si el path es una nube de agujas, su tinta (como
//!    raster.fillNeedles). Cada píxel suma lo mismo y en el mismo orden que con el path entero.
//!  - almacén, en otro caso: los bloques se guardan tal cual y al pintar se rehace el path (lo
//!    mismo que sin esto, menos la holgura del crecimiento). Si es una nube de agujas, su tinta
//!    se acumula a la vez y su relleno no necesita rehacerlo.
//! Los bloques se procesan en un hilo propio mientras el intérprete sigue leyendo, por rondas de
//! varios bloques: mientras las bandas suman los de una ronda (cada banda, los suyos en orden),
//! se preparan los de la siguiente. Un bloque suele ocupar una franja estrecha de la página, así
//! que con varios a la vez trabajan más bandas.
const std = @import("std");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const parallel = @import("../parallel.zig");
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const Path = geom.Path;
const Verb = geom.Verb;
const Allocator = std.mem.Allocator;

/// Puntos a partir de los que un path va por bloques (y tamaño de cada bloque).
pub const SPILL_PTS: usize = 1 << 15;
/// Filas por banda: las de raster.fill y raster.fillNeedles (el recorte de cada arista a su banda
/// forma parte del redondeo).
const BH: usize = 32;
/// Longitud media (px) de los segmentos del primer bloque por debajo de la cual compensa acumular
/// el trazo y el relleno a la vez (con segmentos largos, cada uno costaría demasiado).
const CHEAP_PX: f64 = 8;

/// Estado gráfico al empezar (no cambia mientras se construye el path).
pub const Params = struct {
    m: Matrix,
    /// recorte ∩ lienzo
    region: IRect,
    /// ancho del trazo en dispositivo
    wdev: f64,
    cap: raster.Cap = .butt,
    /// el trazo iría por raster.thinStroke
    thin_ok: bool,
    /// relleno y recorte reproducibles con el acumulador de área (liso, sin recorte convexo,
    /// sin muestreo por centro ni grabación)
    area_ok: bool,
    /// el relleno probaría raster.fillNeedles
    needle_ok: bool,
};

pub const Mode = enum { undecided, eager, store };

/// tiempos (ns) con ZPDF_PROF: espera del intérprete, preparación de bloques (suma de tareas),
/// rondas de bandas
pub var prof_wait: i128 = 0;
pub var prof_prep = std.atomic.Value(u64).init(0);
pub var prof_bands: i128 = 0;

/// Filas por banda del trazo fino: su suma por píxel no depende de la banda, y las de 8 filas
/// reparten mejor un bloque (que suele ocupar una franja estrecha de la página).
const TBH: usize = 8;
/// Bloques en cola como mucho: los que suman sus bandas, los que se preparan y los que esperan.
const QCAP: usize = 24;
/// Bloques por ronda como mucho.
const KMAX: usize = 8;
/// Bloques sin preparar que el hilo espera a tener antes de empezar una ronda (salvo con la
/// cola llena o al acabar el path): una ronda de un solo bloque da trabajo a muy pocas bandas.
const KMIN: usize = 4;

const Thin = struct {
    acc: []f32,
    rows: []u8,
    /// por banda de TBH filas: le toca algo en la ronda
    mark: []u8,
    base: raster.ThinAcc,
    /// estado al final del último bloque preparado (punto actual e inicio del subtrayecto)
    st: raster.ThinChunk = .{},
};

const Area = struct {
    /// (w + 2) × h, como fillBand
    acc: []f32,
    rmin: []u32,
    rmax: []u32,
    /// contadores (caja, subtrayectos, área, perímetro) de todo el path; sus aristas son las del
    /// bloque que se prepara
    edges: raster.Edges = .{},
    /// estado del constructor al final del último bloque preparado
    eb: raster.EdgeBuilder = undefined,
    nlines: usize = 0,
};

/// celdas de descarte al final del búfer de cada banda de agujas (una por carril y suma)
const NDUM: usize = 16;
/// trozos como mucho de una banda de agujas, y celdas reservadas por trozo para sus descartes
/// (las de dos trozos, en líneas de caché distintas: si no, los hilos se pelearían por ellas)
const MAX_SPLIT: usize = BH / MIN_ROWS;
const DUM_STRIDE: usize = 32;
/// celdas de descarte de cada banda
const DUM_BAND: usize = MAX_SPLIT * DUM_STRIDE;
/// filas mínimas de cada trozo de una banda de agujas repartida
const MIN_ROWS: usize = 4;

/// Tarea de agujas: filas [r0, r1) de la banda.
const NTask = struct {
    band: u32,
    part: u16,
    r0: u16,
    r1: u16,
    load: f32,
    fn heavier(_: void, a: NTask, c: NTask) bool {
        return a.load > c.load;
    }
};

const Ndl = struct {
    /// por banda: BH·w celdas y DUM_BAND de descarte al final
    buf: []f32,
};

/// Partes (cortadas en un moveto) en que se construyen a la vez las aristas de un bloque.
const AREA_PARTS = 4;
/// Bandas como mucho que puede tocar una parte para no repartir sus aristas por bandas: cada
/// banda las recorre todas (descarta las que no la tocan con la misma prueba de siempre) y se
/// ahorra hacer los índices, que cuesta más que ese recorrido si la parte ocupa pocas filas.
const DIRECT_BANDS: usize = 3;

/// Aristas de una parte de un bloque: sus contadores, y para cada banda los índices (en orden)
/// de las que pueden tocarla.
const AreaPart = struct {
    edges: raster.Edges = .{},
    loff: std.ArrayList(u32) = .empty,
    lidx: std.ArrayList(u32) = .empty,
    /// verbos [v0, v1) y primer punto
    v0: usize = 0,
    v1: usize = 0,
    p0: usize = 0,
    /// estado del constructor al final (la última parte sigue en el bloque siguiente)
    end: raster.EdgeBuilder = undefined,
    /// sin índices por banda: cada banda de [b0, b1] recorre todas las aristas (ver DIRECT_BANDS)
    direct: bool = false,
    b0: usize = 0,
    b1: usize = 0,
    /// cerrar el último subtrayecto al acabar (la siguiente parte o el bloque siguiente empieza en .move)
    close_end: bool = false,

    fn deinit(ap: *AreaPart, gpa: Allocator) void {
        ap.edges.deinit(gpa);
        ap.loff.deinit(gpa);
        ap.lidx.deinit(gpa);
    }
};

/// Un bloque preparado: sus trozos del trazo fino, aristas y agujas, y para cada banda los
/// índices (en orden) de las agujas que pueden tocarla.
const Prep = struct {
    blk: Path = .{},
    chunks: std.ArrayList(raster.ThinChunk) = .empty,
    ap: [AREA_PARTS]AreaPart = .{ .{}, .{}, .{}, .{} },
    nparts: usize = 0,
    needles: std.ArrayList(Needle) = .empty,
    noff: std.ArrayList(u32) = .empty,
    nidx: std.ArrayList(u32) = .empty,
    /// trabajo estimado de las agujas en cada banda (pasos y un fijo por aguja)
    nload: std.ArrayList(f32) = .empty,
    do_thin: bool = false,
    do_ndl: bool = false,
    /// estado final del trazo fino de este bloque (y si empezó independiente por empezar en .move)
    thin_end: raster.ThinChunk = .{},
    thin_indep: bool = false,

    fn deinitData(q: *Prep, gpa: Allocator) void {
        q.chunks.deinit(gpa);
        for (&q.ap) |*ap| ap.deinit(gpa);
        q.needles.deinit(gpa);
        q.noff.deinit(gpa);
        q.nidx.deinit(gpa);
        q.nload.deinit(gpa);
    }
};

pub const Big = struct {
    gpa: Allocator,
    p: Params,
    mode: Mode = .undecided,
    w: usize,
    h: usize,
    nb: usize,
    thin: ?Thin = null,
    area: ?Area = null,
    ndl: ?Ndl = null,
    /// pila persistente para descomponer agujas con puentes entre bloques
    ndl_stk: std.ArrayList([2]f64) = .empty,
    /// algún bloque ya preparado no es una nube de agujas (se suelta en un punto seguro)
    ndl_broken: bool = false,
    /// bloques guardados (modo almacén)
    store: std.ArrayList(Path) = .empty,
    nverbs: usize = 0,
    // cola de bloques para el hilo: los primeros `nprep`, ya preparados, suman sus bandas en la
    // ronda siguiente; a la vez (como tareas del mismo reparto) se preparan los que les siguen
    mu: std.Thread.Mutex = .{},
    cv: std.Thread.Condition = .{},
    slots: [QCAP]Prep = [_]Prep{.{}} ** QCAP,
    head: usize = 0,
    n: usize = 0,
    /// (solo lo toca quien procesa la cola)
    nprep: usize = 0,
    /// el path está completo: no hay que esperar a juntar más bloques
    finishing: bool = false,
    quit: bool = false,
    failed: bool = false,
    thread: ?std.Thread = null,
    spares: std.ArrayList(Path) = .empty,
    /// tareas de agujas de la ronda: banda y filas
    ntasks: std.ArrayList(NTask) = .empty,
    /// bandas con algo que sumar en la ronda: las del trazo fino y las del relleno
    tbands: std.ArrayList(u32) = .empty,
    abands: std.ArrayList(u32) = .empty,

    pub fn create(gpa: Allocator, p: Params) !*Big {
        const b = try gpa.create(Big);
        const w = p.region.w();
        const h = p.region.h();
        b.* = .{ .gpa = gpa, .p = p, .w = w, .h = h, .nb = (h + BH - 1) / BH };
        return b;
    }

    pub fn destroy(b: *Big) void {
        b.stopThread();
        const gpa = b.gpa;
        if (b.thin) |*t| {
            gpa.free(t.acc);
            gpa.free(t.rows);
            gpa.free(t.mark);
        }
        if (b.area) |*a| {
            gpa.free(a.acc);
            gpa.free(a.rmin);
            a.edges.deinit(gpa);
        }
        b.dropNeedles();
        b.ndl_stk.deinit(gpa);
        for (b.store.items) |*q| q.deinit(gpa);
        b.store.deinit(gpa);
        for (&b.slots, 0..) |*q, i| {
            if (b.slotFull(i)) q.blk.deinit(gpa);
            q.deinitData(gpa);
        }
        for (b.spares.items) |*q| q.deinit(gpa);
        b.spares.deinit(gpa);
        b.ntasks.deinit(gpa);
        b.tbands.deinit(gpa);
        b.abands.deinit(gpa);
        gpa.destroy(b);
    }

    fn slotFull(b: *const Big, i: usize) bool {
        return (i + QCAP - b.head) % QCAP < b.n;
    }

    fn stopThread(b: *Big) void {
        const th = b.thread orelse return;
        b.mu.lock();
        b.quit = true;
        b.cv.broadcast();
        b.mu.unlock();
        th.join();
        b.thread = null;
    }

    fn dropNeedles(b: *Big) void {
        if (b.ndl) |*nd| b.gpa.free(nd.buf);
        b.ndl = null;
    }

    /// Saca de `path` lo construido hasta su último subtrayecto (que sigue en `path`: un moveto,
    /// re o h que venga después lo trata igual que con el path entero) y lo manda a procesar.
    pub fn spill(b: *Big, path: *Path) !void {
        const v = path.verbs.items;
        // corte: en el último moveto (si no es el primero)
        var k = v.len;
        var tail_pts: usize = 0;
        var at_move = false;
        while (k > 0) {
            k -= 1;
            tail_pts += nPts(v[k]);
            if (v[k] == .move) {
                at_move = true;
                break;
            }
        }
        var sv: usize = undefined;
        var sp: usize = undefined;
        if (at_move and k > 0) {
            sv = k;
            sp = path.pts.items.len - tail_pts;
        } else {
            // un solo subtrayecto enorme: todo; un cierre final se queda (otro h no se repite)
            sv = if (v.len > 0 and v[v.len - 1] == .close) v.len - 1 else v.len;
            sp = path.pts.items.len;
        }
        if (sv == 0) return;
        if (b.thread == null) {
            b.thread = std.Thread.spawn(.{ .stack_size = parallel.STACK }, workerMain, .{b}) catch null;
        }
        const tw = std.time.nanoTimestamp();
        b.mu.lock();
        // sin hilo, la cola está vacía (la procesa este mismo hilo, abajo)
        while (b.n == QCAP and b.thread != null and !b.failed) b.cv.wait(&b.mu);
        const failed = b.failed;
        var nxt = b.spares.pop() orelse Path{};
        b.mu.unlock();
        prof_wait += std.time.nanoTimestamp() - tw;
        if (failed) {
            nxt.deinit(b.gpa);
            return error.OutOfMemory;
        }
        nxt.verbs.clearRetainingCapacity();
        nxt.pts.clearRetainingCapacity();
        errdefer nxt.deinit(b.gpa);
        try nxt.verbs.ensureTotalCapacity(b.gpa, @max(v.len - sv, SPILL_PTS + SPILL_PTS / 4));
        try nxt.pts.ensureTotalCapacity(b.gpa, @max(path.pts.items.len - sp, SPILL_PTS + 64));
        nxt.verbs.appendSliceAssumeCapacity(v[sv..]);
        nxt.pts.appendSliceAssumeCapacity(path.pts.items[sp..]);
        path.verbs.items.len = sv;
        path.pts.items.len = sp;
        const blk = Path{ .verbs = path.verbs, .pts = path.pts };
        // el path sigue con el resto (punto actual e inicio no cambian)
        path.verbs = nxt.verbs;
        path.pts = nxt.pts;
        b.nverbs += sv;
        b.mu.lock();
        const s = (b.head + b.n) % QCAP;
        b.slots[s].blk = blk;
        b.n += 1;
        b.cv.broadcast();
        b.mu.unlock();
        if (b.thread == null) {
            // sin hilo: aquí mismo
            b.drain() catch {
                b.failed = true;
                return error.OutOfMemory;
            };
        }
    }

    /// Sin hilo: procesa toda la cola (una ronda prepara y la siguiente suma).
    fn drain(b: *Big) !void {
        while (b.n > 0) try b.round(b.nprep, @min(b.n - b.nprep, KMAX));
    }

    /// ¿Hay ronda que hacer? (con el cerrojo)
    fn canRound(b: *const Big) bool {
        return b.n - b.nprep >= KMIN or (b.nprep >= KMIN and b.n > b.nprep) or b.n == QCAP or (b.finishing and b.n > 0);
    }

    fn workerMain(b: *Big) void {
        while (true) {
            b.mu.lock();
            while (!b.quit and !b.canRound()) b.cv.wait(&b.mu);
            const stop = b.quit;
            const na = b.nprep;
            const nk = @min(b.n - na, KMAX);
            b.mu.unlock();
            if (stop) break;
            b.round(na, nk) catch {
                b.mu.lock();
                b.failed = true;
                // la cola se vacía (sin procesar): nadie espera en vano
                for (0..b.n) |k| {
                    const s = (b.head + k) % QCAP;
                    b.slots[s].blk.deinit(b.gpa);
                    b.slots[s].blk = .{};
                }
                b.n = 0;
                b.nprep = 0;
                b.cv.broadcast();
                b.mu.unlock();
                break;
            };
        }
    }

    /// Una ronda sobre la cola: suma los `na` primeros bloques (ya preparados), que salen de
    /// ella, y prepara los `nk` siguientes.
    fn round(b: *Big, na: usize, nk: usize) !void {
        var sum: [KMAX]*Prep = undefined;
        var prep: [KMAX]*Prep = undefined;
        for (0..na) |i| sum[i] = &b.slots[(b.head + i) % QCAP];
        for (0..nk) |i| prep[i] = &b.slots[(b.head + na + i) % QCAP];
        try b.runRound(sum[0..na], prep[0..nk]);
        b.mu.lock();
        defer b.mu.unlock();
        for (sum[0..na]) |q| {
            const blk = q.blk;
            q.blk = .{};
            b.recycle(blk);
        }
        b.head = (b.head + na) % QCAP;
        b.n -= na;
        b.nprep = nk;
        b.cv.broadcast();
    }

    /// Bloque ya procesado: al almacén o de vuelta como búfer libre.
    fn recycle(b: *Big, blk: Path) void {
        var q = blk;
        if (b.mode == .store) {
            b.store.append(b.gpa, q) catch {
                q.deinit(b.gpa);
                b.failed = true;
            };
            return;
        }
        q.verbs.clearRetainingCapacity();
        q.pts.clearRetainingCapacity();
        b.spares.append(b.gpa, q) catch q.deinit(b.gpa);
    }

    /// Al pintar: espera al hilo, procesa lo que queda en `path` (que no cambia) y cierra el
    /// último subtrayecto del relleno.
    pub fn finishBuild(b: *Big, path: *const Path) !void {
        b.mu.lock();
        b.finishing = true;
        b.cv.broadcast();
        while (b.n > 0 and !b.failed) b.cv.wait(&b.mu);
        const failed = b.failed;
        b.mu.unlock();
        b.stopThread();
        if (failed) return error.OutOfMemory;
        var last = Prep{};
        defer last.deinitData(b.gpa);
        const one = [1]*Prep{&last};
        if (path.verbs.items.len > 0) {
            last.blk = path.*;
            defer last.blk = .{};
            try b.runRound(&.{}, &one);
            try b.runRound(&one, &.{});
            b.nverbs += path.verbs.items.len;
        }
        last.do_thin = false;
        last.do_ndl = false;
        last.nparts = 0;
        if (b.area) |*a| {
            // cierre del último subtrayecto
            const cp = &last.ap[0];
            cp.edges.reset();
            a.eb.e = &cp.edges;
            const r = a.eb.finish();
            a.eb.e = &a.edges;
            try r;
            cp.direct = false;
            try b.bucketPart(cp);
            b.addStats(cp);
            if (cp.edges.lines.items.len > 0) {
                last.nparts = 1;
                try b.runRound(&one, &.{});
                last.nparts = 0;
            }
        }
        if (b.ndl != null and !b.ndl_broken) {
            if (b.ndl_stk.items.len == 3) {
                last.needles.clearRetainingCapacity();
                const stk = b.ndl_stk.items;
                if (emitNeedleTri(b, stk[0], stk[1], stk[2], &last.needles) catch false) {
                    b.ndl_stk.items.len = 1;
                    if (last.needles.items.len > 0) {
                        last.do_ndl = true;
                        try b.bucketNeedles(&last);
                        try b.runRound(&one, &.{});
                    }
                } else {
                    b.ndl_broken = true;
                    b.dropNeedles();
                }
            } else if (b.ndl_stk.items.len > 1) {
                b.ndl_broken = true;
                b.dropNeedles();
            }
        }
    }

    /// Verbos de todo el path.
    pub fn verbCount(b: *const Big) usize {
        return b.nverbs;
    }

    // ------------------------------------------------------------ procesado de bloques

    fn decide(b: *Big, blk: *const Path) !void {
        const p = b.p;
        const cheap = avgSegLen(blk, p.m) <= CHEAP_PX;
        const gpa = b.gpa;
        if (p.thin_ok and p.area_ok and cheap and !p.region.isEmpty()) {
            const acc = try gpa.alloc(f32, b.w * b.h);
            errdefer gpa.free(acc);
            const rows = try gpa.alloc(u8, b.h);
            errdefer gpa.free(rows);
            const aacc = try gpa.alloc(f32, (b.w + 2) * b.h);
            errdefer gpa.free(aacc);
            const rmm = try gpa.alloc(u32, 2 * b.h);
            errdefer gpa.free(rmm);
            const mark = try gpa.alloc(u8, (b.h + TBH - 1) / TBH);
            @memset(acc, 0);
            @memset(rows, 0);
            @memset(aacc, 0);
            @memset(rmm[0..b.h], std.math.maxInt(u32));
            @memset(rmm[b.h..], 0);
            const r = p.region;
            b.mode = .eager;
            b.thin = .{ .acc = acc, .rows = rows, .mark = mark, .base = .{ .acc = acc, .rows = rows, .w = b.w, .h = b.h, .x0 = @floatFromInt(r.x0), .y0 = @floatFromInt(r.y0), .wd = p.wdev, .cap = p.cap, .band_lo = 0, .band_hi = @floatFromInt(b.h) } };
            b.area = .{ .acc = aacc, .rmin = rmm[0..b.h], .rmax = rmm[b.h..] };
            b.area.?.eb = .{ .e = &b.area.?.edges, .gpa = gpa };
        } else {
            b.mode = .store;
        }
        if (p.needle_ok and !p.region.isEmpty() and canBeNeedles(blk)) {
            const buf = try gpa.alloc(f32, b.nb * (BH * b.w + DUM_BAND));
            @memset(buf, 0);
            b.ndl = .{ .buf = buf };
        }
    }

    /// Nada que sumar hasta que lo diga cada parte.
    fn prepReset(b: *Big, q: *Prep) void {
        q.do_thin = false;
        q.do_ndl = false;
        q.nparts = 0;
        if (b.area == null) return;
        // partes de tamaño parecido, cada una (salvo la primera) desde un moveto
        const v = q.blk.verbs.items;
        var pi: usize = 0;
        var vi: usize = 0;
        while (q.nparts < AREA_PARTS and vi < v.len) {
            const ap = &q.ap[q.nparts];
            ap.v0 = vi;
            ap.p0 = pi;
            q.nparts += 1;
            const target = if (q.nparts == AREA_PARTS) v.len else v.len * q.nparts / AREA_PARTS;
            while (vi < v.len and (vi < target or v[vi] != .move or vi == ap.v0)) : (vi += 1) pi += nPts(v[vi]);
            ap.v1 = vi;
        }
    }

    /// Trozos del bloque con su estado inicial y extensión vertical (como thinStroke).
    fn prepThinChunks(b: *Big, q: *Prep, init_st: raster.ThinChunk) !void {
        const t = if (b.thin) |*t| t else return;
        const blk = &q.blk;
        const nv = blk.verbs.items.len;
        const nch = (nv + raster.THIN_CHUNK - 1) / raster.THIN_CHUNK;
        try q.chunks.resize(b.gpa, nch);
        var st = raster.ThinChunk{ .cur = init_st.cur, .start = init_st.start, .has_seg = init_st.has_seg, .saw_zero = init_st.saw_zero };
        for (0..nch) |k| {
            st.v0 = k * raster.THIN_CHUNK;
            st.ylo = std.math.inf(f64);
            st.yhi = -std.math.inf(f64);
            q.chunks.items[k] = st;
            var tt = t.base;
            const end = @min(nv, st.v0 + raster.THIN_CHUNK);
            st = raster.thinWalk(&tt, blk, b.p.m, st, end, &q.chunks.items[k]);
        }
        q.thin_end = .{ .cur = st.cur, .start = st.start, .has_seg = st.has_seg, .saw_zero = st.saw_zero };
        q.do_thin = nch > 0;
    }

    /// Aristas de una parte del bloque y su reparto por bandas. La primera sigue el subtrayecto
    /// abierto del bloque anterior (`from`, salvo si empieza en .move y el bloque anterior ya cerró
    /// el suyo); las demás empiezan en un moveto, así que cerrar al final de la anterior es lo
    /// mismo que haría ese moveto (mismas aristas y en el mismo orden; los contadores se suman
    /// por partes).
    fn prepAreaPart(b: *Big, q: *Prep, k: usize, from: raster.EdgeBuilder, fresh: bool) !void {
        const ap = &q.ap[k];
        ap.edges.reset();
        var eb: raster.EdgeBuilder = if (k == 0 and !fresh) from else .{ .e = undefined, .gpa = b.gpa };
        eb.e = &ap.edges;
        try flattenRange(&eb, &q.blk, ap.v0, ap.v1, ap.p0, b.p.m);
        if (ap.close_end) try eb.closeSub();
        ap.end = eb;
        ap.direct = false;
        if (ap.edges.lines.items.len > 0) {
            // las bandas de la parte entera: las de una arista que fuera de su fila más alta a
            // la más baja (las de cada arista suya quedan dentro)
            if (lineBands(.{ .x0 = 0, .y0 = ap.edges.miny, .x1 = 0, .y1 = ap.edges.maxy }, @floatFromInt(b.p.region.y0), b.nb)) |r| {
                if (r[1] - r[0] < DIRECT_BANDS) {
                    ap.direct = true;
                    ap.b0 = r[0];
                    ap.b1 = r[1];
                    return;
                }
            } else {
                // ninguna banda
                ap.direct = true;
                ap.b0 = 1;
                ap.b1 = 0;
                return;
            }
        }
        try b.bucketPart(ap);
    }

    fn prepNdl(b: *Big, q: *Prep) !void {
        if (b.ndl == null or b.ndl_broken) return;
        q.needles.clearRetainingCapacity();
        if (try feedNeedles(b, &q.blk, &q.needles)) {
            q.do_ndl = q.needles.items.len > 0;
            if (q.do_ndl) try b.bucketNeedles(q);
        } else b.ndl_broken = true;
    }

    /// Suma los contadores de una parte a los del path (en orden de partes).
    fn addStats(b: *Big, ap: *const AreaPart) void {
        const a = &b.area.?;
        const e = &ap.edges;
        a.edges.minx = @min(a.edges.minx, e.minx);
        a.edges.miny = @min(a.edges.miny, e.miny);
        a.edges.maxx = @max(a.edges.maxx, e.maxx);
        a.edges.maxy = @max(a.edges.maxy, e.maxy);
        a.edges.subpaths += e.subpaths;
        a.edges.abs_area += e.abs_area;
        a.edges.perim += e.perim;
        a.nlines += e.lines.items.len;
    }

    /// Índices de las aristas que pueden tocar cada banda (un superconjunto, en orden: cada
    /// banda vuelve a filtrar como fillBand).
    fn bucketPart(b: *Big, q: *AreaPart) !void {
        const gpa = b.gpa;
        const nb = b.nb;
        try q.loff.resize(gpa, nb + 1);
        const off = q.loff.items;
        @memset(off, 0);
        const ry0: f64 = @floatFromInt(b.p.region.y0);
        const L = q.edges.lines.items;
        var total: usize = 0;
        for (L) |l| {
            const r = lineBands(l, ry0, nb) orelse continue;
            for (r[0]..r[1] + 1) |k| off[k + 1] += 1;
            total += r[1] + 1 - r[0];
        }
        for (0..nb) |k| off[k + 1] += off[k];
        try q.lidx.resize(gpa, total);
        const fillp = try gpa.alloc(u32, nb);
        defer gpa.free(fillp);
        @memcpy(fillp, off[0..nb]);
        for (L, 0..) |l, i| {
            const r = lineBands(l, ry0, nb) orelse continue;
            for (r[0]..r[1] + 1) |k| {
                q.lidx.items[fillp[k]] = @intCast(i);
                fillp[k] += 1;
            }
        }
    }

    fn bucketNeedles(b: *Big, q: *Prep) !void {
        const gpa = b.gpa;
        const nb = b.nb;
        try q.noff.resize(gpa, nb + 1);
        try q.nload.resize(gpa, nb);
        const off = q.noff.items;
        @memset(off, 0);
        const load = q.nload.items;
        @memset(load, 0);
        const N = q.needles.items;
        var total: usize = 0;
        for (N) |nd| {
            const r = needleBands(nd, nb) orelse continue;
            for (r[0]..r[1] + 1) |k| {
                off[k + 1] += 1;
                load[k] += needleLoad(nd, k);
            }
            total += r[1] + 1 - r[0];
        }
        for (0..nb) |k| off[k + 1] += off[k];
        try q.nidx.resize(gpa, total);
        const fillp = try gpa.alloc(u32, nb);
        defer gpa.free(fillp);
        @memcpy(fillp, off[0..nb]);
        for (N, 0..) |nd, i| {
            const r = needleBands(nd, nb) orelse continue;
            for (r[0]..r[1] + 1) |k| {
                q.nidx.items[fillp[k]] = @intCast(i);
                fillp[k] += 1;
            }
        }
    }

    /// Una ronda en paralelo: las bandas del trazo fino, del relleno y de las agujas de los
    /// bloques de `sum` (ya preparados) y, en tareas independientes, la preparación de los de
    /// `prep` (los que les siguen en el path). Cada banda recorre en orden lo que le toca de cada
    /// bloque y solo escribe en sus filas.
    fn runRound(b: *Big, sum: []const *Prep, prep: []const *Prep) !void {
        const Item = struct { q: *Prep, k: usize, fresh: bool };
        const Job = struct {
            b: *Big,
            sum: []const *Prep,
            prep: []const *Prep,
            items: []const Item,
            /// tandas de partes que se preparan una tras otra: items[runs[i]..runs[i + 1]]
            runs: []const u32,
            /// tandas de bloques del trazo fino: prep[truns[i]..truns[i + 1]]
            truns: []const u32,
            n_truns: usize,
            ndl_prep: usize,
            n_prep: usize,
            n_thin: usize,
            n_area: usize,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), idx: usize) void {
                const bb = j.b;
                var i = idx;
                if (i < j.n_prep) return j.prepTask(i);
                i -= j.n_prep;
                if (i < j.n_thin) return j.thinBand(bb.tbands.items[i]);
                i -= j.n_thin;
                if (i < j.n_area) return j.areaBand(bb.abands.items[i]);
                i -= j.n_area;
                // agujas: una banda entera o unas filas suyas
                const nd = bb.ndl orelse return;
                const t = bb.ntasks.items[i];
                const bi: usize = t.band;
                const y0 = bi * BH;
                const y1 = @min(bb.h, y0 + BH);
                const buf = nd.buf[bi * (BH * bb.w + DUM_BAND) ..][0 .. (y1 - y0) * bb.w + DUM_BAND];
                const dbase = (y1 - y0) * bb.w + t.part * DUM_STRIDE;
                const fy0: f32 = @floatFromInt(y0);
                const fy1: f32 = @floatFromInt(y1);
                const sy0: f32 = @floatFromInt(y0 + t.r0);
                const sy1: f32 = @floatFromInt(y0 + t.r1);
                for (j.sum) |q| {
                    if (!q.do_ndl) continue;
                    const N = q.needles.items;
                    for (q.nidx.items[q.noff.items[bi]..q.noff.items[bi + 1]]) |ni| needleRows(bb.w, buf, dbase, N[ni], fy0, fy1, sy0, sy1);
                }
            }
            fn thinBand(j: *@This(), i: usize) void {
                const bb = j.b;
                var ta = bb.thin.?.base;
                ta.band_lo = @floatFromInt(i * TBH);
                ta.band_hi = @floatFromInt(@min(bb.h, i * TBH + TBH));
                for (j.sum) |q| {
                    if (!q.do_thin) continue;
                    const path = &q.blk;
                    const nv = path.verbs.items.len;
                    for (q.chunks.items) |ch| {
                        const mg = chunkMargin(&ta, ch);
                        if (ch.yhi - ta.y0 < ta.band_lo - mg or ch.ylo - ta.y0 >= ta.band_hi + mg) continue;
                        ta.seg_mg = @min(mg, 1);
                        _ = raster.thinWalk(&ta, path, bb.p.m, ch, @min(nv, ch.v0 + raster.THIN_CHUNK), null);
                    }
                }
            }
            fn areaBand(j: *@This(), i: usize) void {
                const bb = j.b;
                const a = &bb.area.?;
                const y0 = i * BH;
                const y1 = @min(bb.h, y0 + BH);
                const w = bb.w;
                const stride = w + 2;
                const h = y1 - y0;
                const acc = a.acc[y0 * stride ..][0 .. h * stride];
                const ox: f32 = @floatFromInt(bb.p.region.x0);
                const oy: f32 = @floatFromInt(bb.p.region.y0 + @as(i32, @intCast(y0)));
                const hf: f32 = @floatFromInt(h);
                for (j.sum) |q| {
                    for (q.ap[0..q.nparts]) |*ap| {
                        const L = ap.edges.lines.items;
                        if (ap.direct) {
                            if (i < ap.b0 or i > ap.b1) continue;
                            for (L) |l| {
                                const ly0 = l.y0 - oy;
                                const ly1 = l.y1 - oy;
                                if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
                                raster.accLine(acc, stride, w, h, a.rmin[y0..y1], a.rmax[y0..y1], l.x0 - ox, ly0, l.x1 - ox, ly1);
                            }
                        } else for (ap.lidx.items[ap.loff.items[i]..ap.loff.items[i + 1]]) |li| {
                            const l = L[li];
                            const ly0 = l.y0 - oy;
                            const ly1 = l.y1 - oy;
                            if ((ly0 <= 0 and ly1 <= 0) or (ly0 >= hf and ly1 >= hf)) continue;
                            raster.accLine(acc, stride, w, h, a.rmin[y0..y1], a.rmax[y0..y1], l.x0 - ox, ly0, l.x1 - ox, ly1);
                        }
                    }
                }
            }
            /// Preparación de los bloques siguientes: el trazo fino y las agujas, cada uno en
            /// su tarea (bloque a bloque: cada bloque sigue el estado del anterior), y las
            /// tandas de partes de las aristas. Cada tarea toca solo su estado.
            fn prepTask(j: *@This(), idx: usize) void {
                const bb = j.b;
                const tp = std.time.nanoTimestamp();
                defer _ = prof_prep.fetchAdd(@intCast(std.time.nanoTimestamp() - tp), .monotonic);
                if (idx < j.n_truns) {
                    const a = j.truns[idx];
                    const e = j.truns[idx + 1];
                    const q0 = j.prep[a];
                    var st: raster.ThinChunk = if (q0.thin_indep) blk: {
                        const p0 = bb.p.m.apply(q0.blk.pts.items[0][0], q0.blk.pts.items[0][1]);
                        break :blk .{ .cur = p0, .start = p0, .has_seg = false, .saw_zero = false };
                    } else bb.thin.?.st;
                    for (j.prep[a..e]) |q| {
                        bb.prepThinChunks(q, st) catch return j.failed.store(true, .monotonic);
                        st = q.thin_end;
                    }
                    return;
                }
                if (idx == j.ndl_prep) {
                    for (j.prep) |q| bb.prepNdl(q) catch return j.failed.store(true, .monotonic);
                    return;
                }
                const r = idx - (j.n_prep - (j.runs.len - 1));
                var from = bb.area.?.eb;
                for (j.items[j.runs[r]..j.runs[r + 1]]) |it| {
                    bb.prepAreaPart(it.q, it.k, from, it.fresh) catch return j.failed.store(true, .monotonic);
                    from = it.q.ap[it.k].end;
                }
            }
        };
        if (b.ndl_broken) b.dropNeedles();
        if (prep.len > 0 and b.mode == .undecided) try b.decide(&prep[0].blk);
        // lo que se prepara: las partes de las aristas, por tandas. Si un bloque (salvo el
        // primero) empieza en .move y el anterior tiene partes, el anterior cierra su último
        // subtrayecto y el siguiente arranca una tanda independiente en paralelo.
        var items: [KMAX * AREA_PARTS]Item = undefined;
        var runs: [KMAX * AREA_PARTS + 1]u32 = undefined;
        var nitems: usize = 0;
        var nruns: usize = 0;
        for (prep, 0..) |q, pi| {
            b.prepReset(q);
            const cur_move = pi > 0 and prep[pi - 1].nparts > 0 and q.blk.verbs.items.len > 0 and q.blk.verbs.items[0] == .move;
            const next_move = pi + 1 < prep.len and prep[pi + 1].blk.verbs.items.len > 0 and prep[pi + 1].blk.verbs.items[0] == .move;
            for (0..q.nparts) |k| {
                q.ap[k].close_end = (k + 1 < q.nparts) or (k + 1 == q.nparts and next_move);
                const fresh = k > 0 or cur_move;
                if (fresh or nitems == 0) {
                    runs[nruns] = @intCast(nitems);
                    nruns += 1;
                }
                items[nitems] = .{ .q = q, .k = k, .fresh = fresh };
                nitems += 1;
            }
        }
        runs[nruns] = @intCast(nitems);
        // tandas del trazo fino: cada bloque que empieza en .move (salvo el primero) prepara sus
        // trozos en paralelo y al acabar la ronda se enlaza el estado inicial de su trozo 0.
        var truns: [KMAX + 1]u32 = undefined;
        var n_truns: usize = 0;
        if (prep.len > 0 and b.thin != null) {
            for (prep, 0..) |q, pi| {
                const indep = pi > 0 and q.blk.verbs.items.len > 0 and q.blk.verbs.items[0] == .move;
                q.thin_indep = indep;
                if (pi == 0 or indep) {
                    truns[n_truns] = @intCast(pi);
                    n_truns += 1;
                }
            }
            truns[n_truns] = @intCast(prep.len);
        }
        var n_prep: usize = n_truns;
        var ndl_prep: usize = std.math.maxInt(usize);
        if (prep.len > 0 and b.ndl != null and !b.ndl_broken) {
            ndl_prep = n_prep;
            n_prep += 1;
        }
        n_prep += nruns;
        // lo que se suma: solo las bandas a las que les toca algo
        b.tbands.clearRetainingCapacity();
        b.abands.clearRetainingCapacity();
        if (b.thin) |*t| {
            const ntb = (b.h + TBH - 1) / TBH;
            const mark = t.mark;
            @memset(mark, 0);
            for (sum) |q| {
                if (!q.do_thin) continue;
                for (q.chunks.items) |ch| {
                    // bandas candidatas (de sobra) y, en ellas, la misma prueba que hace la banda
                    var ia: usize = 0;
                    var ib: usize = ntb;
                    const ya = ch.ylo - t.base.y0;
                    const yb = ch.yhi - t.base.y0;
                    if (std.math.isFinite(ya) and std.math.isFinite(yb)) {
                        const fa = @floor((ya - 1) / TBH) - 1;
                        const fb = @floor((yb + 1) / TBH) + 2;
                        const fn_: f64 = @floatFromInt(ntb);
                        if (fb <= 0 or fa >= fn_) continue;
                        if (fa > 0) ia = @intFromFloat(fa);
                        if (fb < fn_) ib = @intFromFloat(fb);
                    }
                    const mg = chunkMargin(&t.base, ch);
                    for (ia..ib) |i| {
                        const lo: f64 = @floatFromInt(i * TBH);
                        const hi: f64 = @floatFromInt(@min(b.h, i * TBH + TBH));
                        if (!(yb < lo - mg or ya >= hi + mg)) mark[i] = 1;
                    }
                }
            }
            for (mark, 0..) |mk, i| {
                if (mk != 0) try b.tbands.append(b.gpa, @intCast(i));
            }
        }
        if (b.area != null) {
            for (0..b.nb) |i| {
                const any = blk: {
                    for (sum) |q| {
                        for (q.ap[0..q.nparts]) |*ap| {
                            if (ap.direct) {
                                if (i >= ap.b0 and i <= ap.b1) break :blk true;
                            } else if (ap.loff.items[i + 1] != ap.loff.items[i]) break :blk true;
                        }
                    }
                    break :blk false;
                };
                if (any) try b.abands.append(b.gpa, @intCast(i));
            }
        }
        const n_thin = b.tbands.items.len;
        const n_area = b.abands.items.len;
        const n_ndl: usize = if (b.ndl != null) try b.needleTasks(sum) else 0;
        const total = n_prep + n_thin + n_area + n_ndl;
        if (total > 0) {
            var job = Job{ .b = b, .sum = sum, .prep = prep, .items = items[0..nitems], .runs = runs[0 .. nruns + 1], .truns = truns[0 .. n_truns + 1], .n_truns = n_truns, .ndl_prep = ndl_prep, .n_prep = n_prep, .n_thin = n_thin, .n_area = n_area };
            const tb = std.time.nanoTimestamp();
            parallel.forEach(total, &job, Job.run);
            prof_bands += std.time.nanoTimestamp() - tb;
            if (job.failed.load(.monotonic)) return error.OutOfMemory;
        }
        // lo preparado: trazo fino (enlazado del estado inicial de los bloques independientes) y
        // contadores del área (en orden)
        if (b.thin) |*t| if (prep.len > 0) {
            var prev = t.st;
            for (prep) |q| {
                if (q.thin_indep and q.chunks.items.len > 0) {
                    const ch0 = &q.chunks.items[0];
                    ch0.cur = prev.cur;
                    ch0.start = prev.start;
                    ch0.has_seg = prev.has_seg;
                    ch0.saw_zero = prev.saw_zero;
                    ch0.ylo = @min(ch0.ylo, @min(prev.cur[1], prev.start[1]));
                    ch0.yhi = @max(ch0.yhi, @max(prev.cur[1], prev.start[1]));
                }
                prev = q.thin_end;
            }
            t.st = .{ .cur = prev.cur, .start = prev.start, .has_seg = prev.has_seg, .saw_zero = prev.saw_zero };
        };
        if (b.area) |*a| {
            for (items[0..nitems]) |it| b.addStats(&it.q.ap[it.k]);
            if (nitems > 0) {
                const it = items[nitems - 1];
                a.eb = it.q.ap[it.k].end;
                a.eb.e = &a.edges;
            }
        }
        if (b.ndl_broken) b.dropNeedles();
    }

    /// Tareas de agujas de los bloques de una ronda en b.ntasks (las más largas primero). Una
    /// banda con mucho más trabajo que la media se reparte por filas: en un bloque las agujas
    /// suelen ir casi paralelas y caer en pocas bandas, y la ronda esperaría a la más cargada.
    fn needleTasks(b: *Big, sum: []const *Prep) !usize {
        b.ntasks.clearRetainingCapacity();
        var total: f32 = 0;
        var any = false;
        for (sum) |q| {
            if (!q.do_ndl) continue;
            any = true;
            for (q.nload.items) |l| total += l;
        }
        if (!any) return 0;
        const nthr = parallel.threadCount();
        // trozo objetivo: lo que le tocaría a cada hilo (solo se reparten las bandas que, solas,
        // tardarían más que eso: repartir cuesta, cada trozo recorre las agujas de la banda)
        const chunk = if (nthr > 1) total / @as(f32, @floatFromInt(nthr)) else std.math.inf(f32);
        for (0..b.nb) |bi| {
            var load: f32 = 0;
            var some = false;
            for (sum) |q| {
                if (!q.do_ndl) continue;
                if (q.noff.items[bi + 1] != q.noff.items[bi]) some = true;
                load += q.nload.items[bi];
            }
            if (!some) continue;
            const h = @min(b.h, bi * BH + BH) - bi * BH;
            var ns: usize = 1;
            if (load > chunk) {
                const want: usize = @intFromFloat(@min(@ceil(load / chunk), 64));
                ns = @min(want, h / MIN_ROWS, MAX_SPLIT);
                ns = @max(ns, 1);
            }
            const per = load / @as(f32, @floatFromInt(ns));
            for (0..ns) |k| try b.ntasks.append(b.gpa, .{ .band = @intCast(bi), .part = @intCast(k), .r0 = @intCast(h * k / ns), .r1 = @intCast(h * (k + 1) / ns), .load = per });
        }
        std.mem.sort(NTask, b.ntasks.items, {}, NTask.heavier);
        return b.ntasks.items.len;
    }

    // ------------------------------------------------------------ al pintar

    /// ¿Sigue siendo una nube de agujas (y se ha acumulado su tinta)?
    pub fn hasNeedles(b: *const Big) bool {
        return b.ndl != null;
    }

    pub fn needleRegion(b: *const Big) IRect {
        return b.p.region;
    }

    /// Cobertura 1 - exp(-tinta) de las agujas, como fillNeedles.
    pub fn emitNeedles(b: *Big, sink: anytype) void {
        const Job = struct {
            b: *Big,
            sink: @TypeOf(sink),
            fn run(j: *const @This(), bi: usize) void {
                const bb = j.b;
                const w = bb.w;
                const y0 = bi * BH;
                const y1 = @min(bb.h, y0 + BH);
                const buf = bb.ndl.?.buf[bi * (BH * w + DUM_BAND) ..];
                var cov: [4096]f32 = undefined;
                for (y0..y1) |y| {
                    const row = buf[(y - y0) * w ..][0..w];
                    var x: usize = 0;
                    while (x < w) {
                        const n = @min(4096, w - x);
                        var any = false;
                        for (row[x..][0..n], cov[0..n]) |v, *cv| {
                            cv.* = 1 - @exp(-v);
                            if (v > 0) any = true;
                        }
                        if (any) j.sink.span(bb.p.region.y0 + @as(i32, @intCast(y)), bb.p.region.x0 + @as(i32, @intCast(x)), cov[0..n]);
                        x += n;
                    }
                }
            }
        };
        const job = Job{ .b = b, .sink = sink };
        parallel.forEach(b.nb, &job, Job.run);
    }

    /// Tinta del trazo fino, como thinStroke.
    pub fn emitThin(b: *Big, sink: anytype) !void {
        const Fin = struct {
            b: *Big,
            sink: @TypeOf(sink),
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), bi: usize) void {
                const bb = j.b;
                const lo = bi * BH;
                raster.thinFinish(@import("../heap.zig").gpa, &bb.thin.?.base, bb.p.region, j.sink, lo, @min(bb.h, lo + BH)) catch j.failed.store(true, .monotonic);
            }
        };
        var fin = Fin{ .b = b, .sink = sink };
        parallel.forEach(b.nb, &fin, Fin.run);
        if (fin.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Aristas que tendría el path entero (sus contadores: caja, subtrayectos, área, perímetro).
    pub fn edgeStats(b: *const Big) *const raster.Edges {
        return &b.area.?.edges;
    }

    pub fn lineCount(b: *const Big) usize {
        return if (b.area) |a| a.nlines else 0;
    }

    /// Cobertura del relleno con su regla en la zona `reg` (dentro de la región), como
    /// raster.fill sobre esa zona: cada fila desde su primera arista hasta la última (sin pasar
    /// del borde derecho de `reg`).
    pub fn emitArea(b: *Big, rule: raster.FillRule, mode: raster.CovMode, reg: IRect, sink: anytype) !void {
        if (reg.isEmpty()) return;
        const Job = struct {
            b: *Big,
            rule: raster.FillRule,
            mode: raster.CovMode,
            reg: IRect,
            sink: @TypeOf(sink),
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), bi: usize) void {
                const bb = j.b;
                const a = &bb.area.?;
                const w = bb.w;
                const stride = w + 2;
                const r0 = bb.p.region;
                // filas de la banda dentro de reg
                const ylo = @max(bi * BH, @as(usize, @intCast(j.reg.y0 - r0.y0)));
                const yhi = @min(@min(bb.h, bi * BH + BH), @as(usize, @intCast(j.reg.y1 - r0.y0)));
                if (ylo >= yhi) return;
                const xlim: u32 = @intCast(j.reg.x1 - r0.x0);
                const cov = @import("../heap.zig").gpa.alloc(f32, w + 1) catch {
                    j.failed.store(true, .monotonic);
                    return;
                };
                defer @import("../heap.zig").gpa.free(cov);
                for (ylo..yhi) |y| {
                    const mn = a.rmin[y];
                    if (mn == std.math.maxInt(u32)) continue;
                    const mx = @min(a.rmax[y], xlim);
                    if (mx <= mn) continue;
                    const row = a.acc[y * stride ..][0..stride];
                    var s: f32 = 0;
                    var x: usize = mn;
                    var any = false;
                    while (x < mx) : (x += 1) {
                        s += row[x];
                        const c = raster.applyRule(s, j.rule, j.mode);
                        cov[x - mn] = c;
                        if (c > 0) any = true;
                    }
                    if (any) j.sink.span(r0.y0 + @as(i32, @intCast(y)), r0.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
                }
            }
        };
        var job = Job{ .b = b, .rule = rule, .mode = mode, .reg = reg, .sink = sink };
        parallel.forEach(b.nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Modo almacén: el path entero en `path` (los bloques guardados y, detrás, lo que ya tenía).
    pub fn materialize(b: *Big, path: *Path) !void {
        const gpa = b.gpa;
        var nv: usize = path.verbs.items.len;
        var np: usize = path.pts.items.len;
        for (b.store.items) |q| {
            nv += q.verbs.items.len;
            np += q.pts.items.len;
        }
        var verbs = try std.ArrayList(Verb).initCapacity(gpa, nv);
        errdefer verbs.deinit(gpa);
        var pts = try std.ArrayList([2]f64).initCapacity(gpa, np);
        errdefer pts.deinit(gpa);
        for (b.store.items) |*q| {
            verbs.appendSliceAssumeCapacity(q.verbs.items);
            pts.appendSliceAssumeCapacity(q.pts.items);
            q.deinit(gpa);
        }
        b.store.clearRetainingCapacity();
        verbs.appendSliceAssumeCapacity(path.verbs.items);
        pts.appendSliceAssumeCapacity(path.pts.items);
        path.verbs.deinit(gpa);
        path.pts.deinit(gpa);
        path.verbs = verbs;
        path.pts = pts;
    }
};

/// Margen (px) con el que un trozo del trazo fino se da por fuera de unas filas. Sus muestras
/// caen entre sus puntos (la extensión del trozo los incluye todos, también el punto actual y
/// el inicio del subtrayecto con los que empieza), salvo el redondeo de las cuentas, que con
/// coordenadas de hasta 1e9 px no llega a una millonésima de píxel: basta 1/64. Los puntos de
/// longitud cero con terminación redonda ocupan además medio ancho de trazo alrededor del suyo.
/// Con coordenadas mayores (o no finitas), un píxel entero, como raster.thinStroke.
inline fn chunkMargin(t: *const raster.ThinAcc, ch: raster.ThinChunk) f64 {
    const lim: f64 = 1e9;
    if (!(ch.ylo > -lim and ch.yhi < lim)) return 1;
    const rad: f64 = if (t.cap == .round and t.wd > 0) t.wd * 0.5 else 0;
    return @min(rad + 1.0 / 64.0, 1);
}

/// Bandas [b0, b1] en las que una arista puede sumar (las filas que cruza dentro de la región).
inline fn lineBands(l: raster.Line, ry0: f64, nb: usize) ?[2]usize {
    // (un píxel de margen: la banda vuelve a filtrar en f32)
    const ya = @as(f64, @min(l.y0, l.y1)) - ry0 - 1;
    const yb = @as(f64, @max(l.y0, l.y1)) - ry0 + 1;
    const fb: f64 = @floatFromInt(nb * BH);
    if (!(yb > 0) or !(ya < fb)) return null;
    const lo: usize = if (ya <= 0) 0 else @intFromFloat(@floor(ya / BH));
    const hi_f = @ceil(yb / BH) - 1;
    const hi: usize = if (hi_f >= @as(f64, @floatFromInt(nb - 1))) nb - 1 else @intFromFloat(@max(hi_f, 0));
    if (lo > hi) return null;
    return .{ lo, hi };
}

/// Bandas en las que una aguja puede sumar (el mismo filtro que needleRows).
inline fn needleBands(nd: Needle, nb: usize) ?[2]usize {
    const fb: f32 = @floatFromInt(nb * BH);
    if (!(nd.yhi >= 0) or !(nd.ylo < fb)) return null;
    const lo: usize = if (nd.ylo <= 0) 0 else @intFromFloat(@floor(nd.ylo / BH));
    const hi_f = @floor(nd.yhi / BH);
    const hi: usize = if (hi_f >= @as(f32, @floatFromInt(nb - 1))) nb - 1 else @intFromFloat(hi_f);
    if (lo > hi) return null;
    return .{ lo, hi };
}

inline fn nPts(v: Verb) usize {
    return switch (v) {
        .move, .line => 1,
        .curve => 3,
        .close => 0,
    };
}

/// Como raster.flattenPath, pero con el constructor de aristas de los bloques anteriores (y sin
/// cerrar el último subtrayecto).
fn flattenRange(b: *raster.EdgeBuilder, path: *const Path, v0: usize, v1: usize, p0: usize, m: Matrix) !void {
    const pts = path.pts.items;
    var pi: usize = p0;
    for (path.verbs.items[v0..v1]) |v| {
        switch (v) {
            .move => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try b.moveTo(p[0], p[1]);
            },
            .line => {
                const p = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                try b.lineTo(p[0], p[1]);
            },
            .curve => {
                const p1 = m.apply(pts[pi][0], pts[pi][1]);
                const p2 = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                try b.cubicTo(p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], raster.FLAT_TOL);
            },
            .close => try b.closeSub(),
        }
    }
}

/// Longitud media de los segmentos (dispositivo; las curvas, por su polígono de control).
fn avgSegLen(path: *const Path, m: Matrix) f64 {
    const pts = path.pts.items;
    var pi: usize = 0;
    var cur = [2]f64{ 0, 0 };
    var start = cur;
    var sum: f64 = 0;
    var n: usize = 0;
    const D = struct {
        fn d(a: [2]f64, q: [2]f64) f64 {
            return @sqrt((q[0] - a[0]) * (q[0] - a[0]) + (q[1] - a[1]) * (q[1] - a[1]));
        }
    };
    for (path.verbs.items) |v| {
        switch (v) {
            .move => {
                cur = m.apply(pts[pi][0], pts[pi][1]);
                start = cur;
                pi += 1;
            },
            .line => {
                const q = m.apply(pts[pi][0], pts[pi][1]);
                pi += 1;
                sum += D.d(cur, q);
                n += 1;
                cur = q;
            },
            .curve => {
                const p1 = m.apply(pts[pi][0], pts[pi][1]);
                const p2 = m.apply(pts[pi + 1][0], pts[pi + 1][1]);
                const p3 = m.apply(pts[pi + 2][0], pts[pi + 2][1]);
                pi += 3;
                sum += D.d(cur, p1) + D.d(p1, p2) + D.d(p2, p3);
                n += 1;
                cur = p3;
            },
            .close => {
                sum += D.d(cur, start);
                n += 1;
                cur = start;
            },
        }
    }
    if (n == 0) return 0;
    const avg = sum / @as(f64, @floatFromInt(n));
    return if (std.math.isFinite(avg)) avg else std.math.inf(f64);
}

// ------------------------------------------------------------ nube de agujas
// (lo mismo que raster.fillNeedles, por bloques: cada banda suma las agujas en el orden del path)

/// Descarte rápido: ningún segmento curvo (la pila en feedNeedles valida puentes y agujas).
fn canBeNeedles(path: *const Path) bool {
    if (path.verbs.items.len == 0) return false;
    for (path.verbs.items) |v| {
        if (v == .curve) return false;
    }
    return true;
}

const Needle = struct {
    point: bool,
    steep: bool,
    ylo: f32,
    yhi: f32,
    pa: f32,
    pb: f32,
    g: f32,
    ig: f32,
    inv: f32,
    ka: f32,
    invg: f32,
    lo: f32,
    hi: f32,
};

fn emitNeedleTri(b: *Big, a: [2]f64, c: [2]f64, d: [2]f64, out: *std.ArrayList(Needle)) !bool {
    const m = b.p.m;
    const ox: f64 = @floatFromInt(b.p.region.x0);
    const oy: f64 = @floatFromInt(b.p.region.y0);
    const p = [3][2]f64{ m.apply(a[0], a[1]), m.apply(c[0], c[1]), m.apply(d[0], d[1]) };
    const nd = needleOf(p, ox, oy) orelse return false;
    try out.append(b.gpa, nd);
    return true;
}

/// Descompone agujas en `out` usando la pila persistente `b.ndl_stk`, cancelando puentes
/// exactos de ida y vuelta y emitiendo ciclos cerrados de 3 vértices.
fn feedNeedles(b: *Big, path: *const Path, out: *std.ArrayList(Needle)) !bool {
    const verbs = path.verbs.items;
    const pts = path.pts.items;
    const stk = &b.ndl_stk;
    var pi: usize = 0;
    for (verbs) |v| {
        switch (v) {
            .curve => return false,
            .move => {
                const pt = pts[pi];
                pi += 1;
                if (stk.items.len == 3) {
                    if (!try emitNeedleTri(b, stk.items[0], stk.items[1], stk.items[2], out)) return false;
                } else if (stk.items.len == 2) {
                    if (stk.items[0][0] != stk.items[1][0] or stk.items[0][1] != stk.items[1][1]) return false;
                } else if (stk.items.len > 3) {
                    return false;
                }
                stk.clearRetainingCapacity();
                try stk.append(b.gpa, pt);
            },
            .line => {
                const pt = pts[pi];
                pi += 1;
                if (stk.items.len == 0) {
                    try stk.append(b.gpa, pt);
                    continue;
                }
                const n = stk.items.len;
                if (pt[0] == stk.items[n - 1][0] and pt[1] == stk.items[n - 1][1]) {
                    continue;
                } else if (n >= 2 and pt[0] == stk.items[n - 2][0] and pt[1] == stk.items[n - 2][1]) {
                    _ = stk.pop();
                } else if (n >= 3 and pt[0] == stk.items[n - 3][0] and pt[1] == stk.items[n - 3][1]) {
                    if (!try emitNeedleTri(b, stk.items[n - 3], stk.items[n - 2], stk.items[n - 1], out)) return false;
                    stk.items.len -= 2;
                } else {
                    if (n >= 65536) return false;
                    try stk.append(b.gpa, pt);
                }
            },
            .close => {
                if (stk.items.len == 3) {
                    if (!try emitNeedleTri(b, stk.items[0], stk.items[1], stk.items[2], out)) return false;
                    stk.items.len = 1;
                } else if (stk.items.len == 2) {
                    stk.items.len = 1;
                } else if (stk.items.len > 3) {
                    return false;
                }
            },
        }
    }
    return true;
}

fn needleOf(p: [3][2]f64, ox_: f64, oy_: f64) ?Needle {
    var best: usize = 0;
    var bl: f64 = std.math.inf(f64);
    for (0..3) |k| {
        const q0 = p[k];
        const q1 = p[(k + 1) % 3];
        const l = std.math.hypot(q1[0] - q0[0], q1[1] - q0[1]);
        if (l < bl) {
            bl = l;
            best = k;
        }
    }
    const q0 = p[best];
    const q1 = p[(best + 1) % 3];
    const apex = p[(best + 2) % 3];
    const mx = (q0[0] + q1[0]) / 2;
    const my = (q0[1] + q1[1]) / 2;
    const len = std.math.hypot(apex[0] - mx, apex[1] - my);
    if (!(bl < 0.5) or !std.math.isFinite(len)) return null;
    if (!(len > 4 * bl)) {
        if (!(len < 1)) return null;
        const cx = (p[0][0] + p[1][0] + p[2][0]) / 3;
        const cy = (p[0][1] + p[1][1] + p[2][1]) / 3;
        const area = @abs((p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[2][0] - p[0][0]) * (p[1][1] - p[0][1])) / 2;
        const ly: f32 = @floatCast(cy - oy_);
        return .{ .point = true, .steep = false, .ylo = ly, .yhi = ly, .pa = @floatCast(cx - ox_), .pb = ly, .g = 0, .ig = 0, .inv = 0, .ka = @floatCast(area), .invg = 0, .lo = 0, .hi = 0 };
    }
    const ax = mx - ox_;
    const ay = my - oy_;
    const dx = apex[0] - mx;
    const dy = apex[1] - my;
    const steep = @abs(dy) >= @abs(dx);
    const pa = if (steep) ay else ax;
    const da = if (steep) dy else dx;
    const pb = if (steep) ax else ay;
    const db = if (steep) dx else dy;
    const inv = 1 / da;
    const g = db * inv;
    const k = bl * len;
    return .{
        .point = false,
        .steep = steep,
        .ylo = @floatCast(@min(ay, ay + dy)),
        .yhi = @floatCast(@max(ay, ay + dy)),
        .pa = @floatCast(pa),
        .pb = @floatCast(pb),
        .g = @floatCast(g),
        .ig = if (@abs(g) > 1e-12) @floatCast(1 / g) else 0,
        .inv = @floatCast(inv),
        .ka = @floatCast(k * @abs(inv)),
        .invg = if (@abs(g) > 1e-12) @floatCast(1 / @abs(g)) else 0,
        .lo = @floatCast(@min(pa, pa + da)),
        .hi = @floatCast(@max(pa, pa + da)),
    };
}

/// Trabajo estimado de una aguja en la banda k (pasos por su eje mayor y un fijo).
inline fn needleLoad(nd: Needle, k: usize) f32 {
    if (nd.point) return 1;
    const lo = @max(nd.ylo, @as(f32, @floatFromInt(k * BH)));
    const hi = @min(nd.yhi, @as(f32, @floatFromInt(k * BH + BH)));
    const e = @max(hi - lo, 0);
    const steps = if (nd.steep) e else if (nd.invg != 0) @min(e * nd.invg, nd.hi - nd.lo) else nd.hi - nd.lo;
    return steps + 8;
}

/// Suma en la celda (x, y) si cae en las filas [sy0, sy1) (la banda empieza en fy0).
inline fn needleDeposit(w: usize, buf: []f32, fy0: f32, sy0: f32, sy1: f32, x: f32, y: f32, ink: f32) void {
    if (!(x >= 0 and y >= sy0 and y < sy1)) return;
    const ix: usize = @intFromFloat(x);
    if (ix >= w) return;
    const iy: usize = @intFromFloat(y - fy0);
    buf[iy * w + ix] += ink;
}

/// La aguja en la banda [fy0, fy1), solo las sumas que caen en sus filas [sy0, sy1): las
/// cuentas son las de la banda entera (el valor de cada paso depende solo de su columna o fila
/// y de los extremos de la banda), así que repartir una banda por filas no cambia nada.
/// `dbase`: primera de las NDUM celdas de descarte de esta tarea.
fn needleRows(w: usize, buf: []f32, dbase: usize, nd: Needle, fy0: f32, fy1: f32, sy0: f32, sy1: f32) void {
    if (nd.yhi < fy0 or nd.ylo >= fy1) return;
    if (nd.point) return needleDeposit(w, buf, fy0, sy0, sy1, nd.pa, nd.pb, nd.ka);
    // con holgura: las cuentas en f32 pueden caer un poco fuera de [ylo, yhi]
    if (nd.yhi < sy0 - 1 or nd.ylo >= sy1 + 1) return;
    const pa = nd.pa;
    const pb = nd.pb;
    const g = nd.g;
    const inv = nd.inv;
    const ka = nd.ka;
    const invg = nd.invg;
    var lo = nd.lo;
    var hi = nd.hi;
    if (nd.steep) {
        lo = @max(lo, fy0);
        hi = @min(hi, fy1);
    } else if (nd.ig != 0) {
        const t0 = pa + (fy0 - pb) * nd.ig;
        const t1 = pa + (fy1 - pb) * nd.ig;
        lo = @max(lo, @min(t0, t1));
        hi = @min(hi, @max(t0, t1));
    }
    if (!(hi > lo)) return;
    const steep = nd.steep;
    const first = @floor(lo);
    const last = @ceil(hi) - 1;
    if (steep) {
        // cada paso suma en su fila: de las filas [first, last], solo las de [sy0, sy1)
        if (hi <= sy0 or lo >= sy1) return;
        if (first >= sy0 and first < sy1) needleStep(w, buf, nd, fy0, sy0, sy1, first, lo, hi);
        if (last > first and last >= sy0 and last < sy1) needleStep(w, buf, nd, fy0, sy0, sy1, last, lo, hi);
    } else {
        needleStep(w, buf, nd, fy0, sy0, sy1, first, lo, hi);
        if (last > first) needleStep(w, buf, nd, fy0, sy0, sy1, last, lo, hi);
    }
    if (last - first < 2) return;
    const VI = @Vector(8, i32);
    var ci0: i32 = @as(i32, @intFromFloat(first)) + 1;
    var ci1: i32 = @intFromFloat(last);
    const by0: i32 = @intFromFloat(fy0);
    const ry0: i32 = @intFromFloat(sy0);
    const ry1: i32 = @intFromFloat(sy1);
    if (steep) {
        ci0 = @max(ci0, ry0);
        ci1 = @min(ci1, ry1);
    } else if (nd.ig != 0 and (sy0 != fy0 or sy1 != fy1)) {
        // columnas cuyo paso puede caer en las filas [sy0, sy1); de sobra (2 columnas más lo
        // que mueve 1/256 px de error en el eje menor): las demás sumas se descartan igual
        const t0 = pa + (sy0 - pb) * nd.ig;
        const t1 = pa + (sy1 - pb) * nd.ig;
        const slack = 2 + @abs(nd.ig) * (1.0 / 256.0);
        const c_lo = @floor(@min(t0, t1) - slack);
        const c_hi = @ceil(@max(t0, t1) + slack);
        if (c_lo > @as(f32, @floatFromInt(ci0))) ci0 = @intFromFloat(c_lo);
        if (c_hi < @as(f32, @floatFromInt(ci1))) ci1 = @intFromFloat(c_hi);
    }
    const wi: i32 = @intCast(w);
    const lane_i: VI = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    // celdas de descarte distintas por carril: sumar 0 siempre a la misma encadenaría cada
    // suma con la anterior (carga tras escritura en la misma dirección)
    const dummy0: VI = @as(VI, @splat(@intCast(dbase))) + lane_i;
    const dummy1: VI = dummy0 + @as(VI, @splat(8));
    // sin el recorte a ±1e6 antes de pasar a entero si ningún paso puede salirse (|g| <= 1)
    const span = @max(@abs(@as(f32, @floatFromInt(ci0)) - pa), @abs(@as(f32, @floatFromInt(ci1)) + 9 - pa));
    const bound = @abs(pb) + span * @abs(g) + 4;
    const lp = NeedleLoop{ .buf = buf, .ci0 = ci0, .ci1 = ci1, .by0 = by0, .ry0 = ry0, .ry1 = ry1, .wi = wi, .dummy0 = dummy0, .dummy1 = dummy1, .pa = pa, .pb = pb, .g = g, .inv = inv, .ka = ka, .invg = invg };
    if (bound < 9e5) {
        if (steep) lp.run(false, true) else lp.run(false, false);
    } else {
        if (steep) lp.run(true, true) else lp.run(true, false);
    }
}

/// Las filas (o columnas) enteras de una aguja, de 8 en 8: cálculo en vector, suma a los píxeles
/// una a una.
const NeedleLoop = struct {
    buf: []f32,
    ci0: i32,
    ci1: i32,
    by0: i32,
    ry0: i32,
    ry1: i32,
    wi: i32,
    dummy0: @Vector(8, i32),
    dummy1: @Vector(8, i32),
    pa: f32,
    pb: f32,
    g: f32,
    inv: f32,
    ka: f32,
    invg: f32,

    inline fn run(lp: *const NeedleLoop, comptime clamp: bool, comptime steep: bool) void {
        const V = @Vector(8, f32);
        const VI = @Vector(8, i32);
        const lane: V = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const lane_i: VI = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const big: V = @splat(1e6);
        const buf = lp.buf;
        const pa = lp.pa;
        const pb = lp.pb;
        const g = lp.g;
        const inv = lp.inv;
        const ka = lp.ka;
        const invg = lp.invg;
        const by0 = lp.by0;
        const ry0 = lp.ry0;
        const ry1 = lp.ry1;
        const wi = lp.wi;
        const ci1 = lp.ci1;
        const dummy0 = lp.dummy0;
        const dummy1 = lp.dummy1;
        const wv: VI = @splat(wi);
        var c = lp.ci0;
        while (c < ci1) : (c += 8) {
            const n: usize = @intCast(@min(8, ci1 - c));
            const cv: V = @as(V, @splat(@floatFromInt(c))) + lane;
            const rel = cv - @as(V, @splat(pa));
            const b0v = @as(V, @splat(pb)) + @as(V, @splat(g)) * rel;
            const b1v = b0v + @as(V, @splat(g));
            const inkv = @as(V, @splat(ka)) * (@as(V, @splat(1)) - (rel + @as(V, @splat(0.5))) * @as(V, @splat(inv)));
            const f0v = @floor(b0v);
            const f1v = @floor(b1v);
            const fracv = @min(@abs(@max(f0v, f1v) - b0v) * @as(V, @splat(invg)), @as(V, @splat(1)));
            const v0v = @select(f32, f0v == f1v, inkv, inkv * fracv);
            const v1v = inkv - v0v;
            const ixa: VI = if (clamp) @intFromFloat(@max(@min(f0v, big), -big)) else @intFromFloat(f0v);
            const ixb: VI = if (clamp) @intFromFloat(@max(@min(f1v, big), -big)) else @intFromFloat(f1v);
            const ccv: VI = @as(VI, @splat(c)) + lane_i;
            var id0: VI = undefined;
            var id1: VI = undefined;
            // máscaras enteras (todo unos o cero), sin vectores de bool: en NEON combinarlos
            // cuesta muchas instrucciones de reordenado. En [0, n) ⇔ r | (n - 1 - r) sin signo.
            const sh: VI = @splat(31);
            const wm1: VI = @splat(wi - 1);
            // la segunda suma, solo si el paso cruza de celda (f0 != f1: enteros exactos)
            const dfx = ixb - ixa;
            const cross = (dfx | -dfx) >> sh;
            if (steep) {
                const rowb = (ccv - @as(VI, @splat(by0))) * wv;
                const m0 = ~((ixa | (wm1 - ixa)) >> sh);
                const m1 = ~((ixb | (wm1 - ixb)) >> sh) & cross;
                id0 = ((rowb + ixa) & m0) | (dummy0 & ~m0);
                id1 = ((rowb + ixb) & m1) | (dummy1 & ~m1);
            } else {
                const hm1: VI = @splat(ry1 - ry0 - 1);
                const colm = ~((ccv | (wm1 - ccv)) >> sh);
                const ra = ixa - @as(VI, @splat(ry0));
                const rb = ixb - @as(VI, @splat(ry0));
                const m0 = ~((ra | (hm1 - ra)) >> sh) & colm;
                const m1 = ~((rb | (hm1 - rb)) >> sh) & colm & cross;
                const off: VI = @splat((ry0 - by0) * wi);
                id0 = ((ra * wv + ccv + off) & m0) | (dummy0 & ~m0);
                id1 = ((rb * wv + ccv + off) & m1) | (dummy1 & ~m1);
            }
            if (n == 8) {
                inline for (0..8) |l| {
                    buf[@intCast(id0[l])] += v0v[l];
                    buf[@intCast(id1[l])] += v1v[l];
                }
            } else for (0..n) |l| {
                buf[@intCast(id0[l])] += v0v[l];
                buf[@intCast(id1[l])] += v1v[l];
            }
        }
    }
};

fn needleStep(w: usize, buf: []f32, nd: Needle, fy0: f32, sy0: f32, sy1: f32, c0: f32, lo: f32, hi: f32) void {
    const pa = nd.pa;
    const pb = nd.pb;
    const g = nd.g;
    const steep = nd.steep;
    const ua = @max(c0, lo);
    const ub = @min(c0 + 1, hi);
    if (!(ub > ua)) return;
    const um = (ua + ub) * 0.5;
    const ink = nd.ka * (ub - ua) * (1 - (um - pa) * nd.inv);
    const b0 = pb + g * (ua - pa);
    const b1 = pb + g * (ub - pa);
    const f0 = @floor(b0);
    const f1 = @floor(b1);
    const cm = c0 + 0.5;
    if (f0 == f1) {
        if (steep) needleDeposit(w, buf, fy0, sy0, sy1, b0, cm, ink) else needleDeposit(w, buf, fy0, sy0, sy1, cm, b0, ink);
        return;
    }
    const cut = @max(f0, f1);
    const frac = @min(@abs(cut - b0) * nd.invg / (ub - ua), 1);
    if (steep) {
        needleDeposit(w, buf, fy0, sy0, sy1, b0, cm, ink * frac);
        needleDeposit(w, buf, fy0, sy0, sy1, b1, cm, ink * (1 - frac));
    } else {
        needleDeposit(w, buf, fy0, sy0, sy1, cm, b0, ink * frac);
        needleDeposit(w, buf, fy0, sy0, sy1, cm, b1, ink * (1 - frac));
    }
}
