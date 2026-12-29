//! Cold Interpreter execution loop over the flat SSA Runtime Kernel.
//! Uses a dense PC-relative switch (zero relocations), heap-allocated frames,
//! budget-enforced cooperative safepoint polling, and stackless async host
//! suspension.

const std = @import("std");
const builtin = @import("builtin");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const context_mod = @import("../core/context.zig");
const errors = @import("../core/errors.zig");
const value_mod = @import("../core/value.zig");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");
const frame_mod = @import("frame.zig");
const linear_slab = @import("../mem/linear_slab.zig");
const soft_tlb_mod = @import("../mem/soft_tlb.zig");
const gc_heap_mod = @import("../mem/gc_heap.zig");
const gc_barrier_mod = @import("../mem/gc_barrier.zig");
const jit_compile = @import("../jit/compile.zig");
const jit_regalloc = @import("../jit/regalloc.zig");
const jit_code_cache = @import("../jit/code_cache.zig");

pub const HostCallOutcome = enum(u8) {
    completed = 0,
    suspend_fiber = 1,
    trap = 2,
    /// Host call pushed a callee `InterpFrame` onto the active `Fiber`; the
    /// interpreter switches directly to `fiber.top_frame` with zero Zig recursion.
    pushed_frame = 3,
};

pub const HostBridge = struct {
    ctx: ?*anyopaque = null,
    call_fn: ?*const fn (?*anyopaque, u16, []const u64, *u64) HostCallOutcome = null,
};

pub const LazyResolveFn = *const fn (?*anyopaque, u32) ?*const func_mod.SrkFunc;
pub const TlbFillFn = *const fn (?*anyopaque, u64, soft_tlb_mod.AccessKind) ?u64;
pub const IcGetPropFn = *const fn (?*anyopaque, u64, u32) u64;
pub const IcSetPropFn = *const fn (?*anyopaque, u64, u32, u64) bool;
pub const WasmJitCompileFn = *const fn (*const func_mod.SrkFunc) usize;
pub const FramePopFn = *const fn (?*anyopaque, usize, *u64) void;

pub const InterpEnv = struct {
    arena: *arena_mod.PalArena,
    funcs: []const *const func_mod.SrkFunc = &.{},
    lazy_ctx: ?*anyopaque = null,
    lazy_resolve_fn: ?LazyResolveFn = null,
    globals: []u64 = &.{},
    func_table: []const u32 = &.{},
    linear_mem: ?*linear_slab.LinearSlab = null,
    gc_heap: ?*gc_heap_mod.GcHeap = null,
    ic_ctx: ?*anyopaque = null,
    ic_get_prop_fn: ?IcGetPropFn = null,
    ic_set_prop_fn: ?IcSetPropFn = null,
    soft_tlb: ?*soft_tlb_mod.SoftTlb = null,
    tlb_fill_ctx: ?*anyopaque = null,
    tlb_fill_fn: ?TlbFillFn = null,
    host: HostBridge = .{},
    on_frame_pop_ctx: ?*anyopaque = null,
    on_frame_pop_fn: ?FramePopFn = null,
    jit_cache: ?*jit_code_cache.JitCodeCache = null,
    wasm_jit_compile_fn: ?WasmJitCompileFn = null,
    jit_entries: []usize = &.{},
    jit_threshold: u32 = 64,
    active_fiber: ?*frame_mod.Fiber = null,
    jit_scratch: context_mod.ScratchRegs = .{},
    jit_helpers: context_mod.VmHelpers = .{},
    jit_helpers_ready: bool = false,

    pub inline fn resolveFunc(self: *const InterpEnv, idx: u32) ?*const func_mod.SrkFunc {
        if (self.lazy_resolve_fn) |rf| {
            return rf(self.lazy_ctx, idx);
        }
        if (idx >= self.funcs.len) return null;
        return self.funcs[idx];
    }
};

const JitCallOutcome = union(enum) {
    fallback,
    ok: u64,
    trap: errors.VmError,
};

fn invokeCalleeFromJit(
    vm_ctx: *context_mod.VmCtx,
    env: *InterpEnv,
    func_idx: u32,
    callee: *const func_mod.SrkFunc,
    args: []const u64,
) u64 {
    if (vm_ctx.jit_call_depth >= 512) {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.call_stack_overflow);
        return 0;
    }
    vm_ctx.jit_call_depth += 1;
    defer vm_ctx.jit_call_depth -= 1;

    switch (tryCallJitWithCtx(env, func_idx, callee, args, vm_ctx)) {
        .ok => |v| return v,
        .trap => |err| {
            vm_ctx.trap_code = @intFromEnum(err);
            return 0;
        },
        .fallback => {},
    }

    const fiber = env.active_fiber orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.invalid_srk);
        return 0;
    };
    const saved_depth = fiber.call_depth;
    const push_err = fiber.pushFrame(env.arena, callee, args, 0, false);
    if (push_err != .none) {
        vm_ctx.trap_code = @intFromEnum(push_err);
        return 0;
    }
    const st = runFiberUntil(env, fiber, saved_depth);
    if (env.linear_mem) |m| {
        vm_ctx.linear_mem_base = if (m.base_ptr) |p| @intFromPtr(p) else 0;
        vm_ctx.linear_mem_len = m.committed_bytes;
    }
    if (st == .trapped) {
        vm_ctx.trap_code = @intFromEnum(fiber.last_error);
        return 0;
    }
    if (st == .suspended) {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.suspended);
        return 0;
    }
    fiber.state = .ready;
    return if (callee.result_type == .i32) @as(u64, @as(u32, @truncate(fiber.return_value))) else fiber.return_value;
}

fn jitCallDirectBridge(
    vm_ctx: *context_mod.VmCtx,
    func_id: u32,
    args_ptr: [*]const u64,
    arg_count: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const callee = env.resolveFunc(func_id) orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.invalid_function_id);
        return 0;
    };
    return invokeCalleeFromJit(vm_ctx, env, func_id, callee, args_ptr[0..arg_count]);
}

fn jitCallIndirectBridge(
    vm_ctx: *context_mod.VmCtx,
    table_idx: u32,
    args_ptr: [*]const u64,
    arg_count: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    if (table_idx >= env.func_table.len) {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.invalid_function_id);
        return 0;
    }
    const target_fn = env.func_table[table_idx];
    const callee = env.resolveFunc(target_fn) orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.invalid_function_id);
        return 0;
    };
    return invokeCalleeFromJit(vm_ctx, env, target_fn, callee, args_ptr[0..arg_count]);
}

fn jitCallHostBridge(
    vm_ctx: *context_mod.VmCtx,
    host_id: u32,
    args_ptr: [*]const u64,
    arg_count: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const cb = env.host.call_fn orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.host_import_rejected);
        return 0;
    };
    var host_out: u64 = 0;
    switch (cb(env.host.ctx, @truncate(host_id), args_ptr[0..arg_count], &host_out)) {
        .completed => {
            if (env.linear_mem) |m| {
                vm_ctx.linear_mem_base = if (m.base_ptr) |p| @intFromPtr(p) else 0;
                vm_ctx.linear_mem_len = m.committed_bytes;
            }
            return host_out;
        },
        .suspend_fiber, .pushed_frame => {
            vm_ctx.trap_code = @intFromEnum(errors.VmError.suspended);
            return 0;
        },
        .trap => {
            vm_ctx.trap_code = @intFromEnum(errors.VmError.unreachable_trap);
            return 0;
        },
    }
}

fn jitMemCopyBridge(
    vm_ctx: *context_mod.VmCtx,
    dst: u32,
    src: u32,
    len: u32,
) callconv(pal_abi.pal_cc) void {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const slab = env.linear_mem orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.bounds_out_of_range);
        return;
    };
    const err = slab.copyWithin(dst, src, len);
    if (err != .none) vm_ctx.trap_code = @intFromEnum(err);
}

fn jitMemFillBridge(
    vm_ctx: *context_mod.VmCtx,
    dst: u32,
    val: u32,
    len: u32,
) callconv(pal_abi.pal_cc) void {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const slab = env.linear_mem orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.bounds_out_of_range);
        return;
    };
    const err = slab.fill(dst, @truncate(val), len);
    if (err != .none) vm_ctx.trap_code = @intFromEnum(err);
}

fn jitMemGrowBridge(
    vm_ctx: *context_mod.VmCtx,
    delta_pages: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const slab = env.linear_mem orelse return 0xFFFF_FFFF;
    const prev = slab.grow(delta_pages) orelse return 0xFFFF_FFFF;
    vm_ctx.linear_mem_base = if (slab.base_ptr) |p| @intFromPtr(p) else 0;
    vm_ctx.linear_mem_len = slab.committed_bytes;
    return @as(u64, prev);
}

fn jitTlbFillSlowBridge(
    vm_ctx: *context_mod.VmCtx,
    va: u64,
    access_raw: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const ff = env.tlb_fill_fn orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
        return 0;
    };
    const access: soft_tlb_mod.AccessKind = switch (access_raw) {
        1 => .write,
        2 => .exec,
        else => .read,
    };
    return ff(env.tlb_fill_ctx, va, access) orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
        return 0;
    };
}

