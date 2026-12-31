//! Paths gigantes en flujo. Cuando un path pasa de SPILL_PTS puntos deja de guardarse entero: sus
//! segmentos salen por bloques (sin copias por crecimiento) hacia acumuladores del tamaño de la
//! región o hacia un almacén por trozos.
//!
//! El operador de pintado (S, f, f*, B, W n...) no se conoce hasta el final, pero mientras se
//! construye el path el estado gráfico no cambia. Lo decide el primer bloque:
//!  - acumuladores, si sus segmentos son cortos, el trazo es fino (raster.thinStroke) y el relleno
//!    liso y sin recorte convexo: tinta del trazo fino, área con signo del relleno (como
//!    raster.fill, por bandas de 32 filas) y, si el path es una nube de agujas, sus muestras
//!    (nube.zig). Cada píxel suma lo mismo y en el mismo orden que con el path entero.
//!  - almacén, en otro caso: los bloques se guardan tal cual y al pintar se rehace el path (lo
//!    mismo que sin esto, menos la holgura del crecimiento). Si es una nube de agujas, sus muestras
//!    se encienden a la vez y su relleno no necesita rehacerlo.
//! Los bloques se procesan en un hilo propio mientras el intérprete sigue leyendo, por rondas de
//! varios bloques: mientras las bandas suman los de una ronda (cada banda, los suyos en orden),
//! se preparan los de la siguiente. Un bloque suele ocupar una franja estrecha de la página, así
//! que con varios a la vez trabajan más bandas.
const std = @import("std");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const parallel = @import("../parallel.zig");
const nube = @import("nube.zig");
const heap = @import("../heap.zig");
const Matrix = geom.Matrix;
const IRect = geom.IRect;
const Path = geom.Path;
const Verb = geom.Verb;
const Allocator = std.mem.Allocator;

/// Puntos a partir de los que un path va por bloques (y tamaño de cada bloque).
pub const SPILL_PTS: usize = 1 << 15;
/// Filas por banda: las de raster.fill (el recorte de cada arista a su banda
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
    /// el relleno probaría nube.fill
    needle_ok: bool,
    /// sin acumuladores por bloque (para comparar en las pruebas)
    no_tiles: bool = false,
};

pub const Mode = enum { undecided, eager, store };

/// tiempos (ns) con ZPDF_PROF: espera del intérprete, preparación de bloques (suma de tareas),
/// rondas de bandas
pub var prof_wait = std.atomic.Value(u64).init(0);
pub var prof_prep = std.atomic.Value(u64).init(0);
pub var prof_bands = std.atomic.Value(u64).init(0);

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

/// trozos como mucho de una banda de agujas
const MAX_SPLIT: usize = BH / MIN_ROWS;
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

const MAX_NDL_SPANS: usize = 8_000_000;

