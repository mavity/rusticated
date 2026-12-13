const builtin = @import("builtin");
const std = @import("std");

pub const EINVAL: i32 = 22;

const platform = switch (builtin.os.tag) {
    .windows => @import("os/windows.zig"),
    .linux => @import("os/linux.zig"),
    .macos => @import("os/macos.zig"),
    else => @compileError("nodepty only supports windows, linux, and macos"),
};

pub const spawn = platform.spawn;
pub const resize = platform.resize;
pub const poll = platform.poll;
pub const signal = platform.signal;
pub const closePty = platform.closePty;
pub const closeChild = platform.closeChild;

pub const SpawnResult = struct {
    bytes: [512]u8 = @splat(0),
    len: usize = 0,

    pub fn init(
        id: i32,
        pid: i32,
        read_fd: i32,
        write_fd: i32,
        input: []const u8,
        output: []const u8,
    ) SpawnResult {
        var result: SpawnResult = .{};
        result.pushI32(id);
        result.push('|');
        result.pushI32(pid);
        result.push('|');
        result.pushI32(read_fd);
        result.push('|');
        result.pushI32(write_fd);
        result.push('|');
        result.pushBytes(input);
        result.push('|');
        result.pushBytes(output);
        return result;
    }

    pub fn slice(self: *const SpawnResult) []const u8 {
        return self.bytes[0..self.len];
    }

    fn push(self: *SpawnResult, byte: u8) void {
        if (self.len < self.bytes.len) {
            self.bytes[self.len] = byte;
            self.len += 1;
        }
    }

    fn pushBytes(self: *SpawnResult, data: []const u8) void {
        for (data) |byte| {
            self.push(byte);
        }
    }

    fn pushI32(self: *SpawnResult, value: i32) void {
        var n: u32 = if (value < 0) @intCast(-@as(i64, value)) else @intCast(value);
        var digits: [10]u8 = undefined;
        var count: usize = 0;
        while (true) {
            digits[count] = @intCast('0' + (n % 10));
            count += 1;
            n /= 10;
            if (n == 0) break;
        }
        if (value < 0) {
            self.push('-');
        }
        while (count > 0) {
            count -= 1;
            self.push(digits[count]);
        }
    }
};

pub const SpawnSpec = struct {
    program: [*:0]const u8 = undefined,
    argv: [256]?[*:0]const u8 = @splat(null),
    argc: usize = 0,
    envp: [512]?[*:0]const u8 = @splat(null),
    envc: usize = 0,
    cwd: ?[*:0]const u8 = null,

    pub fn parse(config: []const u8) error{InvalidSpec}!SpawnSpec {
        var spec: SpawnSpec = .{};
        const program_end = std.mem.indexOfScalar(u8, config, 0) orelse return error.InvalidSpec;
        if (program_end == 0) return error.InvalidSpec;

        const prog_ptr: [*:0]const u8 = @ptrCast(config.ptr);
        spec.program = prog_ptr;
        spec.argv[0] = prog_ptr;
        spec.argc = 1;

        var section: u8 = 0;
        var start: usize = program_end + 1;
        var i: usize = start;
        while (i < config.len) : (i += 1) {
            if (config[i] != 0) continue;
            if (i == start) {
                section += 1;
                if (section > 3) break;
            } else {
                const ptr: [*:0]const u8 = @ptrCast(config.ptr + start);
                switch (section) {
                    0 => if (spec.argc < spec.argv.len - 1) {
                        spec.argv[spec.argc] = ptr;
                        spec.argc += 1;
                    },
                    1 => if (spec.envc < spec.envp.len - 1) {
                        spec.envp[spec.envc] = ptr;
                        spec.envc += 1;
                    },
                    2 => if (spec.cwd == null) {
                        spec.cwd = ptr;
                    },
                    else => {},
                }
            }
            start = i + 1;
        }
        spec.argv[spec.argc] = null;
        spec.envp[spec.envc] = null;
        return spec;
    }
};

test "SpawnSpec parses program, argv, envp, and cwd" {
    const raw = "/bin/sh\x00-c\x00echo hi\x00\x00FOO=bar\x00\x00/tmp\x00\x00";
    const spec = try SpawnSpec.parse(raw);
    try std.testing.expectEqualStrings("/bin/sh", std.mem.sliceTo(spec.program, 0));
    try std.testing.expectEqual(@as(usize, 3), spec.argc);
    try std.testing.expectEqualStrings("-c", std.mem.sliceTo(spec.argv[1].?, 0));
    try std.testing.expectEqualStrings("echo hi", std.mem.sliceTo(spec.argv[2].?, 0));
    try std.testing.expectEqual(@as(usize, 1), spec.envc);
    try std.testing.expectEqualStrings("FOO=bar", std.mem.sliceTo(spec.envp[0].?, 0));
    try std.testing.expectEqualStrings("/tmp", std.mem.sliceTo(spec.cwd.?, 0));
}

test "SpawnResult formats pipe-delimited fields" {
    const res = SpawnResult.init(1, 42, -1, -1, "\\\\.\\pipe\\in", "\\\\.\\pipe\\out");
    try std.testing.expectEqualStrings("1|42|-1|-1|\\\\.\\pipe\\in|\\\\.\\pipe\\out", res.slice());
}
