const std = @import("std");
const os_mod = @import("../os.zig");

const SESSION_COUNT = 32;
const Handle = ?*anyopaque;
const INVALID_HANDLE_VALUE: Handle = @ptrFromInt(std.math.maxInt(usize));
const ERROR_PIPE_CONNECTED: u32 = 535;
const WAIT_TIMEOUT: u32 = 258;
const INFINITE: u32 = std.math.maxInt(u32);

const Coord = extern struct {
    x: i16,
    y: i16,
};

const StartupInfoW = extern struct {
    cb: u32 = @sizeOf(StartupInfoExW),
    reserved: ?[*]u16 = null,
    desktop: ?[*]u16 = null,
    title: ?[*]u16 = null,
    x: u32 = 0,
    y: u32 = 0,
    x_size: u32 = 0,
    y_size: u32 = 0,
    x_chars: u32 = 0,
    y_chars: u32 = 0,
    fill_attribute: u32 = 0,
    flags: u32 = 0x00000100,
    show_window: u16 = 0,
    reserved2_size: u16 = 0,
    reserved2: ?[*]u8 = null,
    std_input: Handle = null,
    std_output: Handle = null,
    std_error: Handle = null,
};

const StartupInfoExW = extern struct {
    startup: StartupInfoW = .{},
    attributes: ?*anyopaque = null,
};

const ProcessInfo = extern struct {
    process: Handle = null,
    thread: Handle = null,
    process_id: u32 = 0,
    thread_id: u32 = 0,
};

const Session = struct {
    pid: u32 = 0,
    process: Handle = null,
    pseudo_console: Handle = null,
    input_pipe: Handle = null,
    output_pipe: Handle = null,
    connector_thread: Handle = null,
    exit_code: i32 = 0,
    exited: bool = false,
    pty_closed: bool = false,
    child_closed: bool = false,
    input_path: [128]u8 = @splat(0),
    output_path: [128]u8 = @splat(0),
    input_path_len: usize = 0,
    output_path_len: usize = 0,
};

var sessions: [SESSION_COUNT]Session = @splat(.{});
var next_pipe_id: u32 = 1;

extern "kernel32" fn CreatePseudoConsole(Coord, Handle, Handle, u32, *Handle) callconv(.winapi) i32;
extern "kernel32" fn ResizePseudoConsole(Handle, Coord) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(Handle) callconv(.winapi) void;
extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*anyopaque) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) Handle;
extern "kernel32" fn CancelSynchronousIo(Handle) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetProcessHeap() callconv(.winapi) Handle;
extern "kernel32" fn HeapAlloc(Handle, u32, usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn HeapFree(Handle, u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) i32;
extern "kernel32" fn UpdateProcThreadAttribute(?*anyopaque, u32, usize, ?*anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) i32;
extern "kernel32" fn DeleteProcThreadAttributeList(?*anyopaque) callconv(.winapi) void;
extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*]u16, ?*anyopaque, ?*anyopaque, i32, u32, ?*anyopaque, ?[*:0]const u16, *StartupInfoExW, *ProcessInfo) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) i32;

fn lastError() i32 {
    return @intCast(GetLastError());
}

fn hresultError(hr: i32) i32 {
    const v: u32 = @bitCast(hr);
    return if ((v >> 16) == 0x8007) @intCast(v & 0xffff) else 31;
}

fn findSession(id: i32) ?usize {
    if (id <= 0 or id > SESSION_COUNT) return null;
    const index: usize = @intCast(id - 1);
    return if (sessions[index].pid != 0) index else null;
}

fn toWide(value: [*:0]const u8, output: []u16) ?usize {
    const bytes = std.mem.sliceTo(value, 0);
    return std.unicode.utf8ToUtf16Le(output[0 .. output.len - 1], bytes) catch null;
}

fn appendQuoted(input: [*:0]const u8, command: []u16, pos: *usize, normalize_sep: bool) bool {
    var wide: [8192]u16 = undefined;
    const length = toWide(input, &wide) orelse return false;
    if (normalize_sep) {
        for (wide[0..length]) |*ch| {
            if (ch.* == '/') ch.* = '\\';
        }
    }
    var quote = length == 0;
    if (!quote) {
        for (wide[0..length]) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == 0x0b or ch == '"') {
                quote = true;
                break;
            }
        }
    }
    if (!quote) {
        if (pos.* + length + 1 >= command.len) return false;
        @memcpy(command[pos.* .. pos.* + length], wide[0..length]);
        pos.* += length;
        return true;
    }
    if (pos.* + 2 >= command.len) return false;
    command[pos.*] = '"';
    pos.* += 1;
    var index: usize = 0;
    while (index < length) {
        var slashes: usize = 0;
        while (index < length and wide[index] == '\\') {
            slashes += 1;
            index += 1;
        }
        if (index == length) {
            for (0..slashes * 2) |_| {
                if (pos.* + 2 >= command.len) return false;
                command[pos.*] = '\\';
                pos.* += 1;
            }
            break;
        }
        const ch = wide[index];
        if (ch == '"') {
            for (0..slashes * 2 + 1) |_| {
                if (pos.* + 2 >= command.len) return false;
                command[pos.*] = '\\';
                pos.* += 1;
            }
        } else {
            for (0..slashes) |_| {
                if (pos.* + 2 >= command.len) return false;
                command[pos.*] = '\\';
                pos.* += 1;
            }
        }
        if (pos.* + 2 >= command.len) return false;
        command[pos.*] = ch;
        pos.* += 1;
        index += 1;
    }
    if (pos.* + 1 >= command.len) return false;
    command[pos.*] = '"';
    pos.* += 1;
    return true;
}

