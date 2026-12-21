//! Capa de sistema: ficheros proyectados en memoria, reloj, número de núcleos, hilos.
//! Windows, Linux y macOS (x86-64 y ARM64).
const std = @import("std");
const builtin = @import("builtin");

pub const is_windows = builtin.os.tag == .windows;
pub const is_darwin = builtin.os.tag.isDarwin();
pub const is_linux = builtin.os.tag == .linux;

const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = std.os.windows.DWORD;
    const BOOL = std.os.windows.BOOL;
    extern "kernel32" fn CreateFileMappingW(hFile: HANDLE, attrs: ?*anyopaque, protect: DWORD, max_hi: DWORD, max_lo: DWORD, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn MapViewOfFile(h: HANDLE, access: DWORD, off_hi: DWORD, off_lo: DWORD, n: usize) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn UnmapViewOfFile(p: *const anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn VirtualUnlock(p: *const anyopaque, n: usize) callconv(.winapi) BOOL;
    extern "kernel32" fn VirtualAlloc(p: ?*anyopaque, n: usize, kind: DWORD, protect: DWORD) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualProtect(p: *anyopaque, n: usize, protect: DWORD, old: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn VirtualFree(p: *anyopaque, n: usize, kind: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateThread(attrs: ?*anyopaque, stack: usize, start: *const fn (?*anyopaque) callconv(.winapi) DWORD, param: ?*anyopaque, flags: DWORD, id: ?*DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
    const PAGE_READONLY = 0x02;
    const PAGE_READWRITE = 0x04;
    const PAGE_EXECUTE_READ = 0x20;
    const MEM_COMMIT = 0x1000;
    const MEM_RESERVE = 0x2000;
    const MEM_RELEASE = 0x8000;
    const FILE_MAP_READ = 0x0004;
    const STACK_SIZE_PARAM_IS_A_RESERVATION = 0x10000;
    const INFINITE = 0xFFFFFFFF;
};

// ------------------------------------------------------------------ proyecciones de ficheros (POSIX)

/// En POSIX, releasePages solo puede tocar memoria que sea de un fichero proyectado (la de
/// montón se perdería): aquí se apuntan las proyecciones vivas.
const Region = struct { base: usize, len: usize, fd: std.posix.fd_t };
var regions_mu: std.Thread.Mutex = .{};
var regions: [64]?Region = .{null} ** 64;

fn addRegion(r: Region) bool {
    regions_mu.lock();
    defer regions_mu.unlock();
    for (&regions) |*s| if (s.* == null) {
        s.* = r;
        return true;
    };
    return false;
}

fn removeRegion(base: usize) void {
    regions_mu.lock();
    defer regions_mu.unlock();
    if (pend_len > 0 and pend_base == base) pend_len = 0;
    for (&regions) |*s| if (s.*) |r| if (r.base == base) {
        s.* = null;
        return;
    };
}

/// Saca del conjunto de trabajo las páginas (ya leídas) de un fichero proyectado: siguen en la
/// caché del sistema, pero no cuentan en la memoria del proceso. Si se vuelven a leer, el sistema
/// las trae otra vez del fichero (mismo contenido).
pub fn releasePages(data: []const u8) void {
    if (data.len == 0) return;
    if (is_windows) {
        const pg: usize = 4096;
        const a = std.mem.alignForward(usize, @intFromPtr(data.ptr), pg);
        const b = std.mem.alignBackward(usize, @intFromPtr(data.ptr) + data.len, pg);
        if (b <= a) return;
        _ = win.VirtualUnlock(@ptrFromInt(a), b - a);
        return;
    }
    if (!(is_linux or is_darwin)) return;
    const pg = std.heap.pageSize();
    var a = std.mem.alignForward(usize, @intFromPtr(data.ptr), pg);
    var b = std.mem.alignBackward(usize, @intFromPtr(data.ptr) + data.len, pg);
    if (b <= a) return;
    regions_mu.lock();
    defer regions_mu.unlock();
    for (regions) |s| {
        const r = s orelse continue;
        if (a < r.base or b > r.base + r.len) continue;
        // Cada llamada al sistema cuesta (en macOS rehace la proyección, y va bajo el cerrojo):
        // los trozos cercanos (p. ej. los object streams del índice) se juntan y se sueltan de
        // RELEASE_MIN en RELEASE_MIN. Lo de en medio también sale, pero soltar no cambia lo que se
        // lee (vuelve del fichero, igual).
        if (pend_len > 0) {
            if (pend_base == r.base and a <= pend_b + RELEASE_MIN and pend_a <= b + RELEASE_MIN) {
                a = @min(a, pend_a);
                b = @max(b, pend_b);
            } else {
                // lejos: lo pendiente sale ya
                dropPages(r, pend_base, pend_a, pend_b);
            }
            pend_len = 0;
        }
        if (b - a < RELEASE_MIN) {
            pend_base = r.base;
            pend_len = r.len;
            pend_a = a;
            pend_b = b;
            return;
        }
        dropPages(r, r.base, a, b);
        return;
    }
}

/// POSIX: lo que releasePages junta antes de soltarlo (y lo pendiente, bajo regions_mu).
const RELEASE_MIN: usize = 4 << 20;
var pend_base: usize = 0;
/// distinto de 0: hay un trozo pendiente
var pend_len: usize = 0;
var pend_a: usize = 0;
var pend_b: usize = 0;

/// Suelta las páginas [a, b) de la región que empieza en `base` (`r` si es ella).
fn dropPages(r: Region, base: usize, a: usize, b: usize) void {
    const reg = if (r.base == base) r else for (regions) |s| {
        if (s) |x| if (x.base == base) break x;
    } else return;
    if (is_linux) {
        // en una proyección privada sin escrituras, DONTNEED solo suelta las páginas
        std.posix.madvise(@ptrFromInt(a), b - a, std.posix.MADV.DONTNEED) catch {};
    } else {
        // macOS: DONTNEED no las saca del proceso; se proyecta de nuevo el mismo trozo encima
        // (MAP_FIXED sustituye la proyección de forma atómica; si falla, queda la anterior)
        _ = std.c.mmap(@ptrFromInt(a), b - a, std.c.PROT.READ, .{ .TYPE = .PRIVATE, .FIXED = true }, reg.fd, @intCast(a - reg.base));
    }
}

/// Memoria para código generado: se escribe y luego se protege como ejecutable (sin escritura).
/// Solo Windows (el JIT es x86-64 con la convención de llamada de Windows).
pub fn codeAlloc(n: usize) ?[]u8 {
    if (!is_windows) return null;
    const p = win.VirtualAlloc(null, n, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_READWRITE) orelse return null;
    return @as([*]u8, @ptrCast(p))[0..n];
}
pub fn codeSeal(mem: []u8) bool {
    if (!is_windows) return false;
    var old: win.DWORD = 0;
    return win.VirtualProtect(mem.ptr, mem.len, win.PAGE_EXECUTE_READ, &old) != 0;
}
pub fn codeFree(mem: []u8) void {
    if (!is_windows) return;
    _ = win.VirtualFree(mem.ptr, 0, win.MEM_RELEASE);
}

/// Fichero de solo lectura proyectado en memoria.
pub const MappedFile = struct {
    data: []const u8,
    owned: ?[]u8 = null, // si no se pudo proyectar (o fichero vacío), copia en memoria
    map_handle: if (is_windows) ?std.os.windows.HANDLE else void = if (is_windows) null else {},
    /// POSIX: proyectado con mmap (hay que soltarlo con munmap)
    mapped: bool = false,
    /// POSIX: descriptor abierto mientras dura la proyección (para releasePages en macOS)
    fd: if (is_windows) void else ?std.posix.fd_t = if (is_windows) {} else null,

    pub fn open(gpa: std.mem.Allocator, path: []const u8) !MappedFile {
        var file = try std.fs.cwd().openFile(path, .{});
        defer file.close();
        const size = try file.getEndPos();
        if (size == 0) return .{ .data = &.{} };
        if (is_windows) {
            const h = win.CreateFileMappingW(file.handle, null, win.PAGE_READONLY, 0, 0, null) orelse return error.MapFailed;
            const p = win.MapViewOfFile(h, win.FILE_MAP_READ, 0, 0, 0) orelse {
                _ = win.CloseHandle(h);
                return error.MapFailed;
            };
            const ptr: [*]const u8 = @ptrCast(p);
            return .{ .data = ptr[0..@intCast(size)], .map_handle = h };
        } else {
            if (size > std.math.maxInt(usize)) return error.FileTooBig;
            const m = std.posix.mmap(null, @intCast(size), std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, file.handle, 0) catch {
                const buf = try file.readToEndAlloc(gpa, std.math.maxInt(usize));
                return .{ .data = buf, .owned = buf };
            };
            var mf = MappedFile{ .data = m, .mapped = true };
            // un descriptor propio (el de `file` se cierra al salir)
            if (std.posix.dup(file.handle)) |fd| {
                if (addRegion(.{ .base = @intFromPtr(m.ptr), .len = m.len, .fd = fd })) {
                    mf.fd = fd;
                } else std.posix.close(fd);
            } else |_| {}
            return mf;
        }
    }

    pub fn fromMemory(data: []const u8) MappedFile {
        return .{ .data = data };
    }

    pub fn close(self: *MappedFile, gpa: std.mem.Allocator) void {
        if (self.owned) |o| {
            gpa.free(o);
        } else if (self.data.len > 0) {
            if (is_windows) {
                if (self.map_handle) |h| {
                    _ = win.UnmapViewOfFile(self.data.ptr);
                    _ = win.CloseHandle(h);
                }
            } else if (self.mapped) {
                if (self.fd) |fd| {
                    removeRegion(@intFromPtr(self.data.ptr));
                    std.posix.close(fd);
                }
                const aligned: []align(std.heap.page_size_min) const u8 = @alignCast(self.data);
                std.posix.munmap(aligned);
            }
        }
        self.* = undefined;
    }
};

pub fn cpuCount() usize {
    if (std.process.getEnvVarOwned(@import("heap.zig").page, "ZPDF_THREADS")) |s| {
        defer @import("heap.zig").page.free(s);
        if (std.fmt.parseInt(usize, s, 10)) |n| {
            if (n > 0) return n;
        } else |_| {}
    } else |_| {}
    return std.Thread.getCpuCount() catch 4;
}

pub fn now() f64 {
    const ns = std.time.nanoTimestamp();
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

// ------------------------------------------------------------------ hilos

/// Pila de los hilos que dibujan. En Windows es lo que se compromete al crear el hilo (la reserva
/// es la del ejecutable: 16 MB en los de Zig); en POSIX es la pila entera, reservada sin
/// comprometer (el sistema solo da las páginas que se tocan).
pub const thread_stack: usize = if (is_windows) 256 << 10 else 16 << 20;

/// Pila con la que se dibuja desde la API en C (ver runWithStack).
pub const render_stack: usize = 16 << 20;

extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;
extern "c" fn pthread_get_stackaddr_np(t: std.c.pthread_t) ?*anyopaque;
extern "c" fn pthread_get_stacksize_np(t: std.c.pthread_t) usize;
extern "c" fn pthread_getattr_np(t: std.c.pthread_t, attr: *anyopaque) c_int;
extern "c" fn pthread_attr_getstack(attr: *const anyopaque, addr: *?*anyopaque, size: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *anyopaque) c_int;

/// Pila que le queda al hilo actual, si se sabe (Windows, y macOS y Linux con libc).
pub fn stackLeft() ?usize {
    const sp = @frameAddress();
    var low: usize = 0;
    if (is_windows) {
        var high: usize = 0;
        GetCurrentThreadStackLimits(&low, &high);
    } else if (!builtin.link_libc) {
        return null;
    } else if (is_darwin) {
        const t = std.c.pthread_self();
        const top = @intFromPtr(pthread_get_stackaddr_np(t) orelse return null);
        low = top -| pthread_get_stacksize_np(t);
    } else if (is_linux) {
        var attr: [128]u8 align(16) = undefined;
        if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
        defer _ = pthread_attr_destroy(&attr);
        var addr: ?*anyopaque = null;
        var size: usize = 0;
        if (pthread_attr_getstack(&attr, &addr, &size) != 0) return null;
        low = @intFromPtr(addr orelse return null);
    } else return null;
    if (low == 0 or sp <= low) return null;
    return sp - low;
}

/// Ejecuta func(ctx) en un hilo nuevo con `stack` bytes de pila y espera a que acabe. La API en
/// C lo usa para no depender de la pila de quien llama (512 KB en hilos secundarios de macOS,
/// 1 MB en ejecutables de MSVC).
pub fn runWithStack(stack: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx)) void) bool {
    const Ctx = @TypeOf(ctx);
    if (is_windows) {
        const W = struct {
            fn entry(p: ?*anyopaque) callconv(.winapi) win.DWORD {
                const c: *const Ctx = @ptrCast(@alignCast(p));
                func(c.*);
                return 0;
            }
        };
        var c = ctx;
        // reserva (no compromiso) de `stack`
        const h = win.CreateThread(null, stack, W.entry, @ptrCast(&c), win.STACK_SIZE_PARAM_IS_A_RESERVATION, null) orelse return false;
        _ = win.WaitForSingleObject(h, win.INFINITE);
        _ = win.CloseHandle(h);
        return true;
    }
    const t = std.Thread.spawn(.{ .stack_size = stack }, func, .{ctx}) catch return false;
    t.join();
    return true;
}
