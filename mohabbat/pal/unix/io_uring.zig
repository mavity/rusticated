const std = @import("std");
const sys = @import("linux_sys.zig");

pub const DEFAULT_ENTRIES: u32 = 256;
pub const MAX_POLL_BATCH: usize = 256;

pub const IORING_OFF_SQ_RING: u64 = 0;
pub const IORING_OFF_CQ_RING: u64 = 0x8000000;
pub const IORING_OFF_SQES: u64 = 0x10000000;

pub const IORING_FEAT_SINGLE_MMAP: u32 = 1 << 0;
pub const IORING_FEAT_NODROP: u32 = 1 << 1;
pub const IORING_FEAT_EXT_ARG: u32 = 1 << 8;

pub const IORING_ENTER_GETEVENTS: u32 = 1 << 0;
pub const IORING_ENTER_EXT_ARG: u32 = 1 << 3;

pub const IORING_OP_NOP: u8 = 0;
pub const IORING_OP_POLL_ADD: u8 = 6;
pub const IORING_OP_POLL_REMOVE: u8 = 7;
pub const IORING_OP_TIMEOUT: u8 = 11;
pub const IORING_OP_TIMEOUT_REMOVE: u8 = 12;

const EINTR: u32 = 4;
const ETIME: u32 = 62;

pub const Sqe = extern struct {
    opcode: u8 = 0,
    flags: u8 = 0,
    ioprio: u16 = 0,
    fd: i32 = 0,
    off: u64 = 0,
    addr: u64 = 0,
    len: u32 = 0,
    op_flags: u32 = 0,
    user_data: u64 = 0,
    buf_index: u16 = 0,
    personality: u16 = 0,
    splice_fd_in: i32 = 0,
    addr3: u64 = 0,
    _pad2: u64 = 0,
};

pub const Cqe = extern struct {
    user_data: u64 = 0,
    res: i32 = 0,
    flags: u32 = 0,
};

pub const SqRingOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    flags: u32 = 0,
    dropped: u32 = 0,
    array: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,
};

pub const CqRingOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    overflow: u32 = 0,
    cqes: u32 = 0,
    flags: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,
};

pub const Params = extern struct {
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    flags: u32 = 0,
    sq_thread_cpu: u32 = 0,
    sq_thread_idle: u32 = 0,
    features: u32 = 0,
    wq_fd: u32 = 0,
    resv: [3]u32 = .{ 0, 0, 0 },
    sq_off: SqRingOffsets = .{},
    cq_off: CqRingOffsets = .{},
};

pub const GetEventsArg = extern struct {
    sigmask: u64 = 0,
    sigmask_sz: u32 = 0,
    pad: u32 = 0,
    ts: u64 = 0,
};

comptime {
    if (@sizeOf(Sqe) != 64) @compileError("io_uring Sqe must be 64 bytes");
    if (@sizeOf(Cqe) != 16) @compileError("io_uring Cqe must be 16 bytes");
    if (@sizeOf(SqRingOffsets) != 40) @compileError("io_uring SqRingOffsets must be 40 bytes");
    if (@sizeOf(CqRingOffsets) != 40) @compileError("io_uring CqRingOffsets must be 40 bytes");
    if (@sizeOf(Params) != 120) @compileError("io_uring Params must be 120 bytes");
    if (@sizeOf(GetEventsArg) != 24) @compileError("io_uring GetEventsArg must be 24 bytes");
}

fn mapRing(fd: i32, size: usize, offset: u64) ?[*]u8 {
    var res = sys.sys6(
        sys.NR.mmap,
        0,
        size,
        sys.PROT_READ | sys.PROT_WRITE,
        sys.MAP_SHARED | sys.MAP_POPULATE,
        @intCast(fd),
        @intCast(offset),
    );
    if (sys.isErr(res) != null) {
        res = sys.sys6(
            sys.NR.mmap,
            0,
            size,
            sys.PROT_READ | sys.PROT_WRITE,
            sys.MAP_SHARED,
            @intCast(fd),
            @intCast(offset),
        );
        if (sys.isErr(res) != null) return null;
    }
    return @ptrFromInt(res);
}

