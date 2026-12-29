//! Freestanding runtime context, pinned VM register struct (`VmCtx`), and
//! runtime-populated `VmHelpers` table for zero-relocation native JIT calls.

const builtin = @import("builtin");
const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("arena.zig");

/// Runtime-populated native stub addresses. Populated once on cold boot via
/// PC-relative `lea`/`adr` so emitted JIT code calls helpers indirectly
/// through `VmCtx.helpers` with zero link-time relocations.
pub const VmHelpers = extern struct {
    deopt_or_suspend: usize = 0,
    gc_alloc_slow: usize = 0,
    gc_barrier_slow: usize = 0,
    tlb_fill_slow: usize = 0,
    ic_get_prop_slow: usize = 0,
    ic_set_prop_slow: usize = 0,
    ic_call_dyn_slow: usize = 0,
    host_call_bridge: usize = 0,
    safepoint_poll_slow: usize = 0,
    trap_handler: usize = 0,
    jit_call_direct: usize = 0,
    jit_call_indirect: usize = 0,
    jit_mem_copy: usize = 0,
    jit_mem_fill: usize = 0,
    jit_mem_grow: usize = 0,
    tlb_load_slow: usize = 0,
    tlb_store_slow: usize = 0,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@offsetOf(VmHelpers, "host_call_bridge") != 56) @compileError("host_call_bridge must be at offset 56");
        if (@offsetOf(VmHelpers, "jit_call_direct") != 80) @compileError("jit_call_direct must be at offset 80");
        if (@offsetOf(VmHelpers, "jit_call_indirect") != 88) @compileError("jit_call_indirect must be at offset 88");
        if (@offsetOf(VmHelpers, "jit_mem_copy") != 96) @compileError("jit_mem_copy must be at offset 96");
        if (@offsetOf(VmHelpers, "jit_mem_fill") != 104) @compileError("jit_mem_fill must be at offset 104");
        if (@offsetOf(VmHelpers, "jit_mem_grow") != 112) @compileError("jit_mem_grow must be at offset 112");
    }
}

/// Scratch save area populated by the shared deopt/suspend stub before
/// reconstructing an `InterpFrame` from a `SafepointEntry`.
pub const ScratchRegs = extern struct {
    gpr: [32]u64 = @splat(0),
    vec: [32][2]u64 = @splat(.{ 0, 0 }),
    resume_pc: u64 = 0,
    reason: u32 = 0,
    _pad: u32 = 0,
};

pub const JitChainEntry = extern struct {
    pc: u64 = 0,
    entry: usize = 0,
};

