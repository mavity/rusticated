//! Zero-relocation, mutex-free multi-fiber cooperative scheduler for the
//! Hourglass runtime (`scheduler.zig`).
//!
//! Multiplexes runnable and parked SRK `Fiber`s across:
//! - Cooperative `safepoint_poll` budget slices (round-robin rotation)
//! - Asynchronous `PalAbiTable` / `VirtualPipe` `Overlapped` completions
//! - Sibling fiber joins (e.g., Bash pipelines, `$(...)`, background jobs)
//!
//! When all active fibers are parked on pending `Overlapped` operations,
//! `step()` returns `.quiescent_parked` so byte-offset 0 unwinds cleanly to
//! the host PAL demultiplexer.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../srk/func.zig");
const frame_mod = @import("../interp/frame.zig");
const despatch = @import("../interp/despatch.zig");

pub const FiberId = u32;

pub const WaitKind = enum(u8) {
    none = 0,
    overlapped = 1,
    fiber_join = 2,
    yield_slice = 3,
};

pub const SchedulerStatus = enum(u8) {
    all_done = 0,
    quiescent_parked = 1,
    has_runnable = 2,
    trapped = 3,
};

pub const OverlappedResultFn = *const fn (*const pal_abi.Overlapped) u64;

fn defaultOverlappedResult(ov: *const pal_abi.Overlapped) u64 {
    return ov.result_ext;
}

pub const ScheduledFiber = struct {
    id: FiberId = 0,
    active: bool = false,
    fiber: frame_mod.Fiber = .{},
    env: despatch.InterpEnv,
    wait_kind: WaitKind = .none,
    wait_ov: ?*const pal_abi.Overlapped = null,
    ov_result_fn: OverlappedResultFn = defaultOverlappedResult,
    wait_target_fiber: FiberId = 0,
    step_budget: i64 = 4096,
    exit_value: u64 = 0,
};

