//! Reparto de trabajo en paralelo: un pool persistente propio y `forEach`, que reparte índices con
//! un contador atómico (los hilos rápidos cogen más trabajo).
//!
//! Las tareas viven en la pila de quien llama (forEach espera a que acaben): no se reserva memoria
//! por tarea. Quien espera en un forEach solo ejecuta sus propias tareas aún sin empezar (nunca
//! una ajena, que podría ser larga y depender de él). Los hilos que esperan dentro de una tarea
//! larga (los descompresores) pueden ayudar con las tareas en cola llamando a `helpOne`: así un
//! forEach anidado dentro de una tarea encuentra hilos libres.
const std = @import("std");
const platform = @import("platform.zig");

/// Pila de cada hilo del pool. En Windows es la inicial (se compromete entera al crearlo) y la
/// reserva es la del ejecutable: crece bajo demanda hasta ella. En POSIX es la pila entera (16 MB,
/// como la reserva de Windows), sin comprometer. Ver platform.thread_stack.
pub const STACK: usize = platform.thread_stack;

const Task = struct {
    run: *const fn (*Task) void,
    next: ?*Task = null,
};

var mu: std.Thread.Mutex = .{};
var head: ?*Task = null;
var tail: ?*Task = null;
/// Cambia con cada tarea encolada: los hilos libres duermen sobre él.
var seq = std.atomic.Value(u32).init(0);

var pool_ok = false;
var pool_threads: usize = 1;
var init_once = std.once(initPool);

fn initPool() void {
    pool_threads = platform.cpuCount();
    if (pool_threads <= 1) return;
    // Los demás hilos los crea el primero: cada creación cuesta decenas de µs y quien llama
    // sigue con lo suyo. Mientras faltan hilos, las tareas en cola que nadie coge las hace el
    // que espera (runShared), así que contar ya con todos no cambia el resultado.
    const t = std.Thread.spawn(.{ .stack_size = STACK }, starterMain, .{pool_threads - 2}) catch {
        pool_threads = 1;
        return;
    };
    t.detach();
    pool_ok = true;
}

fn starterMain(n: usize) void {
    for (0..n) |_| {
        const t = std.Thread.spawn(.{ .stack_size = STACK }, workerMain, .{}) catch break;
        t.detach();
    }
    workerMain();
}

const SPIN_ITERS: usize = 128;

fn workerMain() void {
    while (true) {
        const s = seq.load(.acquire);
        if (pop(null)) |t| {
            t.run(t);
            continue;
        }
        var spun = false;
        for (0..SPIN_ITERS) |_| {
            std.atomic.spinLoopHint();
            if (seq.load(.acquire) != s) {
                spun = true;
                break;
            }
        }
        if (spun) continue;
        std.Thread.Futex.wait(&seq, s);
    }
}

fn push(t: *Task) void {
    pushChain(t, t, 1);
}

/// Encola una cadena ya enlazada (`first..last`, `count` tareas) con un solo cerrojo y un wake.
fn pushChain(first: *Task, last: *Task, count: u32) void {
    last.next = null;
    mu.lock();
    if (tail) |tl| tl.next = first else head = first;
    tail = last;
    mu.unlock();
    _ = seq.fetchAdd(1, .release);
    std.Thread.Futex.wake(&seq, count);
}

/// Saca la primera tarea en cola; con `own`, solo una cuya dirección esté en ese rango.
fn pop(own: ?[2]usize) ?*Task {
    mu.lock();
    defer mu.unlock();
    var prev: ?*Task = null;
    var cur = head;
    while (cur) |t| : ({
        prev = t;
        cur = t.next;
    }) {
        if (own) |r| {
            const a = @intFromPtr(t);
            if (a < r[0] or a >= r[1]) continue;
        }
        if (prev) |p| p.next = t.next else head = t.next;
        if (tail == t) tail = prev;
        return t;
    }
    return null;
}

