//! Asignadores del motor. Con `zig build -Dmemtrack=true` pasan por memtrack, que mide quién
//! reserva cuánta memoria (zpdf-arena imprime el pico con ZPDF_MEMREP=1); si no, son los de la
//! biblioteca estándar, sin coste añadido.
const std = @import("std");
const opts = @import("build_options");
pub const memtrack = @import("memtrack.zig");

pub const tracking = opts.memtrack;
/// Con ThreadSanitizer, malloc: los de la biblioteca estándar agrandan los bloques con mremap, que
/// el detector no ve, y da por compartida una dirección que solo se ha vuelto a usar.
const tsan = @import("builtin").sanitize_thread;
pub const gpa: std.mem.Allocator = if (tracking) memtrack.smp else if (tsan) std.heap.c_allocator else std.heap.smp_allocator;
pub const page: std.mem.Allocator = if (tracking) memtrack.page else if (tsan) std.heap.c_allocator else std.heap.page_allocator;

/// ¿Llegan ya a cero los bytes recién pedidos a `page`? En `ReleaseFast` sin `tsan` ni
/// `memtrack`, `page_allocator` devuelve páginas nuevas del sistema a cero; con comprobaciones
/// (`ReleaseSafe`/`Debug`), `Allocator.alloc` rellena con `0xAA`, y con `tsan` usa `c_allocator`.
pub fn pageFreshZero() bool {
    return !(comptime tracking or tsan or std.debug.runtime_safety);
}

/// ¿Llegan ya a cero `n` bytes recién pedidos a `a`? smp_allocator pide al sistema cada bloque
/// de más de medio slab (max(página, 64 KB)) y lo devuelve al soltarlo: son páginas nuevas, a
/// cero. Quien lo sabe se ahorra el memset, y las páginas que no se llegan a tocar ni se dan (en
/// macOS, con páginas de 16 KB y fallos caros en máquinas virtuales, se nota).
pub fn freshZero(a: std.mem.Allocator, n: usize) bool {
    // (en comptime: con un solo hilo smp_allocator no compila)
    // (con comprobaciones, Allocator.alloc rellena de 0xAA lo que da)
    if (comptime tracking or std.debug.runtime_safety or @import("builtin").single_threaded) return false;
    return a.vtable == std.heap.smp_allocator.vtable and n > @max(std.heap.page_size_max, 64 << 10);
}