/// Pinned VM context register (`r15` on `x86_64`, `x19` on `aarch64`).
/// Hot fields sit at small positive offsets (< 128 bytes) for compact 1-byte
/// displacements in both AMD64 and ARM64 addressing modes.
pub const VmCtx = extern struct {
    gc_heap_base: u64 = 0,
    linear_mem_base: u64 = 0,
    linear_mem_len: u64 = 0,
    soft_tlb_table: u64 = 0,
    soft_tlb_mask: u64 = 0,
    safepoint_countdown: i64 = 0,
    helpers: ?*const VmHelpers = null,
    active_frame: u64 = 0,
    scratch: *ScratchRegs = undefined,
    globals_ptr: u64 = 0,
    globals_len: u64 = 0,
    func_table_ptr: u64 = 0,
    func_table_len: u64 = 0,
    trap_code: u32 = 0,
    _pad_tail: u32 = 0,
    env_ptr: u64 = 0,
    jit_call_depth: u32 = 0,
    _pad_depth: u32 = 0,
    jit_entries_ptr: u64 = 0,
    jit_entries_len: u64 = 0,
    jit_chain_ptr: u64 = 0,
    jit_chain_mask: u64 = 0,
    chain_budget: i64 = 0,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@offsetOf(VmCtx, "gc_heap_base") != 0) @compileError("gc_heap_base must be at offset 0");
        if (@offsetOf(VmCtx, "linear_mem_base") != 8) @compileError("linear_mem_base must be at offset 8");
        if (@offsetOf(VmCtx, "linear_mem_len") != 16) @compileError("linear_mem_len must be at offset 16");
        if (@offsetOf(VmCtx, "soft_tlb_table") != 24) @compileError("soft_tlb_table must be at offset 24");
        if (@offsetOf(VmCtx, "soft_tlb_mask") != 32) @compileError("soft_tlb_mask must be at offset 32");
        if (@offsetOf(VmCtx, "safepoint_countdown") != 40) @compileError("safepoint_countdown must be at offset 40");
        if (@offsetOf(VmCtx, "helpers") != 48) @compileError("helpers must be at offset 48");
        if (@offsetOf(VmCtx, "globals_ptr") != 72) @compileError("globals_ptr must be at offset 72");
        if (@offsetOf(VmCtx, "globals_len") != 80) @compileError("globals_len must be at offset 80");
        if (@offsetOf(VmCtx, "trap_code") != 104) @compileError("trap_code must be at offset 104");
        if (@offsetOf(VmCtx, "env_ptr") != 112) @compileError("env_ptr must be at offset 112");
        if (@offsetOf(VmCtx, "jit_entries_ptr") != 128) @compileError("jit_entries_ptr must be at offset 128");
        if (@offsetOf(VmCtx, "jit_entries_len") != 136) @compileError("jit_entries_len must be at offset 136");
        if (@offsetOf(VmCtx, "jit_chain_ptr") != 144) @compileError("jit_chain_ptr must be at offset 144");
        if (@offsetOf(VmCtx, "jit_chain_mask") != 152) @compileError("jit_chain_mask must be at offset 152");
        if (@offsetOf(VmCtx, "chain_budget") != 160) @compileError("chain_budget must be at offset 160");
    }
}

/// Top-level runtime state stored in the PAL-supplied RW globals prefix
/// (`[-0x10000 .. 0x00000)`), keeping `.payload` 100% immutable RX / ROM-safe.
pub const RuntimeGlobals = struct {
    initialized: bool = false,
    arena: arena_mod.PalArena = undefined,
    helpers: VmHelpers = .{},
    scratch: ScratchRegs = .{},
    ctx: VmCtx = .{
        .scratch = undefined,
    },
    root_guest: ?*anyopaque = null,
    tick_count: u64 = 0,
};

/// Returns the load address of `hourglass_entry` (`[0x00000]`) using a pure
/// PC-relative instruction with zero load-time relocations.
pub inline fn sliceOrigin() [*]u8 {
    if (builtin.is_test or builtin.cpu.arch == .wasm32) {
        @compileError("sliceOrigin() is only valid for native freestanding slices");
    }
    const addr = switch (builtin.cpu.arch) {
        .x86_64 => asm ("lea hourglass_entry(%%rip), %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .aarch64 => asm (
            \\adrp %[ret], hourglass_entry
            \\add %[ret], %[ret], :lo12:hourglass_entry
            : [ret] "=r" (-> usize),
        ),
        else => @compileError("Unsupported native architecture"),
    };
    return @ptrFromInt(addr);
}

pub inline fn abi() *const pal_abi.PalAbiTable {
    return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_ABI_OFFSET));
}

pub inline fn globals() *RuntimeGlobals {
    return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_GLOBALS_OFFSET));
}

pub fn palBackingVtable() arena_mod.BackingVtable {
    var vt: arena_mod.BackingVtable = undefined;
    vt.ctx = null;
    vt.alloc_fn = &palAllocFn;
    vt.free_fn = &palFreeFn;
    return vt;
}

fn palAllocFn(_: ?*anyopaque, size: usize, align_bytes: usize) ?[*]u8 {
    if (builtin.is_test or builtin.cpu.arch == .wasm32) unreachable;
    return abi().alloc_mem(size, align_bytes, pal_abi.MEM_READWRITE);
}

fn palFreeFn(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
    if (builtin.is_test or builtin.cpu.arch == .wasm32) unreachable;
    abi().free_mem(ptr, size);
}

test "RuntimeGlobals fits comfortably inside the 64 KiB RW globals prefix" {
    try std.testing.expect(@sizeOf(RuntimeGlobals) < 16 * 1024);
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(VmCtx, "helpers"));
}