fn jitTlbLoadSlowBridge(
    vm_ctx: *context_mod.VmCtx,
    va: u64,
    aux: u32,
) callconv(pal_abi.pal_cc) u64 {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const tlb = env.soft_tlb orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
        return 0;
    };
    const width: usize = if ((aux & 0xFF) != 0) @intCast(aux & 0xFF) else 8;
    const is_signed = (aux & 0x100) != 0;
    var tmp: [8]u8 = @splat(0);
    for (0..width) |bi| {
        const bva = va +% bi;
        const haddr = tlb.lookup(bva, .read) orelse
            (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, bva, .read) else null) orelse {
            vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
            return 0;
        };
        const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
        tmp[bi] = p[0];
    }
    const raw64 = std.mem.readInt(u64, &tmp, .little);
    if (!is_signed) return raw64;
    return switch (width) {
        1 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(raw64)))))),
        2 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(raw64)))))),
        4 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw64)))))),
        else => raw64,
    };
}

fn jitTlbStoreSlowBridge(
    vm_ctx: *context_mod.VmCtx,
    va: u64,
    val: u64,
    width_in: u32,
) callconv(pal_abi.pal_cc) void {
    const env: *InterpEnv = @ptrFromInt(vm_ctx.env_ptr);
    const tlb = env.soft_tlb orelse {
        vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
        return;
    };
    const width: usize = if (width_in != 0) @intCast(width_in) else 8;
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp, val, .little);
    for (0..width) |bi| {
        const bva = va +% bi;
        const haddr = tlb.lookup(bva, .write) orelse
            (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, bva, .write) else null) orelse {
            vm_ctx.trap_code = @intFromEnum(errors.VmError.tlb_fault);
            return;
        };
        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
        p[0] = tmp[bi];
    }
}

pub fn buildVmCtx(env: *InterpEnv, out: *context_mod.VmCtx) void {
    if (builtin.cpu.arch == .wasm32) {
        out.* = .{
            .linear_mem_base = if (env.linear_mem) |m| (if (m.base_ptr) |p| @intFromPtr(p) else 0) else 0,
            .linear_mem_len = if (env.linear_mem) |m| m.committed_bytes else 0,
            .safepoint_countdown = if (env.active_fiber) |f| f.budget_remaining else std.math.maxInt(i64),
            .globals_ptr = if (env.globals.len > 0) @intFromPtr(env.globals.ptr) else 0,
            .globals_len = env.globals.len,
            .scratch = &env.jit_scratch,
            .trap_code = 0,
        };
        return;
    }
    if (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64) {
        out.* = .{ .scratch = &env.jit_scratch };
        return;
    }
    if (!env.jit_helpers_ready) {
        env.jit_helpers = .{
            .tlb_fill_slow = @intFromPtr(&jitTlbFillSlowBridge),
            .host_call_bridge = @intFromPtr(&jitCallHostBridge),
            .jit_call_direct = @intFromPtr(&jitCallDirectBridge),
            .jit_call_indirect = @intFromPtr(&jitCallIndirectBridge),
            .jit_mem_copy = @intFromPtr(&jitMemCopyBridge),
            .jit_mem_fill = @intFromPtr(&jitMemFillBridge),
            .jit_mem_grow = @intFromPtr(&jitMemGrowBridge),
            .tlb_load_slow = @intFromPtr(&jitTlbLoadSlowBridge),
            .tlb_store_slow = @intFromPtr(&jitTlbStoreSlowBridge),
        };
        env.jit_helpers_ready = true;
    }
    out.* = .{
        .linear_mem_base = if (env.linear_mem) |m| (if (m.base_ptr) |p| @intFromPtr(p) else 0) else 0,
        .linear_mem_len = if (env.linear_mem) |m| m.committed_bytes else 0,
        .soft_tlb_table = if (env.soft_tlb) |t| @intFromPtr(t.entries.ptr) else 0,
        .soft_tlb_mask = if (env.soft_tlb) |t| t.index_mask else 0,
        .safepoint_countdown = if (env.active_fiber) |f| f.budget_remaining else std.math.maxInt(i64),
        .helpers = &env.jit_helpers,
        .globals_ptr = if (env.globals.len > 0) @intFromPtr(env.globals.ptr) else 0,
        .globals_len = env.globals.len,
        .func_table_ptr = if (env.func_table.len > 0) @intFromPtr(env.func_table.ptr) else 0,
        .func_table_len = env.func_table.len,
        .scratch = &env.jit_scratch,
        .trap_code = 0,
        .env_ptr = @intFromPtr(env),
        .jit_entries_ptr = if (env.jit_entries.len > 0) @intFromPtr(env.jit_entries.ptr) else 0,
        .jit_entries_len = env.jit_entries.len,
    };
}

pub fn tryCallJitWithCtx(
    env: *InterpEnv,
    func_idx: u32,
    callee_const: *const func_mod.SrkFunc,
    args: []const u64,
    existing_ctx: ?*context_mod.VmCtx,
) JitCallOutcome {
    if (builtin.cpu.arch == .wasm32) {
        const compile_fn = env.wasm_jit_compile_fn orelse return .fallback;
        const callee: *func_mod.SrkFunc = @constCast(callee_const);
        if (callee.jit_state == .rejected) return .fallback;
        if (callee.jit_state == .cold) {
            callee.jit_hits +|= 1;
            if (callee.jit_hits < env.jit_threshold) return .fallback;
            const slot = compile_fn(callee_const);
            if (slot == 0) {
                callee.jit_state = .rejected;
                return .fallback;
            }
            callee.jit_entry = slot;
            callee.jit_state = .compiled;
        }
        var local_ctx: context_mod.VmCtx = undefined;
        const vm_ctx: *context_mod.VmCtx = existing_ctx orelse blk: {
            buildVmCtx(env, &local_ctx);
            break :blk &local_ctx;
        };
        vm_ctx.trap_code = 0;
        const WasmJitFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(.c) u64;
        const jit_fn: WasmJitFn = @ptrFromInt(callee.jit_entry);
        const args_ptr: [*]const u64 = if (args.len > 0) args.ptr else @as([*]const u64, @ptrCast(&env.jit_scratch));
        const raw = jit_fn(vm_ctx, args_ptr);
        if (vm_ctx.trap_code != 0) {
            const trap_err: errors.VmError = std.enums.fromInt(errors.VmError, @as(u16, @truncate(vm_ctx.trap_code))) orelse .unreachable_trap;
            return .{ .trap = trap_err };
        }
        return .{ .ok = if (callee.result_type == .i32) @as(u64, @as(u32, @truncate(raw))) else raw };
    }
    if (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64) return .fallback;
    const cache = env.jit_cache orelse return .fallback;
    const callee: *func_mod.SrkFunc = @constCast(callee_const);

    if (callee.jit_state == .rejected) return .fallback;

    if (callee.jit_state == .compiled) {
        if (existing_ctx) |vm_ctx| {
            const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
            const jit_fn: JitCtxFn = @ptrFromInt(callee.jit_entry);
            const args_ptr: [*]const u64 = if (args.len > 0) args.ptr else @as([*]const u64, @ptrCast(&env.jit_scratch));
            const raw = jit_fn(vm_ctx, args_ptr);
            if (vm_ctx.trap_code != 0) {
                const trap_err: errors.VmError = std.enums.fromInt(errors.VmError, @as(u16, @truncate(vm_ctx.trap_code))) orelse .unreachable_trap;
                return .{ .trap = trap_err };
            }
            return .{ .ok = if (callee.result_type == .i32) @as(u64, @as(u32, @truncate(raw))) else raw };
        }
    }

    if (callee.jit_state == .cold) {
        callee.jit_hits +|= 1;
        if (callee.jit_hits < env.jit_threshold) return .fallback;
        const arch: jit_regalloc.TargetArch = if (builtin.cpu.arch == .aarch64) .aarch64 else .x86_64;
        if (!jit_compile.canJitCompileWithCtx(callee, arch)) {
            callee.jit_state = .rejected;
            return .fallback;
        }
        const cres = jit_compile.compileFuncWithCtx(env.arena, callee, arch);
        if (cres.isErr()) {
            callee.jit_state = .rejected;
            return .fallback;
        }
        var compiled = cres.ok;
        defer compiled.deinit(env.arena);
        const entry_addr = cache.install(compiled.code.bytes.items) orelse {
            callee.jit_state = .rejected;
            return .fallback;
        };
        callee.jit_entry = entry_addr;
        callee.jit_state = .compiled;
        if (func_idx < env.jit_entries.len) {
            env.jit_entries[func_idx] = entry_addr;
        }
    }

    if (!env.jit_helpers_ready) {
        env.jit_helpers = .{
            .tlb_fill_slow = @intFromPtr(&jitTlbFillSlowBridge),
            .host_call_bridge = @intFromPtr(&jitCallHostBridge),
            .jit_call_direct = @intFromPtr(&jitCallDirectBridge),
            .jit_call_indirect = @intFromPtr(&jitCallIndirectBridge),
            .jit_mem_copy = @intFromPtr(&jitMemCopyBridge),
            .jit_mem_fill = @intFromPtr(&jitMemFillBridge),
            .jit_mem_grow = @intFromPtr(&jitMemGrowBridge),
            .tlb_load_slow = @intFromPtr(&jitTlbLoadSlowBridge),
            .tlb_store_slow = @intFromPtr(&jitTlbStoreSlowBridge),
        };
        env.jit_helpers_ready = true;
    }
    var local_ctx: context_mod.VmCtx = undefined;
    const vm_ctx: *context_mod.VmCtx = existing_ctx orelse blk: {
        local_ctx = .{
            .linear_mem_base = if (env.linear_mem) |m| (if (m.base_ptr) |p| @intFromPtr(p) else 0) else 0,
            .linear_mem_len = if (env.linear_mem) |m| m.committed_bytes else 0,
            .soft_tlb_table = if (env.soft_tlb) |t| @intFromPtr(t.entries.ptr) else 0,
            .soft_tlb_mask = if (env.soft_tlb) |t| t.index_mask else 0,
            .safepoint_countdown = if (env.active_fiber) |f| f.budget_remaining else std.math.maxInt(i64),
            .helpers = &env.jit_helpers,
            .globals_ptr = if (env.globals.len > 0) @intFromPtr(env.globals.ptr) else 0,
            .globals_len = env.globals.len,
            .func_table_ptr = if (env.func_table.len > 0) @intFromPtr(env.func_table.ptr) else 0,
            .func_table_len = env.func_table.len,
            .scratch = &env.jit_scratch,
            .trap_code = 0,
            .env_ptr = @intFromPtr(env),
            .jit_entries_ptr = if (env.jit_entries.len > 0) @intFromPtr(env.jit_entries.ptr) else 0,
            .jit_entries_len = env.jit_entries.len,
        };
        break :blk &local_ctx;
    };

    const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
    const jit_fn: JitCtxFn = @ptrFromInt(callee.jit_entry);
    const args_ptr: [*]const u64 = if (args.len > 0) args.ptr else @as([*]const u64, @ptrCast(&env.jit_scratch));
    const raw = jit_fn(vm_ctx, args_ptr);
    if (vm_ctx.trap_code != 0) {
        const trap_err: errors.VmError = std.enums.fromInt(errors.VmError, @as(u16, @truncate(vm_ctx.trap_code))) orelse .unreachable_trap;
        return .{ .trap = trap_err };
    }
    return .{ .ok = if (callee.result_type == .i32) @as(u64, @as(u32, @truncate(raw))) else raw };
}

