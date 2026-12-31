//! Contenido de página por bloques, en tres etapas que trabajan a la vez: un hilo descomprime
//! (Flate), tareas del pool leen los tokens de bloques enteros (números ya convertidos;
//! cada bloque desde su primer salto de línea) y el intérprete ejecuta, en orden. Si la lectura
//! de un bloque no empieza donde de verdad empieza un token (una cadena que cruza la línea), el
//! intérprete vuelve a leer ese bloque él mismo.
//!
//! El productor solo hace inflate sobre bytes ya en memoria (el fichero proyectado): no toca el
//! documento, que no es seguro entre hilos. Los bloques llevan delante un hueco donde el
//! consumidor copia lo que quedó sin ejecutar del bloque anterior (desde el último operador), así
//! que cada ventana es contigua sin copiar el bloque entero.
const std = @import("std");
const inflate = @import("../inflate.zig");
const symflate = @import("../symflate.zig");
const parallel = @import("../parallel.zig");
const platform = @import("../platform.zig");
const syn = @import("../syntax.zig");
const interp = @import("interp.zig");
const ppar = @import("ppar.zig");
const recs = @import("recs.zig");
const Allocator = std.mem.Allocator;

pub const Piece = union(enum) {
    /// Deflate sin cabecera zlib
    flate: []const u8,
    /// ya descodificado
    plain: []const u8,
};

const PREFIX: usize = 1 << 20;
/// Bloques pequeños: los tokens de cada uno (unas 2,5 veces sus bytes) viven hasta que se
/// ejecutan, así que la memoria en vuelo es NBUF veces eso. (El hueco PREFIX solo se toca en lo
/// que ocupa el resto copiado.)
const BLOCK: usize = 512 << 10;
const WIN = 32768;
/// Inflate en paralelo (symflate) solo para flujos Flate muy grandes.
const PAR_MIN: usize = 16 << 20;
/// Margen detrás de cada bloque: lo que symflate puede escribir de más.
const SLACK: usize = inflate.APPLY_SLACK;

const Block = struct {
    mem: []u8, // PREFIX + BLOCK + SLACK
    len: usize = 0, // bytes de datos (a partir de PREFIX)
    // lo que deja el lector de tokens (posiciones absolutas en mem)
    task: parallel.Async = .{ .func = lexTask },
    sh: *Shared = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    cache: recs.Cache = .{},
    /// inicio de la lectura especulativa (tras el primer salto de línea o blanco del bloque);
    /// null: no se leyó (lo hace el intérprete desde el resto anterior)
    cut: ?usize = null,
    err: bool = false,
    res: interp.LexRes = undefined,
    /// tokens desde `cut` hasta el último operador
    body: std.ArrayList(interp.Tok) = .empty,
    /// rachas de trazado de `body` y de `tail`
    runs: interp.PathRuns = .{},
    /// orden del bloque en el contenido
    seq: usize = 0,
    /// lo que el lector ya ejecutó, detrás de `body`, y los tokens que siguen
    spec: ppar.Spec = .{},
    tail: std.ArrayList(interp.Tok) = .empty,
};

/// Bloques en vuelo: el productor, los lectores y el intérprete trabajan sobre bloques distintos.
const NBUF = 18;

