//! Zero-relocation Hourglass Bash Frontend Runtime (`runtime.zig`).
//! Lowers parsed POSIX/Bash scripts into SSA Resume kernel (`SrkFunc`) ops
//! (`call_host` + `safepoint_poll`), executing pipelines asynchronously over
//! `VirtualPipe` + `FiberScheduler` with zero blocking I/O and zero relocations.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const func_mod = @import("../../srk/func.zig");
const op_mod = @import("../../srk/opcode.zig");
const frame_mod = @import("../../interp/frame.zig");
const despatch = @import("../../interp/despatch.zig");
const virtual_io = @import("../../host/virtual_io.zig");
const scheduler = @import("../../host/scheduler.zig");
const env_mod = @import("env_state.zig");
const parser_mod = @import("parser.zig");
const expand_mod = @import("expand.zig");

pub const ExecExternalFn = *const fn (
    ctx: ?*anyopaque,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    stdout_buf: *arena_mod.PalVec(u8),
    stderr_buf: *arena_mod.PalVec(u8),
) i32;

pub const ReadFileFn = *const fn (
    ctx: ?*anyopaque,
    path: []const u8,
    out_buf: *arena_mod.PalVec(u8),
) bool;

pub const WriteFileFn = *const fn (
    ctx: ?*anyopaque,
    path: []const u8,
    data: []const u8,
    append: bool,
) bool;

pub const StatFileResult = struct {
    exists: bool = false,
    is_dir: bool = false,
    size: u64 = 0,
};

pub const StatFileFn = *const fn (
    ctx: ?*anyopaque,
    path: []const u8,
) StatFileResult;

pub const AsyncOpResult = enum(u8) {
    completed = 0,
    pending = 1,
};

pub const BashAsyncHost = struct {
    ctx: ?*anyopaque = null,
    /// Starts an external command asynchronously. Returns `true` if started
    /// (fiber will suspend until `session.resumeExternal(exit_code)`).
    start_exec_fn: ?*const fn (ctx: ?*anyopaque, argv: []const []const u8, stdin_bytes: []const u8) bool = null,
    /// Generic Overlapped-backed Bash builtin (e.g. backed by a Rust `async fn`).
    /// Returns `true` if `argv[0]` matched; if `ov.flags & FLAG_COMPLETED == 0`,
    /// `BashSession` parks directly via `FiberScheduler.parkOnOverlapped`.
    start_overlapped_builtin_fn: ?*const fn (
        ctx: ?*anyopaque,
        argv: []const []const u8,
        stdin_bytes: []const u8,
        ov: *pal_abi.Overlapped,
        out_buf: [*]u8,
        out_cap: usize,
    ) bool = null,
    /// Async PAL VFS read (`<`, `cat <file>`, `source`).
    start_read_fn: ?*const fn (ctx: ?*anyopaque, path: []const u8, out_buf: *arena_mod.PalVec(u8), ok_out: *bool) AsyncOpResult = null,
    /// Async PAL VFS write (`>`, `>>`, `2>`, `2>>`).
    start_write_fn: ?*const fn (ctx: ?*anyopaque, path: []const u8, data: []const u8, append: bool, ok_out: *bool) AsyncOpResult = null,
    /// Async PAL VFS stat (`test -e/-f/-d/-s`).
    start_stat_fn: ?*const fn (ctx: ?*anyopaque, path: []const u8, out_stat: *StatFileResult) AsyncOpResult = null,
    /// Flushes builtin stdout/stderr bytes.
    flush_output_fn: ?*const fn (ctx: ?*anyopaque, stdout_bytes: []const u8, stderr_bytes: []const u8) void = null,
    /// Optional external AST parser (e.g. `brush-parser` over `BSH1` in `ddlj.wasm`).
    /// Must return a decoded `parser_mod.List` and populate `out_backing.*` with an
    /// arena-allocated backing buffer that keeps all slices in the List valid.
    parse_script_fn: ?*const fn (
        ctx: ?*anyopaque,
        arena: *arena_mod.PalArena,
        script: []const u8,
        out_backing: *[]u8,
    ) ?parser_mod.List = null,
};

pub const FeedKind = enum(u8) {
    empty = 0,
    need_more_input = 1,
    ran = 2,
    syntax_error = 3,
};

pub const FeedOutcome = struct {
    kind: FeedKind,
    status: i32 = 0,
};

/// Stateful incremental REPL session wrapping a persistent `BashRuntime`.
/// Accumulates multiline input chunks until `parser.checkCompleteness` reports
/// `.complete`, then executes on the runtime without losing shell state.
pub const ReplSession = struct {
    rt: *BashRuntime,
    pending: arena_mod.PalVec(u8) = .{},

    pub fn init(rt: *BashRuntime) ReplSession {
        return .{ .rt = rt };
    }

    pub fn deinit(self: *ReplSession) void {
        self.pending.deinit(self.rt.arena);
    }

    pub fn reset(self: *ReplSession) void {
        self.pending.items.len = 0;
    }

    pub fn classifyLine(self: *const ReplSession, line: []const u8) parser_mod.Completeness {
        return parser_mod.checkCompleteness(self.rt.arena, line);
    }

    pub fn feed(
        self: *ReplSession,
        chunk: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) FeedOutcome {
        if (!self.pending.appendSlice(self.rt.arena, chunk)) {
            return .{ .kind = .syntax_error, .status = 1 };
        }
        const comp = parser_mod.checkCompleteness(self.rt.arena, self.pending.items);
        switch (comp) {
            .empty => {
                self.pending.items.len = 0;
                return .{ .kind = .empty, .status = self.rt.env.last_status };
            },
            .incomplete => return .{ .kind = .need_more_input, .status = 0 },
            .syntax_error => {
                self.pending.items.len = 0;
                _ = stderr_buf.appendSlice(self.rt.arena, "bash: syntax error\n");
                self.rt.env.last_status = 2;
                return .{ .kind = .syntax_error, .status = 2 };
            },
            .complete => {
                const res = self.rt.evalScript(self.pending.items, &.{}, stdout_buf, stderr_buf);
                self.pending.items.len = 0;
                if (res.isErr()) {
                    self.rt.env.last_status = 1;
                    return .{ .kind = .syntax_error, .status = 1 };
                }
                return .{ .kind = .ran, .status = res.ok };
            },
        }
    }
};

