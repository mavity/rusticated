//! Relocation-free, concrete `*PalArena` spawn-config parser and executable
//! format classifier (`\x7fELF` AArch64 vs `\x00asm` WASM vs native host)
//! for asynchronous child dispatch inside the Hourglass runtime.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const virtual_io = @import("virtual_io.zig");
const linux_abi = @import("linux_abi_adapter.zig");
const elf_loader = @import("../frontend/arm64/elf_loader.zig");
const bash_env = @import("../frontend/bash/env_state.zig");
const bash_parser = @import("../frontend/bash/parser.zig");
const bash_runtime = @import("../frontend/bash/runtime.zig");
const js_node = @import("../frontend/js/node_host.zig");
const jit_code_cache = @import("../jit/code_cache.zig");

pub const StdioKind = enum(u8) {
    inherit = 0,
    pipe = 1,
    null_stream = 2,
    fd = 3,
    pty = 4,
};

pub const StdioSpec = struct {
    kind: StdioKind = .inherit,
    fd_handle: u64 = 0,
    pty_cols: u32 = 80,
    pty_rows: u32 = 24,
    pty_term: []const u8 = &.{},
};

pub const ExecFormat = enum(u8) {
    native_host = 0,
    arm64_elf = 1,
    wasm_module = 2,
    bash_script = 3,
    srka_module = 4,
};

pub const SpawnConfig = struct {
    program: []const u8 = &.{},
    args: arena_mod.PalVec([]const u8) = .{},
    env_vars: arena_mod.PalVec([]const u8) = .{},
    cwd: []const u8 = &.{},
    stdio_count: usize = 0,
    stdio: [3]StdioSpec = @splat(.{}),

    pub fn deinit(self: *SpawnConfig, arena: *arena_mod.PalArena) void {
        self.args.deinit(arena);
        self.env_vars.deinit(arena);
        self.* = .{};
    }
};

pub fn classifyHeader(hdr: []const u8) ExecFormat {
    if (hdr.len >= 4 and std.mem.eql(u8, hdr[0..4], "SRKA")) {
        return .srka_module;
    }
    if (hdr.len >= 8 and std.mem.eql(u8, hdr[0..8], "\x00asm\x01\x00\x00\x00")) {
        return .wasm_module;
    }
    if (hdr.len >= 20 and
        hdr[0] == 0x7F and hdr[1] == 'E' and hdr[2] == 'L' and hdr[3] == 'F' and
        hdr[4] == 2 and hdr[5] == 1 and
        std.mem.readInt(u16, hdr[18..20], .little) == 183)
    {
        return .arm64_elf;
    }
    if (hdr.len >= 2 and hdr[0] == '#' and hdr[1] == '!') {
        const nl = std.mem.indexOfScalar(u8, hdr, '\n') orelse hdr.len;
        const shebang = std.mem.trim(u8, hdr[2..nl], " \t\r");
        if (std.mem.endsWith(u8, shebang, "/sh") or
            std.mem.endsWith(u8, shebang, "/bash") or
            std.mem.endsWith(u8, shebang, " sh") or
            std.mem.endsWith(u8, shebang, " bash"))
        {
            return .bash_script;
        }
    }
    return .native_host;
}

fn parseStdioSpec(spec: []const u8) StdioSpec {
    if (std.mem.eql(u8, spec, "pipe")) return .{ .kind = .pipe };
    if (std.mem.eql(u8, spec, "null")) return .{ .kind = .null_stream };
    if (std.mem.eql(u8, spec, "pty") or std.mem.startsWith(u8, spec, "pty:")) {
        var s: StdioSpec = .{ .kind = .pty };
        if (std.mem.startsWith(u8, spec, "pty:")) {
            var it = std.mem.splitScalar(u8, spec[4..], ',');
            if (it.next()) |c_str| {
                const c = std.fmt.parseInt(u32, std.mem.trim(u8, c_str, " \t"), 10) catch 80;
                if (c > 0) s.pty_cols = c;
            }
            if (it.next()) |r_str| {
                const r = std.fmt.parseInt(u32, std.mem.trim(u8, r_str, " \t"), 10) catch 24;
                if (r > 0) s.pty_rows = r;
            }
            if (it.next()) |t_str| {
                if (t_str.len > 0) s.pty_term = t_str;
            }
        }
        return s;
    }
    if (std.mem.startsWith(u8, spec, "fd:")) {
        const h = std.fmt.parseInt(u64, std.mem.trim(u8, spec[3..], " \t"), 10) catch 0;
        return .{ .kind = .fd, .fd_handle = h };
    }
    return .{ .kind = .inherit };
}

/// Parses the NUL-delimited Rusticated `process_spawn` configuration buffer,
/// matching `pal/windows/proc_tty.zig`'s exact wire grammar.
pub fn parseSpawnConfig(arena: *arena_mod.PalArena, cfg: []const u8) ?SpawnConfig {
    var out: SpawnConfig = .{};
    var it = std.mem.splitScalar(u8, cfg, 0);
    const prog = it.next() orelse return null;
    if (prog.len == 0) return null;
    out.program = prog;

    // 1. args (NUL-terminated until empty string)
    while (it.next()) |arg| {
        if (arg.len == 0) break;
        if (!out.args.append(arena, arg)) {
            out.deinit(arena);
            return null;
        }
    }
    // 2. env (NUL-terminated until empty string)
    while (it.next()) |ev| {
        if (ev.len == 0) break;
        if (!out.env_vars.append(arena, ev)) {
            out.deinit(arena);
            return null;
        }
    }
    // 3. optional cwd (1 NUL-terminated string; may have 1 extra trailing NUL)
    if (it.next()) |c| {
        out.cwd = c;
        if (c.len > 0) {
            if (it.peek()) |nxt| {
                if (nxt.len == 0) _ = it.next();
            }
        }
    }
    // 4. optional stdio specs (up to 3)
    while (it.next()) |spec| {
        if (spec.len == 0) break;
        if (out.stdio_count < 3) {
            out.stdio[out.stdio_count] = parseStdioSpec(spec);
            out.stdio_count += 1;
        }
    }
    // When no stdio section is provided, default to pipes (matching PAL `processSpawn`).
    if (out.stdio_count == 0) {
        out.stdio = .{ .{ .kind = .pipe }, .{ .kind = .pipe }, .{ .kind = .pipe } };
    }
    return out;
}

pub fn isBuiltinShellProgram(prog: []const u8) bool {
    return std.mem.eql(u8, prog, "sh") or
        std.mem.eql(u8, prog, "bash") or
        pathEqlPosix(prog, "/bin/sh") or
        pathEqlPosix(prog, "/bin/bash") or
        pathEqlPosix(prog, "/usr/bin/sh") or
        pathEqlPosix(prog, "/usr/bin/bash") or
        pathEqlPosix(prog, "/.mohabbat/bin/sh") or
        pathEqlPosix(prog, "/.mohabbat/bin/bash");
}

fn pathEqlPosix(prog: []const u8, target: []const u8) bool {
    if (prog.len != target.len) return false;
    for (0..prog.len) |i| {
        if (target[i] == '/') {
            if (prog[i] != '/' and prog[i] != '\\') return false;
        } else if (prog[i] != target[i]) {
            return false;
        }
    }
    return true;
}

pub fn isBuiltinNodeProgram(prog: []const u8) bool {
    return std.mem.eql(u8, prog, "node") or
        pathEqlPosix(prog, "/bin/node") or
        pathEqlPosix(prog, "/usr/bin/node") or
        pathEqlPosix(prog, "/.mohabbat/bin/node") or
        std.mem.eql(u8, prog, "npm") or
        pathEqlPosix(prog, "/bin/npm") or
        pathEqlPosix(prog, "/usr/bin/npm") or
        pathEqlPosix(prog, "/.mohabbat/bin/npm") or
        std.mem.eql(u8, prog, "npx") or
        pathEqlPosix(prog, "/bin/npx") or
        pathEqlPosix(prog, "/usr/bin/npx") or
        pathEqlPosix(prog, "/.mohabbat/bin/npx");
}

const ProbeState = enum(u8) {
    opening = 0,
    reading_hdr = 1,
    reading_elf = 2,
    opening_interp = 3,
    reading_interp = 4,
    done = 5,
};

const AsyncSpawnProbe = struct {
    state: ProbeState = .opening,
    is_script: bool = false,
    ov: pal_abi.Overlapped = .{},
    parent_ov: *pal_abi.ProcessSpawnOverlapped,
    cfg_copy: []u8 = &.{},
    prog_len: usize = 0,
    file_handle: u64 = 0,
    hdr: [128]u8 = @splat(0),
    chunk: [16384]u8 = undefined,
    elf_buf: arena_mod.PalVec(u8) = .{},
    interp_path: [256]u8 = @splat(0),
    interp_buf: arena_mod.PalVec(u8) = .{},

    fn deinit(self: *AsyncSpawnProbe, arena: *arena_mod.PalArena) void {
        self.interp_buf.deinit(arena);
        self.elf_buf.deinit(arena);
        arena.freeSlice(self.cfg_copy);
    }
};

const ExtState = enum(u8) {
    none = 0,
    spawning = 1,
    running = 2,
};

const ExternalSubproc = struct {
    state: ExtState = .none,
    spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped),
    cfg_buf: arena_mod.PalVec(u8) = .{},
    stdin_data: arena_mod.PalVec(u8) = .{},
    child_h: u64 = 0,
    in_h: u64 = 0,
    out_h: u64 = 0,
    err_h: u64 = 0,
    in_ov: pal_abi.Overlapped = .{},
    out_ov: pal_abi.Overlapped = .{},
    err_ov: pal_abi.Overlapped = .{},
    wait_ov: pal_abi.Overlapped = .{},
    out_buf: [2048]u8 = undefined,
    err_buf: [2048]u8 = undefined,
    in_off: usize = 0,
    in_pending: bool = false,
    out_pending: bool = false,
    err_pending: bool = false,
    wait_pending: bool = false,
    out_done: bool = false,
    err_done: bool = false,
    wait_done: bool = false,
    exit_code: i32 = 0,

    fn deinit(self: *ExternalSubproc, arena: *arena_mod.PalArena) void {
        self.cfg_buf.deinit(arena);
        self.stdin_data.deinit(arena);
    }

    fn reset(self: *ExternalSubproc) void {
        self.state = .none;
        self.spawn_ov = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        self.cfg_buf.items.len = 0;
        self.stdin_data.items.len = 0;
        self.child_h = 0;
        self.in_h = 0;
        self.out_h = 0;
        self.err_h = 0;
        self.in_ov = .{};
        self.out_ov = .{};
        self.err_ov = .{};
        self.wait_ov = .{};
        self.in_off = 0;
        self.in_pending = false;
        self.out_pending = false;
        self.err_pending = false;
        self.wait_pending = false;
        self.out_done = false;
        self.err_done = false;
        self.wait_done = false;
        self.exit_code = 0;
    }
};

const BashVfsOpKind = enum(u8) {
    none = 0,
    read_open = 1,
    read_chunk = 2,
    write_open = 3,
    write_chunk = 4,
    stat_op = 5,
};

const BashPendingVfs = struct {
    kind: BashVfsOpKind = .none,
    ov: pal_abi.Overlapped = .{},
    file_h: u64 = 0,
    data_buf: arena_mod.PalVec(u8) = .{},
    write_off: usize = 0,
    chunk: [4096]u8 = undefined,
    stat_out: pal_abi.AbiStat = .{},

    fn deinit(self: *BashPendingVfs, arena: *arena_mod.PalArena) void {
        self.data_buf.deinit(arena);
    }

    fn reset(self: *BashPendingVfs) void {
        self.kind = .none;
        self.ov = .{};
        self.file_h = 0;
        self.data_buf.items.len = 0;
        self.write_off = 0;
        self.stat_out = .{};
    }
};

