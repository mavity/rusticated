const std = @import("std");
const win = @import("win_ffi.zig");

pub const DEFAULT_T_READY_NS: u64 = 50_000; // 50 us initial estimate
pub const DEFAULT_T_IDLE_NS: u64 = 5_000_000_000; // 5 s linear retirement step
pub const INITIAL_POOL_SLOTS: usize = 64;
pub const MAX_POOL_WORKERS: usize = std.math.maxInt(usize);
pub const INITIAL_QUEUE_CAP: usize = 256;

/// Implements the Spec §7 / 10.9 Thread-Spawn Pacing Law and Linear Time-Based Retirement.
pub const PacedScalingPolicy = struct {
    active_workers: usize = 0,
    busy_workers: usize = 0,
    queued_items: usize = 0,
    spawning: bool = false,
    t_ready_ns: u64 = DEFAULT_T_READY_NS,
    t_idle_ns: u64 = DEFAULT_T_IDLE_NS,
    last_spawn_ns: u64 = 0,
    last_retire_ns: u64 = 0,
    min_workers: usize = 0,
    max_workers: usize = MAX_POOL_WORKERS,

    pub fn shouldSpawn(self: *const PacedScalingPolicy, now_ns: u64) bool {
        if (self.queued_items == 0 or self.spawning or self.active_workers >= self.max_workers) {
            return false;
        }
        if (self.active_workers == 0) {
            return true;
        }
        if (self.busy_workers < self.active_workers) {
            return false;
        }
        const elapsed: u64 = if (now_ns >= self.last_spawn_ns) now_ns - self.last_spawn_ns else 0;
        const required_dt: u64 = (self.t_ready_ns * @as(u64, @intCast(self.busy_workers))) / @as(u64, @intCast(self.queued_items));
        return elapsed >= required_dt;
    }

    pub fn onSpawnStarted(self: *PacedScalingPolicy, now_ns: u64) void {
        self.spawning = true;
        self.last_spawn_ns = now_ns;
    }

    pub fn onWorkerReady(self: *PacedScalingPolicy, now_ns: u64) void {
        self.spawning = false;
        self.active_workers += 1;
        const raw_measured: u64 = if (now_ns >= self.last_spawn_ns) now_ns - self.last_spawn_ns else 0;
        const measured = @max(@as(u64, 1_000), @min(raw_measured, @as(u64, 10_000_000)));
        self.t_ready_ns = (self.t_ready_ns * 3 + measured) / 4;
    }

    pub fn onSpawnFailed(self: *PacedScalingPolicy) void {
        self.spawning = false;
    }

    pub fn tryRetire(self: *PacedScalingPolicy, now_ns: u64) bool {
        if (self.queued_items > 0 or self.active_workers <= self.min_workers) {
            return false;
        }
        const elapsed: u64 = if (now_ns >= self.last_retire_ns) now_ns - self.last_retire_ns else 0;
        if (elapsed < self.t_idle_ns) {
            return false;
        }
        self.active_workers -= 1;
        self.last_retire_ns = now_ns;
        return true;
    }
};

pub const WorkerSlot = struct {
    used: bool = false,
    thread_h: win.HANDLE = null,
    pool_ptr: usize = 0,
    slot_idx: u16 = 0,
    next: ?*WorkerSlot = null,
};

pub const ExecWorkFn = *const fn (*anyopaque, usize) void;
pub const PostDoneFn = *const fn (*anyopaque, usize) void;

