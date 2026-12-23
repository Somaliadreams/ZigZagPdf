const std = @import("std");

pub fn build(b: *std.Build) void {
    // AArch64 sin SVE ni SME: con ellas (Neoverse) Zig 0.15.2 genera código que da resultados malos
    // (las pruebas de pinflate fallan; en la misma máquina, sin ellas, pasan)
    var query = b.standardTargetOptionsQueryOnly(.{});
    if ((query.cpu_arch orelse b.graph.host.result.cpu.arch) == .aarch64) {
        for (std.Target.aarch64.all_features) |f| {
            if (std.mem.startsWith(u8, f.name, "sve") or std.mem.startsWith(u8, f.name, "sme"))
                query.cpu_features_sub.addFeature(f.index);
        }
    }
    const target = b.resolveTargetQuery(query);
    const optimize = b.standardOptimizeOption(.{});

    // -Dmemtrack=true: los asignadores del motor miden quién reserva cuánta memoria
    // (zpdf-arena imprime el pico con ZPDF_MEMREP=1)
    const memtrack = b.option(bool, "memtrack", "Medir la memoria por pila de llamada (lento)") orelse false;
    const opts = b.addOptions();
    opts.addOption(bool, "memtrack", memtrack);
    // -Da64jit=true: JIT AArch64 en macOS/Linux ARM (activado por defecto; -Da64jit=false lo apaga)
    opts.addOption(bool, "a64jit", b.option(bool, "a64jit", "JIT AArch64 en macOS/Linux") orelse true);

    const zpdf_mod = b.createModule(.{
        .root_source_file = b.path("src/zpdf.zig"),
        .target = target,
        .optimize = optimize,
    });
    zpdf_mod.addOptions("build_options", opts);

    // CLI: info / render / text
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addOptions("build_options", opts);
    cli_mod.addImport("zpdf", zpdf_mod);
    const cli = b.addExecutable(.{ .name = "zpdf", .root_module = cli_mod });
    b.installArtifact(cli);

    // Adaptador de pdf-arena (protocolo de medir/adaptadores/comun.h)
    const arena_mod = b.createModule(.{
        .root_source_file = b.path("src/arena.zig"),
        .target = target,
        .optimize = optimize,
    });
    arena_mod.addOptions("build_options", opts);
    arena_mod.addImport("zpdf", zpdf_mod);
    const arena = b.addExecutable(.{ .name = "zpdf-arena", .root_module = arena_mod });
    // -Dstack=BYTES: reserva de pila del ejecutable (para medir cuánta hace falta)
    if (b.option(u64, "stack", "Reserva de pila de zpdf-arena en bytes")) |st| arena.stack_size = st;
    const install_arena = b.addInstallArtifact(arena, .{});
    b.getInstallStep().dependOn(&install_arena.step);
    // -Dtsan=true: con el detector de carreras entre hilos (Linux y macOS)
    const tsan = b.option(bool, "tsan", "ThreadSanitizer en zpdf-arena, la biblioteca y las pruebas") orelse false;
    if (tsan) for ([_]*std.Build.Module{ zpdf_mod, arena_mod }) |m| {
        m.sanitize_thread = true;
        m.link_libc = true;
    };
    const arena_step = b.step("arena", "Compila solo zpdf-arena");
    arena_step.dependOn(&install_arena.step);

    // Herramienta de depuración del compilador Type 4
    const dbg_mod = b.createModule(.{
        .root_source_file = b.path("src/dbg_psc.zig"),
        .target = target,
        .optimize = optimize,
    });
    dbg_mod.addOptions("build_options", opts);
    dbg_mod.addImport("zpdf", zpdf_mod);
    b.installArtifact(b.addExecutable(.{ .name = "dbg-psc", .root_module = dbg_mod }));
    const dbgi_mod = b.createModule(.{
        .root_source_file = b.path("src/dbg_inflate.zig"),
        .target = target,
        .optimize = optimize,
    });
    dbgi_mod.addOptions("build_options", opts);
    dbgi_mod.addImport("zpdf", zpdf_mod);
    b.installArtifact(b.addExecutable(.{ .name = "dbg-inflate", .root_module = dbgi_mod }));
    const dbgj_mod = b.createModule(.{
        .root_source_file = b.path("src/dbg_jpeg.zig"),
        .target = target,
        .optimize = optimize,
    });
    dbgj_mod.addOptions("build_options", opts);
    b.installArtifact(b.addExecutable(.{ .name = "dbg-jpeg", .root_module = dbgj_mod }));

    // Visor nativo (Windows)
    if (target.result.os.tag == .windows) {
        const view_mod = b.createModule(.{
            .root_source_file = b.path("src/viewer_win32.zig"),
            .target = target,
            .optimize = optimize,
        });
        view_mod.addOptions("build_options", opts);
        view_mod.addImport("zpdf", zpdf_mod);
        const viewer = b.addExecutable(.{ .name = "zpdf-view", .root_module = view_mod });
        viewer.subsystem = .Windows;
        viewer.linkSystemLibrary("user32");
        viewer.linkSystemLibrary("gdi32");
        viewer.linkSystemLibrary("comdlg32");
        b.installArtifact(viewer);
    }

    // Biblioteca estática con la API en C (include/zpdf.h): `zig build lib` deja
    // lib/libzpdf.a (zpdf.lib en Windows) e include/zpdf.h en el prefijo de instalación.
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        // fuera de Windows, hilos y variables de entorno van por la libc del programa en C
        .link_libc = if (target.result.os.tag != .windows) true else null,
        .pic = true,
    });
    lib_mod.addOptions("build_options", opts);
    if (tsan) lib_mod.sanitize_thread = true;
    const lib = b.addLibrary(.{ .name = "zpdf", .linkage = .static, .root_module = lib_mod });
    // las rutinas de compiler-rt que use el código van dentro (el enlazador de C no las pone)
    lib.bundle_compiler_rt = true;
    const lib_step = b.step("lib", "Biblioteca estática con la API en C");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/zpdf.h"), "zpdf.h").step);

    // Arnés del JIT AArch64 (tools/a64test). `zig build a64host`: pruebas del generador en un
    // emulador propio (cualquier máquina). `zig build a64bare`: ELF sin sistema operativo para
    // qemu-system-aarch64 (tools/a64test/run.sh); -Da64progs=DIR incluye DIR/oraculo.ps y
    // DIR/firmamento.ps (extract.py los saca de los PDF de la arena).
    {
        const host_mod = b.createModule(.{
            .root_source_file = b.path("tools/a64test/host.zig"),
            .target = target,
            .optimize = optimize,
        });
        host_mod.addImport("zpdf", zpdf_mod);
        const host_exe = b.addExecutable(.{ .name = "a64host", .root_module = host_mod });
        const host_step = b.step("a64host", "Pruebas del JIT AArch64 en un emulador");
        host_step.dependOn(&b.addInstallArtifact(host_exe, .{}).step);

        const bare_cpu = b.option([]const u8, "a64cpu", "CPU del arnés de QEMU (apple_m1 por defecto)") orelse "apple_m1";
        // linux: la biblioteca estándar compila entera (no hay llamadas al sistema: el arnés pone
        // su memoria, su salida y su arranque)
        const bq = std.Target.Query.parse(.{ .arch_os_abi = "aarch64-linux-none", .cpu_features = bare_cpu }) catch @panic("a64cpu");
        const bt = b.resolveTargetQuery(bq);
        const bare_opts = b.addOptions();
        bare_opts.addOption(bool, "memtrack", false);
        bare_opts.addOption(bool, "a64jit", true);
        const bare_zpdf = b.createModule(.{
            .root_source_file = b.path("src/zpdf.zig"),
            .target = bt,
            .optimize = .ReleaseFast,
            .single_threaded = true,
        });
        bare_zpdf.addOptions("build_options", bare_opts);
        const wf = b.addWriteFiles();
        var progs_src: []const u8 = "pub const oraculo = \"\";\npub const firmamento = \"\";\n";
        if (b.option([]const u8, "a64progs", "Carpeta con oraculo.ps y firmamento.ps")) |dir| {
            _ = wf.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "oraculo.ps" }) }, "oraculo.ps");
            _ = wf.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "firmamento.ps" }) }, "firmamento.ps");
            progs_src = "pub const oraculo = @embedFile(\"oraculo.ps\");\npub const firmamento = @embedFile(\"firmamento.ps\");\n";
        }
        const progs = wf.add("progs.zig", progs_src);
        const bare_mod = b.createModule(.{
            .root_source_file = b.path("tools/a64test/bare.zig"),
            .target = bt,
            .optimize = .ReleaseFast,
            .single_threaded = true,
            .pic = false,
            .stack_protector = false,
            .red_zone = false,
        });
        bare_mod.addImport("zpdf", bare_zpdf);
        bare_mod.addImport("progs", b.createModule(.{ .root_source_file = progs }));
        const bare_exe = b.addExecutable(.{ .name = "a64test.elf", .root_module = bare_mod });
        bare_exe.setLinkerScript(b.path("tools/a64test/bare.ld"));
        bare_exe.entry = .{ .symbol_name = "_start" };
        bare_exe.pie = false;
        const bare_step = b.step("a64bare", "Arnés del JIT AArch64 para QEMU (sin sistema operativo)");
        bare_step.dependOn(&b.addInstallArtifact(bare_exe, .{}).step);
    }

    // Pruebas
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/zpdf.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", opts);
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Ejecuta las pruebas");
    test_step.dependOn(&run_tests.step);
    // pruebas de la API en C
    const capi_test_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
    });
    capi_test_mod.addOptions("build_options", opts);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = capi_test_mod })).step);
}