const ChildBashProc = struct {
    rt: bash_runtime.BashRuntime,
    session: bash_runtime.BashSession = undefined,
    session_inited: bool = false,
    vfs_op: BashPendingVfs = .{},
    vio: *virtual_io.VirtualIoTable,
    arena: *arena_mod.PalArena,
    abi: *const pal_abi.PalAbiTable,
    in_read_h: u64 = 0,
    out_write_h: u64 = 0,
    err_write_h: u64 = 0,
    in_pal_h: u64 = 0,
    out_pal_h: u64 = 0,
    err_pal_h: u64 = 0,
    inherited_pal_fds: [3]u64 = .{ 0, 0, 0 },
    deferred_close: [3]bool = .{ false, false, false },
    out_null: bool = false,
    err_null: bool = false,
    pending_writes: arena_mod.PalVec(*PendingPalWrite) = .{},
    free_writes: ?*PendingPalWrite = null,
    interactive: bool = false,
    input_eof: bool = false,
    pending_input: arena_mod.PalVec(u8) = .{},
    read_ov: pal_abi.Overlapped = .{},
    read_pending: bool = false,
    read_chunk: [4096]u8 = undefined,
    has_pending_ext: bool = false,
    pending_ext_argv: arena_mod.PalVec([]u8) = .{},
    pending_ext_stdin: arena_mod.PalVec(u8) = .{},
    ext: ExternalSubproc = .{},
    exited: bool = false,
    exit_code: i32 = 0,
    wait_ov: ?*pal_abi.Overlapped = null,
    finished_notified: bool = false,

    fn initSession(self: *ChildBashProc) void {
        self.session = bash_runtime.BashSession.init(self.arena, &self.rt, .{
            .ctx = self,
            .start_exec_fn = onSessionStartExec,
            .start_read_fn = onSessionStartRead,
            .start_write_fn = onSessionStartWrite,
            .start_stat_fn = onSessionStartStat,
            .flush_output_fn = onSessionFlushOutput,
        });
        self.session_inited = true;
    }

    fn clearPendingExt(self: *ChildBashProc, arena: *arena_mod.PalArena) void {
        for (self.pending_ext_argv.items) |a| arena.freeSlice(a);
        self.pending_ext_argv.items.len = 0;
        self.pending_ext_stdin.items.len = 0;
        self.has_pending_ext = false;
    }

    fn deinit(self: *ChildBashProc, arena: *arena_mod.PalArena) void {
        if (self.session_inited) self.session.deinit();
        if (self.vfs_op.file_h != 0 and self.vfs_op.file_h != self.in_pal_h) self.abi.handle_close(self.vfs_op.file_h);
        self.vfs_op.deinit(arena);
        self.clearPendingExt(arena);
        self.pending_ext_argv.deinit(arena);
        self.pending_ext_stdin.deinit(arena);
        for (self.pending_writes.items) |pw| {
            pw.freePayload(arena);
            arena.destroy(pw);
        }
        self.pending_writes.deinit(arena);
        while (self.free_writes) |pw| {
            const nxt = pw.next_free;
            arena.destroy(pw);
            self.free_writes = nxt;
        }
        self.ext.deinit(arena);
        self.pending_input.deinit(arena);
        self.rt.deinit();
    }

    fn submitPalWrite(self: *ChildBashProc, h: u64, data: []const u8) void {
        const pw = PendingPalWrite.acquire(self.arena, &self.free_writes, data) orelse return;
        if (!self.pending_writes.append(self.arena, pw)) {
            pw.release(self.arena, &self.free_writes);
            return;
        }
        self.abi.write(&pw.ov, h, pw.payloadPtr(), pw.len);
    }

    fn drainCompletedWrites(self: *ChildBashProc) void {
        if (self.pending_writes.items.len == 0) return;
        var i: usize = 0;
        while (i < self.pending_writes.items.len) {
            const pw = self.pending_writes.items[i];
            if ((@atomicLoad(u32, &pw.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                pw.release(self.arena, &self.free_writes);
                const last = self.pending_writes.items.len - 1;
                self.pending_writes.items[i] = self.pending_writes.items[last];
                self.pending_writes.items.len = last;
            } else {
                i += 1;
            }
        }
    }

    fn onSessionStartExec(ctx: ?*anyopaque, argv: []const []const u8, stdin_bytes: []const u8) bool {
        const self: *ChildBashProc = @ptrCast(@alignCast(ctx.?));
        self.clearPendingExt(self.arena);
        for (argv) |arg| {
            const dup = self.arena.allocSlice(u8, arg.len) orelse return false;
            @memcpy(dup, arg);
            if (!self.pending_ext_argv.append(self.arena, dup)) {
                self.arena.freeSlice(dup);
                return false;
            }
        }
        _ = self.pending_ext_stdin.appendSlice(self.arena, stdin_bytes);
        self.has_pending_ext = true;
        return true;
    }

    fn onSessionFlushOutput(ctx: ?*anyopaque, out_bytes: []const u8, err_bytes: []const u8) void {
        const self: *ChildBashProc = @ptrCast(@alignCast(ctx.?));
        self.flushOutputs(out_bytes, err_bytes);
    }

    fn onSessionStartRead(
        ctx: ?*anyopaque,
        path: []const u8,
        out_buf: *arena_mod.PalVec(u8),
        ok_out: *bool,
    ) bash_runtime.AsyncOpResult {
        const self: *ChildBashProc = @ptrCast(@alignCast(ctx.?));
        self.vfs_op.reset();
        if (std.mem.eql(u8, path, "/dev/stdin") and self.in_pal_h != 0) {
            self.vfs_op.file_h = self.in_pal_h;
            self.vfs_op.kind = .read_chunk;
            self.abi.read(&self.vfs_op.ov, self.in_pal_h, &self.vfs_op.chunk, self.vfs_op.chunk.len);
            if (!self.pumpVfsOpSync(out_buf, ok_out, null)) return .pending;
            return .completed;
        }
        self.vfs_op.kind = .read_open;
        self.abi.path_open(&self.vfs_op.ov, path.ptr, path.len, 0);
        if (!self.pumpVfsOpSync(out_buf, ok_out, null)) return .pending;
        return .completed;
    }

    fn onSessionStartWrite(
        ctx: ?*anyopaque,
        path: []const u8,
        data: []const u8,
        append: bool,
        ok_out: *bool,
    ) bash_runtime.AsyncOpResult {
        const self: *ChildBashProc = @ptrCast(@alignCast(ctx.?));
        self.vfs_op.reset();
        if (data.len > 0) _ = self.vfs_op.data_buf.appendSlice(self.arena, data);
        const flags: u32 = 1 | pal_abi.OPEN_FLAG_CREATE | (if (append) pal_abi.OPEN_FLAG_APPEND else pal_abi.OPEN_FLAG_TRUNC);
        self.vfs_op.kind = .write_open;
        self.abi.path_open(&self.vfs_op.ov, path.ptr, path.len, flags);
        if (!self.pumpVfsOpSync(null, ok_out, null)) return .pending;
        return .completed;
    }

    fn onSessionStartStat(
        ctx: ?*anyopaque,
        path: []const u8,
        out_stat: *bash_runtime.StatFileResult,
    ) bash_runtime.AsyncOpResult {
        const self: *ChildBashProc = @ptrCast(@alignCast(ctx.?));
        self.vfs_op.reset();
        self.vfs_op.kind = .stat_op;
        self.abi.path_stat(&self.vfs_op.ov, path.ptr, path.len, 0, @ptrCast(&self.vfs_op.stat_out), @sizeOf(pal_abi.AbiStat));
        var dummy_ok: bool = false;
        if (!self.pumpVfsOpSync(null, &dummy_ok, out_stat)) return .pending;
        return .completed;
    }

    /// Advances `self.vfs_op` while `ov` completes synchronously. Returns `true`
    /// if the entire VFS op finished immediately, or `false` if an `Overlapped`
    /// is still pending (caller parks the fiber and `pollVfsOp` resumes it).
    fn pumpVfsOpSync(
        self: *ChildBashProc,
        sync_read_out: ?*arena_mod.PalVec(u8),
        ok_out: ?*bool,
        stat_out: ?*bash_runtime.StatFileResult,
    ) bool {
        while (self.vfs_op.kind != .none) {
            if ((@atomicLoad(u32, &self.vfs_op.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) {
                return false;
            }
            switch (self.vfs_op.kind) {
                .none => return true,
                .read_open => {
                    if (self.vfs_op.ov.@"error" != 0) {
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = false else self.session.resumeVfsRead(false, &.{});
                        return true;
                    }
                    self.vfs_op.file_h = self.vfs_op.ov.result_ext;
                    self.vfs_op.ov = .{};
                    self.vfs_op.kind = .read_chunk;
                    self.abi.read(&self.vfs_op.ov, self.vfs_op.file_h, &self.vfs_op.chunk, self.vfs_op.chunk.len);
                },
                .read_chunk => {
                    if (self.vfs_op.ov.@"error" != 0) {
                        if (self.vfs_op.file_h != 0 and self.vfs_op.file_h != self.in_pal_h) self.abi.handle_close(self.vfs_op.file_h);
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = false else self.session.resumeVfsRead(false, &.{});
                        return true;
                    }
                    const n: usize = @intCast(@min(self.vfs_op.ov.result_ext, self.vfs_op.chunk.len));
                    if (n == 0) {
                        if (self.vfs_op.file_h != 0 and self.vfs_op.file_h != self.in_pal_h) self.abi.handle_close(self.vfs_op.file_h);
                        if (sync_read_out) |dst| {
                            if (self.vfs_op.data_buf.items.len > 0) _ = dst.appendSlice(self.arena, self.vfs_op.data_buf.items);
                            if (ok_out) |p| p.* = true;
                        } else {
                            self.session.resumeVfsRead(true, self.vfs_op.data_buf.items);
                        }
                        self.vfs_op.reset();
                        return true;
                    }
                    _ = self.vfs_op.data_buf.appendSlice(self.arena, self.vfs_op.chunk[0..n]);
                    self.vfs_op.ov = .{};
                    self.abi.read(&self.vfs_op.ov, self.vfs_op.file_h, &self.vfs_op.chunk, self.vfs_op.chunk.len);
                },
                .write_open => {
                    if (self.vfs_op.ov.@"error" != 0) {
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = false else self.session.resumeVfsWrite(false);
                        return true;
                    }
                    self.vfs_op.file_h = self.vfs_op.ov.result_ext;
                    if (self.vfs_op.data_buf.items.len == 0) {
                        self.abi.handle_close(self.vfs_op.file_h);
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = true else self.session.resumeVfsWrite(true);
                        return true;
                    }
                    self.vfs_op.ov = .{};
                    self.vfs_op.kind = .write_chunk;
                    self.abi.write(&self.vfs_op.ov, self.vfs_op.file_h, self.vfs_op.data_buf.items.ptr, self.vfs_op.data_buf.items.len);
                },
                .write_chunk => {
                    if (self.vfs_op.ov.@"error" != 0) {
                        self.abi.handle_close(self.vfs_op.file_h);
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = false else self.session.resumeVfsWrite(false);
                        return true;
                    }
                    const n: usize = @intCast(self.vfs_op.ov.result_ext);
                    self.vfs_op.write_off += n;
                    if (n > 0 and self.vfs_op.write_off < self.vfs_op.data_buf.items.len) {
                        const rem = self.vfs_op.data_buf.items[self.vfs_op.write_off..];
                        self.vfs_op.ov = .{};
                        self.abi.write(&self.vfs_op.ov, self.vfs_op.file_h, rem.ptr, rem.len);
                    } else {
                        self.abi.handle_close(self.vfs_op.file_h);
                        self.vfs_op.reset();
                        if (ok_out) |p| p.* = true else self.session.resumeVfsWrite(true);
                        return true;
                    }
                },
                .stat_op => {
                    var res: bash_runtime.StatFileResult = .{};
                    if (self.vfs_op.ov.@"error" == 0) {
                        res = .{
                            .exists = true,
                            .is_dir = (self.vfs_op.stat_out.kind == pal_abi.STAT_KIND_DIR),
                            .size = self.vfs_op.stat_out.size,
                        };
                    }
                    self.vfs_op.reset();
                    if (stat_out) |p| p.* = res else self.session.resumeVfsStat(res);
                    return true;
                },
            }
        }
        return true;
    }

    fn pollVfsOp(self: *ChildBashProc) bool {
        if (self.vfs_op.kind == .none) return false;
        return self.pumpVfsOpSync(null, null, null);
    }

    fn flushOutputs(self: *ChildBashProc, out_bytes: []const u8, err_bytes: []const u8) void {
        if (out_bytes.len > 0 and !self.out_null) {
            if (self.out_write_h != 0) {
                var tmp_ov: pal_abi.Overlapped = .{};
                _ = self.vio.write(self.arena, &tmp_ov, self.out_write_h, out_bytes);
            } else if (self.out_pal_h != 0) {
                self.submitPalWrite(self.out_pal_h, out_bytes);
            }
        }
        if (err_bytes.len > 0 and !self.err_null) {
            if (self.err_write_h != 0) {
                var tmp_ov: pal_abi.Overlapped = .{};
                _ = self.vio.write(self.arena, &tmp_ov, self.err_write_h, err_bytes);
            } else if (self.err_pal_h != 0) {
                self.submitPalWrite(self.err_pal_h, err_bytes);
            }
        }
    }

    /// Finds the earliest line boundary in `pending_input` that forms a complete
    /// (or empty/syntax-error) shell command so multi-line scripts can suspend
    /// cleanly on an async external command and resume with subsequent lines.
    fn nextCompleteEnd(self: *ChildBashProc, allow_eof_chunk: bool) ?usize {
        const buf = self.pending_input.items;
        if (buf.len == 0) return null;
        var pos: usize = 0;
        while (pos < buf.len) {
            const nl = std.mem.indexOfScalarPos(u8, buf, pos, '\n') orelse break;
            const end = nl + 1;
            if (bash_parser.checkCompleteness(self.arena, buf[0..end]) != .incomplete) {
                return end;
            }
            pos = end;
        }
        if (allow_eof_chunk) return buf.len;
        return null;
    }

    fn consumeInputPrefix(self: *ChildBashProc, end: usize) void {
        const rem = self.pending_input.items.len - end;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.pending_input.items[0..rem], self.pending_input.items[end..]);
        }
        self.pending_input.items.len = rem;
    }
};

const ChildEntry = union(enum) {
    linux: *ChildLinuxProc,
    bash: *ChildBashProc,
    js: *ChildJsProc,
};

const PendingPalWrite = struct {
    const INLINE_CAP: usize = 256;

    next_free: ?*PendingPalWrite = null,
    ov: pal_abi.Overlapped = .{},
    inline_buf: [INLINE_CAP]u8 = undefined,
    heap_buf: []u8 = &.{},
    len: usize = 0,

    fn acquire(arena: *arena_mod.PalArena, free_list: *?*PendingPalWrite, data: []const u8) ?*PendingPalWrite {
        const pw = if (free_list.*) |f| blk: {
            free_list.* = f.next_free;
            break :blk f;
        } else (arena.create(PendingPalWrite) orelse return null);
        pw.next_free = null;
        pw.ov = .{};
        pw.len = data.len;
        if (data.len <= INLINE_CAP) {
            if (data.len > 0) @memcpy(pw.inline_buf[0..data.len], data);
            pw.heap_buf = &.{};
        } else {
            const copy = arena.allocSlice(u8, data.len) orelse {
                pw.next_free = free_list.*;
                free_list.* = pw;
                return null;
            };
            @memcpy(copy, data);
            pw.heap_buf = copy;
        }
        return pw;
    }

    inline fn payloadPtr(self: *const PendingPalWrite) [*]const u8 {
        return if (self.heap_buf.len > 0) self.heap_buf.ptr else &self.inline_buf;
    }

    inline fn freePayload(self: *PendingPalWrite, arena: *arena_mod.PalArena) void {
        if (self.heap_buf.len > 0) {
            arena.freeSlice(self.heap_buf);
            self.heap_buf = &.{};
        }
    }

    inline fn release(self: *PendingPalWrite, arena: *arena_mod.PalArena, free_list: *?*PendingPalWrite) void {
        self.freePayload(arena);
        self.next_free = free_list.*;
        free_list.* = self;
    }
};

const ChildJsProc = struct {
    guest: *js_node.NodeGuest,
    vio: *virtual_io.VirtualIoTable,
    arena: *arena_mod.PalArena,
    abi: *const pal_abi.PalAbiTable,
    in_read_h: u64 = 0,
    out_write_h: u64 = 0,
    err_write_h: u64 = 0,
    in_pal_h: u64 = 0,
    out_pal_h: u64 = 0,
    err_pal_h: u64 = 0,
    inherited_pal_fds: [3]u64 = .{ 0, 0, 0 },
    deferred_close: [3]bool = .{ false, false, false },
    out_null: bool = false,
    err_null: bool = false,
    pending_writes: arena_mod.PalVec(*PendingPalWrite) = .{},
    free_writes: ?*PendingPalWrite = null,
    wait_ov: ?*pal_abi.Overlapped = null,
    finished_notified: bool = false,

    fn submitPalWrite(self: *ChildJsProc, h: u64, data: []const u8) void {
        const pw = PendingPalWrite.acquire(self.arena, &self.free_writes, data) orelse return;
        if (!self.pending_writes.append(self.arena, pw)) {
            pw.release(self.arena, &self.free_writes);
            return;
        }
        self.abi.write(&pw.ov, h, pw.payloadPtr(), pw.len);
    }

    fn drainCompletedWrites(self: *ChildJsProc) void {
        if (self.pending_writes.items.len == 0) return;
        var i: usize = 0;
        while (i < self.pending_writes.items.len) {
            const pw = self.pending_writes.items[i];
            const flags = @atomicLoad(u32, &pw.ov.flags, .acquire);
            if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                pw.release(self.arena, &self.free_writes);
                const last = self.pending_writes.items.len - 1;
                self.pending_writes.items[i] = self.pending_writes.items[last];
                self.pending_writes.items.len = last;
            } else {
                i += 1;
            }
        }
    }

    fn onJsOutput(ctx: ?*anyopaque, is_stderr: bool, data: []const u8) void {
        const self: *ChildJsProc = @ptrCast(@alignCast(ctx.?));
        if (data.len == 0) return;
        if (is_stderr) {
            if (self.err_null) return;
            if (self.err_write_h != 0) {
                var tmp_ov: pal_abi.Overlapped = .{};
                _ = self.vio.write(self.arena, &tmp_ov, self.err_write_h, data);
                return;
            }
            if (self.err_pal_h != 0) {
                self.submitPalWrite(self.err_pal_h, data);
                return;
            }
        } else {
            if (self.out_null) return;
            if (self.out_write_h != 0) {
                var tmp_ov: pal_abi.Overlapped = .{};
                _ = self.vio.write(self.arena, &tmp_ov, self.out_write_h, data);
                return;
            }
            if (self.out_pal_h != 0) {
                self.submitPalWrite(self.out_pal_h, data);
                return;
            }
        }
    }

    fn onJsStdinRead(ctx: ?*anyopaque, ov: *pal_abi.Overlapped, out: []u8) bool {
        const self: *ChildJsProc = @ptrCast(@alignCast(ctx.?));
        if (self.in_read_h != 0) return self.vio.read(self.arena, ov, self.in_read_h, out);
        if (self.in_pal_h != 0) {
            self.abi.read(ov, self.in_pal_h, out.ptr, out.len);
            return true;
        }
        return false;
    }
};

const ChildLinuxProc = struct {
    guest: linux_abi.LinuxGuest,
    vio: *virtual_io.VirtualIoTable,
    arena: *arena_mod.PalArena,
    in_read_h: u64 = 0,
    out_write_h: u64 = 0,
    err_write_h: u64 = 0,
    inherited_pal_fds: [3]u64 = .{ 0, 0, 0 },
    deferred_close: [3]bool = .{ false, false, false },
    wait_ov: ?*pal_abi.Overlapped = null,
    finished_notified: bool = false,

    fn onGuestWrite(ctx: ?*anyopaque, fd: u32, data: []const u8) isize {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        const h = if (fd == 2) self.err_write_h else self.out_write_h;
        if (h == 0) return @intCast(data.len);
        var tmp_ov: pal_abi.Overlapped = .{};
        _ = self.vio.write(self.arena, &tmp_ov, h, data);
        return @intCast(data.len);
    }

    fn onGuestRead(ctx: ?*anyopaque, fd: u32, out: []u8) isize {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        if (fd != 0 or self.in_read_h == 0) return 0;
        return self.vio.tryRead(self.in_read_h, out);
    }

    fn onGuestReadAsync(ctx: ?*anyopaque, ov: *pal_abi.Overlapped, out: []u8) bool {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        if (self.in_read_h == 0) return false;
        return self.vio.read(self.arena, ov, self.in_read_h, out);
    }
};

pub const ChildProcManager = struct {
    vio: virtual_io.VirtualIoTable = .{},
    probes: arena_mod.PalVec(*AsyncSpawnProbe) = .{},
    children: arena_mod.PalVec(?ChildEntry) = .{},
    jit_cache: ?*jit_code_cache.JitCodeCache = null,
    did_progress: bool = false,

    pub fn deinit(self: *ChildProcManager, arena: *arena_mod.PalArena) void {
        for (self.probes.items) |p| {
            p.deinit(arena);
            arena.destroy(p);
        }
        self.probes.deinit(arena);
        for (self.children.items) |slot| {
            if (slot) |entry| {
                switch (entry) {
                    .linux => |c| {
                        c.guest.deinit();
                        arena.destroy(c);
                    },
                    .bash => |b| {
                        b.deinit(arena);
                        arena.destroy(b);
                    },
                    .js => |j| {
                        for (j.pending_writes.items) |pw| {
                            pw.freePayload(arena);
                            arena.destroy(pw);
                        }
                        j.pending_writes.deinit(arena);
                        while (j.free_writes) |pw| {
                            const nxt = pw.next_free;
                            arena.destroy(pw);
                            j.free_writes = nxt;
                        }
                        j.guest.deinit();
                        arena.destroy(j);
                    },
                }
            }
        }
        self.children.deinit(arena);
        self.vio.deinit(arena);
    }

    /// Starts an asynchronous header probe for `cfg`; routes `/bin/sh` / `/bin/bash`
    /// directly to the in-engine Hourglass Bash frontend, and falls back to
    /// `abi.process_spawn` if the program cannot be opened directly.
    pub fn submitSpawn(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        parent_ov: *pal_abi.ProcessSpawnOverlapped,
        cfg: []const u8,
    ) void {
        const nul = std.mem.indexOfScalar(u8, cfg, 0) orelse cfg.len;
        const prog = cfg[0..nul];
        if (isBuiltinShellProgram(prog)) {
            self.launchBashChild(arena, abi, parent_ov, cfg, null);
            return;
        }
        if (isBuiltinNodeProgram(prog)) {
            self.launchJsChild(arena, abi, parent_ov, cfg);
            return;
        }
        // Fast path: only probe paths containing '/' or '\' (bare names go straight to OS PATH).
        const has_sep = (std.mem.indexOfScalar(u8, prog, '/') != null) or (std.mem.indexOfScalar(u8, prog, '\\') != null);
        if (!has_sep or prog.len == 0) {
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        }
        const probe = arena.create(AsyncSpawnProbe) orelse {
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        };
        const cfg_copy = arena.allocSlice(u8, cfg.len) orelse {
            arena.destroy(probe);
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        };
        @memcpy(cfg_copy, cfg);
        probe.* = .{
            .state = .opening,
            .parent_ov = parent_ov,
            .cfg_copy = cfg_copy,
            .prog_len = prog.len,
        };
        if (!self.probes.append(arena, probe)) {
            probe.deinit(arena);
            arena.destroy(probe);
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        }
        abi.path_open(&probe.ov, cfg_copy.ptr, prog.len, 0);
        self.poll(arena, abi);
    }

    pub fn submitWait(self: *ChildProcManager, ov: *pal_abi.Overlapped, child_handle: u64) bool {
        if ((child_handle & virtual_io.HANDLE_TAG_MASK) != virtual_io.CHILD_PROC_TAG) return false;
        const idx: usize = @intCast(child_handle & virtual_io.HANDLE_INDEX_MASK);
        if (idx >= self.children.items.len) {
            virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        }
        const entry = self.children.items[idx] orelse {
            virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        };
        switch (entry) {
            .linux => |c| {
                if (c.guest.exited) {
                    virtual_io.completeOverlapped(ov, 0, 0, @as(u64, @as(u32, @bitCast(c.guest.exit_code))));
                } else {
                    c.wait_ov = ov;
                }
            },
            .bash => |b| {
                if (b.exited) {
                    virtual_io.completeOverlapped(ov, 0, 0, @as(u64, @as(u32, @bitCast(b.exit_code))));
                } else {
                    b.wait_ov = ov;
                }
            },
            .js => |j| {
                if (j.guest.exited) {
                    virtual_io.completeOverlapped(ov, 0, 0, @as(u64, @as(u32, @bitCast(j.guest.exit_code))));
                } else {
                    j.wait_ov = ov;
                }
            },
        }
        return true;
    }

    /// If `h` is a host PAL handle inherited by a running in-process child via
    /// `fd:<tok>`, defers closing `h` until the child exits (preventing premature
    /// EBADF when the parent closes its end of a pipe right after `process_spawn`).
    pub fn deferCloseIfChildFd(self: *ChildProcManager, h: u64) bool {
        if (h < 3) return false;
        for (self.children.items) |slot| {
            const entry = slot orelse continue;
            switch (entry) {
                .linux => |c| {
                    if (c.guest.exited) continue;
                    var matched = false;
                    for (0..3) |s_i| {
                        if (c.inherited_pal_fds[s_i] == h) {
                            c.deferred_close[s_i] = true;
                            matched = true;
                        }
                    }
                    if (matched) return true;
                },
                .bash => |b| {
                    if (b.exited and b.finished_notified) continue;
                    var matched = false;
                    for (0..3) |s_i| {
                        if (b.inherited_pal_fds[s_i] == h) {
                            b.deferred_close[s_i] = true;
                            matched = true;
                        }
                    }
                    if (matched) return true;
                },
                .js => |j| {
                    if (j.guest.exited and j.finished_notified) continue;
                    var matched = false;
                    for (0..3) |s_i| {
                        if (j.inherited_pal_fds[s_i] == h) {
                            j.deferred_close[s_i] = true;
                            matched = true;
                        }
                    }
                    if (matched) return true;
                },
            }
        }
        return false;
    }

    pub fn closeHandle(self: *ChildProcManager, arena: *arena_mod.PalArena, h: u64) bool {
        if (!virtual_io.isVirtualHandle(h)) return false;
        if ((h & virtual_io.HANDLE_TAG_MASK) == virtual_io.CHILD_PROC_TAG) {
            const idx: usize = @intCast(h & virtual_io.HANDLE_INDEX_MASK);
            if (idx < self.children.items.len) {
                if (self.children.items[idx]) |entry| {
                    switch (entry) {
                        .linux => |c| {
                            if (c.guest.exited) {
                                c.guest.deinit();
                                arena.destroy(c);
                                self.children.items[idx] = null;
                            }
                        },
                        .bash => |b| {
                            if (b.exited) {
                                b.deinit(arena);
                                arena.destroy(b);
                                self.children.items[idx] = null;
                            }
                        },
                        .js => |j| {
                            if (j.guest.exited) {
                                j.guest.deinit();
                                arena.destroy(j);
                                self.children.items[idx] = null;
                            }
                        },
                    }
                }
            }
            return true;
        }
        return self.vio.close(arena, h);
    }

    fn launchBashChild(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        parent_ov: *pal_abi.ProcessSpawnOverlapped,
        cfg: []const u8,
        script_override: ?[]const u8,
    ) void {
        var parsed = parseSpawnConfig(arena, cfg) orelse {
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_INVALID, 0, 0);
            return;
        };
        defer parsed.deinit(arena);

        const child = arena.create(ChildBashProc) orelse {
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const cwd = if (parsed.cwd.len > 0) parsed.cwd else "/";
        const rt = bash_runtime.BashRuntime.init(arena, cwd) orelse {
            arena.destroy(child);
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        child.* = .{
            .rt = rt,
            .vio = &self.vio,
            .arena = arena,
            .abi = abi,
        };
        child.initSession();

        for (parsed.env_vars.items) |ev| {
            if (std.mem.indexOfScalar(u8, ev, '=')) |eq| {
                _ = child.rt.env.setVar(arena, ev[0..eq], ev[eq + 1 ..], true);
            }
        }

        if (script_override) |sc| {
            if (!child.pending_input.appendSlice(arena, sc)) {
                child.deinit(arena);
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            }
            child.interactive = false;
            child.input_eof = true;
            _ = child.rt.env.setPosArgs(arena, parsed.args.items);
        } else {
            // Parse shell option flags (e.g. `-c`, `-ec`, `-lc`, `-e -c`) before script arg.
            var arg_i: usize = 0;
            var has_c = false;
            while (arg_i < parsed.args.items.len) : (arg_i += 1) {
                const a = parsed.args.items[arg_i];
                if (a.len >= 2 and a[0] == '-' and a[1] != '-') {
                    for (a[1..]) |fl| {
                        if (fl == 'c') has_c = true;
                        if (fl == 'e') child.rt.env.errexit = true;
                        if (fl == 'u') child.rt.env.nounset = true;
                    }
                    if (has_c) {
                        arg_i += 1;
                        break;
                    }
                } else {
                    break;
                }
            }
            if (has_c and arg_i < parsed.args.items.len) {
                const sc = parsed.args.items[arg_i];
                if (!child.pending_input.appendSlice(arena, sc)) {
                    child.deinit(arena);
                    arena.destroy(child);
                    virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                    return;
                }
                child.interactive = false;
                child.input_eof = true;
                if (arg_i + 1 < parsed.args.items.len) {
                    if (bash_env.ShellEnv.dupBytes(arena, parsed.args.items[arg_i + 1])) |a0| {
                        arena.freeSlice(child.rt.env.arg0);
                        child.rt.env.arg0 = a0;
                    }
                }
                if (arg_i + 2 < parsed.args.items.len) {
                    _ = child.rt.env.setPosArgs(arena, parsed.args.items[arg_i + 2 ..]);
                }
            } else {
                child.interactive = true;
                child.input_eof = false;
            }
        }

        const child_h = virtual_io.CHILD_PROC_TAG | @as(u64, @intCast(self.children.items.len));
        var in_h_parent: u64 = 0;
        var out_h_parent: u64 = 0;
        var err_h_parent: u64 = 0;
        var pty_h_parent: u64 = 0;

        if (parsed.stdio_count == 1 and parsed.stdio[0].kind == .pty) {
            const in_pair = self.vio.createPipe(arena) orelse {
                child.deinit(arena);
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const out_pair = self.vio.createPipe(arena) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                child.deinit(arena);
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const pty_master = self.vio.createPtyMaster(arena, out_pair.read_h, in_pair.write_h) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                _ = self.vio.close(arena, out_pair.read_h);
                _ = self.vio.close(arena, out_pair.write_h);
                child.deinit(arena);
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            child.in_read_h = in_pair.read_h;
            child.out_write_h = out_pair.write_h;
            child.err_write_h = out_pair.write_h;
            pty_h_parent = pty_master;
            out_h_parent = pty_master;
        } else {
            for (0..3) |s_i| {
                const spec = parsed.stdio[s_i];
                if (spec.kind == .pipe) {
                    const pair = self.vio.createPipe(arena) orelse {
                        if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
                        if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
                        if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
                        if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
                        child.deinit(arena);
                        arena.destroy(child);
                        virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                        return;
                    };
                    if (s_i == 0) {
                        child.in_read_h = pair.read_h;
                        in_h_parent = pair.write_h;
                    } else if (s_i == 1) {
                        child.out_write_h = pair.write_h;
                        out_h_parent = pair.read_h;
                    } else {
                        child.err_write_h = pair.write_h;
                        err_h_parent = pair.read_h;
                    }
                } else if (spec.kind == .inherit) {
                    if (s_i == 1) child.out_pal_h = 1 else if (s_i == 2) child.err_pal_h = 2;
                } else if (spec.kind == .fd) {
                    child.inherited_pal_fds[s_i] = spec.fd_handle;
                    if (s_i == 0) child.in_pal_h = spec.fd_handle else if (s_i == 1) child.out_pal_h = spec.fd_handle else if (s_i == 2) child.err_pal_h = spec.fd_handle;
                } else if (spec.kind == .null_stream) {
                    if (s_i == 1) child.out_null = true else if (s_i == 2) child.err_null = true;
                }
            }
        }

        if (!self.children.append(arena, .{ .bash = child })) {
            if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
            if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
            if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
            if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
            if (child.err_write_h != 0) _ = self.vio.close(arena, child.err_write_h);
            if (err_h_parent != 0) _ = self.vio.close(arena, err_h_parent);
            child.deinit(arena);
            arena.destroy(child);
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }

        parent_ov.child_handle = child_h;
        parent_ov.in_handle = in_h_parent;
        parent_ov.out_handle = out_h_parent;
        parent_ov.err_handle = err_h_parent;
        parent_ov.pty_handle = pty_h_parent;
        virtual_io.completeOverlapped(&parent_ov.header, 0, 0, child_h);
        self.did_progress = true;
    }

    fn launchJsChild(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        parent_ov: *pal_abi.ProcessSpawnOverlapped,
        cfg: []const u8,
    ) void {
        const child = arena.create(ChildJsProc) orelse {
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const guest = js_node.NodeGuest.init(arena, abi, arena.backing, 8 * 1024 * 1024) orelse {
            arena.destroy(child);
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        child.* = .{
            .guest = guest,
            .vio = &self.vio,
            .arena = arena,
            .abi = abi,
        };
        guest.rt.output_ctx = child;
        guest.rt.output_fn = ChildJsProc.onJsOutput;

        var parsed = parseSpawnConfig(arena, cfg) orelse {
            guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_INVALID, 0, 0);
            return;
        };
        defer parsed.deinit(arena);

        const child_h = virtual_io.CHILD_PROC_TAG | @as(u64, @intCast(self.children.items.len));
        var in_h_parent: u64 = 0;
        var out_h_parent: u64 = 0;
        var err_h_parent: u64 = 0;
        var pty_h_parent: u64 = 0;

        if (parsed.stdio[0].kind == .pty or parsed.stdio[1].kind == .pty) {
            const in_pair = self.vio.createPipe(arena) orelse {
                guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const out_pair = self.vio.createPipe(arena) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const pty_master = self.vio.createPtyMaster(arena, out_pair.read_h, in_pair.write_h) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                _ = self.vio.close(arena, out_pair.read_h);
                _ = self.vio.close(arena, out_pair.write_h);
                guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            child.in_read_h = in_pair.read_h;
            child.out_write_h = out_pair.write_h;
            child.err_write_h = out_pair.write_h;
            pty_h_parent = pty_master;
            out_h_parent = pty_master;
            guest.stdin_is_tty = true;
            guest.tty_cols = parsed.stdio[0].pty_cols;
            guest.tty_rows = parsed.stdio[0].pty_rows;
            guest.stdin_ctx = child;
            guest.stdin_read_fn = ChildJsProc.onJsStdinRead;
        } else {
            switch (parsed.stdio[0].kind) {
                .pipe => {
                    if (self.vio.createPipe(arena)) |pp| {
                        in_h_parent = pp.write_h;
                        child.in_read_h = pp.read_h;
                    }
                    guest.stdin_is_tty = false;
                    guest.stdin_ctx = child;
                    guest.stdin_read_fn = ChildJsProc.onJsStdinRead;
                },
                .fd => {
                    child.in_pal_h = parsed.stdio[0].fd_handle;
                    child.inherited_pal_fds[0] = parsed.stdio[0].fd_handle;
                    guest.stdin_is_tty = (abi.fd_isatty(@truncate(parsed.stdio[0].fd_handle)) != 0);
                    guest.stdin_ctx = child;
                    guest.stdin_read_fn = ChildJsProc.onJsStdinRead;
                },
                .null_stream => {
                    guest.stdin_is_tty = false;
                    guest.stdin_ctx = child;
                    guest.stdin_read_fn = ChildJsProc.onJsStdinRead;
                },
                else => {},
            }
            switch (parsed.stdio[1].kind) {
                .pipe => {
                    if (self.vio.createPipe(arena)) |pp| {
                        out_h_parent = pp.read_h;
                        child.out_write_h = pp.write_h;
                    }
                },
                .fd => {
                    child.out_pal_h = parsed.stdio[1].fd_handle;
                    child.inherited_pal_fds[1] = parsed.stdio[1].fd_handle;
                },
                .inherit => child.out_pal_h = 1,
                .null_stream => child.out_null = true,
                .pty => {},
            }
            switch (parsed.stdio[2].kind) {
                .pipe => {
                    if (self.vio.createPipe(arena)) |pp| {
                        err_h_parent = pp.read_h;
                        child.err_write_h = pp.write_h;
                    }
                },
                .fd => {
                    child.err_pal_h = parsed.stdio[2].fd_handle;
                    child.inherited_pal_fds[2] = parsed.stdio[2].fd_handle;
                },
                .inherit => child.err_pal_h = 2,
                .null_stream => child.err_null = true,
                .pty => {},
            }
        }

        if (!self.children.append(arena, .{ .js = child })) {
            guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }

        var argv_buf: [64][]const u8 = undefined;
        argv_buf[0] = parsed.program;
        const extra = @min(parsed.args.items.len, argv_buf.len - 1);
        for (0..extra) |i| argv_buf[i + 1] = parsed.args.items[i];
        guest.start(argv_buf[0 .. 1 + extra], parsed.env_vars.items);
        child.drainCompletedWrites();
        if (guest.exited and child.pending_writes.items.len == 0) {
            child.finished_notified = true;
            if (child.in_read_h != 0) {
                _ = self.vio.close(arena, child.in_read_h);
                child.in_read_h = 0;
            }
            const closed_out = child.out_write_h;
            if (child.out_write_h != 0) {
                _ = self.vio.close(arena, child.out_write_h);
                child.out_write_h = 0;
            }
            if (child.err_write_h != 0) {
                if (child.err_write_h != closed_out) {
                    _ = self.vio.close(arena, child.err_write_h);
                }
                child.err_write_h = 0;
            }
        }

        parent_ov.child_handle = child_h;
        parent_ov.in_handle = in_h_parent;
        parent_ov.out_handle = out_h_parent;
        parent_ov.err_handle = err_h_parent;
        parent_ov.pty_handle = pty_h_parent;
        virtual_io.completeOverlapped(&parent_ov.header, 0, 0, child_h);
        self.did_progress = true;
    }

    fn launchElfChild(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        probe: *AsyncSpawnProbe,
    ) void {
        const child = arena.create(ChildLinuxProc) orelse {
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const guest = linux_abi.LinuxGuest.init(arena, arena.backing, 16 * 1024 * 1024) orelse {
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        child.* = .{
            .guest = guest,
            .vio = &self.vio,
            .arena = arena,
        };
        child.guest.abi = abi;
        child.guest.jit_cache = self.jit_cache;
        child.guest.write_ctx = child;
        child.guest.write_fn = ChildLinuxProc.onGuestWrite;
        child.guest.read_ctx = child;
        child.guest.read_fn = ChildLinuxProc.onGuestRead;
        child.guest.read_async_fn = ChildLinuxProc.onGuestReadAsync;

        var parsed = parseSpawnConfig(arena, probe.cfg_copy) orelse {
            child.guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_INVALID, 0, 0);
            return;
        };
        defer parsed.deinit(arena);

        var argv_buf: [64][]const u8 = undefined;
        var prog_posix_buf: [512]u8 = undefined;
        if (parsed.program.len > 0 and parsed.program[0] == '\\' and parsed.program.len <= prog_posix_buf.len) {
            for (parsed.program, 0..) |ch, pi| {
                prog_posix_buf[pi] = if (ch == '\\') '/' else ch;
            }
            argv_buf[0] = prog_posix_buf[0..parsed.program.len];
        } else {
            argv_buf[0] = parsed.program;
        }
        const extra = @min(parsed.args.items.len, argv_buf.len - 1);
        for (0..extra) |i| argv_buf[i + 1] = parsed.args.items[i];

        const interp_slice: ?[]const u8 = if (probe.interp_buf.items.len > 0) probe.interp_buf.items else null;
        if (child.guest.loadElfWithInterp(probe.elf_buf.items, interp_slice, argv_buf[0 .. 1 + extra], parsed.env_vars.items) != .none) {
            child.guest.deinit();
            arena.destroy(child);
            abi.process_spawn(&probe.parent_ov.header, probe.cfg_copy.ptr, probe.cfg_copy.len);
            return;
        }

        const child_h = virtual_io.CHILD_PROC_TAG | @as(u64, @intCast(self.children.items.len));
        var in_h_parent: u64 = 0;
        var out_h_parent: u64 = 0;
        var err_h_parent: u64 = 0;
        var pty_h_parent: u64 = 0;

        // `pty.Start` emits a single `pty:cols,rows,term` spec in `stdio[0]` covering all 3 FDs.
        if (parsed.stdio_count == 1 and parsed.stdio[0].kind == .pty) {
            const spec = parsed.stdio[0];
            child.guest.tty.is_tty = true;
            child.guest.tty.cols = @truncate(spec.pty_cols);
            child.guest.tty.rows = @truncate(spec.pty_rows);
            for (0..3) |s_i| {
                child.guest.fds[s_i] = .{ .kind = .stdio, .host_fd = s_i };
            }
            const in_pair = self.vio.createPipe(arena) orelse {
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const out_pair = self.vio.createPipe(arena) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const pty_master = self.vio.createPtyMaster(arena, out_pair.read_h, in_pair.write_h) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                _ = self.vio.close(arena, out_pair.read_h);
                _ = self.vio.close(arena, out_pair.write_h);
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            child.in_read_h = in_pair.read_h;
            child.out_write_h = out_pair.write_h;
            child.err_write_h = out_pair.write_h;
            pty_h_parent = pty_master;
            out_h_parent = pty_master;
        } else {
            // Wire child stdio FDs 0/1/2 according to SpawnConfig.stdio specs.
            for (0..3) |s_i| {
                const spec = parsed.stdio[s_i];
                switch (spec.kind) {
                    .pipe => {
                        const pair = self.vio.createPipe(arena) orelse {
                            if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
                            if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
                            if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
                            if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
                            child.guest.deinit();
                            arena.destroy(child);
                            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                            return;
                        };
                        if (s_i == 0) {
                            child.in_read_h = pair.read_h;
                            in_h_parent = pair.write_h;
                        } else if (s_i == 1) {
                            child.out_write_h = pair.write_h;
                            out_h_parent = pair.read_h;
                        } else {
                            child.err_write_h = pair.write_h;
                            err_h_parent = pair.read_h;
                        }
                    },
                    .fd => {
                        child.guest.fds[s_i] = .{ .kind = .pal_file, .host_fd = spec.fd_handle };
                        child.inherited_pal_fds[s_i] = spec.fd_handle;
                    },
                    .inherit => {
                        child.guest.fds[s_i] = .{ .kind = .pal_file, .host_fd = s_i };
                    },
                    .pty => {
                        child.guest.tty.is_tty = true;
                        child.guest.tty.cols = @truncate(spec.pty_cols);
                        child.guest.tty.rows = @truncate(spec.pty_rows);
                        child.guest.fds[s_i] = .{ .kind = .stdio, .host_fd = s_i };
                    },
                    .null_stream => {
                        child.guest.fds[s_i] = .{ .kind = .dev_null };
                    },
                }
            }
        }

        if (!self.children.append(arena, .{ .linux = child })) {
            if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
            if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
            if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
            if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
            if (child.err_write_h != 0) _ = self.vio.close(arena, child.err_write_h);
            if (err_h_parent != 0) _ = self.vio.close(arena, err_h_parent);
            child.guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }

        probe.parent_ov.child_handle = child_h;
        probe.parent_ov.in_handle = in_h_parent;
        probe.parent_ov.out_handle = out_h_parent;
        probe.parent_ov.err_handle = err_h_parent;
        probe.parent_ov.pty_handle = pty_h_parent;
        virtual_io.completeOverlapped(&probe.parent_ov.header, 0, 0, child_h);
        self.did_progress = true;
    }

    fn startBashExternal(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        b: *ChildBashProc,
    ) void {
        if (b.pending_ext_argv.items.len == 0) {
            b.clearPendingExt(arena);
            return;
        }
        b.ext.reset();
        // Serialize NUL-delimited SpawnConfig: prog\0args...\0\0env...\0\0cwd\0\0pipe\0pipe\0pipe\0
        const prog = b.pending_ext_argv.items[0];
        _ = b.ext.cfg_buf.appendSlice(arena, prog);
        _ = b.ext.cfg_buf.append(arena, 0);
        for (b.pending_ext_argv.items[1..]) |arg| {
            _ = b.ext.cfg_buf.appendSlice(arena, arg);
            _ = b.ext.cfg_buf.append(arena, 0);
        }
        _ = b.ext.cfg_buf.append(arena, 0); // end-of-args
        for (b.rt.env.vars.items) |v| {
            if (!v.exported) continue;
            _ = b.ext.cfg_buf.appendSlice(arena, v.name);
            _ = b.ext.cfg_buf.append(arena, '=');
            _ = b.ext.cfg_buf.appendSlice(arena, v.val);
            _ = b.ext.cfg_buf.append(arena, 0);
        }
        _ = b.ext.cfg_buf.append(arena, 0); // end-of-env
        if (b.rt.env.cwd.len > 0) {
            _ = b.ext.cfg_buf.appendSlice(arena, b.rt.env.cwd);
            _ = b.ext.cfg_buf.append(arena, 0);
            _ = b.ext.cfg_buf.append(arena, 0);
        } else {
            _ = b.ext.cfg_buf.append(arena, 0);
        }
        _ = b.ext.cfg_buf.appendSlice(arena, "pipe\x00pipe\x00pipe\x00");
        _ = b.ext.stdin_data.appendSlice(arena, b.pending_ext_stdin.items);

        b.clearPendingExt(arena);
        b.ext.state = .spawning;
        self.submitSpawn(arena, abi, &b.ext.spawn_ov, b.ext.cfg_buf.items);
        self.did_progress = true;
    }

    fn closeAnyHandle(self: *ChildProcManager, arena: *arena_mod.PalArena, abi: *const pal_abi.PalAbiTable, h: u64) void {
        if (h == 0) return;
        if (virtual_io.isVirtualHandle(h)) {
            _ = self.closeHandle(arena, h);
        } else {
            abi.handle_close(h);
        }
    }

    fn armAnyRead(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        ov: *pal_abi.Overlapped,
        h: u64,
        buf: []u8,
    ) bool {
        if (h == 0) return false;
        ov.* = .{};
        if (virtual_io.isVirtualHandle(h)) {
            return self.vio.read(arena, ov, h, buf);
        }
        abi.read(ov, h, buf.ptr, buf.len);
        return true;
    }

    fn stepBashExternal(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        b: *ChildBashProc,
    ) void {
        switch (b.ext.state) {
            .none => {},
            .spawning => {
                const flags = @atomicLoad(u32, &b.ext.spawn_ov.header.flags, .acquire);
                if ((flags & pal_abi.FLAG_COMPLETED) == 0) return;
                self.did_progress = true;
                if (b.ext.spawn_ov.header.@"error" != 0) {
                    b.flushOutputs(&.{}, "sh: command not found\n");
                    b.exit_code = 127;
                    b.rt.env.last_status = 127;
                    b.ext.reset();
                    return;
                }
                b.ext.child_h = if (b.ext.spawn_ov.child_handle != 0) b.ext.spawn_ov.child_handle else b.ext.spawn_ov.header.result_ext;
                b.ext.in_h = b.ext.spawn_ov.in_handle;
                b.ext.out_h = b.ext.spawn_ov.out_handle;
                b.ext.err_h = b.ext.spawn_ov.err_handle;

                if (b.ext.in_h != 0) {
                    if (b.ext.stdin_data.items.len > 0) {
                        b.ext.in_off = 0;
                        b.ext.in_ov = .{};
                        if (virtual_io.isVirtualHandle(b.ext.in_h)) {
                            b.ext.in_pending = self.vio.write(arena, &b.ext.in_ov, b.ext.in_h, b.ext.stdin_data.items);
                            if (!b.ext.in_pending) {
                                self.closeAnyHandle(arena, abi, b.ext.in_h);
                                b.ext.in_h = 0;
                            }
                        } else {
                            abi.write(&b.ext.in_ov, b.ext.in_h, b.ext.stdin_data.items.ptr, b.ext.stdin_data.items.len);
                            b.ext.in_pending = true;
                        }
                    } else {
                        self.closeAnyHandle(arena, abi, b.ext.in_h);
                        b.ext.in_h = 0;
                    }
                }

                b.ext.out_done = (b.ext.out_h == 0);
                b.ext.err_done = (b.ext.err_h == 0);
                b.ext.wait_done = (b.ext.child_h == 0);

                if (!b.ext.out_done) {
                    b.ext.out_pending = self.armAnyRead(arena, abi, &b.ext.out_ov, b.ext.out_h, &b.ext.out_buf);
                    if (!b.ext.out_pending) b.ext.out_done = true;
                }
                if (!b.ext.err_done) {
                    b.ext.err_pending = self.armAnyRead(arena, abi, &b.ext.err_ov, b.ext.err_h, &b.ext.err_buf);
                    if (!b.ext.err_pending) b.ext.err_done = true;
                }
                if (!b.ext.wait_done) {
                    b.ext.wait_ov = .{};
                    if (virtual_io.isVirtualHandle(b.ext.child_h)) {
                        b.ext.wait_pending = self.submitWait(&b.ext.wait_ov, b.ext.child_h);
                    } else {
                        abi.process_wait(&b.ext.wait_ov, b.ext.child_h);
                        b.ext.wait_pending = true;
                    }
                    if (!b.ext.wait_pending) b.ext.wait_done = true;
                }
                b.ext.state = .running;
            },
            .running => {
                if (b.ext.in_pending) {
                    const flags = @atomicLoad(u32, &b.ext.in_ov.flags, .acquire);
                    if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                        b.ext.in_pending = false;
                        self.did_progress = true;
                        const n: usize = @intCast(b.ext.in_ov.result_ext);
                        if (b.ext.in_ov.@"error" == 0 and n > 0 and b.ext.in_off + n < b.ext.stdin_data.items.len) {
                            b.ext.in_off += n;
                            const rem = b.ext.stdin_data.items[b.ext.in_off..];
                            b.ext.in_ov = .{};
                            if (virtual_io.isVirtualHandle(b.ext.in_h)) {
                                b.ext.in_pending = self.vio.write(arena, &b.ext.in_ov, b.ext.in_h, rem);
                                if (!b.ext.in_pending) {
                                    self.closeAnyHandle(arena, abi, b.ext.in_h);
                                    b.ext.in_h = 0;
                                }
                            } else {
                                abi.write(&b.ext.in_ov, b.ext.in_h, rem.ptr, rem.len);
                                b.ext.in_pending = true;
                            }
                        } else if (b.ext.in_h != 0) {
                            self.closeAnyHandle(arena, abi, b.ext.in_h);
                            b.ext.in_h = 0;
                        }
                    }
                }
                if (b.ext.out_pending) {
                    const flags = @atomicLoad(u32, &b.ext.out_ov.flags, .acquire);
                    if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                        b.ext.out_pending = false;
                        self.did_progress = true;
                        const n: usize = @intCast(@min(b.ext.out_ov.result_ext, b.ext.out_buf.len));
                        if (b.ext.out_ov.@"error" != 0 or n == 0) {
                            self.closeAnyHandle(arena, abi, b.ext.out_h);
                            b.ext.out_h = 0;
                            b.ext.out_done = true;
                        } else {
                            b.session.appendCapturedOutput(b.ext.out_buf[0..n], &.{});
                            b.ext.out_pending = self.armAnyRead(arena, abi, &b.ext.out_ov, b.ext.out_h, &b.ext.out_buf);
                            if (!b.ext.out_pending) {
                                self.closeAnyHandle(arena, abi, b.ext.out_h);
                                b.ext.out_h = 0;
                                b.ext.out_done = true;
                            }
                        }
                    }
                }
                if (b.ext.err_pending) {
                    const flags = @atomicLoad(u32, &b.ext.err_ov.flags, .acquire);
                    if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                        b.ext.err_pending = false;
                        self.did_progress = true;
                        const n: usize = @intCast(@min(b.ext.err_ov.result_ext, b.ext.err_buf.len));
                        if (b.ext.err_ov.@"error" != 0 or n == 0) {
                            self.closeAnyHandle(arena, abi, b.ext.err_h);
                            b.ext.err_h = 0;
                            b.ext.err_done = true;
                        } else {
                            b.session.appendCapturedOutput(&.{}, b.ext.err_buf[0..n]);
                            b.ext.err_pending = self.armAnyRead(arena, abi, &b.ext.err_ov, b.ext.err_h, &b.ext.err_buf);
                            if (!b.ext.err_pending) {
                                self.closeAnyHandle(arena, abi, b.ext.err_h);
                                b.ext.err_h = 0;
                                b.ext.err_done = true;
                            }
                        }
                    }
                }
                if (b.ext.wait_pending) {
                    const flags = @atomicLoad(u32, &b.ext.wait_ov.flags, .acquire);
                    if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                        b.ext.wait_pending = false;
                        self.did_progress = true;
                        const raw = b.ext.wait_ov.result_ext;
                        const high: i32 = @bitCast(@as(u32, @truncate(raw >> 32)));
                        const low: i32 = @bitCast(@as(u32, @truncate(raw & 0xFFFF_FFFF)));
                        b.ext.exit_code = if (high != 0 or low == 0) high else low;
                        b.ext.wait_done = true;
                    }
                }
                if (b.ext.out_done and b.ext.err_done and b.ext.wait_done and !b.ext.in_pending) {
                    if (b.ext.in_h != 0) {
                        self.closeAnyHandle(arena, abi, b.ext.in_h);
                        b.ext.in_h = 0;
                    }
                    self.closeAnyHandle(arena, abi, b.ext.child_h);
                    b.ext.child_h = 0;
                    const ec = b.ext.exit_code;
                    b.exit_code = ec;
                    b.ext.reset();
                    b.session.resumeExternal(ec);
                    self.did_progress = true;
                }
            },
        }
    }

    /// Polls all in-flight async `SpawnProbe`s and steps runnable in-process children.
    pub fn hasRunnableChildren(self: *const ChildProcManager) bool {
        for (self.children.items) |slot| {
            const entry = slot orelse continue;
            switch (entry) {
                .linux => |c| {
                    if (c.guest.exited and !c.finished_notified) return true;
                    if (!c.guest.exited and c.guest.thread_state == .runnable) return true;
                },
                .bash => |b| {
                    if (b.exited and !b.finished_notified) return true;
                    if (!b.exited) {
                        if (b.ext.state == .spawning) {
                            const f = @atomicLoad(u32, &b.ext.spawn_ov.header.flags, .acquire);
                            if ((f & pal_abi.FLAG_COMPLETED) != 0) return true;
                        } else if (b.ext.state == .running) {
                            if (b.ext.in_pending and (@atomicLoad(u32, &b.ext.in_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) return true;
                            if (b.ext.out_pending and (@atomicLoad(u32, &b.ext.out_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) return true;
                            if (b.ext.err_pending and (@atomicLoad(u32, &b.ext.err_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) return true;
                            if (b.ext.wait_pending and (@atomicLoad(u32, &b.ext.wait_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) return true;
                        } else if (b.vfs_op.kind != .none) {
                            if ((@atomicLoad(u32, &b.vfs_op.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) return true;
                        } else {
                            if (b.session.hasActiveWork()) return true;
                            if (b.pending_input.items.len > 0) return true;
                            if (!b.interactive) return true;
                            if (!b.read_pending) return true;
                            const flags = @atomicLoad(u32, &b.read_ov.flags, .acquire);
                            if ((flags & pal_abi.FLAG_COMPLETED) != 0) return true;
                        }
                    }
                },
                .js => |j| {
                    if (j.guest.exited and !j.finished_notified) return true;
                    if (!j.guest.exited) return true;
                },
            }
        }
        return false;
    }

    pub fn poll(self: *ChildProcManager, arena: *arena_mod.PalArena, abi: *const pal_abi.PalAbiTable) void {
        var i: usize = 0;
        while (i < self.probes.items.len) {
            const p = self.probes.items[i];
            const flags = @atomicLoad(u32, &p.ov.flags, .acquire);
            if ((flags & pal_abi.FLAG_COMPLETED) == 0) {
                i += 1;
                continue;
            }
            self.did_progress = true;
            switch (p.state) {
                .opening => {
                    if (p.ov.@"error" != 0) {
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        p.file_handle = p.ov.result_ext;
                        p.ov = .{};
                        p.state = .reading_hdr;
                        abi.read(&p.ov, p.file_handle, &p.hdr, p.hdr.len);
                    }
                },
                .reading_hdr => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.hdr.len));
                    const fmt = classifyHeader(p.hdr[0..n]);
                    if (p.ov.@"error" != 0 or (fmt != .arm64_elf and fmt != .bash_script)) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        p.is_script = (fmt == .bash_script);
                        _ = p.elf_buf.appendSlice(arena, p.hdr[0..n]);
                        p.ov = .{};
                        p.state = .reading_elf;
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    }
                },
                .reading_elf => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.chunk.len));
                    if (p.ov.@"error" != 0) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else if (n > 0) {
                        _ = p.elf_buf.appendSlice(arena, p.chunk[0..n]);
                        p.ov = .{};
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    } else {
                        abi.handle_close(p.file_handle);
                        if (p.is_script) {
                            self.launchBashChild(arena, abi, p.parent_ov, p.cfg_copy, p.elf_buf.items);
                            p.state = .done;
                        } else if (elf_loader.extractInterpPath(p.elf_buf.items)) |ipath| {
                            const cp = @min(ipath.len, p.interp_path.len);
                            @memcpy(p.interp_path[0..cp], ipath[0..cp]);
                            p.ov = .{};
                            p.state = .opening_interp;
                            abi.path_open(&p.ov, &p.interp_path, cp, 0);
                        } else {
                            self.launchElfChild(arena, abi, p);
                            p.state = .done;
                        }
                    }
                },
                .opening_interp => {
                    if (p.ov.@"error" != 0) {
                        // Missing dynamic linker: fall back to host process_spawn.
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        p.file_handle = p.ov.result_ext;
                        p.ov = .{};
                        p.state = .reading_interp;
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    }
                },
                .reading_interp => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.chunk.len));
                    if (p.ov.@"error" != 0) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else if (n > 0) {
                        _ = p.interp_buf.appendSlice(arena, p.chunk[0..n]);
                        p.ov = .{};
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    } else {
                        abi.handle_close(p.file_handle);
                        self.launchElfChild(arena, abi, p);
                        p.state = .done;
                    }
                },
                .done => {},
            }
            if (p.state == .done) {
                p.deinit(arena);
                arena.destroy(p);
                const last = self.probes.items.len - 1;
                self.probes.items[i] = self.probes.items[last];
                self.probes.items.len = last;
            } else {
                i += 1;
            }
        }

        // Step active in-process children (LinuxGuest + BashRuntime).
        // Index-based loop so `submitSpawn` appending a grandchild never invalidates iteration.
        var ci: usize = 0;
        while (ci < self.children.items.len) : (ci += 1) {
            const entry = self.children.items[ci] orelse continue;
            switch (entry) {
                .linux => |c| {
                    if (!c.guest.exited) {
                        var slices: u32 = 0;
                        while (!c.guest.exited and slices < 32) : (slices += 1) {
                            const st = c.guest.step(8192);
                            if (st == .exited or st == .yielded or st == .trapped) {
                                self.did_progress = true;
                            }
                            if (st == .trapped) {
                                var tbuf: [96]u8 = undefined;
                                var tlen: usize = 0;
                                const pfx = "[hourglass trap err=";
                                @memcpy(tbuf[tlen .. tlen + pfx.len], pfx);
                                tlen += pfx.len;
                                const emsg = c.guest.last_error.message();
                                const em_n = @min(emsg.len, 24);
                                @memcpy(tbuf[tlen .. tlen + em_n], emsg[0..em_n]);
                                tlen += em_n;
                                const hex = "0123456789abcdef";
                                const pc_pfx = " pc=0x";
                                @memcpy(tbuf[tlen .. tlen + pc_pfx.len], pc_pfx);
                                tlen += pc_pfx.len;
                                const tpc = if (c.guest.last_trap_pc != 0) c.guest.last_trap_pc else c.guest.cpu[32];
                                var sh: u6 = 60;
                                while (true) {
                                    tbuf[tlen] = hex[@as(usize, @intCast((tpc >> sh) & 0xF))];
                                    tlen += 1;
                                    if (sh == 0) break;
                                    sh -= 4;
                                }
                                const w_pfx = " word=0x";
                                @memcpy(tbuf[tlen .. tlen + w_pfx.len], w_pfx);
                                tlen += w_pfx.len;
                                var wsh: u5 = 28;
                                while (true) {
                                    tbuf[tlen] = hex[@as(usize, @intCast((c.guest.last_trap_word >> wsh) & 0xF))];
                                    tlen += 1;
                                    if (wsh == 0) break;
                                    wsh -= 4;
                                }
                                tbuf[tlen] = ']';
                                tbuf[tlen + 1] = '\n';
                                tlen += 2;
                                _ = c.guest.writeToFd(2, tbuf[0..tlen]);
                                c.guest.exited = true;
                                c.guest.exit_code = 139; // SIGSEGV
                                break;
                            }
                            if (st != .yielded) break;
                        }
                    }
                    if (c.guest.exited and !c.finished_notified) {
                        c.finished_notified = true;
                        if (c.in_read_h != 0) {
                            _ = self.vio.close(arena, c.in_read_h);
                            c.in_read_h = 0;
                        }
                        const closed_out = c.out_write_h;
                        if (c.out_write_h != 0) {
                            _ = self.vio.close(arena, c.out_write_h);
                            c.out_write_h = 0;
                        }
                        if (c.err_write_h != 0) {
                            if (c.err_write_h != closed_out) {
                                _ = self.vio.close(arena, c.err_write_h);
                            }
                            c.err_write_h = 0;
                        }
                        for (0..3) |s_i| {
                            if (c.deferred_close[s_i] and c.inherited_pal_fds[s_i] >= 3) {
                                abi.handle_close(c.inherited_pal_fds[s_i]);
                                c.deferred_close[s_i] = false;
                                c.inherited_pal_fds[s_i] = 0;
                            }
                        }
                        if (c.wait_ov) |wov| {
                            c.wait_ov = null;
                            virtual_io.completeOverlapped(wov, 0, 0, @as(u64, @as(u32, @bitCast(c.guest.exit_code))));
                        }
                        self.did_progress = true;
                    }
                },
                .bash => |b| {
                    b.drainCompletedWrites();
                    if (!b.exited) {
                        if (b.ext.state != .none) {
                            self.stepBashExternal(arena, abi, b);
                        }
                        if (b.vfs_op.kind != .none) {
                            if (b.pollVfsOp()) {
                                self.did_progress = true;
                            }
                        }
                        if (b.ext.state == .none and b.vfs_op.kind == .none and b.session.hasActiveWork()) {
                            const st = b.session.step(64);
                            if (st != .quiescent_parked) self.did_progress = true;
                            if (b.has_pending_ext) {
                                self.startBashExternal(arena, abi, b);
                            }
                            if (!b.session.hasActiveWork()) {
                                b.exit_code = b.session.last_exit_code;
                                b.rt.env.last_status = b.exit_code;
                                if (b.rt.env.exited) {
                                    b.exited = true;
                                    b.exit_code = b.rt.env.exit_code;
                                }
                            }
                        }
                        if (b.ext.state == .none and b.vfs_op.kind == .none and !b.session.hasActiveWork() and !b.exited) {
                            // Pump stdin pipe for interactive sessions.
                            if (b.interactive and !b.input_eof) {
                                if (b.in_read_h == 0 and b.in_pal_h == 0) {
                                    b.input_eof = true;
                                } else {
                                    if (!b.read_pending) {
                                        b.read_ov = .{};
                                        if (b.in_read_h != 0) {
                                            b.read_pending = self.vio.read(arena, &b.read_ov, b.in_read_h, &b.read_chunk);
                                            if (!b.read_pending) b.input_eof = true;
                                        } else {
                                            abi.read(&b.read_ov, b.in_pal_h, &b.read_chunk, b.read_chunk.len);
                                            b.read_pending = true;
                                        }
                                    }
                                    if (b.read_pending) {
                                        const rflags = @atomicLoad(u32, &b.read_ov.flags, .acquire);
                                        if ((rflags & pal_abi.FLAG_COMPLETED) != 0) {
                                            b.read_pending = false;
                                            self.did_progress = true;
                                            const rn: usize = @intCast(@min(b.read_ov.result_ext, b.read_chunk.len));
                                            if (b.read_ov.@"error" != 0 or rn == 0) {
                                                b.input_eof = true;
                                            } else {
                                                _ = b.pending_input.appendSlice(arena, b.read_chunk[0..rn]);
                                            }
                                        }
                                    }
                                }
                            }

                            // Evaluate complete chunks one at a time on `b.session`.
                            while (!b.exited and b.ext.state == .none and b.vfs_op.kind == .none and !b.session.hasActiveWork()) {
                                const end = b.nextCompleteEnd(b.input_eof) orelse break;
                                const chunk = b.pending_input.items[0..end];
                                switch (bash_parser.checkCompleteness(arena, chunk)) {
                                    .complete => {
                                        if (b.session.beginScript(chunk)) {
                                            b.consumeInputPrefix(end);
                                            const st = b.session.step(64);
                                            if (st != .quiescent_parked) self.did_progress = true;
                                            if (b.has_pending_ext) {
                                                self.startBashExternal(arena, abi, b);
                                                break;
                                            }
                                            if (b.vfs_op.kind != .none) break;
                                            if (!b.session.hasActiveWork()) {
                                                b.exit_code = b.session.last_exit_code;
                                                b.rt.env.last_status = b.exit_code;
                                                if (b.rt.env.exited) {
                                                    b.exited = true;
                                                    b.exit_code = b.rt.env.exit_code;
                                                    break;
                                                }
                                            } else {
                                                break;
                                            }
                                        } else {
                                            b.flushOutputs(&.{}, "sh: syntax error\n");
                                            b.exit_code = 2;
                                            b.rt.env.last_status = 2;
                                            b.consumeInputPrefix(end);
                                            self.did_progress = true;
                                        }
                                    },
                                    .empty => {
                                        b.consumeInputPrefix(end);
                                    },
                                    .syntax_error => {
                                        b.flushOutputs(&.{}, "sh: syntax error\n");
                                        b.exit_code = 2;
                                        b.rt.env.last_status = 2;
                                        b.consumeInputPrefix(end);
                                        self.did_progress = true;
                                    },
                                    .incomplete => {
                                        if (b.input_eof) {
                                            b.flushOutputs(&.{}, "sh: unexpected EOF\n");
                                            b.exit_code = 2;
                                            b.rt.env.last_status = 2;
                                            b.consumeInputPrefix(end);
                                            self.did_progress = true;
                                        }
                                        break;
                                    },
                                }
                            }

                            // Re-arm stdin read or exit if input is exhausted and no work is active.
                            if (!b.exited and b.ext.state == .none and b.vfs_op.kind == .none and !b.session.hasActiveWork()) {
                                if (b.input_eof and b.pending_input.items.len == 0) {
                                    b.exited = true;
                                    b.exit_code = b.rt.env.last_status;
                                    self.did_progress = true;
                                } else if (b.interactive and !b.input_eof and !b.read_pending and (b.in_read_h != 0 or b.in_pal_h != 0)) {
                                    b.read_ov = .{};
                                    if (b.in_read_h != 0) {
                                        b.read_pending = self.vio.read(arena, &b.read_ov, b.in_read_h, &b.read_chunk);
                                    } else {
                                        abi.read(&b.read_ov, b.in_pal_h, &b.read_chunk, b.read_chunk.len);
                                        b.read_pending = true;
                                    }
                                }
                            }
                        }
                    }
                    b.drainCompletedWrites();
                    if (b.exited and !b.finished_notified and b.pending_writes.items.len == 0) {
                        b.finished_notified = true;
                        if (b.in_read_h != 0) {
                            _ = self.vio.close(arena, b.in_read_h);
                            b.in_read_h = 0;
                        }
                        const closed_out = b.out_write_h;
                        if (b.out_write_h != 0) {
                            _ = self.vio.close(arena, b.out_write_h);
                            b.out_write_h = 0;
                        }
                        if (b.err_write_h != 0) {
                            if (b.err_write_h != closed_out) {
                                _ = self.vio.close(arena, b.err_write_h);
                            }
                            b.err_write_h = 0;
                        }
                        for (0..3) |s_i| {
                            if (b.deferred_close[s_i] and b.inherited_pal_fds[s_i] >= 3) {
                                const h_close = b.inherited_pal_fds[s_i];
                                b.deferred_close[s_i] = false;
                                b.inherited_pal_fds[s_i] = 0;
                                var dup_earlier = false;
                                for (0..s_i) |prev_i| {
                                    if (b.inherited_pal_fds[prev_i] == h_close) dup_earlier = true;
                                }
                                // Clear any duplicate slots so we only close `h_close` once.
                                for (s_i + 1..3) |nxt_i| {
                                    if (b.inherited_pal_fds[nxt_i] == h_close) {
                                        b.deferred_close[nxt_i] = false;
                                        b.inherited_pal_fds[nxt_i] = 0;
                                    }
                                }
                                if (!dup_earlier) abi.handle_close(h_close);
                            }
                        }
                        if (b.wait_ov) |wov| {
                            b.wait_ov = null;
                            virtual_io.completeOverlapped(wov, 0, 0, @as(u64, @as(u32, @bitCast(b.exit_code))));
                        }
                        self.did_progress = true;
                    }
                },
                .js => |j| {
                    j.drainCompletedWrites();
                    if (!j.guest.exited) {
                        var slices: u32 = 0;
                        while (!j.guest.exited and slices < 16) : (slices += 1) {
                            const st = j.guest.step(64);
                            if (st == .exited or st == .yielded or st == .trapped) self.did_progress = true;
                            if (st != .yielded) break;
                        }
                    }
                    j.drainCompletedWrites();
                    if (j.guest.exited and !j.finished_notified and j.pending_writes.items.len == 0) {
                        j.finished_notified = true;
                        if (j.in_read_h != 0) {
                            _ = self.vio.close(arena, j.in_read_h);
                            j.in_read_h = 0;
                        }
                        const closed_out = j.out_write_h;
                        if (j.out_write_h != 0) {
                            _ = self.vio.close(arena, j.out_write_h);
                            j.out_write_h = 0;
                        }
                        if (j.err_write_h != 0) {
                            if (j.err_write_h != closed_out) {
                                _ = self.vio.close(arena, j.err_write_h);
                            }
                            j.err_write_h = 0;
                        }
                        for (0..3) |s_i| {
                            if (j.deferred_close[s_i] and j.inherited_pal_fds[s_i] >= 3) {
                                const h_close = j.inherited_pal_fds[s_i];
                                j.deferred_close[s_i] = false;
                                j.inherited_pal_fds[s_i] = 0;
                                for (s_i + 1..3) |nxt_i| {
                                    if (j.inherited_pal_fds[nxt_i] == h_close) {
                                        j.deferred_close[nxt_i] = false;
                                        j.inherited_pal_fds[nxt_i] = 0;
                                    }
                                }
                                abi.handle_close(h_close);
                            }
                        }
                        if (j.wait_ov) |wov| {
                            j.wait_ov = null;
                            virtual_io.completeOverlapped(wov, 0, 0, @as(u64, @as(u32, @bitCast(j.guest.exit_code))));
                        }
                        self.did_progress = true;
                    }
                },
            }
        }
    }
};

test "parseSpawnConfig and classifyHeader distinguish ARM64 ELF, WASM, and native binaries" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const cfg_bytes = "/usr/bin/tool\x00--flag\x00arg1\x00\x00K=V\x00\x00/work\x00\x00pipe\x00pipe\x00null\x00";
    var cfg = parseSpawnConfig(&arena, cfg_bytes).?;
    defer cfg.deinit(&arena);
    try std.testing.expectEqualStrings("/usr/bin/tool", cfg.program);
    try std.testing.expectEqual(@as(usize, 2), cfg.args.items.len);
    try std.testing.expectEqualStrings("--flag", cfg.args.items[0]);
    try std.testing.expectEqualStrings("/work", cfg.cwd);
    try std.testing.expectEqual(StdioKind.pipe, cfg.stdio[0].kind);
    try std.testing.expectEqual(StdioKind.null_stream, cfg.stdio[2].kind);

    var elf_hdr: [20]u8 = @splat(0);
    elf_hdr[0] = 0x7F;
    elf_hdr[1] = 'E';
    elf_hdr[2] = 'L';
    elf_hdr[3] = 'F';
    elf_hdr[4] = 2;
    elf_hdr[5] = 1;
    std.mem.writeInt(u16, elf_hdr[18..20], 183, .little);
    try std.testing.expectEqual(ExecFormat.arm64_elf, classifyHeader(&elf_hdr));
    try std.testing.expectEqual(ExecFormat.wasm_module, classifyHeader("\x00asm\x01\x00\x00\x00"));
    try std.testing.expectEqual(ExecFormat.native_host, classifyHeader("MZ\x90\x00\x03\x00\x00\x00"));
}

test "ChildProcManager spawns AArch64 ELF64 asynchronously, captures stdout pipe, and completes wait" {
    const MockPal = struct {
        var elf_data: [512]u8 = @splat(0);
        var elf_len: usize = 0;
        var read_off: usize = 0;

        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(.c) void {
            read_off = 0;
            virtual_io.completeOverlapped(ov, 0, 0, 77);
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            if (h != 77) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return;
            }
            const rem = elf_len - read_off;
            const n = @min(rem, len);
            if (n > 0) {
                @memcpy(buf[0..n], elf_data[read_off .. read_off + n]);
                read_off += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    // Build a minimal AArch64 ELF64 binary that writes "hi" to fd 1 and exits 42:
    //   0x400080: mov x0, #1          (0xD2800020)
    //   0x400084: adr x1, +0x1C       (0x100000E1) -> 0x4000A0 ("hi")
    //   0x400088: mov x2, #2          (0xD2800042)
    //   0x40008C: mov x8, #64         (0xD2800808) ; SYS_write
    //   0x400090: svc #0              (0xD4000001)
    //   0x400094: mov x0, #42         (0xD2800540)
    //   0x400098: mov x8, #94         (0xD2800BC8) ; SYS_exit_group
    //   0x40009C: svc #0              (0xD4000001)
    //   0x4000A0: "hi"
    var elf: [512]u8 = @splat(0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2; // ELFCLASS64
    elf[5] = 1; // ELFDATA2LSB
    elf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, elf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, elf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x400080, .little); // e_entry
    std.mem.writeInt(u64, elf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, elf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, elf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, elf[56..58], 1, .little); // e_phnum

    // Program header at offset 64: PT_LOAD vaddr 0x400000, offset 0, filesz 256, memsz 256, PF_R|PF_X
    std.mem.writeInt(u32, elf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, elf[68..72], 5, .little); // PF_R | PF_X
    std.mem.writeInt(u64, elf[72..80], 0, .little); // p_offset
    std.mem.writeInt(u64, elf[80..88], 0x400000, .little); // p_vaddr
    std.mem.writeInt(u64, elf[88..96], 0x400000, .little); // p_paddr
    std.mem.writeInt(u64, elf[96..104], 256, .little); // p_filesz
    std.mem.writeInt(u64, elf[104..112], 256, .little); // p_memsz
    std.mem.writeInt(u64, elf[112..120], 4096, .little); // p_align

    const code = [_]u32{
        0xD2800020, // mov x0, #1
        0x100000E1, // adr x1, #0x1c -> 0x4000A0
        0xD2800042, // mov x2, #2
        0xD2800808, // mov x8, #64 (SYS_write)
        0xD4000001, // svc #0
        0xD2800540, // mov x0, #42
        0xD2800BC8, // mov x8, #94 (SYS_exit_group)
        0xD4000001, // svc #0
    };
    for (code, 0..) |insn, idx| {
        const off = 0x80 + idx * 4;
        std.mem.writeInt(u32, elf[off..][0..4], insn, .little);
    }
    elf[0xA0] = 'h';
    elf[0xA1] = 'i';
    MockPal.elf_data = elf;
    MockPal.elf_len = 256;

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = MockPal.pathOpen;
    abi.read = MockPal.read;
    abi.handle_close = MockPal.handleClose;

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
    const cfg = "/bin/hello\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
    mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);

    // Poll until spawn completes and child executes to exit.
    var ticks: u32 = 0;
    while (ticks < 16) : (ticks += 1) {
        mgr.poll(&arena, &abi);
    }
    try std.testing.expect((spawn_ov.header.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u32, 0), spawn_ov.header.@"error");
    try std.testing.expect(virtual_io.isVirtualHandle(spawn_ov.child_handle));
    try std.testing.expect(virtual_io.isVirtualHandle(spawn_ov.out_handle));

    // Read captured stdout from the virtual pipe.
    var out_buf: [16]u8 = @splat(0);
    var read_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
    try std.testing.expect((read_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 2), read_ov.result_ext);
    try std.testing.expectEqualStrings("hi", out_buf[0..2]);

    // Wait on child handle and verify exit code 42.
    var wait_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
    try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 42), wait_ov.result_ext);

    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
}

test "ChildProcManager routes /bin/sh -c, interactive /bin/sh, and shebang scripts in-engine" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const MockPal = struct {
        var script_data: []const u8 = "#!/bin/sh\necho from-script\n";
        var read_off: usize = 0;

        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(.c) void {
            read_off = 0;
            virtual_io.completeOverlapped(ov, 0, 0, 88);
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            if (h != 88) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return;
            }
            const rem = script_data.len - read_off;
            const n = @min(rem, len);
            if (n > 0) {
                @memcpy(buf[0..n], script_data[read_off .. read_off + n]);
                read_off += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = MockPal.pathOpen;
    abi.read = MockPal.read;
    abi.handle_close = MockPal.handleClose;

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    // 1. One-shot `/bin/sh -c "X=hello; echo $X | cat"`
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/bin/sh\x00-c\x00X=hello; echo $X | cat\x00\x00\x00/work\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        try std.testing.expect((spawn_ov.header.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u32, 0), spawn_ov.header.@"error");
        mgr.poll(&arena, &abi);

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("hello\n", out_buf[0..@intCast(read_ov.result_ext)]);

        var wait_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
        try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u64, 0), wait_ov.result_ext);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }

    // 2. Interactive `/bin/sh` over stdin/stdout VirtualPipes
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/bin/sh\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        mgr.poll(&arena, &abi); // arms stdin read

        var w_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.write(&arena, &w_ov, spawn_ov.in_handle, "A=42\n"));
        mgr.poll(&arena, &abi);

        w_ov = .{};
        try std.testing.expect(mgr.vio.write(&arena, &w_ov, spawn_ov.in_handle, "echo $A\n"));
        mgr.poll(&arena, &abi);

        // Close stdin -> interactive shell reaches EOF and exits 0.
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        mgr.poll(&arena, &abi);

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("42\n", out_buf[0..@intCast(read_ov.result_ext)]);

        var wait_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
        try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u64, 0), wait_ov.result_ext);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }

    // 3. Shebang `#!/bin/sh` script probed asynchronously
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/scripts/greet.sh\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        var ticks: u32 = 0;
        while (ticks < 8) : (ticks += 1) {
            mgr.poll(&arena, &abi);
        }
        try std.testing.expect((spawn_ov.header.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u32, 0), spawn_ov.header.@"error");

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("from-script\n", out_buf[0..@intCast(read_ov.result_ext)]);

        var wait_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
        try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u64, 0), wait_ov.result_ext);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }
}