fn tryCallJit(
    env: *InterpEnv,
    func_idx: u32,
    callee_const: *const func_mod.SrkFunc,
    args: []const u64,
) JitCallOutcome {
    return tryCallJitWithCtx(env, func_idx, callee_const, args, null);
}

inline fn asI32(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}

inline fn asU32(v: u64) u32 {
    return @truncate(v);
}

inline fn fromI32(v: i32) u64 {
    return @as(u64, @as(u32, @bitCast(v)));
}

inline fn asF32(v: u64) f32 {
    return @bitCast(@as(u32, @truncate(v)));
}

inline fn fromF32(v: f32) u64 {
    return @as(u64, @as(u32, @bitCast(v)));
}

inline fn asF64(v: u64) f64 {
    return @bitCast(v);
}

inline fn fromF64(v: f64) u64 {
    return @bitCast(v);
}

fn softTrunc(comptime T: type, x: T) T {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const limit: T = if (T == f32) 8388608.0 else 4503599627370496.0; // 2^23 / 2^52
    if (@abs(x) >= limit) return x;
    const iv: i64 = @intFromFloat(x);
    const res: T = @floatFromInt(iv);
    if (res == 0.0 and std.math.signbit(x)) return -0.0;
    return res;
}

fn softFloor(comptime T: type, x: T) T {
    const t = softTrunc(T, x);
    if (t > x) return t - 1.0;
    return t;
}

fn softCeil(comptime T: type, x: T) T {
    const t = softTrunc(T, x);
    if (t < x) return t + 1.0;
    return t;
}

fn softNearest(comptime T: type, x: T) T {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const limit: T = if (T == f32) 8388608.0 else 4503599627370496.0;
    if (@abs(x) >= limit) return x;
    const t = softTrunc(T, x);
    const diff = x - t;
    if (diff > 0.5) return t + 1.0;
    if (diff < -0.5) return t - 1.0;
    if (diff == 0.5 or diff == -0.5) {
        // IEEE-754 round-to-nearest-even
        const iv: i64 = @intFromFloat(t);
        if ((iv & 1) != 0) {
            return if (diff > 0) t + 1.0 else t - 1.0;
        }
    }
    return t;
}

fn trapFiber(fiber: *frame_mod.Fiber, err: errors.VmError) frame_mod.FiberState {
    fiber.state = .trapped;
    fiber.last_error = err;
    return .trapped;
}

/// Runs `fiber` until it completes, traps, suspends on an async `call_host`,
/// or exhausts its cooperative `safepoint_poll` budget.
pub fn runFiber(env: *InterpEnv, fiber: *frame_mod.Fiber) frame_mod.FiberState {
    return runFiberUntil(env, fiber, 0);
}

