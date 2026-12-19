const std = @import("std");
const builtin = @import("builtin");
const arch_call = @import("arch_call.zig");
const protocol = @import("protocol.zig");
const os = if (builtin.os.tag == .windows) @import("os_win.zig") else @import("os_unix.zig");

const root = @import("main.zig");

const AtomicU64 = if (@bitSizeOf(usize) >= 64) struct {
    inner: std.atomic.Value(u64),

    pub fn init(v: u64) @This() {
        return .{ .inner = std.atomic.Value(u64).init(v) };
    }
    pub fn load(self: *const @This(), comptime order: std.builtin.AtomicOrder) u64 {
        return self.inner.load(order);
    }
    pub fn store(self: *@This(), v: u64, comptime order: std.builtin.AtomicOrder) void {
        self.inner.store(v, order);
    }
} else extern struct {
    lo: std.atomic.Value(u32),
    hi: std.atomic.Value(u32),

    pub fn init(v: u64) @This() {
        return .{
            .lo = std.atomic.Value(u32).init(@truncate(v)),
            .hi = std.atomic.Value(u32).init(@truncate(v >> 32)),
        };
    }
    pub fn load(self: *const @This(), comptime order: std.builtin.AtomicOrder) u64 {
        const l: u64 = self.lo.load(order);
        const h: u64 = self.hi.load(order);
        return l | (h << 32);
    }
    pub fn store(self: *@This(), v: u64, comptime order: std.builtin.AtomicOrder) void {
        self.lo.store(@truncate(v), order);
        self.hi.store(@truncate(v >> 32), order);
    }
};

var next_inv_id = std.atomic.Value(u32).init(1);
var reader_thread_id = AtomicU64.init(0);
var outer_call_active = std.atomic.Value(u32).init(0);

pub fn setOuterCallDepth(val: u32) void {
    outer_call_active.store(val, .release);
}

pub fn isOuterCallActive() bool {
    return outer_call_active.load(.acquire) != 0;
}

pub const SLOT_FREE: u32 = 0;
pub const SLOT_WAITING: u32 = 1;
pub const SLOT_HAS_CALL: u32 = 2;
pub const SLOT_RETURNED: u32 = 3;

pub const MAX_INVOCATION_SLOTS: usize = 32;

pub const DelegatedCall = struct {
    req_id: u64,
    sym_addr: usize,
    args: [8]u64,
    argc: usize,

    pub const empty: DelegatedCall = .{
        .req_id = 0,
        .sym_addr = 0,
        .args = @splat(0),
        .argc = 0,
    };
};

pub const InvocationSlot = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(SLOT_FREE),
    inv_id: AtomicU64 = AtomicU64.init(0),
    thread_id: AtomicU64 = AtomicU64.init(0),
    return_val: AtomicU64 = AtomicU64.init(0),
    call: DelegatedCall = DelegatedCall.empty,
};

var invocation_slots: [MAX_INVOCATION_SLOTS]InvocationSlot = blk: {
    var slots: [MAX_INVOCATION_SLOTS]InvocationSlot = undefined;
    for (&slots) |*s| s.* = .{};
    break :blk slots;
};

// ─── Dynamic RW -> RX Trampoline Page Allocator ─────────────────────────────

const SLOTS_PER_PAGE: usize = 128;
const THUNK_STRIDE: usize = 32;

const TrampolinePage = struct {
    exec_base: usize,
    cb_ids: *[SLOTS_PER_PAGE]AtomicU64,
};

var trampoline_lock = std.atomic.Value(bool).init(false);
var trampoline_pages: std.ArrayListUnmanaged(TrampolinePage) = .empty;

