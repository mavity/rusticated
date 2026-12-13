const builtin = @import("builtin");
const std = @import("std");

pub export fn _start() callconv(.naked) noreturn {
    if (builtin.os.tag == .linux and !builtin.is_test) {
        switch (builtin.cpu.arch) {
            .aarch64 => asm volatile (
                \\ mov fp, #0
                \\ mov lr, #0
                \\ mov x0, sp
                \\ and sp, x0, #-16
                \\ b linuxEntry
            ),
            .x86_64 => asm volatile (
                \\ xorl %%ebp, %%ebp
                \\ movq %%rsp, %%rdi
                \\ andq $-16, %%rsp
                \\ callq linuxEntry
            ),
            else => @compileError("brot/unix _start only supports x86_64 and aarch64"),
        }
    }
}

export fn linuxEntry(sp: [*]usize) callconv(.c) noreturn {
    if (builtin.os.tag == .linux and !builtin.is_test) {
        const linux = @import("linux.zig");
        const argc = sp[0];
        const argv_ptr: [*]const [*:0]const u8 = @ptrCast(sp + 1);
        const argv_slice = argv_ptr[0..argc];
        const envp_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(@alignCast(argv_ptr + argc + 1));
        var envc: usize = 0;
        while (envp_ptr[envc] != null) : (envc += 1) {}
        const envp_slice: []const [*:0]const u8 = @ptrCast(envp_ptr[0..envc]);
        linux.runMain(argv_slice, envp_slice);
    }
    unreachable;
}

pub fn main(init: std.process.Init.Minimal) void {
    const argv_slice: []const [*:0]const u8 = init.args.vector;
    if (builtin.os.tag == .linux) {
        const linux = @import("linux.zig");
        const envp_slice: []const [*:0]const u8 = @ptrCast(init.environ.block.slice);
        linux.runMain(argv_slice, envp_slice);
    } else if (builtin.os.tag == .macos) {
        const darwin = @import("darwin.zig");
        darwin.runMain(argv_slice);
    } else {
        @compileError("brot/unix only supports linux and macos targets");
    }
}

test {
    _ = @import("pool.zig");
    _ = @import("decompress.zig");
}