pub const BashRuntime = struct {
    arena: *arena_mod.PalArena,
    env: env_mod.ShellEnv,
    io_tbl: virtual_io.VirtualIoTable = .{},
    exec_ctx: ?*anyopaque = null,
    exec_fn: ?ExecExternalFn = null,
    vfs_ctx: ?*anyopaque = null,
    read_file_fn: ?ReadFileFn = null,
    write_file_fn: ?WriteFileFn = null,
    stat_file_fn: ?StatFileFn = null,
    external_sched: ?*scheduler.FiberScheduler = null,
    session_ctx: ?*BashSession = null,
    breaking: bool = false,
    continuing: bool = false,

    pub fn init(arena: *arena_mod.PalArena, cwd: []const u8) ?BashRuntime {
        const env = env_mod.ShellEnv.init(arena, cwd) orelse return null;
        return .{ .arena = arena, .env = env };
    }

    pub fn deinit(self: *BashRuntime) void {
        self.io_tbl.deinit(self.arena);
        self.env.deinit(self.arena);
    }

    /// Evaluates a Bash script string by lowering its command list into SRK
    /// (`SrkFunc`) and running it cooperatively on the Cold Interpreter / `FiberScheduler`.
    pub fn evalScript(
        self: *BashRuntime,
        src: []const u8,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) errors.Result(i32) {
        var p = parser_mod.Parser.init(self.arena, src);
        var list = p.parseScript() orelse {
            return .{ .err = if (p.incomplete_hit) .invalid_srk else .invalid_srk };
        };
        defer list.deinit(self.arena);

        return self.execListViaSrk(&list, stdin_bytes, stdout_buf, stderr_buf);
    }

    fn execListViaSrk(
        self: *BashRuntime,
        list: *const parser_mod.List,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) errors.Result(i32) {
        // Lower the top-level list entries into an SRK `SrkFunc` with a
        // `safepoint_poll` before each pipeline and `call_host` executing each
        // pipeline stage so every shell turn is cooperatively preemptable!
        var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 0, .result_type = .i32 };
        defer f.deinit(self.arena);

        const b0 = f.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
        var last_val = f.emitConstI32(self.arena, b0, 0) orelse return .{ .err = .out_of_memory };

        for (list.entries.items, 0..) |_, idx| {
            _ = f.emitSafepointPoll(self.arena, b0) orelse return .{ .err = .out_of_memory };
            const idx_v = f.emitConstI32(self.arena, b0, @intCast(idx)) orelse return .{ .err = .out_of_memory };
            last_val = f.emitCallHost(self.arena, b0, 1, .i32, &.{idx_v}) orelse return .{ .err = .out_of_memory };
        }
        _ = f.emitRet(self.arena, b0, last_val) orelse return .{ .err = .out_of_memory };

        const ListExecCtx = struct {
            rt: *BashRuntime,
            list: *const parser_mod.List,
            stdin_bytes: []const u8,
            stdout_buf: *arena_mod.PalVec(u8),
            stderr_buf: *arena_mod.PalVec(u8),
            skip_next: bool = false,

            fn onHost(ctx_ptr: ?*anyopaque, _: u16, args: []const u64, out_val: *u64) despatch.HostCallOutcome {
                const c: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                const entry_idx: usize = @intCast(args[0]);
                if (c.rt.env.exited or c.rt.env.returning or c.rt.breaking or c.rt.continuing) {
                    out_val.* = @as(u32, @bitCast(c.rt.env.last_status));
                    return .completed;
                }
                const entry = &c.list.entries.items[entry_idx];
                if (c.skip_next) {
                    c.skip_next = false;
                    // Chain skip through consecutive &&/|| of the same polarity.
                    if (entry.op == .and_if and c.rt.env.last_status != 0) c.skip_next = true;
                    if (entry.op == .or_if and c.rt.env.last_status == 0) c.skip_next = true;
                    out_val.* = @as(u32, @bitCast(c.rt.env.last_status));
                    return .completed;
                }

                if (entry.op == .bg) {
                    // Background job (`&`): run in an isolated subshell snapshot so mutations
                    // never leak into the parent shell; parent sees exit status 0 per POSIX.
                    if (c.rt.env.cloneForSubshell(c.rt.arena)) |bg_env_init| {
                        var bg_env = bg_env_init;
                        defer bg_env.deinit(c.rt.arena);
                        var bg_rt: BashRuntime = .{
                            .arena = c.rt.arena,
                            .env = bg_env,
                            .exec_ctx = c.rt.exec_ctx,
                            .exec_fn = c.rt.exec_fn,
                            .vfs_ctx = c.rt.vfs_ctx,
                            .read_file_fn = c.rt.read_file_fn,
                            .write_file_fn = c.rt.write_file_fn,
                        };
                        _ = bg_rt.execPipeline(&entry.pipeline, c.stdin_bytes, c.stdout_buf, c.stderr_buf);
                        bg_rt.io_tbl.deinit(c.rt.arena);
                        bg_env = bg_rt.env;
                    }
                    c.rt.env.last_status = 0;
                    out_val.* = 0;
                    return .completed;
                }

                const status = c.rt.execPipeline(&entry.pipeline, c.stdin_bytes, c.stdout_buf, c.stderr_buf);
                c.rt.env.last_status = status;
                if (entry.op == .and_if and status != 0) c.skip_next = true;
                if (entry.op == .or_if and status == 0) c.skip_next = true;
                if (c.rt.env.errexit and status != 0 and entry.op == .seq) {
                    c.rt.env.exited = true;
                    c.rt.env.exit_code = status;
                }
                out_val.* = @as(u32, @bitCast(status));
                return .completed;
            }
        };

        var lctx: ListExecCtx = .{
            .rt = self,
            .list = list,
            .stdin_bytes = stdin_bytes,
            .stdout_buf = stdout_buf,
            .stderr_buf = stderr_buf,
        };

        var local_sched: scheduler.FiberScheduler = .{};
        defer local_sched.deinit(self.arena);
        const sched = self.external_sched orelse &local_sched;
        const env: despatch.InterpEnv = .{
            .arena = self.arena,
            .host = .{ .ctx = &lctx, .call_fn = ListExecCtx.onHost },
        };
        const fid = sched.spawn(self.arena, &f, &.{}, env, 4096) orelse return .{ .err = .out_of_memory };
        const st = sched.step(10_000);
        if (st == .trapped) return .{ .err = .unreachable_trap };
        const sf = sched.get(fid).?;
        const ret_i32: i32 = @bitCast(@as(u32, @truncate(sf.exit_value)));
        return .{ .ok = ret_i32 };
    }

    /// Executes a pipeline (`cmd1 | cmd2 | ...`).
    /// For multi-stage pipelines, spawns one sibling SRK `Fiber` per stage wired
    /// through asynchronous `VirtualPipe` ring buffers on `FiberScheduler`!
    pub fn execPipeline(
        self: *BashRuntime,
        pipe: *const parser_mod.Pipeline,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) i32 {
        const n = pipe.cmds.items.len;
        if (n == 0) return 0;

        var status: i32 = 0;
        if (n == 1) {
            status = self.execCommand(pipe.cmds.items[0], stdin_bytes, stdout_buf, stderr_buf);
        } else {
            status = self.execAsyncPipeline(pipe, stdin_bytes, stdout_buf, stderr_buf);
        }
        if (pipe.negated) {
            status = if (status == 0) 1 else 0;
        }
        return status;
    }

    fn execAsyncPipeline(
        self: *BashRuntime,
        pipe: *const parser_mod.Pipeline,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) i32 {
        const n = pipe.cmds.items.len;
        // Allocate n-1 async VirtualPipes connecting stage[k] -> stage[k+1].
        var pipe_reads = self.arena.allocSlice(u64, n - 1) orelse return 1;
        defer self.arena.freeSlice(pipe_reads);
        var pipe_writes = self.arena.allocSlice(u64, n - 1) orelse return 1;
        defer self.arena.freeSlice(pipe_writes);
        for (0..n - 1) |k| {
            const p = self.io_tbl.createPipe(self.arena) orelse return 1;
            pipe_reads[k] = p.read_h;
            pipe_writes[k] = p.write_h;
        }

        const StreamMode = enum(u8) {
            buffered,
            stream_cat,
            stream_tr_upper,
            stream_tr_lower,
        };

        const StageState = struct {
            rt: *BashRuntime,
            cmd: *const parser_mod.Command,
            stage_idx: usize,
            total_stages: usize,
            in_h: u64,
            out_h: u64,
            initial_stdin: []const u8,
            final_stdout: *arena_mod.PalVec(u8),
            stderr_buf: *arena_mod.PalVec(u8),
            sched: *scheduler.FiberScheduler,
            fid: scheduler.FiberId = 0,
            read_ov: pal_abi.Overlapped = .{},
            chunk: [4096]u8 = undefined,
            accum_in: arena_mod.PalVec(u8) = .{},
            stream_mode: StreamMode = .buffered,
            exit_status: i32 = 0,

            fn emitChunk(s: *@This(), data: []const u8) void {
                if (data.len == 0) return;
                if (s.stream_mode == .buffered) {
                    _ = s.accum_in.appendSlice(s.rt.arena, data);
                    return;
                }
                var scratch: [4096]u8 = undefined;
                const slice = switch (s.stream_mode) {
                    .stream_cat => data,
                    .stream_tr_upper => blk: {
                        for (data, 0..) |c, i| {
                            scratch[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
                        }
                        break :blk scratch[0..data.len];
                    },
                    .stream_tr_lower => blk: {
                        for (data, 0..) |c, i| {
                            scratch[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
                        }
                        break :blk scratch[0..data.len];
                    },
                    .buffered => unreachable,
                };
                if (s.out_h != 0) {
                    var wov: pal_abi.Overlapped = .{};
                    _ = s.rt.io_tbl.write(s.rt.arena, &wov, s.out_h, slice);
                } else {
                    _ = s.final_stdout.appendSlice(s.rt.arena, slice);
                }
            }

            fn onHost(ctx_ptr: ?*anyopaque, host_id: u16, _: []const u64, out_val: *u64) despatch.HostCallOutcome {
                const s: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                // host_id 1: async read next chunk from upstream VirtualPipe (returns 0 on EOF, 1 on more)
                if (host_id == 1) {
                    if (s.in_h == 0) {
                        out_val.* = 0;
                        return .completed;
                    }
                    s.read_ov = .{};
                    _ = s.rt.io_tbl.read(s.rt.arena, &s.read_ov, s.in_h, &s.chunk);
                    if ((@atomicLoad(u32, &s.read_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                        const got: usize = @intCast(s.read_ov.result_ext);
                        if (got == 0) {
                            _ = s.rt.io_tbl.close(s.rt.arena, s.in_h);
                            out_val.* = 0;
                            return .completed;
                        }
                        s.emitChunk(s.chunk[0..got]);
                        out_val.* = 1;
                        return .completed;
                    }
                    // Park this stage fiber on the VirtualPipe's Overlapped!
                    const extract = struct {
                        fn f(ov: *const pal_abi.Overlapped) u64 {
                            return if (ov.result_ext == 0) 0 else ov.result_ext + 1;
                        }
                    }.f;
                    s.sched.parkOnOverlapped(s.fid, &s.read_ov, extract);
                    return .suspend_fiber;
                }
                // host_id 2: commit bytes just delivered by woken Overlapped
                if (host_id == 2) {
                    const got: usize = @intCast(s.read_ov.result_ext);
                    if (got == 0) {
                        _ = s.rt.io_tbl.close(s.rt.arena, s.in_h);
                        out_val.* = 0;
                        return .completed;
                    }
                    s.emitChunk(s.chunk[0..got]);
                    out_val.* = 1;
                    return .completed;
                }
                // host_id 3: finalize streaming stage or run buffered stage command
                if (host_id == 3) {
                    if (s.stream_mode != .buffered and s.stage_idx > 0) {
                        if (s.out_h != 0) {
                            _ = s.rt.io_tbl.close(s.rt.arena, s.out_h);
                        }
                        s.exit_status = 0;
                        out_val.* = 0;
                        return .completed;
                    }
                    const stage_in: []const u8 = if (s.stage_idx == 0) s.initial_stdin else s.accum_in.items;
                    var stage_out: arena_mod.PalVec(u8) = .{};
                    defer stage_out.deinit(s.rt.arena);

                    var sub_env = s.rt.env.cloneForSubshell(s.rt.arena) orelse {
                        s.exit_status = 1;
                        out_val.* = 1;
                        return .completed;
                    };
                    defer sub_env.deinit(s.rt.arena);
                    var sub_rt: BashRuntime = .{
                        .arena = s.rt.arena,
                        .env = sub_env,
                        .exec_ctx = s.rt.exec_ctx,
                        .exec_fn = s.rt.exec_fn,
                        .vfs_ctx = s.rt.vfs_ctx,
                        .read_file_fn = s.rt.read_file_fn,
                        .write_file_fn = s.rt.write_file_fn,
                    };
                    const st = sub_rt.execCommand(s.cmd, stage_in, &stage_out, s.stderr_buf);
                    sub_rt.io_tbl.deinit(s.rt.arena);
                    sub_env = sub_rt.env; // ensure deinit frees updated env
                    s.exit_status = st;

                    if (s.out_h != 0) {
                        // Write downstream in 4096-byte chunks so VirtualPipe readers stream incrementally.
                        var off: usize = 0;
                        while (off < stage_out.items.len) {
                            const end = @min(off + 4096, stage_out.items.len);
                            var wov: pal_abi.Overlapped = .{};
                            _ = s.rt.io_tbl.write(s.rt.arena, &wov, s.out_h, stage_out.items[off..end]);
                            off = end;
                        }
                        _ = s.rt.io_tbl.close(s.rt.arena, s.out_h);
                    } else {
                        _ = s.final_stdout.appendSlice(s.rt.arena, stage_out.items);
                    }
                    out_val.* = @as(u32, @bitCast(st));
                    return .completed;
                }
                return .trap;
            }
        };

        // Build one reusable SRK stage program:
        //   loop: got = host(1); if (got != 0) { if (read_ov was async) host(2) handled; goto loop }
        //   exit = host(3); ret exit;
        // Simpler: host(1) reads/parks; if it parks, upon wake the result is byte count > 0 -> host(2) appends & loops!
        var stage_fn: func_mod.SrkFunc = .{ .id = 0, .result_type = .i32 };
        defer stage_fn.deinit(self.arena);
        const b_read = stage_fn.createBlock(self.arena) orelse return 1;
        const b_check = stage_fn.createBlock(self.arena) orelse return 1;
        const b_exec = stage_fn.createBlock(self.arena) orelse return 1;

        stage_fn.beginBlock(b_read);
        _ = stage_fn.emitSafepointPoll(self.arena, b_read) orelse return 1;
        const r1 = stage_fn.emitCallHost(self.arena, b_read, 1, .i32, &.{}).?;
        _ = stage_fn.emitBrIf(self.arena, b_read, r1, b_check, b_exec).?;

        stage_fn.beginBlock(b_check);
        // If `read_ov` was async-woken, host(2) commits `chunk[0..got]`; if synchronous, host(1) already committed and set `read_ov.result_ext = 0`?
        // Even cleaner: only loop back to b_read; let host(1) commit on sync and host(2) commit ONLY on async by returning 2 on sync vs >0 on async?
        // Actually: host(1) returns `0` on EOF, `1` on sync-committed chunk, and when parked, `extract` returns `ov.result_ext + 2` (or `0` on EOF)!
        // Let's check: if `r1 == 1` -> already committed, jump to b_read! If `r1 > 1` -> async woken, call host(2) then jump to b_read!
        const c1 = stage_fn.emitConstI32(self.arena, b_check, 1).?;
        const need_commit = stage_fn.emitBinary(self.arena, b_check, .icmp_ugt, .i32, r1, c1).?;
        const b_commit = stage_fn.createBlock(self.arena) orelse return 1;
        _ = stage_fn.emitBrIf(self.arena, b_check, need_commit, b_commit, b_read).?;

        stage_fn.beginBlock(b_commit);
        const r2 = stage_fn.emitCallHost(self.arena, b_commit, 2, .i32, &.{}).?;
        _ = stage_fn.emitBrIf(self.arena, b_commit, r2, b_read, b_exec).?;

        stage_fn.beginBlock(b_exec);
        const st_v = stage_fn.emitCallHost(self.arena, b_exec, 3, .i32, &.{}).?;
        _ = stage_fn.emitRet(self.arena, b_exec, st_v).?;

        var sched: scheduler.FiberScheduler = .{};
        defer sched.deinit(self.arena);

        const states = self.arena.allocSlice(StageState, n) orelse return 1;
        defer {
            for (states) |*s| s.accum_in.deinit(self.arena);
            self.arena.freeSlice(states);
        }

        // Spawn stages in reverse or forward order — async VirtualPipe parks readers until writers produce!
        for (0..n) |k| {
            const cmd_k = pipe.cmds.items[k];
            var smode: StreamMode = .buffered;
            if (k > 0 and cmd_k.kind == .simple and cmd_k.simple.redirs.items.len == 0 and cmd_k.simple.assigns.items.len == 0) {
                const ws = cmd_k.simple.words.items;
                if (ws.len == 1 and std.mem.eql(u8, ws[0], "cat")) {
                    smode = .stream_cat;
                } else if (ws.len == 3 and std.mem.eql(u8, ws[0], "tr") and std.mem.eql(u8, ws[1], "a-z") and std.mem.eql(u8, ws[2], "A-Z")) {
                    smode = .stream_tr_upper;
                } else if (ws.len == 3 and std.mem.eql(u8, ws[0], "tr") and std.mem.eql(u8, ws[1], "A-Z") and std.mem.eql(u8, ws[2], "a-z")) {
                    smode = .stream_tr_lower;
                }
            }
            states[k] = .{
                .rt = self,
                .cmd = cmd_k,
                .stage_idx = k,
                .total_stages = n,
                .in_h = if (k > 0) pipe_reads[k - 1] else 0,
                .out_h = if (k + 1 < n) pipe_writes[k] else 0,
                .initial_stdin = stdin_bytes,
                .final_stdout = stdout_buf,
                .stderr_buf = stderr_buf,
                .sched = &sched,
                .stream_mode = smode,
            };
            const s_env: despatch.InterpEnv = .{
                .arena = self.arena,
                .host = .{ .ctx = &states[k], .call_fn = StageState.onHost },
            };
            states[k].fid = sched.spawn(self.arena, &stage_fn, &.{}, s_env, 1024) orelse return 1;
        }

        _ = sched.step(100_000);
        return states[n - 1].exit_status;
    }

    fn cmdSubCallback(ctx_ptr: ?*anyopaque, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
        const self: *BashRuntime = @ptrCast(@alignCast(ctx_ptr.?));
        if (self.session_ctx) |sess| {
            return sess.resolveCmdSub(src, out);
        }
        var sub_env = self.env.cloneForSubshell(self.arena) orelse return false;
        defer sub_env.deinit(self.arena);
        var sub_rt: BashRuntime = .{
            .arena = self.arena,
            .env = sub_env,
            .exec_ctx = self.exec_ctx,
            .exec_fn = self.exec_fn,
            .vfs_ctx = self.vfs_ctx,
            .read_file_fn = self.read_file_fn,
            .write_file_fn = self.write_file_fn,
        };
        var err_buf: arena_mod.PalVec(u8) = .{};
        defer err_buf.deinit(self.arena);
        _ = sub_rt.evalScript(src, &.{}, out, &err_buf);
        sub_rt.io_tbl.deinit(self.arena);
        sub_env = sub_rt.env;
        return true;
    }

    fn execCommand(
        self: *BashRuntime,
        cmd: *const parser_mod.Command,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) i32 {
        switch (cmd.kind) {
            .simple => return self.execSimple(&cmd.simple, stdin_bytes, stdout_buf, stderr_buf),
            .func_def => {
                return if (self.env.setFunc(self.arena, cmd.func_name, cmd.func_body_src)) 0 else 1;
            },
            .group => {
                const body = cmd.body orelse return 0;
                const r = self.execListViaSrk(body, stdin_bytes, stdout_buf, stderr_buf);
                return if (r.isErr()) 1 else r.ok;
            },
            .subshell => {
                const body = cmd.body orelse return 0;
                var sub_env = self.env.cloneForSubshell(self.arena) orelse return 1;
                defer sub_env.deinit(self.arena);
                var sub_rt: BashRuntime = .{
                    .arena = self.arena,
                    .env = sub_env,
                    .exec_ctx = self.exec_ctx,
                    .exec_fn = self.exec_fn,
                };
                const r = sub_rt.execListViaSrk(body, stdin_bytes, stdout_buf, stderr_buf);
                sub_rt.io_tbl.deinit(self.arena);
                sub_env = sub_rt.env;
                return if (r.isErr()) 1 else r.ok;
            },
            .if_stmt => {
                const cond = cmd.cond orelse return 0;
                const cr = self.execListViaSrk(cond, stdin_bytes, stdout_buf, stderr_buf);
                const cstatus = if (cr.isErr()) 1 else cr.ok;
                if (cstatus == 0) {
                    if (cmd.body) |b| {
                        const br = self.execListViaSrk(b, stdin_bytes, stdout_buf, stderr_buf);
                        return if (br.isErr()) 1 else br.ok;
                    }
                    return 0;
                } else if (cmd.else_body) |eb| {
                    const er = self.execListViaSrk(eb, stdin_bytes, stdout_buf, stderr_buf);
                    return if (er.isErr()) 1 else er.ok;
                }
                return 0;
            },
            .while_stmt => {
                const cond = cmd.cond orelse return 0;
                const body = cmd.body orelse return 0;
                var last: i32 = 0;
                var guard_iters: usize = 0;
                while (!self.env.exited and !self.env.returning and guard_iters < 10_000) : (guard_iters += 1) {
                    const cr = self.execListViaSrk(cond, stdin_bytes, stdout_buf, stderr_buf);
                    const cst = if (cr.isErr()) 1 else cr.ok;
                    const keep = if (cmd.is_until) (cst != 0) else (cst == 0);
                    if (!keep) break;
                    const br = self.execListViaSrk(body, stdin_bytes, stdout_buf, stderr_buf);
                    last = if (br.isErr()) 1 else br.ok;
                    if (self.breaking) {
                        self.breaking = false;
                        break;
                    }
                    if (self.continuing) {
                        self.continuing = false;
                        continue;
                    }
                }
                return last;
            },
            .for_stmt => {
                const body = cmd.body orelse return 0;
                var ectx: expand_mod.ExpandCtx = .{
                    .arena = self.arena,
                    .env = &self.env,
                    .cmdsub_ctx = self,
                    .cmdsub_fn = cmdSubCallback,
                };
                var last: i32 = 0;
                if (!cmd.for_has_in) {
                    var pos_copy: arena_mod.PalVec([]u8) = .{};
                    defer {
                        for (pos_copy.items) |p| self.arena.freeSlice(p);
                        pos_copy.deinit(self.arena);
                    }
                    for (self.env.pos_args.items) |pa| {
                        const dup = env_mod.ShellEnv.dupBytes(self.arena, pa) orelse return 1;
                        if (!pos_copy.append(self.arena, dup)) {
                            self.arena.freeSlice(dup);
                            return 1;
                        }
                    }
                    for (pos_copy.items) |val| {
                        if (self.env.exited or self.env.returning) break;
                        if (!self.env.setVar(self.arena, cmd.for_var, val, false)) return 1;
                        const br = self.execListViaSrk(body, stdin_bytes, stdout_buf, stderr_buf);
                        last = if (br.isErr()) 1 else br.ok;
                        if (self.breaking) {
                            self.breaking = false;
                            break;
                        }
                        if (self.continuing) {
                            self.continuing = false;
                            continue;
                        }
                    }
                    return last;
                }
                for (cmd.for_words.items) |w| {
                    if (self.env.exited or self.env.returning) break;
                    const expanded = expand_mod.expandWord(&ectx, w) orelse return 1;
                    defer self.arena.freeSlice(expanded);
                    if (!self.env.setVar(self.arena, cmd.for_var, expanded, false)) return 1;
                    const br = self.execListViaSrk(body, stdin_bytes, stdout_buf, stderr_buf);
                    last = if (br.isErr()) 1 else br.ok;
                    if (self.breaking) {
                        self.breaking = false;
                        break;
                    }
                    if (self.continuing) {
                        self.continuing = false;
                        continue;
                    }
                }
                return last;
            },
            .case_stmt => {
                var ectx: expand_mod.ExpandCtx = .{
                    .arena = self.arena,
                    .env = &self.env,
                    .cmdsub_ctx = self,
                    .cmdsub_fn = cmdSubCallback,
                };
                const subj = expand_mod.expandWord(&ectx, cmd.case_word) orelse return 1;
                defer self.arena.freeSlice(subj);
                for (cmd.case_arms.items) |*arm| {
                    var matched = false;
                    for (arm.patterns.items) |pat_raw| {
                        const pat = expand_mod.expandWord(&ectx, pat_raw) orelse return 1;
                        defer self.arena.freeSlice(pat);
                        if (globMatch(pat, subj)) {
                            matched = true;
                            break;
                        }
                    }
                    if (matched) {
                        if (arm.body) |b| {
                            const br = self.execListViaSrk(b, stdin_bytes, stdout_buf, stderr_buf);
                            return if (br.isErr()) 1 else br.ok;
                        }
                        return 0;
                    }
                }
                return 0;
            },
            .arith_cmd => {
                const val = expand_mod.evalArithMut(self.arena, &self.env, cmd.arith_expr);
                return if (val != 0) 0 else 1;
            },
        }
    }

    fn execSimple(
        self: *BashRuntime,
        sc: *const parser_mod.SimpleCmd,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        stderr_buf: *arena_mod.PalVec(u8),
    ) i32 {
        var ectx: expand_mod.ExpandCtx = .{
            .arena = self.arena,
            .env = &self.env,
            .cmdsub_ctx = self,
            .cmdsub_fn = cmdSubCallback,
        };

        // Pure variable / array assignments (`A=1 B=(x y) C[k]=v A+=2`)
        if (sc.words.items.len == 0) {
            for (sc.assigns.items) |a| {
                if (!self.applyAssignment(&ectx, a.name, a.val, false)) return 1;
            }
            return self.env.last_status;
        }

        // Expand argv (brace expansion followed by parameter/quote expansion)
        var argv: arena_mod.PalVec([]const u8) = .{};
        defer {
            for (argv.items) |a| self.arena.freeSlice(@constCast(a));
            argv.deinit(self.arena);
        }
        for (sc.words.items) |w| {
            var braced: arena_mod.PalVec([]u8) = .{};
            defer {
                for (braced.items) |bw| self.arena.freeSlice(bw);
                braced.deinit(self.arena);
            }
            if (!expand_mod.expandBraces(self.arena, w, &braced)) return 1;
            for (braced.items) |bw| {
                const exp = expand_mod.expandWord(&ectx, bw) orelse return 1;
                if (!argv.append(self.arena, exp)) {
                    self.arena.freeSlice(exp);
                    return 1;
                }
            }
        }
        if (argv.items.len == 0) return 0;

        // Apply per-command temporary environment assignments (`FOO=bar cmd`) and
        // restore parent `ShellEnv` unconditionally on exit.
        const SavedVar = struct {
            name: []const u8,
            had_prev: bool,
            prev_val: []u8 = &.{},
        };
        var saved_vars: arena_mod.PalVec(SavedVar) = .{};
        defer {
            var si = saved_vars.items.len;
            while (si > 0) {
                si -= 1;
                const sv = saved_vars.items[si];
                if (sv.had_prev) {
                    _ = self.env.setVar(self.arena, sv.name, sv.prev_val, false);
                    self.arena.freeSlice(sv.prev_val);
                } else {
                    self.env.unsetVar(self.arena, sv.name);
                }
            }
            saved_vars.deinit(self.arena);
        }
        for (sc.assigns.items) |a| {
            const val = expand_mod.expandWord(&ectx, a.val) orelse return 1;
            defer self.arena.freeSlice(val);
            if (self.env.getVar(a.name)) |prev| {
                const dup = env_mod.ShellEnv.dupBytes(self.arena, prev) orelse return 1;
                if (!saved_vars.append(self.arena, .{ .name = a.name, .had_prev = true, .prev_val = dup })) {
                    self.arena.freeSlice(dup);
                    return 1;
                }
            } else {
                if (!saved_vars.append(self.arena, .{ .name = a.name, .had_prev = false })) return 1;
            }
            if (!self.env.setVar(self.arena, a.name, val, true)) return 1;
        }

        // Resolve redirections (`>`, `>>`, `<`, `2>`, `2>>`, `2>&1`).
        var redir_in_buf: arena_mod.PalVec(u8) = .{};
        defer redir_in_buf.deinit(self.arena);
        var eff_stdin = stdin_bytes;

        var redir_out_buf: arena_mod.PalVec(u8) = .{};
        defer redir_out_buf.deinit(self.arena);
        var redir_err_buf: arena_mod.PalVec(u8) = .{};
        defer redir_err_buf.deinit(self.arena);

        var out_target: ?[]u8 = null;
        defer if (out_target) |p| self.arena.freeSlice(p);
        var out_append = false;

        var err_target: ?[]u8 = null;
        defer if (err_target) |p| self.arena.freeSlice(p);
        var err_append = false;
        var err_to_out = false;

        for (sc.redirs.items) |r| {
            switch (r.kind) {
                .err_to_out => err_to_out = true,
                .heredoc_literal => {
                    redir_in_buf.items.len = 0;
                    _ = redir_in_buf.appendSlice(self.arena, r.target);
                    eff_stdin = redir_in_buf.items;
                },
                .heredoc => {
                    const exp_hd = expand_mod.expandWord(&ectx, r.target) orelse return 1;
                    defer self.arena.freeSlice(exp_hd);
                    redir_in_buf.items.len = 0;
                    _ = redir_in_buf.appendSlice(self.arena, exp_hd);
                    eff_stdin = redir_in_buf.items;
                },
                .herestring => {
                    const exp_hs = expand_mod.expandWord(&ectx, r.target) orelse return 1;
                    defer self.arena.freeSlice(exp_hs);
                    redir_in_buf.items.len = 0;
                    _ = redir_in_buf.appendSlice(self.arena, exp_hs);
                    _ = redir_in_buf.append(self.arena, '\n');
                    eff_stdin = redir_in_buf.items;
                },
                .in_file => {
                    const path = expand_mod.expandWord(&ectx, r.target) orelse return 1;
                    defer self.arena.freeSlice(path);
                    const rf = self.read_file_fn orelse {
                        _ = stderr_buf.appendSlice(self.arena, "bash: input redirection unavailable\n");
                        return 1;
                    };
                    redir_in_buf.items.len = 0;
                    if (!rf(self.vfs_ctx, path, &redir_in_buf)) {
                        _ = stderr_buf.appendSlice(self.arena, path);
                        _ = stderr_buf.appendSlice(self.arena, ": No such file or directory\n");
                        return 1;
                    }
                    eff_stdin = redir_in_buf.items;
                },
                .out_trunc, .out_append => {
                    const path = expand_mod.expandWord(&ectx, r.target) orelse return 1;
                    if (out_target) |old| self.arena.freeSlice(old);
                    out_target = path;
                    out_append = (r.kind == .out_append);
                },
                .err_trunc, .err_append => {
                    const path = expand_mod.expandWord(&ectx, r.target) orelse return 1;
                    if (err_target) |old| self.arena.freeSlice(old);
                    err_target = path;
                    err_append = (r.kind == .err_append);
                },
            }
        }

        const eff_stdout = if (out_target != null) &redir_out_buf else stdout_buf;
        const eff_stderr = if (err_to_out)
            eff_stdout
        else if (err_target != null)
            &redir_err_buf
        else
            stderr_buf;

        const status = self.dispatchSimple(argv.items, eff_stdin, eff_stdout, eff_stderr);

        if (out_target) |path| {
            if (self.write_file_fn) |wf| {
                if (!wf(self.vfs_ctx, path, redir_out_buf.items, out_append)) {
                    _ = stderr_buf.appendSlice(self.arena, path);
                    _ = stderr_buf.appendSlice(self.arena, ": cannot write file\n");
                    return 1;
                }
            } else {
                _ = stderr_buf.appendSlice(self.arena, "bash: output redirection unavailable\n");
                return 1;
            }
        }
        if (err_target) |path| {
            if (!err_to_out) {
                if (self.write_file_fn) |wf| {
                    if (!wf(self.vfs_ctx, path, redir_err_buf.items, err_append)) {
                        _ = stderr_buf.appendSlice(self.arena, path);
                        _ = stderr_buf.appendSlice(self.arena, ": cannot write file\n");
                        return 1;
                    }
                } else {
                    _ = stderr_buf.appendSlice(self.arena, "bash: stderr redirection unavailable\n");
                    return 1;
                }
            }
        }
        return status;
    }

    fn dispatchSimple(
        self: *BashRuntime,
        argv: []const []const u8,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        eff_stderr: *arena_mod.PalVec(u8),
    ) i32 {
        const cmd_name = argv[0];
        const cmd_args = argv[1..];

        // Core POSIX/Bash builtins
        if (std.mem.eql(u8, cmd_name, "true") or std.mem.eql(u8, cmd_name, ":")) return 0;
        if (std.mem.eql(u8, cmd_name, "false")) return 1;
        if (std.mem.eql(u8, cmd_name, "echo")) return builtinEcho(self.arena, cmd_args, stdout_buf);
        if (std.mem.eql(u8, cmd_name, "printf")) return builtinPrintf(self.arena, cmd_args, stdout_buf);
        if (std.mem.eql(u8, cmd_name, "eval")) {
            if (cmd_args.len == 0) return 0;
            var joined: arena_mod.PalVec(u8) = .{};
            defer joined.deinit(self.arena);
            for (cmd_args, 0..) |a, idx| {
                if (idx > 0) _ = joined.append(self.arena, ' ');
                _ = joined.appendSlice(self.arena, a);
            }
            if (self.session_ctx) |sess| {
                return if (sess.queueEval(joined.items)) 0 else 1;
            }
            const r = self.evalScript(joined.items, stdin_bytes, stdout_buf, eff_stderr);
            return if (r.isErr()) 1 else r.ok;
        }
        if (std.mem.eql(u8, cmd_name, "command")) {
            if (cmd_args.len == 0) return 0;
            if (std.mem.eql(u8, cmd_args[0], "-v") or std.mem.eql(u8, cmd_args[0], "-V")) {
                if (cmd_args.len < 2) return 1;
                const target = cmd_args[1];
                if (isShellBuiltin(target) or self.env.getFunc(target) != null) {
                    _ = stdout_buf.appendSlice(self.arena, target);
                    _ = stdout_buf.append(self.arena, '\n');
                    return 0;
                }
                return 1;
            }
            return self.dispatchSimple(cmd_args, stdin_bytes, stdout_buf, eff_stderr);
        }
        if (std.mem.eql(u8, cmd_name, "type")) {
            var rc: i32 = 0;
            for (cmd_args) |target| {
                if (isShellBuiltin(target)) {
                    _ = stdout_buf.appendSlice(self.arena, target);
                    _ = stdout_buf.appendSlice(self.arena, " is a shell builtin\n");
                } else if (self.env.getFunc(target) != null) {
                    _ = stdout_buf.appendSlice(self.arena, target);
                    _ = stdout_buf.appendSlice(self.arena, " is a function\n");
                } else {
                    rc = 1;
                }
            }
            return rc;
        }
        if (std.mem.eql(u8, cmd_name, "local") or std.mem.eql(u8, cmd_name, "declare") or std.mem.eql(u8, cmd_name, "typeset")) {
            var ectx: expand_mod.ExpandCtx = .{ .arena = self.arena, .env = &self.env };
            var is_assoc = false;
            var is_arr = false;
            var is_ro = false;
            var is_exp = false;
            var is_int = false;
            for (cmd_args) |arg| {
                if (arg.len >= 2 and arg[0] == '-' and std.mem.indexOfScalar(u8, arg, '=') == null) {
                    for (arg[1..]) |fl| {
                        if (fl == 'A') is_assoc = true;
                        if (fl == 'a') is_arr = true;
                        if (fl == 'r') is_ro = true;
                        if (fl == 'x') is_exp = true;
                        if (fl == 'i') is_int = true;
                    }
                    continue;
                }
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                    const lhs = arg[0..eq];
                    const rhs = arg[eq + 1 ..];
                    const base = if (std.mem.indexOfScalar(u8, lhs, '[')) |lb| lhs[0..lb] else if (std.mem.endsWith(u8, lhs, "+")) lhs[0 .. lhs.len - 1] else lhs;
                    if (is_assoc) _ = self.env.declareArray(self.arena, base, true) else if (is_arr) _ = self.env.declareArray(self.arena, base, false);
                    if (is_int) {
                        const iv = expand_mod.evalArithMut(self.arena, &self.env, rhs);
                        var ibuf: arena_mod.PalVec(u8) = .{};
                        defer ibuf.deinit(self.arena);
                        appendIntDec(self.arena, &ibuf, iv);
                        if (!self.env.setVar(self.arena, base, ibuf.items, is_exp)) return 1;
                    } else {
                        if (!self.applyAssignment(&ectx, lhs, rhs, is_exp)) return 1;
                    }
                    if (is_ro) _ = self.env.setReadonly(self.arena, base);
                } else {
                    if (is_assoc) {
                        _ = self.env.declareArray(self.arena, arg, true);
                    } else if (is_arr) {
                        _ = self.env.declareArray(self.arena, arg, false);
                    } else if (self.env.getVar(arg) == null) {
                        _ = self.env.setVar(self.arena, arg, "", is_exp);
                    } else if (is_exp) {
                        if (self.env.getVar(arg)) |v| _ = self.env.setVar(self.arena, arg, v, true);
                    }
                    if (is_ro) _ = self.env.setReadonly(self.arena, arg);
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "readonly")) {
            var ectx: expand_mod.ExpandCtx = .{ .arena = self.arena, .env = &self.env };
            for (cmd_args) |arg| {
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                    const lhs = arg[0..eq];
                    const rhs = arg[eq + 1 ..];
                    if (!self.applyAssignment(&ectx, lhs, rhs, false)) return 1;
                    _ = self.env.setReadonly(self.arena, lhs);
                } else {
                    _ = self.env.setReadonly(self.arena, arg);
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "trap")) {
            if (cmd_args.len >= 2) {
                const action = if (std.mem.eql(u8, cmd_args[0], "-")) "" else cmd_args[0];
                for (cmd_args[1..]) |sig| {
                    if (std.mem.eql(u8, sig, "EXIT") or std.mem.eql(u8, sig, "0")) {
                        _ = self.env.setTrapExit(self.arena, action);
                    } else if (std.mem.eql(u8, sig, "ERR")) {
                        _ = self.env.setTrapErr(self.arena, action);
                    }
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "shopt")) {
            var mode: u8 = 0; // 's' = set, 'u' = unset, 'q' = query
            for (cmd_args) |arg| {
                if (std.mem.eql(u8, arg, "-s")) {
                    mode = 's';
                    continue;
                }
                if (std.mem.eql(u8, arg, "-u")) {
                    mode = 'u';
                    continue;
                }
                if (std.mem.eql(u8, arg, "-q")) {
                    mode = 'q';
                    continue;
                }
                const opt_ptr: ?*bool = if (std.mem.eql(u8, arg, "nullglob"))
                    &self.env.nullglob
                else if (std.mem.eql(u8, arg, "dotglob"))
                    &self.env.dotglob
                else if (std.mem.eql(u8, arg, "extglob"))
                    &self.env.extglob
                else if (std.mem.eql(u8, arg, "globstar"))
                    &self.env.globstar
                else
                    null;
                if (opt_ptr) |p| {
                    if (mode == 's') p.* = true else if (mode == 'u') p.* = false else if (mode == 'q') return if (p.*) 0 else 1;
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "alias")) {
            for (cmd_args) |arg| {
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                    _ = self.env.setAlias(self.arena, arg[0..eq], arg[eq + 1 ..]);
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "unalias")) {
            for (cmd_args) |arg| self.env.unsetAlias(self.arena, arg);
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "pwd")) {
            _ = stdout_buf.appendSlice(self.arena, self.env.cwd);
            _ = stdout_buf.append(self.arena, '\n');
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "cd")) {
            const target = if (cmd_args.len > 0) cmd_args[0] else (self.env.getVar("HOME") orelse "/");
            const nc = env_mod.ShellEnv.dupBytes(self.arena, target) orelse return 1;
            self.arena.freeSlice(self.env.cwd);
            self.env.cwd = nc;
            _ = self.env.setVar(self.arena, "PWD", self.env.cwd, true);
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "export")) {
            for (cmd_args) |arg| {
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                    _ = self.env.setVar(self.arena, arg[0..eq], arg[eq + 1 ..], true);
                } else if (self.env.getVar(arg)) |v| {
                    _ = self.env.setVar(self.arena, arg, v, true);
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "unset")) {
            for (cmd_args) |arg| {
                if (std.mem.indexOfScalar(u8, arg, '[')) |lb| {
                    if (std.mem.endsWith(u8, arg, "]")) {
                        self.env.unsetArrayElem(self.arena, arg[0..lb], arg[lb + 1 .. arg.len - 1]);
                        continue;
                    }
                }
                self.env.unsetVar(self.arena, arg);
                self.env.unsetArray(self.arena, arg);
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "exit")) {
            const code: i32 = if (cmd_args.len > 0) (std.fmt.parseInt(i32, cmd_args[0], 10) catch 0) else self.env.last_status;
            self.env.exited = true;
            self.env.exit_code = code;
            return code;
        }
        if (std.mem.eql(u8, cmd_name, "return")) {
            const code: i32 = if (cmd_args.len > 0) (std.fmt.parseInt(i32, cmd_args[0], 10) catch 0) else self.env.last_status;
            self.env.returning = true;
            self.env.last_status = code;
            return code;
        }
        if (std.mem.eql(u8, cmd_name, "break")) {
            self.breaking = true;
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "continue")) {
            self.continuing = true;
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "shift")) {
            const n: usize = if (cmd_args.len > 0) (std.fmt.parseInt(usize, cmd_args[0], 10) catch 1) else 1;
            if (n > self.env.pos_args.items.len) return 1;
            for (self.env.pos_args.items[0..n]) |a| self.arena.freeSlice(a);
            const rem = self.env.pos_args.items.len - n;
            for (0..rem) |i| {
                self.env.pos_args.items[i] = self.env.pos_args.items[i + n];
            }
            self.env.pos_args.items.len = rem;
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "set")) {
            var si: usize = 0;
            while (si < cmd_args.len) : (si += 1) {
                const arg = cmd_args[si];
                if (std.mem.eql(u8, arg, "-o") and si + 1 < cmd_args.len) {
                    si += 1;
                    const opt = cmd_args[si];
                    if (std.mem.eql(u8, opt, "pipefail")) self.env.pipefail = true else if (std.mem.eql(u8, opt, "errexit")) self.env.errexit = true else if (std.mem.eql(u8, opt, "nounset")) self.env.nounset = true;
                } else if (std.mem.eql(u8, arg, "+o") and si + 1 < cmd_args.len) {
                    si += 1;
                    const opt = cmd_args[si];
                    if (std.mem.eql(u8, opt, "pipefail")) self.env.pipefail = false else if (std.mem.eql(u8, opt, "errexit")) self.env.errexit = false else if (std.mem.eql(u8, opt, "nounset")) self.env.nounset = false;
                } else if (std.mem.eql(u8, arg, "-e")) {
                    self.env.errexit = true;
                } else if (std.mem.eql(u8, arg, "+e")) {
                    self.env.errexit = false;
                } else if (std.mem.eql(u8, arg, "-u")) {
                    self.env.nounset = true;
                } else if (std.mem.eql(u8, arg, "+u")) {
                    self.env.nounset = false;
                } else if (std.mem.eql(u8, arg, "-eu") or std.mem.eql(u8, arg, "-ue")) {
                    self.env.errexit = true;
                    self.env.nounset = true;
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "test") or std.mem.eql(u8, cmd_name, "[") or std.mem.eql(u8, cmd_name, "[[")) {
            const is_double = std.mem.eql(u8, cmd_name, "[[");
            const close_tok = if (is_double) "]]" else "]";
            const args_clean = if ((std.mem.eql(u8, cmd_name, "[") or is_double) and cmd_args.len > 0 and std.mem.eql(u8, cmd_args[cmd_args.len - 1], close_tok))
                cmd_args[0 .. cmd_args.len - 1]
            else
                cmd_args;
            return self.builtinTest(args_clean, is_double);
        }
        if (std.mem.eql(u8, cmd_name, "source") or std.mem.eql(u8, cmd_name, ".")) {
            if (cmd_args.len == 0) {
                _ = eff_stderr.appendSlice(self.arena, "source: filename argument required\n");
                return 2;
            }
            const rf = self.read_file_fn orelse {
                _ = eff_stderr.appendSlice(self.arena, "source: VFS unavailable\n");
                return 1;
            };
            var src_buf: arena_mod.PalVec(u8) = .{};
            defer src_buf.deinit(self.arena);
            if (!rf(self.vfs_ctx, cmd_args[0], &src_buf)) {
                _ = eff_stderr.appendSlice(self.arena, cmd_args[0]);
                _ = eff_stderr.appendSlice(self.arena, ": No such file or directory\n");
                return 1;
            }
            const r = self.evalScript(src_buf.items, stdin_bytes, stdout_buf, eff_stderr);
            return if (r.isErr()) 1 else r.ok;
        }
        if (std.mem.eql(u8, cmd_name, "read")) {
            const var_name = if (cmd_args.len > 0) cmd_args[0] else "REPLY";
            if (stdin_bytes.len == 0) return 1;
            const nl = std.mem.indexOfScalar(u8, stdin_bytes, '\n') orelse stdin_bytes.len;
            const line = std.mem.trimEnd(u8, stdin_bytes[0..nl], "\r");
            _ = self.env.setVar(self.arena, var_name, line, false);
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "cat")) {
            if (cmd_args.len == 0) {
                if (stdin_bytes.len > 0) {
                    _ = stdout_buf.appendSlice(self.arena, stdin_bytes);
                } else if (self.read_file_fn) |rf| {
                    var fbuf: arena_mod.PalVec(u8) = .{};
                    defer fbuf.deinit(self.arena);
                    if (rf(self.vfs_ctx, "/dev/stdin", &fbuf)) {
                        _ = stdout_buf.appendSlice(self.arena, fbuf.items);
                    }
                }
                return 0;
            }
            var rc: i32 = 0;
            for (cmd_args) |arg| {
                if (std.mem.eql(u8, arg, "-")) {
                    _ = stdout_buf.appendSlice(self.arena, stdin_bytes);
                } else if (self.read_file_fn) |rf| {
                    var fbuf: arena_mod.PalVec(u8) = .{};
                    defer fbuf.deinit(self.arena);
                    if (rf(self.vfs_ctx, arg, &fbuf)) {
                        _ = stdout_buf.appendSlice(self.arena, fbuf.items);
                    } else {
                        _ = eff_stderr.appendSlice(self.arena, "cat: ");
                        _ = eff_stderr.appendSlice(self.arena, arg);
                        _ = eff_stderr.appendSlice(self.arena, ": No such file or directory\n");
                        rc = 1;
                    }
                } else {
                    rc = 1;
                }
            }
            return rc;
        }
        if (std.mem.eql(u8, cmd_name, "tr")) {
            return builtinTr(self.arena, cmd_args, stdin_bytes, stdout_buf);
        }

        // User-defined shell function dispatch (with saved/restored positional params)
        if (self.env.getFunc(cmd_name)) |func_body_ref| {
            if (self.session_ctx) |sess| {
                return if (sess.queueFuncCall(func_body_ref, cmd_args)) 0 else 1;
            }
            const body_copy = env_mod.ShellEnv.dupBytes(self.arena, func_body_ref) orelse return 1;
            defer self.arena.freeSlice(body_copy);

            const saved_pos = self.env.pos_args;
            self.env.pos_args = .{};
            defer {
                for (self.env.pos_args.items) |a| self.arena.freeSlice(a);
                self.env.pos_args.deinit(self.arena);
                self.env.pos_args = saved_pos;
            }
            if (!self.env.setPosArgs(self.arena, cmd_args)) return 1;

            const prev_returning = self.env.returning;
            self.env.returning = false;
            const res = self.evalScript(body_copy, stdin_bytes, stdout_buf, eff_stderr);
            self.env.returning = prev_returning;
            return if (res.isErr()) 1 else res.ok;
        }

        // External command hook (routes to WASM / ARM64 ELF / native PAL / Kabibi builtins)
        if (self.exec_fn) |ef| {
            return ef(self.exec_ctx, argv, stdin_bytes, stdout_buf, eff_stderr);
        }
        _ = eff_stderr.appendSlice(self.arena, cmd_name);
        _ = eff_stderr.appendSlice(self.arena, ": command not found\n");
        return 127;
    }

    fn applyAssignment(
        self: *BashRuntime,
        ectx: *expand_mod.ExpandCtx,
        raw_name: []const u8,
        raw_val: []const u8,
        export_flag: bool,
    ) bool {
        var name = raw_name;
        var append_mode = false;
        if (name.len > 1 and name[name.len - 1] == '+') {
            append_mode = true;
            name = name[0 .. name.len - 1];
        }
        // Array literal `(elem1 elem2 ...)` or `([k]=v ...)`
        if (raw_val.len >= 2 and raw_val[0] == '(' and raw_val[raw_val.len - 1] == ')') {
            const inner = std.mem.trim(u8, raw_val[1 .. raw_val.len - 1], " \t\r\n");
            const is_assoc = if (self.env.getArray(name)) |a| a.assoc else false;
            if (!append_mode) {
                self.env.unsetArray(self.arena, name);
                if (is_assoc) _ = self.env.declareArray(self.arena, name, true) else _ = self.env.declareArray(self.arena, name, false);
            }
            var pos: usize = 0;
            while (pos < inner.len) {
                while (pos < inner.len and (inner[pos] == ' ' or inner[pos] == '\t' or inner[pos] == '\n' or inner[pos] == '\r')) : (pos += 1) {}
                if (pos >= inner.len) break;
                const start = pos;
                var in_sq = false;
                var in_dq = false;
                while (pos < inner.len) : (pos += 1) {
                    const ch = inner[pos];
                    if (ch == '\\' and !in_sq and pos + 1 < inner.len) {
                        pos += 1;
                        continue;
                    }
                    if (ch == '\'' and !in_dq) in_sq = !in_sq else if (ch == '"' and !in_sq) in_dq = !in_dq else if (!in_sq and !in_dq and (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r')) break;
                }
                const tok = inner[start..pos];
                if (tok.len >= 4 and tok[0] == '[') {
                    if (std.mem.indexOf(u8, tok, "]=")) |rb| {
                        const k_raw = tok[1..rb];
                        const v_raw = tok[rb + 2 ..];
                        const k_exp = expand_mod.expandWord(ectx, k_raw) orelse return false;
                        defer self.arena.freeSlice(k_exp);
                        const v_exp = expand_mod.expandWord(ectx, v_raw) orelse return false;
                        defer self.arena.freeSlice(v_exp);
                        if (!self.env.setArrayElem(self.arena, name, k_exp, v_exp)) return false;
                        continue;
                    }
                }
                var braced: arena_mod.PalVec([]u8) = .{};
                defer {
                    for (braced.items) |bw| self.arena.freeSlice(bw);
                    braced.deinit(self.arena);
                }
                if (!expand_mod.expandBraces(self.arena, tok, &braced)) return false;
                for (braced.items) |bw| {
                    const v_exp = expand_mod.expandWord(ectx, bw) orelse return false;
                    defer self.arena.freeSlice(v_exp);
                    if (!self.env.appendArrayElem(self.arena, name, v_exp)) return false;
                }
            }
            return true;
        }
        // Array element assignment `arr[key]=val`
        if (std.mem.indexOfScalar(u8, name, '[')) |lb| {
            if (std.mem.endsWith(u8, name, "]")) {
                const aname = name[0..lb];
                const k_raw = name[lb + 1 .. name.len - 1];
                const val = expand_mod.expandWord(ectx, raw_val) orelse return false;
                defer self.arena.freeSlice(val);
                const is_assoc = if (self.env.getArray(aname)) |a| a.assoc else false;
                if (is_assoc) {
                    const k_exp = expand_mod.expandWord(ectx, k_raw) orelse return false;
                    defer self.arena.freeSlice(k_exp);
                    return self.env.setArrayElem(self.arena, aname, k_exp, val);
                }
                const idx = expand_mod.evalArith(&self.env, k_raw);
                var kbuf: arena_mod.PalVec(u8) = .{};
                defer kbuf.deinit(self.arena);
                appendIntDec(self.arena, &kbuf, idx);
                return self.env.setArrayElem(self.arena, aname, kbuf.items, val);
            }
        }
        const val = expand_mod.expandWord(ectx, raw_val) orelse return false;
        defer self.arena.freeSlice(val);
        if (append_mode) {
            const cur = self.env.getVar(name) orelse "";
            var joined: arena_mod.PalVec(u8) = .{};
            defer joined.deinit(self.arena);
            _ = joined.appendSlice(self.arena, cur);
            _ = joined.appendSlice(self.arena, val);
            return self.env.setVar(self.arena, name, joined.items, export_flag);
        }
        return self.env.setVar(self.arena, name, val, export_flag);
    }

    fn builtinTest(self: *BashRuntime, args: []const []const u8, glob_eq: bool) i32 {
        var pos: usize = 0;
        const ok = self.evalTestOr(args, &pos, glob_eq);
        return if (ok) 0 else 1;
    }

    fn evalTestOr(self: *BashRuntime, args: []const []const u8, pos: *usize, glob_eq: bool) bool {
        var lhs = self.evalTestAnd(args, pos, glob_eq);
        while (pos.* < args.len and (std.mem.eql(u8, args[pos.*], "||") or std.mem.eql(u8, args[pos.*], "-o"))) {
            pos.* += 1;
            const rhs = self.evalTestAnd(args, pos, glob_eq);
            lhs = lhs or rhs;
        }
        return lhs;
    }

    fn evalTestAnd(self: *BashRuntime, args: []const []const u8, pos: *usize, glob_eq: bool) bool {
        var lhs = self.evalTestPrimary(args, pos, glob_eq);
        while (pos.* < args.len and (std.mem.eql(u8, args[pos.*], "&&") or std.mem.eql(u8, args[pos.*], "-a"))) {
            pos.* += 1;
            const rhs = self.evalTestPrimary(args, pos, glob_eq);
            lhs = lhs and rhs;
        }
        return lhs;
    }

    fn evalTestPrimary(self: *BashRuntime, args: []const []const u8, pos: *usize, glob_eq: bool) bool {
        if (pos.* >= args.len) return false;
        if (std.mem.eql(u8, args[pos.*], "!")) {
            pos.* += 1;
            return !self.evalTestPrimary(args, pos, glob_eq);
        }
        if (std.mem.eql(u8, args[pos.*], "(")) {
            pos.* += 1;
            const v = self.evalTestOr(args, pos, glob_eq);
            if (pos.* < args.len and std.mem.eql(u8, args[pos.*], ")")) pos.* += 1;
            return v;
        }
        const rem = args.len - pos.*;
        if (rem >= 2 and (std.mem.eql(u8, args[pos.*], "-z") or std.mem.eql(u8, args[pos.*], "-n") or std.mem.eql(u8, args[pos.*], "-v") or std.mem.eql(u8, args[pos.*], "-e") or std.mem.eql(u8, args[pos.*], "-f") or std.mem.eql(u8, args[pos.*], "-d") or std.mem.eql(u8, args[pos.*], "-s"))) {
            const op = args[pos.*];
            const val = args[pos.* + 1];
            pos.* += 2;
            if (std.mem.eql(u8, op, "-z")) return val.len == 0;
            if (std.mem.eql(u8, op, "-n")) return val.len > 0;
            if (std.mem.eql(u8, op, "-v")) return self.env.getVar(val) != null or self.env.getArray(val) != null;
            var st: StatFileResult = .{};
            if (self.stat_file_fn) |sf| {
                st = sf(self.vfs_ctx, val);
            } else if (self.read_file_fn) |rf| {
                var tmp: arena_mod.PalVec(u8) = .{};
                defer tmp.deinit(self.arena);
                if (rf(self.vfs_ctx, val, &tmp)) {
                    st = .{ .exists = true, .is_dir = false, .size = tmp.items.len };
                }
            }
            if (!st.exists) return false;
            if (std.mem.eql(u8, op, "-e")) return true;
            if (std.mem.eql(u8, op, "-f")) return !st.is_dir;
            if (std.mem.eql(u8, op, "-d")) return st.is_dir;
            if (std.mem.eql(u8, op, "-s")) return st.size > 0;
        }
        if (rem >= 3) {
            const a = args[pos.*];
            const op = args[pos.* + 1];
            const b = args[pos.* + 2];
            if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=") or std.mem.eql(u8, op, "=~") or std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, "-eq") or std.mem.eql(u8, op, "-ne") or std.mem.eql(u8, op, "-lt") or std.mem.eql(u8, op, "-le") or std.mem.eql(u8, op, "-gt") or std.mem.eql(u8, op, "-ge")) {
                pos.* += 3;
                if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) {
                    return if (glob_eq) expand_mod.globMatch(b, a) else std.mem.eql(u8, a, b);
                }
                if (std.mem.eql(u8, op, "!=")) {
                    return if (glob_eq) !expand_mod.globMatch(b, a) else !std.mem.eql(u8, a, b);
                }
                if (std.mem.eql(u8, op, "=~")) {
                    const matched = simpleRegexMatch(b, a);
                    if (matched) {
                        const vals = [_][]const u8{a};
                        _ = self.env.setArrayValues(self.arena, "BASH_REMATCH", &vals);
                    }
                    return matched;
                }
                if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, a, b) == .lt;
                if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, a, b) == .gt;
                const ai = std.fmt.parseInt(i64, a, 10) catch return false;
                const bi = std.fmt.parseInt(i64, b, 10) catch return false;
                if (std.mem.eql(u8, op, "-eq")) return ai == bi;
                if (std.mem.eql(u8, op, "-ne")) return ai != bi;
                if (std.mem.eql(u8, op, "-lt")) return ai < bi;
                if (std.mem.eql(u8, op, "-le")) return ai <= bi;
                if (std.mem.eql(u8, op, "-gt")) return ai > bi;
                if (std.mem.eql(u8, op, "-ge")) return ai >= bi;
            }
        }
        const single = args[pos.*];
        pos.* += 1;
        return single.len > 0;
    }
};

