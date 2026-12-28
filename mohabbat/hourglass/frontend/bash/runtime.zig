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

pub const BashRuntime = struct {
    arena: *arena_mod.PalArena,
    env: env_mod.ShellEnv,
    io_tbl: virtual_io.VirtualIoTable = .{},
    exec_ctx: ?*anyopaque = null,
    exec_fn: ?ExecExternalFn = null,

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
                if (c.rt.env.exited or c.rt.env.returning) {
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

                const status = c.rt.execPipeline(&entry.pipeline, c.stdin_bytes, c.stdout_buf, c.stderr_buf);
                c.rt.env.last_status = status;
                if (entry.op == .and_if and status != 0) c.skip_next = true;
                if (entry.op == .or_if and status == 0) c.skip_next = true;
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

        var sched: scheduler.FiberScheduler = .{};
        defer sched.deinit(self.arena);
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
            exit_status: i32 = 0,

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
                        _ = s.accum_in.appendSlice(s.rt.arena, s.chunk[0..got]);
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
                    _ = s.accum_in.appendSlice(s.rt.arena, s.chunk[0..got]);
                    out_val.* = 1;
                    return .completed;
                }
                // host_id 3: run stage command in subshell env and write output to downstream VirtualPipe
                if (host_id == 3) {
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
                    };
                    const st = sub_rt.execCommand(s.cmd, stage_in, &stage_out, s.stderr_buf);
                    sub_rt.io_tbl.deinit(s.rt.arena);
                    sub_env = sub_rt.env; // ensure deinit frees updated env
                    s.exit_status = st;

                    if (s.out_h != 0) {
                        var wov: pal_abi.Overlapped = .{};
                        _ = s.rt.io_tbl.write(s.rt.arena, &wov, s.out_h, stage_out.items);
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
            states[k] = .{
                .rt = self,
                .cmd = pipe.cmds.items[k],
                .stage_idx = k,
                .total_stages = n,
                .in_h = if (k > 0) pipe_reads[k - 1] else 0,
                .out_h = if (k + 1 < n) pipe_writes[k] else 0,
                .initial_stdin = stdin_bytes,
                .final_stdout = stdout_buf,
                .stderr_buf = stderr_buf,
                .sched = &sched,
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
                }
                return last;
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

        // Check `2>&1` redirection
        var eff_stderr = stderr_buf;
        for (sc.redirs.items) |r| {
            if (r.kind == .err_to_out) eff_stderr = stdout_buf;
        }

        const cmd_name = argv.items[0];
        const cmd_args = argv.items[1..];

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
        if (std.mem.eql(u8, cmd_name, "test") or std.mem.eql(u8, cmd_name, "[")) {
            const args_clean = if (std.mem.eql(u8, cmd_name, "[") and cmd_args.len > 0 and std.mem.eql(u8, cmd_args[cmd_args.len - 1], "]"))
                cmd_args[0 .. cmd_args.len - 1]
            else
                cmd_args;
            return builtinTest(args_clean);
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

        // External command hook (routes to WASM / ARM64 ELF / native PAL / Kabibi builtins)
        if (self.exec_fn) |ef| {
            return ef(self.exec_ctx, argv.items, stdin_bytes, stdout_buf, eff_stderr);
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

fn builtinTest(args: []const []const u8) i32 {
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
        if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return if (std.mem.eql(u8, a, b)) 0 else 1;
        if (std.mem.eql(u8, op, "!=")) return if (!std.mem.eql(u8, a, b)) 0 else 1;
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