pub const IoUring = struct {
    ring_fd: i32 = -1,
    features: u32 = 0,
    single_mmap: bool = false,
    usable: bool = false,

    sq_ring_ptr: [*]u8 = undefined,
    sq_ring_size: usize = 0,
    cq_ring_ptr: [*]u8 = undefined,
    cq_ring_size: usize = 0,
    sqes_ptr: [*]Sqe = undefined,
    sqes_size: usize = 0,

    sq_head: *u32 = undefined,
    sq_tail: *u32 = undefined,
    sq_mask: u32 = 0,
    sq_entries: u32 = 0,
    sq_array: [*]u32 = undefined,

    cq_head: *u32 = undefined,
    cq_tail: *u32 = undefined,
    cq_mask: u32 = 0,
    cq_entries: u32 = 0,
    cqes: [*]Cqe = undefined,

    poll_gen: u32 = 0,

    const SIGSYS: usize = 31;
    const SA_SIGINFO: usize = 4;
    const SA_RESTORER: usize = 0x0400_0000;
    const ENOSYS_NEG: u64 = @bitCast(@as(i64, -38));

    const KernelSigAction = extern struct {
        handler: usize = 0,
        flags: usize = 0,
        restorer: usize = 0,
        mask: u64 = 0,
    };

    fn x86SigRestorer() callconv(.naked) void {
        if (@import("builtin").cpu.arch == .x86_64) {
            asm volatile (
                \\movq $15, %%rax
                \\syscall
            );
        }
    }

    fn sigsysTrapHandler(_: c_int, _: ?*anyopaque, uctx_opt: ?*anyopaque) callconv(.c) void {
        const uctx = uctx_opt orelse return;
        const base: [*]u8 = @ptrCast(uctx);
        // Rewrite the blocked syscall's return register to -ENOSYS so callers
        // fall through to normal error handling (ppoll) instead of dying on
        // SECCOMP_RET_TRAP (Android 12+, custom Androids, restricted sandboxes).
        switch (@import("builtin").cpu.arch) {
            .aarch64 => {
                // ucontext_t -> uc_mcontext (offset 176) -> regs[0] (offset +8 = 184)
                const x0_ptr: *align(1) u64 = @ptrCast(base + 184);
                x0_ptr.* = ENOSYS_NEG;
            },
            .x86_64 => {
                // ucontext_t -> uc_mcontext.gregs (offset 40) -> REG_RAX (13 * 8 = +104 = 144)
                const rax_ptr: *align(1) u64 = @ptrCast(base + 144);
                rax_ptr.* = ENOSYS_NEG;
            },
            else => {},
        }
    }

    fn installSigsysGuard(old_sa: *KernelSigAction) bool {
        var sa: KernelSigAction = .{
            .handler = @intFromPtr(&sigsysTrapHandler),
            .flags = SA_SIGINFO,
            .restorer = 0,
            .mask = 0,
        };
        if (@import("builtin").cpu.arch == .x86_64) {
            sa.flags |= SA_RESTORER;
            sa.restorer = @intFromPtr(&x86SigRestorer);
        }
        const res = sys.sys4(sys.NR.rt_sigaction, SIGSYS, @intFromPtr(&sa), @intFromPtr(old_sa), 8);
        return sys.isErr(res) == null;
    }

    fn restoreSigsysGuard(old_sa: *const KernelSigAction) void {
        _ = sys.sys4(sys.NR.rt_sigaction, SIGSYS, @intFromPtr(old_sa), 0, 8);
    }

    /// Probes kernel support for io_uring and runs a NOP round-trip check to ensure
    /// both io_uring_setup and io_uring_enter are permitted and functional.
    /// Installs a scoped SIGSYS handler for the duration of the probe so
    /// SECCOMP_RET_TRAP policies (Android 12+, custom Androids, sandboxes) turn
    /// into -ENOSYS and cleanly fall back to ppoll instead of killing the process.
    pub fn init(entries: u32) ?IoUring {
        var old_sa: KernelSigAction = .{};
        const guarded = installSigsysGuard(&old_sa);
        defer if (guarded) restoreSigsysGuard(&old_sa);

        var params: Params = .{};
        const fd_res = sys.sys2(sys.NR.io_uring_setup, entries, @intFromPtr(&params));
        if (sys.isErr(fd_res) != null) return null;
        if (params.sq_entries == 0 or params.cq_entries == 0) {
            _ = sys.sys1(sys.NR.close, fd_res);
            return null;
        }

        const fd: i32 = @intCast(fd_res);
        const single_mmap = (params.features & IORING_FEAT_SINGLE_MMAP) != 0;
        var sq_ring_size = @as(usize, params.sq_off.array) + @as(usize, params.sq_entries) * @sizeOf(u32);
        var cq_ring_size = @as(usize, params.cq_off.cqes) + @as(usize, params.cq_entries) * @sizeOf(Cqe);
        if (single_mmap) {
            const max_sz = @max(sq_ring_size, cq_ring_size);
            sq_ring_size = max_sz;
            cq_ring_size = max_sz;
        }
        const sqes_size = @as(usize, params.sq_entries) * @sizeOf(Sqe);

        const sq_ring_ptr = mapRing(fd, sq_ring_size, IORING_OFF_SQ_RING) orelse {
            _ = sys.sys1(sys.NR.close, @intCast(fd));
            return null;
        };
        const cq_ring_ptr = if (single_mmap) sq_ring_ptr else mapRing(fd, cq_ring_size, IORING_OFF_CQ_RING) orelse {
            _ = sys.sys2(sys.NR.munmap, @intFromPtr(sq_ring_ptr), sq_ring_size);
            _ = sys.sys1(sys.NR.close, @intCast(fd));
            return null;
        };
        const sqes_raw = mapRing(fd, sqes_size, IORING_OFF_SQES) orelse {
            if (!single_mmap) {
                _ = sys.sys2(sys.NR.munmap, @intFromPtr(cq_ring_ptr), cq_ring_size);
            }
            _ = sys.sys2(sys.NR.munmap, @intFromPtr(sq_ring_ptr), sq_ring_size);
            _ = sys.sys1(sys.NR.close, @intCast(fd));
            return null;
        };

        var ring: IoUring = .{
            .ring_fd = fd,
            .features = params.features,
            .single_mmap = single_mmap,
            .usable = true,
            .sq_ring_ptr = sq_ring_ptr,
            .sq_ring_size = sq_ring_size,
            .cq_ring_ptr = cq_ring_ptr,
            .cq_ring_size = cq_ring_size,
            .sqes_ptr = @ptrCast(@alignCast(sqes_raw)),
            .sqes_size = sqes_size,
            .sq_head = @ptrCast(@alignCast(sq_ring_ptr + params.sq_off.head)),
            .sq_tail = @ptrCast(@alignCast(sq_ring_ptr + params.sq_off.tail)),
            .sq_mask = @as(*const u32, @ptrCast(@alignCast(sq_ring_ptr + params.sq_off.ring_mask))).*,
            .sq_entries = params.sq_entries,
            .sq_array = @ptrCast(@alignCast(sq_ring_ptr + params.sq_off.array)),
            .cq_head = @ptrCast(@alignCast(cq_ring_ptr + params.cq_off.head)),
            .cq_tail = @ptrCast(@alignCast(cq_ring_ptr + params.cq_off.tail)),
            .cq_mask = @as(*const u32, @ptrCast(@alignCast(cq_ring_ptr + params.cq_off.ring_mask))).*,
            .cq_entries = params.cq_entries,
            .cqes = @ptrCast(@alignCast(cq_ring_ptr + params.cq_off.cqes)),
            .poll_gen = 0,
        };

        if (!ring.probeNop()) {
            ring.deinit();
            return null;
        }
        return ring;
    }

    pub fn deinit(self: *IoUring) void {
        if (self.ring_fd < 0) return;
        _ = sys.sys2(sys.NR.munmap, @intFromPtr(self.sqes_ptr), self.sqes_size);
        if (!self.single_mmap) {
            _ = sys.sys2(sys.NR.munmap, @intFromPtr(self.cq_ring_ptr), self.cq_ring_size);
        }
        _ = sys.sys2(sys.NR.munmap, @intFromPtr(self.sq_ring_ptr), self.sq_ring_size);
        _ = sys.sys1(sys.NR.close, @intCast(self.ring_fd));
        self.ring_fd = -1;
        self.usable = false;
    }

    fn sqSpace(self: *const IoUring) u32 {
        const head = @atomicLoad(u32, self.sq_head, .acquire);
        const tail = @atomicLoad(u32, self.sq_tail, .monotonic);
        const used = tail -% head;
        if (used >= self.sq_entries) return 0;
        return self.sq_entries - used;
    }

    fn pushSqe(self: *IoUring, sqe: Sqe) bool {
        if (self.sqSpace() == 0) return false;
        const tail = @atomicLoad(u32, self.sq_tail, .monotonic);
        const idx = tail & self.sq_mask;
        self.sqes_ptr[idx] = sqe;
        self.sq_array[idx] = idx;
        @atomicStore(u32, self.sq_tail, tail +% 1, .release);
        return true;
    }

    fn enter(self: *IoUring, to_submit: u32, min_complete: u32, flags: u32, arg: usize, arg_sz: usize) usize {
        return sys.sys6(
            sys.NR.io_uring_enter,
            @intCast(self.ring_fd),
            to_submit,
            min_complete,
            flags,
            arg,
            arg_sz,
        );
    }

    fn probeNop(self: *IoUring) bool {
        const sentinel: u64 = 0x5255_5354_494F_0001;
        if (!self.pushSqe(.{
            .opcode = IORING_OP_NOP,
            .user_data = sentinel,
        })) return false;

        const res = self.enter(1, 1, IORING_ENTER_GETEVENTS, 0, 0);
        if (sys.isErr(res) != null) return false;

        var saw_sentinel = false;
        const head_start = @atomicLoad(u32, self.cq_head, .monotonic);
        const tail = @atomicLoad(u32, self.cq_tail, .acquire);
        var head = head_start;
        while (head != tail) : (head +%= 1) {
            const cqe = self.cqes[head & self.cq_mask];
            if (cqe.user_data == sentinel and cqe.res == 0) {
                saw_sentinel = true;
            }
        }
        if (head != head_start) {
            @atomicStore(u32, self.cq_head, head, .release);
        }
        return saw_sentinel;
    }

    fn drainCqes(self: *IoUring, gen: u32, pfds: []sys.PollFd, fired: *[4]u64, timeout_fired: *bool) void {
        const head_start = @atomicLoad(u32, self.cq_head, .monotonic);
        const tail = @atomicLoad(u32, self.cq_tail, .acquire);
        var head = head_start;
        while (head != tail) : (head +%= 1) {
            const cqe = self.cqes[head & self.cq_mask];
            const cqe_gen: u32 = @truncate(cqe.user_data >> 32);
            const cqe_tag: u32 = @truncate(cqe.user_data & 0xffff_ffff);
            if (cqe_gen == gen) {
                if (cqe_tag == 0) {
                    timeout_fired.* = true;
                } else {
                    const idx: usize = cqe_tag - 1;
                    if (idx < pfds.len) {
                        fired[idx >> 6] |= @as(u64, 1) << @intCast(idx & 63);
                        if (cqe.res > 0) {
                            pfds[idx].revents = @truncate(cqe.res);
                        } else if (cqe.res == 0) {
                            // Zero revents is unexpected for poll; do not spuriously wake.
                        }
                    }
                }
            }
        }
        if (head != head_start) {
            @atomicStore(u32, self.cq_head, head, .release);
        }
    }

    fn drainAllDiscard(self: *IoUring) void {
        const head_start = @atomicLoad(u32, self.cq_head, .monotonic);
        const tail = @atomicLoad(u32, self.cq_tail, .acquire);
        if (tail != head_start) {
            @atomicStore(u32, self.cq_head, tail, .release);
        }
    }

    fn nextGen(self: *IoUring) u32 {
        self.poll_gen +%= 1;
        if (self.poll_gen == 0) self.poll_gen = 1;
        return self.poll_gen;
    }

    fn isZeroTimeout(ts: ?*const sys.Timespec) bool {
        const t = ts orelse return false;
        return t.sec == 0 and t.nsec == 0;
    }

    /// Waits for readiness across `pfds` using io_uring POLL_ADD operations.
    /// Returns true if io_uring completed the wait (including EINTR/ETIME).
    /// Returns false if the caller should fall back to ppoll for this iteration.
    pub fn pollWait(self: *IoUring, pfds: []sys.PollFd, ts: ?*const sys.Timespec) bool {
        if (!self.usable or self.ring_fd < 0) return false;
        if (pfds.len > MAX_POLL_BATCH or pfds.len > self.sq_entries) return false;

        if (pfds.len == 0 and isZeroTimeout(ts)) return true;

        self.drainAllDiscard();

        const has_ext_arg = (self.features & IORING_FEAT_EXT_ARG) != 0;
        const zero_ts = isZeroTimeout(ts);
        const need_timeout_sqe = (ts != null and !zero_ts and !has_ext_arg);
        const needed_sqes: usize = pfds.len + @as(usize, if (need_timeout_sqe) 1 else 0);
        if (needed_sqes > self.sqSpace()) return false;

        const gen = self.nextGen();
        var to_submit: u32 = 0;

        for (pfds, 0..) |pfd, i| {
            const ud = (@as(u64, gen) << 32) | (@as(u64, i) + 1);
            if (!self.pushSqe(.{
                .opcode = IORING_OP_POLL_ADD,
                .fd = pfd.fd,
                .op_flags = @as(u32, @as(u16, @bitCast(pfd.events))),
                .user_data = ud,
            })) {
                return false;
            }
            to_submit += 1;
        }

        const timeout_ud: u64 = @as(u64, gen) << 32;
        if (need_timeout_sqe) {
            if (!self.pushSqe(.{
                .opcode = IORING_OP_TIMEOUT,
                .addr = @intFromPtr(ts.?),
                .len = 1,
                .off = if (pfds.len == 0) 0 else 1,
                .user_data = timeout_ud,
            })) {
                return false;
            }
            to_submit += 1;
        }

        var flags: u32 = IORING_ENTER_GETEVENTS;
        var min_complete: u32 = if (zero_ts) 0 else 1;
        var arg_ptr: usize = 0;
        var arg_sz: usize = 0;
        var ext_arg: GetEventsArg = .{};
        if (ts != null and !zero_ts and has_ext_arg) {
            ext_arg = .{ .ts = @intFromPtr(ts.?) };
            flags |= IORING_ENTER_EXT_ARG;
            arg_ptr = @intFromPtr(&ext_arg);
            arg_sz = @sizeOf(GetEventsArg);
        }
        if (zero_ts) {
            min_complete = 0;
        }

        const eres = self.enter(to_submit, min_complete, flags, arg_ptr, arg_sz);
        if (sys.isErr(eres)) |e| {
            if (e != EINTR and e != ETIME) {
                self.usable = false;
                return false;
            }
        }

        var fired: [4]u64 = .{ 0, 0, 0, 0 };
        var timeout_fired = false;
        self.drainCqes(gen, pfds, &fired, &timeout_fired);

        // Cancel any POLL_ADD (and fallback TIMEOUT) SQEs that did not complete in this batch.
        var cancel_submit: u32 = 0;
        if (need_timeout_sqe and !timeout_fired) {
            if (self.sqSpace() == 0 and cancel_submit > 0) {
                _ = self.enter(cancel_submit, 0, 0, 0, 0);
                cancel_submit = 0;
                self.drainAllDiscard();
            }
            if (self.pushSqe(.{
                .opcode = IORING_OP_TIMEOUT_REMOVE,
                .addr = timeout_ud,
                .user_data = 0,
            })) {
                cancel_submit += 1;
            }
        }

        for (0..pfds.len) |i| {
            if ((fired[i >> 6] & (@as(u64, 1) << @intCast(i & 63))) != 0) continue;
            if (self.sqSpace() == 0 and cancel_submit > 0) {
                _ = self.enter(cancel_submit, 0, 0, 0, 0);
                cancel_submit = 0;
                self.drainAllDiscard();
            }
            const ud = (@as(u64, gen) << 32) | (@as(u64, i) + 1);
            if (self.pushSqe(.{
                .opcode = IORING_OP_POLL_REMOVE,
                .addr = ud,
                .user_data = 0,
            })) {
                cancel_submit += 1;
            }
        }

        if (cancel_submit > 0) {
            _ = self.enter(cancel_submit, 0, 0, 0, 0);
            self.drainAllDiscard();
        }
        return true;
    }
};