fn simpleRegexMatch(pat: []const u8, text: []const u8) bool {
    const anchored_start = pat.len > 0 and pat[0] == '^';
    const anchored_end = pat.len > 0 and pat[pat.len - 1] == '$';
    const core = pat[if (anchored_start) 1 else 0 .. if (anchored_end) pat.len - 1 else pat.len];
    if (anchored_start and anchored_end) return regexMatchHere(core, text, true);
    if (anchored_start) return regexMatchHere(core, text, false);
    for (0..text.len + 1) |i| {
        if (regexMatchHere(core, text[i..], anchored_end)) return true;
    }
    return false;
}

fn regexMatchHere(pat: []const u8, text: []const u8, must_end: bool) bool {
    if (pat.len == 0) return if (must_end) text.len == 0 else true;
    var unit_len: usize = 1;
    if (pat[0] == '\\' and pat.len >= 2) {
        unit_len = 2;
    } else if (pat[0] == '[') {
        if (std.mem.indexOfScalarPos(u8, pat, 1, ']')) |cl| unit_len = cl + 1;
    }
    if (unit_len < pat.len and (pat[unit_len] == '*' or pat[unit_len] == '+' or pat[unit_len] == '?')) {
        const q = pat[unit_len];
        const rest = pat[unit_len + 1 ..];
        if (q == '?') {
            if (text.len > 0 and regexMatchAtom(pat[0..unit_len], text[0]) and regexMatchHere(rest, text[1..], must_end)) return true;
            return regexMatchHere(rest, text, must_end);
        }
        var count: usize = 0;
        while (count < text.len and regexMatchAtom(pat[0..unit_len], text[count])) : (count += 1) {}
        const min_c: usize = if (q == '+') 1 else 0;
        if (count < min_c) return false;
        var k: usize = count;
        while (true) {
            if (regexMatchHere(rest, text[k..], must_end)) return true;
            if (k == min_c) break;
            k -= 1;
        }
        return false;
    }
    if (text.len == 0) return false;
    if (!regexMatchAtom(pat[0..unit_len], text[0])) return false;
    return regexMatchHere(pat[unit_len..], text[1..], must_end);
}