fn lockTrampolines() void {
    while (trampoline_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockTrampolines() void {
    trampoline_lock.store(false, .release);
}

fn trampolineCommonEntry() callconv(.naked) void {
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows) {
        // Win64 ABI: rcx, rdx, r8, r9; stack args at [rsp+40..64].
        // r10 holds cb_id loaded by the 32-byte thunk.
        asm volatile (
            \\ sub $104, %rsp
            \\ mov %rcx, 32(%rsp)
            \\ mov %rdx, 40(%rsp)
            \\ mov %r8, 48(%rsp)
            \\ mov %r9, 56(%rsp)
            \\ mov 144(%rsp), %rax
            \\ mov %rax, 64(%rsp)
            \\ mov 152(%rsp), %rax
            \\ mov %rax, 72(%rsp)
            \\ mov 160(%rsp), %rax
            \\ mov %rax, 80(%rsp)
            \\ mov 168(%rsp), %rax
            \\ mov %rax, 88(%rsp)
            \\ mov %r10, %rcx
            \\ lea 32(%rsp), %rdx
            \\ call %[handler:P]
            \\ add $104, %rsp
            \\ ret
            :
            : [handler] "X" (&onCallbackDynamic),
        );
    } else if (builtin.cpu.arch == .x86_64) {
        // SysV AMD64 ABI: rdi, rsi, rdx, rcx, r8, r9; stack args at [rsp+8], [rsp+16].
        // r10 holds cb_id loaded by the 32-byte thunk.
        asm volatile (
            \\ sub $72, %rsp
            \\ mov %rdi, 0(%rsp)
            \\ mov %rsi, 8(%rsp)
            \\ mov %rdx, 16(%rsp)
            \\ mov %rcx, 24(%rsp)
            \\ mov %r8, 32(%rsp)
            \\ mov %r9, 40(%rsp)
            \\ mov 80(%rsp), %rax
            \\ mov %rax, 48(%rsp)
            \\ mov 88(%rsp), %rax
            \\ mov %rax, 56(%rsp)
            \\ mov %r10, %rdi
            \\ mov %rsp, %rsi
            \\ call %[handler:P]
            \\ add $72, %rsp
            \\ ret
            :
            : [handler] "X" (&onCallbackDynamic),
        );
    } else if (builtin.cpu.arch == .aarch64) {
        // AAPCS64 ABI: x0..x7 hold the 8 arguments; x16 holds cb_id loaded by the thunk.
        asm volatile (
            \\ stp x29, x30, [sp, #-80]!
            \\ mov x29, sp
            \\ stp x0, x1, [sp, #16]
            \\ stp x2, x3, [sp, #32]
            \\ stp x4, x5, [sp, #48]
            \\ stp x6, x7, [sp, #64]
            \\ mov x0, x16
            \\ add x1, sp, #16
            \\ bl %[handler]
            \\ ldp x29, x30, [sp], #80
            \\ ret
            :
            : [handler] "X" (&onCallbackDynamic),
        );
    } else if (builtin.cpu.arch == .arm) {
        // AAPCS32 ABI: r0..r3 in registers, args 4..7 on stack; r12 (ip) holds &cb_ids[i].
        asm volatile (
            \\ push {r4, lr}
            \\ sub sp, sp, #32
            \\ stmia sp, {r0, r1, r2, r3}
            \\ ldr r0, [sp, #40]
            \\ str r0, [sp, #16]
            \\ ldr r0, [sp, #44]
            \\ str r0, [sp, #20]
            \\ ldr r0, [sp, #48]
            \\ str r0, [sp, #24]
            \\ ldr r0, [sp, #52]
            \\ str r0, [sp, #28]
            \\ ldr r0, [r12]
            \\ ldr r1, [r12, #4]
            \\ mov r2, sp
            \\ bl %[handler]
            \\ add sp, sp, #32
            \\ pop {r4, pc}
            :
            : [handler] "X" (&onCallbackDynamic),
        );
    } else {
        @compileError("unsupported arch");
    }
}

fn writeThunk(slot_buf: []u8, cb_id_addr: usize, entry_addr: usize) void {
    if (builtin.cpu.arch == .x86_64) {
        // movabs r10, cb_id_addr (49 BA <u64>)
        // mov    r10, [r10]      (4D 8B 12)
        // movabs rax, entry_addr (48 B8 <u64>)
        // jmp    rax             (FF E0)
        slot_buf[0] = 0x49;
        slot_buf[1] = 0xBA;
        std.mem.writeInt(u64, slot_buf[2..10], @intCast(cb_id_addr), .little);
        slot_buf[10] = 0x4D;
        slot_buf[11] = 0x8B;
        slot_buf[12] = 0x12;
        slot_buf[13] = 0x48;
        slot_buf[14] = 0xB8;
        std.mem.writeInt(u64, slot_buf[15..23], @intCast(entry_addr), .little);
        slot_buf[23] = 0xFF;
        slot_buf[24] = 0xE0;
    } else if (builtin.cpu.arch == .aarch64) {
        std.mem.writeInt(u32, slot_buf[0..4], 0x58000090, .little);
        std.mem.writeInt(u32, slot_buf[4..8], 0xF9400210, .little);
        std.mem.writeInt(u32, slot_buf[8..12], 0x58000091, .little);
        std.mem.writeInt(u32, slot_buf[12..16], 0xD61F0220, .little);
        std.mem.writeInt(u64, slot_buf[16..24], @intCast(cb_id_addr), .little);
        std.mem.writeInt(u64, slot_buf[24..32], @intCast(entry_addr), .little);
    } else if (builtin.cpu.arch == .arm) {
        std.mem.writeInt(u32, slot_buf[0..4], 0xE59FC000, .little);
        std.mem.writeInt(u32, slot_buf[4..8], 0xE59FF000, .little);
        std.mem.writeInt(u32, slot_buf[8..12], @truncate(cb_id_addr), .little);
        std.mem.writeInt(u32, slot_buf[12..16], @truncate(entry_addr), .little);
    } else {
        @compileError("unsupported arch");
    }
}

const PageInitCtx = struct {
    base_cb_ptr: usize,
    entry_addr: usize,
};

fn initPage(page_buf: []u8, ctx: PageInitCtx) void {
    for (0..SLOTS_PER_PAGE) |i| {
        const off = i * THUNK_STRIDE;
        const cb_id_addr = ctx.base_cb_ptr + i * @sizeOf(AtomicU64);
        writeThunk(page_buf[off .. off + THUNK_STRIDE], cb_id_addr, ctx.entry_addr);
    }
}

fn allocTrampolinePage() ?TrampolinePage {
    const alloc = os.allocator();
    const cb_ids = alloc.create([SLOTS_PER_PAGE]AtomicU64) catch return null;
    for (cb_ids) |*slot| {
        slot.* = AtomicU64.init(0);
    }
    const ctx = PageInitCtx{
        .base_cb_ptr = @intFromPtr(cb_ids),
        .entry_addr = @intFromPtr(&trampolineCommonEntry),
    };
    const exec_base = os.allocExecutablePage(initPage, ctx) orelse {
        alloc.destroy(cb_ids);
        return null;
    };
    return .{
        .exec_base = exec_base,
        .cb_ids = cb_ids,
    };
}

pub fn setReaderThreadId(tid: u64) void {
    reader_thread_id.store(tid, .release);
}

pub fn readerThreadId() u64 {
    return reader_thread_id.load(.acquire);
}

pub fn onCbReturn(inv_id: u64, ret_val: u64) void {
    for (&invocation_slots) |*slot| {
        const st = slot.state.load(.acquire);
        if (st != SLOT_FREE and slot.inv_id.load(.acquire) == inv_id) {
            slot.return_val.store(ret_val, .release);
            slot.state.store(SLOT_RETURNED, .release);
            return;
        }
    }
}

pub fn tryDelegateCall(parent_inv_id: u64, req_id: u64, sym_addr: usize, args: []const u64) bool {
    if (parent_inv_id == 0) return false;
    const cur_tid = os.currentThreadId();
    for (&invocation_slots) |*slot| {
        if (slot.state.load(.acquire) == SLOT_WAITING and slot.inv_id.load(.acquire) == parent_inv_id) {
            if (slot.thread_id.load(.acquire) == cur_tid) {
                return false;
            }
            var dcall = DelegatedCall.empty;
            dcall.req_id = req_id;
            dcall.sym_addr = sym_addr;
            const count = @min(args.len, 8);
            dcall.argc = count;
            for (0..count) |j| {
                dcall.args[j] = args[j];
            }
            slot.call = dcall;
            slot.state.store(SLOT_HAS_CALL, .release);
            return true;
        }
    }
    return false;
}

pub fn registerTrampoline(cb_id: u64) ?u64 {
    if (cb_id == 0) return null;
    lockTrampolines();
    defer unlockTrampolines();

    for (trampoline_pages.items) |*page| {
        for (0..SLOTS_PER_PAGE) |i| {
            const cur = page.cb_ids[i].load(.acquire);
            if (cur == 0 or cur == cb_id) {
                page.cb_ids[i].store(cb_id, .release);
                return @intCast(page.exec_base + i * THUNK_STRIDE);
            }
        }
    }

    const new_page = allocTrampolinePage() orelse return null;
    new_page.cb_ids[0].store(cb_id, .release);
    const addr: u64 = @intCast(new_page.exec_base);
    trampoline_pages.append(os.allocator(), new_page) catch return null;
    return addr;
}

pub fn unregisterTrampoline(cb_id: u64) void {
    if (cb_id == 0) return;
    lockTrampolines();
    defer unlockTrampolines();

    for (trampoline_pages.items) |*page| {
        for (0..SLOTS_PER_PAGE) |i| {
            if (page.cb_ids[i].load(.acquire) == cb_id) {
                page.cb_ids[i].store(0, .release);
            }
        }
    }
}

fn allocInvocationSlot(inv_id: u64, tid: u64) *InvocationSlot {
    while (true) {
        for (&invocation_slots) |*slot| {
            if (slot.state.cmpxchgStrong(SLOT_FREE, SLOT_WAITING, .acq_rel, .monotonic) == null) {
                slot.inv_id.store(inv_id, .release);
                slot.thread_id.store(tid, .release);
                slot.return_val.store(0, .release);
                return slot;
            }
        }
        std.atomic.spinLoopHint();
    }
}

fn sendCallResponse(req_id: u64, ret_val: u64) void {
    var resp: [17]u8 = undefined;
    resp[0] = 0; // ok
    std.mem.writeInt(u32, resp[1..5], 1, .little);
    std.mem.writeInt(u64, resp[5..13], ret_val, .little);
    std.mem.writeInt(u32, resp[13..17], 0, .little);
    protocol.sendFrame(protocol.OP_CALL_RESP, req_id, &resp) catch {};
}

const OnCbDynamicFn = if (builtin.cpu.arch == .arm)
    fn (u32, u32, [*]const usize) callconv(.c) usize
else
    fn (u64, [*]const usize) callconv(.c) usize;

const onCallbackDynamic: OnCbDynamicFn = if (builtin.cpu.arch == .arm)
    struct {
        fn call(cb_id_lo: u32, cb_id_hi: u32, args_ptr: [*]const usize) callconv(.c) usize {
            const cb_id: u64 = @as(u64, cb_id_lo) | (@as(u64, cb_id_hi) << 32);
            const args: [8]usize = args_ptr[0..8].*;
            return onCallback(cb_id, args);
        }
    }.call
else
    struct {
        fn call(cb_id: u64, args_ptr: [*]const usize) callconv(.c) usize {
            const args: [8]usize = args_ptr[0..8].*;
            return onCallback(cb_id, args);
        }
    }.call;

fn onCallback(cb_id: u64, args: [8]usize) usize {
    const inv_id: u64 = next_inv_id.fetchAdd(1, .seq_cst);
    const tid = os.currentThreadId();
    const inv_slot = allocInvocationSlot(inv_id, tid);

    // Payload: [cb_id: u64][thread_id: u64][argc: u32][args: [u64; 8]]
    var payload: [8 + 8 + 4 + 64]u8 = undefined;
    std.mem.writeInt(u64, payload[0..8], cb_id, .little);
    std.mem.writeInt(u64, payload[8..16], tid, .little);
    std.mem.writeInt(u32, payload[16..20], 8, .little);
    for (args, 0..) |a, i| {
        const off = 20 + i * 8;
        std.mem.writeInt(u64, payload[off..][0..8], @intCast(a), .little);
    }

    protocol.sendFrame(protocol.OP_CB_INVOKE, inv_id, &payload) catch {};

    const is_reader_thread = tid != 0 and tid == readerThreadId();
    var spin_iters: u32 = 0;
    const alloc = os.allocator();

    while (true) {
        const st = inv_slot.state.load(.acquire);
        if (st == SLOT_RETURNED) {
            const ret = inv_slot.return_val.load(.acquire);
            inv_slot.inv_id.store(0, .release);
            inv_slot.state.store(SLOT_FREE, .release);
            return @truncate(ret);
        }
        if (st == SLOT_HAS_CALL) {
            spin_iters = 0;
            const dcall = inv_slot.call;
            // Reset state to WAITING BEFORE calling into C in case the C function
            // triggers a nested callback or another re-entrant call.
            inv_slot.state.store(SLOT_WAITING, .release);
            const ret_val = arch_call.callCFunc(dcall.sym_addr, dcall.args[0..dcall.argc]);
            sendCallResponse(dcall.req_id, ret_val);
            continue;
        }

        if (is_reader_thread or (isOuterCallActive() and root.tryAcquireReaderLock())) {
            const is_temp_pump = !is_reader_thread;
            if (is_temp_pump and (!isOuterCallActive() or inv_slot.state.load(.acquire) != SLOT_WAITING)) {
                root.releaseReaderLock();
                continue;
            }
            const frame = protocol.readFrame(alloc) catch {
                if (is_temp_pump) root.releaseReaderLock();
                inv_slot.inv_id.store(0, .release);
                inv_slot.state.store(SLOT_FREE, .release);
                return 0;
            };
            defer alloc.free(frame.payload);
            root.dispatchFrame(frame.header, frame.payload);
            if (is_temp_pump) root.releaseReaderLock();
        } else {
            spin_iters +%= 1;
            if (spin_iters < 4096) {
                std.atomic.spinLoopHint();
                continue;
            }
            os.sleepBrief();
        }
    }
}