const Shared = struct {
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    blocks: [NBUF]Block,
    // bloques llenos, en orden
    order: [NBUF]u8 = undefined,
    order_head: usize = 0,
    order_n: usize = 0,
    free_mask: u32 = (@as(u32, 1) << NBUF) - 1,
    done: bool = false,
    stop: bool = false,
    pieces: []const Piece,
    nseq: usize = 0,
    pred: ppar.Pred = .{},

    fn takeFree(sh: *Shared) ?usize {
        sh.mutex.lock();
        defer sh.mutex.unlock();
        while (sh.free_mask == 0 and !sh.stop) sh.cond.wait(&sh.mutex);
        if (sh.stop) return null;
        const i: usize = @ctz(sh.free_mask);
        sh.free_mask &= ~(@as(u32, 1) << @intCast(i));
        sh.blocks[i].len = 0;
        return i;
    }
    /// Bloque lleno: a leer (una tarea del pool) y a la cola del intérprete.
    fn pushFull(sh: *Shared, i: usize) void {
        sh.nseq += 1;
        sh.blocks[i].seq = sh.nseq;
        sh.blocks[i].task.start();
        sh.mutex.lock();
        defer sh.mutex.unlock();
        sh.order[(sh.order_head + sh.order_n) % NBUF] = @intCast(i);
        sh.order_n += 1;
        sh.cond.broadcast();
    }
    /// Para el intérprete: el siguiente bloque en orden, ya leído (si nadie ha empezado a
    /// leerlo, lo lee él).
    fn popOrder(sh: *Shared) ?usize {
        const i = blk: {
            sh.mutex.lock();
            defer sh.mutex.unlock();
            while (sh.order_n == 0 and !sh.done) sh.cond.wait(&sh.mutex);
            if (sh.order_n == 0) return null;
            const i = sh.order[sh.order_head];
            sh.order_head = (sh.order_head + 1) % NBUF;
            sh.order_n -= 1;
            break :blk i;
        };
        sh.blocks[i].task.wait();
        return i;
    }
    fn release(sh: *Shared, i: usize) void {
        sh.mutex.lock();
        defer sh.mutex.unlock();
        sh.free_mask |= @as(u32, 1) << @intCast(i);
        sh.cond.broadcast();
    }
    fn finish(sh: *Shared) void {
        sh.mutex.lock();
        defer sh.mutex.unlock();
        sh.done = true;
        sh.cond.broadcast();
    }
};

const MAX_STREAM_OUT: usize = 4 << 30;