pub const WinWorkerPool = struct {
    policy: PacedScalingPolicy = .{},
    srw_lock: usize = 0,
    semaphore: win.HANDLE = null,
    stopping: u32 = 0,
    ctx: ?*anyopaque = null,
    exec_fn: ?ExecWorkFn = null,
    post_fn: ?PostDoneFn = null,
    p_acquire_srw: ?*const fn (*usize) callconv(win.win_cc) void = null,
    p_release_srw: ?*const fn (*usize) callconv(win.win_cc) void = null,
    p_release_sem: ?*const fn (win.HANDLE, i32, ?*i32) callconv(win.win_cc) i32 = null,
    p_wait_single: ?*const fn (win.HANDLE, u32) callconv(win.win_cc) u32 = null,
    p_create_thread: ?*const fn (?*anyopaque, usize, *const fn (?*anyopaque) callconv(win.win_cc) u32, ?*anyopaque, u32, ?*u32) callconv(win.win_cc) win.HANDLE = null,
    p_close_handle: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_get_tick_count64: ?*const fn () callconv(win.win_cc) u64 = null,
    p_qpc: ?*const fn (*i64) callconv(win.win_cc) i32 = null,
    qpc_freq: u64 = 0,
    pal_heap: win.HANDLE = null,
    p_heap_alloc: ?*const fn (win.HANDLE, u32, usize) callconv(win.win_cc) ?[*]u8 = null,
    p_heap_free: ?*const fn (win.HANDLE, u32, ?*anyopaque) callconv(win.win_cc) i32 = null,
    p_virtual_alloc: ?*const fn (?*anyopaque, usize, u32, u32) callconv(win.win_cc) ?[*]u8 = null,
    p_virtual_free: ?*const fn (?*anyopaque, usize, u32) callconv(win.win_cc) i32 = null,
    initial_queue: [INITIAL_QUEUE_CAP]usize = @splat(0),
    dyn_queue: ?[*]usize = null,
    q_cap: usize = INITIAL_QUEUE_CAP,
    q_head: usize = 0,
    q_tail: usize = 0,
    slots: [INITIAL_POOL_SLOTS]WorkerSlot = @splat(.{}),
    extra_slots_head: ?*WorkerSlot = null,
    next_slot_idx: u16 = INITIAL_POOL_SLOTS,

    fn queueSlice(self: *WinWorkerPool) [*]usize {
        return self.dyn_queue orelse &self.initial_queue;
    }

    fn growQueue(self: *WinWorkerPool) bool {
        const new_cap = self.q_cap * 2;
        const bytes = new_cap * @sizeOf(usize);
        const raw: ?[*]u8 = if (self.pal_heap != null and self.p_heap_alloc != null)
            self.p_heap_alloc.?(self.pal_heap, 0, bytes)
        else if (self.p_virtual_alloc) |va|
            va(null, bytes, 0x3000, 0x04)
        else
            null;
        const mem_raw = raw orelse return false;
        const new_q: [*]usize = @ptrCast(@alignCast(mem_raw));
        const old_q = self.queueSlice();
        for (0..self.policy.queued_items) |i| {
            new_q[i] = old_q[(self.q_head + i) % self.q_cap];
        }
        if (self.dyn_queue) |dq| {
            if (self.pal_heap != null and self.p_heap_free != null) {
                _ = self.p_heap_free.?(self.pal_heap, 0, @ptrCast(dq));
            } else if (self.p_virtual_free) |vf| {
                _ = vf(@ptrCast(dq), 0, 0x8000);
            }
        }
        self.dyn_queue = new_q;
        self.q_cap = new_cap;
        self.q_head = 0;
        self.q_tail = self.policy.queued_items;
        return true;
    }

    pub fn nowNs(self: *const WinWorkerPool) u64 {
        if (self.p_qpc) |qpc| {
            if (self.qpc_freq > 0) {
                var counter: i64 = 0;
                if (qpc(&counter) != 0 and counter >= 0) {
                    const c: u64 = @intCast(counter);
                    const freq = self.qpc_freq;
                    const secs = c / freq;
                    const rem = c % freq;
                    const rem_ns = if (freq <= 18_000_000_000)
                        (rem * 1_000_000_000) / freq
                    else
                        (rem / (freq / 1_000_000_000));
                    return secs *% 1_000_000_000 +% rem_ns;
                }
            }
        }
        if (self.p_get_tick_count64) |gtc| return gtc() * 1_000_000;
        return 0;
    }

    fn allocExtraSlotLocked(self: *WinWorkerPool) ?*WorkerSlot {
        const bytes = @sizeOf(WorkerSlot);
        const raw: ?[*]u8 = if (self.pal_heap != null and self.p_heap_alloc != null)
            self.p_heap_alloc.?(self.pal_heap, 0, bytes)
        else if (self.p_virtual_alloc) |va|
            va(null, bytes, 0x3000, 0x04)
        else
            null;
        const mem_raw = raw orelse return null;
        const slot: *WorkerSlot = @ptrCast(@alignCast(mem_raw));
        slot.* = .{
            .slot_idx = self.next_slot_idx,
            .next = self.extra_slots_head,
        };
        self.next_slot_idx +%= 1;
        self.extra_slots_head = slot;
        return slot;
    }

    pub fn submit(self: *WinWorkerPool, op_ptr: usize) bool {
        const acq = self.p_acquire_srw orelse return false;
        const rel = self.p_release_srw orelse return false;
        const rsem = self.p_release_sem orelse return false;
        acq(&self.srw_lock);
        if (self.policy.queued_items >= self.q_cap) {
            if (!self.growQueue()) {
                rel(&self.srw_lock);
                return false;
            }
        }
        const q = self.queueSlice();
        q[self.q_tail] = op_ptr;
        self.q_tail = (self.q_tail + 1) % self.q_cap;
        self.policy.queued_items += 1;

        const now = self.nowNs();
        const do_spawn = self.policy.shouldSpawn(now);
        if (do_spawn) {
            self.policy.onSpawnStarted(now);
        }
        rel(&self.srw_lock);

        _ = rsem(self.semaphore, 1, null);

        if (do_spawn) {
            self.spawnOneWorker();
        }
        return true;
    }

    fn spawnOneWorker(self: *WinWorkerPool) void {
        const acq = self.p_acquire_srw orelse return;
        const rel = self.p_release_srw orelse return;
        const cth = self.p_create_thread orelse return;
        acq(&self.srw_lock);
        var chosen: ?*WorkerSlot = null;
        for (&self.slots, 0..) |*slot, idx| {
            if (!slot.used) {
                if (slot.thread_h != null) {
                    if (self.p_close_handle) |ch| _ = ch(slot.thread_h);
                    slot.thread_h = null;
                }
                slot.used = true;
                slot.pool_ptr = @intFromPtr(self);
                slot.slot_idx = @intCast(idx);
                chosen = slot;
                break;
            }
        }
        if (chosen == null) {
            var cur = self.extra_slots_head;
            while (cur) |slot| : (cur = slot.next) {
                if (!slot.used) {
                    if (slot.thread_h != null) {
                        if (self.p_close_handle) |ch| _ = ch(slot.thread_h);
                        slot.thread_h = null;
                    }
                    slot.used = true;
                    slot.pool_ptr = @intFromPtr(self);
                    chosen = slot;
                    break;
                }
            }
        }
        if (chosen == null) {
            if (self.allocExtraSlotLocked()) |slot| {
                slot.used = true;
                slot.pool_ptr = @intFromPtr(self);
                chosen = slot;
            }
        }
        rel(&self.srw_lock);

        const slot = chosen orelse {
            acq(&self.srw_lock);
            self.policy.onSpawnFailed();
            rel(&self.srw_lock);
            return;
        };

        const th = cth(null, 128 * 1024, workerEntry, slot, 0, null);
        acq(&self.srw_lock);
        if (th == null) {
            slot.used = false;
            self.policy.onSpawnFailed();
        } else {
            slot.thread_h = th;
        }
        rel(&self.srw_lock);
    }

    fn workerEntry(ctx: ?*anyopaque) callconv(win.win_cc) u32 {
        const slot: *WorkerSlot = @ptrCast(@alignCast(ctx.?));
        const self: *WinWorkerPool = @ptrFromInt(slot.pool_ptr);
        self.workerLoop(slot);
        return 0;
    }

    fn workerLoop(self: *WinWorkerPool, slot: *WorkerSlot) void {
        const acq = self.p_acquire_srw orelse return;
        const rel = self.p_release_srw orelse return;
        const wait = self.p_wait_single orelse return;
        acq(&self.srw_lock);
        self.policy.onWorkerReady(self.nowNs());
        rel(&self.srw_lock);

        const idle_ms: u32 = @intCast((self.policy.t_idle_ns / 1_000_000) + (@as(u64, slot.slot_idx & 0x7) * 50));

        while (@atomicLoad(u32, &self.stopping, .acquire) == 0) {
            acq(&self.srw_lock);
            if (self.policy.queued_items > 0) {
                const q = self.queueSlice();
                const op_ptr = q[self.q_head];
                self.q_head = (self.q_head + 1) % self.q_cap;
                self.policy.queued_items -= 1;
                self.policy.busy_workers += 1;
                rel(&self.srw_lock);

                if (@atomicLoad(u32, &self.stopping, .acquire) != 0) {
                    acq(&self.srw_lock);
                    if (self.policy.busy_workers > 0) self.policy.busy_workers -= 1;
                    rel(&self.srw_lock);
                    return;
                }
                if (self.exec_fn) |ef| ef(self.ctx.?, op_ptr);
                if (@atomicLoad(u32, &self.stopping, .acquire) == 0) {
                    if (self.post_fn) |pf| pf(self.ctx.?, op_ptr);
                }

                acq(&self.srw_lock);
                if (self.policy.busy_workers > 0) self.policy.busy_workers -= 1;
                rel(&self.srw_lock);
                continue;
            }
            rel(&self.srw_lock);

            const wres = wait(self.semaphore, idle_ms);
            if (wres == 258) { // WAIT_TIMEOUT
                acq(&self.srw_lock);
                const retired = self.policy.tryRetire(self.nowNs());
                if (retired) {
                    slot.used = false;
                    rel(&self.srw_lock);
                    return;
                }
                rel(&self.srw_lock);
            }
        }
    }

    pub fn stopAndJoin(self: *WinWorkerPool, timeout_ms: u32) void {
        @atomicStore(u32, &self.stopping, 1, .release);
        const acq = self.p_acquire_srw;
        const rel = self.p_release_srw;
        var wake_count: i32 = 0;
        if (acq) |a| a(&self.srw_lock);
        for (&self.slots) |*slot| {
            if (slot.thread_h != null) wake_count += 1;
        }
        var extra = self.extra_slots_head;
        while (extra) |slot| : (extra = slot.next) {
            if (slot.thread_h != null) wake_count += 1;
        }
        if (rel) |r| r(&self.srw_lock);

        if (self.semaphore != null and wake_count > 0) {
            if (self.p_release_sem) |rsem| {
                _ = rsem(self.semaphore, wake_count, null);
            }
        }

        const joinSlot = struct {
            fn run(pool: *WinWorkerPool, slot: *WorkerSlot, t_ms: u32) void {
                const th = slot.thread_h orelse return;
                if (pool.p_wait_single) |ws| {
                    _ = ws(th, t_ms);
                }
                if (pool.p_close_handle) |ch| {
                    _ = ch(th);
                }
                slot.thread_h = null;
                slot.used = false;
            }
        }.run;

        for (&self.slots) |*slot| {
            joinSlot(self, slot, timeout_ms);
        }
        extra = self.extra_slots_head;
        while (extra) |slot| : (extra = slot.next) {
            joinSlot(self, slot, timeout_ms);
        }
        if (self.dyn_queue) |dq| {
            if (self.pal_heap != null and self.p_heap_free != null) {
                _ = self.p_heap_free.?(self.pal_heap, 0, @ptrCast(dq));
            } else if (self.p_virtual_free) |vf| {
                _ = vf(@ptrCast(dq), 0, 0x8000);
            }
            self.dyn_queue = null;
        }
        if (self.semaphore != null) {
            if (self.p_close_handle) |ch| _ = ch(self.semaphore);
            self.semaphore = null;
        }
    }
};