pub fn runFiberUntil(env: *InterpEnv, fiber: *frame_mod.Fiber, stop_depth: u32) frame_mod.FiberState {
    if (fiber.state != .ready) return fiber.state;

    const prev_fiber = env.active_fiber;
    env.active_fiber = fiber;
    defer env.active_fiber = prev_fiber;

    var arg_scratch: [32]u64 = undefined;

    var frame = fiber.top_frame orelse {
        fiber.state = .completed;
        return .completed;
    };
    var func = frame.func;
    var insts = func.insts.items;

    while (true) {
        if (frame.pc >= insts.len) {
            return trapFiber(fiber, .invalid_srk);
        }

        const idx = frame.pc;
        const inst = insts[idx];
        frame.pc = idx + 1;

        const a0: u64 = if (inst.arg0.isNone()) 0 else frame.slots[inst.arg0.index()];
        const a1: u64 = if (inst.arg1.isNone()) 0 else frame.slots[inst.arg1.index()];

        switch (inst.op) {
            .nop, .block_param => {},

            .const_i32, .const_f32, .func_addr => {
                frame.slots[idx] = @as(u64, inst.aux);
            },
            .const_i64, .const_f64, .const_dyn => {
                frame.slots[idx] = func.const_u64.items[inst.aux];
            },
            .const_v128 => {
                frame.v128_slots[idx] = func.const_v128.items[inst.aux];
            },
            .const_gc_null => {
                frame.slots[idx] = 0;
            },
            .local_get => {
                if (inst.aux >= frame.locals.len) return trapFiber(fiber, .invalid_srk);
                frame.slots[idx] = frame.locals[inst.aux];
            },
            .local_set => {
                if (inst.aux >= frame.locals.len) return trapFiber(fiber, .invalid_srk);
                frame.locals[inst.aux] = a0;
            },
            .global_get => {
                if (inst.aux >= env.globals.len) return trapFiber(fiber, .invalid_srk);
                frame.slots[idx] = env.globals[inst.aux];
            },
            .global_set => {
                if (inst.aux >= env.globals.len) return trapFiber(fiber, .invalid_srk);
                env.globals[inst.aux] = a0;
            },

            // Integer arithmetic
            .add => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) +% asU32(a1))
                else
                    a0 +% a1;
            },
            .sub => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) -% asU32(a1))
                else
                    a0 -% a1;
            },
            .mul => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) *% asU32(a1))
                else
                    a0 *% a1;
            },
            .sdiv => {
                if (inst.ty == .i32) {
                    const rhs = asI32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs = asI32(a0);
                    if (lhs == std.math.minInt(i32) and rhs == -1) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = fromI32(@divTrunc(lhs, rhs));
                } else {
                    const rhs: i64 = @bitCast(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs: i64 = @bitCast(a0);
                    if (lhs == std.math.minInt(i64) and rhs == -1) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = @bitCast(@divTrunc(lhs, rhs));
                }
            },
            .udiv => {
                if (inst.ty == .i32) {
                    const rhs = asU32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = @as(u64, asU32(a0) / rhs);
                } else {
                    if (a1 == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = a0 / a1;
                }
            },
            .srem => {
                if (inst.ty == .i32) {
                    const rhs = asI32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs = asI32(a0);
                    frame.slots[idx] = if (lhs == std.math.minInt(i32) and rhs == -1) 0 else fromI32(@rem(lhs, rhs));
                } else {
                    const rhs: i64 = @bitCast(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs: i64 = @bitCast(a0);
                    frame.slots[idx] = if (lhs == std.math.minInt(i64) and rhs == -1) 0 else @bitCast(@rem(lhs, rhs));
                }
            },
            .urem => {
                if (inst.ty == .i32) {
                    const rhs = asU32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = @as(u64, asU32(a0) % rhs);
                } else {
                    if (a1 == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = a0 % a1;
                }
            },
            .bit_and => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) & asU32(a1)) else a0 & a1;
            },
            .bit_or => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) | asU32(a1)) else a0 | a1;
            },
            .bit_xor => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) ^ asU32(a1)) else a0 ^ a1;
            },
            .shl => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) << @as(u5, @truncate(a1)))
                else
                    a0 << @as(u6, @truncate(a1));
            },
            .shr_u => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) >> @as(u5, @truncate(a1)))
                else
                    a0 >> @as(u6, @truncate(a1));
            },
            .shr_s => {
                frame.slots[idx] = if (inst.ty == .i32)
                    fromI32(asI32(a0) >> @as(u5, @truncate(a1)))
                else
                    @bitCast(@as(i64, @bitCast(a0)) >> @as(u6, @truncate(a1)));
            },
            .rotl => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, std.math.rotl(u32, asU32(a0), @as(u5, @truncate(a1))))
                else
                    std.math.rotl(u64, a0, @as(u6, @truncate(a1)));
            },
            .rotr => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, std.math.rotr(u32, asU32(a0), @as(u5, @truncate(a1))))
                else
                    std.math.rotr(u64, a0, @as(u6, @truncate(a1)));
            },
            .clz => {
                frame.slots[idx] = if (inst.ty == .i32) @clz(asU32(a0)) else @clz(a0);
            },
            .ctz => {
                frame.slots[idx] = if (inst.ty == .i32) @ctz(asU32(a0)) else @ctz(a0);
            },
            .popcnt => {
                frame.slots[idx] = if (inst.ty == .i32) @popCount(asU32(a0)) else @popCount(a0);
            },
            .bswap => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, @byteSwap(asU32(a0))) else @byteSwap(a0);
            },

            // Floating point
            .fadd => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) + asF32(a1)) else fromF64(asF64(a0) + asF64(a1));
            },
            .fsub => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) - asF32(a1)) else fromF64(asF64(a0) - asF64(a1));
            },
            .fmul => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) * asF32(a1)) else fromF64(asF64(a0) * asF64(a1));
            },
            .fdiv => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) / asF32(a1)) else fromF64(asF64(a0) / asF64(a1));
            },
            .fsqrt => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@sqrt(asF32(a0))) else fromF64(@sqrt(asF64(a0)));
            },
            .fneg => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(-asF32(a0)) else fromF64(-asF64(a0));
            },
            .fabs => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@abs(asF32(a0))) else fromF64(@abs(asF64(a0)));
            },
            .fmin => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@min(asF32(a0), asF32(a1))) else fromF64(@min(asF64(a0), asF64(a1)));
            },
            .fmax => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@max(asF32(a0), asF32(a1))) else fromF64(@max(asF64(a0), asF64(a1)));
            },
            .fceil => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(softCeil(f32, asF32(a0))) else fromF64(softCeil(f64, asF64(a0)));
            },
            .ffloor => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(softFloor(f32, asF32(a0))) else fromF64(softFloor(f64, asF64(a0)));
            },
            .ftrunc => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(softTrunc(f32, asF32(a0))) else fromF64(softTrunc(f64, asF64(a0)));
            },
            .fnearest => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(softNearest(f32, asF32(a0))) else fromF64(softNearest(f64, asF64(a0)));
            },
            .fcopysign => {
                if (inst.ty == .f32) {
                    const mag = asU32(a0) & 0x7FFF_FFFF;
                    const sgn = asU32(a1) & 0x8000_0000;
                    frame.slots[idx] = @as(u64, mag | sgn);
                } else {
                    const mag = a0 & 0x7FFF_FFFF_FFFF_FFFF;
                    const sgn = a1 & 0x8000_0000_0000_0000;
                    frame.slots[idx] = mag | sgn;
                }
            },

            // Comparisons & conversions
            .icmp_eq => {
                const ty0 = func.getInst(inst.arg0).ty;
                const eq = if (ty0 == .i32) asU32(a0) == asU32(a1) else a0 == a1;
                frame.slots[idx] = @intFromBool(eq);
            },
            .icmp_ne => {
                const ty0 = func.getInst(inst.arg0).ty;
                const ne = if (ty0 == .i32) asU32(a0) != asU32(a1) else a0 != a1;
                frame.slots[idx] = @intFromBool(ne);
            },
            .icmp_slt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) < asI32(a1) else @as(i64, @bitCast(a0)) < @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sle => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) <= asI32(a1) else @as(i64, @bitCast(a0)) <= @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sgt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) > asI32(a1) else @as(i64, @bitCast(a0)) > @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sge => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) >= asI32(a1) else @as(i64, @bitCast(a0)) >= @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ult => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) < asU32(a1) else a0 < a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ule => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) <= asU32(a1) else a0 <= a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ugt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) > asU32(a1) else a0 > a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_uge => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) >= asU32(a1) else a0 >= a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_eq => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) == asF32(a1) else asF64(a0) == asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_ne => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) != asF32(a1) else asF64(a0) != asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_lt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) < asF32(a1) else asF64(a0) < asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_le => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) <= asF32(a1) else asF64(a0) <= asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_gt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) > asF32(a1) else asF64(a0) > asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .fcmp_ge => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .f32) asF32(a0) >= asF32(a1) else asF64(a0) >= asF64(a1);
                frame.slots[idx] = @intFromBool(res);
            },
            .select => {
                // `aux` holds the 1-based `ValueId` of the condition!
                const cond_id: op_mod.ValueId = @enumFromInt(inst.aux);
                const cond = if (cond_id.isNone()) 0 else asU32(frame.slots[cond_id.index()]);
                frame.slots[idx] = if (cond != 0) a0 else a1;
            },
            .sext => {
                const s: i64 = @as(i64, asI32(a0));
                frame.slots[idx] = @bitCast(s);
            },
            .zext => {
                frame.slots[idx] = @as(u64, asU32(a0));
            },
            .trunc => {
                frame.slots[idx] = @as(u64, asU32(a0));
            },
            .bitcast => {
                frame.slots[idx] = a0;
            },
            .fpromote => {
                frame.slots[idx] = fromF64(@as(f64, asF32(a0)));
            },
            .fdemote => {
                frame.slots[idx] = fromF32(@as(f32, @floatCast(asF64(a0))));
            },
            .fcvt_from_sint => {
                const src_ty = func.getInst(inst.arg0).ty;
                const iv: i64 = if (src_ty == .i32) @as(i64, asI32(a0)) else @bitCast(a0);
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@floatFromInt(iv)) else fromF64(@floatFromInt(iv));
            },
            .fcvt_from_uint => {
                const src_ty = func.getInst(inst.arg0).ty;
                const uv: u64 = if (src_ty == .i32) @as(u64, asU32(a0)) else a0;
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@floatFromInt(uv)) else fromF64(@floatFromInt(uv));
            },
            .fcvt_to_sint => {
                const src_ty = func.getInst(inst.arg0).ty;
                const fv: f64 = if (src_ty == .f32) @as(f64, asF32(a0)) else asF64(a0);
                if (std.math.isNan(fv)) return trapFiber(fiber, .integer_overflow);
                if (inst.ty == .i32) {
                    if (fv < -2147483648.0 or fv >= 2147483648.0) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = fromI32(@intFromFloat(fv));
                } else {
                    if (fv < -9223372036854775808.0 or fv >= 9223372036854775808.0) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = @bitCast(@as(i64, @intFromFloat(fv)));
                }
            },
            .fcvt_to_uint => {
                const src_ty = func.getInst(inst.arg0).ty;
                const fv: f64 = if (src_ty == .f32) @as(f64, asF32(a0)) else asF64(a0);
                if (std.math.isNan(fv) or fv < 0.0) return trapFiber(fiber, .integer_overflow);
                if (inst.ty == .i32) {
                    if (fv >= 4294967296.0) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = @as(u64, @as(u32, @intFromFloat(fv)));
                } else {
                    if (fv >= 18446744073709551616.0) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = @intFromFloat(fv);
                }
            },
            .fcvt_to_sint_sat => {
                const src_ty = func.getInst(inst.arg0).ty;
                const fv: f64 = if (src_ty == .f32) @as(f64, asF32(a0)) else asF64(a0);
                if (std.math.isNan(fv)) {
                    frame.slots[idx] = 0;
                } else if (inst.ty == .i32) {
                    if (fv <= -2147483648.0) {
                        frame.slots[idx] = fromI32(std.math.minInt(i32));
                    } else if (fv >= 2147483647.0) {
                        frame.slots[idx] = fromI32(std.math.maxInt(i32));
                    } else {
                        frame.slots[idx] = fromI32(@intFromFloat(fv));
                    }
                } else {
                    if (fv <= -9223372036854775808.0) {
                        frame.slots[idx] = @bitCast(@as(i64, std.math.minInt(i64)));
                    } else if (fv >= 9223372036854775808.0) {
                        frame.slots[idx] = @bitCast(@as(i64, std.math.maxInt(i64)));
                    } else {
                        frame.slots[idx] = @bitCast(@as(i64, @intFromFloat(fv)));
                    }
                }
            },
            .fcvt_to_uint_sat => {
                const src_ty = func.getInst(inst.arg0).ty;
                const fv: f64 = if (src_ty == .f32) @as(f64, asF32(a0)) else asF64(a0);
                if (std.math.isNan(fv) or fv <= 0.0) {
                    frame.slots[idx] = 0;
                } else if (inst.ty == .i32) {
                    if (fv >= 4294967295.0) {
                        frame.slots[idx] = @as(u64, std.math.maxInt(u32));
                    } else {
                        frame.slots[idx] = @as(u64, @as(u32, @intFromFloat(fv)));
                    }
                } else {
                    if (fv >= 18446744073709551616.0) {
                        frame.slots[idx] = std.math.maxInt(u64);
                    } else {
                        frame.slots[idx] = @intFromFloat(fv);
                    }
                }
            },
            .extend8_s => {
                const b: i8 = @bitCast(@as(u8, @truncate(a0)));
                frame.slots[idx] = if (inst.ty == .i32) fromI32(@as(i32, b)) else @bitCast(@as(i64, b));
            },
            .extend16_s => {
                const h: i16 = @bitCast(@as(u16, @truncate(a0)));
                frame.slots[idx] = if (inst.ty == .i32) fromI32(@as(i32, h)) else @bitCast(@as(i64, h));
            },
            .extend32_s => {
                frame.slots[idx] = @bitCast(@as(i64, asI32(a0)));
            },

            // Boxing & guards
            .box_i32 => {
                frame.slots[idx] = value_mod.DynVal.fromInt32(asI32(a0)).bits;
            },
            .box_f64 => {
                frame.slots[idx] = value_mod.DynVal.fromFloat(asF64(a0)).bits;
            },
            .box_gcref => {
                const ref: value_mod.GcRef = @bitCast(a0);
                frame.slots[idx] = value_mod.DynVal.fromGcRef(ref).bits;
            },
            .unbox_i32 => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asInt32() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = fromI32(v);
            },
            .unbox_f64 => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asFloat() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = fromF64(v);
            },
            .unbox_gcref => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asGcRef() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = @bitCast(v);
            },
            .guard_true => {
                if (a0 == 0) return trapFiber(fiber, .guard_failed);
            },
            .guard_nonnull => {
                if (a0 == 0) return trapFiber(fiber, .guard_failed);
            },
            .guard_bounds => {
                if (a0 >= a1) return trapFiber(fiber, .bounds_out_of_range);
            },

            // Linear memory substrate
            .lin_load => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const addr = a0 +% @as(u64, inst.aux);
                switch (inst.ty) {
                    .i32, .f32 => {
                        const r = slab.loadInt(u32, addr);
                        if (r == .err) return trapFiber(fiber, r.err);
                        frame.slots[idx] = @as(u64, r.ok);
                    },
                    .i64, .f64, .raw_ptr => {
                        const r = slab.loadInt(u64, addr);
                        if (r == .err) return trapFiber(fiber, r.err);
                        frame.slots[idx] = r.ok;
                    },
                    else => return trapFiber(fiber, .type_mismatch),
                }
            },
            .lin_store => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const addr = a0 +% @as(u64, inst.aux);
                const val_ty = func.getInst(inst.arg1).ty;
                const err = switch (val_ty) {
                    .i32, .f32 => slab.storeInt(u32, addr, asU32(a1)),
                    .i64, .f64, .raw_ptr => slab.storeInt(u64, addr, a1),
                    else => errors.VmError.type_mismatch,
                };
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_memory_size => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                frame.slots[idx] = @as(u64, slab.pageCount());
            },
            .lin_memory_grow => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const prev = slab.grow(asU32(a0));
                frame.slots[idx] = if (prev) |p| @as(u64, p) else fromI32(-1);
            },
            .lin_load8_s => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(i8, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = if (inst.ty == .i32) fromI32(@as(i32, r.ok)) else @bitCast(@as(i64, r.ok));
            },
            .lin_load8_u => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(u8, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = @as(u64, r.ok);
            },
            .lin_load16_s => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(i16, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = if (inst.ty == .i32) fromI32(@as(i32, r.ok)) else @bitCast(@as(i64, r.ok));
            },
            .lin_load16_u => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(u16, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = @as(u64, r.ok);
            },
            .lin_load32_s => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(i32, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = @bitCast(@as(i64, r.ok));
            },
            .lin_load32_u => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const r = slab.loadInt(u32, a0 +% @as(u64, inst.aux));
                if (r == .err) return trapFiber(fiber, r.err);
                frame.slots[idx] = @as(u64, r.ok);
            },
            .lin_store8 => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const err = slab.storeInt(u8, a0 +% @as(u64, inst.aux), @truncate(a1));
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_store16 => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const err = slab.storeInt(u16, a0 +% @as(u64, inst.aux), @truncate(a1));
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_store32 => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const err = slab.storeInt(u32, a0 +% @as(u64, inst.aux), asU32(a1));
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_memory_copy => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                const len_v = if (len_id.isNone()) 0 else asU32(frame.slots[len_id.index()]);
                const err = slab.copyWithin(asU32(a0), asU32(a1), len_v);
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_memory_fill => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                const len_v = if (len_id.isNone()) 0 else asU32(frame.slots[len_id.index()]);
                const err = slab.fill(asU32(a0), @truncate(a1), len_v);
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_atomic_rmw => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const off = a0 +% @as(u64, inst.aux >> 8);
                const rmw_op: u8 = @truncate(inst.aux);
                if (inst.ty == .i32) {
                    const old_res = slab.loadInt(u32, off);
                    if (old_res.isErr()) return trapFiber(fiber, old_res.err);
                    const old = old_res.ok;
                    const rhs = asU32(a1);
                    const next: u32 = switch (rmw_op) {
                        0 => old +% rhs,
                        1 => old -% rhs,
                        2 => old & rhs,
                        3 => old | rhs,
                        4 => old ^ rhs,
                        5 => rhs,
                        else => return trapFiber(fiber, .invalid_srk),
                    };
                    const err = slab.storeInt(u32, off, next);
                    if (err != .none) return trapFiber(fiber, err);
                    frame.slots[idx] = old;
                } else {
                    const old_res = slab.loadInt(u64, off);
                    if (old_res.isErr()) return trapFiber(fiber, old_res.err);
                    const old = old_res.ok;
                    const next: u64 = switch (rmw_op) {
                        0 => old +% a1,
                        1 => old -% a1,
                        2 => old & a1,
                        3 => old | a1,
                        4 => old ^ a1,
                        5 => a1,
                        else => return trapFiber(fiber, .invalid_srk),
                    };
                    const err = slab.storeInt(u64, off, next);
                    if (err != .none) return trapFiber(fiber, err);
                    frame.slots[idx] = old;
                }
            },
            .lin_atomic_cmpxchg => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const repl_id: op_mod.ValueId = @enumFromInt(inst.aux);
                const repl = if (repl_id.isNone()) 0 else frame.slots[repl_id.index()];
                if (inst.ty == .i32) {
                    const old_res = slab.loadInt(u32, a0);
                    if (old_res.isErr()) return trapFiber(fiber, old_res.err);
                    const old = old_res.ok;
                    if (old == asU32(a1)) {
                        const err = slab.storeInt(u32, a0, asU32(repl));
                        if (err != .none) return trapFiber(fiber, err);
                    }
                    frame.slots[idx] = old;
                } else {
                    const old_res = slab.loadInt(u64, a0);
                    if (old_res.isErr()) return trapFiber(fiber, old_res.err);
                    const old = old_res.ok;
                    if (old == a1) {
                        const err = slab.storeInt(u64, a0, repl);
                        if (err != .none) return trapFiber(fiber, err);
                    }
                    frame.slots[idx] = old;
                }
            },
            .tlb_load => {
                const tlb = env.soft_tlb orelse return trapFiber(fiber, .tlb_fault);
                const width: usize = if ((inst.aux & 0xFF) != 0) @intCast(inst.aux & 0xFF) else (if (inst.ty == .i32 or inst.ty == .f32) 4 else 8);
                const is_signed = (inst.aux & 0x100) != 0;
                const va = a0;
                var tmp: [8]u8 = @splat(0);
                // Fast path: within a single 4 KiB page.
                if ((va & 0xFFF) + width <= 4096) {
                    const haddr = tlb.lookup(va, .read) orelse
                        (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, va, .read) else null) orelse
                        return trapFiber(fiber, .tlb_fault);
                    const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
                    @memcpy(tmp[0..width], p[0..width]);
                } else {
                    for (0..width) |bi| {
                        const bva = va +% bi;
                        const haddr = tlb.lookup(bva, .read) orelse
                            (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, bva, .read) else null) orelse
                            return trapFiber(fiber, .tlb_fault);
                        const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
                        tmp[bi] = p[0];
                    }
                }
                const raw64 = std.mem.readInt(u64, &tmp, .little);
                frame.slots[idx] = if (!is_signed) raw64 else switch (width) {
                    1 => @bitCast(@as(i64, @as(i8, @bitCast(tmp[0])))),
                    2 => @bitCast(@as(i64, std.mem.readInt(i16, tmp[0..2], .little))),
                    4 => @bitCast(@as(i64, std.mem.readInt(i32, tmp[0..4], .little))),
                    else => raw64,
                };
            },
            .tlb_store => {
                const tlb = env.soft_tlb orelse return trapFiber(fiber, .tlb_fault);
                const val_ty = func.getInst(inst.arg1).ty;
                const width: usize = if ((inst.aux & 0xFF) != 0) @intCast(inst.aux & 0xFF) else (if (val_ty == .i32 or val_ty == .f32) 4 else 8);
                const va = a0;
                var tmp: [8]u8 = undefined;
                std.mem.writeInt(u64, &tmp, a1, .little);
                if ((va & 0xFFF) + width <= 4096) {
                    const haddr = tlb.lookup(va, .write) orelse
                        (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, va, .write) else null) orelse
                        return trapFiber(fiber, .tlb_fault);
                    const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
                    @memcpy(p[0..width], tmp[0..width]);
                } else {
                    for (0..width) |bi| {
                        const bva = va +% bi;
                        const haddr = tlb.lookup(bva, .write) orelse
                            (if (env.tlb_fill_fn) |ff| ff(env.tlb_fill_ctx, bva, .write) else null) orelse
                            return trapFiber(fiber, .tlb_fault);
                        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
                        p[0] = tmp[bi];
                    }
                }
            },
            .tlb_ic_ivau => {
                if (env.soft_tlb) |tlb| tlb.invalidatePage(a0);
            },

            // Managed Heap GC & Inline Caches
            .guard_shape => {
                const heap = env.gc_heap orelse return trapFiber(fiber, .guard_failed);
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const ref = dv.asGcRef() orelse return trapFiber(fiber, .guard_failed);
                const hdr = heap.headerPtr(ref) orelse return trapFiber(fiber, .guard_failed);
                if (hdr.shape_or_type != inst.aux) return trapFiber(fiber, .guard_failed);
            },
            .gc_alloc => {
                const heap = env.gc_heap orelse return trapFiber(fiber, .gc_heap_exhausted);
                const cap: u16 = @intCast(@max(inst.aux, 4));
                const ref = heap.allocObject(@as(usize, cap) * @sizeOf(value_mod.DynVal), .shape_obj, 0, cap) orelse
                    return trapFiber(fiber, .gc_heap_exhausted);
                if (heap.payloadBytes(ref)) |raw| {
                    const slots_ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
                    for (0..cap) |si| slots_ptr[si] = value_mod.DynVal.undefined_val;
                }
                frame.slots[idx] = value_mod.DynVal.fromGcRef(ref).bits;
            },
            .gc_alloc_array => {
                const heap = env.gc_heap orelse return trapFiber(fiber, .gc_heap_exhausted);
                const count: u16 = @intCast(@min(asU32(a0), 65535));
                const ref = heap.allocObject(@as(usize, count) * @sizeOf(value_mod.DynVal), .dyn_array, 0, count) orelse
                    return trapFiber(fiber, .gc_heap_exhausted);
                if (heap.payloadBytes(ref)) |raw| {
                    const slots_ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
                    for (0..count) |si| slots_ptr[si] = value_mod.DynVal.undefined_val;
                }
                frame.slots[idx] = value_mod.DynVal.fromGcRef(ref).bits;
            },
            .gc_load_field => {
                const heap = env.gc_heap orelse return trapFiber(fiber, .type_mismatch);
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const ref = dv.asGcRef() orelse return trapFiber(fiber, .type_mismatch);
                const hdr = heap.headerPtr(ref) orelse return trapFiber(fiber, .type_mismatch);
                if (inst.aux >= hdr.slot_count) return trapFiber(fiber, .bounds_out_of_range);
                const raw = heap.payloadBytes(ref) orelse return trapFiber(fiber, .type_mismatch);
                const slots_ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
                frame.slots[idx] = slots_ptr[inst.aux].bits;
            },
            .gc_store_field => {
                const heap = env.gc_heap orelse return trapFiber(fiber, .type_mismatch);
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const ref = dv.asGcRef() orelse return trapFiber(fiber, .type_mismatch);
                const hdr = heap.headerPtr(ref) orelse return trapFiber(fiber, .type_mismatch);
                if (inst.aux >= hdr.slot_count) return trapFiber(fiber, .bounds_out_of_range);
                const raw = heap.payloadBytes(ref) orelse return trapFiber(fiber, .type_mismatch);
                const slots_ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
                const val_dv: value_mod.DynVal = .{ .bits = a1 };
                slots_ptr[inst.aux] = val_dv;
                gc_barrier_mod.barrierDynVal(heap, env.arena, ref, val_dv);
            },
            .gc_barrier => {
                if (env.gc_heap) |heap| {
                    const parent_dv: value_mod.DynVal = .{ .bits = a0 };
                    if (parent_dv.asGcRef()) |pref| {
                        gc_barrier_mod.barrierDynVal(heap, env.arena, pref, .{ .bits = a1 });
                    }
                }
            },
            .ic_get_prop => {
                const cb = env.ic_get_prop_fn orelse return trapFiber(fiber, .unimplemented);
                frame.slots[idx] = cb(env.ic_ctx, a0, inst.aux);
            },
            .ic_set_prop => {
                const cb = env.ic_set_prop_fn orelse return trapFiber(fiber, .unimplemented);
                if (!cb(env.ic_ctx, a0, inst.aux, a1)) return trapFiber(fiber, .gc_heap_exhausted);
            },

            // Control flow & safepoints (with atomic SSA block-arg parallel copies)
            .br => {
                if (inst.flags.has_edge_args) {
                    const es = func.edge_spans.items[inst.aux];
                    const target_idx = es.target_block;
                    if (target_idx >= func.blocks.items.len) return trapFiber(fiber, .invalid_srk);
                    const tgt_blk = func.blocks.items[target_idx];
                    if (es.count > arg_scratch.len or es.count > tgt_blk.param_count) return trapFiber(fiber, .invalid_srk);
                    for (0..es.count) |i| {
                        arg_scratch[i] = frame.slots[func.arg_pool.items[es.start + i].index()];
                    }
                    for (0..es.count) |i| {
                        frame.slots[tgt_blk.param_start + i] = arg_scratch[i];
                    }
                    if (target_idx <= frame.block_idx and func.jit_state == .cold) {
                        @constCast(func).jit_hits +|= 1;
                    }
                    frame.block_idx = target_idx;
                    frame.pc = tgt_blk.first_inst;
                } else {
                    const target_idx = inst.aux;
                    if (target_idx >= func.blocks.items.len) return trapFiber(fiber, .invalid_srk);
                    if (target_idx <= frame.block_idx and func.jit_state == .cold) {
                        @constCast(func).jit_hits +|= 1;
                    }
                    frame.block_idx = target_idx;
                    frame.pc = func.blocks.items[target_idx].first_inst;
                }
            },
            .br_if => {
                const blk = func.blocks.items[frame.block_idx];
                const take_true = asU32(a0) != 0;
                const target = if (take_true) blk.succ0 else blk.succ1;
                if (target.isNone() or target.index() >= func.blocks.items.len) {
                    return trapFiber(fiber, .invalid_srk);
                }
                const tgt_blk = func.blocks.items[target.index()];
                if (take_true and inst.flags.has_edge_args) {
                    const es = func.edge_spans.items[inst.aux];
                    if (es.count > arg_scratch.len or es.count > tgt_blk.param_count) return trapFiber(fiber, .invalid_srk);
                    for (0..es.count) |i| {
                        arg_scratch[i] = frame.slots[func.arg_pool.items[es.start + i].index()];
                    }
                    for (0..es.count) |i| {
                        frame.slots[tgt_blk.param_start + i] = arg_scratch[i];
                    }
                }
                if (target.index() <= frame.block_idx and func.jit_state == .cold) {
                    @constCast(func).jit_hits +|= 1;
                }
                frame.block_idx = target.index();
                frame.pc = tgt_blk.first_inst;
            },
            .br_table => {
                const tbl = func.br_tables.items[inst.aux];
                const sel = asU32(a0);
                const target_idx = if (sel < tbl.count)
                    func.br_targets.items[tbl.start + sel]
                else
                    tbl.default_target;
                if (target_idx >= func.blocks.items.len) return trapFiber(fiber, .invalid_srk);
                frame.block_idx = target_idx;
                frame.pc = func.blocks.items[target_idx].first_inst;
            },
            .call_indirect => {
                const span = func.call_spans.items[inst.aux];
                const tbl_idx = asU32(a0);
                if (tbl_idx >= env.func_table.len) return trapFiber(fiber, .invalid_function_id);
                const target_fn = env.func_table[tbl_idx];
                const callee = env.resolveFunc(target_fn) orelse return trapFiber(fiber, .invalid_function_id);
                if (span.count > arg_scratch.len) return trapFiber(fiber, .invalid_srk);
                for (0..span.count) |i| {
                    const arg_v = func.arg_pool.items[span.start + i];
                    arg_scratch[i] = frame.slots[arg_v.index()];
                }
                switch (tryCallJit(env, target_fn, callee, arg_scratch[0..span.count])) {
                    .ok => |jit_out| {
                        if (!inst.ty.isVoid()) frame.slots[idx] = jit_out;
                    },
                    .trap => |trap_err| return trapFiber(fiber, trap_err),
                    .fallback => {
                        const err = fiber.pushFrame(
                            env.arena,
                            callee,
                            arg_scratch[0..span.count],
                            idx,
                            !inst.ty.isVoid(),
                        );
                        if (err != .none) return trapFiber(fiber, err);
                        frame = fiber.top_frame.?;
                        func = frame.func;
                        insts = func.insts.items;
                    },
                }
            },
            .call => {
                const span = func.call_spans.items[inst.aux];
                const callee = env.resolveFunc(span.target_id) orelse return trapFiber(fiber, .invalid_function_id);
                if (span.count > arg_scratch.len) return trapFiber(fiber, .invalid_srk);
                for (0..span.count) |i| {
                    const arg_v = func.arg_pool.items[span.start + i];
                    arg_scratch[i] = frame.slots[arg_v.index()];
                }
                switch (tryCallJit(env, span.target_id, callee, arg_scratch[0..span.count])) {
                    .ok => |jit_out| {
                        if (!inst.ty.isVoid()) frame.slots[idx] = jit_out;
                    },
                    .trap => |trap_err| return trapFiber(fiber, trap_err),
                    .fallback => {
                        const err = fiber.pushFrame(
                            env.arena,
                            callee,
                            arg_scratch[0..span.count],
                            idx,
                            !inst.ty.isVoid(),
                        );
                        if (err != .none) return trapFiber(fiber, err);
                        frame = fiber.top_frame.?;
                        func = frame.func;
                        insts = func.insts.items;
                    },
                }
            },
            .call_host => {
                const span = func.call_spans.items[inst.aux];
                if (span.count > arg_scratch.len) return trapFiber(fiber, .invalid_srk);
                for (0..span.count) |i| {
                    const arg_v = func.arg_pool.items[span.start + i];
                    arg_scratch[i] = frame.slots[arg_v.index()];
                }
                const cb = env.host.call_fn orelse return trapFiber(fiber, .host_import_rejected);
                var host_out: u64 = 0;
                switch (cb(env.host.ctx, span.target_id, arg_scratch[0..span.count], &host_out)) {
                    .completed => {
                        if (fiber.top_frame != frame) {
                            if (fiber.call_depth <= stop_depth) {
                                fiber.state = .completed;
                                fiber.last_error = .none;
                                return .completed;
                            }
                            frame = fiber.top_frame orelse return .completed;
                            func = frame.func;
                            insts = func.insts.items;
                            continue;
                        }
                        if (!inst.ty.isVoid()) frame.slots[idx] = host_out;
                    },
                    .suspend_fiber => {
                        // Frame `pc` already points to `idx + 1`; unwind immediately!
                        fiber.state = .suspended;
                        fiber.last_error = .suspended;
                        fiber.suspend_reason = span.target_id;
                        return .suspended;
                    },
                    .pushed_frame => {
                        frame = fiber.top_frame orelse return trapFiber(fiber, .invalid_srk);
                        func = frame.func;
                        insts = func.insts.items;
                        continue;
                    },
                    .trap => return trapFiber(fiber, .unreachable_trap),
                }
            },
            .safepoint_poll => {
                fiber.budget_remaining -= 1;
                if (fiber.budget_remaining <= 0) {
                    fiber.state = .suspended;
                    fiber.last_error = .suspended;
                    fiber.suspend_reason = 0xFFFF;
                    return .suspended;
                }
            },
            .ret => {
                var ret_val: u64 = if (inst.arg0.isNone()) 0 else a0;
                const ret_slot = frame.return_slot;
                const has_ret = frame.has_return_slot;
                const pop_ud = frame.user_data;
                if (pop_ud != 0) {
                    if (env.on_frame_pop_fn) |pop_fn| {
                        pop_fn(env.on_frame_pop_ctx, pop_ud, &ret_val);
                    }
                }
                const prev = fiber.popFrame(env.arena);
                if (fiber.call_depth == stop_depth) {
                    fiber.return_value = ret_val;
                    fiber.state = .completed;
                    fiber.last_error = .none;
                    return .completed;
                }
                if (prev) |caller| {
                    if (has_ret) caller.slots[ret_slot] = ret_val;
                    frame = caller;
                    func = frame.func;
                    insts = func.insts.items;
                } else {
                    fiber.return_value = ret_val;
                    fiber.state = .completed;
                    fiber.last_error = .none;
                    return .completed;
                }
            },
            .trap => return trapFiber(fiber, .unreachable_trap),

            else => return trapFiber(fiber, .unimplemented),
        }
    }
}