fn regexMatchAtom(atom: []const u8, ch: u8) bool {
    if (atom.len == 1 and atom[0] == '.') return ch != '\n';
    if (atom.len == 2 and atom[0] == '\\') return ch == atom[1];
    if (atom.len >= 3 and atom[0] == '[' and atom[atom.len - 1] == ']') {
        var neg = false;
        var i: usize = 1;
        const end = atom.len - 1;
        if (i < end and atom[i] == '^') {
            neg = true;
            i += 1;
        }
        var hit = false;
        while (i < end) {
            if (i + 2 < end and atom[i + 1] == '-') {
                if (ch >= atom[i] and ch <= atom[i + 2]) hit = true;
                i += 3;
            } else {
                if (ch == atom[i]) hit = true;
                i += 1;
            }
        }
        return hit != neg;
    }
    return ch == atom[0];
}

fn isShellBuiltin(name: []const u8) bool {
    const builtins = [_][]const u8{
        "true", ":", "false", "echo", "printf", "pwd", "cd", "export", "unset",
        "exit", "return", "break", "continue", "shift", "set", "test", "[", "[[",
        "source", ".", "read", "cat", "tr", "eval", "command", "type", "local",
        "declare", "typeset", "readonly", "trap", "shopt", "alias", "unalias",
    };
    inline for (builtins) |b| {
        if (std.mem.eql(u8, name, b)) return true;
    }
    return false;
}

fn appendIntDec(arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8), v: i64) void {
    if (v < 0) {
        _ = out.append(arena, '-');
        const mag: u64 = @intCast(-%@as(i128, v));
        appendUintBase(arena, out, mag, 10, false);
    } else {
        appendUintBase(arena, out, @intCast(v), 10, false);
    }
}

fn appendUintBase(arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8), v_in: u64, base: u64, upper: bool) void {
    if (v_in == 0) {
        _ = out.append(arena, '0');
        return;
    }
    const digits = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    var v = v_in;
    while (v > 0) : (v /= base) {
        tmp[n] = digits[@intCast(v % base)];
        n += 1;
    }
    while (n > 0) {
        n -= 1;
        _ = out.append(arena, tmp[n]);
    }
}

fn hexDigitVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn builtinPrintf(arena: *arena_mod.PalArena, args: []const []const u8, out: *arena_mod.PalVec(u8)) i32 {
    if (args.len == 0) return 0;
    const fmt = args[0];
    var arg_i: usize = 1;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            const nxt = fmt[i + 1];
            if (nxt >= '0' and nxt <= '7') {
                var val: u32 = 0;
                var j: usize = i + 1;
                var digits: usize = 0;
                while (j < fmt.len and digits < 3 and fmt[j] >= '0' and fmt[j] <= '7') : ({
                    j += 1;
                    digits += 1;
                }) {
                    val = val * 8 + (fmt[j] - '0');
                }
                _ = out.append(arena, @truncate(val));
                i = j;
            } else if (nxt == 'x' and i + 2 < fmt.len and hexDigitVal(fmt[i + 2]) != null) {
                var val: u8 = hexDigitVal(fmt[i + 2]).?;
                var j: usize = i + 3;
                if (j < fmt.len) {
                    if (hexDigitVal(fmt[j])) |d2| {
                        val = (val << 4) | d2;
                        j += 1;
                    }
                }
                _ = out.append(arena, val);
                i = j;
            } else {
                const ch: u8 = switch (nxt) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'a' => 0x07,
                    'b' => 0x08,
                    'f' => 0x0c,
                    'v' => 0x0b,
                    'e', 'E' => 0x1b,
                    '\\' => '\\',
                    else => nxt,
                };
                _ = out.append(arena, ch);
                i += 2;
            }
        } else if (fmt[i] == '%' and i + 1 < fmt.len) {
            const spec = fmt[i + 1];
            i += 2;
            if (spec == '%') {
                _ = out.append(arena, '%');
                continue;
            }
            const a = if (arg_i < args.len) blk: {
                const s = args[arg_i];
                arg_i += 1;
                break :blk s;
            } else "";
            switch (spec) {
                's' => _ = out.appendSlice(arena, a),
                'd', 'i' => appendIntDec(arena, out, std.fmt.parseInt(i64, a, 10) catch 0),
                'u' => appendUintBase(arena, out, std.fmt.parseInt(u64, a, 10) catch 0, 10, false),
                'x' => appendUintBase(arena, out, std.fmt.parseInt(u64, a, 10) catch 0, 16, false),
                'X' => appendUintBase(arena, out, std.fmt.parseInt(u64, a, 10) catch 0, 16, true),
                else => {
                    _ = out.append(arena, '%');
                    _ = out.append(arena, spec);
                },
            }
        } else {
            _ = out.append(arena, fmt[i]);
            i += 1;
        }
    }
    return 0;
}

fn builtinEcho(arena: *arena_mod.PalArena, args: []const []const u8, out: *arena_mod.PalVec(u8)) i32 {
    var no_nl = false;
    var start: usize = 0;
    if (args.len > 0 and std.mem.eql(u8, args[0], "-n")) {
        no_nl = true;
        start = 1;
    }
    for (args[start..], 0..) |a, i| {
        if (i > 0) _ = out.append(arena, ' ');
        _ = out.appendSlice(arena, a);
    }
    if (!no_nl) _ = out.append(arena, '\n');
    return 0;
}