/// Señal común: cambia al encolar una tarea o con `kick`. Para esperar a «algo nuevo» (trabajo
/// propio o tareas del pool) sin perder avisos: leer `signal()`, buscar trabajo y, si no hay,
/// `idleWait` con el valor leído.
pub fn signal() u32 {
    return seq.load(.acquire);
}

pub fn kick() void {
    _ = seq.fetchAdd(1, .release);
    std.Thread.Futex.wake(&seq, std.math.maxInt(u32));
}

pub fn idleWait(s: u32, timeout_ns: u64) void {
    std.Thread.Futex.timedWait(&seq, s, timeout_ns) catch {};
}

/// Ejecuta una tarea en cola, si la hay. Para hilos que esperan dentro de una tarea larga.
pub fn helpOne() bool {
    if (!pool_ok) return false;
    const t = pop(null) orelse return false;
    t.run(t);
    return true;
}

/// Tope de hilos por reparto. Solo lo cambian las pruebas (sin nada en marcha), para comparar en un
/// mismo proceso lo que sale con distintos números de hilos.
pub var limit: usize = std.math.maxInt(usize);

pub fn threadCount() usize {
    init_once.call();
    return if (pool_ok) @max(1, @min(pool_threads, limit)) else 1;
}

/// Trabajo suelto en el pool: `start` lo encola y vuelve enseguida; `wait` lo espera o, si
/// nadie lo ha empezado aún, lo hace él mismo. Vive en la memoria de quien lo lanza hasta
/// `wait` (que hay que llamar siempre); `func` recibe el propio Async (@fieldParentPtr).
pub const Async = struct {
    task: Task = .{ .run = runTask },
    func: *const fn (*Async) void,
    done: std.atomic.Value(u32) align(64) = .init(0),
    waiters: std.atomic.Value(u32) = .init(0),
    exited: std.atomic.Value(u32) = .init(0),
    started: bool = false,

    fn runTask(t: *Task) void {
        const a: *Async = @alignCast(@fieldParentPtr("task", t));
        a.func(a);
        a.done.store(1, .seq_cst);
        if (a.waiters.load(.seq_cst) != 0) std.Thread.Futex.wake(&a.done, 1);
        a.exited.store(1, .release);
    }

    pub fn start(a: *Async) void {
        init_once.call();
        a.started = true;
        a.done.store(0, .monotonic);
        a.waiters.store(0, .monotonic);
        a.exited.store(0, .monotonic);
        if (!pool_ok) return runTask(&a.task);
        push(&a.task);
    }

    pub fn startBatch(batch: []*Async) void {
        if (batch.len == 0) return;
        init_once.call();
        for (batch) |a| {
            a.started = true;
            a.done.store(0, .monotonic);
            a.waiters.store(0, .monotonic);
            a.exited.store(0, .monotonic);
        }
        if (!pool_ok) {
            for (batch) |a| runTask(&a.task);
            return;
        }
        for (0..batch.len - 1) |i| batch[i].task.next = &batch[i + 1].task;
        pushChain(&batch[0].task, &batch[batch.len - 1].task, @intCast(batch.len));
    }

    pub fn tryRun(a: *Async) bool {
        if (!a.started or a.done.load(.acquire) != 0) return false;
        if (pop(.{ @intFromPtr(&a.task), @intFromPtr(&a.task) + 1 })) |t| {
            t.run(t);
            return true;
        }
        return false;
    }

    pub fn wait(a: *Async) void {
        if (!a.started) return;
        a.started = false;
        if (pop(.{ @intFromPtr(&a.task), @intFromPtr(&a.task) + 1 })) |t| t.run(t);
        if (a.done.load(.acquire) == 0) {
            a.waiters.store(1, .seq_cst);
            while (a.done.load(.seq_cst) == 0) std.Thread.Futex.wait(&a.done, 0);
        }
        while (a.exited.load(.acquire) == 0) std.atomic.spinLoopHint();
    }
};

const MAX_HELPERS = 255;

