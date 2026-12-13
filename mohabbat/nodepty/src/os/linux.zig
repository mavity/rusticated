const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const os_mod = @import("../os.zig");

const SESSION_COUNT = 32;

const Session = struct {
    pid: i32 = 0,
    read_fd: i32 = -1,
    write_fd: i32 = -1,
    exit_code: i32 = 0,
    exited: bool = false,
    pty_closed: bool = false,
    child_closed: bool = false,
};

var sessions: [SESSION_COUNT]Session = @splat(.{});

const Winsize = extern struct {
    rows: u16,
    cols: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

fn errnoOf(result: usize) i32 {
    const signed: isize = @bitCast(result);
    if (signed < 0 and signed >= -4095) {
        return @intCast(-signed);
    }
    return 0;
}

fn findSession(id: i32) ?usize {
    if (id <= 0 or id > SESSION_COUNT) return null;
    const index: usize = @intCast(id - 1);
    return if (sessions[index].pid != 0) index else null;
}

fn childExit() noreturn {
    linux.exit_group(127);
}

pub fn spawn(config: []const u8, cols: i32, rows: i32) union(enum) { ok: os_mod.SpawnResult, err: i32 } {
    const spec = os_mod.SpawnSpec.parse(config) catch return .{ .err = os_mod.EINVAL };
    var slot: ?usize = null;
    for (sessions, 0..) |s, i| {
        if (s.pid == 0) {
            slot = i;
            break;
        }
    }
    const index = slot orelse return .{ .err = 24 };

    const master_res = linux.syscall4(
        .openat,
        @bitCast(@as(isize, -100)),
        @intFromPtr(@as([*:0]const u8, "/dev/ptmx")),
        0x80000 | 0x100 | 2,
        0,
    );
    if (errnoOf(master_res) != 0) return .{ .err = errnoOf(master_res) };
    const master: i32 = @intCast(@as(isize, @bitCast(master_res)));

    var unlock: i32 = 0;
    const unlock_res = linux.syscall3(.ioctl, @intCast(master), 0x40045431, @intFromPtr(&unlock));
    if (errnoOf(unlock_res) != 0) {
        _ = linux.close(master);
        return .{ .err = errnoOf(unlock_res) };
    }

    var pty_number: u32 = 0;
    const num_res = linux.syscall3(.ioctl, @intCast(master), 0x80045430, @intFromPtr(&pty_number));
    if (errnoOf(num_res) != 0) {
        _ = linux.close(master);
        return .{ .err = errnoOf(num_res) };
    }

    var slave_path: [32]u8 = @splat(0);
    const prefix = "/dev/pts/";
    @memcpy(slave_path[0..prefix.len], prefix);
    var digits: [10]u8 = undefined;
    var digit_count: usize = 0;
    var n = pty_number;
    while (true) {
        digits[digit_count] = @intCast('0' + (n % 10));
        digit_count += 1;
        n /= 10;
        if (n == 0) break;
    }
    for (0..digit_count) |i| {
        slave_path[prefix.len + i] = digits[digit_count - i - 1];
    }
    slave_path[prefix.len + digit_count] = 0;

    const winsize = Winsize{
        .rows = @intCast(std.math.clamp(rows, 1, std.math.maxInt(u16))),
        .cols = @intCast(std.math.clamp(cols, 1, std.math.maxInt(u16))),
    };
    const size_res = linux.syscall3(.ioctl, @intCast(master), 0x5414, @intFromPtr(&winsize));
    if (errnoOf(size_res) != 0) {
        _ = linux.close(master);
        return .{ .err = errnoOf(size_res) };
    }

    const read_fd_res = linux.syscall1(.dup, @intCast(master));
    if (errnoOf(read_fd_res) != 0) {
        _ = linux.close(master);
        return .{ .err = errnoOf(read_fd_res) };
    }
    const read_fd: i32 = @intCast(@as(isize, @bitCast(read_fd_res)));

    const write_fd_res = linux.syscall1(.dup, @intCast(master));
    if (errnoOf(write_fd_res) != 0) {
        _ = linux.close(master);
        _ = linux.close(read_fd);
        return .{ .err = errnoOf(write_fd_res) };
    }
    const write_fd: i32 = @intCast(@as(isize, @bitCast(write_fd_res)));

    const child_res = switch (builtin.cpu.arch) {
        .x86_64 => linux.syscall0(.fork),
        .aarch64 => linux.syscall5(.clone, 17, 0, 0, 0, 0),
        else => @compileError("unsupported linux arch"),
    };
    if (errnoOf(child_res) != 0) {
        _ = linux.close(master);
        _ = linux.close(read_fd);
        _ = linux.close(write_fd);
        return .{ .err = errnoOf(child_res) };
    }
    const child: i32 = @intCast(@as(isize, @bitCast(child_res)));

    if (child == 0) {
        if (errnoOf(linux.syscall0(.setsid)) != 0) childExit();
        _ = linux.close(master);
        _ = linux.close(read_fd);
        _ = linux.close(write_fd);

        const slave_res = linux.syscall4(
            .openat,
            @bitCast(@as(isize, -100)),
            @intFromPtr(&slave_path),
            2 | 0x100,
            0,
        );
        if (errnoOf(slave_res) != 0) childExit();
        const slave: i32 = @intCast(@as(isize, @bitCast(slave_res)));

        if (errnoOf(linux.syscall3(.ioctl, @intCast(slave), 0x540e, 0)) != 0) childExit();

        var fd: usize = 0;
        while (fd <= 2) : (fd += 1) {
            const dup_res = switch (builtin.cpu.arch) {
                .x86_64 => linux.syscall2(.dup2, @intCast(slave), fd),
                .aarch64 => linux.syscall3(.dup3, @intCast(slave), fd, 0),
                else => unreachable,
            };
            if (errnoOf(dup_res) != 0) childExit();
        }
        if (slave > 2) _ = linux.close(slave);

        if (spec.cwd) |cwd| {
            if (errnoOf(linux.syscall1(.chdir, @intFromPtr(cwd))) != 0) childExit();
        }
        _ = linux.syscall3(
            .execve,
            @intFromPtr(spec.program),
            @intFromPtr(&spec.argv),
            @intFromPtr(&spec.envp),
        );
        childExit();
    }

    _ = linux.close(master);
    sessions[index] = .{
        .pid = child,
        .read_fd = read_fd,
        .write_fd = write_fd,
    };
    return .{ .ok = os_mod.SpawnResult.init(@intCast(index + 1), child, read_fd, write_fd, "", "") };
}

pub fn resize(id: i32, cols: i32, rows: i32) i32 {
    const index = findSession(id) orelse return 9;
    if (cols <= 0 or rows <= 0) return os_mod.EINVAL;
    const session = sessions[index];
    if (session.pty_closed) return 9;
    const winsize = Winsize{
        .rows = @intCast(@min(rows, std.math.maxInt(u16))),
        .cols = @intCast(@min(cols, std.math.maxInt(u16))),
    };
    return errnoOf(linux.syscall3(.ioctl, @intCast(session.read_fd), 0x5414, @intFromPtr(&winsize)));
}

pub fn poll(id: i32) i64 {
    const index = findSession(id) orelse return -9;
    const session = &sessions[index];
    if (session.exited) {
        return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
    }
    var status: i32 = 0;
    const res = linux.syscall4(.wait4, @intCast(session.pid), @intFromPtr(&status), 1, 0);
    if (res == 0) return 0;
    if (errnoOf(res) != 0) return -@as(i64, errnoOf(res));
    session.exited = true;
    session.exit_code = if ((status & 0x7f) == 0)
        (status >> 8) & 0xff
    else
        128 + (status & 0x7f);
    return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
}

pub fn signal(id: i32, signum: i32) i32 {
    const index = findSession(id) orelse return 9;
    return errnoOf(linux.syscall2(.kill, @intCast(sessions[index].pid), @bitCast(@as(isize, signum))));
}

pub fn closePty(id: i32) i32 {
    const index = findSession(id) orelse return 9;
    const session = &sessions[index];
    if (!session.pty_closed) {
        _ = linux.close(session.read_fd);
        _ = linux.close(session.write_fd);
        session.pty_closed = true;
        if (session.child_closed and session.exited) {
            session.* = .{};
        }
    }
    return 0;
}

pub fn closeChild(id: i32) i32 {
    const index = findSession(id) orelse return 9;
    const session = &sessions[index];
    session.child_closed = true;
    if (session.exited and session.pty_closed) {
        session.* = .{};
    }
    return 0;
}