fn globMatch(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and (pat[pi] == '?' or pat[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '*') {
            star_p = pi;
            star_t = ti;
            pi += 1;
        } else if (star_p) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') : (pi += 1) {}
    return pi == pat.len;
}

fn builtinTr(arena: *arena_mod.PalArena, args: []const []const u8, stdin_bytes: []const u8, out: *arena_mod.PalVec(u8)) i32 {
    if (args.len < 2) {
        _ = out.appendSlice(arena, stdin_bytes);
        return 0;
    }
    const upper = std.mem.eql(u8, args[0], "a-z") and std.mem.eql(u8, args[1], "A-Z");
    const lower = std.mem.eql(u8, args[0], "A-Z") and std.mem.eql(u8, args[1], "a-z");
    for (stdin_bytes) |c| {
        const mapped: u8 = if (upper and c >= 'a' and c <= 'z')
            c - 32
        else if (lower and c >= 'A' and c <= 'Z')
            c + 32
        else
            c;
        _ = out.append(arena, mapped);
    }
    return 0;
}

/// Persistent, stackless, fully resumable Bash execution session over SRK
/// `FiberScheduler`. Lowers `List` (`;`, `&&`, `||`), `if`/`elif`/`else`,
/// `while`/`until`, `for`, `case`, `{ ...; }`, shell function calls, `eval`,
/// `$(...)`, external child spawns, and async PAL VFS ops into heap-allocated
/// SRK `InterpFrame`s with zero Zig-stack recursion.
pub const BashSession = struct {
    const RETRY_SENTINEL: u64 = 0xFFFF_FFFF;

    const HOST_EXEC_PIPE: u16 = 1;
    const HOST_SET_STATUS: u16 = 2;
    const HOST_CHECK_STOP: u16 = 3;
    const HOST_FOR_INIT: u16 = 4;
    const HOST_FOR_NEXT: u16 = 5;
    const HOST_FOR_END: u16 = 6;
    const HOST_CASE_MATCH: u16 = 7;
    const HOST_LOOP_CTRL: u16 = 8; // returns 0=normal, 1=break, 2=continue, 3=exit/return
    const HOST_FINISH_SUBST: u16 = 9;
    const HOST_SUBSHELL_PUSH: u16 = 10;
    const HOST_SUBSHELL_POP: u16 = 11;
    const HOST_PIPE_STAGE_BEGIN: u16 = 12; // capture stdout for non-final pipeline stage
    const HOST_PIPE_STAGE_NEXT: u16 = 13;  // move captured stdout -> stage_stdin for next stage
    const HOST_PIPE_STAGE_END: u16 = 14; // clear stage_stdin & apply negation if arg0!=0
    const HOST_WHILE_EXIT: u16 = 15; // restore last body exit status (0 if body never ran) unless exited/returning

    const OwnedScript = struct {
        src: []u8,
        list: *parser_mod.List,
        is_subst: bool = false,
    };

    const ForIter = struct {
        var_name: []const u8 = &.{},
        items: arena_mod.PalVec([]u8) = .{},
        idx: usize = 0,
        active: bool = false,

        fn deinit(self: *ForIter, arena: *arena_mod.PalArena) void {
            for (self.items.items) |it| arena.freeSlice(it);
            self.items.deinit(arena);
            self.active = false;
        }
    };

    const SubstCacheEntry = struct {
        script: []u8,
        output: []u8,
    };

    const VfsReadCacheEntry = struct {
        path: []u8,
        ok: bool,
        data: []u8,
    };

    const VfsStatCacheEntry = struct {
        path: []u8,
        res: StatFileResult,
    };

    const BashFuncScope = struct {
        saved_pos: arena_mod.PalVec([]u8) = .{},
        prev_returning: bool = false,
        is_func: bool = false,
    };

    const FiberRole = struct {
        capture_buf: ?*arena_mod.PalVec(u8) = null,
        subst_script: ?[]u8 = null,
    };

    const OvBuiltinSlot = struct {
        next_free: ?*OvBuiltinSlot = null,
        ov: pal_abi.Overlapped = .{},
        out_buf: [8192]u8 = undefined,
    };

    arena: *arena_mod.PalArena,
    rt: *BashRuntime,
    host: BashAsyncHost = .{},
    sched: scheduler.FiberScheduler = .{},
    scripts: arena_mod.PalVec(OwnedScript) = .{},
    funcs: arena_mod.PalVec(*func_mod.SrkFunc) = .{},
    pipe_nodes: arena_mod.PalVec(*const parser_mod.Pipeline) = .{},
    owned_stage_pipes: arena_mod.PalVec(*parser_mod.Pipeline) = .{},
    cmd_nodes: arena_mod.PalVec(*const parser_mod.Command) = .{},
    for_iters: arena_mod.PalVec(ForIter) = .{},
    fiber_roles: arena_mod.PalVec(FiberRole) = .{},
    subshell_envs: arena_mod.PalVec(env_mod.ShellEnv) = .{},
    pipe_stage_stdin: arena_mod.PalVec(u8) = .{},
    pipe_stage_capture: arena_mod.PalVec(u8) = .{},
    pipe_capturing: bool = false,
    pipe_fail_status: i32 = 0,
    exit_trap_ran: bool = false,

    active_fid: scheduler.FiberId = 0,
    root_fid: ?scheduler.FiberId = null,
    parked_fid: ?scheduler.FiberId = null,
    last_exit_code: i32 = 0,
    active: bool = false,

    // Per-command async caches (cleared when `HOST_EXEC_PIPE` completes)
    subst_cache: arena_mod.PalVec(SubstCacheEntry) = .{},
    vfs_read_cache: arena_mod.PalVec(VfsReadCacheEntry) = .{},
    vfs_stat_cache: arena_mod.PalVec(VfsStatCacheEntry) = .{},
    vfs_write_done: bool = false,
    vfs_write_ok: bool = true,

    // Pending suspension triggers set during `HOST_EXEC_PIPE`
    need_subst_script: ?[]u8 = null,
    need_vfs_wait: bool = false,
    pending_vfs_path: []u8 = &.{},
    need_ext_wait: bool = false,
    need_ov_builtin_wait: bool = false,
    ov_builtin_slot: ?*OvBuiltinSlot = null,
    free_ov_slots: ?*OvBuiltinSlot = null,
    ov_slot_allocs: u32 = 0,
    pending_func_src: ?[]u8 = null,
    pending_func_args: arena_mod.PalVec([]u8) = .{},
    pending_eval_src: ?[]u8 = null,

    pub fn init(arena: *arena_mod.PalArena, rt: *BashRuntime, host: BashAsyncHost) BashSession {
        return .{
            .arena = arena,
            .rt = rt,
            .host = host,
        };
    }

    pub fn deinit(self: *BashSession) void {
        self.resetExecution();
        self.scripts.deinit(self.arena);
        self.funcs.deinit(self.arena);
        self.pipe_nodes.deinit(self.arena);
        self.owned_stage_pipes.deinit(self.arena);
        self.cmd_nodes.deinit(self.arena);
        self.for_iters.deinit(self.arena);
        self.fiber_roles.deinit(self.arena);
        self.subshell_envs.deinit(self.arena);
        self.pipe_stage_stdin.deinit(self.arena);
        self.pipe_stage_capture.deinit(self.arena);
        self.subst_cache.deinit(self.arena);
        self.vfs_read_cache.deinit(self.arena);
        self.vfs_stat_cache.deinit(self.arena);
        self.pending_func_args.deinit(self.arena);
        self.sched.deinit(self.arena);
        while (self.free_ov_slots) |sl| {
            const nxt = sl.next_free;
            self.arena.destroy(sl);
            self.free_ov_slots = nxt;
        }
    }

    inline fn acquireOvSlot(self: *BashSession) ?*OvBuiltinSlot {
        const sl = self.free_ov_slots orelse blk: {
            const created = self.arena.create(OvBuiltinSlot) orelse return null;
            self.ov_slot_allocs +|= 1;
            break :blk created;
        };
        if (self.free_ov_slots != null) {
            self.free_ov_slots = sl.next_free;
        }
        // Reset only the 24-byte Overlapped header — never zero the 8 KiB `out_buf`.
        sl.next_free = null;
        sl.ov = .{};
        return sl;
    }

    inline fn releaseOvSlot(self: *BashSession, sl: *OvBuiltinSlot) void {
        sl.next_free = self.free_ov_slots;
        self.free_ov_slots = sl;
    }

    pub fn clearCmdCaches(self: *BashSession) void {
        for (self.subst_cache.items) |e| {
            self.arena.freeSlice(e.script);
            self.arena.freeSlice(e.output);
        }
        self.subst_cache.items.len = 0;
        for (self.vfs_read_cache.items) |e| {
            self.arena.freeSlice(e.path);
            self.arena.freeSlice(e.data);
        }
        self.vfs_read_cache.items.len = 0;
        for (self.vfs_stat_cache.items) |e| {
            self.arena.freeSlice(e.path);
        }
        self.vfs_stat_cache.items.len = 0;
        self.vfs_write_done = false;
        self.vfs_write_ok = true;
    }

    fn clearPendingTriggers(self: *BashSession) void {
        if (self.need_subst_script) |s| {
            self.arena.freeSlice(s);
            self.need_subst_script = null;
        }
        if (self.pending_func_src) |s| {
            self.arena.freeSlice(s);
            self.pending_func_src = null;
        }
        for (self.pending_func_args.items) |a| self.arena.freeSlice(a);
        self.pending_func_args.items.len = 0;
        if (self.pending_eval_src) |s| {
            self.arena.freeSlice(s);
            self.pending_eval_src = null;
        }
        self.need_vfs_wait = false;
        self.need_ext_wait = false;
        self.need_ov_builtin_wait = false;
    }

    pub fn resetExecution(self: *BashSession) void {
        self.clearPendingTriggers();
        self.clearCmdCaches();
        if (self.ov_builtin_slot) |sl| {
            self.releaseOvSlot(sl);
            self.ov_builtin_slot = null;
        }
        if (self.pending_vfs_path.len > 0) {
            self.arena.freeSlice(self.pending_vfs_path);
            self.pending_vfs_path = &.{};
        }
        for (self.for_iters.items) |*it| it.deinit(self.arena);
        self.for_iters.items.len = 0;
        for (self.fiber_roles.items) |*fr| {
            if (fr.capture_buf) |cb| {
                cb.deinit(self.arena);
                self.arena.destroy(cb);
            }
            if (fr.subst_script) |ss| self.arena.freeSlice(ss);
        }
        self.fiber_roles.items.len = 0;
        for (self.subshell_envs.items) |*se| se.deinit(self.arena);
        self.subshell_envs.items.len = 0;
        self.pipe_stage_stdin.items.len = 0;
        self.pipe_stage_capture.items.len = 0;
        self.pipe_capturing = false;
        self.pipe_fail_status = 0;
        self.exit_trap_ran = false;
        self.sched.deinit(self.arena);
        self.sched = .{};
        for (self.funcs.items) |f| {
            f.deinit(self.arena);
            self.arena.destroy(f);
        }
        self.funcs.items.len = 0;
        for (self.scripts.items) |s| {
            s.list.deinit(self.arena);
            self.arena.destroy(s.list);
            self.arena.freeSlice(s.src);
        }
        self.scripts.items.len = 0;
        for (self.owned_stage_pipes.items) |sp| {
            sp.cmds.deinit(self.arena);
            self.arena.destroy(sp);
        }
        self.owned_stage_pipes.items.len = 0;
        self.pipe_nodes.items.len = 0;
        self.cmd_nodes.items.len = 0;
        self.root_fid = null;
        self.parked_fid = null;
        self.active = false;
    }

    pub fn hasActiveWork(self: *const BashSession) bool {
        return self.active;
    }

    fn parseAndCompile(self: *BashSession, script: []const u8, is_subst: bool) ?*func_mod.SrkFunc {
        var backing: []u8 = &.{};
        const lst_val: parser_mod.List = if (self.host.parse_script_fn) |pfn| blk: {
            break :blk pfn(self.host.ctx, self.arena, script, &backing) orelse {
                if (backing.len > 0) self.arena.freeSlice(backing);
                return null;
            };
        } else blk: {
            const dup = self.arena.allocSlice(u8, script.len) orelse return null;
            @memcpy(dup, script);
            backing = dup;
            var p = parser_mod.Parser.init(self.arena, dup);
            break :blk p.parseScript() orelse {
                self.arena.freeSlice(dup);
                return null;
            };
        };
        const lst_ptr = self.arena.create(parser_mod.List) orelse {
            var tmp = lst_val;
            tmp.deinit(self.arena);
            if (backing.len > 0) self.arena.freeSlice(backing);
            return null;
        };
        lst_ptr.* = lst_val;
        if (!self.scripts.append(self.arena, .{ .src = backing, .list = lst_ptr, .is_subst = is_subst })) {
            lst_ptr.deinit(self.arena);
            self.arena.destroy(lst_ptr);
            if (backing.len > 0) self.arena.freeSlice(backing);
            return null;
        }

        const f = self.arena.create(func_mod.SrkFunc) orelse return null;
        f.* = .{ .id = @intCast(self.funcs.items.len), .param_count = 0, .result_type = .i32 };
        if (!self.funcs.append(self.arena, f)) {
            self.arena.destroy(f);
            return null;
        }

        const b_entry = f.createBlock(self.arena) orelse return null;
        var cur_blk = b_entry;
        const res_v = self.lowerList(f, &cur_blk, lst_ptr, null, null) orelse return null;
        if (is_subst) {
            _ = f.emitCallHost(self.arena, cur_blk, HOST_FINISH_SUBST, .i32, &.{res_v}) orelse return null;
            const retry_v = f.emitConstI32(self.arena, cur_blk, -1) orelse return null;
            _ = f.emitRet(self.arena, cur_blk, retry_v) orelse return null;
        } else {
            _ = f.emitRet(self.arena, cur_blk, res_v) orelse return null;
        }
        return f;
    }

    fn lowerList(
        self: *BashSession,
        f: *func_mod.SrkFunc,
        cur_blk: *op_mod.BlockId,
        list: *const parser_mod.List,
        break_blk: ?op_mod.BlockId,
        cont_blk: ?op_mod.BlockId,
    ) ?op_mod.ValueId {
        const n = list.entries.items.len;
        if (n == 0) {
            return f.emitConstI32(self.arena, cur_blk.*, 0);
        }
        const entry_blks = self.arena.allocSlice(op_mod.BlockId, n) orelse return null;
        defer self.arena.freeSlice(entry_blks);
        for (0..n) |i| {
            entry_blks[i] = f.createBlock(self.arena) orelse return null;
        }
        const b_done = f.createBlock(self.arena) orelse return null;
        const done_param = f.emitBlockParam(self.arena, b_done, .i32) orelse return null;

        _ = f.emitBr(self.arena, cur_blk.*, entry_blks[0]) orelse return null;

        for (list.entries.items, 0..) |*entry, i| {
            var blk = entry_blks[i];
            f.beginBlock(blk);
            _ = f.emitSafepointPoll(self.arena, blk) orelse return null;

            const ctrl = f.emitCallHost(self.arena, blk, HOST_LOOP_CTRL, .i32, &.{}) orelse return null;
            const c0 = f.emitConstI32(self.arena, blk, 0) orelse return null;
            const has_ctrl = f.emitBinary(self.arena, blk, .icmp_ne, .i32, ctrl, c0) orelse return null;
            const b_ctrl = f.createBlock(self.arena) orelse return null;
            const b_run = f.createBlock(self.arena) orelse return null;
            _ = f.emitBrIf(self.arena, blk, has_ctrl, b_ctrl, b_run) orelse return null;

            f.beginBlock(b_ctrl);
            if (break_blk) |bb| {
                const c1 = f.emitConstI32(self.arena, b_ctrl, 1) orelse return null;
                const is_brk = f.emitBinary(self.arena, b_ctrl, .icmp_eq, .i32, ctrl, c1) orelse return null;
                const b_not_brk = f.createBlock(self.arena) orelse return null;
                _ = f.emitBrIf(self.arena, b_ctrl, is_brk, bb, b_not_brk) orelse return null;
                f.beginBlock(b_not_brk);
                if (cont_blk) |cb| {
                    const c2 = f.emitConstI32(self.arena, b_not_brk, 2) orelse return null;
                    const is_cnt = f.emitBinary(self.arena, b_not_brk, .icmp_eq, .i32, ctrl, c2) orelse return null;
                    const b_stop = f.createBlock(self.arena) orelse return null;
                    _ = f.emitBrIf(self.arena, b_not_brk, is_cnt, cb, b_stop) orelse return null;
                    f.beginBlock(b_stop);
                    const cur_st = f.emitCallHost(self.arena, b_stop, HOST_CHECK_STOP, .i32, &.{}) orelse return null;
                    _ = f.emitBrWithArgs(self.arena, b_stop, b_done, &.{cur_st}) orelse return null;
                } else {
                    const cur_st = f.emitCallHost(self.arena, b_not_brk, HOST_CHECK_STOP, .i32, &.{}) orelse return null;
                    _ = f.emitBrWithArgs(self.arena, b_not_brk, b_done, &.{cur_st}) orelse return null;
                }
            } else {
                const cur_st = f.emitCallHost(self.arena, b_ctrl, HOST_CHECK_STOP, .i32, &.{}) orelse return null;
                _ = f.emitBrWithArgs(self.arena, b_ctrl, b_done, &.{cur_st}) orelse return null;
            }

            blk = b_run;
            f.beginBlock(blk);
            const st_v = self.lowerPipeline(f, &blk, &entry.pipeline, entry.op == .bg, break_blk, cont_blk) orelse return null;
            const op_c = f.emitConstI32(self.arena, blk, @intFromEnum(entry.op)) orelse return null;
            const final_st = f.emitCallHost(self.arena, blk, HOST_SET_STATUS, .i32, &.{ st_v, op_c }) orelse return null;

            const next_idx = i + 1;
            if (next_idx >= n) {
                _ = f.emitBrWithArgs(self.arena, blk, b_done, &.{final_st}) orelse return null;
            } else if (entry.op == .and_if or entry.op == .or_if) {
                var skip_target_idx = next_idx + 1;
                while (skip_target_idx < n) : (skip_target_idx += 1) {
                    const prev_op = list.entries.items[skip_target_idx - 1].op;
                    if (prev_op != entry.op) break;
                }
                const z0 = f.emitConstI32(self.arena, blk, 0) orelse return null;
                const cond_take_next = if (entry.op == .and_if)
                    f.emitBinary(self.arena, blk, .icmp_eq, .i32, final_st, z0) orelse return null
                else
                    f.emitBinary(self.arena, blk, .icmp_ne, .i32, final_st, z0) orelse return null;
                if (skip_target_idx >= n) {
                    const b_short = f.createBlock(self.arena) orelse return null;
                    _ = f.emitBrIf(self.arena, blk, cond_take_next, entry_blks[next_idx], b_short) orelse return null;
                    f.beginBlock(b_short);
                    _ = f.emitBrWithArgs(self.arena, b_short, b_done, &.{final_st}) orelse return null;
                } else {
                    _ = f.emitBrIf(self.arena, blk, cond_take_next, entry_blks[next_idx], entry_blks[skip_target_idx]) orelse return null;
                }
            } else {
                _ = f.emitBr(self.arena, blk, entry_blks[next_idx]) orelse return null;
            }
        }

        cur_blk.* = b_done;
        f.beginBlock(b_done);
        return done_param;
    }

    fn lowerPipeline(
        self: *BashSession,
        f: *func_mod.SrkFunc,
        cur_blk: *op_mod.BlockId,
        pipe: *const parser_mod.Pipeline,
        is_bg: bool,
        break_blk: ?op_mod.BlockId,
        cont_blk: ?op_mod.BlockId,
    ) ?op_mod.ValueId {
        if (!is_bg and pipe.cmds.items.len > 1) {
            // Multi-stage pipeline (`cmd0 | cmd1 | ... | cmdN`): lower every stage
            // into stackless SRK blocks so external spawns, slow VFS, and `$(...)`
            // inside ANY stage suspend and resume cleanly!
            var last_st: op_mod.ValueId = f.emitConstI32(self.arena, cur_blk.*, 0) orelse return null;
            for (pipe.cmds.items, 0..) |stage_cmd, sk| {
                const is_last = (sk + 1 == pipe.cmds.items.len);
                const cap_flag = f.emitConstI32(self.arena, cur_blk.*, if (is_last) 0 else 1) orelse return null;
                _ = f.emitCallHost(self.arena, cur_blk.*, HOST_PIPE_STAGE_BEGIN, .i32, &.{cap_flag}) orelse return null;

                // Lower single-command stage using a synthetic 1-cmd Pipeline or inline compound lowering.
                const stage_pipe = self.arena.create(parser_mod.Pipeline) orelse return null;
                stage_pipe.* = .{ .negated = false };
                if (!stage_pipe.cmds.append(self.arena, stage_cmd)) {
                    self.arena.destroy(stage_pipe);
                    return null;
                }
                if (!self.owned_stage_pipes.append(self.arena, stage_pipe)) {
                    stage_pipe.cmds.deinit(self.arena);
                    self.arena.destroy(stage_pipe);
                    return null;
                }
                last_st = self.lowerPipeline(f, cur_blk, stage_pipe, false, break_blk, cont_blk) orelse return null;
                if (!is_last) {
                    _ = f.emitCallHost(self.arena, cur_blk.*, HOST_PIPE_STAGE_NEXT, .i32, &.{last_st}) orelse return null;
                }
            }
            const neg_v = f.emitConstI32(self.arena, cur_blk.*, if (pipe.negated) 1 else 0) orelse return null;
            return f.emitCallHost(self.arena, cur_blk.*, HOST_PIPE_STAGE_END, .i32, &.{ last_st, neg_v });
        }
        if (!is_bg and !pipe.negated and pipe.cmds.items.len == 1) {
            const cmd = pipe.cmds.items[0];
            switch (cmd.kind) {
                .subshell => {
                    const body = cmd.body orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    _ = f.emitCallHost(self.arena, cur_blk.*, HOST_SUBSHELL_PUSH, .i32, &.{}) orelse return null;
                    const sub_st = self.lowerList(f, cur_blk, body, break_blk, cont_blk) orelse return null;
                    return f.emitCallHost(self.arena, cur_blk.*, HOST_SUBSHELL_POP, .i32, &.{sub_st});
                },
                .group => {
                    const body = cmd.body orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    return self.lowerList(f, cur_blk, body, break_blk, cont_blk);
                },
                .if_stmt => {
                    const cond = cmd.cond orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    const cond_st = self.lowerList(f, cur_blk, cond, break_blk, cont_blk) orelse return null;
                    const z0 = f.emitConstI32(self.arena, cur_blk.*, 0) orelse return null;
                    const is_true = f.emitBinary(self.arena, cur_blk.*, .icmp_eq, .i32, cond_st, z0) orelse return null;
                    const b_then = f.createBlock(self.arena) orelse return null;
                    const b_else = f.createBlock(self.arena) orelse return null;
                    const b_merge = f.createBlock(self.arena) orelse return null;
                    const merge_p = f.emitBlockParam(self.arena, b_merge, .i32) orelse return null;
                    _ = f.emitBrIf(self.arena, cur_blk.*, is_true, b_then, b_else) orelse return null;

                    var tb = b_then;
                    f.beginBlock(tb);
                    const tv = if (cmd.body) |b|
                        (self.lowerList(f, &tb, b, break_blk, cont_blk) orelse return null)
                    else
                        (f.emitConstI32(self.arena, tb, 0) orelse return null);
                    _ = f.emitBrWithArgs(self.arena, tb, b_merge, &.{tv}) orelse return null;

                    var eb = b_else;
                    f.beginBlock(eb);
                    const ev = if (cmd.else_body) |eb_list|
                        (self.lowerList(f, &eb, eb_list, break_blk, cont_blk) orelse return null)
                    else
                        (f.emitConstI32(self.arena, eb, 0) orelse return null);
                    _ = f.emitBrWithArgs(self.arena, eb, b_merge, &.{ev}) orelse return null;

                    cur_blk.* = b_merge;
                    f.beginBlock(b_merge);
                    return merge_p;
                },
                .while_stmt => {
                    const cond = cmd.cond orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    const body = cmd.body orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    const body_st_loc = f.local_count;
                    f.local_count += 1;
                    const init_z = f.emitConstI32(self.arena, cur_blk.*, 0) orelse return null;
                    _ = f.appendInst(self.arena, cur_blk.*, .{
                        .op = .local_set,
                        .ty = .void,
                        .flags = op_mod.Opcode.local_set.defaultFlags(),
                        .arg0 = init_z,
                        .aux = body_st_loc,
                    }) orelse return null;
                    const b_hdr = f.createBlock(self.arena) orelse return null;
                    const b_body = f.createBlock(self.arena) orelse return null;
                    const b_exit = f.createBlock(self.arena) orelse return null;
                    _ = f.emitBr(self.arena, cur_blk.*, b_hdr) orelse return null;

                    var hb = b_hdr;
                    f.beginBlock(hb);
                    _ = f.emitSafepointPoll(self.arena, hb) orelse return null;
                    const cond_st = self.lowerList(f, &hb, cond, b_exit, b_hdr) orelse return null;
                    const z0 = f.emitConstI32(self.arena, hb, 0) orelse return null;
                    const keep = if (cmd.is_until)
                        f.emitBinary(self.arena, hb, .icmp_ne, .i32, cond_st, z0) orelse return null
                    else
                        f.emitBinary(self.arena, hb, .icmp_eq, .i32, cond_st, z0) orelse return null;
                    _ = f.emitBrIf(self.arena, hb, keep, b_body, b_exit) orelse return null;

                    var bb = b_body;
                    f.beginBlock(bb);
                    const body_st = self.lowerList(f, &bb, body, b_exit, b_hdr) orelse return null;
                    _ = f.appendInst(self.arena, bb, .{
                        .op = .local_set,
                        .ty = .void,
                        .flags = op_mod.Opcode.local_set.defaultFlags(),
                        .arg0 = body_st,
                        .aux = body_st_loc,
                    }) orelse return null;
                    _ = f.emitBr(self.arena, bb, b_hdr) orelse return null;

                    cur_blk.* = b_exit;
                    f.beginBlock(b_exit);
                    const saved_st = f.appendInst(self.arena, b_exit, .{
                        .op = .local_get,
                        .ty = .i32,
                        .flags = op_mod.Opcode.local_get.defaultFlags(),
                        .aux = body_st_loc,
                    }) orelse return null;
                    return f.emitCallHost(self.arena, b_exit, HOST_WHILE_EXIT, .i32, &.{saved_st});
                },
                .for_stmt => {
                    const body = cmd.body orelse return f.emitConstI32(self.arena, cur_blk.*, 0);
                    const cmd_idx: u32 = @intCast(self.cmd_nodes.items.len);
                    if (!self.cmd_nodes.append(self.arena, cmd)) return null;
                    const b_init = f.createBlock(self.arena) orelse return null;
                    const b_hdr = f.createBlock(self.arena) orelse return null;
                    const b_body = f.createBlock(self.arena) orelse return null;
                    const b_exit = f.createBlock(self.arena) orelse return null;
                    _ = f.emitBr(self.arena, cur_blk.*, b_init) orelse return null;

                    f.beginBlock(b_init);
                    _ = f.emitSafepointPoll(self.arena, b_init) orelse return null;
                    const cidx_v = f.emitConstI32(self.arena, b_init, @bitCast(cmd_idx)) orelse return null;
                    const iter_id = f.emitCallHost(self.arena, b_init, HOST_FOR_INIT, .i32, &.{cidx_v}) orelse return null;
                    const retry_c = f.emitConstI32(self.arena, b_init, -1) orelse return null;
                    const is_retry = f.emitBinary(self.arena, b_init, .icmp_eq, .i32, iter_id, retry_c) orelse return null;
                    _ = f.emitBrIf(self.arena, b_init, is_retry, b_init, b_hdr) orelse return null;

                    f.beginBlock(b_hdr);
                    _ = f.emitSafepointPoll(self.arena, b_hdr) orelse return null;
                    const has_next = f.emitCallHost(self.arena, b_hdr, HOST_FOR_NEXT, .i32, &.{iter_id}) orelse return null;
                    _ = f.emitBrIf(self.arena, b_hdr, has_next, b_body, b_exit) orelse return null;

                    var bb = b_body;
                    f.beginBlock(bb);
                    _ = self.lowerList(f, &bb, body, b_exit, b_hdr) orelse return null;
                    _ = f.emitBr(self.arena, bb, b_hdr) orelse return null;

                    cur_blk.* = b_exit;
                    f.beginBlock(b_exit);
                    return f.emitCallHost(self.arena, b_exit, HOST_FOR_END, .i32, &.{iter_id});
                },
                .case_stmt => {
                    const cmd_idx: u32 = @intCast(self.cmd_nodes.items.len);
                    if (!self.cmd_nodes.append(self.arena, cmd)) return null;
                    const b_cm = f.createBlock(self.arena) orelse return null;
                    const b_cm_ok = f.createBlock(self.arena) orelse return null;
                    _ = f.emitBr(self.arena, cur_blk.*, b_cm) orelse return null;

                    f.beginBlock(b_cm);
                    _ = f.emitSafepointPoll(self.arena, b_cm) orelse return null;
                    const cidx_v = f.emitConstI32(self.arena, b_cm, @bitCast(cmd_idx)) orelse return null;
                    const arm_idx = f.emitCallHost(self.arena, b_cm, HOST_CASE_MATCH, .i32, &.{cidx_v}) orelse return null;
                    const retry_c = f.emitConstI32(self.arena, b_cm, -1) orelse return null;
                    const is_retry = f.emitBinary(self.arena, b_cm, .icmp_eq, .i32, arm_idx, retry_c) orelse return null;
                    _ = f.emitBrIf(self.arena, b_cm, is_retry, b_cm, b_cm_ok) orelse return null;

                    const b_merge = f.createBlock(self.arena) orelse return null;
                    const merge_p = f.emitBlockParam(self.arena, b_merge, .i32) orelse return null;

                    var chk_blk = b_cm_ok;
                    f.beginBlock(chk_blk);
                    for (cmd.case_arms.items, 0..) |*arm, ai| {
                        const ai_c = f.emitConstI32(self.arena, chk_blk, @intCast(ai)) orelse return null;
                        const is_m = f.emitBinary(self.arena, chk_blk, .icmp_eq, .i32, arm_idx, ai_c) orelse return null;
                        const b_arm = f.createBlock(self.arena) orelse return null;
                        const b_nxt = f.createBlock(self.arena) orelse return null;
                        _ = f.emitBrIf(self.arena, chk_blk, is_m, b_arm, b_nxt) orelse return null;

                        var ab = b_arm;
                        f.beginBlock(ab);
                        const av = if (arm.body) |b|
                            (self.lowerList(f, &ab, b, break_blk, cont_blk) orelse return null)
                        else
                            (f.emitConstI32(self.arena, ab, 0) orelse return null);
                        _ = f.emitBrWithArgs(self.arena, ab, b_merge, &.{av}) orelse return null;

                        chk_blk = b_nxt;
                        f.beginBlock(chk_blk);
                    }
                    const z0 = f.emitConstI32(self.arena, chk_blk, 0) orelse return null;
                    _ = f.emitBrWithArgs(self.arena, chk_blk, b_merge, &.{z0}) orelse return null;

                    cur_blk.* = b_merge;
                    f.beginBlock(b_merge);
                    return merge_p;
                },
                else => {},
            }
        }

        const pipe_idx: u32 = @intCast(self.pipe_nodes.items.len);
        if (!self.pipe_nodes.append(self.arena, pipe)) return null;
        const b_cmd = f.createBlock(self.arena) orelse return null;
        const b_after = f.createBlock(self.arena) orelse return null;
        const after_p = f.emitBlockParam(self.arena, b_after, .i32) orelse return null;
        _ = f.emitBr(self.arena, cur_blk.*, b_cmd) orelse return null;

        f.beginBlock(b_cmd);
        _ = f.emitSafepointPoll(self.arena, b_cmd) orelse return null;
        const pidx_v = f.emitConstI32(self.arena, b_cmd, @bitCast(pipe_idx)) orelse return null;
        const bg_v = f.emitConstI32(self.arena, b_cmd, if (is_bg) 1 else 0) orelse return null;
        const rc = f.emitCallHost(self.arena, b_cmd, HOST_EXEC_PIPE, .i32, &.{ pidx_v, bg_v }) orelse return null;
        const retry_c = f.emitConstI32(self.arena, b_cmd, -1) orelse return null;
        const is_retry = f.emitBinary(self.arena, b_cmd, .icmp_eq, .i32, rc, retry_c) orelse return null;
        const b_pass = f.createBlock(self.arena) orelse return null;
        _ = f.emitBrIf(self.arena, b_cmd, is_retry, b_cmd, b_pass) orelse return null;

        f.beginBlock(b_pass);
        _ = f.emitBrWithArgs(self.arena, b_pass, b_after, &.{rc}) orelse return null;

        cur_blk.* = b_after;
        f.beginBlock(b_after);
        return after_p;
    }

    fn makeInterpEnv(self: *BashSession) despatch.InterpEnv {
        return .{
            .arena = self.arena,
            .host = .{ .ctx = self, .call_fn = onHost },
            .on_frame_pop_ctx = self,
            .on_frame_pop_fn = onFramePop,
        };
    }

    pub fn beginScript(self: *BashSession, script: []const u8) bool {
        self.resetExecution();
        const f = self.parseAndCompile(script, false) orelse return false;
        const fid = self.sched.spawn(self.arena, f, &.{}, self.makeInterpEnv(), 4096) orelse return false;
        while (self.fiber_roles.items.len <= fid) {
            if (!self.fiber_roles.append(self.arena, .{})) return false;
        }
        self.root_fid = fid;
        self.active_fid = fid;
        self.active = true;
        return true;
    }

    pub fn step(self: *BashSession, max_turns: usize) scheduler.SchedulerStatus {
        if (!self.active) return .all_done;
        var turns: usize = 0;
        while (turns < max_turns) : (turns += 1) {
            _ = self.sched.pollParked();
            const n = self.sched.fibers.items.len;
            var picked: ?usize = null;
            for (0..n) |s| {
                const idx = (self.sched.rr_cursor + s) % n;
                const sf = &self.sched.fibers.items[idx];
                if (sf.active and sf.fiber.state == .ready) {
                    picked = idx;
                    break;
                }
            }
            if (picked) |idx| {
                self.active_fid = @intCast(idx);
            }
            const st = self.sched.step(1);
            if (st == .all_done or st == .trapped) {
                if (self.root_fid) |rfid| {
                    if (self.sched.get(rfid)) |sf| {
                        self.last_exit_code = if (self.rt.env.exited)
                            self.rt.env.exit_code
                        else
                            @bitCast(@as(u32, @truncate(sf.exit_value)));
                    }
                }
                if (st == .all_done and !self.exit_trap_ran and self.rt.env.trap_exit.len > 0) {
                    self.exit_trap_ran = true;
                    const saved_exited = self.rt.env.exited;
                    const saved_code = self.last_exit_code;
                    self.rt.env.exited = false;
                    var tout: arena_mod.PalVec(u8) = .{};
                    defer tout.deinit(self.arena);
                    var terr: arena_mod.PalVec(u8) = .{};
                    defer terr.deinit(self.arena);
                    if (env_mod.ShellEnv.dupBytes(self.arena, self.rt.env.trap_exit)) |tcopy| {
                        defer self.arena.freeSlice(tcopy);
                        _ = self.rt.evalScript(tcopy, &.{}, &tout, &terr);
                        if (tout.items.len > 0 or terr.items.len > 0) {
                            if (self.host.flush_output_fn) |ff| ff(self.host.ctx, tout.items, terr.items);
                        }
                    }
                    self.rt.env.exited = saved_exited;
                    self.last_exit_code = saved_code;
                }
                self.active = false;
                return st;
            }
            if (st == .quiescent_parked) return .quiescent_parked;
        }
        return .has_runnable;
    }

    pub fn resumeExternal(self: *BashSession, exit_code: i32) void {
        self.need_ext_wait = false;
        self.clearCmdCaches();
        self.rt.env.last_status = exit_code;
        if (self.parked_fid) |fid| {
            self.parked_fid = null;
            if (self.sched.get(fid)) |sf| {
                _ = sf.fiber.resumeWithHostResult(@as(u32, @bitCast(exit_code)));
            }
        }
    }

    pub fn resumeVfsRead(self: *BashSession, ok: bool, data: []const u8) void {
        self.need_vfs_wait = false;
        const p_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, self.pending_vfs_path) orelse &.{};
        const d_dup: []u8 = if (ok and data.len > 0) (env_mod.ShellEnv.dupBytes(self.arena, data) orelse &.{}) else &.{};
        _ = self.vfs_read_cache.append(self.arena, .{ .path = p_dup, .ok = ok, .data = d_dup });
        if (self.pending_vfs_path.len > 0) {
            self.arena.freeSlice(self.pending_vfs_path);
            self.pending_vfs_path = &.{};
        }
        if (self.parked_fid) |fid| {
            self.parked_fid = null;
            if (self.sched.get(fid)) |sf| {
                _ = sf.fiber.resumeWithHostResult(RETRY_SENTINEL);
            }
        }
    }

    pub fn resumeVfsWrite(self: *BashSession, ok: bool) void {
        self.need_vfs_wait = false;
        self.vfs_write_done = true;
        self.vfs_write_ok = ok;
        if (self.pending_vfs_path.len > 0) {
            self.arena.freeSlice(self.pending_vfs_path);
            self.pending_vfs_path = &.{};
        }
        if (self.parked_fid) |fid| {
            self.parked_fid = null;
            if (self.sched.get(fid)) |sf| {
                _ = sf.fiber.resumeWithHostResult(RETRY_SENTINEL);
            }
        }
    }

    pub fn resumeVfsStat(self: *BashSession, res: StatFileResult) void {
        self.need_vfs_wait = false;
        const p_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, self.pending_vfs_path) orelse &.{};
        _ = self.vfs_stat_cache.append(self.arena, .{ .path = p_dup, .res = res });
        if (self.pending_vfs_path.len > 0) {
            self.arena.freeSlice(self.pending_vfs_path);
            self.pending_vfs_path = &.{};
        }
        if (self.parked_fid) |fid| {
            self.parked_fid = null;
            if (self.sched.get(fid)) |sf| {
                _ = sf.fiber.resumeWithHostResult(RETRY_SENTINEL);
            }
        }
    }

    fn resolveCmdSub(self: *BashSession, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
        for (self.subst_cache.items) |e| {
            if (std.mem.eql(u8, e.script, src)) {
                return out.appendSlice(self.arena, e.output);
            }
        }
        if (self.need_subst_script == null) {
            self.need_subst_script = env_mod.ShellEnv.dupBytes(self.arena, src);
        }
        return false;
    }

    fn queueFuncCall(self: *BashSession, body_src: []const u8, args: []const []const u8) bool {
        if (self.pending_func_src) |old| self.arena.freeSlice(old);
        self.pending_func_src = env_mod.ShellEnv.dupBytes(self.arena, body_src) orelse return false;
        for (self.pending_func_args.items) |a| self.arena.freeSlice(a);
        self.pending_func_args.items.len = 0;
        for (args) |a| {
            const d = env_mod.ShellEnv.dupBytes(self.arena, a) orelse return false;
            if (!self.pending_func_args.append(self.arena, d)) {
                self.arena.freeSlice(d);
                return false;
            }
        }
        return true;
    }

    fn queueEval(self: *BashSession, src: []const u8) bool {
        if (self.pending_eval_src) |old| self.arena.freeSlice(old);
        self.pending_eval_src = env_mod.ShellEnv.dupBytes(self.arena, src) orelse return false;
        return true;
    }

    fn ovBuiltinRetryExtract(_: *const pal_abi.Overlapped) u64 {
        return RETRY_SENTINEL;
    }

    fn onSessionExecExternal(
        ctx: ?*anyopaque,
        argv: []const []const u8,
        stdin_bytes: []const u8,
        stdout_buf: *arena_mod.PalVec(u8),
        _: *arena_mod.PalVec(u8),
    ) i32 {
        const self: *BashSession = @ptrCast(@alignCast(ctx.?));
        if (self.need_subst_script != null or self.need_vfs_wait or self.need_ov_builtin_wait) return 0;

        // Harvest a completed generic Overlapped builtin on retry!
        if (self.ov_builtin_slot) |sl| {
            if ((@atomicLoad(u32, &sl.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                const n: usize = @intCast(@min(sl.ov.result_ext, sl.out_buf.len));
                if (n > 0) _ = stdout_buf.appendSlice(self.arena, sl.out_buf[0..n]);
                const rc: i32 = @intCast(sl.ov.@"error");
                self.releaseOvSlot(sl);
                self.ov_builtin_slot = null;
                return rc;
            }
        }

        // Check generic Overlapped-backed builtin (e.g. Rust `async fn`) first.
        if (self.host.start_overlapped_builtin_fn) |obfn| {
            const sl = self.acquireOvSlot() orelse return 1;
            if (obfn(self.host.ctx, argv, stdin_bytes, &sl.ov, &sl.out_buf, sl.out_buf.len)) {
                if ((@atomicLoad(u32, &sl.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                    const n: usize = @intCast(@min(sl.ov.result_ext, sl.out_buf.len));
                    if (n > 0) _ = stdout_buf.appendSlice(self.arena, sl.out_buf[0..n]);
                    const rc: i32 = @intCast(sl.ov.@"error");
                    self.releaseOvSlot(sl);
                    return rc;
                }
                self.ov_builtin_slot = sl;
                self.need_ov_builtin_wait = true;
                return 0;
            }
            self.releaseOvSlot(sl);
        }

        if (self.host.start_exec_fn) |ef| {
            if (ef(self.host.ctx, argv, stdin_bytes)) {
                self.need_ext_wait = true;
                return 0;
            }
        }
        return 127;
    }

    fn onSessionReadFile(ctx: ?*anyopaque, path: []const u8, out_buf: *arena_mod.PalVec(u8)) bool {
        const self: *BashSession = @ptrCast(@alignCast(ctx.?));
        if (self.need_subst_script != null or self.need_vfs_wait) return false;
        for (self.vfs_read_cache.items) |e| {
            if (std.mem.eql(u8, e.path, path)) {
                if (e.ok and e.data.len > 0) _ = out_buf.appendSlice(self.arena, e.data);
                return e.ok;
            }
        }
        if (self.host.start_read_fn) |rf| {
            var ok: bool = false;
            const res = rf(self.host.ctx, path, out_buf, &ok);
            if (res == .pending) {
                self.need_vfs_wait = true;
                if (self.pending_vfs_path.len > 0) self.arena.freeSlice(self.pending_vfs_path);
                self.pending_vfs_path = env_mod.ShellEnv.dupBytes(self.arena, path) orelse &.{};
                return false;
            }
            const p_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, path) orelse &.{};
            const d_dup: []u8 = if (ok and out_buf.items.len > 0) (env_mod.ShellEnv.dupBytes(self.arena, out_buf.items) orelse &.{}) else &.{};
            _ = self.vfs_read_cache.append(self.arena, .{ .path = p_dup, .ok = ok, .data = d_dup });
            return ok;
        }
        return false;
    }

    fn onSessionWriteFile(ctx: ?*anyopaque, path: []const u8, data: []const u8, append: bool) bool {
        const self: *BashSession = @ptrCast(@alignCast(ctx.?));
        if (self.need_subst_script != null or self.need_vfs_wait) return false;
        if (self.vfs_write_done) return self.vfs_write_ok;
        if (self.host.start_write_fn) |wf| {
            var ok: bool = false;
            const res = wf(self.host.ctx, path, data, append, &ok);
            if (res == .pending) {
                self.need_vfs_wait = true;
                if (self.pending_vfs_path.len > 0) self.arena.freeSlice(self.pending_vfs_path);
                self.pending_vfs_path = env_mod.ShellEnv.dupBytes(self.arena, path) orelse &.{};
                return false;
            }
            return ok;
        }
        return false;
    }

    fn onSessionStatFile(ctx: ?*anyopaque, path: []const u8) StatFileResult {
        const self: *BashSession = @ptrCast(@alignCast(ctx.?));
        if (self.need_subst_script != null or self.need_vfs_wait) return .{};
        for (self.vfs_stat_cache.items) |e| {
            if (std.mem.eql(u8, e.path, path)) return e.res;
        }
        if (self.host.start_stat_fn) |sf| {
            var st: StatFileResult = .{};
            const res = sf(self.host.ctx, path, &st);
            if (res == .pending) {
                self.need_vfs_wait = true;
                if (self.pending_vfs_path.len > 0) self.arena.freeSlice(self.pending_vfs_path);
                self.pending_vfs_path = env_mod.ShellEnv.dupBytes(self.arena, path) orelse &.{};
                return .{};
            }
            const p_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, path) orelse &.{};
            _ = self.vfs_stat_cache.append(self.arena, .{ .path = p_dup, .res = st });
            return st;
        }
        return .{};
    }

    fn onFramePop(ctx: ?*anyopaque, ud: usize, _: *u64) void {
        const self: *BashSession = @ptrCast(@alignCast(ctx.?));
        const scope: *BashFuncScope = @ptrFromInt(ud);
        if (scope.is_func) {
            for (self.rt.env.pos_args.items) |a| self.arena.freeSlice(a);
            self.rt.env.pos_args.deinit(self.arena);
            self.rt.env.pos_args = scope.saved_pos;
            self.rt.env.returning = scope.prev_returning;
        }
        self.arena.destroy(scope);
    }

    fn onHost(ctx_ptr: ?*anyopaque, host_id: u16, args: []const u64, out_val: *u64) despatch.HostCallOutcome {
        const self: *BashSession = @ptrCast(@alignCast(ctx_ptr.?));
        switch (host_id) {
            HOST_LOOP_CTRL => {
                if (self.rt.breaking) {
                    self.rt.breaking = false;
                    out_val.* = 1;
                } else if (self.rt.continuing) {
                    self.rt.continuing = false;
                    out_val.* = 2;
                } else if (self.rt.env.exited or self.rt.env.returning) {
                    out_val.* = 3;
                } else {
                    out_val.* = 0;
                }
                return .completed;
            },
            HOST_CHECK_STOP => {
                out_val.* = @as(u32, @bitCast(self.rt.env.last_status));
                return .completed;
            },
            HOST_WHILE_EXIT => {
                if (!self.rt.env.exited and !self.rt.env.returning) {
                    const st: i32 = @bitCast(@as(u32, @truncate(args[0])));
                    self.rt.env.last_status = st;
                }
                out_val.* = @as(u32, @bitCast(self.rt.env.last_status));
                return .completed;
            },
            HOST_SET_STATUS => {
                const st: i32 = @bitCast(@as(u32, @truncate(args[0])));
                const op: parser_mod.ListOp = @enumFromInt(@as(u8, @truncate(args[1])));
                self.rt.env.last_status = st;
                if (self.rt.env.errexit and st != 0 and op == .seq) {
                    self.rt.env.exited = true;
                    self.rt.env.exit_code = st;
                }
                out_val.* = @as(u32, @bitCast(st));
                return .completed;
            },
            HOST_SUBSHELL_PUSH => {
                if (self.rt.env.cloneForSubshell(self.arena)) |sub_env| {
                    if (self.subshell_envs.append(self.arena, self.rt.env)) {
                        self.rt.env = sub_env;
                    } else {
                        var se = sub_env;
                        se.deinit(self.arena);
                    }
                }
                out_val.* = 0;
                return .completed;
            },
            HOST_SUBSHELL_POP => {
                const sub_st: i32 = @bitCast(@as(u32, @truncate(args[0])));
                if (self.subshell_envs.items.len > 0) {
                    self.rt.env.deinit(self.arena);
                    self.rt.env = self.subshell_envs.items[self.subshell_envs.items.len - 1];
                    self.subshell_envs.items.len -= 1;
                }
                self.rt.env.last_status = sub_st;
                out_val.* = @as(u32, @bitCast(sub_st));
                return .completed;
            },
            HOST_PIPE_STAGE_BEGIN => {
                self.pipe_capturing = (args[0] != 0);
                if (self.pipe_capturing) self.pipe_stage_capture.items.len = 0;
                out_val.* = 0;
                return .completed;
            },
            HOST_PIPE_STAGE_NEXT => {
                if (args.len >= 1) {
                    const st_prev: i32 = @bitCast(@as(u32, @truncate(args[0])));
                    if (st_prev != 0) self.pipe_fail_status = st_prev;
                }
                self.pipe_stage_stdin.items.len = 0;
                if (self.pipe_stage_capture.items.len > 0) {
                    _ = self.pipe_stage_stdin.appendSlice(self.arena, self.pipe_stage_capture.items);
                }
                self.pipe_stage_capture.items.len = 0;
                self.pipe_capturing = false;
                out_val.* = 0;
                return .completed;
            },
            HOST_PIPE_STAGE_END => {
                const st: i32 = @bitCast(@as(u32, @truncate(args[0])));
                const negated = args[1] != 0;
                const eff_st: i32 = if (self.rt.env.pipefail and st == 0 and self.pipe_fail_status != 0) self.pipe_fail_status else st;
                self.pipe_fail_status = 0;
                self.pipe_stage_stdin.items.len = 0;
                self.pipe_stage_capture.items.len = 0;
                self.pipe_capturing = false;
                const final_st: i32 = if (negated) (if (eff_st == 0) 1 else 0) else eff_st;
                out_val.* = @as(u32, @bitCast(final_st));
                return .completed;
            },
            HOST_FOR_INIT => {
                const cmd_idx: usize = @intCast(@as(u32, @truncate(args[0])));
                const cmd = self.cmd_nodes.items[cmd_idx];
                self.clearPendingTriggers();
                const prev_sess = self.rt.session_ctx;
                self.rt.session_ctx = self;
                defer self.rt.session_ctx = prev_sess;
                var it: ForIter = .{ .var_name = cmd.for_var, .active = true };
                if (!cmd.for_has_in) {
                    for (self.rt.env.pos_args.items) |pa| {
                        const d = env_mod.ShellEnv.dupBytes(self.arena, pa) orelse return .trap;
                        if (!it.items.append(self.arena, d)) {
                            self.arena.freeSlice(d);
                            return .trap;
                        }
                    }
                } else {
                    var ectx: expand_mod.ExpandCtx = .{
                        .arena = self.arena,
                        .env = &self.rt.env,
                        .cmdsub_ctx = self.rt,
                        .cmdsub_fn = BashRuntime.cmdSubCallback,
                    };
                    for (cmd.for_words.items) |w| {
                        var braced: arena_mod.PalVec([]u8) = .{};
                        defer {
                            for (braced.items) |bw| self.arena.freeSlice(bw);
                            braced.deinit(self.arena);
                        }
                        if (!expand_mod.expandBraces(self.arena, w, &braced)) {
                            it.deinit(self.arena);
                            return .trap;
                        }
                        for (braced.items) |bw| {
                            const ex = expand_mod.expandWord(&ectx, bw) orelse {
                                if (self.need_subst_script != null) break;
                                it.deinit(self.arena);
                                return .trap;
                            };
                            if (self.need_subst_script != null) {
                                self.arena.freeSlice(ex);
                                break;
                            }
                            // Word-split `$(...)` and array `@`/`*` expansions on ASCII whitespace.
                            if (std.mem.indexOf(u8, bw, "$(") != null or std.mem.indexOfScalar(u8, bw, '`') != null or std.mem.indexOf(u8, bw, "[@]") != null or std.mem.indexOf(u8, bw, "[*]") != null) {
                                var ws_it = std.mem.tokenizeAny(u8, ex, " \t\n");
                                while (ws_it.next()) |tok| {
                                    const td = env_mod.ShellEnv.dupBytes(self.arena, tok) orelse continue;
                                    if (!it.items.append(self.arena, td)) self.arena.freeSlice(td);
                                }
                                self.arena.freeSlice(ex);
                            } else {
                                if (!it.items.append(self.arena, ex)) {
                                    self.arena.freeSlice(ex);
                                    it.deinit(self.arena);
                                    return .trap;
                                }
                            }
                        }
                        if (self.need_subst_script != null) break;
                    }
                }
                if (self.need_subst_script) |sub_src| {
                    it.deinit(self.arena);
                    const sub_f = self.parseAndCompile(sub_src, true) orelse {
                        self.clearPendingTriggers();
                        return .trap;
                    };
                    const sub_fid = self.sched.spawn(self.arena, sub_f, &.{}, self.makeInterpEnv(), 4096) orelse {
                        self.clearPendingTriggers();
                        return .trap;
                    };
                    while (self.fiber_roles.items.len <= sub_fid) {
                        _ = self.fiber_roles.append(self.arena, .{});
                    }
                    const cap_buf = self.arena.create(arena_mod.PalVec(u8)) orelse return .trap;
                    cap_buf.* = .{};
                    self.fiber_roles.items[sub_fid] = .{
                        .capture_buf = cap_buf,
                        .subst_script = env_mod.ShellEnv.dupBytes(self.arena, sub_src),
                    };
                    self.clearPendingTriggers();
                    self.sched.parkOnFiber(self.active_fid, sub_fid);
                    return .suspend_fiber;
                }
                self.clearCmdCaches();
                const slot: u32 = @intCast(self.for_iters.items.len);
                if (!self.for_iters.append(self.arena, it)) {
                    it.deinit(self.arena);
                    return .trap;
                }
                out_val.* = slot;
                return .completed;
            },
            HOST_FOR_NEXT => {
                const slot: usize = @intCast(@as(u32, @truncate(args[0])));
                const it = &self.for_iters.items[slot];
                if (self.rt.env.exited or self.rt.env.returning or it.idx >= it.items.items.len) {
                    out_val.* = 0;
                    return .completed;
                }
                const val = it.items.items[it.idx];
                it.idx += 1;
                _ = self.rt.env.setVar(self.arena, it.var_name, val, false);
                out_val.* = 1;
                return .completed;
            },
            HOST_FOR_END => {
                const slot: usize = @intCast(@as(u32, @truncate(args[0])));
                self.for_iters.items[slot].deinit(self.arena);
                out_val.* = @as(u32, @bitCast(self.rt.env.last_status));
                return .completed;
            },
            HOST_CASE_MATCH => {
                const cmd_idx: usize = @intCast(@as(u32, @truncate(args[0])));
                const cmd = self.cmd_nodes.items[cmd_idx];
                self.clearPendingTriggers();
                const prev_sess = self.rt.session_ctx;
                self.rt.session_ctx = self;
                defer self.rt.session_ctx = prev_sess;
                var ectx: expand_mod.ExpandCtx = .{
                    .arena = self.arena,
                    .env = &self.rt.env,
                    .cmdsub_ctx = self.rt,
                    .cmdsub_fn = BashRuntime.cmdSubCallback,
                };
                const subj = expand_mod.expandWord(&ectx, cmd.case_word) orelse {
                    if (self.need_subst_script) |sub_src| {
                        const sub_f = self.parseAndCompile(sub_src, true) orelse {
                            self.clearPendingTriggers();
                            return .trap;
                        };
                        const sub_fid = self.sched.spawn(self.arena, sub_f, &.{}, self.makeInterpEnv(), 4096) orelse {
                            self.clearPendingTriggers();
                            return .trap;
                        };
                        while (self.fiber_roles.items.len <= sub_fid) {
                            _ = self.fiber_roles.append(self.arena, .{});
                        }
                        const cap_buf = self.arena.create(arena_mod.PalVec(u8)) orelse return .trap;
                        cap_buf.* = .{};
                        self.fiber_roles.items[sub_fid] = .{
                            .capture_buf = cap_buf,
                            .subst_script = env_mod.ShellEnv.dupBytes(self.arena, sub_src),
                        };
                        self.clearPendingTriggers();
                        self.sched.parkOnFiber(self.active_fid, sub_fid);
                        return .suspend_fiber;
                    }
                    return .trap;
                };
                defer self.arena.freeSlice(subj);
                self.clearCmdCaches();
                for (cmd.case_arms.items, 0..) |*arm, ai| {
                    for (arm.patterns.items) |pat_raw| {
                        const pat = expand_mod.expandWord(&ectx, pat_raw) orelse return .trap;
                        defer self.arena.freeSlice(pat);
                        if (globMatch(pat, subj)) {
                            out_val.* = @intCast(ai);
                            return .completed;
                        }
                    }
                }
                out_val.* = 0xFFFF_FFFE; // -2: no arm matched
                return .completed;
            },
            HOST_FINISH_SUBST => {
                if (self.active_fid < self.fiber_roles.items.len) {
                    const role = &self.fiber_roles.items[self.active_fid];
                    if (role.subst_script) |ss| {
                        const raw = if (role.capture_buf) |cb| cb.items else &[_]u8{};
                        const trimmed = std.mem.trimEnd(u8, raw, "\n");
                        const s_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, ss) orelse &.{};
                        const o_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, trimmed) orelse &.{};
                        _ = self.subst_cache.append(self.arena, .{ .script = s_dup, .output = o_dup });
                    }
                }
                out_val.* = 0;
                return .completed;
            },
            HOST_EXEC_PIPE => {
                const pipe_idx: usize = @intCast(@as(u32, @truncate(args[0])));
                const is_bg = args[1] != 0;
                const pipe = self.pipe_nodes.items[pipe_idx];

                self.clearPendingTriggers();

                const prev_sess = self.rt.session_ctx;
                const prev_ectx = self.rt.exec_ctx;
                const prev_efn = self.rt.exec_fn;
                const prev_vctx = self.rt.vfs_ctx;
                const prev_rfn = self.rt.read_file_fn;
                const prev_wfn = self.rt.write_file_fn;
                const prev_sfn = self.rt.stat_file_fn;
                self.rt.session_ctx = self;
                self.rt.exec_ctx = self;
                self.rt.exec_fn = onSessionExecExternal;
                self.rt.vfs_ctx = self;
                self.rt.read_file_fn = onSessionReadFile;
                self.rt.write_file_fn = onSessionWriteFile;
                self.rt.stat_file_fn = onSessionStatFile;
                defer {
                    self.rt.session_ctx = prev_sess;
                    self.rt.exec_ctx = prev_ectx;
                    self.rt.exec_fn = prev_efn;
                    self.rt.vfs_ctx = prev_vctx;
                    self.rt.read_file_fn = prev_rfn;
                    self.rt.write_file_fn = prev_wfn;
                    self.rt.stat_file_fn = prev_sfn;
                }

                var out_buf: arena_mod.PalVec(u8) = .{};
                defer out_buf.deinit(self.arena);
                var err_buf: arena_mod.PalVec(u8) = .{};
                defer err_buf.deinit(self.arena);

                var status: i32 = 0;
                if (is_bg) {
                    if (self.rt.env.cloneForSubshell(self.arena)) |bg_env_init| {
                        var bg_env = bg_env_init;
                        defer bg_env.deinit(self.arena);
                        var bg_rt: BashRuntime = .{
                            .arena = self.arena,
                            .env = bg_env,
                            .exec_ctx = self,
                            .exec_fn = onSessionExecExternal,
                            .vfs_ctx = self,
                            .read_file_fn = onSessionReadFile,
                            .write_file_fn = onSessionWriteFile,
                            .stat_file_fn = onSessionStatFile,
                        };
                        _ = bg_rt.execPipeline(pipe, &.{}, &out_buf, &err_buf);
                        bg_rt.io_tbl.deinit(self.arena);
                        bg_env = bg_rt.env;
                    }
                    status = 0;
                } else {
                    status = self.rt.execPipeline(pipe, self.pipe_stage_stdin.items, &out_buf, &err_buf);
                }

                if (self.need_subst_script) |sub_src| {
                    const sub_f = self.parseAndCompile(sub_src, true) orelse {
                        self.clearPendingTriggers();
                        out_val.* = 1;
                        return .completed;
                    };
                    const sub_fid = self.sched.spawn(self.arena, sub_f, &.{}, self.makeInterpEnv(), 4096) orelse {
                        self.clearPendingTriggers();
                        out_val.* = 1;
                        return .completed;
                    };
                    while (self.fiber_roles.items.len <= sub_fid) {
                        _ = self.fiber_roles.append(self.arena, .{});
                    }
                    const cap_buf = self.arena.create(arena_mod.PalVec(u8)) orelse return .trap;
                    cap_buf.* = .{};
                    self.fiber_roles.items[sub_fid] = .{
                        .capture_buf = cap_buf,
                        .subst_script = env_mod.ShellEnv.dupBytes(self.arena, sub_src),
                    };
                    self.clearPendingTriggers();
                    self.sched.parkOnFiber(self.active_fid, sub_fid);
                    return .suspend_fiber;
                }

                if (self.need_ov_builtin_wait) {
                    if (self.ov_builtin_slot) |sl| {
                        self.sched.parkOnOverlapped(self.active_fid, &sl.ov, ovBuiltinRetryExtract);
                    }
                    self.need_ov_builtin_wait = false;
                    return .suspend_fiber;
                }

                if (self.need_vfs_wait) {
                    self.parked_fid = self.active_fid;
                    return .suspend_fiber;
                }

                if (self.need_ext_wait) {
                    self.emitOutput(out_buf.items, err_buf.items);
                    self.parked_fid = self.active_fid;
                    return .suspend_fiber;
                }

                if (self.pending_func_src) |fsrc| {
                    const fn_srk = self.parseAndCompile(fsrc, false) orelse {
                        self.clearPendingTriggers();
                        self.clearCmdCaches();
                        out_val.* = 1;
                        return .completed;
                    };
                    const sf = self.sched.get(self.active_fid) orelse return .trap;
                    const caller_f = sf.fiber.top_frame orelse return .trap;
                    const ret_slot: u32 = if (caller_f.pc > 0) caller_f.pc - 1 else 0;

                    const scope = self.arena.create(BashFuncScope) orelse return .trap;
                    scope.* = .{
                        .saved_pos = self.rt.env.pos_args,
                        .prev_returning = self.rt.env.returning,
                        .is_func = true,
                    };
                    self.rt.env.pos_args = .{};
                    var arg_slices: [32][]const u8 = undefined;
                    const ac = @min(self.pending_func_args.items.len, arg_slices.len);
                    for (0..ac) |ai| arg_slices[ai] = self.pending_func_args.items[ai];
                    _ = self.rt.env.setPosArgs(self.arena, arg_slices[0..ac]);
                    self.rt.env.returning = false;

                    if (sf.fiber.pushFrame(self.arena, fn_srk, &.{}, ret_slot, true) != .none) {
                        self.arena.destroy(scope);
                        return .trap;
                    }
                    sf.fiber.top_frame.?.user_data = @intFromPtr(scope);
                    self.clearPendingTriggers();
                    self.clearCmdCaches();
                    return .pushed_frame;
                }

                if (self.pending_eval_src) |esrc| {
                    const ev_srk = self.parseAndCompile(esrc, false) orelse {
                        self.clearPendingTriggers();
                        self.clearCmdCaches();
                        out_val.* = 1;
                        return .completed;
                    };
                    const sf = self.sched.get(self.active_fid) orelse return .trap;
                    const caller_f = sf.fiber.top_frame orelse return .trap;
                    const ret_slot: u32 = if (caller_f.pc > 0) caller_f.pc - 1 else 0;
                    if (sf.fiber.pushFrame(self.arena, ev_srk, &.{}, ret_slot, true) != .none) return .trap;
                    self.clearPendingTriggers();
                    self.clearCmdCaches();
                    return .pushed_frame;
                }

                self.emitOutput(out_buf.items, err_buf.items);
                const is_subst_fiber = self.active_fid < self.fiber_roles.items.len and self.fiber_roles.items[self.active_fid].capture_buf != null;
                if (!is_subst_fiber) self.clearCmdCaches();
                out_val.* = @as(u32, @bitCast(status));
                return .completed;
            },
            else => return .trap,
        }
    }

    fn emitOutput(self: *BashSession, out_bytes: []const u8, err_bytes: []const u8) void {
        if (self.pipe_capturing) {
            if (out_bytes.len > 0) _ = self.pipe_stage_capture.appendSlice(self.arena, out_bytes);
            if (err_bytes.len > 0) {
                if (self.host.flush_output_fn) |ff| ff(self.host.ctx, &.{}, err_bytes);
            }
            return;
        }
        if (self.active_fid < self.fiber_roles.items.len) {
            if (self.fiber_roles.items[self.active_fid].capture_buf) |cb| {
                if (out_bytes.len > 0) _ = cb.appendSlice(self.arena, out_bytes);
                if (err_bytes.len > 0) {
                    if (self.host.flush_output_fn) |ff| ff(self.host.ctx, &.{}, err_bytes);
                }
                return;
            }
        }
        if (out_bytes.len > 0 or err_bytes.len > 0) {
            if (self.host.flush_output_fn) |ff| ff(self.host.ctx, out_bytes, err_bytes);
        }
    }

    pub fn appendCapturedOutput(self: *BashSession, out_bytes: []const u8, err_bytes: []const u8) void {
        if (self.pipe_capturing) {
            if (out_bytes.len > 0) _ = self.pipe_stage_capture.appendSlice(self.arena, out_bytes);
            if (err_bytes.len > 0) {
                if (self.host.flush_output_fn) |ff| ff(self.host.ctx, &.{}, err_bytes);
            }
            return;
        }
        if (self.parked_fid) |pfid| {
            if (pfid < self.fiber_roles.items.len) {
                if (self.fiber_roles.items[pfid].capture_buf) |cb| {
                    if (out_bytes.len > 0) _ = cb.appendSlice(self.arena, out_bytes);
                    if (err_bytes.len > 0) {
                        if (self.host.flush_output_fn) |ff| ff(self.host.ctx, &.{}, err_bytes);
                    }
                    return;
                }
            }
        }
        if (self.host.flush_output_fn) |ff| ff(self.host.ctx, out_bytes, err_bytes);
    }

    const BASH_FREEZE_MAGIC = [4]u8{ 'B', 'S', 'F', 'Z' };
    const BASH_FREEZE_VERSION: u16 = 1;

    fn encodeShellEnv(env: *const env_mod.ShellEnv, w: *frame_mod.SnapWriter) bool {
        if (!w.writeBytes(env.cwd)) return false;
        if (!w.writeBytes(env.arg0)) return false;
        if (!w.writeI32(env.last_status)) return false;
        if (!w.writeU8(if (env.errexit) 1 else 0)) return false;
        if (!w.writeU8(if (env.nounset) 1 else 0)) return false;
        if (!w.writeU8(if (env.exited) 1 else 0)) return false;
        if (!w.writeI32(env.exit_code)) return false;
        if (!w.writeU8(if (env.returning) 1 else 0)) return false;
        if (!w.writeU32(@intCast(env.vars.items.len))) return false;
        for (env.vars.items) |v| {
            if (!w.writeBytes(v.name)) return false;
            if (!w.writeBytes(v.val)) return false;
            if (!w.writeU8(if (v.exported) 1 else 0)) return false;
        }
        if (!w.writeU32(@intCast(env.funcs.items.len))) return false;
        for (env.funcs.items) |fn_e| {
            if (!w.writeBytes(fn_e.name)) return false;
            if (!w.writeBytes(fn_e.body)) return false;
        }
        if (!w.writeU32(@intCast(env.pos_args.items.len))) return false;
        for (env.pos_args.items) |pa| {
            if (!w.writeBytes(pa)) return false;
        }
        return true;
    }

    fn decodeShellEnv(arena: *arena_mod.PalArena, r: *frame_mod.SnapReader) ?env_mod.ShellEnv {
        var env: env_mod.ShellEnv = .{};
        errdefer env.deinit(arena);
        env.cwd = env_mod.ShellEnv.dupBytes(arena, r.readBytes() orelse return null) orelse return null;
        env.arg0 = env_mod.ShellEnv.dupBytes(arena, r.readBytes() orelse return null) orelse return null;
        env.last_status = r.readI32() orelse return null;
        env.errexit = (r.readU8() orelse return null) != 0;
        env.nounset = (r.readU8() orelse return null) != 0;
        env.exited = (r.readU8() orelse return null) != 0;
        env.exit_code = r.readI32() orelse return null;
        env.returning = (r.readU8() orelse return null) != 0;
        const vcnt = r.readU32() orelse return null;
        for (0..vcnt) |_| {
            const nm = r.readBytes() orelse return null;
            const vl = r.readBytes() orelse return null;
            const ex = (r.readU8() orelse return null) != 0;
            if (!env.setVar(arena, nm, vl, ex)) return null;
        }
        const fcnt = r.readU32() orelse return null;
        for (0..fcnt) |_| {
            const nm = r.readBytes() orelse return null;
            const bd = r.readBytes() orelse return null;
            if (!env.setFunc(arena, nm, bd)) return null;
        }
        const pcnt = r.readU32() orelse return null;
        for (0..pcnt) |_| {
            const pa = env_mod.ShellEnv.dupBytes(arena, r.readBytes() orelse return null) orelse return null;
            if (!env.pos_args.append(arena, pa)) {
                arena.freeSlice(pa);
                return null;
            }
        }
        return env;
    }

    fn encodeBashFuncScope(_: ?*anyopaque, ud: usize, w: *frame_mod.SnapWriter) bool {
        const sc: *const BashFuncScope = @ptrFromInt(ud);
        if (!w.writeU8(if (sc.is_func) 1 else 0)) return false;
        if (!w.writeU8(if (sc.prev_returning) 1 else 0)) return false;
        if (!w.writeU32(@intCast(sc.saved_pos.items.len))) return false;
        for (sc.saved_pos.items) |pa| if (!w.writeBytes(pa)) return false;
        return true;
    }

    fn decodeBashFuncScope(ctx: ?*anyopaque, r: *frame_mod.SnapReader) ?usize {
        const arena: *arena_mod.PalArena = @ptrCast(@alignCast(ctx.?));
        const is_fn = (r.readU8() orelse return null) != 0;
        const prev_ret = (r.readU8() orelse return null) != 0;
        const pcnt = r.readU32() orelse return null;
        const sc = arena.create(BashFuncScope) orelse return null;
        sc.* = .{ .is_func = is_fn, .prev_returning = prev_ret };
        for (0..pcnt) |_| {
            const pa = env_mod.ShellEnv.dupBytes(arena, r.readBytes() orelse return null) orelse return null;
            if (!sc.saved_pos.append(arena, pa)) {
                arena.freeSlice(pa);
                return null;
            }
        }
        return @intFromPtr(sc);
    }

    /// Freezes the entire `BashSession` and `BashRuntime.env` at a suspended
    /// safepoint into a portable binary snapshot with zero raw host pointers.
    pub fn freeze(self: *const BashSession, out: *arena_mod.PalVec(u8)) bool {
        var w: frame_mod.SnapWriter = .{ .arena = self.arena, .buf = out };
        if (!out.appendSlice(self.arena, &BASH_FREEZE_MAGIC)) return false;
        if (!w.writeU16(BASH_FREEZE_VERSION)) return false;

        // 1. ShellEnv + subshell_envs
        if (!encodeShellEnv(&self.rt.env, &w)) return false;
        if (!w.writeU32(@intCast(self.subshell_envs.items.len))) return false;
        for (self.subshell_envs.items) |*se| {
            if (!encodeShellEnv(se, &w)) return false;
        }

        // 2. Compiled script sources (re-parsed deterministically on thaw)
        if (!w.writeU32(@intCast(self.scripts.items.len))) return false;
        for (self.scripts.items) |sc| {
            if (!w.writeBytes(sc.src)) return false;
            if (!w.writeU8(if (sc.is_subst) 1 else 0)) return false;
        }

        // 3. ForIter slots
        if (!w.writeU32(@intCast(self.for_iters.items.len))) return false;
        for (self.for_iters.items) |it| {
            if (!w.writeBytes(it.var_name)) return false;
            if (!w.writeU32(@intCast(it.idx))) return false;
            if (!w.writeU8(if (it.active) 1 else 0)) return false;
            if (!w.writeU32(@intCast(it.items.items.len))) return false;
            for (it.items.items) |v| if (!w.writeBytes(v)) return false;
        }

        // 4. Pipeline buffers + subst_cache + fiber_roles + session flags
        if (!w.writeBytes(self.pipe_stage_stdin.items)) return false;
        if (!w.writeBytes(self.pipe_stage_capture.items)) return false;
        if (!w.writeU8(if (self.pipe_capturing) 1 else 0)) return false;

        if (!w.writeU32(@intCast(self.subst_cache.items.len))) return false;
        for (self.subst_cache.items) |e| {
            if (!w.writeBytes(e.script)) return false;
            if (!w.writeBytes(e.output)) return false;
        }

        if (!w.writeU32(@intCast(self.fiber_roles.items.len))) return false;
        for (self.fiber_roles.items) |fr| {
            if (!w.writeU8(if (fr.capture_buf != null) 1 else 0)) return false;
            if (fr.capture_buf) |cb| if (!w.writeBytes(cb.items)) return false;
            if (!w.writeU8(if (fr.subst_script != null) 1 else 0)) return false;
            if (fr.subst_script) |ss| if (!w.writeBytes(ss)) return false;
        }

        if (!w.writeU32(self.active_fid)) return false;
        if (!w.writeU8(if (self.root_fid != null) 1 else 0)) return false;
        if (self.root_fid) |rf| if (!w.writeU32(rf)) return false;
        if (!w.writeU8(if (self.parked_fid != null) 1 else 0)) return false;
        if (self.parked_fid) |pf| if (!w.writeU32(pf)) return false;
        if (!w.writeI32(self.last_exit_code)) return false;
        if (!w.writeU8(if (self.active) 1 else 0)) return false;

        // 5. FiberScheduler fibers
        if (!w.writeU32(@intCast(self.sched.rr_cursor))) return false;
        if (!w.writeU32(@intCast(self.sched.fibers.items.len))) return false;
        for (self.sched.fibers.items) |*sf| {
            if (!w.writeU32(sf.id)) return false;
            if (!w.writeU8(if (sf.active) 1 else 0)) return false;
            if (!w.writeU8(@intFromEnum(sf.wait_kind))) return false;
            if (!w.writeU32(sf.wait_target_fiber)) return false;
            if (!w.writeI64(sf.step_budget)) return false;
            if (!w.writeU64(sf.exit_value)) return false;
            if (!frame_mod.freezeFiber(&sf.fiber, &w, null, encodeBashFuncScope)) return false;
        }
        return true;
    }

    /// Restores a frozen `BashSession` and `rt.env` into a brand-new `PalArena`
    /// and `BashRuntime`, ready to resume via `step()`.
    pub fn thaw(
        self: *BashSession,
        data: []const u8,
    ) bool {
        if (data.len < 6 or !std.mem.eql(u8, data[0..4], &BASH_FREEZE_MAGIC)) return false;
        var r: frame_mod.SnapReader = .{ .data = data, .pos = 4 };
        const ver = r.readU16() orelse return false;
        if (ver != BASH_FREEZE_VERSION) return false;

        self.resetExecution();

        // 1. ShellEnv + subshell_envs
        const new_env = decodeShellEnv(self.arena, &r) orelse return false;
        self.rt.env.deinit(self.arena);
        self.rt.env = new_env;
        const sub_cnt = r.readU32() orelse return false;
        for (0..sub_cnt) |_| {
            const se = decodeShellEnv(self.arena, &r) orelse return false;
            if (!self.subshell_envs.append(self.arena, se)) return false;
        }

        // 2. Re-parse & re-compile scripts deterministically so all SRK funcs/node indices match 1:1
        const sc_cnt = r.readU32() orelse return false;
        for (0..sc_cnt) |_| {
            const src = r.readBytes() orelse return false;
            const is_sub = (r.readU8() orelse return false) != 0;
            if (self.parseAndCompile(src, is_sub) == null) return false;
        }

        // 3. ForIter slots
        const fi_cnt = r.readU32() orelse return false;
        for (0..fi_cnt) |_| {
            const vn_bytes = r.readBytes() orelse return false;
            const vn = env_mod.ShellEnv.dupBytes(self.arena, vn_bytes) orelse return false;
            const idx = r.readU32() orelse return false;
            const act = (r.readU8() orelse return false) != 0;
            const icnt = r.readU32() orelse return false;
            var it: ForIter = .{ .var_name = vn, .idx = idx, .active = act };
            for (0..icnt) |_| {
                const iv = env_mod.ShellEnv.dupBytes(self.arena, r.readBytes() orelse return false) orelse return false;
                if (!it.items.append(self.arena, iv)) return false;
            }
            if (!self.for_iters.append(self.arena, it)) return false;
        }

        // 4. Pipeline buffers + subst_cache + fiber_roles + session flags
        if (!self.pipe_stage_stdin.appendSlice(self.arena, r.readBytes() orelse return false)) return false;
        if (!self.pipe_stage_capture.appendSlice(self.arena, r.readBytes() orelse return false)) return false;
        self.pipe_capturing = (r.readU8() orelse return false) != 0;

        const sub_cache_n = r.readU32() orelse return false;
        for (0..sub_cache_n) |_| {
            const s_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, r.readBytes() orelse return false) orelse return false;
            const o_dup: []u8 = env_mod.ShellEnv.dupBytes(self.arena, r.readBytes() orelse return false) orelse return false;
            if (!self.subst_cache.append(self.arena, .{ .script = s_dup, .output = o_dup })) return false;
        }

        const fr_n = r.readU32() orelse return false;
        for (0..fr_n) |_| {
            var role: FiberRole = .{};
            if ((r.readU8() orelse return false) != 0) {
                const cb = self.arena.create(arena_mod.PalVec(u8)) orelse return false;
                cb.* = .{};
                if (!cb.appendSlice(self.arena, r.readBytes() orelse return false)) return false;
                role.capture_buf = cb;
            }
            if ((r.readU8() orelse return false) != 0) {
                role.subst_script = env_mod.ShellEnv.dupBytes(self.arena, r.readBytes() orelse return false) orelse return false;
            }
            if (!self.fiber_roles.append(self.arena, role)) return false;
        }

        self.active_fid = r.readU32() orelse return false;
        self.root_fid = if ((r.readU8() orelse return false) != 0) (r.readU32() orelse return false) else null;
        self.parked_fid = if ((r.readU8() orelse return false) != 0) (r.readU32() orelse return false) else null;
        self.last_exit_code = r.readI32() orelse return false;
        self.active = (r.readU8() orelse return false) != 0;

        // 5. FiberScheduler fibers
        self.sched.rr_cursor = r.readU32() orelse return false;
        const fib_n = r.readU32() orelse return false;
        const const_funcs = self.arena.allocSlice(*const func_mod.SrkFunc, self.funcs.items.len) orelse return false;
        defer self.arena.freeSlice(const_funcs);
        for (self.funcs.items, 0..) |f, i| const_funcs[i] = f;
        for (0..fib_n) |_| {
            const id = r.readU32() orelse return false;
            const act = (r.readU8() orelse return false) != 0;
            const wk: scheduler.WaitKind = @enumFromInt(r.readU8() orelse return false);
            const wt = r.readU32() orelse return false;
            const bud = r.readI64() orelse return false;
            const ev = r.readU64() orelse return false;
            const fib = frame_mod.thawFiber(self.arena, &r, const_funcs, self.arena, decodeBashFuncScope) orelse return false;
            if (!self.sched.fibers.append(self.arena, .{
                .id = id,
                .active = act,
                .fiber = fib,
                .env = self.makeInterpEnv(),
                .wait_kind = wk,
                .wait_target_fiber = wt,
                .step_budget = bud,
                .exit_value = ev,
            })) return false;
        }
        return true;
    }
};

