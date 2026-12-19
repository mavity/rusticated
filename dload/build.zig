const std = @import("std");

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
            .name = "dload",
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
        lld.addArgs(&.{ "-o" });
        const out_bin = lld.addOutputFileArg("dload");
        lld.addFileArg(obj.getEmittedBin());
        lld.addArgs(&.{ "-ldl", "-lc" });

        const install = b.addInstallBinFile(out_bin, "dload");
        b.getInstallStep().dependOn(&install.step);
        return;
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
        .name = "dload",
        .root_module = mod,
    });

    if (target.result.os.tag == .windows) {
        exe.subsystem = .console;
        exe.entry = .{ .symbol_name = "mainCRTStartup" };
        mod.linkSystemLibrary("kernel32", .{});
    } else if (target.result.os.tag == .macos) {
        exe.entry = .{ .symbol_name = "_main" };
    }

    b.installArtifact(exe);
}