fn runShared(n: usize, ctx: anytype, comptime func: anytype, comptime with_worker: bool) void {
    if (n == 0) return;
    const nt = threadCount();
    const Ctx = @TypeOf(ctx);
    const Shared = struct {
        next: std.atomic.Value(usize) align(64) = .init(0),
        done: std.atomic.Value(u32) align(64) = .init(0),
        waiters: std.atomic.Value(u32) = .init(0),
        exited: std.atomic.Value(u32) = .init(0),
        helpers: u32 = 0,
        n: usize,
        ctx: Ctx,
        fn work(s: *@This(), w: usize) void {
            while (true) {
                const i = s.next.fetchAdd(1, .monotonic);
                if (i >= s.n) break;
                if (with_worker) func(s.ctx, w, i) else func(s.ctx, i);
            }
        }
    };
    const Helper = struct {
        task: Task = .{ .run = run },
        sh: *Shared,
        w: usize,
        fn run(t: *Task) void {
            const h: *@This() = @alignCast(@fieldParentPtr("task", t));
            const sh = h.sh;
            const helpers = sh.helpers;
            sh.work(h.w);
            const prev = sh.done.fetchAdd(1, .seq_cst);
            if (prev + 1 == helpers) {
                if (sh.waiters.load(.seq_cst) != 0) std.Thread.Futex.wake(&sh.done, 1);
                sh.exited.store(1, .release);
            }
        }
    };
    var sh = Shared{ .n = n, .ctx = ctx };
    if (nt == 1 or n == 1) {
        sh.work(0);
        return;
    }
    const helpers: u32 = @intCast(@min(nt - 1, n - 1, MAX_HELPERS));
    sh.helpers = helpers;
    var hs: [MAX_HELPERS]Helper = undefined;
    for (0..helpers) |k| {
        hs[k] = .{ .sh = &sh, .w = k + 1 };
        if (k > 0) hs[k - 1].task.next = &hs[k].task;
    }
    pushChain(&hs[0].task, &hs[helpers - 1].task, helpers);
    sh.work(0);
    const range = [2]usize{ @intFromPtr(&hs), @intFromPtr(&hs) + helpers * @sizeOf(Helper) };
    while (true) {
        const d = sh.done.load(.acquire);
        if (d >= helpers) break;
        // las propias que nadie ha empezado se hacen aquí (acaban enseguida: ya no hay índices)
        if (pop(range)) |t| {
            t.run(t);
            continue;
        }
        var changed = false;
        for (0..SPIN_ITERS) |_| {
            std.atomic.spinLoopHint();
            if (sh.done.load(.acquire) != d) {
                changed = true;
                break;
            }
        }
        if (changed) continue;
        sh.waiters.store(1, .seq_cst);
        const d2 = sh.done.load(.seq_cst);
        if (d2 >= helpers) break;
        if (d2 != d) continue;
        std.Thread.Futex.wait(&sh.done, d2);
    }
    while (sh.exited.load(.acquire) == 0) std.atomic.spinLoopHint();
}

/// Ejecuta func(ctx, i) para i en [0, n), repartido entre todos los núcleos. El hilo que llama
/// también trabaja. `func` no puede fallar.
pub fn forEach(n: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize) void) void {
    runShared(n, ctx, func, false);
}

/// Como forEach, pero cada tarea recibe también el número de hilo (0..threadCount) para usar
/// memoria de trabajo propia. El hilo que llama es el 0.
pub fn forEachWorker(n: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize, usize) void) void {
    runShared(n, ctx, func, true);
}

test "forEach anidado" {
    const C = struct {
        sum: std.atomic.Value(usize) = .init(0),
        fn inner(c: *@This(), i: usize) void {
            _ = c.sum.fetchAdd(i, .monotonic);
        }
        fn outer(c: *@This(), _: usize) void {
            forEach(100, c, inner);
        }
    };
    var c = C{};
    forEach(16, &c, C.outer);
    try std.testing.expectEqual(@as(usize, 16 * 4950), c.sum.load(.monotonic));
}