test "BashRuntime executes async VirtualPipe pipelines, command substitution, loops, and subshells over SRK" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    const script =
        \\X=3
        \\(X=99)
        \\echo "hello-$(echo hourglass)" | tr a-z A-Z
        \\for i in 1 2 3; do
        \\  X=$((X + i))
        \\done
        \\if [ "$X" -eq 9 ]; then
        \\  echo "sum=$X"
        \\fi
    ;

    const res = rt.evalScript(script, &.{}, &out, &err_out);
    try std.testing.expect(!res.isErr());
    try std.testing.expectEqual(@as(i32, 0), res.ok);
    try std.testing.expectEqualStrings("HELLO-HOURGLASS\nsum=9\n", out.items);
}

test "BashRuntime per-command env overlay, file redirections, and ReplSession multiline feed" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const MemVfs = struct {
        arena: *arena_mod.PalArena,
        file_a: arena_mod.PalVec(u8) = .{},
        file_err: arena_mod.PalVec(u8) = .{},

        fn readFile(ctx: ?*anyopaque, path: []const u8, out_buf: *arena_mod.PalVec(u8)) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "a.txt")) {
                return out_buf.appendSlice(self.arena, self.file_a.items);
            }
            return false;
        }

        fn writeFile(ctx: ?*anyopaque, path: []const u8, data: []const u8, append: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const target = if (std.mem.eql(u8, path, "a.txt"))
                &self.file_a
            else if (std.mem.eql(u8, path, "err.txt"))
                &self.file_err
            else
                return false;
            if (!append) target.items.len = 0;
            return target.appendSlice(self.arena, data);
        }

        fn extExec(
            ctx: ?*anyopaque,
            argv: []const []const u8,
            _: []const u8,
            out_buf: *arena_mod.PalVec(u8),
            err_buf: *arena_mod.PalVec(u8),
        ) i32 {
            const rt: *BashRuntime = @ptrCast(@alignCast(ctx.?));
            if (argv.len > 0 and std.mem.eql(u8, argv[0], "show_foo")) {
                const v = rt.env.getVar("FOO") orelse "<unset>";
                _ = out_buf.appendSlice(rt.arena, v);
                _ = out_buf.append(rt.arena, '\n');
                return 0;
            }
            if (argv.len > 0) {
                _ = err_buf.appendSlice(rt.arena, argv[0]);
                _ = err_buf.appendSlice(rt.arena, ": command not found\n");
            }
            return 127;
        }
    };

    var vfs: MemVfs = .{ .arena = &arena };
    defer vfs.file_a.deinit(&arena);
    defer vfs.file_err.deinit(&arena);

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();
    rt.vfs_ctx = &vfs;
    rt.read_file_fn = MemVfs.readFile;
    rt.write_file_fn = MemVfs.writeFile;
    rt.exec_ctx = &rt;
    rt.exec_fn = MemVfs.extExec;

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    // 1. Per-command env overlay: `FOO=temp show_foo` sees `temp`, parent stays `orig`.
    const r1 = rt.evalScript("FOO=orig; FOO=temp show_foo; show_foo", &.{}, &out, &err_out);
    try std.testing.expect(!r1.isErr());
    try std.testing.expectEqualStrings("temp\norig\n", out.items);

    // 2. Redirections: `>`, `>>`, `<`, `2>`.
    out.items.len = 0;
    err_out.items.len = 0;
    const r2 = rt.evalScript("echo first > a.txt; echo second >> a.txt; cat < a.txt; missing_cmd 2> err.txt", &.{}, &out, &err_out);
    try std.testing.expect(!r2.isErr());
    try std.testing.expectEqualStrings("first\nsecond\n", out.items);
    try std.testing.expect(std.mem.indexOf(u8, vfs.file_err.items, "command not found") != null);

    // 3. ReplSession multiline feed: incomplete -> complete -> ran.
    var repl = ReplSession.init(&rt);
    defer repl.deinit();
    out.items.len = 0;
    err_out.items.len = 0;
    const f1 = repl.feed("if [ 1 -eq 1 ]; then\n", &out, &err_out);
    try std.testing.expectEqual(FeedKind.need_more_input, f1.kind);
    const f2 = repl.feed("  echo repl_ok\nfi\n", &out, &err_out);
    try std.testing.expectEqual(FeedKind.ran, f2.kind);
    try std.testing.expectEqual(@as(i32, 0), f2.status);
    try std.testing.expectEqualStrings("repl_ok\n", out.items);
}