fn pushPath(path: *[128]u8, pid: u32, seq: u32, suffix: []const u8) usize {
    const s = std.fmt.bufPrint(path, "\\\\.\\pipe\\moh-pty-{d}-{d}-{s}", .{ pid, seq, suffix }) catch return 0;
    path[s.len] = 0;
    return s.len;
}

fn asciiToWide(input: []const u8, output: []u16) void {
    for (input, 0..) |b, i| {
        output[i] = b;
    }
    output[input.len] = 0;
}

fn connectPipes(param: ?*anyopaque) callconv(.winapi) u32 {
    const index = @intFromPtr(param) - 1;
    const session = sessions[index];
    for ([_]Handle{ session.output_pipe, session.input_pipe }) |pipe| {
        if (ConnectNamedPipe(pipe, null) == 0) {
            const err = GetLastError();
            if (err != ERROR_PIPE_CONNECTED) return err;
        }
    }
    return 0;
}

fn closeResources(session: *Session) void {
    if (session.connector_thread != null) {
        _ = CancelSynchronousIo(session.connector_thread);
    }
    for ([_]Handle{ session.input_pipe, session.output_pipe }) |h| {
        if (h != null and h != INVALID_HANDLE_VALUE) _ = CloseHandle(h);
    }
    session.input_pipe = null;
    session.output_pipe = null;
    if (session.connector_thread != null) {
        _ = WaitForSingleObject(session.connector_thread, INFINITE);
        _ = CloseHandle(session.connector_thread);
        session.connector_thread = null;
    }
    if (session.pseudo_console != null) {
        ClosePseudoConsole(session.pseudo_console);
        session.pseudo_console = null;
    }
    session.pty_closed = true;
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

    const pid = GetCurrentProcessId();
    const seq = next_pipe_id;
    next_pipe_id = @max(next_pipe_id +% 1, 1);

    var session: Session = .{};
    session.input_path_len = pushPath(&session.input_path, pid, seq, "in");
    session.output_path_len = pushPath(&session.output_path, pid, seq, "out");
    var input_wide: [128]u16 = undefined;
    var output_wide: [128]u16 = undefined;
    asciiToWide(session.input_path[0..session.input_path_len], &input_wide);
    asciiToWide(session.output_path[0..session.output_path_len], &output_wide);

    session.input_pipe = CreateNamedPipeW(@ptrCast(&input_wide), 1, 0, 1, 4096, 4096, 0, null);
    session.output_pipe = CreateNamedPipeW(@ptrCast(&output_wide), 2, 0, 1, 4096, 4096, 0, null);
    if (session.input_pipe == INVALID_HANDLE_VALUE or session.output_pipe == INVALID_HANDLE_VALUE) {
        const err = lastError();
        closeResources(&session);
        return .{ .err = err };
    }

    var console: Handle = null;
    const coord = Coord{
        .x = @intCast(std.math.clamp(cols, 1, std.math.maxInt(i16))),
        .y = @intCast(std.math.clamp(rows, 1, std.math.maxInt(i16))),
    };
    const hr = CreatePseudoConsole(coord, session.input_pipe, session.output_pipe, 0, &console);
    if (hr < 0) {
        closeResources(&session);
        return .{ .err = hresultError(hr) };
    }
    session.pseudo_console = console;

    var command_line: [32768]u16 = @splat(0);
    var command_len: usize = 0;
    for (spec.argv[0..spec.argc], 0..) |maybe_arg, i| {
        const arg = maybe_arg orelse continue;
        if (command_len > 0) {
            command_line[command_len] = ' ';
            command_len += 1;
        }
        if (!appendQuoted(arg, &command_line, &command_len, i == 0)) {
            closeResources(&session);
            return .{ .err = os_mod.EINVAL };
        }
    }
    command_line[command_len] = 0;

    var environment: [32768]u16 = @splat(0);
    var env_len: usize = 0;
    const env_cap = environment.len - 1;
    for (spec.envp[0..spec.envc]) |maybe_entry| {
        const entry = maybe_entry orelse continue;
        if (env_len >= env_cap) {
            closeResources(&session);
            return .{ .err = os_mod.EINVAL };
        }
        const written = toWide(entry, environment[env_len..env_cap]) orelse {
            closeResources(&session);
            return .{ .err = os_mod.EINVAL };
        };
        environment[env_len + written] = 0;
        env_len += written + 1;
    }
    environment[env_len] = 0;
    if (env_len == 0) environment[1] = 0;

    var directory: [8192]u16 = undefined;
    const cwd: ?[*:0]const u16 = if (spec.cwd) |c| blk: {
        const wlen = toWide(c, &directory) orelse {
            closeResources(&session);
            return .{ .err = os_mod.EINVAL };
        };
        directory[wlen] = 0;
        break :blk @ptrCast(&directory);
    } else null;

    var attr_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
    const heap = GetProcessHeap();
    const attrs = HeapAlloc(heap, 0, attr_size) orelse {
        closeResources(&session);
        return .{ .err = 8 };
    };
    if (InitializeProcThreadAttributeList(attrs, 1, 0, &attr_size) == 0) {
        const err = lastError();
        _ = HeapFree(heap, 0, attrs);
        closeResources(&session);
        return .{ .err = err };
    }
    if (UpdateProcThreadAttribute(attrs, 0, 0x00020016, session.pseudo_console, @sizeOf(Handle), null, null) == 0) {
        const err = lastError();
        DeleteProcThreadAttributeList(attrs);
        _ = HeapFree(heap, 0, attrs);
        closeResources(&session);
        return .{ .err = err };
    }

    var startup: StartupInfoExW = .{ .attributes = attrs };
    var pinfo: ProcessInfo = .{};
    const created = CreateProcessW(
        null,
        &command_line,
        null,
        null,
        0,
        0x00080000 | 0x00000400,
        &environment,
        cwd,
        &startup,
        &pinfo,
    );
    const err = if (created == 0) lastError() else 0;
    DeleteProcThreadAttributeList(attrs);
    _ = HeapFree(heap, 0, attrs);
    if (created == 0) {
        closeResources(&session);
        return .{ .err = err };
    }
    _ = CloseHandle(pinfo.thread);
    session.pid = pinfo.process_id;
    session.process = pinfo.process;
    sessions[index] = session;
    sessions[index].connector_thread = CreateThread(null, 0, connectPipes, @ptrFromInt(index + 1), 0, null);
    if (sessions[index].connector_thread == null) {
        const terr = lastError();
        _ = TerminateProcess(session.process, 127);
        _ = WaitForSingleObject(session.process, INFINITE);
        _ = CloseHandle(session.process);
        closeResources(&sessions[index]);
        sessions[index] = .{};
        return .{ .err = terr };
    }

    return .{ .ok = os_mod.SpawnResult.init(
        @intCast(index + 1),
        @intCast(pinfo.process_id),
        -1,
        -1,
        session.input_path[0..session.input_path_len],
        session.output_path[0..session.output_path_len],
    ) };
}

