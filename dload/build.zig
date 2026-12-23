const std = @import("std");

// Builds either a single dload satellite worker (default `zig build`, honoring
// -Dtarget / -Dos-kind / -Delf-stubs-dir) or all 8 platform/ABI worker flavours
// in parallel under distinct `zig-out/workers/dload-<flavour>[.exe]` paths
// (`zig build workers -Delf-stubs-dir=<dir>`), so Zig caches every target
// independently without overwriting a shared output binary.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
    const os_kind: u8 = b.option(u8, "os-kind", "Handshake os_kind (1=win, 2=linux, 3=macos, 4=android)") orelse switch (target.result.os.tag) {
        .windows => 1,
        .macos => 3,
        .linux => if (target.result.abi.isAndroid()) @as(u8, 4) else @as(u8, 2),
        else => 0,
    };
    const elf_stubs_dir = b.option([]const u8, "elf-stubs-dir", "Optional directory with minimal libdl.so/libc.so ELF stubs");

    // Default single-target build (standalone use).
    const single_out = addWorkerBinary(b, "dload", target, optimize, os_kind, elf_stubs_dir);
    const single_install = b.addInstallBinFile(single_out, if (target.result.os.tag == .windows) "dload.exe" else "dload");
    b.getInstallStep().dependOn(&single_install.step);

    // Multi-target parallel build step used by mohabbat/prebuild.go.
    const workers_step = b.step("workers", "Build all 8 dload worker flavours into zig-out/workers/");
    const WorkerSpec = struct {
        flavour: []const u8,
        query: std.Target.Query,
        os_kind: u8,
        stub_subdir: ?[]const u8 = null,
        out_ext: []const u8 = "",
    };
    const specs = [_]WorkerSpec{
        .{
            .flavour = "windows-amd64",
            .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
            .os_kind = 1,
            .out_ext = ".exe",
        },
        .{
            .flavour = "windows-arm64",
            .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu },
            .os_kind = 1,
            .out_ext = ".exe",
        },
        .{
            .flavour = "darwin-arm64",
            .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .abi = .none },
            .os_kind = 3,
        },
        .{
            .flavour = "linux-gnu-amd64",
            .query = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
                .dynamic_linker = std.Target.DynamicLinker.init("/lib64/ld-linux-x86-64.so.2"),
            },
            .os_kind = 2,
            .stub_subdir = "linux-gnu-amd64",
        },
        .{
            .flavour = "linux-gnu-arm64",
            .query = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
                .dynamic_linker = std.Target.DynamicLinker.init("/lib/ld-linux-aarch64.so.1"),
            },
            .os_kind = 2,
            .stub_subdir = "linux-gnu-arm64",
        },
        .{
            .flavour = "linux-gnu-arm32",
            .query = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musleabihf,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.generic },
                .cpu_features_add = std.Target.arm.featureSet(&.{.v7a}),
                .dynamic_linker = std.Target.DynamicLinker.init("/lib/ld-linux-armhf.so.3"),
            },
            .os_kind = 2,
            .stub_subdir = "linux-gnu-arm32",
        },
        .{
            .flavour = "linux-android-arm64",
            .query = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
                .dynamic_linker = std.Target.DynamicLinker.init("/system/bin/linker64"),
            },
            .os_kind = 4,
            .stub_subdir = "linux-android-arm64",
        },
        .{
            .flavour = "linux-android-arm32",
            .query = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musleabihf,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.generic },
                .cpu_features_add = std.Target.arm.featureSet(&.{.v7a}),
                .dynamic_linker = std.Target.DynamicLinker.init("/system/bin/linker"),
            },
            .os_kind = 4,
            .stub_subdir = "linux-android-arm32",
        },
    };

    for (specs) |sp| {
        const resolved = b.resolveTargetQuery(sp.query);
        const stubs_path: ?[]const u8 = if (sp.stub_subdir) |sub|
            (if (elf_stubs_dir) |base| b.fmt("{s}/{s}", .{ base, sub }) else null)
        else
            null;
        const bin_name = b.fmt("dload-{s}", .{sp.flavour});
        const out = addWorkerBinary(b, bin_name, resolved, .ReleaseSmall, sp.os_kind, stubs_path);
        const install = b.addInstallFile(out, b.fmt("workers/dload-{s}{s}", .{ sp.flavour, sp.out_ext }));
        workers_step.dependOn(&install.step);
    }
}

fn addWorkerBinary(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    os_kind: u8,
    elf_stubs_dir: ?[]const u8,
) std.Build.LazyPath {
    const options = b.addOptions();
    options.addOption(u8, "os_kind", os_kind);

    if (target.result.os.tag == .linux) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
            .pic = true,
            .link_libc = false,
            .stack_check = false,
            .stack_protector = false,
        });
        mod.addOptions("build_options", options);

        const obj = b.addObject(.{
            .name = name,
            .root_module = mod,
        });

        const lld = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld" });
        lld.addArgs(&.{ "-Bdynamic", "-pie", "--gc-sections", "-s", "-e", "_start" });
        if (target.query.dynamic_linker) |dl| {
            if (dl.get()) |interp| {
                lld.addArg(b.fmt("--dynamic-linker={s}", .{interp}));
            }
        }
        if (elf_stubs_dir) |stubs| {
            lld.addArg(b.fmt("-L{s}", .{stubs}));
        }
        lld.addArgs(&.{"-o"});
        const out_bin = lld.addOutputFileArg(name);
        lld.addFileArg(obj.getEmittedBin());
        lld.addArgs(&.{ "-ldl", "-lc" });
        return out_bin;
    }

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
        .link_libc = (target.result.os.tag == .macos),
    });
    mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = mod,
    });

    if (target.result.os.tag == .windows) {
        exe.subsystem = .console;
        exe.entry = .{ .symbol_name = "mainCRTStartup" };
        mod.linkSystemLibrary("kernel32", .{});
    } else if (target.result.os.tag == .macos) {
        exe.entry = .{ .symbol_name = "_main" };
    }

    return exe.getEmittedBin();
}