test "BashRuntime user functions, return, shift, break/continue, set -e, and & bg isolation" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    const script =
        \\greet() {
        \\  echo "first=$1"
        \\  shift
        \\  echo "second=$1"
        \\  return 7
        \\  echo "unreachable"
        \\}
        \\greet alpha beta
        \\echo "rc=$?"
        \\for x in 1 2 3 4; do
        \\  if [ "$x" -eq 2 ]; then continue; fi
        \\  if [ "$x" -eq 4 ]; then break; fi
        \\  echo "loop=$x"
        \\done
        \\BG_VAR=outer
        \\BG_VAR=inner &
        \\echo "bg=$BG_VAR"
    ;

    const r = rt.evalScript(script, &.{}, &out, &err_out);
    try std.testing.expect(!r.isErr());
    try std.testing.expectEqual(@as(i32, 0), r.ok);
    try std.testing.expectEqualStrings(
        "first=alpha\nsecond=beta\nrc=7\nloop=1\nloop=3\nbg=outer\n",
        out.items,
    );

    // `set -e` aborts script on failing command.
    out.items.len = 0;
    const r2 = rt.evalScript("set -e; echo before; false; echo after", &.{}, &out, &err_out);
    try std.testing.expect(!r2.isErr());
    try std.testing.expectEqual(@as(i32, 1), r2.ok);
    try std.testing.expectEqualStrings("before\n", out.items);
}