test "Cold Interpreter executes linear memory ops, nested calls, and async host suspension" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var slab = linear_slab.LinearSlab.init(linear_slab.TestSlabBacking.vtable(), 1, 2).?;
    defer slab.deinit();

    // Callee (id 0): stores arg0 at linear[0], calls async host(7, arg0), adds linear[0] + host_result.
    var callee: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .result_type = .i32 };
    defer callee.deinit(&arena);
    const cb0 = callee.createBlock(&arena).?;
    const cp0 = callee.emitBlockParam(&arena, cb0, .i32).?;
    const c_zero = callee.emitConstI32(&arena, cb0, 0).?;
    _ = callee.appendInst(&arena, cb0, .{
        .op = .lin_store,
        .ty = .void,
        .flags = op_mod.Opcode.lin_store.defaultFlags(),
        .arg0 = c_zero,
        .arg1 = cp0,
        .aux = 16,
    }).?;
    const host_val = callee.emitCallHost(&arena, cb0, 7, .i32, &.{cp0}).?;
    const loaded = callee.appendInst(&arena, cb0, .{
        .op = .lin_load,
        .ty = .i32,
        .flags = op_mod.Opcode.lin_load.defaultFlags(),
        .arg0 = c_zero,
        .aux = 16,
    }).?;
    const sum = callee.emitBinary(&arena, cb0, .add, .i32, host_val, loaded).?;
    _ = callee.emitRet(&arena, cb0, sum).?;

    // Caller (id 1): calls callee(30) and adds 12.
    var caller: func_mod.SrkFunc = .{ .id = 1, .param_count = 0, .result_type = .i32 };
    defer caller.deinit(&arena);
    const mb0 = caller.createBlock(&arena).?;
    const c30 = caller.emitConstI32(&arena, mb0, 30).?;
    const span_idx: u32 = @intCast(caller.call_spans.items.len);
    const arg_start: u32 = @intCast(caller.arg_pool.items.len);
    try std.testing.expect(caller.arg_pool.append(&arena, c30));
    try std.testing.expect(caller.call_spans.append(&arena, .{ .start = arg_start, .count = 1, .target_id = 0 }));
    const call_res = caller.appendInst(&arena, mb0, .{
        .op = .call,
        .ty = .i32,
        .flags = op_mod.Opcode.call.defaultFlags(),
        .aux = span_idx,
    }).?;
    const c12 = caller.emitConstI32(&arena, mb0, 12).?;
    const final = caller.emitBinary(&arena, mb0, .add, .i32, call_res, c12).?;
    _ = caller.emitRet(&arena, mb0, final).?;

    const HostState = struct {
        seen_arg: u64 = 0,
        fn onHostCall(ctx: ?*anyopaque, host_id: u16, args: []const u64, _: *u64) HostCallOutcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            if (host_id == 7) {
                st.seen_arg = args[0];
                return .suspend_fiber;
            }
            return .trap;
        }
    };
    var host_state: HostState = .{};

    const funcs = [_]*const func_mod.SrkFunc{ &callee, &caller };
    var env: InterpEnv = .{
        .arena = &arena,
        .funcs = &funcs,
        .linear_mem = &slab,
        .host = .{ .ctx = &host_state, .call_fn = HostState.onHostCall },
    };

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &caller, &.{}, 0, false));

    // First run suspends deep inside callee on host_id == 7.
    try std.testing.expectEqual(frame_mod.FiberState.suspended, runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 30), host_state.seen_arg);
    try std.testing.expectEqual(@as(u32, 2), fiber.call_depth);

    // Resume asynchronously with host result 100 -> 100 + 30 + 12 = 142.
    try std.testing.expectEqual(errors.VmError.none, fiber.resumeWithHostResult(100));
    try std.testing.expectEqual(frame_mod.FiberState.completed, runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 142), fiber.return_value);
    try std.testing.expectEqual(@as(u32, 0), fiber.call_depth);
}

