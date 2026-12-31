const std = @import("std");

const FlatSpec = struct {
    name: []const u8,
    root_file: []const u8,
    arch: std.Target.Cpu.Arch,
    optimize: std.builtin.OptimizeMode,
    linker_script: []const u8,
    is_runtime: bool = false,
};

const BrotSpec = struct {
    out_name: []const u8,
    arch: std.Target.Cpu.Arch,
    os_tag: std.Target.Os.Tag,
    darwin_stub: bool = false,
};

const NodePtySpec = struct {
    out_name: []const u8,
    arch: std.Target.Cpu.Arch,
    os_tag: std.Target.Os.Tag,
    darwin_stub: bool = false,
    allow_shlib_undefined: bool = false,
};

fn freestandingTarget(b: *std.Build, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .freestanding,
        .cpu_model = if (arch == .aarch64) .baseline else .determined_by_arch_os,
        .cpu_features_add = if (arch == .aarch64)
            std.Target.aarch64.featureSet(&.{.reserve_x18})
        else
            std.Target.Cpu.Feature.Set.empty,
    });
}

const FlatOutputs = struct {
    elf: std.Build.LazyPath,
    pre_elf: ?std.Build.LazyPath,
};

fn addFlatComponent(
    b: *std.Build,
    spec: FlatSpec,
    pal_abi_mod: *std.Build.Module,
    hg_mod: *std.Build.Module,
) FlatOutputs {
    const target = freestandingTarget(b, spec.arch);
    const mod = b.createModule(.{
        .root_source_file = b.path(spec.root_file),
        .target = target,
        .optimize = spec.optimize,
        .pic = true,
        .stack_protector = false,
        .omit_frame_pointer = true,
        .single_threaded = if (spec.is_runtime) true else null,
    });
    mod.addImport("pal_abi", pal_abi_mod);
    if (spec.is_runtime) {
        mod.addImport("hourglass", hg_mod);
    }

    const obj = b.addObject(.{
        .name = spec.name,
        .root_module = mod,
    });

    const link_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld", "-T" });
    link_cmd.addFileArg(b.path(spec.linker_script));
    link_cmd.addArgs(&.{ "--build-id=none", "--gc-sections", "--no-undefined", "-o" });
    const elf = link_cmd.addOutputFileArg(b.fmt("{s}.elf", .{spec.name}));
    link_cmd.addArtifactArg(obj);

    const install_elf = b.addInstallFile(elf, b.fmt("components/{s}.elf", .{spec.name}));
    b.getInstallStep().dependOn(&install_elf.step);

    var pre_elf: ?std.Build.LazyPath = null;
    if (spec.is_runtime or std.mem.startsWith(u8, spec.name, "platform-linux-")) {
        const pre_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld", "-T" });
        pre_cmd.addFileArg(b.path(spec.linker_script));
        pre_cmd.addArgs(&.{ "--build-id=none", "--gc-sections", "--no-undefined", "--emit-relocs", "-o" });
        const emitted_pre = pre_cmd.addOutputFileArg(b.fmt(".pre-{s}.elf", .{spec.name}));
        pre_cmd.addArtifactArg(obj);

        const install_pre = b.addInstallFile(emitted_pre, b.fmt("components/.pre-{s}.elf", .{spec.name}));
        b.getInstallStep().dependOn(&install_pre.step);
        pre_elf = emitted_pre;
    }

    return .{ .elf = elf, .pre_elf = pre_elf };
}