pub fn resize(id: i32, cols: i32, rows: i32) i32 {
    const index = findSession(id) orelse return 9;
    if (cols <= 0 or rows <= 0) return os_mod.EINVAL;
    const session = sessions[index];
    if (session.pty_closed or session.pseudo_console == null) return 9;
    const coord = Coord{
        .x = @intCast(@min(cols, std.math.maxInt(i16))),
        .y = @intCast(@min(rows, std.math.maxInt(i16))),
    };
    const hr = ResizePseudoConsole(session.pseudo_console, coord);
    return if (hr == 0) 0 else hresultError(hr);
}

pub fn poll(id: i32) i64 {
    const index = findSession(id) orelse return -9;
    const session = &sessions[index];
    if (session.exited) {
        return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
    }
    if (WaitForSingleObject(session.process, 0) == WAIT_TIMEOUT) return 0;
    var code: u32 = 0;
    if (GetExitCodeProcess(session.process, &code) == 0) return -@as(i64, lastError());
    if (WaitForSingleObject(session.connector_thread, 0) == WAIT_TIMEOUT) return 0;
    session.exited = true;
    session.exit_code = @bitCast(code);
    closeResources(session);
    return (@as(i64, 1) << 32) | @as(i64, @as(u32, @bitCast(session.exit_code)));
}

pub fn signal(id: i32, signum: i32) i32 {
    const index = findSession(id) orelse return 9;
    const exit_code: u32 = @intCast(128 + @max(signum, 0));
    return if (TerminateProcess(sessions[index].process, exit_code) != 0) 0 else lastError();
}

pub fn closePty(id: i32) i32 {
    const index = findSession(id) orelse return 9;
    const session = &sessions[index];
    if (!session.pty_closed) {
        closeResources(session);
        if (session.child_closed and session.exited) {
            session.* = .{};
        }
    }
    return 0;
}

pub fn closeChild(id: i32) i32 {
    const index = findSession(id) orelse return 9;
    const session = &sessions[index];
    if (!session.child_closed) {
        _ = CloseHandle(session.process);
        session.process = null;
        session.child_closed = true;
    }
    if (session.exited and session.pty_closed) {
        session.* = .{};
    }
    return 0;
}