/// Productor: llena bloques con los trozos, en orden, con un salto de línea entre trozos.
fn produce(sh: *Shared, gpa: Allocator) void {
    defer sh.finish();
    // últimos 32 KiB de salida del trozo en curso: historial del inflate al empezar otro bloque
    const tail = gpa.alloc(u8, WIN) catch return;
    defer gpa.free(tail);
    var cur: ?usize = null;
    var total_out: usize = 0;
    // los primeros bloques, pequeños: el intérprete empieza antes
    var target: usize = 128 << 10;
    for (sh.pieces) |pc| {
        if (total_out >= MAX_STREAM_OUT) break;
        // bloque ya lleno (el final del trozo anterior puede pasar un poco del objetivo)
        if (cur) |bi| {
            if (sh.blocks[bi].len >= target) {
                sh.pushFull(bi);
                cur = null;
                target = @min(BLOCK, target * 2);
            }
        }
        switch (pc) {
            .plain => |d| {
                const lim = @min(d.len, MAX_STREAM_OUT -| total_out);
                total_out +|= lim;
                if (!appendBytes(sh, &cur, &target, d[0..lim])) return;
                if (lim < d.len) break;
            },
            .flate => |z| if (z.len >= PAR_MIN) {
                // grande: los códigos en paralelo y las copias aquí, directas a los bloques
                const Sink = struct {
                    sh: *Shared,
                    cur: *?usize,
                    target: *usize,
                    tail: []u8,
                    /// salida de este trozo justo antes de la posición de escritura (hasta WIN)
                    hl: usize = 0,
                    out_bytes: usize = 0,
                    total_out: *usize,
                    bomb: bool = false,
                    pub fn space(k: *@This()) !symflate.Space {
                        const bi = k.cur.* orelse blk: {
                            const n = k.sh.takeFree() orelse return error.Stopped;
                            const m = k.sh.blocks[n].mem;
                            @memcpy(m[PREFIX - k.hl .. PREFIX], k.tail[WIN - k.hl ..]);
                            k.cur.* = n;
                            break :blk n;
                        };
                        const b = &k.sh.blocks[bi];
                        return .{ .buf = b.mem, .o = PREFIX + b.len, .target = PREFIX + k.target.* };
                    }
                    pub fn wrote(k: *@This(), n: usize, z_pos: usize) !void {
                        k.out_bytes += n;
                        k.total_out.* +|= n;
                        // (como abajo: contra lo leído hasta aquí, no contra todo el flujo)
                        if (k.total_out.* > MAX_STREAM_OUT or (k.out_bytes > (1 << 30) and k.out_bytes > (z_pos + 1) * 200)) {
                            k.bomb = true;
                            return error.Stopped;
                        }
                        const b = &k.sh.blocks[k.cur.*.?];
                        b.len += n;
                        k.hl = @min(WIN, k.hl + n);
                        if (b.len < k.target.*) return;
                        @memcpy(k.tail[WIN - k.hl ..], b.mem[PREFIX + b.len - k.hl .. PREFIX + b.len]);
                        k.sh.pushFull(k.cur.*.?);
                        k.cur.* = null;
                        k.target.* = @min(BLOCK, k.target.* * 2);
                    }
                };
                // (la historia de este trozo empieza de cero: en un bloque nuevo)
                if (cur) |bi| {
                    if (sh.blocks[bi].len > 0) {
                        sh.pushFull(bi);
                        cur = null;
                    }
                }
                var sink = Sink{ .sh = sh, .cur = &cur, .target = &target, .tail = tail, .total_out = &total_out };
                symflate.run(gpa, z, &sink) catch |e| {
                    if (e == error.Stopped and !sink.bomb) return;
                    // sin memoria: lo que haya salido se queda (como un flujo dañado)
                };
                platform.releasePages(z);
            } else {
                // se descomprime directamente en los bloques, con el historial delante (en el
                // hueco PREFIX, que el lector solo usa después)
                var inf = inflate.Inflater(u8).init(z);
                // lo ya leído del fichero proyectado deja de contar en la memoria del proceso
                var released: usize = 0;
                defer platform.releasePages(z[released..]);
                var hl: usize = 0; // salida de este trozo justo antes de la posición de escritura
                var out_bytes: usize = 0;
                while (true) {
                    if (cur == null) {
                        const nbi = sh.takeFree() orelse return;
                        const t = @min(hl, WIN);
                        @memcpy(sh.blocks[nbi].mem[PREFIX - t .. PREFIX], tail[WIN - t ..]);
                        hl = t;
                        cur = nbi;
                    }
                    const bi = cur.?;
                    const b = &sh.blocks[bi];
                    const base = PREFIX + b.len - hl;
                    // hasta un poco más allá del objetivo (el inflate no llena justo hasta el final)
                    const end = PREFIX + @min(BLOCK, target + 512);
                    const r = inf.run(b.mem[base..end], hl, null, false) catch {
                        // (lo que salió antes del daño vale)
                        b.len += inf.valid -| hl;
                        break;
                    };
                    const delta = r.o - hl;
                    b.len += delta;
                    out_bytes += delta;
                    total_out +|= delta;
                    if (total_out > MAX_STREAM_OUT or (out_bytes > (1 << 30) and out_bytes > (inf.pos + 1) * 200)) break;
                    hl = r.o;
                    // a menudo: con 16 MB, en un flujo de 100 MB, hasta 17 MB del fichero contaban
                    if (inf.pos > released + (1 << 20)) {
                        const upto = @min(z.len, inf.pos) - (256 << 10);
                        platform.releasePages(z[released..upto]);
                        released = upto;
                    }
                    if (r.status == .done) break;
                    if (b.len >= target or r.status == .out_full) {
                        const t = @min(hl, WIN);
                        @memcpy(tail[WIN - t ..], b.mem[PREFIX + b.len - t .. PREFIX + b.len]);
                        sh.pushFull(bi);
                        cur = null;
                        target = @min(BLOCK, target * 2);
                    }
                }
            },
        }
        // separador entre trozos
        if (cur) |bi0| {
            if (sh.blocks[bi0].len >= BLOCK) {
                sh.pushFull(bi0);
                cur = null;
            }
        }
        const bi = cur orelse (sh.takeFree() orelse return);
        cur = bi;
        const b = &sh.blocks[bi];
        b.mem[PREFIX + b.len] = '\n';
        b.len += 1;
        if (b.len >= target) {
            sh.pushFull(bi);
            cur = null;
            target = @min(BLOCK, target * 2);
        }
    }
    if (cur) |bi| sh.pushFull(bi);
}

/// Copia `d` a los bloques (llenando hasta `target` cada uno). false: parada.
fn appendBytes(sh: *Shared, cur: *?usize, target: *usize, d: []const u8) bool {
    var off: usize = 0;
    while (off < d.len) {
        const bi = cur.* orelse (sh.takeFree() orelse return false);
        cur.* = bi;
        const b = &sh.blocks[bi];
        if (b.len < target.*) {
            const n = @min(target.* - b.len, d.len - off);
            @memcpy(b.mem[PREFIX + b.len ..][0..n], d[off..][0..n]);
            b.len += n;
            off += n;
        }
        if (b.len >= target.*) {
            sh.pushFull(bi);
            cur.* = null;
            target.* = @min(BLOCK, target.* * 2);
        }
    }
    return true;
}