test "io_uring ABI struct sizes" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Sqe));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Cqe));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(SqRingOffsets));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(CqRingOffsets));
    try std.testing.expectEqual(@as(usize, 120), @sizeOf(Params));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(GetEventsArg));
}

test "io_uring live probe, pollWait readiness, timeout, and cancellation" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var ring = IoUring.init(DEFAULT_ENTRIES) orelse return error.SkipZigTest;
    defer ring.deinit();

    var p1: [2]i32 = .{ -1, -1 };
    var p2: [2]i32 = .{ -1, -1 };
    try std.testing.expect(sys.isErr(sys.sys2(sys.NR.pipe2, @intFromPtr(&p1), sys.O_NONBLOCK)) == null);
    defer {
        _ = sys.sys1(sys.NR.close, @intCast(p1[0]));
        _ = sys.sys1(sys.NR.close, @intCast(p1[1]));
    }
    try std.testing.expect(sys.isErr(sys.sys2(sys.NR.pipe2, @intFromPtr(&p2), sys.O_NONBLOCK)) == null);
    defer {
        _ = sys.sys1(sys.NR.close, @intCast(p2[0]));
        _ = sys.sys1(sys.NR.close, @intCast(p2[1]));
    }

    // 1. Timeout with no ready FD returns true and leaves revents == 0.
    var pfds = [_]sys.PollFd{
        .{ .fd = p1[0], .events = sys.POLLIN, .revents = 0 },
        .{ .fd = p2[0], .events = sys.POLLIN, .revents = 0 },
    };
    const short_ts: sys.Timespec = .{ .sec = 0, .nsec = 10_000_000 }; // 10 ms
    try std.testing.expect(ring.pollWait(&pfds, &short_ts));
    try std.testing.expectEqual(@as(i16, 0), pfds[0].revents);
    try std.testing.expectEqual(@as(i16, 0), pfds[1].revents);

    // 2. Write to p2 only; pollWait reports p2 ready and cancels p1 cleanly.
    const msg = "x";
    try std.testing.expect(sys.isErr(sys.sys3(sys.NR.write, @intCast(p2[1]), @intFromPtr(msg.ptr), msg.len)) == null);
    pfds[0].revents = 0;
    pfds[1].revents = 0;
    const wait_ts: sys.Timespec = .{ .sec = 1, .nsec = 0 };
    try std.testing.expect(ring.pollWait(&pfds, &wait_ts));
    try std.testing.expectEqual(@as(i16, 0), pfds[0].revents);
    try std.testing.expect((pfds[1].revents & sys.POLLIN) != 0);

    // Drain p2.
    var buf: [8]u8 = undefined;
    _ = sys.sys3(sys.NR.read, @intCast(p2[0]), @intFromPtr(&buf), buf.len);

    // 3. Subsequent batch: write to p1; no stale CQE from canceled batch interferes.
    try std.testing.expect(sys.isErr(sys.sys3(sys.NR.write, @intCast(p1[1]), @intFromPtr(msg.ptr), msg.len)) == null);
    pfds[0].revents = 0;
    pfds[1].revents = 0;
    try std.testing.expect(ring.pollWait(&pfds, &wait_ts));
    try std.testing.expect((pfds[0].revents & sys.POLLIN) != 0);
    try std.testing.expectEqual(@as(i16, 0), pfds[1].revents);

    // 4. Zero-timeout non-blocking check with nothing ready returns immediately.
    _ = sys.sys3(sys.NR.read, @intCast(p1[0]), @intFromPtr(&buf), buf.len);
    pfds[0].revents = 0;
    pfds[1].revents = 0;
    const zero_ts: sys.Timespec = .{ .sec = 0, .nsec = 0 };
    try std.testing.expect(ring.pollWait(&pfds, &zero_ts));
    try std.testing.expectEqual(@as(i16, 0), pfds[0].revents);
    try std.testing.expectEqual(@as(i16, 0), pfds[1].revents);
}
