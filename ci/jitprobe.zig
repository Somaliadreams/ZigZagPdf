//! Diagnóstico de memoria ejecutable en macOS ARM64 (integración continua): si hay W^X por
//! hilo, si mmap con MAP_JIT funciona y si se puede ejecutar código recién escrito.
const std = @import("std");
extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn pthread_jit_write_protect_supported_np() c_int;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

pub fn main() !void {
    const sup = pthread_jit_write_protect_supported_np();
    std.debug.print("pthread_jit_write_protect_supported_np = {d}\n", .{sup});
    const P = std.posix.PROT;
    const mem = std.posix.mmap(null, 16384, P.READ | P.WRITE | P.EXEC, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0) catch |e| {
        std.debug.print("mmap MAP_JIT: {s}\n", .{@errorName(e)});
        return e;
    };
    std.debug.print("mmap MAP_JIT: ok\n", .{});
    // mov w0, #42 ; ret
    const code = [_]u32{ 0x52800540, 0xD65F03C0 };
    if (sup != 0) pthread_jit_write_protect_np(0);
    @memcpy(mem[0..8], std.mem.sliceAsBytes(&code));
    if (sup != 0) pthread_jit_write_protect_np(1);
    sys_icache_invalidate(mem.ptr, 8);
    const f: *const fn () callconv(.c) c_int = @ptrCast(mem.ptr);
    std.debug.print("ejecución: {d} (debe ser 42)\n", .{f()});
}