/// Lectura de un bloque: desde su primer salto de línea (o blanco), sin saber cómo acabó el
/// anterior. El léxico no tiene estado entre tokens: el intérprete lee luego el resto del bloque
/// anterior hasta ahí y comprueba que el siguiente token empieza justo donde empezó esta lectura;
/// si no (una cadena o un comentario que cruzan el corte), lo lee él desde donde de verdad sigue.
fn lexTask(a: *parallel.Async) void {
    const b: *Block = @alignCast(@fieldParentPtr("task", a));
    const gpa = @import("../heap.zig").gpa;
    b.cut = null;
    b.err = false;
    b.body.clearRetainingCapacity();
    b.tail.clearRetainingCapacity();
    b.spec.on = false;
    b.runs.reset();
    const data = b.mem[PREFIX..][0..b.len];
    if (findCut(data)) |q| {
        _ = b.arena.reset(.retain_capacity);
        b.cut = PREFIX + q;
        lexBlock(b.sh, gpa, b, PREFIX + q, &b.cache, b.arena.allocator()) catch {
            b.err = true;
        };
    }
    // un bloque guarda o tokens o rachas de trazado, no la memoria de las dos cosas: la
    // de lo que no toca se suelta al cambiar el contenido de unos a otras
    if (b.runs.used == 0) {
        b.runs.trim(gpa);
    } else if (b.body.capacity > 8 * @max(b.body.items.len, 1024)) {
        b.body.shrinkAndFree(gpa, b.body.items.len);
    }
}

/// Lee un bloque desde `q`: hasta el primer punto limpio, tokens (`body`); desde ahí, si se sabe
/// qué estado suponer, los registros que se repiten se ejecutan ya (`spec`); el resto, tokens
/// (`tail`).
fn lexBlock(sh: *Shared, gpa: Allocator, b: *Block, q: usize, cache: *recs.Cache, scratch: Allocator) !void {
    const win = b.mem[0 .. PREFIX + b.len];
    cache.reset();
    b.runs.cache = cache;
    sh.pred.mu.lock();
    b.runs.stop_clean = sh.pred.valid;
    sh.pred.mu.unlock();
    b.res = try interp.lexFrom(gpa, win, q, null, false, &b.body, scratch, &b.runs);
    if (!b.res.clean) return;
    b.runs.stop_clean = false;
    b.spec.run(gpa, &sh.pred, cache, win, b.res.safe, b.seq);
    const r = try interp.lexFrom(gpa, win, b.spec.s1, null, false, &b.tail, scratch, &b.runs);
    // (lo leído hasta el punto limpio acaba en un operador)
    b.res.safe = r.safe;
    b.res.stop = r.stop;
}

/// Dónde empezar a leer un bloque sin saber lo anterior: tras el primer salto de línea o, si no
/// lo hay pronto, tras el primer blanco (en los primeros CUT_MAX bytes). null: no se lee.
fn findCut(data: []const u8) ?usize {
    const CUT_MAX = 64 << 10;
    const d = data[0..@min(data.len, CUT_MAX)];
    const q = std.mem.indexOfAny(u8, d, "\n\r") orelse std.mem.indexOfAny(u8, d, " \t\x00\x0c") orelse return null;
    if (q + 1 >= data.len) return null;
    return q + 1;
}

/// Intérprete en modo bruto (lee él mismo), con el resto pendiente entre ventanas.
const RawState = struct {
    carry: std.ArrayList(u8) = .empty,
    /// Si la ventana anterior no pudo consumir nada (`used == 0`, p. ej. una cadena gigante
    /// aún sin cerrar), se retrasa el siguiente re-escaneo exponencialmente para evitar O(N^2).
    next_try: usize = 0,
    const MAX_RAW_BUF: usize = 256 << 20;

    fn feed(st: *RawState, c: *interp.Ctx, gpa: Allocator, data: []const u8) !void {
        if (st.carry.items.len >= MAX_RAW_BUF) return;
        const take = @min(data.len, MAX_RAW_BUF - st.carry.items.len);
        try st.carry.appendSlice(gpa, data[0..take]);
        if (st.next_try > 0 and st.carry.items.len < st.next_try) return;
        const used = try c.runWindow(st.carry.items, false);
        if (used == 0) {
            st.next_try = @max(st.carry.items.len + BLOCK, st.carry.items.len * 2);
            return;
        }
        st.next_try = 0;
        const rest = st.carry.items.len - used;
        std.mem.copyForwards(u8, st.carry.items[0..rest], st.carry.items[used..]);
        st.carry.items.len = rest;
    }
    fn finish(st: *RawState, c: *interp.Ctx, gpa: Allocator) !void {
        if (st.carry.items.len == 0) return;
        try st.carry.append(gpa, '\n');
        _ = try c.runWindow(st.carry.items, true);
    }
    fn deinit(st: *RawState, gpa: Allocator) void {
        st.carry.deinit(gpa);
    }
};