const Ndl = struct {
    /// Tramos de agujas acumulados en flujo; se rasterizan por bandas en `u128` (`nube.fillSpans`),
    /// evitando reservar un búfer completo de ~1 GB y cuadruplicando la resolución (256×128).
    spans: std.ArrayList(nube.Span) = .empty,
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

/// Un bloque ya sumado en acumuladores propios, del tamaño de las filas que ocupa: se suman a los
/// del path en el orden de los bloques. Así un bloque es una sola tarea, sin recorrerlo una vez
/// por banda ni guardar sus aristas.
const Tile = struct {
    ok: bool = false,
    /// filas (locales a la región) y memoria: trazo (w por fila) y área (w + 2 por fila)
    r0: usize = 0,
    rows: usize = 0,
    mem: std.ArrayList(f32) = .empty,
    mm: std.ArrayList(u32) = .empty,
    dev: std.ArrayList([2]f64) = .empty,
    /// caja de los puntos y aristas no horizontales
    minx: f64 = 0,
    miny: f64 = 0,
    maxx: f64 = 0,
    maxy: f64 = 0,
    nlines: usize = 0,

    fn deinit(t: *Tile, gpa: Allocator) void {
        t.mem.deinit(gpa);
        t.mm.deinit(gpa);
        t.dev.deinit(gpa);
    }
};

/// Un bloque preparado: sus trozos del trazo fino, aristas y agujas, y para cada banda los
/// índices (en orden) de las agujas que pueden tocarla.
const Prep = struct {
    blk: Path = .{},
    chunks: std.ArrayList(raster.ThinChunk) = .empty,
    ap: [AREA_PARTS]AreaPart = .{ .{}, .{}, .{}, .{} },
    nparts: usize = 0,
    needles: std.ArrayList(nube.Span) = .empty,
    noff: std.ArrayList(u32) = .empty,
    nidx: std.ArrayList(u32) = .empty,
    /// trabajo estimado de las agujas en cada banda (pasos y un fijo por aguja)
    nload: std.ArrayList(f32) = .empty,
    do_thin: bool = false,
    do_ndl: bool = false,
    /// estado final del trazo fino de este bloque (y si empezó independiente por empezar en .move)
    thin_end: raster.ThinChunk = .{},
    thin_indep: bool = false,
    /// lo que sigue a este bloque empieza en un moveto
    cut: bool = false,
    tile: Tile = .{},

    fn deinitData(q: *Prep, gpa: Allocator) void {
        q.tile.deinit(gpa);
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
    /// descomposición del path en agujas (sigue de un bloque a otro)
    ndl_b: nube.Builder,
    /// algún bloque ya preparado no es una nube de agujas (se suelta en un punto seguro)
    ndl_broken: bool = false,
    /// los bloques se suman en acumuladores propios (hasta el primero en el que no conviene)
    tiled: bool = false,
    /// al rehacer la preparación de unos bloques: sus agujas ya están
    ndl_skip: bool = false,
    /// bloques guardados (modo almacén)
    store: std.ArrayList(Path) = .empty,
    store_verbs: usize = 0,
    store_dy_work: usize = 0,
    store_truncated: bool = false,
    nverbs: usize = 0,
    dir_stats: raster.DirStats = .{},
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
        b.* = .{ .ndl_b = .{ .m = p.m, .region = p.region }, .gpa = gpa, .p = p, .w = w, .h = h, .nb = (h + BH - 1) / BH };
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
            // (rmin y rmax son una sola reserva)
            gpa.free(a.rmin.ptr[0 .. 2 * b.h]);
            a.edges.deinit(gpa);
        }
        b.dropNeedles();
        b.ndl_b.deinit(gpa);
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
        if (b.ndl) |*nd| nd.spans.deinit(b.gpa);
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
        _ = prof_wait.fetchAdd(@intCast(std.time.nanoTimestamp() - tw), .monotonic);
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
        if (b.p.thin_ok) b.dir_stats.addPath(&blk, b.p.m);
        // el path sigue con el resto (punto actual e inicio no cambian)
        path.verbs = nxt.verbs;
        path.pts = nxt.pts;
        b.nverbs += sv;
        b.mu.lock();
        const s = (b.head + b.n) % QCAP;
        b.slots[s].blk = blk;
        b.slots[s].cut = at_move and k > 0;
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

    /// Topes de almacén en modo `.store` (corta paths hostiles de 20M de segmentos largos sin
    /// afectar a los caminos en flujo `b.thin` ni `b.ndl`, que consumen los bloques antes de `recycle`).
    const MAX_STORE_VERBS: usize = 2_000_000;
    const MAX_STORE_DY_WORK: usize = 200_000_000;

    /// Bloque ya procesado: al almacén o de vuelta como búfer libre.
    fn recycle(b: *Big, blk: Path) void {
        var q = blk;
        if (b.mode == .store and !b.store_truncated) {
            const nv = q.verbs.items.len;
            var dy_work: usize = 0;
            const pts = q.pts.items;
            const max_dy: f64 = @floatFromInt(@max(b.h, 1));
            const m = b.p.m;
            var pi: usize = 0;
            var sy: f64 = 0;
            var py: f64 = 0;
            var has_sub = false;
            for (q.verbs.items) |v| {
                switch (v) {
                    .move => {
                        if (pi < pts.len) {
                            const pt = pts[pi];
                            pi += 1;
                            py = m.b * pt[0] + m.d * pt[1] + m.f;
                            sy = py;
                            has_sub = true;
                        }
                    },
                    .line => {
                        if (pi < pts.len) {
                            const pt = pts[pi];
                            pi += 1;
                            const cy = m.b * pt[0] + m.d * pt[1] + m.f;
                            if (has_sub) {
                                const dy = @abs(cy - py);
                                if (std.math.isFinite(dy)) dy_work +|= @intFromFloat(@min(dy, max_dy));
                            }
                            py = cy;
                        }
                    },
                    .curve => {
                        if (pi + 2 < pts.len) {
                            const c1y = m.b * pts[pi][0] + m.d * pts[pi][1] + m.f;
                            const c2y = m.b * pts[pi + 1][0] + m.d * pts[pi + 1][1] + m.f;
                            const ey = m.b * pts[pi + 2][0] + m.d * pts[pi + 2][1] + m.f;
                            pi += 3;
                            if (has_sub) {
                                const ylo = @min(@min(py, ey), @min(c1y, c2y));
                                const yhi = @max(@max(py, ey), @max(c1y, c2y));
                                const dy = yhi - ylo;
                                if (std.math.isFinite(dy)) dy_work +|= @intFromFloat(@min(dy, max_dy));
                            }
                            py = ey;
                        } else pi = pts.len;
                    },
                    .close => {
                        if (has_sub) {
                            const dy = @abs(sy - py);
                            if (std.math.isFinite(dy)) dy_work +|= @intFromFloat(@min(dy, max_dy));
                            py = sy;
                        }
                    },
                }
            }
            if (b.store_verbs +| nv <= MAX_STORE_VERBS and b.store_dy_work +| dy_work <= MAX_STORE_DY_WORK) {
                b.store_verbs += nv;
                b.store_dy_work += dy_work;
                b.store.append(b.gpa, q) catch {
                    q.deinit(b.gpa);
                    b.failed = true;
                };
                return;
            }
            b.store_truncated = true;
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
            if (b.p.thin_ok) b.dir_stats.addPath(path, b.p.m);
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
        if (b.ndl) |*nd| if (!b.ndl_broken) {
            if (try b.ndl_b.finish(b.gpa, &nd.spans) and nd.spans.items.len <= MAX_NDL_SPANS and b.ndl_b.isCloud() and nube.fitsSpans(nd.spans.items, b.p.region) and try b.lightRest()) {
                // Listo para emitir por bandas en `emitNeedles`.
            } else {
                b.ndl_broken = true;
                b.dropNeedles();
            }
        };
    }

    /// Comprueba si lo que hay entre las agujas (`nube.Builder.rest`) tiene giros al revés.
    /// El pintado real de `rest` ocurre por bandas en `nube.fillSpans` dentro de `emitNeedles`.
    fn lightRest(b: *Big) !bool {
        if (b.ndl_b.rest.items.len == 0) return true;
        const Job = struct {
            b: *Big,
            back: std.atomic.Value(usize) = .init(0),
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), bi: usize) void {
                const bb = j.b;
                const y0 = bi * BH;
                const y1 = @min(bb.h, y0 + BH);
                const n = bb.ndl_b.lightRest(nube.Word, heap.gpa, null, bb.w, y0, y1) catch return j.failed.store(true, .monotonic);
                _ = j.back.fetchAdd(n, .monotonic);
            }
        };
        var job = Job{ .b = b };
        parallel.forEach(b.nb, &job, Job.run);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        return job.back.load(.monotonic) <= nube.MAX_BACK_BITS * 64;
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
        if (p.thin_ok and p.area_ok and cheap and !p.region.isEmpty() and !piledUp(blk)) {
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
            b.tiled = blk.verbs.items[0] == .move and !p.no_tiles;
        } else {
            b.mode = .store;
            // Si el path solo acaba trazándose fino (`S`), `piledUp` no afecta a la tinta del
            // trazo: acumular `b.thin` por bloques evita materializar millones de vértices.
            if (p.thin_ok and cheap and !p.region.isEmpty()) {
                const acc = try gpa.alloc(f32, b.w * b.h);
                errdefer gpa.free(acc);
                const rows = try gpa.alloc(u8, b.h);
                errdefer gpa.free(rows);
                const mark = try gpa.alloc(u8, (b.h + TBH - 1) / TBH);
                @memset(acc, 0);
                @memset(rows, 0);
                const r = p.region;
                b.thin = .{ .acc = acc, .rows = rows, .mark = mark, .base = .{ .acc = acc, .rows = rows, .w = b.w, .h = b.h, .x0 = @floatFromInt(r.x0), .y0 = @floatFromInt(r.y0), .wd = p.wdev, .cap = p.cap, .band_lo = 0, .band_hi = @floatFromInt(b.h) } };
            }
        }
        if (p.needle_ok and !p.region.isEmpty() and p.region.w() *| nube.SUB *| @sizeOf(nube.Word) <= nube.MAX_BAND_BYTES and canBeNeedles(blk)) {
            b.ndl = .{};
        }
    }

    /// Suma un bloque entero (subtrayectos completos de rectas) en acumuladores propios. Deja
    /// `tile.ok` a false si no conviene o no se puede: va por bandas, como los demás.
    fn tileBlock(b: *Big, q: *Prep) !void {
        const t = &q.tile;
        t.ok = false;
        const V = q.blk.verbs.items;
        const P = q.blk.pts.items;
        if (!q.cut or V.len == 0 or V[0] != .move) return;
        for (V) |v| if (v == .curve) return;
        const gpa = b.gpa;
        const m = b.p.m;
        var lo: @Vector(2, f64) = @splat(std.math.inf(f64));
        var hi: @Vector(2, f64) = @splat(-std.math.inf(f64));
        // (con algún NaN, min y max pueden no verlo: la suma sí)
        var chk: @Vector(2, f64) = @splat(0);
        for (P) |u| {
            const v: @Vector(2, f64) = m.apply(u[0], u[1]);
            lo = @min(lo, v);
            hi = @max(hi, v);
            chk += v - v;
        }
        t.minx = lo[0];
        t.miny = lo[1];
        t.maxx = hi[0];
        t.maxy = hi[1];
        t.nlines = 0;
        const lim = 1e7;
        if (!(lo[0] > -lim and lo[1] > -lim and hi[0] < lim and hi[1] < lim) or chk[0] + chk[1] != 0) return;
        const reg = b.p.region;
        const ox: f64 = @floatFromInt(reg.x0);
        const oy: f64 = @floatFromInt(reg.y0);
        const hf: f64 = @floatFromInt(b.h);
        const wf: f64 = @floatFromInt(b.w);
        const mg = 1 + @max(b.p.wdev, 0);
        const ya = std.math.clamp(@floor(lo[1] - oy - mg), 0, hf);
        const yb = std.math.clamp(@floor(hi[1] - oy + mg) + 1, 0, hf);
        t.r0 = @intFromFloat(ya);
        t.rows = @as(usize, @intFromFloat(yb)) - t.r0;
        const w = b.w;
        const n1 = t.rows * w;
        const n2 = t.rows * (w + 2);
        // muchas filas para pocos puntos: borrar y sumar costaría más que dibujar
        if (n1 > 8 * @max(P.len, 1024)) return;
        try t.mem.resize(gpa, n1 + n2);
        @memset(t.mem.items, 0);
        try t.mm.resize(gpa, 2 * t.rows);
        const rmin = t.mm.items[0..t.rows];
        const rmax = t.mm.items[t.rows..];
        @memset(rmin, std.math.maxInt(u32));
        @memset(rmax, 0);
        const y0 = oy + ya;
        // los puntos, a dispositivo (aparte: si un bloque anterior no puede ir así, este se rehace
        // por bandas desde los suyos)
        try t.dev.resize(gpa, P.len);
        const D = t.dev.items;
        for (P, D) |u, *d| d.* = m.apply(u[0], u[1]);
        var k = TileKernel{
            .thin = t.mem.items[0..n1],
            .area = t.mem.items[n1..],
            .rmin = rmin,
            .rmax = rmax,
            .w = w,
            .h = t.rows,
            .wf = wf,
            .hf = @floatFromInt(t.rows),
            .ox = ox,
            .oy = y0,
            .wd = b.p.wdev,
        };
        // (sin recortar: todo dentro, con un píxel de margen)
        if (lo[0] - ox >= 1 and hi[0] - ox < wf - 1 and lo[1] - y0 >= 0 and hi[1] - y0 < k.hf) {
            k.walk(true, V, D, b);
        } else k.walk(false, V, D, b);
        t.nlines = k.nlines;
        t.ok = true;
    }

    /// Suma al path los acumuladores de un bloque.
    fn addTile(b: *Big, t: *const Tile) void {
        const w = b.w;
        const n1 = t.rows * w;
        const th = &b.thin.?;
        const a = &b.area.?;
        addTo(th.acc[t.r0 * w ..][0..n1], t.mem.items[0..n1]);
        @memset(th.rows[t.r0..][0..t.rows], 1);
        addTo(a.acc[t.r0 * (w + 2) ..][0 .. t.rows * (w + 2)], t.mem.items[n1..]);
        for (t.mm.items[0..t.rows], t.mm.items[t.rows..], t.r0..) |mn, mx, r| {
            a.rmin[r] = @min(a.rmin[r], mn);
            a.rmax[r] = @max(a.rmax[r], mx);
        }
        const e = &a.edges;
        e.minx = @min(e.minx, @as(f32, @floatCast(t.minx)));
        e.maxx = @max(e.maxx, @as(f32, @floatCast(t.maxx)));
        e.miny = @min(e.miny, @as(f32, @floatCast(t.miny)));
        e.maxy = @max(e.maxy, @as(f32, @floatCast(t.maxy)));
        a.nlines += t.nlines;
    }

    /// Nada que sumar hasta que lo diga cada parte.
    fn prepReset(b: *Big, q: *Prep) void {
        q.do_thin = false;
        // (al rehacer una preparación, las agujas ya están sacadas)
        if (!b.ndl_skip) q.do_ndl = false;
        q.nparts = 0;
        q.tile.ok = false;
        if (b.area == null or b.tiled) return;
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
        const nd = if (b.ndl) |*x| x else return;
        if (b.ndl_broken) return;
        q.do_ndl = false;
        if (try b.ndl_b.feed(b.gpa, &q.blk, &nd.spans)) {
            if (nd.spans.items.len > MAX_NDL_SPANS) b.ndl_broken = true;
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
        a.edges.pos_area += e.pos_area;
        a.edges.neg_area += e.neg_area;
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
            n_tile: usize,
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
                if (idx >= j.n_prep - j.n_tile) {
                    bb.tileBlock(j.prep[idx - (j.n_prep - j.n_tile)]) catch j.failed.store(true, .monotonic);
                    return;
                }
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
        if (prep.len > 0 and b.thin != null and !b.tiled) {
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
        if (prep.len > 0 and b.ndl != null and !b.ndl_broken and !b.ndl_skip) {
            ndl_prep = n_prep;
            n_prep += 1;
        }
        n_prep += nruns;
        const n_tile: usize = if (b.tiled) prep.len else 0;
        n_prep += n_tile;
        // los bloques con acumuladores propios van siempre antes que los demás
        for (sum) |q| {
            if (q.tile.ok) b.addTile(&q.tile);
        }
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
        const total = n_prep + n_thin + n_area;
        if (total > 0) {
            var job = Job{ .b = b, .sum = sum, .prep = prep, .items = items[0..nitems], .runs = runs[0 .. nruns + 1], .truns = truns[0 .. n_truns + 1], .n_truns = n_truns, .ndl_prep = ndl_prep, .n_prep = n_prep, .n_tile = n_tile, .n_thin = n_thin, .n_area = n_area };
            const tb = std.time.nanoTimestamp();
            parallel.forEach(total, &job, Job.run);
            _ = prof_bands.fetchAdd(@intCast(std.time.nanoTimestamp() - tb), .monotonic);
            if (job.failed.load(.monotonic)) return error.OutOfMemory;
        }
        // lo preparado: trazo fino (enlazado del estado inicial de los bloques independientes) y
        // contadores del área (en orden)
        if (b.thin) |*t| if (prep.len > 0 and !b.tiled) {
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
        if (n_tile > 0) {
            for (prep, 0..) |q, i| {
                if (q.tile.ok) continue;
                // desde este bloque, por bandas
                b.tiled = false;
                for (prep[i..]) |x| x.tile.ok = false;
                b.ndl_skip = true;
                defer b.ndl_skip = false;
                try b.runRound(&.{}, prep[i..]);
                break;
            }
        }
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

    /// ¿Se ha acumulado la tinta del trazo fino por bloques?
    pub fn hasThin(b: *const Big) bool {
        return b.thin != null;
    }

    pub fn needleRegion(b: *const Big) IRect {
        return b.p.region;
    }

    /// Cobertura de las agujas a partir de sus tramos, por bandas en `u128` (`nube.fillSpans`).
    pub fn emitNeedles(b: *Big, sink: anytype) void {
        const nd = b.ndl orelse return;
        nube.fillSpans(b.gpa, nd.spans.items, &b.ndl_b, b.p.region, sink) catch {};
    }

    /// Tinta del trazo fino, como thinStroke.
    pub fn emitThin(b: *Big, sink: anytype) !void {
        const crowded = !b.dir_stats.isHatch();
        const Fin = struct {
            b: *Big,
            sink: @TypeOf(sink),
            crowded: bool,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), bi: usize) void {
                const bb = j.b;
                const lo = bi * BH;
                raster.thinFinish(@import("../heap.zig").gpa, &bb.thin.?.base, bb.p.region, j.sink, lo, @min(bb.h, lo + BH), j.crowded) catch j.failed.store(true, .monotonic);
            }
        };
        var fin = Fin{ .b = b, .sink = sink, .crowded = crowded };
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
    pub fn emitArea(b: *Big, rule: raster.FillRule, reg: IRect, sink: anytype) !void {
        if (reg.isEmpty()) return;
        const Job = struct {
            b: *Big,
            rule: raster.FillRule,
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
                        const c = raster.applyRule(s, j.rule);
                        cov[x - mn] = c;
                        if (c > 0) any = true;
                    }
                    if (any) j.sink.span(r0.y0 + @as(i32, @intCast(y)), r0.x0 + @as(i32, @intCast(mn)), cov[0 .. mx - mn]);
                }
            }
        };
        var job = Job{ .b = b, .rule = rule, .reg = reg, .sink = sink };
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

fn addTo(dst: []f32, src: []const f32) void {
    for (dst, src) |*d, x| d.* += x;
}

/// Inversos de los números pequeños (casi todos los segmentos de un bloque son cortos).
const INV: [17]f64 = blk: {
    var t: [17]f64 = undefined;
    t[0] = 1;
    for (1..17) |i| t[i] = 1.0 / @as(f64, i);
    break :blk t;
};
const INV_P: *const [17]f64 = &INV;

/// Suma de los segmentos de un bloque: tinta del trazo fino (como raster.ThinAcc.seg) y área con
/// signo (como raster.accLine), a la vez.
const TileKernel = struct {
    thin: []f32,
    area: []f32,
    rmin: []u32,
    rmax: []u32,
    w: usize,
    h: usize,
    wf: f64,
    hf: f64,
    ox: f64,
    oy: f64,
    wd: f64,
    nlines: usize = 0,

    fn walk(k: *TileKernel, comptime inside: bool, V: []const Verb, D: []const [2]f64, b: *const Big) void {
        var pi: usize = 0;
        var cur = [2]f64{ 0, 0 };
        var start = cur;
        var has_seg = false;
        var saw_zero = false;
        for (V) |v| switch (v) {
            .move => {
                k.endSub(inside, cur, start, has_seg, saw_zero, b);
                cur = D[pi];
                start = cur;
                pi += 1;
                has_seg = false;
                saw_zero = false;
            },
            .line => {
                const q = D[pi];
                pi += 1;
                if (q[0] == cur[0] and q[1] == cur[1]) {
                    saw_zero = true;
                } else {
                    has_seg = true;
                    k.ink(inside, cur, q);
                    k.edge(inside, cur, q);
                }
                cur = q;
            },
            .close => {
                if (cur[0] == start[0] and cur[1] == start[1]) {
                    if (!has_seg) saw_zero = true;
                } else {
                    has_seg = true;
                    k.ink(inside, cur, start);
                    k.edge(inside, cur, start);
                }
                cur = start;
            },
            .curve => unreachable,
        };
        k.endSub(inside, cur, start, has_seg, saw_zero, b);
    }

    /// Fin de un subtrayecto: su punto, si no tiene longitud, y el cierre de su relleno.
    inline fn endSub(k: *TileKernel, comptime inside: bool, cur: [2]f64, start: [2]f64, has_seg: bool, saw_zero: bool, b: *const Big) void {
        if (saw_zero and !has_seg) {
            @branchHint(.unlikely);
            var t = b.thin.?.base;
            t.acc = k.thin;
            t.h = k.h;
            t.y0 = k.oy;
            t.band_lo = 0;
            t.band_hi = k.hf;
            // (las filas se marcan al sumar el bloque)
            t.dotIn(false, cur[0], cur[1]);
        }
        if (cur[0] != start[0] or cur[1] != start[1]) k.edge(inside, cur, start);
    }

    inline fn ink(k: *TileKernel, comptime inside: bool, a: [2]f64, e: [2]f64) void {
        const ax = a[0];
        const ay = a[1];
        const bx = e[0];
        const by = e[1];
        if (!std.math.isFinite(ax) or !std.math.isFinite(ay) or !std.math.isFinite(bx) or !std.math.isFinite(by)) return;
        const dx = bx - ax;
        const dy = by - ay;
        const len = if (dx == 0 or dy == 0) @abs(dx) + @abs(dy) else @sqrt(dx * dx + dy * dy);
        if (!(len > 0) or !std.math.isFinite(len)) return;
        if (inside) {
            const nf = @max(@ceil(len * 2), 1);
            const n: usize = @intCast(@as(i32, @intFromFloat(std.math.clamp(nf, 1.0, 1e6))));
            const inv = if (n < INV.len) INV_P[n] else 1.0 / nf;
            const v: f32 = @floatCast(k.wd * len * inv);
            for (0..n) |i| {
                const tt = (@as(f64, @floatFromInt(@as(u32, @intCast(i)))) + 0.5) * inv;
                const px = ax + dx * tt - k.ox;
                const py = ay + dy * tt - k.oy;
                if (!(px >= 0 and py >= 0 and px < k.wf and py < k.hf)) continue;
                const ix: usize = @intCast(@as(i32, @intFromFloat(px)));
                const iy: usize = @intCast(@as(i32, @intFromFloat(py)));
                k.thin[iy * k.w + ix] += v;
            }
            return;
        }
        const ts = raster.clipSegT(ax, ay, bx, by, k.ox, k.oy, k.ox + k.wf, k.oy + k.hf) orelse return;
        if (len <= 500_000.0) {
            const nf = @max(@ceil(len * 2), 1.0);
            const n: usize = @intCast(@as(i32, @intFromFloat(nf)));
            const inv = if (n < INV.len) INV_P[n] else 1.0 / nf;
            const v: f32 = @floatCast(k.wd * len * inv);
            const s0: usize = @intFromFloat(@max(0.0, @floor(ts[0] * nf - 1.0)));
            const s1: usize = @min(n, @as(usize, @intFromFloat(@ceil(ts[1] * nf + 1.0))));
            for (s0..s1) |i| {
                const tt = (@as(f64, @floatFromInt(@as(u32, @intCast(i)))) + 0.5) * inv;
                const px = ax + dx * tt - k.ox;
                const py = ay + dy * tt - k.oy;
                if (!(px >= 0 and py >= 0 and px < k.wf and py < k.hf)) continue;
                const ix: usize = @intCast(@as(i32, @intFromFloat(px)));
                const iy: usize = @intCast(@as(i32, @intFromFloat(py)));
                k.thin[iy * k.w + ix] += v;
            }
        } else {
            const cax = ax + dx * ts[0];
            const cay = ay + dy * ts[0];
            const cdx = dx * (ts[1] - ts[0]);
            const cdy = dy * (ts[1] - ts[0]);
            const clen = if (cdx == 0 or cdy == 0) @abs(cdx) + @abs(cdy) else @sqrt(cdx * cdx + cdy * cdy);
            if (!(clen > 0) or !std.math.isFinite(clen)) return;
            const nf = @max(@ceil(clen * 2), 1.0);
            const n: usize = @intCast(@as(i32, @intFromFloat(std.math.clamp(nf, 1.0, 1e6))));
            const inv = if (n < INV.len) INV_P[n] else 1.0 / nf;
            const v: f32 = @floatCast(k.wd * clen * inv);
            for (0..n) |i| {
                const tt = (@as(f64, @floatFromInt(@as(u32, @intCast(i)))) + 0.5) * inv;
                const px = cax + cdx * tt - k.ox;
                const py = cay + cdy * tt - k.oy;
                if (!(px >= 0 and py >= 0 and px < k.wf and py < k.hf)) continue;
                const ix: usize = @intCast(@as(i32, @intFromFloat(px)));
                const iy: usize = @intCast(@as(i32, @intFromFloat(py)));
                k.thin[iy * k.w + ix] += v;
            }
        }
    }

    inline fn edge(k: *TileKernel, comptime inside: bool, a: [2]f64, e: [2]f64) void {
        const y0: f32 = @floatCast(a[1]);
        const y1: f32 = @floatCast(e[1]);
        if (y0 == y1) return;
        k.nlines += 1;
        const x0: f32 = @floatCast(a[0]);
        const x1: f32 = @floatCast(e[0]);
        const ox: f32 = @floatCast(k.ox);
        const oy: f32 = @floatCast(k.oy);
        const w2 = k.w + 2;
        if (inside and x0 == x1) {
            // vertical: la misma columna en todas sus filas
            const x = x0 - ox;
            const up = y0 < y1;
            const dir: f32 = if (up) 1 else -1;
            const ya = (if (up) y0 else y1) - oy;
            const yb = (if (up) y1 else y0) - oy;
            if (!(x >= 0 and x < @as(f32, @floatFromInt(k.w)) and ya >= 0 and ya < @as(f32, @floatFromInt(k.h)))) return;
            const c: usize = @intCast(@as(i32, @intFromFloat(x)));
            const f = x - @floor(x);
            var row: usize = @intCast(@as(i32, @intFromFloat(ya)));
            var y = ya;
            while (y < yb and row < k.h) : (row += 1) {
                const yn = @min(@as(f32, @floatFromInt(@as(u32, @intCast(row + 1)))), yb);
                const hh = dir * (yn - y);
                const r = k.area[row * w2 + c ..][0..2];
                r[0] += hh * (1 - f);
                r[1] += hh * f;
                k.rmin[row] = @min(k.rmin[row], @as(u32, @intCast(c)));
                k.rmax[row] = @max(k.rmax[row], @as(u32, @intCast(c + 1)));
                y = yn;
            }
            return;
        }
        raster.accLine(k.area, w2, k.w, k.h, k.rmin, k.rmax, x0 - ox, y0 - oy, x1 - ox, y1 - oy);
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
inline fn needleBands(nd: nube.Span, nb: usize) ?[2]usize {
    const a = @as(usize, @intCast(nd.t0)) / (BH * nube.SUB);
    const e = @as(usize, @intCast(nd.t1 - 1)) / (BH * nube.SUB);
    if (a >= nb) return null;
    return .{ a, @min(e, nb - 1) };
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

/// ¿Son figuras unas encima de otras? (Muchas, y sus áreas suman más de la mitad de la caja de todas.)
/// El acumulador de área cuenta dos veces lo que se pisa dentro de un píxel, y luego no se puede
/// deshacer: esos paths se guardan enteros y los pinta raster.fill, que elige el modo solape.
fn piledUp(blk: *const Path) bool {
    const pts = blk.pts.items;
    var lo = [2]f64{ std.math.inf(f64), std.math.inf(f64) };
    var hi = [2]f64{ -std.math.inf(f64), -std.math.inf(f64) };
    var sum: f64 = 0;
    var subs: usize = 0;
    var pi: usize = 0;
    var start: usize = 0;
    var a2: f64 = 0;
    for (blk.verbs.items) |v| {
        const n: usize = switch (v) {
            .move, .line => 1,
            .curve => 3,
            .close => 0,
        };
        if (v == .move) {
            sum += @abs(a2) / 2;
            a2 = 0;
            start = pi;
            subs += 1;
        }
        // (de una curva basta su final; relativo al principio, que no pierda cifras)
        if (n > 0 and v != .move and pi > 0) {
            const o = pts[start];
            const p = pts[pi - 1];
            const q = pts[pi + n - 1];
            a2 += (p[0] - o[0]) * (q[1] - o[1]) - (q[0] - o[0]) * (p[1] - o[1]);
        }
        if (n > 0) for (0..2) |k| {
            lo[k] = @min(lo[k], pts[pi + n - 1][k]);
            hi[k] = @max(hi[k], pts[pi + n - 1][k]);
        };
        pi += n;
    }
    sum += @abs(a2) / 2;
    return subs >= 100 and sum > 0.5 * (hi[0] - lo[0]) * (hi[1] - lo[1]);
}

// ------------------------------------------------------------ nube de agujas
// (lo mismo que nube.fill, por bloques)

/// Descarte rápido: casi ningún segmento curvo (la pila de nube.Builder valida lo demás).
fn canBeNeedles(path: *const Path) bool {
    if (path.verbs.items.len == 0) return false;
    var n: usize = 0;
    for (path.verbs.items) |v| {
        if (v == .curve) n += 1;
    }
    return n * 20 <= path.verbs.items.len;
}

/// Trabajo estimado de una aguja en la banda k (filas y un fijo).
inline fn needleLoad(nd: nube.Span, k: usize) f32 {
    const lo = @max(nd.t0, @as(i32, @intCast(k * BH * nube.SUB)));
    const hi = @min(nd.t1, @as(i32, @intCast((k + 1) * BH * nube.SUB)));
    return @as(f32, @floatFromInt(@max(hi - lo, 0))) / nube.SUB + 4;
}

test "bigpath: por bloques propios y por bandas, lo mismo" {
    const gpa = std.testing.allocator;
    const N = 160;
    const Sink = struct {
        px: []f32,
        pub fn canFull(_: *const @This()) bool {
            return false;
        }
        pub fn spanFull(_: *const @This(), _: i32, _: i32, _: usize) bool {
            return false;
        }
        pub fn span(s: *const @This(), y: i32, x: i32, cov: []const f32) void {
            const o = @as(usize, @intCast(y)) * N + @as(usize, @intCast(x));
            @memcpy(s.px[o..][0..cov.len], cov);
        }
    };
    var img: [2][3][]f32 = undefined;
    for (&img) |*a| for (a) |*p| {
        p.* = try gpa.alloc(f32, N * N);
        @memset(p.*, 0);
    };
    defer for (&img) |*a| for (a) |p| gpa.free(p);
    // triángulos menores que un píxel (cerrados: nube de agujas) por toda la página y un poco fuera
    for (0..2) |k| {
        const b = try Big.create(gpa, .{ .m = .{ .a = 0.5, .d = -0.5, .f = N }, .region = .{ .x0 = 0, .y0 = 0, .x1 = N, .y1 = N }, .wdev = 0.1, .thin_ok = true, .area_ok = true, .needle_ok = true, .no_tiles = k == 1 });
        defer b.destroy();
        var path = Path{};
        defer path.deinit(gpa);
        for (0..30000) |i| {
            const x = @as(f64, @floatFromInt(i % 170)) * 1.93 - 3;
            const y = @as(f64, @floatFromInt(i / 170)) * 1.87 - 3;
            try path.moveTo(gpa, x, y);
            try path.lineTo(gpa, x + 0.9, y);
            try path.lineTo(gpa, x + 0.9, y + 0.8);
            try path.close(gpa);
            if (path.pts.items.len >= SPILL_PTS) try b.spill(&path);
        }
        try b.finishBuild(&path);
        try std.testing.expect(b.mode == .eager and b.hasNeedles());
        var sk = [3]Sink{ .{ .px = img[k][0] }, .{ .px = img[k][1] }, .{ .px = img[k][2] } };
        b.emitNeedles(&sk[0]);
        try b.emitThin(&sk[1]);
        try b.emitArea(.nonzero, b.p.region, &sk[2]);
    }
    for (img[0], img[1], 0..) |a, c, j| {
        var sum: f64 = 0;
        for (a, c) |u, v| {
            try std.testing.expectApproxEqAbs(v, u, @as(f32, if (j == 0) 0 else 1e-4));
            sum += u;
        }
        try std.testing.expect(sum > 100);
    }
}

test "bigpath: un bloque que va por bandas detrás de otros con acumuladores propios" {
    const gpa = std.testing.allocator;
    const N = 160;
    const Sink = struct {
        px: []f32,
        pub fn canFull(_: *const @This()) bool {
            return false;
        }
        pub fn spanFull(_: *const @This(), _: i32, _: i32, _: usize) bool {
            return false;
        }
        pub fn span(s: *const @This(), y: i32, x: i32, cov: []const f32) void {
            const o = @as(usize, @intCast(y)) * N + @as(usize, @intCast(x));
            @memcpy(s.px[o..][0..cov.len], cov);
        }
    };
    // una curva en distintos sitios: los bloques de su ronda que ya iban aparte se rehacen
    for ([_]usize{ 5000, 40000, 70000, 100000 }) |curve| {
        var img: [2][2][]f32 = undefined;
        for (&img) |*a| for (a) |*p| {
            p.* = try gpa.alloc(f32, N * N);
            @memset(p.*, 0);
        };
        defer for (&img) |*a| for (a) |p| gpa.free(p);
        for (0..2) |k| {
            const b = try Big.create(gpa, .{ .m = .{ .a = 0.5, .d = -0.5, .f = N }, .region = .{ .x0 = 0, .y0 = 0, .x1 = N, .y1 = N }, .wdev = 0.1, .thin_ok = true, .area_ok = true, .needle_ok = false, .no_tiles = k == 1 });
            defer b.destroy();
            var path = Path{};
            defer path.deinit(gpa);
            for (0..120000) |i| {
                const x = @as(f64, @floatFromInt(i % 170)) * 1.93 - 3;
                const y = @as(f64, @floatFromInt(i / 170 % 170)) * 1.87 - 3;
                try path.moveTo(gpa, x, y);
                if (i == curve) try path.curveTo(gpa, x + 9, y, x + 9, y + 9, x, y + 9);
                try path.lineTo(gpa, x + 0.9, y);
                try path.lineTo(gpa, x + 0.9, y + 0.8);
                try path.close(gpa);
                if (path.pts.items.len >= SPILL_PTS) try b.spill(&path);
            }
            try b.finishBuild(&path);
            try std.testing.expect(b.mode == .eager);
            var sk = [2]Sink{ .{ .px = img[k][0] }, .{ .px = img[k][1] } };
            try b.emitThin(&sk[0]);
            try b.emitArea(.nonzero, b.p.region, &sk[1]);
        }
        for (img[0], img[1]) |a, c| {
            for (a, c) |u, v| try std.testing.expectApproxEqAbs(v, u, 2e-3);
        }
    }
}