pub fn build(b: *std.Build) void {
    const zwasm_root_opt = b.option([]const u8, "zwasm-root", "Path to prepared zwasm-overlay src/zwasm.zig") orelse
        ".build/zig/zwasm-overlay/src/zwasm.zig";

    const runner_step = b.step("runner", "Build only Windows runner Zig components (runtime + windows PAL)");
    const zstd_step = b.step("zstd-wasm", "Build zstd.wasm for browser and Node boot");

    const zwasm_root_path: std.Build.LazyPath = if (std.fs.path.isAbsolute(zwasm_root_opt))
        .{ .cwd_relative = zwasm_root_opt }
    else
        b.path(zwasm_root_opt);

    const darwin_stub = b.path("brot/unix/darwin-stubs/libSystem.tbd");

    const flat_specs = [_]FlatSpec{
        .{
            .name = "runtime-x86_64",
            .root_file = "hourglass/host/pal_entry.zig",
            .arch = .x86_64,
            .optimize = .ReleaseFast,
            .linker_script = "hourglass/hourglass.ld",
            .is_runtime = true,
        },
        .{
            .name = "runtime-aarch64",
            .root_file = "hourglass/host/pal_entry.zig",
            .arch = .aarch64,
            .optimize = .ReleaseFast,
            .linker_script = "hourglass/hourglass.ld",
            .is_runtime = true,
        },
        .{
            .name = "platform-windows-x86_64",
            .root_file = "pal/windows/platform.zig",
            .arch = .x86_64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/windows/platform.ld",
        },
        .{
            .name = "platform-windows-aarch64",
            .root_file = "pal/windows/platform.zig",
            .arch = .aarch64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/windows/platform.ld",
        },
        .{
            .name = "platform-linux-x86_64",
            .root_file = "pal/unix/platform_linux.zig",
            .arch = .x86_64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/unix/platform.ld",
        },
        .{
            .name = "platform-linux-aarch64",
            .root_file = "pal/unix/platform_linux.zig",
            .arch = .aarch64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/unix/platform.ld",
        },
        .{
            .name = "platform-darwin-x86_64",
            .root_file = "pal/unix/platform_darwin.zig",
            .arch = .x86_64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/unix/platform.ld",
        },
        .{
            .name = "platform-darwin-aarch64",
            .root_file = "pal/unix/platform_darwin.zig",
            .arch = .aarch64,
            .optimize = .ReleaseSmall,
            .linker_script = "pal/unix/platform.ld",
        },
    };

    const pal_abi_x86 = b.createModule(.{
        .root_source_file = b.path("pal/abi/guest.zig"),
    });
    const hg_core_mod = b.createModule(.{
        .root_source_file = b.path("hourglass/hourglass.zig"),
    });
    hg_core_mod.addImport("pal_abi", pal_abi_x86);
    hg_core_mod.addAnonymousImport("node_self_hosted_js", .{ .root_source_file = b.path("node/src/self_hosted.js") });
    hg_core_mod.addAnonymousImport("node_stdlib_js", .{ .root_source_file = b.path("node/src/node_stdlib.js") });
    hg_core_mod.addAnonymousImport("npm_cli_js", .{ .root_source_file = b.path("node/src/npm_cli.js") });
    _ = zwasm_root_path;

    const skip_zig_pals = b.option(
        bool,
        "skip-zig-pals",
        "Skip compiling legacy Zig PAL flat binaries",
    ) orelse false;
    const skip_zig_brot = b.option(
        bool,
        "skip-zig-brot",
        "Skip compiling legacy Zig brot runners and zstd.wasm",
    ) orelse false;

    for (flat_specs) |spec| {
        if (skip_zig_pals and std.mem.startsWith(u8, spec.name, "platform-")) {
            continue;
        }
        const out = addFlatComponent(b, spec, pal_abi_x86, hg_core_mod);
        if (spec.is_runtime or std.mem.startsWith(u8, spec.name, "platform-windows-")) {
            const install_runner = b.addInstallFile(out.elf, b.fmt("components/{s}.elf", .{spec.name}));
            runner_step.dependOn(&install_runner.step);
            if (out.pre_elf) |pre_elf| {
                const install_pre = b.addInstallFile(pre_elf, b.fmt("components/.pre-{s}.elf", .{spec.name}));
                runner_step.dependOn(&install_pre.step);
            }
        }
    }

    const brot_specs = [_]BrotSpec{
        .{ .out_name = "brot-x86_64-unknown-linux-gnu", .arch = .x86_64, .os_tag = .linux },
        .{ .out_name = "brot-aarch64-unknown-linux-gnu", .arch = .aarch64, .os_tag = .linux },
        .{ .out_name = "brot-x86_64-apple-darwin", .arch = .x86_64, .os_tag = .macos, .darwin_stub = true },
        .{ .out_name = "brot-aarch64-apple-darwin", .arch = .aarch64, .os_tag = .macos, .darwin_stub = true },
    };

    if (!skip_zig_brot) {
        for (brot_specs) |spec| {
            const mod = b.createModule(.{
                .root_source_file = b.path("brot/unix/src/main.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = spec.arch, .os_tag = spec.os_tag }),
                .optimize = .ReleaseSmall,
                .stack_protector = false,
                .single_threaded = true,
            });
            if (spec.darwin_stub) {
                mod.addObjectFile(darwin_stub);
            }
            const exe = b.addExecutable(.{
                .name = spec.out_name,
                .root_module = mod,
            });
            exe.pie = true;
            const install = b.addInstallFile(exe.getEmittedBin(), b.fmt("unix/{s}", .{spec.out_name}));
            b.getInstallStep().dependOn(&install.step);
        }
    }

    // zstd.wasm
    {
        const base122_mod = b.createModule(.{ .root_source_file = b.path("brot/unix/src/base122.zig") });
        const decomp_mod = b.createModule(.{ .root_source_file = b.path("brot/unix/src/decompress.zig") });
        const pool_mod = b.createModule(.{ .root_source_file = b.path("brot/unix/src/pool.zig") });

        const zstd_mod = b.createModule(.{
            .root_source_file = b.path("brot/node/zstd_wasm.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .strip = true,
        });
        zstd_mod.addImport("base122", base122_mod);
        zstd_mod.addImport("decompress", decomp_mod);
        zstd_mod.addImport("pool", pool_mod);
        zstd_mod.export_symbol_names = &.{
            "zstd_alloc",
            "brot_alloc",
            "b122_decode_inplace",
            "zstd_decompress",
            "brot_decompress_zstd",
            "brot_decompress_xz",
            "pool_ptr",
            "pool_len",
            "browser_boot",
        };

        const zstd_exe = b.addExecutable(.{
            .name = "zstd",
            .root_module = zstd_mod,
        });
        zstd_exe.entry = .disabled;
        const install_zstd = b.addInstallFile(zstd_exe.getEmittedBin(), "node/zstd.wasm");
        if (!skip_zig_brot) {
            b.getInstallStep().dependOn(&install_zstd.step);
        }
        zstd_step.dependOn(&install_zstd.step);
    }

    // nodepty dynamic libraries
    const nodepty_specs = [_]NodePtySpec{
        .{ .out_name = "nodepty-linux-x64.node", .arch = .x86_64, .os_tag = .linux, .allow_shlib_undefined = true },
        .{ .out_name = "nodepty-linux-arm64.node", .arch = .aarch64, .os_tag = .linux, .allow_shlib_undefined = true },
        .{ .out_name = "nodepty-darwin-x64.node", .arch = .x86_64, .os_tag = .macos, .darwin_stub = true, .allow_shlib_undefined = true },
        .{ .out_name = "nodepty-darwin-arm64.node", .arch = .aarch64, .os_tag = .macos, .darwin_stub = true, .allow_shlib_undefined = true },
        .{ .out_name = "nodepty-win32-x64.node", .arch = .x86_64, .os_tag = .windows },
        .{ .out_name = "nodepty-win32-arm64.node", .arch = .aarch64, .os_tag = .windows },
    };

    for (nodepty_specs) |spec| {
        const mod = b.createModule(.{
            .root_source_file = b.path("nodepty/src/lib.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = spec.arch, .os_tag = spec.os_tag }),
            .optimize = .ReleaseSmall,
            .strip = true,
        });
        if (spec.darwin_stub) {
            mod.addObjectFile(darwin_stub);
        }
        const lib = b.addLibrary(.{
            .name = spec.out_name,
            .linkage = .dynamic,
            .root_module = mod,
        });
        if (spec.allow_shlib_undefined) {
            lib.linker_allow_shlib_undefined = true;
        }
        const install = b.addInstallFile(lib.getEmittedBin(), b.fmt("node/{s}", .{spec.out_name}));
        b.getInstallStep().dependOn(&install.step);
    }

    // Hourglass unified runtime slices (literal zero-relocation native + wasm32)
    {
        const hourglass_step = b.step("hourglass", "Build relocation-free Hourglass runtime slices (x86_64, aarch64, wasm32)");
        const test_hourglass_step = b.step("test-hourglass", "Run Hourglass Zig unit tests");

        const hg_test_mod = b.createModule(.{
            .root_source_file = b.path("hourglass/hourglass.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        });
        hg_test_mod.addImport("pal_abi", pal_abi_x86);
        hg_test_mod.addAnonymousImport("node_self_hosted_js", .{ .root_source_file = b.path("node/src/self_hosted.js") });
        hg_test_mod.addAnonymousImport("node_stdlib_js", .{ .root_source_file = b.path("node/src/node_stdlib.js") });
        hg_test_mod.addAnonymousImport("npm_cli_js", .{ .root_source_file = b.path("node/src/npm_cli.js") });
        const hg_tests = b.addTest(.{
            .root_module = hg_test_mod,
        });
        const run_hg_tests = b.addRunArtifact(hg_tests);
        test_hourglass_step.dependOn(&run_hg_tests.step);

        const hg_native_arches = [_]struct { name: []const u8, arch: std.Target.Cpu.Arch }{
            .{ .name = "hourglass-x86_64", .arch = .x86_64 },
            .{ .name = "hourglass-aarch64", .arch = .aarch64 },
        };

        const hg_mod = b.createModule(.{
            .root_source_file = b.path("hourglass/hourglass.zig"),
        });
        hg_mod.addImport("pal_abi", pal_abi_x86);
        hg_mod.addAnonymousImport("node_self_hosted_js", .{ .root_source_file = b.path("node/src/self_hosted.js") });
        hg_mod.addAnonymousImport("node_stdlib_js", .{ .root_source_file = b.path("node/src/node_stdlib.js") });
        hg_mod.addAnonymousImport("npm_cli_js", .{ .root_source_file = b.path("node/src/npm_cli.js") });

        for (hg_native_arches) |spec| {
            const target = freestandingTarget(b, spec.arch);
            const mod = b.createModule(.{
                .root_source_file = b.path("hourglass/host/pal_entry.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .pic = true,
                .stack_protector = false,
                .omit_frame_pointer = true,
                .single_threaded = true,
            });
            mod.addImport("pal_abi", pal_abi_x86);
            mod.addImport("hourglass", hg_mod);

            const obj = b.addObject(.{
                .name = spec.name,
                .root_module = mod,
            });

            const link_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld", "-T" });
            link_cmd.addFileArg(b.path("hourglass/hourglass.ld"));
            link_cmd.addArgs(&.{ "--build-id=none", "--gc-sections", "--no-undefined", "-o" });
            const elf = link_cmd.addOutputFileArg(b.fmt("{s}.elf", .{spec.name}));
            link_cmd.addArtifactArg(obj);

            const install_elf = b.addInstallFile(elf, b.fmt("hourglass/{s}.elf", .{spec.name}));
            hourglass_step.dependOn(&install_elf.step);

            const pre_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld", "-T" });
            pre_cmd.addFileArg(b.path("hourglass/hourglass.ld"));
            pre_cmd.addArgs(&.{ "--build-id=none", "--gc-sections", "--no-undefined", "--emit-relocs", "-o" });
            const pre_elf = pre_cmd.addOutputFileArg(b.fmt(".pre-{s}.elf", .{spec.name}));
            pre_cmd.addArtifactArg(obj);

            const install_pre = b.addInstallFile(pre_elf, b.fmt("hourglass/.pre-{s}.elf", .{spec.name}));
            hourglass_step.dependOn(&install_pre.step);
        }

        const enable_wasm_jit = b.option(bool, "enable-wasm-jit", "Enable dynamic WASM module emission in hourglass-wasm32") orelse true;
        const enable_brush_parser = b.option(bool, "enable-brush-parser", "Link Rust brush-parser staticlib into ddlj.wasm for Bash AST parsing") orelse true;
        const hg_opts = b.addOptions();
        hg_opts.addOption(bool, "enable_wasm_jit", enable_wasm_jit);
        hg_opts.addOption(bool, "enable_brush_parser", enable_brush_parser);

        const hg_wasm_mod = b.createModule(.{
            .root_source_file = b.path("hourglass/host/wasm_entry.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .strip = true,
        });
        hg_wasm_mod.addImport("pal_abi", pal_abi_x86);
        hg_wasm_mod.addImport("hourglass", hg_mod);
        hg_wasm_mod.addOptions("build_options", hg_opts);
        if (enable_brush_parser) {
            const brush_cmd = b.addSystemCommand(&.{
                "cargo",
                "build",
                "--manifest-path",
                "hourglass/frontend/bash/brush_bridge/Cargo.toml",
                "--target",
                "wasm32-unknown-unknown",
                "--release",
            });
            brush_cmd.setCwd(b.path("."));
            hg_wasm_mod.addObjectFile(b.path("hourglass/frontend/bash/brush_bridge/target/wasm32-unknown-unknown/release/libbrush_bridge.a"));
            hg_wasm_mod.export_symbol_names = &.{
                "run",
                "hourglass_wasm_selfcheck",
                "hourglass_wasm_emit_ptr",
                "hourglass_wasm_emit_factorial",
                "hourglass_wasm_emit_arm64_loop",
                "hourglass_wasm_arm64_ctx_ptr",
                "hourglass_wasm_arm64_globals_ptr",
                "ddlj_wasm_emit_js",
            };
            const hg_wasm_exe = b.addExecutable(.{
                .name = "ddlj",
                .root_module = hg_wasm_mod,
            });
            hg_wasm_exe.step.dependOn(&brush_cmd.step);
            hg_wasm_exe.entry = .disabled;
            hg_wasm_exe.export_table = true;
            const install_ddlj_wasm = b.addInstallFile(hg_wasm_exe.getEmittedBin(), "hourglass/ddlj.wasm");
            hourglass_step.dependOn(&install_ddlj_wasm.step);
            runner_step.dependOn(&install_ddlj_wasm.step);
            b.getInstallStep().dependOn(&install_ddlj_wasm.step);
        } else {
            hg_wasm_mod.export_symbol_names = &.{
                "run",
                "hourglass_wasm_selfcheck",
                "hourglass_wasm_emit_ptr",
                "hourglass_wasm_emit_factorial",
                "hourglass_wasm_emit_arm64_loop",
                "hourglass_wasm_arm64_ctx_ptr",
                "hourglass_wasm_arm64_globals_ptr",
                "ddlj_wasm_emit_js",
            };
            const hg_wasm_exe = b.addExecutable(.{
                .name = "ddlj",
                .root_module = hg_wasm_mod,
            });
            hg_wasm_exe.entry = .disabled;
            hg_wasm_exe.export_table = true;
            const install_ddlj_wasm = b.addInstallFile(hg_wasm_exe.getEmittedBin(), "hourglass/ddlj.wasm");
            hourglass_step.dependOn(&install_ddlj_wasm.step);
            runner_step.dependOn(&install_ddlj_wasm.step);
            b.getInstallStep().dependOn(&install_ddlj_wasm.step);
        }

        // Host-native static C-ABI library exposing `srk_aot_compile` / `srk_aot_free`
        // for in-process AOT linking inside `rustc_codegen_srk`.
        const srk_aot_lib_step = b.step("srk-aot-lib", "Build host C-ABI static library for rustc_codegen_srk AOT linking");
        const srk_aot_target = b.standardTargetOptions(.{});
        const srk_aot_cabi_mod = b.createModule(.{
            .root_source_file = b.path("hourglass/backend/srk_aot_cabi.zig"),
            .target = srk_aot_target,
            .optimize = .ReleaseFast,
            .pic = true,
        });
        srk_aot_cabi_mod.addImport("pal_abi", pal_abi_x86);
        srk_aot_cabi_mod.addImport("hourglass", hg_mod);
        const srk_aot_lib = b.addLibrary(.{
            .name = "srk_aot",
            .linkage = .static,
            .root_module = srk_aot_cabi_mod,
        });
        const install_srk_aot = b.addInstallArtifact(srk_aot_lib, .{});
        srk_aot_lib_step.dependOn(&install_srk_aot.step);
    }

    // Relocation-free `no_std` Rust PALs compiled via `rustc_codegen_srk --emit-flat-pic`.
    {
        const rust_pals_step = b.step(
            "rust-pals",
            "Build all 6 relocation-free Rust PAL flat-PIC binaries via rustc_codegen_srk",
        );
        const default_cg_name = switch (b.graph.host.result.os.tag) {
            .windows => "rustc_codegen_srk.dll",
            .macos => "librustc_codegen_srk.dylib",
            else => "librustc_codegen_srk.so",
        };
        const cg_backend = b.option(
            []const u8,
            "codegen-backend",
            "Path to compiled rustc_codegen_srk dynamic library",
        ) orelse b.fmt("target/release/{s}", .{default_cg_name});

        const RustPalSpec = struct {
            out_name: []const u8,
            src_rel: []const u8,
            flat_pic_target: []const u8,
            is_x86_64: bool,
        };
        const rust_pal_specs = [_]RustPalSpec{
            .{
                .out_name = "platform-linux-aarch64.bin",
                .src_rel = "pal/rust_linux/src/lib.rs",
                .flat_pic_target = "aarch64",
                .is_x86_64 = false,
            },
            .{
                .out_name = "platform-linux-x86_64.bin",
                .src_rel = "pal/rust_linux/src/lib.rs",
                .flat_pic_target = "x86_64-sysv",
                .is_x86_64 = true,
            },
            .{
                .out_name = "platform-windows-aarch64.bin",
                .src_rel = "pal/rust_windows/src/lib.rs",
                .flat_pic_target = "aarch64",
                .is_x86_64 = false,
            },
            .{
                .out_name = "platform-windows-x86_64.bin",
                .src_rel = "pal/rust_windows/src/lib.rs",
                .flat_pic_target = "x86_64-win64",
                .is_x86_64 = true,
            },
            .{
                .out_name = "platform-darwin-aarch64.bin",
                .src_rel = "pal/rust_darwin/src/lib.rs",
                .flat_pic_target = "aarch64",
                .is_x86_64 = false,
            },
            .{
                .out_name = "platform-darwin-x86_64.bin",
                .src_rel = "pal/rust_darwin/src/lib.rs",
                .flat_pic_target = "x86_64-sysv",
                .is_x86_64 = true,
            },
        };

        for (rust_pal_specs) |spec| {
            const cmd = b.addSystemCommand(&.{"rustc"});
            cmd.setCwd(b.path("../rustc_codegen_srk"));
            if (spec.is_x86_64) {
                cmd.addArgs(&.{ "--cfg", "srk_arch=\"x86_64\"" });
            }
            cmd.addArgs(&.{
                "-Z",
                b.fmt("codegen-backend={s}", .{cg_backend}),
                "--crate-type=bin",
                "--edition=2024",
                "-C",
                "opt-level=1",
                "-C",
                "panic=abort",
                "-C",
                b.fmt("llvm-args=--emit-flat-pic={s}", .{spec.flat_pic_target}),
                "-o",
            });
            const out_bin = cmd.addOutputFileArg(spec.out_name);
            cmd.addFileArg(b.path(spec.src_rel));
            if (!std.fs.path.isAbsolute(cg_backend)) {
                cmd.addFileInput(b.path(b.fmt("../rustc_codegen_srk/{s}", .{cg_backend})));
            }

            const install_bin = b.addInstallFile(out_bin, b.fmt("components/{s}", .{spec.out_name}));
            rust_pals_step.dependOn(&install_bin.step);
        }

        const rust_brot_step = b.step(
            "rust-brot",
            "Build relocation-free Rust Linux & Darwin brot flat-PIC binaries via rustc_codegen_srk",
        );
        const rust_brot_specs = [_]RustPalSpec{
            .{
                .out_name = "brot-linux-aarch64.bin",
                .src_rel = "brot/rust_unix/src/main.rs",
                .flat_pic_target = "aarch64",
                .is_x86_64 = false,
            },
            .{
                .out_name = "brot-linux-x86_64.bin",
                .src_rel = "brot/rust_unix/src/main.rs",
                .flat_pic_target = "x86_64-sysv",
                .is_x86_64 = true,
            },
            .{
                .out_name = "brot-darwin-aarch64.bin",
                .src_rel = "brot/rust_darwin/src/main.rs",
                .flat_pic_target = "aarch64",
                .is_x86_64 = false,
            },
            .{
                .out_name = "brot-darwin-x86_64.bin",
                .src_rel = "brot/rust_darwin/src/main.rs",
                .flat_pic_target = "x86_64-sysv",
                .is_x86_64 = true,
            },
        };
        for (rust_brot_specs) |spec| {
            const cmd = b.addSystemCommand(&.{"rustc"});
            cmd.setCwd(b.path("../rustc_codegen_srk"));
            if (spec.is_x86_64) {
                cmd.addArgs(&.{ "--cfg", "srk_arch=\"x86_64\"" });
            }
            cmd.addArgs(&.{
                "-Z",
                b.fmt("codegen-backend={s}", .{cg_backend}),
                "--crate-type=bin",
                "--edition=2024",
                "-C",
                "opt-level=1",
                "-C",
                "panic=abort",
                "-C",
                b.fmt("llvm-args=--emit-flat-pic={s}", .{spec.flat_pic_target}),
                "-o",
            });
            const out_bin = cmd.addOutputFileArg(spec.out_name);
            cmd.addFileArg(b.path(spec.src_rel));
            cmd.addFileInput(b.path("brot/rust/src/base122.rs"));
            cmd.addFileInput(b.path("brot/rust/src/pool.rs"));
            cmd.addFileInput(b.path("brot/rust/src/zstd_dec.rs"));
            if (!std.fs.path.isAbsolute(cg_backend)) {
                cmd.addFileInput(b.path(b.fmt("../rustc_codegen_srk/{s}", .{cg_backend})));
            }

            const install_bin = b.addInstallFile(out_bin, b.fmt("components/{s}", .{spec.out_name}));
            rust_brot_step.dependOn(&install_bin.step);
        }

        const rust_zstd_step = b.step(
            "rust-zstd-wasm",
            "Build no_std Rust WebAssembly zstd/base122 pool decoder (zstd-rust.wasm)",
        );
        {
            const cmd = b.addSystemCommand(&.{
                "rustc",
                "--target",
                "wasm32-unknown-unknown",
                "--edition=2024",
                "--crate-type=cdylib",
                "-C",
                "opt-level=s",
                "-C",
                "lto=yes",
                "-C",
                "panic=abort",
                "-C",
                "strip=symbols",
                "-o",
            });
            const out_wasm = cmd.addOutputFileArg("zstd-rust.wasm");
            cmd.addFileArg(b.path("brot/rust_zstd_wasm/src/lib.rs"));
            cmd.addFileInput(b.path("brot/rust/src/base122.rs"));
            cmd.addFileInput(b.path("brot/rust/src/pool.rs"));
            cmd.addFileInput(b.path("brot/rust/src/zstd_dec.rs"));
            const install_wasm = b.addInstallFile(out_wasm, "node/zstd-rust.wasm");
            rust_zstd_step.dependOn(&install_wasm.step);
            rust_brot_step.dependOn(&install_wasm.step);
        }
    }
}