test "Windows PacedScalingPolicy enforces single-flight, pacing, and linear retirement" {
    var p: PacedScalingPolicy = .{};
    try std.testing.expect(!p.shouldSpawn(0));
    p.queued_items = 1;
    try std.testing.expect(p.shouldSpawn(1_000_000));
    p.onSpawnStarted(1_000_000);
    try std.testing.expect(!p.shouldSpawn(2_000_000));
    p.onWorkerReady(1_200_000);
    try std.testing.expectEqual(@as(usize, 1), p.active_workers);
    try std.testing.expectEqual(@as(u64, 87_500), p.t_ready_ns);
    p.queued_items = 2;
    p.busy_workers = 1;
    try std.testing.expect(!p.shouldSpawn(1_040_000));
    try std.testing.expect(p.shouldSpawn(1_045_000));
    p.queued_items = 0;
    p.busy_workers = 0;
    p.active_workers = 2;
    p.last_retire_ns = 10_000_000_000;
    try std.testing.expect(!p.tryRetire(14_999_999_999));
    try std.testing.expect(p.tryRetire(15_000_000_000));
    try std.testing.expectEqual(@as(usize, 1), p.active_workers);
}

test "Windows WinWorkerPool uses QPC for sub-microsecond nowNs and scales past 64 slots" {
    const QpcMock = struct {
        var counter: i64 = 2500;
        var extra_buf: [256]u8 align(16) = @splat(0);
        var extra_off: usize = 0;
        fn qpc(out: *i64) callconv(win.win_cc) i32 {
            out.* = counter;
            return 1;
        }
        fn acq(_: *usize) callconv(win.win_cc) void {}
        fn rel(_: *usize) callconv(win.win_cc) void {}
        fn heapAlloc(_: win.HANDLE, _: u32, bytes: usize) callconv(win.win_cc) ?[*]u8 {
            const aligned = (extra_off + 15) & ~@as(usize, 15);
            if (aligned + bytes > extra_buf.len) return null;
            extra_off = aligned + bytes;
            return extra_buf[aligned..].ptr;
        }
        fn createThread(_: ?*anyopaque, _: usize, _: *const fn (?*anyopaque) callconv(win.win_cc) u32, _: ?*anyopaque, _: u32, _: ?*u32) callconv(win.win_cc) win.HANDLE {
            return @ptrFromInt(0x701);
        }
    };
    QpcMock.extra_off = 0;
    var pool: WinWorkerPool = .{};
    pool.p_qpc = QpcMock.qpc;
    pool.qpc_freq = 10_000_000; // 10 MHz -> 100 ns/tick
    try std.testing.expectEqual(@as(u64, 250_000), pool.nowNs());

    for (&pool.slots) |*slot| {
        slot.used = true;
    }
    pool.pal_heap = @ptrFromInt(1);
    pool.p_acquire_srw = QpcMock.acq;
    pool.p_release_srw = QpcMock.rel;
    pool.p_heap_alloc = QpcMock.heapAlloc;
    pool.p_create_thread = QpcMock.createThread;
    pool.spawnOneWorker();
    try std.testing.expect(pool.extra_slots_head != null);
    try std.testing.expect(pool.extra_slots_head.?.used);
    try std.testing.expectEqual(@as(u16, INITIAL_POOL_SLOTS), pool.extra_slots_head.?.slot_idx);
}