test "ChildBashProc spawns external AArch64 ELF64 asynchronously and propagates exit status to $?" {
    const MockPal = struct {
        var elf_data: [512]u8 = @splat(0);
        var elf_len: usize = 0;
        var read_off: usize = 0;

        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(.c) void {
            read_off = 0;
            virtual_io.completeOverlapped(ov, 0, 0, 99);
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            if (h != 99) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return;
            }
            const rem = elf_len - read_off;
            const n = @min(rem, len);
            if (n > 0) {
                @memcpy(buf[0..n], elf_data[read_off .. read_off + n]);
                read_off += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    var elf: [512]u8 = @splat(0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2;
    elf[5] = 1;
    elf[6] = 1;
    std.mem.writeInt(u16, elf[16..18], 2, .little);
    std.mem.writeInt(u16, elf[18..20], 183, .little);
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x400080, .little);
    std.mem.writeInt(u64, elf[32..40], 64, .little);
    std.mem.writeInt(u16, elf[52..54], 64, .little);
    std.mem.writeInt(u16, elf[54..56], 56, .little);
    std.mem.writeInt(u16, elf[56..58], 1, .little);

    std.mem.writeInt(u32, elf[64..68], 1, .little);
    std.mem.writeInt(u32, elf[68..72], 5, .little);
    std.mem.writeInt(u64, elf[72..80], 0, .little);
    std.mem.writeInt(u64, elf[80..88], 0x400000, .little);
    std.mem.writeInt(u64, elf[88..96], 0x400000, .little);
    std.mem.writeInt(u64, elf[96..104], 256, .little);
    std.mem.writeInt(u64, elf[104..112], 256, .little);
    std.mem.writeInt(u64, elf[112..120], 4096, .little);

    const code = [_]u32{
        0xD2800020, // mov x0, #1
        0x100000E1, // adr x1, #0x1c -> 0x4000A0
        0xD2800042, // mov x2, #2
        0xD2800808, // mov x8, #64 (SYS_write)
        0xD4000001, // svc #0
        0xD2800540, // mov x0, #42
        0xD2800BC8, // mov x8, #94 (SYS_exit_group)
        0xD4000001, // svc #0
    };
    for (code, 0..) |insn, idx| {
        const off = 0x80 + idx * 4;
        std.mem.writeInt(u32, elf[off..][0..4], insn, .little);
    }
    elf[0xA0] = 'h';
    elf[0xA1] = 'i';
    MockPal.elf_data = elf;
    MockPal.elf_len = 256;

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = MockPal.pathOpen;
    abi.read = MockPal.read;
    abi.handle_close = MockPal.handleClose;

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
    const cfg = "/bin/sh\x00-c\x00/bin/hello\necho code=$?\n\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
    mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);

    var ticks: u32 = 0;
    while (ticks < 32) : (ticks += 1) {
        mgr.poll(&arena, &abi);
    }

    var out_buf: [64]u8 = @splat(0);
    var read_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
    try std.testing.expect((read_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqualStrings("hicode=42\n", out_buf[0..@intCast(read_ov.result_ext)]);

    var wait_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
    try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 0), wait_ov.result_ext);

    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
}

test "ChildBashProc async &&/|| external chaining, -ec flag, PAL VFS file ops, and long shebang" {
    const MockPal = struct {
        var elf_data: [512]u8 = @splat(0);
        var elf_len: usize = 0;
        var read_off: usize = 0;
        var open_kind: u8 = 0; // 1=elf, 2=script, 3=data_file
        var file_buf: [256]u8 = @splat(0);
        var file_len: usize = 0;
        const script_src = "#!/usr/local/bin/env bash\necho long-shebang-ok\n";

        fn pathOpen(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: usize, flags: u32) callconv(.c) void {
            const p = path_ptr[0..path_len];
            read_off = 0;
            if (std.mem.eql(u8, p, "/bin/fail42")) {
                open_kind = 1;
                virtual_io.completeOverlapped(ov, 0, 0, 91);
            } else if (std.mem.eql(u8, p, "/scripts/long.sh")) {
                open_kind = 2;
                virtual_io.completeOverlapped(ov, 0, 0, 92);
            } else if (std.mem.eql(u8, p, "/tmp/out.txt")) {
                open_kind = 3;
                if ((flags & pal_abi.OPEN_FLAG_TRUNC) != 0) file_len = 0;
                virtual_io.completeOverlapped(ov, 0, 0, 93);
            } else {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
            }
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            const src: []const u8 = switch (h) {
                91 => elf_data[0..elf_len],
                92 => script_src,
                93 => file_buf[0..file_len],
                else => {
                    virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                    return;
                },
            };
            const rem = if (read_off <= src.len) src.len - read_off else 0;
            const n = @min(rem, len);
            if (n > 0) {
                @memcpy(buf[0..n], src[read_off .. read_off + n]);
                read_off += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn write(ov: *pal_abi.Overlapped, h: u64, buf: [*]const u8, len: usize) callconv(.c) void {
            if (h != 93) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return;
            }
            const n = @min(len, file_buf.len - file_len);
            if (n > 0) {
                @memcpy(file_buf[file_len .. file_len + n], buf[0..n]);
                file_len += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn pathStat(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: usize, _: u32, st_ptr: [*]u8, st_len: usize) callconv(.c) void {
            const p = path_ptr[0..path_len];
            if (!std.mem.eql(u8, p, "/tmp/out.txt") or file_len == 0 or st_len < @sizeOf(pal_abi.AbiStat)) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
                return;
            }
            var st: pal_abi.AbiStat = .{
                .kind = pal_abi.STAT_KIND_FILE,
                .size = file_len,
                .mode = 0o100644,
            };
            @memcpy(st_ptr[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
            virtual_io.completeOverlapped(ov, 0, 0, 0);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    var elf: [512]u8 = @splat(0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2;
    elf[5] = 1;
    elf[6] = 1;
    std.mem.writeInt(u16, elf[16..18], 2, .little);
    std.mem.writeInt(u16, elf[18..20], 183, .little);
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x400080, .little);
    std.mem.writeInt(u64, elf[32..40], 64, .little);
    std.mem.writeInt(u16, elf[52..54], 64, .little);
    std.mem.writeInt(u16, elf[54..56], 56, .little);
    std.mem.writeInt(u16, elf[56..58], 1, .little);
    std.mem.writeInt(u32, elf[64..68], 1, .little);
    std.mem.writeInt(u32, elf[68..72], 5, .little);
    std.mem.writeInt(u64, elf[72..80], 0, .little);
    std.mem.writeInt(u64, elf[80..88], 0x400000, .little);
    std.mem.writeInt(u64, elf[88..96], 0x400000, .little);
    std.mem.writeInt(u64, elf[96..104], 256, .little);
    std.mem.writeInt(u64, elf[104..112], 256, .little);
    std.mem.writeInt(u64, elf[112..120], 4096, .little);
    const code = [_]u32{
        0xD2800540, // mov x0, #42
        0xD2800BC8, // mov x8, #94 (SYS_exit_group)
        0xD4000001, // svc #0
    };
    for (code, 0..) |insn, idx| {
        std.mem.writeInt(u32, elf[0x80 + idx * 4 ..][0..4], insn, .little);
    }
    MockPal.elf_data = elf;
    MockPal.elf_len = 256;
    MockPal.file_len = 0;

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = MockPal.pathOpen;
    abi.read = MockPal.read;
    abi.write = MockPal.write;
    abi.path_stat = MockPal.pathStat;
    abi.handle_close = MockPal.handleClose;

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    // 1. Async `&&` / `||` chaining across external child exiting 42
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/bin/sh\x00-c\x00/bin/fail42 && echo never || echo recovered\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        var ticks: u32 = 0;
        while (ticks < 32) : (ticks += 1) mgr.poll(&arena, &abi);

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("recovered\n", out_buf[0..@intCast(read_ov.result_ext)]);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }

    // 2. Combined `-ec` stops immediately after failing external child
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/bin/sh\x00-ec\x00/bin/fail42; echo never\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        var ticks: u32 = 0;
        while (ticks < 32) : (ticks += 1) mgr.poll(&arena, &abi);

        var wait_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
        try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
        try std.testing.expectEqual(@as(u64, 42), wait_ov.result_ext);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }

    // 3. PAL VFS write, stat (`test -f`), and `cat <file>`
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/bin/sh\x00-c\x00echo pal-vfs > /tmp/out.txt; if [ -f /tmp/out.txt ]; then cat /tmp/out.txt; fi\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        var ticks: u32 = 0;
        while (ticks < 16) : (ticks += 1) mgr.poll(&arena, &abi);

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("pal-vfs\n", out_buf[0..@intCast(read_ov.result_ext)]);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }

    // 4. Long shebang (> 20 bytes)
    {
        var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        const cfg = "/scripts/long.sh\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
        mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);
        var ticks: u32 = 0;
        while (ticks < 16) : (ticks += 1) mgr.poll(&arena, &abi);

        var out_buf: [64]u8 = @splat(0);
        var read_ov: pal_abi.Overlapped = .{};
        try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
        try std.testing.expectEqualStrings("long-shebang-ok\n", out_buf[0..@intCast(read_ov.result_ext)]);

        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
        try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
    }
}

test "ChildBashProc multi-tick async resumability inside if, for, functions, $(), and slow PAL VFS" {
    const SlowBashPal = struct {
        var elf_data: [512]u8 = @splat(0);
        var elf_len: usize = 0;
        var elf_read_off: usize = 0;
        var slow_read_off: usize = 0;
        const slow_file_data = "SLOWFILE\n";

        const Deferred = struct {
            ov: *pal_abi.Overlapped,
            kind: u8, // 1=open slow, 2=read slow, 3=stat slow
            buf: ?[*]u8 = null,
            len: usize = 0,
        };
        var queue: [8]Deferred = undefined;
        var qlen: usize = 0;

        fn push(d: Deferred) void {
            if (qlen < queue.len) {
                queue[qlen] = d;
                qlen += 1;
            }
        }

        fn pumpOne() void {
            if (qlen == 0) return;
            const d = queue[0];
            for (1..qlen) |i| queue[i - 1] = queue[i];
            qlen -= 1;
            if (d.kind == 1) {
                slow_read_off = 0;
                virtual_io.completeOverlapped(d.ov, 0, 0, 202);
            } else if (d.kind == 2) {
                const rem = slow_file_data.len - slow_read_off;
                const n = @min(rem, d.len);
                if (n > 0) {
                    @memcpy(d.buf.?[0..n], slow_file_data[slow_read_off .. slow_read_off + n]);
                    slow_read_off += n;
                }
                virtual_io.completeOverlapped(d.ov, 0, 0, n);
            } else if (d.kind == 3) {
                var st: pal_abi.AbiStat = .{
                    .kind = pal_abi.STAT_KIND_FILE,
                    .size = slow_file_data.len,
                    .mode = 0o100644,
                };
                @memcpy(d.buf.?[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
                virtual_io.completeOverlapped(d.ov, 0, 0, 0);
            }
        }

        fn pathOpen(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: usize, _: u32) callconv(.c) void {
            const p = path_ptr[0..path_len];
            if (std.mem.eql(u8, p, "/bin/hi")) {
                elf_read_off = 0;
                virtual_io.completeOverlapped(ov, 0, 0, 201);
            } else if (std.mem.eql(u8, p, "/slow/flag.txt")) {
                // Defer completion to simulate slow async `user_mounts`!
                push(.{ .ov = ov, .kind = 1 });
            } else {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
            }
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            if (h == 201) {
                const rem = elf_len - elf_read_off;
                const n = @min(rem, len);
                if (n > 0) {
                    @memcpy(buf[0..n], elf_data[elf_read_off .. elf_read_off + n]);
                    elf_read_off += n;
                }
                virtual_io.completeOverlapped(ov, 0, 0, n);
            } else if (h == 202) {
                push(.{ .ov = ov, .kind = 2, .buf = buf, .len = len });
            } else {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            }
        }
        fn pathStat(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: usize, _: u32, st_ptr: [*]u8, st_len: usize) callconv(.c) void {
            const p = path_ptr[0..path_len];
            if (std.mem.eql(u8, p, "/slow/flag.txt") and st_len >= @sizeOf(pal_abi.AbiStat)) {
                push(.{ .ov = ov, .kind = 3, .buf = st_ptr, .len = st_len });
                return;
            }
            virtual_io.completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    // Build minimal AArch64 ELF64 `/bin/hi` that writes "hi" to fd 1 and exits 0.
    var elf: [512]u8 = @splat(0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2;
    elf[5] = 1;
    elf[6] = 1;
    std.mem.writeInt(u16, elf[16..18], 2, .little);
    std.mem.writeInt(u16, elf[18..20], 183, .little);
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x400080, .little);
    std.mem.writeInt(u64, elf[32..40], 64, .little);
    std.mem.writeInt(u16, elf[52..54], 64, .little);
    std.mem.writeInt(u16, elf[54..56], 56, .little);
    std.mem.writeInt(u16, elf[56..58], 1, .little);
    std.mem.writeInt(u32, elf[64..68], 1, .little);
    std.mem.writeInt(u32, elf[68..72], 5, .little);
    std.mem.writeInt(u64, elf[72..80], 0, .little);
    std.mem.writeInt(u64, elf[80..88], 0x400000, .little);
    std.mem.writeInt(u64, elf[88..96], 0x400000, .little);
    std.mem.writeInt(u64, elf[96..104], 256, .little);
    std.mem.writeInt(u64, elf[104..112], 256, .little);
    std.mem.writeInt(u64, elf[112..120], 4096, .little);
    const code = [_]u32{
        0xD2800020, // mov x0, #1
        0x100000E1, // adr x1, +0x1C -> 0x4000A0
        0xD2800042, // mov x2, #2
        0xD2800808, // mov x8, #64 (SYS_write)
        0xD4000001, // svc #0
        0xD2800000, // mov x0, #0
        0xD2800BC8, // mov x8, #94 (SYS_exit_group)
        0xD4000001, // svc #0
    };
    for (code, 0..) |insn, idx| {
        std.mem.writeInt(u32, elf[0x80 + idx * 4 ..][0..4], insn, .little);
    }
    elf[0xA0] = 'h';
    elf[0xA1] = 'i';
    SlowBashPal.elf_data = elf;
    SlowBashPal.elf_len = 256;
    SlowBashPal.qlen = 0;

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = SlowBashPal.pathOpen;
    abi.read = SlowBashPal.read;
    abi.path_stat = SlowBashPal.pathStat;
    abi.handle_close = SlowBashPal.handleClose;

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    const script =
        \\if [ -f /slow/flag.txt ]; then cat /slow/flag.txt; fi
        \\for x in a b; do /bin/hi; echo ":$x"; done
        \\greet() { /bin/hi; echo ":$1"; }
        \\greet world
        \\R=$(/bin/hi)
        \\echo "sub=$R"
        \\/bin/hi | tr a-z A-Z
        \\echo ""
        \\X=outer; (/bin/hi; X=inner); echo ":$X"
        \\for w in $(/bin/hi); do echo "for=$w"; done
    ;
    var cfg_buf: arena_mod.PalVec(u8) = .{};
    defer cfg_buf.deinit(&arena);
    try std.testing.expect(cfg_buf.appendSlice(&arena, "/bin/sh\x00-c\x00"));
    try std.testing.expect(cfg_buf.appendSlice(&arena, script));
    try std.testing.expect(cfg_buf.appendSlice(&arena, "\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00"));

    var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
    mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg_buf.items);

    var ticks: u32 = 0;
    while (ticks < 128) : (ticks += 1) {
        mgr.poll(&arena, &abi);
        SlowBashPal.pumpOne();
    }

    var wait_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
    try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 0), wait_ov.result_ext);

    var out_buf: [256]u8 = @splat(0);
    var read_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
    try std.testing.expectEqualStrings(
        "SLOWFILE\nhi:a\nhi:b\nhi:world\nsub=hi\nHI\nhi:outer\nfor=hi\n",
        out_buf[0..@intCast(read_ov.result_ext)],
    );

    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
}