test "BashRuntime case/esac, [[ ]], (( )), and source/." {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const SrcVfs = struct {
        arena: *arena_mod.PalArena,
        fn readFile(ctx: ?*anyopaque, path: []const u8, out_buf: *arena_mod.PalVec(u8)) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "helper.sh")) {
                return out_buf.appendSlice(self.arena, "SOURCED=yes\n");
            }
            return false;
        }
    };
    var vfs: SrcVfs = .{ .arena = &arena };

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();
    rt.vfs_ctx = &vfs;
    rt.read_file_fn = SrcVfs.readFile;

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    const script =
        \\WORD=kabibi-rust
        \\case "$WORD" in
        \\  foo|bar) echo nope ;;
        \\  kabibi-*) echo matched-case ;;
        \\  *) echo fallback ;;
        \\esac
        \\if [[ "$WORD" == kabibi-* ]]; then echo matched-dbl; fi
        \\N=5
        \\if (( N > 3 )); then echo arith-ok; fi
        \\source helper.sh
        \\echo "src=$SOURCED"
    ;

    const r = rt.evalScript(script, &.{}, &out, &err_out);
    try std.testing.expect(!r.isErr());
    try std.testing.expectEqual(@as(i32, 0), r.ok);
    try std.testing.expectEqualStrings(
        "matched-case\nmatched-dbl\narith-ok\nsrc=yes\n",
        out.items,
    );
}

test "BashRuntime heredocs (expanded & literal) and chunked streaming pipeline" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    const script =
        \\WHO=kabibi
        \\cat <<EOF | tr a-z A-Z
        \\hello $WHO
        \\EOF
        \\cat <<'LIT'
        \\raw $WHO
        \\LIT
    ;
    const r = rt.evalScript(script, &.{}, &out, &err_out);
    try std.testing.expect(!r.isErr());
    try std.testing.expectEqual(@as(i32, 0), r.ok);
    try std.testing.expectEqualStrings("HELLO KABIBI\nraw $WHO\n", out.items);

    // Verify chunked streaming across >4096 bytes through `cat | tr a-z A-Z`.
    var big_in: arena_mod.PalVec(u8) = .{};
    defer big_in.deinit(&arena);
    for (0..6000) |_| _ = big_in.append(&arena, 'a');
    out.items.len = 0;
    const r2 = rt.evalScript("cat | cat | tr a-z A-Z", big_in.items, &out, &err_out);
    try std.testing.expect(!r2.isErr());
    try std.testing.expectEqual(@as(usize, 6000), out.items.len);
    try std.testing.expectEqual(@as(u8, 'A'), out.items[0]);
    try std.testing.expectEqual(@as(u8, 'A'), out.items[5999]);
}

test "BashRuntime elif, here-strings, for without in, printf, eval, command/type, cat file, and test -e/-f/-d/-s" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const StatVfs = struct {
        arena: *arena_mod.PalArena,
        fn readFile(ctx: ?*anyopaque, path: []const u8, out_buf: *arena_mod.PalVec(u8)) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "/data.txt")) return out_buf.appendSlice(self.arena, "file-body\n");
            return false;
        }
        fn statFile(_: ?*anyopaque, path: []const u8) StatFileResult {
            if (std.mem.eql(u8, path, "/data.txt")) return .{ .exists = true, .is_dir = false, .size = 10 };
            if (std.mem.eql(u8, path, "/mydir")) return .{ .exists = true, .is_dir = true, .size = 0 };
            return .{};
        }
    };
    var vfs: StatVfs = .{ .arena = &arena };

    var rt = BashRuntime.init(&arena, "/work").?;
    defer rt.deinit();
    rt.vfs_ctx = &vfs;
    rt.read_file_fn = StatVfs.readFile;
    rt.stat_file_fn = StatVfs.statFile;
    try std.testing.expect(rt.env.setPosArgs(&arena, &.{ "one", "two" }));

    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var err_out: arena_mod.PalVec(u8) = .{};
    defer err_out.deinit(&arena);

    const script =
        \\X=2
        \\if [ "$X" -eq 1 ]; then
        \\  echo one
        \\elif [ "$X" -eq 2 ]; then
        \\  echo two
        \\else
        \\  echo other
        \\fi
        \\cat <<< "hi-$X"
        \\for a; do printf "[%s]" "$a"; done
        \\printf "\nhex=%x dec=%d\n" 255 -7
        \\eval "echo eval-ok"
        \\command -v printf
        \\if [ -f /data.txt ] && [ -d /mydir ] && [ -s /data.txt ]; then cat /data.txt; fi
    ;
    const r = rt.evalScript(script, &.{}, &out, &err_out);
    try std.testing.expect(!r.isErr());
    try std.testing.expectEqual(@as(i32, 0), r.ok);
    try std.testing.expectEqualStrings(
        "two\nhi-2\n[one][two]\nhex=ff dec=-7\neval-ok\nprintf\nfile-body\n",
        out.items,
    );
}

test "BashSession freeze() and thaw() resumes suspended for-loop and function in a brand-new arena" {
    const FreezeHost = struct {
        out: *arena_mod.PalVec(u8),
        arena: *arena_mod.PalArena,
        ext_calls: u32 = 0,

        fn onExec(ctx: ?*anyopaque, _: []const []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ext_calls += 1;
            return true;
        }
        fn onFlush(ctx: ?*anyopaque, out_bytes: []const u8, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (out_bytes.len > 0) _ = self.out.appendSlice(self.arena, out_bytes);
        }
    };

    var snap_copy: [64 * 1024]u8 = undefined;
    var snap_len: usize = 0;
    var combined_out: [128]u8 = undefined;
    var combined_len: usize = 0;

    // 1. Start script, suspend on external `ext` inside function inside `for` loop, freeze & destroy!
    {
        var arena1 = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
        defer arena1.deinit();
        var rt1 = BashRuntime.init(&arena1, "/work").?;
        defer rt1.deinit();
        var out1: arena_mod.PalVec(u8) = .{};
        defer out1.deinit(&arena1);
        var host1: FreezeHost = .{ .out = &out1, .arena = &arena1 };
        var sess1 = BashSession.init(&arena1, &rt1, .{
            .ctx = &host1,
            .start_exec_fn = FreezeHost.onExec,
            .flush_output_fn = FreezeHost.onFlush,
        });
        defer sess1.deinit();

        const script =
            \\step_fn() { echo "pre:$1"; /bin/ext; echo "post:$1=$?"; }
            \\for k in A B; do step_fn "$k"; done
        ;
        try std.testing.expect(sess1.beginScript(script));
        try std.testing.expectEqual(scheduler.SchedulerStatus.quiescent_parked, sess1.step(64));
        try std.testing.expectEqual(@as(u32, 1), host1.ext_calls);
        @memcpy(combined_out[0..out1.items.len], out1.items);
        combined_len = out1.items.len;

        var snap: arena_mod.PalVec(u8) = .{};
        defer snap.deinit(&arena1);
        try std.testing.expect(sess1.freeze(&snap));
        try std.testing.expect(snap.items.len <= snap_copy.len);
        @memcpy(snap_copy[0..snap.items.len], snap.items);
        snap_len = snap.items.len;
    }

    // 2. Thaw into brand-new arena/runtime/session, resume ext(7), run to second ext(0), finish!
    {
        var arena2 = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
        defer arena2.deinit();
        var rt2 = BashRuntime.init(&arena2, "/").?;
        defer rt2.deinit();
        var out2: arena_mod.PalVec(u8) = .{};
        defer out2.deinit(&arena2);
        var host2: FreezeHost = .{ .out = &out2, .arena = &arena2 };
        var sess2 = BashSession.init(&arena2, &rt2, .{
            .ctx = &host2,
            .start_exec_fn = FreezeHost.onExec,
            .flush_output_fn = FreezeHost.onFlush,
        });
        defer sess2.deinit();

        try std.testing.expect(sess2.thaw(snap_copy[0..snap_len]));
        sess2.resumeExternal(7);
        try std.testing.expectEqual(scheduler.SchedulerStatus.quiescent_parked, sess2.step(64));
        try std.testing.expectEqual(@as(u32, 1), host2.ext_calls);
        sess2.resumeExternal(0);
        try std.testing.expectEqual(scheduler.SchedulerStatus.all_done, sess2.step(64));

        @memcpy(combined_out[combined_len .. combined_len + out2.items.len], out2.items);
        combined_len += out2.items.len;
    }

    try std.testing.expectEqualStrings(
        "pre:A\npost:A=7\npre:B\npost:B=0\n",
        combined_out[0..combined_len],
    );
}

test "BashSession generic Overlapped builtin suspends via parkOnOverlapped in pipeline, $(), and case $()" {
    const OvBashHost = struct {
        out: *arena_mod.PalVec(u8),
        arena: *arena_mod.PalArena,
        pending_ov: ?*pal_abi.Overlapped = null,
        pending_buf: ?[*]u8 = null,
        pending_payload: []const u8 = &.{},

        fn onOvBuiltin(
            ctx: ?*anyopaque,
            argv: []const []const u8,
            _: []const u8,
            ov: *pal_abi.Overlapped,
            out_buf: [*]u8,
            _: usize,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (argv.len == 0 or !std.mem.eql(u8, argv[0], "rust_op")) return false;
            self.pending_ov = ov;
            self.pending_buf = out_buf;
            self.pending_payload = if (argv.len >= 2) argv[1] else "ok";
            return true;
        }

        fn completePending(self: *@This()) void {
            if (self.pending_ov) |ov| {
                const n = self.pending_payload.len;
                if (n > 0) @memcpy(self.pending_buf.?[0..n], self.pending_payload);
                ov.@"error" = 0;
                ov.result_ext = n;
                @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
                self.pending_ov = null;
                self.pending_buf = null;
            }
        }

        fn onFlush(ctx: ?*anyopaque, out_bytes: []const u8, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (out_bytes.len > 0) _ = self.out.appendSlice(self.arena, out_bytes);
        }
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var rt = BashRuntime.init(&arena, "/").?;
    defer rt.deinit();
    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    var host: OvBashHost = .{ .out = &out, .arena = &arena };
    var sess = BashSession.init(&arena, &rt, .{
        .ctx = &host,
        .start_overlapped_builtin_fn = OvBashHost.onOvBuiltin,
        .flush_output_fn = OvBashHost.onFlush,
    });
    defer sess.deinit();

    const script =
        \\rust_op hello | tr a-z A-Z
        \\echo ""
        \\V=$(rust_op world)
        \\echo "v=$V"
        \\case $(rust_op matchme) in
        \\  match*) echo "case-ok" ;;
        \\  *) echo "case-bad" ;;
        \\esac
    ;
    try std.testing.expect(sess.beginScript(script));
    var ticks: u32 = 0;
    while (sess.hasActiveWork() and ticks < 32) : (ticks += 1) {
        const st = sess.step(64);
        if (st == .quiescent_parked) host.completePending();
    }
    try std.testing.expect(!sess.hasActiveWork());
    try std.testing.expectEqual(@as(i32, 0), sess.last_exit_code);
    try std.testing.expectEqualStrings("HELLO\nv=world\ncase-ok\n", out.items);
}

test "BashSession inline Overlapped builtin reuses a single pinned OvBuiltinSlot across 1000 calls" {
    const FastOvBash = struct {
        count: u32 = 0,
        fn onOvBuiltin(
            ctx: ?*anyopaque,
            argv: []const []const u8,
            _: []const u8,
            ov: *pal_abi.Overlapped,
            _: [*]u8,
            _: usize,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (argv.len == 0 or !std.mem.eql(u8, argv[0], "fast_op")) return false;
            self.count += 1;
            ov.@"error" = 0;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
            return true;
        }
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var rt = BashRuntime.init(&arena, "/").?;
    defer rt.deinit();
    var host: FastOvBash = .{};
    var sess = BashSession.init(&arena, &rt, .{
        .ctx = &host,
        .start_overlapped_builtin_fn = FastOvBash.onOvBuiltin,
    });
    defer sess.deinit();

    const script =
        \\i=0
        \\while [ "$i" -lt 1000 ]; do
        \\  fast_op
        \\  i=$((i + 1))
        \\done
        \\[ "$i" -eq 1000 ]
    ;
    try std.testing.expect(sess.beginScript(script));
    var ticks: u32 = 0;
    while (sess.hasActiveWork() and ticks < 200) : (ticks += 1) {
        _ = sess.step(1000);
    }
    try std.testing.expect(!sess.hasActiveWork());
    try std.testing.expectEqual(@as(i32, 0), sess.last_exit_code);
    try std.testing.expectEqual(@as(u32, 1000), host.count);
    try std.testing.expectEqual(@as(u32, 1), sess.ov_slot_allocs);
}

test "BashSession while loop returns POSIX exit status" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var rt = BashRuntime.init(&arena, "/").?;
    defer rt.deinit();
    var sess = BashSession.init(&arena, &rt, .{});
    defer sess.deinit();

    // 1. Condition immediately false -> exit status 0
    try std.testing.expect(sess.beginScript("while false; do echo nope; done"));
    while (sess.hasActiveWork()) _ = sess.step(100);
    try std.testing.expectEqual(@as(i32, 0), sess.last_exit_code);

    // 2. Body runs and ends with 0 -> exit status 0 (not condition's 1)
    try std.testing.expect(sess.beginScript("i=0; while [ $i -lt 3 ]; do i=$((i + 1)); done"));
    while (sess.hasActiveWork()) _ = sess.step(100);
    try std.testing.expectEqual(@as(i32, 0), sess.last_exit_code);

    // 3. Body's last command fails -> exit status is last body command's status (1)
    try std.testing.expect(sess.beginScript("i=0; while [ $i -lt 1 ]; do i=1; false; done"));
    while (sess.hasActiveWork()) _ = sess.step(100);
    try std.testing.expectEqual(@as(i32, 1), sess.last_exit_code);
}

test "BashSession printf octal and hex escapes for OSC-777 sentinel" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var rt = BashRuntime.init(&arena, "/tmp").?;
    defer rt.deinit();
    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);
    const Flush = struct {
        fn onFlush(ctx: ?*anyopaque, o: []const u8, _: []const u8) void {
            const p: *struct { a: *arena_mod.PalArena, b: *arena_mod.PalVec(u8) } = @ptrCast(@alignCast(ctx.?));
            _ = p.b.appendSlice(p.a, o);
        }
    };
    var fctx = .{ .a = &arena, .b = &out };
    var sess = BashSession.init(&arena, &rt, .{
        .ctx = &fctx,
        .flush_output_fn = Flush.onFlush,
    });
    defer sess.deinit();

    const script =
        \\printf '\033]777;kabibi;done;1;%d;%s\007\n' 0 /tmp
        \\printf '\e\x1b\x07\0'
    ;
    try std.testing.expect(sess.beginScript(script));
    while (sess.hasActiveWork()) _ = sess.step(100);
    try std.testing.expectEqual(@as(i32, 0), sess.last_exit_code);
    try std.testing.expectEqualStrings("\x1b]777;kabibi;done;1;0;/tmp\x07\n\x1b\x1b\x07\x00", out.items);
}