test "JIT trap propagates directly without duplicating side effects in Cold Interpreter" {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .aarch64) return;

    const WinK32 = struct {
        extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]u8;
        extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;
        extern "kernel32" fn VirtualProtect(*anyopaque, usize, u32, *u32) callconv(.winapi) i32;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
        extern "kernel32" fn FlushInstructionCache(*anyopaque, *const anyopaque, usize) callconv(.winapi) i32;

        fn allocRw(_: ?*anyopaque, size: usize) ?[*]u8 {
            return VirtualAlloc(null, size, 0x3000, 0x04);
        }
        fn protectRw(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
            var old: u32 = 0;
            return VirtualProtect(ptr, size, 0x04, &old) != 0;
        }
        fn protectRx(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
            var old: u32 = 0;
            return VirtualProtect(ptr, size, 0x20, &old) != 0;
        }
        fn flushIcache(_: ?*anyopaque, ptr: [*]const u8, size: usize) void {
            _ = FlushInstructionCache(GetCurrentProcess(), ptr, size);
        }
        fn freeMem(_: ?*anyopaque, ptr: [*]u8, _: usize) void {
            _ = VirtualFree(ptr, 0, 0x8000);
        }
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var slab = linear_slab.LinearSlab.init(linear_slab.TestSlabBacking.vtable(), 1, 4).?;
    defer slab.deinit();

    var jit_cache = jit_code_cache.JitCodeCache.init(.{
        .ctx = null,
        .alloc_rw_fn = WinK32.allocRw,
        .protect_rw_fn = WinK32.protectRw,
        .protect_rx_fn = WinK32.protectRx,
        .flush_icache_fn = WinK32.flushIcache,
        .free_fn = WinK32.freeMem,
    });
    defer jit_cache.deinit();

    // Callee: increments linear[0] by 1, then writes out of bounds at 0x20000 (128KB > 64KB).
    var callee: func_mod.SrkFunc = .{ .id = 0, .param_count = 0, .local_count = 0, .result_type = .void };
    defer callee.deinit(&arena);
    const cb0 = callee.createBlock(&arena).?;
    const addr0 = callee.emitConstI32(&arena, cb0, 0).?;
    const cur = callee.appendInst(&arena, cb0, .{ .op = .lin_load, .ty = .i32, .flags = op_mod.Opcode.lin_load.defaultFlags(), .arg0 = addr0, .aux = 0 }).?;
    const one = callee.emitConstI32(&arena, cb0, 1).?;
    const next = callee.emitBinary(&arena, cb0, .add, .i32, cur, one).?;
    _ = callee.appendInst(&arena, cb0, .{ .op = .lin_store, .ty = .void, .flags = op_mod.Opcode.lin_store.defaultFlags(), .arg0 = addr0, .arg1 = next, .aux = 0 }).?;
    const oob_addr = callee.emitConstI32(&arena, cb0, 0x20000).?;
    _ = callee.appendInst(&arena, cb0, .{ .op = .lin_store, .ty = .void, .flags = op_mod.Opcode.lin_store.defaultFlags(), .arg0 = oob_addr, .arg1 = next, .aux = 0 }).?;
    _ = callee.emitRet(&arena, cb0, .none).?;

    // Caller: calls callee once.
    var caller: func_mod.SrkFunc = .{ .id = 1, .param_count = 0, .local_count = 0, .result_type = .void };
    defer caller.deinit(&arena);
    const mb0 = caller.createBlock(&arena).?;
    const span_idx: u32 = @intCast(caller.call_spans.items.len);
    try std.testing.expect(caller.call_spans.append(&arena, .{ .start = 0, .count = 0, .target_id = 0 }));
    _ = caller.appendInst(&arena, mb0, .{ .op = .call, .ty = .void, .flags = op_mod.Opcode.call.defaultFlags(), .aux = span_idx }).?;
    _ = caller.emitRet(&arena, mb0, .none).?;

    const funcs = [_]*const func_mod.SrkFunc{ &callee, &caller };
    var env: InterpEnv = .{
        .arena = &arena,
        .funcs = &funcs,
        .linear_mem = &slab,
        .jit_cache = &jit_cache,
        .jit_threshold = 1,
    };

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &caller, &.{}, 0, false));

    try std.testing.expectEqual(frame_mod.FiberState.trapped, runFiber(&env, &fiber));
    try std.testing.expectEqual(errors.VmError.bounds_out_of_range, fiber.last_error);
    // Side effect before the OOB trap must have executed exactly once, not twice!
    const mem = slab.base_ptr.?[0..slab.committed_bytes];
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, mem[0..4], .little));
}

