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
    external_sched: ?*scheduler.FiberScheduler = null,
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
    fn execPipeline(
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
                const val = expand_mod.evalArith(&self.env, cmd.arith_expr);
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

        // Pure variable assignments (`A=1 B=2`)
        if (sc.words.items.len == 0) {
            for (sc.assigns.items) |a| {
                const val = expand_mod.expandWord(&ectx, a.val) orelse return 1;
                defer self.arena.freeSlice(val);
                if (!self.env.setVar(self.arena, a.name, val, false)) return 1;
            }
            return self.env.last_status;
        }

        // Expand argv
        var argv: arena_mod.PalVec([]const u8) = .{};
        defer {
            for (argv.items) |a| self.arena.freeSlice(@constCast(a));
            argv.deinit(self.arena);
        }
        for (sc.words.items) |w| {
            const exp = expand_mod.expandWord(&ectx, w) orelse return 1;
            if (!argv.append(self.arena, exp)) {
                self.arena.freeSlice(exp);
                return 1;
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
            for (cmd_args) |arg| self.env.unsetVar(self.arena, arg);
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
            for (cmd_args) |arg| {
                if (std.mem.eql(u8, arg, "-e")) self.env.errexit = true else if (std.mem.eql(u8, arg, "+e")) self.env.errexit = false else if (std.mem.eql(u8, arg, "-u")) self.env.nounset = true else if (std.mem.eql(u8, arg, "+u")) self.env.nounset = false;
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
            return builtinTest(args_clean, is_double);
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
            _ = stdout_buf.appendSlice(self.arena, stdin_bytes);
            return 0;
        }
        if (std.mem.eql(u8, cmd_name, "tr")) {
            return builtinTr(self.arena, cmd_args, stdin_bytes, stdout_buf);
        }

        // User-defined shell function dispatch (with saved/restored positional params)
        if (self.env.getFunc(cmd_name)) |func_body_ref| {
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
};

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

fn builtinTest(args: []const []const u8, glob_eq: bool) i32 {
    if (args.len == 0) return 1;
    if (args.len == 1) return if (args[0].len > 0) 0 else 1;
    if (args.len == 2) {
        if (std.mem.eql(u8, args[0], "-z")) return if (args[1].len == 0) 0 else 1;
        if (std.mem.eql(u8, args[0], "-n")) return if (args[1].len > 0) 0 else 1;
        if (std.mem.eql(u8, args[0], "!")) return if (args[1].len == 0) 0 else 1;
    }
    if (args.len == 3) {
        const a = args[0];
        const op = args[1];
        const b = args[2];
        if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) {
            return if (if (glob_eq) globMatch(b, a) else std.mem.eql(u8, a, b)) 0 else 1;
        }
        if (std.mem.eql(u8, op, "!=")) {
            return if (if (glob_eq) !globMatch(b, a) else !std.mem.eql(u8, a, b)) 0 else 1;
        }
        const ai = std.fmt.parseInt(i64, a, 10) catch return 2;
        const bi = std.fmt.parseInt(i64, b, 10) catch return 2;
        if (std.mem.eql(u8, op, "-eq")) return if (ai == bi) 0 else 1;
        if (std.mem.eql(u8, op, "-ne")) return if (ai != bi) 0 else 1;
        if (std.mem.eql(u8, op, "-lt")) return if (ai < bi) 0 else 1;
        if (std.mem.eql(u8, op, "-le")) return if (ai <= bi) 0 else 1;
        if (std.mem.eql(u8, op, "-gt")) return if (ai > bi) 0 else 1;
        if (std.mem.eql(u8, op, "-ge")) return if (ai >= bi) 0 else 1;
    }
    return 1;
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