/// Ejecuta el contenido formado por `pieces` (en orden).
pub fn run(c: *interp.Ctx, pieces: []const Piece) !void {
    const gpa = c.r.gpa;
    const hgpa = @import("../heap.zig").gpa;
    var sh = Shared{ .blocks = undefined, .pieces = pieces };
    var nalloc: usize = 0;
    defer for (sh.blocks[0..nalloc]) |*b| {
        gpa.free(b.mem);
        b.arena.deinit();
        b.body.deinit(hgpa);
        b.tail.deinit(hgpa);
        b.spec.deinit(hgpa);
        b.runs.deinit(hgpa);
    };
    for (&sh.blocks) |*b| {
        b.* = .{ .mem = try gpa.alloc(u8, PREFIX + BLOCK + SLACK), .sh = &sh, .arena = std.heap.ArenaAllocator.init(hgpa) };
        nalloc += 1;
    }
    var par = ppar.Par{ .gpa = gpa };
    defer par.deinit();
    defer sh.pred.deinit(c);
    try sh.pred.begin(c, &par);
    const th = try std.Thread.spawn(.{ .stack_size = parallel.STACK }, produce, .{ &sh, hgpa });
    defer {
        sh.mutex.lock();
        sh.stop = true;
        sh.cond.broadcast();
        sh.mutex.unlock();
        th.join();
        for (&sh.blocks) |*b| b.task.wait();
    }
    var raw = RawState{};
    defer raw.deinit(gpa);
    var raw_mode = false;
    var carry: std.ArrayList(u8) = .empty;
    defer carry.deinit(hgpa);
    var head: std.ArrayList(interp.Tok) = .empty;
    defer head.deinit(hgpa);
    var head_runs: interp.PathRuns = .{};
    defer head_runs.deinit(hgpa);
    var arena = std.heap.ArenaAllocator.init(hgpa);
    defer arena.deinit();
    var t_wait: i128 = 0;
    var t_exec: i128 = 0;
    var n_resync: usize = 0;
    var n_miss: usize = 0;
    defer if (std.process.hasEnvVarConstant("ZPDF_PROF")) std.debug.print("cstream: espera {d} ms, ejecuta {d} ms, relecturas {d}, adelantos fallidos {d}\n", .{ @divTrunc(t_wait, 1000000), @divTrunc(t_exec, 1000000), n_resync, n_miss });
    while (true) {
        const tw = std.time.nanoTimestamp();
        const bi = sh.popOrder() orelse break;
        t_wait += std.time.nanoTimestamp() - tw;
        const b = &sh.blocks[bi];
        defer sh.release(bi);
        const te = std.time.nanoTimestamp();
        defer t_exec += std.time.nanoTimestamp() - te;
        if (!raw_mode and carry.items.len > PREFIX) {
            // resto enorme sin operador: desde aquí lee el intérprete
            raw_mode = true;
            try raw.carry.appendSlice(gpa, carry.items);
            carry.clearRetainingCapacity();
        }
        if (raw_mode) {
            try raw.feed(c, gpa, b.mem[PREFIX..][0..b.len]);
            if (raw.carry.items.len <= PREFIX and c.nargs == 0 and std.mem.indexOf(u8, raw.carry.items, "BI") == null) {
                try carry.appendSlice(hgpa, raw.carry.items);
                raw.carry.clearRetainingCapacity();
                raw.next_try = 0;
                raw_mode = false;
                sh.pred.publish(c, &par, b.seq, true);
            }
            continue;
        }
        const start = PREFIX - carry.items.len;
        @memcpy(b.mem[start..PREFIX], carry.items);
        carry.clearRetainingCapacity();
        const win = b.mem[0 .. PREFIX + b.len];
        // el resto anterior y el principio del bloque, hasta donde empezó el lector
        head.clearRetainingCapacity();
        head_runs.reset();
        _ = arena.reset(.retain_capacity);
        const soft: ?usize = if (b.cut != null and !b.err) b.cut else null;
        const h = try interp.lexFrom(hgpa, win, start, soft, false, &head, arena.allocator(), &head_runs);
        var body: []const interp.Tok = &.{};
        var ahead = false;
        // tras ejecutar: posición desde la que sigue (bruto si `to_raw`) o resto
        var safe: usize = start;
        var to_raw = false;
        if (h.stop) {
            // imagen en línea en la cabeza (los tokens ya acaban en su último operador)
            safe = h.safe;
            to_raw = true;
        } else if (soft != null and h.next != null and h.next.? == b.res.first) {
            // en sincronía: la cabeza entera y la lectura del lector
            body = b.body.items;
            ahead = b.res.clean;
            if (b.res.stop) {
                safe = b.res.safe;
                to_raw = true;
            } else if (b.res.has_op) {
                safe = b.res.safe;
            } else if (h.has_op) {
                head.items.len = h.safe_n;
                body = &.{};
                safe = h.safe;
            } else {
                head.clearRetainingCapacity();
                body = &.{};
            }
        } else if (h.next) |q| {
            // desincronizado (o sin lectura): el resto del bloque, aquí
            n_resync += 1;
            const r2 = try interp.lexFrom(hgpa, win, q, null, false, &head, arena.allocator(), &head_runs);
            if (r2.has_op or r2.stop) {
                safe = r2.safe;
                to_raw = r2.stop;
            } else if (h.has_op) {
                head.items.len = h.safe_n;
                safe = h.safe;
            } else head.clearRetainingCapacity();
        } else {
            // la cabeza llegó al final del bloque (ya recortada a su último operador)
            if (h.has_op) safe = h.safe;
        }
        const slices = [_][]const interp.Tok{ head.items, body };
        try ppar.execSlices(c, &par, win, &slices);
        var forced = false;
        if (ahead) {
            const sp = &b.spec;
            if (sp.on and !try sp.adopt(c)) {
                // el estado no era el supuesto: esa parte, leída otra vez
                n_miss += 1;
                forced = true;
                head.clearRetainingCapacity();
                head_runs.reset();
                _ = try interp.lexFrom(hgpa, win[0..sp.s1], sp.s0, null, true, &head, arena.allocator(), &head_runs);
                try ppar.execSlices(c, &par, win, &.{head.items});
            }
            try ppar.execSlices(c, &par, win, &.{b.tail.items});
        }
        sh.pred.publish(c, &par, b.seq, forced);
        if (!to_raw and !ahead and head.items.len == 0 and body.len == 0 and safe == start) {
            var p = start;
            while (p < win.len) {
                if (syn.isWs(win[p])) {
                    p += 1;
                } else if (win[p] == '%') {
                    const nl = std.mem.indexOfAnyPos(u8, win, p + 1, "\r\n") orelse break;
                    p = nl + 1;
                } else break;
            }
            if (p > start) safe = p;
        }
        if (to_raw) {
            try raw.feed(c, gpa, win[safe..]);
            if (raw.carry.items.len <= PREFIX and c.nargs == 0 and std.mem.indexOf(u8, raw.carry.items, "BI") == null) {
                try carry.appendSlice(hgpa, raw.carry.items);
                raw.carry.clearRetainingCapacity();
                raw.next_try = 0;
                sh.pred.publish(c, &par, b.seq, true);
            } else {
                raw_mode = true;
            }
        } else try carry.appendSlice(hgpa, win[safe..]);
    }
    if (raw_mode) {
        try raw.finish(c, gpa);
    } else if (carry.items.len > 0) {
        // final: el resto, leído entero
        try carry.append(hgpa, '\n');
        head.clearRetainingCapacity();
        _ = arena.reset(.retain_capacity);
        const r = try interp.lexWindow(hgpa, carry.items, true, &head, arena.allocator());
        if (r.stop) {
            _ = try c.runWindow(carry.items, true);
        } else {
            try c.execTokens(carry.items, head.items);
        }
    }
}
