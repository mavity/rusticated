const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode (default: fast)") orelse .fast;
    const import_memory = b.option(bool, "import-memory", "Import env.memory instead of exporting memory (default: false)") orelse false;

    const wasm32 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{
            .bulk_memory,
            .sign_ext,
            .nontrapping_fptoint,
            .mutable_globals,
        }),
    });

    const opts = b.addOptions();
    opts.addOption(bool, "a64_ref", false);
    opts.addOption(u32, "a64_fuzz", 0);
    opts.addOption(u64, "a64_fuzz_seed", 1);
    opts.addOption(bool, "stats", false);
    opts.addOption(bool, "jit", true);
    opts.addOption(u32, "jit_threshold", 1 << 17);
    opts.addOption(u32, "jit_grow", 32768);
    opts.addOption(u32, "cache_grow_after", 0);
    opts.addOption(u32, "jit_chain_grow_shift", 3);
    const kw_opts = opts.createModule();

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("../rusticated-jit/kwemu/include/kw_emu.h"),
        .target = wasm32,
        .optimize = optimize,
        .link_libc = false,
    });
    const kw_h = tc.createModule();

    const lib_kwemu_mod = b.createModule(.{
        .root_source_file = b.path("../rusticated-jit/kwemu/src/libkwemu.zig"),
        .target = wasm32,
        .optimize = optimize,
        .single_threaded = true,
        .stack_protector = false,
        .strip = optimize != .debug,
        .imports = &.{
            .{ .name = "kw_h", .module = kw_h },
            .{ .name = "kwemu_options", .module = kw_opts },
        },
    });
    const lib_kwemu = b.addLibrary(.{
        .name = "kwemu",
        .linkage = .static,
        .root_module = lib_kwemu_mod,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = wasm32,
        .optimize = optimize,
        .single_threaded = true,
        .stack_protector = false,
        .strip = optimize != .debug,
        .imports = &.{
            .{ .name = "kw_h", .module = kw_h },
            .{ .name = "kwemu_options", .module = kw_opts },
        },
    });
    exe_mod.linkLibrary(lib_kwemu);

    const exe = b.addExecutable(.{
        .name = "kwemu",
        .root_module = exe_mod,
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.export_table = true;
    exe.import_memory = import_memory;
    exe.initial_memory = 64 * 1024 * 1024;
    exe.max_memory = 2 * 1024 * 1024 * 1024;
    exe.stack_size = 2 * 1024 * 1024;
    b.installArtifact(exe);
}
