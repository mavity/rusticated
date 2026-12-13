const std = @import("std");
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

extern fn posix_openpt(flags: c_int) callconv(.c) c_int;
extern fn grantpt(fd: c_int) callconv(.c) c_int;
extern fn unlockpt(fd: c_int) callconv(.c) c_int;
extern fn ptsname(fd: c_int) callconv(.c) ?[*:0]const u8;
extern fn fork() callconv(.c) c_int;
extern fn setsid() callconv(.c) c_int;
extern fn open(path: [*:0]const u8, flags: c_int, ...) callconv(.c) c_int;
extern fn ioctl(fd: c_int, request: c_ulong, ...) callconv(.c) c_int;
extern fn close(fd: c_int) callconv(.c) c_int;
extern fn dup(fd: c_int) callconv(.c) c_int;
extern fn dup2(fd: c_int, new_fd: c_int) callconv(.c) c_int;
extern fn chdir(path: [*:0]const u8) callconv(.c) c_int;
extern fn execve(path: [*:0]const u8, argv: [*]const ?[*:0]const u8, envp: [*]const ?[*:0]const u8) callconv(.c) c_int;
extern fn _exit(status: c_int) callconv(.c) noreturn;
extern fn waitpid(pid: c_int, status: *c_int, options: c_int) callconv(.c) c_int;
extern fn kill(pid: c_int, sig: c_int) callconv(.c) c_int;
extern fn __error() callconv(.c) *c_int;

fn lastErrno() i32 {
    return __error().*;
}

fn findSession(id: i32) ?usize {
    if (id <= 0 or id > SESSION_COUNT) return null;
    const index: usize = @intCast(id - 1);
    return if (sessions[index].pid != 0) index else null;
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

    const master = posix_openpt(2 | 0x20000);
    if (master < 0) return .{ .err = lastErrno() };
    if (grantpt(master) != 0 or unlockpt(master) != 0) {
        const err = lastErrno();
        _ = close(master);
        return .{ .err = err };
    }
    const slave_path = ptsname(master) orelse {
        const err = lastErrno();
        _ = close(master);
        return .{ .err = err };
    };

    const winsize = Winsize{
        .rows = @intCast(std.math.clamp(rows, 1, std.math.maxInt(u16))),
        .cols = @intCast(std.math.clamp(cols, 1, std.math.maxInt(u16))),
    };
    if (ioctl(master, 0x80087467, &winsize) != 0) {
        const err = lastErrno();
        _ = close(master);
        return .{ .err = err };
    }

    const read_fd = dup(master);
    if (read_fd < 0) {
        const err = lastErrno();
        _ = close(master);
        return .{ .err = err };
    }
    const write_fd = dup(master);
    if (write_fd < 0) {
        const err = lastErrno();
        _ = close(master);
        _ = close(read_fd);
        return .{ .err = err };
    }

    const child = fork();
    if (child < 0) {
        const err = lastErrno();
        _ = close(master);
        _ = close(read_fd);
        _ = close(write_fd);
        return .{ .err = err };
    }
    if (child == 0) {
        _ = close(master);
        _ = close(read_fd);
        _ = close(write_fd);
        if (setsid() < 0) _exit(127);
        const slave = open(slave_path, 2 | 0x20000);
        if (slave < 0 or ioctl(slave, 0x20007461, @as(c_int, 0)) != 0) _exit(127);
        var fd: c_int = 0;
        while (fd <= 2) : (fd += 1) {
            if (dup2(slave, fd) < 0) _exit(127);
        }
        if (slave > 2) _ = close(slave);
        if (spec.cwd) |cwd| {
            if (chdir(cwd) != 0) _exit(127);
        }
        _ = execve(spec.program, &spec.argv, &spec.envp);
        _exit(127);
    }

    _ = close(master);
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
    return if (ioctl(session.read_fd, 0x80087467, &winsize) == 0) 0 else lastErrno();
}

pub fn poll(id: i32) i64 {
    const index = findSession(id) orelse return -9;
    const session = &sessions[index];
    if (session.exited) {
        return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
    }
    var status: c_int = 0;
    const res = waitpid(session.pid, &status, 1);
    if (res == 0) return 0;
    if (res < 0) return -@as(i64, lastErrno());
    session.exited = true;
    session.exit_code = if ((status & 0x7f) == 0)
        (status >> 8) & 0xff
    else
        128 + (status & 0x7f);
    return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
}

pub fn signal(id: i32, signum: i32) i32 {
    const index = findSession(id) orelse return 9;
    return if (kill(sessions[index].pid, signum) == 0) 0 else lastErrno();
}

pub fn closePty(id: i32) i32 {
    const index = findSession(id) orelse return 9;
    const session = &sessions[index];
    if (!session.pty_closed) {
        _ = close(session.read_fd);
        _ = close(session.write_fd);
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