pub const FiberScheduler = struct {
    fibers: arena_mod.PalVec(ScheduledFiber) = .{},
    rr_cursor: usize = 0,
    ticks: u64 = 0,

    pub fn deinit(self: *FiberScheduler, arena: *arena_mod.PalArena) void {
        for (self.fibers.items) |*sf| {
            sf.fiber.deinit(arena);
        }
        self.fibers.deinit(arena);
        self.rr_cursor = 0;
    }

    pub fn spawn(
        self: *FiberScheduler,
        arena: *arena_mod.PalArena,
        func: *const func_mod.SrkFunc,
        args: []const u64,
        env: despatch.InterpEnv,
        step_budget: i64,
    ) ?FiberId {
        const id: FiberId = @intCast(self.fibers.items.len);
        if (!self.fibers.append(arena, .{
            .id = id,
            .active = true,
            .fiber = .{ .budget_remaining = step_budget },
            .env = env,
            .step_budget = step_budget,
        })) return null;
        const sf = &self.fibers.items[id];
        if (sf.fiber.pushFrame(arena, func, args, 0, false) != .none) {
            sf.active = false;
            return null;
        }
        return id;
    }

    pub fn get(self: *FiberScheduler, id: FiberId) ?*ScheduledFiber {
        if (id >= self.fibers.items.len) return null;
        return &self.fibers.items[id];
    }

    pub fn parkOnOverlapped(
        self: *FiberScheduler,
        id: FiberId,
        ov: *const pal_abi.Overlapped,
        result_fn: ?OverlappedResultFn,
    ) void {
        const sf = self.get(id) orelse return;
        sf.wait_kind = .overlapped;
        sf.wait_ov = ov;
        sf.ov_result_fn = result_fn orelse defaultOverlappedResult;
        sf.fiber.state = .suspended;
    }

    pub fn parkOnFiber(self: *FiberScheduler, id: FiberId, target: FiberId) void {
        const sf = self.get(id) orelse return;
        sf.wait_kind = .fiber_join;
        sf.wait_target_fiber = target;
        sf.fiber.state = .suspended;
    }

    /// Scans all parked fibers and wakes any whose `Overlapped` completed or
    /// whose joined sibling fiber finished. Returns the number of fibers woken.
    pub fn pollParked(self: *FiberScheduler) usize {
        var woken: usize = 0;
        for (self.fibers.items) |*sf| {
            if (!sf.active or sf.fiber.state != .suspended) continue;
            switch (sf.wait_kind) {
                .overlapped => {
                    if (sf.wait_ov) |ov| {
                        if ((@atomicLoad(u32, &ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                            const res = sf.ov_result_fn(ov);
                            sf.wait_kind = .none;
                            sf.wait_ov = null;
                            _ = sf.fiber.resumeWithHostResult(res);
                            woken += 1;
                        }
                    }
                },
                .fiber_join => {
                    if (sf.wait_target_fiber < self.fibers.items.len) {
                        const tgt = &self.fibers.items[sf.wait_target_fiber];
                        if (tgt.fiber.state == .completed or tgt.fiber.state == .trapped) {
                            const res = tgt.exit_value;
                            sf.wait_kind = .none;
                            sf.wait_target_fiber = 0;
                            _ = sf.fiber.resumeWithHostResult(res);
                            woken += 1;
                        }
                    }
                },
                .yield_slice => {
                    sf.wait_kind = .none;
                    sf.fiber.state = .ready;
                    woken += 1;
                },
                .none => {},
            }
        }
        return woken;
    }

    /// Advances runnable fibers round-robin for up to `max_turns` quanta.
    pub fn step(self: *FiberScheduler, max_turns: usize) SchedulerStatus {
        var turns: usize = 0;
        while (turns < max_turns) : (turns += 1) {
            _ = self.pollParked();

            const n = self.fibers.items.len;
            if (n == 0) return .all_done;

            var ran_any = false;
            var has_active = false;
            var has_trapped = false;

            var scanned: usize = 0;
            while (scanned < n) : (scanned += 1) {
                const idx = (self.rr_cursor + scanned) % n;
                const sf = &self.fibers.items[idx];
                if (!sf.active) continue;
                has_active = true;
                if (sf.fiber.state == .ready) {
                    sf.fiber.budget_remaining = sf.step_budget;
                    const st = despatch.runFiber(&sf.env, &sf.fiber);
                    self.ticks += 1;
                    self.rr_cursor = (idx + 1) % n;
                    ran_any = true;
                    switch (st) {
                        .completed => {
                            sf.exit_value = sf.fiber.return_value;
                            sf.active = false;
                        },
                        .trapped => {
                            sf.exit_value = @intFromEnum(sf.fiber.last_error);
                            sf.active = false;
                            has_trapped = true;
                        },
                        .suspended => {
                            // If suspended due to safepoint_poll budget exhaustion with no
                            // explicit Overlapped/join wait, re-mark as yield_slice so
                            // sibling fibers get a turn before this fiber resumes.
                            if (sf.wait_kind == .none and sf.fiber.budget_remaining <= 0) {
                                sf.wait_kind = .yield_slice;
                            }
                        },
                        .ready => {},
                    }
                    break;
                }
            }

            if (has_trapped) return .trapped;
            if (!has_active) return .all_done;
            if (!ran_any) {
                // Re-check parked fibers once in case a fiber woke another right before parking.
                if (self.pollParked() == 0) {
                    var still_active = false;
                    for (self.fibers.items) |sf| {
                        if (sf.active) {
                            still_active = true;
                            break;
                        }
                    }
                    return if (still_active) .quiescent_parked else .all_done;
                }
            }
        }
        return .has_runnable;
    }
};

test "FiberScheduler multiplexes producer and consumer fibers asynchronously over VirtualPipe" {
    const virtual_io = @import("virtual_io.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var io_tbl: virtual_io.VirtualIoTable = .{};
    defer io_tbl.deinit(&arena);
    const pipe_ends = io_tbl.createPipe(&arena).?;

    // Host ops: 1 = async pipe read (returns byte count), 2 = async pipe write + close writer
    const PipeCtx = struct {
        arena: *arena_mod.PalArena,
        io_tbl: *virtual_io.VirtualIoTable,
        sched: *FiberScheduler,
        read_h: u64,
        write_h: u64,
        read_ov: pal_abi.Overlapped = .{},
        write_ov: pal_abi.Overlapped = .{},
        read_buf: [32]u8 = @splat(0),
        consumer_id: FiberId = 0,
        producer_id: FiberId = 1,

        fn onHost(ctx_ptr: ?*anyopaque, host_id: u16, _: []const u64, out_val: *u64) despatch.HostCallOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            if (host_id == 1) {
                self.read_ov = .{};
                _ = self.io_tbl.read(self.arena, &self.read_ov, self.read_h, &self.read_buf);
                if ((@atomicLoad(u32, &self.read_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                    out_val.* = self.read_ov.result_ext;
                    return .completed;
                }
                self.sched.parkOnOverlapped(self.consumer_id, &self.read_ov, null);
                return .suspend_fiber;
            }
            if (host_id == 2) {
                self.write_ov = .{};
                _ = self.io_tbl.write(self.arena, &self.write_ov, self.write_h, "hello-fiber");
                _ = self.io_tbl.close(self.arena, self.write_h);
                out_val.* = self.write_ov.result_ext;
                return .completed;
            }
            return .trap;
        }
    };

    var sched: FiberScheduler = .{};
    defer sched.deinit(&arena);

    var pctx: PipeCtx = .{
        .arena = &arena,
        .io_tbl = &io_tbl,
        .sched = &sched,
        .read_h = pipe_ends.read_h,
        .write_h = pipe_ends.write_h,
    };

    // Consumer fiber: calls host(1) -> suspends on empty VirtualPipe -> wakes when producer writes -> returns bytes read (11).
    var f_cons: func_mod.SrkFunc = .{ .id = 0, .result_type = .i32 };
    defer f_cons.deinit(&arena);
    const cb0 = f_cons.createBlock(&arena).?;
    const n_read = f_cons.emitCallHost(&arena, cb0, 1, .i32, &.{}).?;
    _ = f_cons.emitRet(&arena, cb0, n_read).?;

    // Producer fiber: calls host(2) -> writes "hello-fiber" (11 bytes) and wakes consumer's Overlapped!
    var f_prod: func_mod.SrkFunc = .{ .id = 1, .result_type = .i32 };
    defer f_prod.deinit(&arena);
    const pb0 = f_prod.createBlock(&arena).?;
    const n_written = f_prod.emitCallHost(&arena, pb0, 2, .i32, &.{}).?;
    _ = f_prod.emitRet(&arena, pb0, n_written).?;

    const shared_env: despatch.InterpEnv = .{
        .arena = &arena,
        .host = .{ .ctx = &pctx, .call_fn = PipeCtx.onHost },
    };

    pctx.consumer_id = sched.spawn(&arena, &f_cons, &.{}, shared_env, 1024).?;
    pctx.producer_id = sched.spawn(&arena, &f_prod, &.{}, shared_env, 1024).?;

    try std.testing.expectEqual(SchedulerStatus.all_done, sched.step(64));
    try std.testing.expectEqual(@as(u64, 11), sched.get(pctx.consumer_id).?.exit_value);
    try std.testing.expectEqualStrings("hello-fiber", pctx.read_buf[0..11]);
}