test "JIT caller invokes .call and .call_indirect preserving live values across calls" {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .aarch64) return;

    const WinK32 = struct {
        extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]u8;
        extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;
        extern "kernel32" fn VirtualProtect(*anyopaque, usize, u32, *u32) callconv(.winapi) i32;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
        extern "kernel32" fn FlushInstructionCache(*anyopaque, *const anyopaque, usize) callconv(.winapi) i32;

        fn allocRw(_: ?*anyopaque, size: usize) ?[*]u8 {
            return VirtualAlloc(null, size, 0x3000, 0x04);
        }
        fn protectRw(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
            var old: u32 = 0;
            return VirtualProtect(ptr, size, 0x04, &old) != 0;
        }
        fn protectRx(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
            var old: u32 = 0;
            return VirtualProtect(ptr, size, 0x20, &old) != 0;
        }
        fn flushIcache(_: ?*anyopaque, ptr: [*]const u8, size: usize) void {
            _ = FlushInstructionCache(GetCurrentProcess(), ptr, size);
        }
        fn freeMem(_: ?*anyopaque, ptr: [*]u8, _: usize) void {
            _ = VirtualFree(ptr, 0, 0x8000);
        }
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var jit_cache = jit_code_cache.JitCodeCache.init(.{
        .ctx = null,
        .alloc_rw_fn = WinK32.allocRw,
        .protect_rw_fn = WinK32.protectRw,
        .protect_rx_fn = WinK32.protectRx,
        .flush_icache_fn = WinK32.flushIcache,
        .free_fn = WinK32.freeMem,
    });
    defer jit_cache.deinit();

    // func 0: double(x) = x + x
    var f_dbl: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .local_count = 1, .result_type = .i32 };
    defer f_dbl.deinit(&arena);
    const db0 = f_dbl.createBlock(&arena).?;
    const dx = f_dbl.emitBlockParam(&arena, db0, .i32).?;
    const d2 = f_dbl.emitBinary(&arena, db0, .add, .i32, dx, dx).?;
    _ = f_dbl.emitRet(&arena, db0, d2).?;

    // func 1 (JIT'd!): compute(a, b) = (a + 10) + double(b) + call_indirect(0, a)
    var f_comp: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f_comp.deinit(&arena);
    const cb0 = f_comp.createBlock(&arena).?;
    const ca = f_comp.emitBlockParam(&arena, cb0, .i32).?;
    const cb = f_comp.emitBlockParam(&arena, cb0, .i32).?;
    const c10 = f_comp.emitConstI32(&arena, cb0, 10).?;
    const live_val = f_comp.emitBinary(&arena, cb0, .add, .i32, ca, c10).?; // must survive both calls!
    const s0_start: u32 = @intCast(f_comp.arg_pool.items.len);
    try std.testing.expect(f_comp.arg_pool.append(&arena, cb));
    const s0_idx: u32 = @intCast(f_comp.call_spans.items.len);
    try std.testing.expect(f_comp.call_spans.append(&arena, .{ .start = s0_start, .count = 1, .target_id = 0 }));
    const r1 = f_comp.appendInst(&arena, cb0, .{ .op = .call, .ty = .i32, .flags = op_mod.Opcode.call.defaultFlags(), .aux = s0_idx }).?;
    const c0 = f_comp.emitConstI32(&arena, cb0, 0).?;
    const s1_start: u32 = @intCast(f_comp.arg_pool.items.len);
    try std.testing.expect(f_comp.arg_pool.append(&arena, ca));
    const s1_idx: u32 = @intCast(f_comp.call_spans.items.len);
    try std.testing.expect(f_comp.call_spans.append(&arena, .{ .start = s1_start, .count = 1, .target_id = 0 }));
    const r2 = f_comp.appendInst(&arena, cb0, .{ .op = .call_indirect, .ty = .i32, .flags = op_mod.Opcode.call_indirect.defaultFlags(), .arg0 = c0, .aux = s1_idx }).?;
    const sum1 = f_comp.emitBinary(&arena, cb0, .add, .i32, live_val, r1).?;
    const sum2 = f_comp.emitBinary(&arena, cb0, .add, .i32, sum1, r2).?;
    _ = f_comp.emitRet(&arena, cb0, sum2).?;

    // func 2 (wrapper): calls func 1(7, 5) -> (7+10) + 10 + 14 = 41
    var f_main: func_mod.SrkFunc = .{ .id = 2, .param_count = 0, .local_count = 0, .result_type = .i32 };
    defer f_main.deinit(&arena);
    const mb0 = f_main.createBlock(&arena).?;
    const c7 = f_main.emitConstI32(&arena, mb0, 7).?;
    const c5 = f_main.emitConstI32(&arena, mb0, 5).?;
    const m_start: u32 = @intCast(f_main.arg_pool.items.len);
    try std.testing.expect(f_main.arg_pool.append(&arena, c7));
    try std.testing.expect(f_main.arg_pool.append(&arena, c5));
    const m_idx: u32 = @intCast(f_main.call_spans.items.len);
    try std.testing.expect(f_main.call_spans.append(&arena, .{ .start = m_start, .count = 2, .target_id = 1 }));
    const mr = f_main.appendInst(&arena, mb0, .{ .op = .call, .ty = .i32, .flags = op_mod.Opcode.call.defaultFlags(), .aux = m_idx }).?;
    _ = f_main.emitRet(&arena, mb0, mr).?;

    const funcs = [_]*const func_mod.SrkFunc{ &f_dbl, &f_comp, &f_main };
    const tbl = [_]u32{0};
    var env: InterpEnv = .{
        .arena = &arena,
        .funcs = &funcs,
        .func_table = &tbl,
        .jit_cache = &jit_cache,
        .jit_threshold = 1,
    };

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &f_main, &.{}, 0, false));
    try std.testing.expectEqual(frame_mod.FiberState.completed, runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 41), fiber.return_value);
    try std.testing.expectEqual(func_mod.JitState.compiled, f_comp.jit_state);
    try std.testing.expectEqual(func_mod.JitState.compiled, f_dbl.jit_state);
}
