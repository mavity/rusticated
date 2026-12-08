package main

import (
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const (
	zwasmRepoURL     = "https://github.com/mavity/zwasm.git"
	zwasmRepoBranch  = "feature/over128-mod"
	zwasmRepoCommit  = "b30864bd889392a26f30597be29d40be0dda9d03"
	zwasmUpstreamDir = "zwasm-upstream"
	zwasmOverlayDir  = "zwasm-overlay"
)

type zwasmPatch struct {
	file string
	old  string
	new  string
}

func zwasmOverlayPatches() []zwasmPatch {
	return []zwasmPatch{
		// 1. zwasm.zig: skip C-API comptime exports on freestanding
		{
			file: "src/zwasm.zig",
			old: `comptime {
    _ = @import("api/wasm.zig");`,
			new: `comptime {
    if (@import("builtin").os.tag != .freestanding) {
        _ = @import("api/wasm.zig");`,
		},
		{
			file: "src/zwasm.zig",
			old: `    _ = @import("api/module_serialize.zig");
    _ = @import("api/cross_module.zig");
}`,
			new: `        _ = @import("api/module_serialize.zig");
        _ = @import("api/cross_module.zig");
    }
}`,
		},
		// 2. platform/jit_mem.zig: route freestanding JIT alloc/protect/free through PalAbiTable hooks
		{
			file: "src/platform/jit_mem.zig",
			old: `const linux_rwx: bool = builtin.os.tag == .linux and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);`,
			new: `const linux_rwx: bool = builtin.os.tag == .linux and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

extern fn mohabbat_jit_alloc(size: usize) callconv(.c) ?[*]u8;
extern fn mohabbat_jit_free(ptr: [*]u8, size: usize) callconv(.c) void;
extern fn mohabbat_jit_set_executable(ptr: [*]u8, size: usize) callconv(.c) i32;
extern fn mohabbat_jit_set_writable(ptr: [*]u8, size: usize) callconv(.c) i32;`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `pub fn alloc(size: usize) Error!JitBlock {
    if (size == 0) return Error.AllocationFailed;
    const rounded = (size + page_size - 1) & ~(page_size - 1);

    if (macos_jit) {`,
			new: `pub fn alloc(size: usize) Error!JitBlock {
    if (size == 0) return Error.AllocationFailed;
    const rounded = (size + page_size - 1) & ~(page_size - 1);

    if (builtin.os.tag == .freestanding) {
        const ptr = mohabbat_jit_alloc(rounded) orelse return Error.AllocationFailed;
        const aligned: [*]align(page_size) u8 = @ptrCast(@alignCast(ptr));
        return .{ .bytes = aligned[0..rounded] };
    }

    if (macos_jit) {`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `pub fn free(block: JitBlock) void {
    if (block.bytes.len == 0) return;
    if (macos_jit) {`,
			new: `pub fn free(block: JitBlock) void {
    if (block.bytes.len == 0) return;
    if (builtin.os.tag == .freestanding) {
        mohabbat_jit_free(block.bytes.ptr, block.bytes.len);
        return;
    }
    if (macos_jit) {`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: ?*anyopaque, len: usize) void;

/// Flip ` + "`block`" + ` from writable to executable for the current
/// thread + invalidate the I-cache so freshly-written bytes are
/// visible to the CPU's instruction fetch.
pub fn setExecutable(block: JitBlock) Error!void {
    if (macos_jit) {
        pthread_jit_write_protect_np(1); // 1 = re-enable W^X (RX)
        // I-cache invalidation is a no-op on x86_64 (Intel SDM Vol 3 §11.6:
        // self-modifying-code coherency is automatic) but the call is cheap and
        // keeps the macos branch uniform.
        sys_icache_invalidate(@ptrCast(block.bytes.ptr), block.bytes.len);
        return;
    }`,
			new: `const darwin_extern = if (macos_jit) struct {
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn sys_icache_invalidate(start: ?*anyopaque, len: usize) void;
} else struct {};

pub fn setExecutable(block: JitBlock) Error!void {
    if (builtin.os.tag == .freestanding) {
        if (mohabbat_jit_set_executable(block.bytes.ptr, block.bytes.len) != 0) return Error.ProtectionFailed;
        return;
    }
    if (macos_jit) {
        darwin_extern.pthread_jit_write_protect_np(1);
        darwin_extern.sys_icache_invalidate(@ptrCast(block.bytes.ptr), block.bytes.len);
        return;
    }`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `pub fn setWritable(block: JitBlock) Error!void {
    _ = block; // Mac uses pthread_jit_write_protect_np (no block);
    // Linux + Windows are no-ops (page is RWX).
    if (macos_jit) {
        pthread_jit_write_protect_np(0); // 0 = disable W^X (RW)
        return;
    }`,
			new: `pub fn setWritable(block: JitBlock) Error!void {
    if (builtin.os.tag == .freestanding) {
        if (mohabbat_jit_set_writable(block.bytes.ptr, block.bytes.len) != 0) return Error.ProtectionFailed;
        return;
    }
    if (macos_jit) {
        darwin_extern.pthread_jit_write_protect_np(0);
        return;
    }`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `    if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        // D-045 chunk 12: Windows x86_64 RWX page via`,
			new: `    if (builtin.os.tag == .windows and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64)) {
        // D-045 chunk 12: Windows x86_64/aarch64 RWX page via`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `    if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        // MEM.FREE.RELEASE requires size = 0 and addr = the`,
			new: `    if (builtin.os.tag == .windows and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64)) {
        // MEM.FREE.RELEASE requires size = 0 and addr = the`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `    if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        // Same as Linux: PAGE_EXECUTE_READWRITE means the page is
        // already executable; x86_64 I/D coherency holds.
        return;
    }`,
			new: `    if (builtin.os.tag == .windows and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64)) {
        if (builtin.cpu.arch == .aarch64) {
            const k32 = struct {
                extern "kernel32" fn FlushInstructionCache(hProcess: std.os.windows.HANDLE, lpBaseAddress: ?*const anyopaque, dwSize: std.os.windows.SIZE_T) callconv(.winapi) std.os.windows.BOOL;
            };
            _ = k32.FlushInstructionCache(std.os.windows.GetCurrentProcess(), block.bytes.ptr, block.bytes.len);
        }
        return;
    }`,
		},
		{
			file: "src/platform/jit_mem.zig",
			old: `    if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        return;
    }`,
			new: `    if (builtin.os.tag == .windows and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64)) {
        return;
    }`,
		},
		// 3. platform/signal.zig & trap_registry.zig
		{
			file: "src/platform/signal.zig",
			old:  `const enabled = builtin.os.tag != .windows and builtin.os.tag != .wasi;`,
			new:  `const enabled = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;`,
		},
		{
			file: "src/platform/signal.zig",
			old: `    .linux => std.os.linux.MINSIGSTKSZ,
    else => std.posix.system.MINSIGSTKSZ,`,
			new: `    .linux => std.os.linux.MINSIGSTKSZ,
    .windows, .wasi, .freestanding => 0,
    else => std.posix.system.MINSIGSTKSZ,`,
		},
		{
			file: "src/platform/trap_registry.zig",
			old: `const max_code_regions = 1024;
const max_guarded_regions = 4096;

var code_regions: [max_code_regions]CodeRegion = undefined;
var code_regions_len: usize = 0;
var guarded_regions: [max_guarded_regions]GuardedRegion = undefined;
var guarded_regions_len: usize = 0;

/// Register a published JIT code region. ` + "`funcs`" + ` must be sorted
/// ascending by ` + "`code_off`" + ` and outlive the registration.
pub fn registerCodeRegion(start: usize, end: usize, funcs: []const FuncEntry) Error!void {
    std.debug.assert(start < end);
    if (code_regions_len == max_code_regions) return Error.RegistryFull;
    code_regions[code_regions_len] = .{ .start = start, .end = end, .funcs = funcs };
    code_regions_len += 1;
}

/// Unregister by region start (swap-remove). No-op when absent —
/// teardown paths may run after a failed/partial publish.
pub fn unregisterCodeRegion(start: usize) void {
    var i: usize = 0;
    while (i < code_regions_len) : (i += 1) {
        if (code_regions[i].start == start) {
            code_regions_len -= 1;
            code_regions[i] = code_regions[code_regions_len];
            return;
        }
    }
}`,
			new: `const is_freestanding = @import("builtin").os.tag == .freestanding;
const max_code_regions = 4096;
const max_guarded_regions = 4096;

const freestanding_trap_alloc = if (is_freestanding) struct {
    extern fn mohabbat_raw_alloc(size: usize, align_bytes: usize) callconv(.c) ?[*]u8;
    extern fn mohabbat_raw_free(ptr: [*]u8, size: usize) callconv(.c) void;
} else struct {};

var code_regions_inline: [if (is_freestanding) 4 else max_code_regions]CodeRegion = undefined;
var code_regions_heap: ?[*]CodeRegion = null;
var code_regions_heap_cap: usize = 0;
var code_regions_len: usize = 0;
var guarded_regions_inline: [if (is_freestanding) 4 else max_guarded_regions]GuardedRegion = undefined;
var guarded_regions_heap: ?[*]GuardedRegion = null;
var guarded_regions_heap_cap: usize = 0;
var guarded_regions_len: usize = 0;

inline fn codeRegionsCap() usize {
    return if (is_freestanding and code_regions_heap != null) code_regions_heap_cap else code_regions_inline.len;
}

inline fn codeRegionsSlice() []CodeRegion {
    const ptr: [*]CodeRegion = if (is_freestanding)
        (code_regions_heap orelse &code_regions_inline)
    else
        &code_regions_inline;
    return ptr[0..codeRegionsCap()];
}

inline fn guardedRegionsCap() usize {
    return if (is_freestanding and guarded_regions_heap != null) guarded_regions_heap_cap else guarded_regions_inline.len;
}

inline fn guardedRegionsSlice() []GuardedRegion {
    const ptr: [*]GuardedRegion = if (is_freestanding)
        (guarded_regions_heap orelse &guarded_regions_inline)
    else
        &guarded_regions_inline;
    return ptr[0..guardedRegionsCap()];
}

/// Register a published JIT code region. ` + "`funcs`" + ` must be sorted
/// ascending by ` + "`code_off`" + ` and outlive the registration.
pub fn registerCodeRegion(start: usize, end: usize, funcs: []const FuncEntry) Error!void {
    std.debug.assert(start < end);
    const cur_cap = codeRegionsCap();
    if (code_regions_len == cur_cap) {
        if (!is_freestanding or cur_cap >= max_code_regions) return Error.RegistryFull;
        const new_cap = @min(max_code_regions, @max(@as(usize, 64), cur_cap * 2));
        const raw = freestanding_trap_alloc.mohabbat_raw_alloc(new_cap * @sizeOf(CodeRegion), @alignOf(CodeRegion)) orelse return Error.RegistryFull;
        const new_ptr: [*]CodeRegion = @ptrCast(@alignCast(raw));
        const old_slice = codeRegionsSlice();
        @memcpy(new_ptr[0..code_regions_len], old_slice[0..code_regions_len]);
        const old_heap = code_regions_heap;
        const old_cap = code_regions_heap_cap;
        code_regions_heap = new_ptr;
        code_regions_heap_cap = new_cap;
        if (old_heap) |oh| {
            freestanding_trap_alloc.mohabbat_raw_free(@ptrCast(oh), old_cap * @sizeOf(CodeRegion));
        }
    }
    const regions = codeRegionsSlice();
    regions[code_regions_len] = .{ .start = start, .end = end, .funcs = funcs };
    code_regions_len += 1;
}

/// Unregister by region start (swap-remove). No-op when absent —
/// teardown paths may run after a failed/partial publish.
pub fn unregisterCodeRegion(start: usize) void {
    const regions = codeRegionsSlice();
    var i: usize = 0;
    while (i < code_regions_len) : (i += 1) {
        if (regions[i].start == start) {
            code_regions_len -= 1;
            regions[i] = regions[code_regions_len];
            return;
        }
    }
}`,
		},
		{
			file: "src/platform/trap_registry.zig",
			old: `/// Register a guarded reservation ` + "`[base, end)`" + `. Called by
/// ` + "`guarded_mem.reserve`" + ` — not by feature code.
pub fn registerGuarded(base: usize, end: usize) Error!void {
    std.debug.assert(base < end);
    if (guarded_regions_len == max_guarded_regions) return Error.RegistryFull;
    guarded_regions[guarded_regions_len] = .{ .base = base, .end = end };
    guarded_regions_len += 1;
}

/// Unregister by reservation base (swap-remove). No-op when absent.
pub fn unregisterGuarded(base: usize) void {
    var i: usize = 0;
    while (i < guarded_regions_len) : (i += 1) {
        if (guarded_regions[i].base == base) {
            guarded_regions_len -= 1;
            guarded_regions[i] = guarded_regions[guarded_regions_len];
            return;
        }
    }
}`,
			new: `/// Register a guarded reservation ` + "`[base, end)`" + `. Called by
/// ` + "`guarded_mem.reserve`" + ` — not by feature code.
pub fn registerGuarded(base: usize, end: usize) Error!void {
    std.debug.assert(base < end);
    const cur_cap = guardedRegionsCap();
    if (guarded_regions_len == cur_cap) {
        if (!is_freestanding or cur_cap >= max_guarded_regions) return Error.RegistryFull;
        const new_cap = @min(max_guarded_regions, @max(@as(usize, 64), cur_cap * 2));
        const raw = freestanding_trap_alloc.mohabbat_raw_alloc(new_cap * @sizeOf(GuardedRegion), @alignOf(GuardedRegion)) orelse return Error.RegistryFull;
        const new_ptr: [*]GuardedRegion = @ptrCast(@alignCast(raw));
        const old_slice = guardedRegionsSlice();
        @memcpy(new_ptr[0..guarded_regions_len], old_slice[0..guarded_regions_len]);
        const old_heap = guarded_regions_heap;
        const old_cap = guarded_regions_heap_cap;
        guarded_regions_heap = new_ptr;
        guarded_regions_heap_cap = new_cap;
        if (old_heap) |oh| {
            freestanding_trap_alloc.mohabbat_raw_free(@ptrCast(oh), old_cap * @sizeOf(GuardedRegion));
        }
    }
    const regions = guardedRegionsSlice();
    regions[guarded_regions_len] = .{ .base = base, .end = end };
    guarded_regions_len += 1;
}

/// Unregister by reservation base (swap-remove). No-op when absent.
pub fn unregisterGuarded(base: usize) void {
    const regions = guardedRegionsSlice();
    var i: usize = 0;
    while (i < guarded_regions_len) : (i += 1) {
        if (regions[i].base == base) {
            guarded_regions_len -= 1;
            regions[i] = regions[guarded_regions_len];
            return;
        }
    }
}`,
		},
		{
			file: "src/platform/trap_registry.zig",
			old: `fn isGuardedAddr(addr: usize) bool {
    for (guarded_regions[0..guarded_regions_len]) |g| {
        if (addr >= g.base and addr < g.end) return true;
    }
    return false;
}`,
			new: `fn isGuardedAddr(addr: usize) bool {
    const regions = guardedRegionsSlice();
    for (regions[0..guarded_regions_len]) |g| {
        if (addr >= g.base and addr < g.end) return true;
    }
    return false;
}`,
		},
		{
			file: "src/platform/trap_registry.zig",
			old: `fn findCodeRegion(pc: usize) ?*const CodeRegion {
    for (code_regions[0..code_regions_len]) |*r| {
        if (pc >= r.start and pc < r.end) return r;
    }
    return null;
}`,
			new: `fn findCodeRegion(pc: usize) ?*const CodeRegion {
    const regions = codeRegionsSlice();
    for (regions[0..code_regions_len]) |*r| {
        if (pc >= r.start and pc < r.end) return r;
    }
    return null;
}`,
		},
		// 4. engine/codegen/shared/throw_trampoline.zig & eh_registry.zig
		{
			file: "src/engine/codegen/shared/throw_trampoline.zig",
			old:  `.linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => asm volatile (std.fmt.comptimePrint(`,
			new:  `.linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .freestanding => asm volatile (std.fmt.comptimePrint(`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old:  `const table_allocator = std.heap.page_allocator;`,
			new: `const freestanding_alloc = struct {
    extern fn mohabbat_raw_alloc(size: usize, align_bytes: usize) callconv(.c) ?[*]u8;
    extern fn mohabbat_raw_free(ptr: [*]u8, size: usize) callconv(.c) void;
    fn fAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        return mohabbat_raw_alloc(len, alignment.toByteUnits());
    }
    fn fResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        return new_len <= memory.len;
    }
    fn fRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
        if (new_len <= memory.len) return memory.ptr;
        const p = mohabbat_raw_alloc(new_len, alignment.toByteUnits()) orelse return null;
        @memcpy(p[0..memory.len], memory);
        mohabbat_raw_free(memory.ptr, memory.len);
        return p;
    }
    fn fFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        if (memory.len > 0) mohabbat_raw_free(memory.ptr, memory.len);
    }
    var dummy: u8 = 0;
    const alloc: std.mem.Allocator = .{
        .ptr = &dummy,
        .vtable = &.{ .alloc = fAlloc, .resize = fResize, .remap = fRemap, .free = fFree },
    };
};

const table_allocator: std.mem.Allocator = if (@import("builtin").os.tag == .freestanding)
    freestanding_alloc.alloc
else
    std.heap.page_allocator;`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `var rt_gen0_slots: [initial_slots]?*jit_abi.JitRuntime = @splat(null);
var rt_gen0: Table(?*jit_abi.JitRuntime) = .{ .slots = &rt_gen0_slots, .prev = null };
var rts: *Table(?*jit_abi.JitRuntime) = &rt_gen0;`,
			new: `var rt_gen0_slots: [initial_slots]?*jit_abi.JitRuntime = @splat(null);
var rt_gen0: ?Table(?*jit_abi.JitRuntime) = null;
var rts: ?*Table(?*jit_abi.JitRuntime) = null;

fn ensureRts() *Table(?*jit_abi.JitRuntime) {
    if (rts) |p| return p;
    rt_gen0 = .{ .slots = &rt_gen0_slots, .prev = null };
    const p = &(rt_gen0.?);
    @atomicStore(?*Table(?*jit_abi.JitRuntime), &rts, p, .release);
    return p;
}`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `var thunk_gen0_slots: [initial_slots]ThunkRange = @splat(ThunkRange{});
var thunk_gen0: Table(ThunkRange) = .{ .slots = &thunk_gen0_slots, .prev = null };
var thunk_ranges: *Table(ThunkRange) = &thunk_gen0;`,
			new: `var thunk_gen0_slots: [initial_slots]ThunkRange = @splat(ThunkRange{});
var thunk_gen0: ?Table(ThunkRange) = null;
var thunk_ranges: ?*Table(ThunkRange) = null;

fn ensureThunks() *Table(ThunkRange) {
    if (thunk_ranges) |p| return p;
    thunk_gen0 = .{ .slots = &thunk_gen0_slots, .prev = null };
    const p = &(thunk_gen0.?);
    @atomicStore(?*Table(ThunkRange), &thunk_ranges, p, .release);
    return p;
}`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn register(rt: *jit_abi.JitRuntime) error{OutOfMemory}!void {
    lockTables();
    defer table_lock.unlock();
    for (rts.slots) |slot| if (slot == rt) return;
    while (true) {
        for (rts.slots) |*slot| if (slot.* == null) {
            @atomicStore(?*jit_abi.JitRuntime, slot, rt, .release);
            return;
        };
        try grow(?*jit_abi.JitRuntime, &rts, null);
    }
}`,
			new: `pub fn register(rt: *jit_abi.JitRuntime) error{OutOfMemory}!void {
    lockTables();
    defer table_lock.unlock();
    const head = ensureRts();
    for (head.slots) |slot| if (slot == rt) return;
    while (true) {
        const cur = rts.?;
        for (cur.slots) |*slot| if (slot.* == null) {
            @atomicStore(?*jit_abi.JitRuntime, slot, rt, .release);
            return;
        };
        var nonnull: *Table(?*jit_abi.JitRuntime) = cur;
        try grow(?*jit_abi.JitRuntime, &nonnull, null);
        @atomicStore(?*Table(?*jit_abi.JitRuntime), &rts, nonnull, .release);
    }
}`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn registerThunkArena(start: usize, len: usize) error{OutOfMemory}!void {
    lockTables();
    defer table_lock.unlock();
    for (thunk_ranges.slots) |slot| if (slot.start == start) return;
    while (true) {
        for (thunk_ranges.slots) |*slot| if (slot.start == 0) {
            beginThunkWrite(slot);
            @atomicStore(usize, &slot.start, start, .monotonic);
            @atomicStore(usize, &slot.len, len, .monotonic);
            endThunkWrite(slot);
            return;
        };
        try grow(ThunkRange, &thunk_ranges, .{});
    }
}`,
			new: `pub fn registerThunkArena(start: usize, len: usize) error{OutOfMemory}!void {
    lockTables();
    defer table_lock.unlock();
    const head = ensureThunks();
    for (head.slots) |slot| if (slot.start == start) return;
    while (true) {
        const cur = thunk_ranges.?;
        for (cur.slots) |*slot| if (slot.start == 0) {
            beginThunkWrite(slot);
            @atomicStore(usize, &slot.start, start, .monotonic);
            @atomicStore(usize, &slot.len, len, .monotonic);
            endThunkWrite(slot);
            return;
        };
        var nonnull: *Table(ThunkRange) = cur;
        try grow(ThunkRange, &nonnull, .{});
        @atomicStore(?*Table(ThunkRange), &thunk_ranges, nonnull, .release);
    }
}`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn isThunkAddr(addr: usize) bool {
    const tbl = @atomicLoad(*Table(ThunkRange), &thunk_ranges, .acquire);`,
			new: `pub fn isThunkAddr(addr: usize) bool {
    const tbl = @atomicLoad(?*Table(ThunkRange), &thunk_ranges, .acquire) orelse return false;`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn isCodeAddr(abs_pc: usize) bool {
    if (isThunkAddr(abs_pc)) return true;
    const tbl = @atomicLoad(*Table(?*jit_abi.JitRuntime), &rts, .acquire);`,
			new: `pub fn isCodeAddr(abs_pc: usize) bool {
    if (isThunkAddr(abs_pc)) return true;
    const tbl = @atomicLoad(?*Table(?*jit_abi.JitRuntime), &rts, .acquire) orelse return false;`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn resolve(abs_pc: usize, ctx: ?*anyopaque) ?unwind.ResolvedFrame {
    _ = ctx;
    const tbl = @atomicLoad(*Table(?*jit_abi.JitRuntime), &rts, .acquire);`,
			new: `pub fn resolve(abs_pc: usize, ctx: ?*anyopaque) ?unwind.ResolvedFrame {
    _ = ctx;
    const tbl = @atomicLoad(?*Table(?*jit_abi.JitRuntime), &rts, .acquire) orelse return null;`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn runtimeForPc(abs_pc: usize) ?*jit_abi.JitRuntime {
    const tbl = @atomicLoad(*Table(?*jit_abi.JitRuntime), &rts, .acquire);`,
			new: `pub fn runtimeForPc(abs_pc: usize) ?*jit_abi.JitRuntime {
    const tbl = @atomicLoad(?*Table(?*jit_abi.JitRuntime), &rts, .acquire) orelse return null;`,
		},
		{
			file: "src/engine/codegen/shared/eh_registry.zig",
			old: `pub fn codeMapForPc(abs_pc: usize) ?code_map_mod.CodeMap {
    const tbl = @atomicLoad(*Table(?*jit_abi.JitRuntime), &rts, .acquire);`,
			new: `pub fn codeMapForPc(abs_pc: usize) ?code_map_mod.CodeMap {
    const tbl = @atomicLoad(?*Table(?*jit_abi.JitRuntime), &rts, .acquire) orelse return null;`,
		},
		// 5. zwasm/engine.zig, linker.zig, instance.zig
		{
			file: "src/zwasm/engine.zig",
			old:  `        const e = _api_instance.wasm_engine_new() orelse return error.OutOfMemory;`,
			new:  `        const e = _api_instance.wasm_engine_new_with_alloc(alloc) orelse return error.OutOfMemory;`,
		},
		{
			file: "src/zwasm/instance.zig",
			old: `    pub fn wasiExitCode(self: *const Instance) ?u32 {
        const h = _api_instance.activeWasiHost(self.c_store) orelse return null;`,
			new: `    pub fn wasiExitCode(self: *const Instance) ?u32 {
        if (comptime @import("build_options").wasi_level == .none) return null;
        const h = _api_instance.activeWasiHost(self.c_store) orelse return null;`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `pub const Linker = struct {
    engine: *_engine.Engine,
    entries: std.ArrayList(Entry) = .empty,
    ctx_storage: std.ArrayList(CtxEntry) = .empty,
    /// WASI host registered by ` + "`defineWasi`" + `. Linker owns the
    /// allocation; thunks receive the pointer via their ` + "`ctx`" + `
    /// argument (not via ` + "`store.wasi_host`" + `, whose owning allocator
    /// is ` + "`wasm_store_delete`" + `'s c_allocator).
    wasi_host: ?*_wasi_host.Host = null,`,
			new: `const enable_wasi = @import("build_options").wasi_level != .none;

pub const Linker = struct {
    engine: *_engine.Engine,
    entries: std.ArrayList(Entry) = .empty,
    ctx_storage: std.ArrayList(CtxEntry) = .empty,
    wasi_host: if (enable_wasi) ?*_wasi_host.Host else ?*anyopaque = null,`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `        if (self.wasi_host) |h| {
            const hosts = &self.engine.c_store.linker_wasi_hosts;
            for (hosts.items, 0..) |r, i| if (r == @as(*anyopaque, @ptrCast(h))) {
                _ = hosts.swapRemove(i);
                break;
            };
            if (hosts.items.len == 0) {
                hosts.deinit(self.engine.alloc);
                hosts.* = .empty; // the Store still walks it
            }
            h.deinit();
            self.engine.alloc.destroy(h);
            self.wasi_host = null;
        }`,
			new: `        if (comptime enable_wasi) {
            if (self.wasi_host) |h| {
                const hosts = &self.engine.c_store.linker_wasi_hosts;
                for (hosts.items, 0..) |r, i| if (r == @as(*anyopaque, @ptrCast(h))) {
                    _ = hosts.swapRemove(i);
                    break;
                };
                if (hosts.items.len == 0) {
                    hosts.deinit(self.engine.alloc);
                    hosts.* = .empty;
                }
                h.deinit();
                self.engine.alloc.destroy(h);
                self.wasi_host = null;
            }
        }`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `    pub fn defineWasi(self: *Linker, cfg: WasiConfig) !void {
        if (self.wasi_host != null) return error.WasiAlreadyDefined;
        const h = try self.engine.alloc.create(_wasi_host.Host);
        errdefer self.engine.alloc.destroy(h);
        h.* = try _wasi_host.Host.init(self.engine.alloc);
        errdefer h.deinit();

        h.io = cfg.io;

        if (cfg.args.len > 0) try h.setArgs(cfg.args);

        // Queue preopens; ` + "`instantiate`" + ` materialises them (opens via ` + "`io`" + `).
        for (cfg.preopens) |p| try h.addPendingPreopen(p.host_path, p.guest_path);

        if (cfg.envs.len > 0) {
            // setEnvs takes parallel key/value slices; split the pair list
            // into two temporaries (setEnvs dupes, so they need not persist).
            const keys = try self.engine.alloc.alloc([]const u8, cfg.envs.len);
            defer self.engine.alloc.free(keys);
            const vals = try self.engine.alloc.alloc([]const u8, cfg.envs.len);
            defer self.engine.alloc.free(vals);
            for (cfg.envs, 0..) |e, i| {
                keys[i] = e.name;
                vals[i] = e.value;
            }
            try h.setEnvs(keys, vals);
        }

        // Where ` + "`Instance.invoke`" + ` clears and ` + "`wasiExitCode`" + ` finds the status (#490).
        try self.engine.c_store.linker_wasi_hosts.append(self.engine.alloc, @ptrCast(h));
        self.wasi_host = h;
    }`,
			new: `    pub fn defineWasi(self: *Linker, cfg: WasiConfig) !void {
        if (comptime enable_wasi) {
            if (self.wasi_host != null) return error.WasiAlreadyDefined;
            const h = try self.engine.alloc.create(_wasi_host.Host);
            errdefer self.engine.alloc.destroy(h);
            h.* = try _wasi_host.Host.init(self.engine.alloc);
            errdefer h.deinit();
            h.io = cfg.io;
            if (cfg.args.len > 0) try h.setArgs(cfg.args);
            for (cfg.preopens) |p| try h.addPendingPreopen(p.host_path, p.guest_path);
            if (cfg.envs.len > 0) {
                const keys = try self.engine.alloc.alloc([]const u8, cfg.envs.len);
                defer self.engine.alloc.free(keys);
                const vals = try self.engine.alloc.alloc([]const u8, cfg.envs.len);
                defer self.engine.alloc.free(vals);
                for (cfg.envs, 0..) |e, i| {
                    keys[i] = e.name;
                    vals[i] = e.value;
                }
                try h.setEnvs(keys, vals);
            }
            try self.engine.c_store.linker_wasi_hosts.append(self.engine.alloc, @ptrCast(h));
            self.wasi_host = h;
        } else {
            return error.UnsupportedWasiImport;
        }
    }`,
		},
		{
			file: "src/zwasm/linker.zig",
			old:  `                        if (dbg.on("link.trace")) std.debug.print("[link] UnknownImport: {s}::{s}\n", .{ it.module, it.name });`,
			new:  `                        if (comptime @import("builtin").os.tag != .freestanding) if (dbg.on("link.trace")) std.debug.print("[link] UnknownImport: {s}::{s}\n", .{ it.module, it.name });`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `                    if (it.kind != .func) return error.ImportKindMismatch;
                    const host = self.wasi_host orelse return error.UnknownImport;
                    const thunk = _api_wasi.lookupWasiThunk(it.name) orelse return error.UnsupportedWasiImport;
                    bindings_list.append(scratch, .{ .func = .{
                        .host_call = .{ .fn_ptr = thunk, .ctx = @ptrCast(host) },
                        .source = .wasi,
                    } }) catch return error.OutOfMemory;
                    continue;`,
			new: `                    if (comptime enable_wasi) {
                        if (it.kind != .func) return error.ImportKindMismatch;
                        const host = self.wasi_host orelse return error.UnknownImport;
                        const thunk = _api_wasi.lookupWasiThunk(it.name) orelse return error.UnsupportedWasiImport;
                        bindings_list.append(scratch, .{ .func = .{
                            .host_call = .{ .fn_ptr = thunk, .ctx = @ptrCast(host) },
                            .source = .wasi,
                        } }) catch return error.OutOfMemory;
                        continue;
                    } else {
                        return error.UnknownImport;
                    }`,
		},
		{
			file: "src/zwasm/linker.zig",
			old:  `                                    if (dbg.on("link.trace")) std.debug.print("[link] SignatureMismatch: {s}::{s}\n", .{ it.module, it.name });`,
			new:  `                                    if (comptime @import("builtin").os.tag != .freestanding) if (dbg.on("link.trace")) std.debug.print("[link] SignatureMismatch: {s}::{s}\n", .{ it.module, it.name });`,
		},
		{
			file: "src/zwasm/linker.zig",
			old:  `        if (self.wasi_host) |h| h.materializePendingPreopens() catch return error.InstantiateFailed;`,
			new:  `        if (comptime enable_wasi) if (self.wasi_host) |h| h.materializePendingPreopens() catch return error.InstantiateFailed;`,
		},
		// 6. api/instance.zig
		{
			file: "src/api/instance.zig",
			old: `pub inline fn engineIo(e: *const Engine) ?std.Io {
    const t: *std.Io.Threaded = @ptrCast(@alignCast(e.io_threaded orelse return null));
    return t.io();
}`,
			new: `pub inline fn engineIo(e: *const Engine) ?std.Io {
    if (builtin.os.tag == .freestanding) return null;
    const t: *std.Io.Threaded = @ptrCast(@alignCast(e.io_threaded orelse return null));
    return t.io();
}`,
		},
		{
			file: "src/api/instance.zig",
			old: `pub export fn wasm_engine_new() callconv(.c) ?*Engine {
    const tls = struct {
        var dbg_initialised: bool = false;
    };
    if (!tls.dbg_initialised) {
        const raw = std.c.getenv("ZWASM_DEBUG");
        const value: ?[]const u8 = if (raw) |p| std.mem.span(p) else null;
        dbg.initFromEnv(value);
        tls.dbg_initialised = true;
    }
    const alloc = std.heap.c_allocator;
    const e = alloc.create(Engine) catch return null;
    // ADR-0184: the engine owns a ` + "`std.Io.Threaded`" + ` so the C-ABI
    // surface (which cannot receive a Zig io token) can serve WASI
    // preopens / env inheritance. Threads spawn lazily; init only
    // needs the allocator.
    const threaded = alloc.create(std.Io.Threaded) catch {
        alloc.destroy(e);
        return null;
    };
    threaded.* = .init(alloc, .{});
    e.* = .{
        .alloc_ptr = alloc.ptr,
        .alloc_vtable = @ptrCast(alloc.vtable),
        .io_threaded = threaded,
    };
    return e;
}`,
			new: `pub fn wasm_engine_new_with_alloc(alloc: std.mem.Allocator) ?*Engine {
    const e = alloc.create(Engine) catch return null;
    if (comptime builtin.os.tag == .freestanding) {
        e.* = .{
            .alloc_ptr = alloc.ptr,
            .alloc_vtable = @ptrCast(alloc.vtable),
            .io_threaded = null,
        };
        return e;
    }
    const threaded = alloc.create(std.Io.Threaded) catch {
        alloc.destroy(e);
        return null;
    };
    threaded.* = .init(alloc, .{});
    e.* = .{
        .alloc_ptr = alloc.ptr,
        .alloc_vtable = @ptrCast(alloc.vtable),
        .io_threaded = threaded,
    };
    return e;
}

pub export fn wasm_engine_new() callconv(.c) ?*Engine {
    if (comptime builtin.os.tag == .freestanding) return null;
    if (comptime builtin.os.tag != .freestanding) {
        const tls = struct {
            var dbg_initialised: bool = false;
        };
        if (!tls.dbg_initialised) {
            const raw = std.c.getenv("ZWASM_DEBUG");
            const value: ?[]const u8 = if (raw) |p| std.mem.span(p) else null;
            dbg.initFromEnv(value);
            tls.dbg_initialised = true;
        }
        const alloc = c_alloc;
        const e = alloc.create(Engine) catch return null;
        const threaded = alloc.create(std.Io.Threaded) catch {
            alloc.destroy(e);
            return null;
        };
        threaded.* = .init(alloc, .{});
        e.* = .{
            .alloc_ptr = alloc.ptr,
            .alloc_vtable = @ptrCast(alloc.vtable),
            .io_threaded = threaded,
        };
        return e;
    }
}`,
		},
		{
			file: "src/api/instance.zig",
			old: `    if (handle.io_threaded) |t_opaque| {
        const t: *std.Io.Threaded = @ptrCast(@alignCast(t_opaque));
        t.deinit();
        alloc.destroy(t);
    }`,
			new: `    if (comptime builtin.os.tag != .freestanding) {
        if (handle.io_threaded) |t_opaque| {
            const t: *std.Io.Threaded = @ptrCast(@alignCast(t_opaque));
            t.deinit();
            alloc.destroy(t);
        }
    }`,
		},
		{
			file: "src/api/instance.zig",
			old: `    if (handle.wasi_host) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.deinit();
        alloc.destroy(host);
    }
    // Hosts a ` + "`zwasm_store_set_wasi`" + ` could not free because an instance
    // had captured them. Nothing can reach them now: every runtime that
    // held one is gone with the instances + zombies reaped above.
    for (handle.retired_wasi_hosts.items) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.deinit();
        std.heap.c_allocator.destroy(host);
    }
    handle.retired_wasi_hosts.deinit(std.heap.c_allocator);`,
			new: `    if (comptime builtin.os.tag != .freestanding) {
        if (handle.wasi_host) |host_opaque| {
            const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
            host.deinit();
            alloc.destroy(host);
        }
        for (handle.retired_wasi_hosts.items) |host_opaque| {
            const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
            host.deinit();
            c_alloc.destroy(host);
        }
        handle.retired_wasi_hosts.deinit(c_alloc);
    }`,
		},
		{
			file: "src/api/instance.zig",
			old: `pub export fn zwasm_store_set_wasi(s: ?*Store, h: ?*wasi_host.Host) callconv(.c) void {
    const store = s orelse return;`,
			new: `pub export fn zwasm_store_set_wasi(s: ?*Store, h: ?*wasi_host.Host) callconv(.c) void {
    if (comptime builtin.os.tag == .freestanding) return;
    if (comptime builtin.os.tag != .freestanding) {
        const store = s orelse return;`,
		},
		{
			file: "src/api/instance.zig",
			old: `    store.wasi_host = if (h) |hp| @as(*anyopaque, @ptrCast(hp)) else null;
}

/// ` + "`zwasm_store_wasi_exit_code(*Store, *u32)`",
			new: `        store.wasi_host = if (h) |hp| @as(*anyopaque, @ptrCast(hp)) else null;
    }
}

/// ` + "`zwasm_store_wasi_exit_code(*Store, *u32)`",
		},
		{
			file: "src/api/instance.zig",
			old: `pub fn activeWasiHost(store: *const Store) ?*wasi_host.Host {
    if (store.wasi_host) |h| {`,
			new: `pub fn activeWasiHost(store: *const Store) ?*wasi_host.Host {
    if (comptime @import("build_options").wasi_level == .none) return null;
    if (store.wasi_host) |h| {`,
		},
		{
			file: "src/api/instance.zig",
			old: `        if (isWasiImport(it) and slotIsNull(imports_array, idx)) {
            if (it.kind != .func) return error.UnsupportedWasiImport;
            const thunk = wasi.lookupWasiThunk(it.name) orelse return error.UnsupportedWasiImport;
            const wasi_host_ptr = store.wasi_host orelse return error.WasiNotConfigured;
            // The binding outlives this call — and outlives the instance
            // too, since ` + "`wasm_instance_delete`" + ` parks the arena holding it
            // on ` + "`store.zombies`" + `. May over-mark (this also runs on the
            // throwaway arena in ` + "`collectFuncImportTargets`" + `); over-marking
            // only defers a free, so nothing compensates for it.
            //
            // ADR-0224 — reserve the retirement slot HERE, at capture, not at
            // the swap. ` + "`activeWasiHost`" + ` finds a displaced host only through
            // ` + "`retired_wasi_hosts`" + `, so a host that fails to reach that list is
            // not merely leaked (the pre-ADR-0224 cost) but unreadable: its
            // instances stay callable and their exits report nothing.
            // Reserving at capture puts the allocation failure on the
            // instantiation, which can and does report it.
            try store.retired_wasi_hosts.ensureUnusedCapacity(std.heap.c_allocator, 1);
            store.wasi_host_captured = true;
            bindings[idx] = .{ .func = .{
                .host_call = .{ .fn_ptr = thunk, .ctx = wasi_host_ptr },
                .source = .wasi,
            } };`,
			new: `        if (isWasiImport(it) and slotIsNull(imports_array, idx)) {
            if (comptime @import("build_options").wasi_level == .none) {
                return error.WasiNotConfigured;
            } else {
                if (it.kind != .func) return error.UnsupportedWasiImport;
                const thunk = wasi.lookupWasiThunk(it.name) orelse return error.UnsupportedWasiImport;
                const wasi_host_ptr = store.wasi_host orelse return error.WasiNotConfigured;
                try store.retired_wasi_hosts.ensureUnusedCapacity(c_alloc, 1);
                store.wasi_host_captured = true;
                bindings[idx] = .{ .func = .{
                    .host_call = .{ .fn_ptr = thunk, .ctx = wasi_host_ptr },
                    .source = .wasi,
                } };
            }`,
		},
		{
			file: "src/api/instance.zig",
			old:  `std.heap.c_allocator`,
			new:  `c_alloc`,
		},
		{
			file: "src/api/instance.zig",
			old:  `const std = @import("std");`,
			new: `const std = @import("std");
const c_alloc: std.mem.Allocator = if (builtin.os.tag == .freestanding) undefined else std.heap.c_allocator;`,
		},
		// 7. api/vec.zig, api/types.zig, api/module_introspect.zig, api/trap_surface.zig
		{
			file: "src/api/vec.zig",
			old:  `std.heap.c_allocator`,
			new:  `c_alloc`,
		},
		{
			file: "src/api/types.zig",
			old:  `const ca = std.heap.c_allocator;`,
			new:  `const ca: std.mem.Allocator = if (@import("builtin").os.tag == .freestanding) undefined else std.heap.c_allocator;`,
		},
		{
			file: "src/api/module_introspect.zig",
			old:  `const ca = std.heap.c_allocator;`,
			new:  `const ca: std.mem.Allocator = if (@import("builtin").os.tag == .freestanding) undefined else std.heap.c_allocator;`,
		},
		{
			file: "src/api/trap_surface.zig",
			old:  `std.heap.c_allocator`,
			new:  `c_alloc`,
		},
		{
			file: "src/api/vec.zig",
			old:  `const std = @import("std");`,
			new: `const std = @import("std");
const c_alloc: std.mem.Allocator = if (@import("builtin").os.tag == .freestanding) undefined else std.heap.c_allocator;`,
		},
		{
			file: "src/api/trap_surface.zig",
			old:  `const std = @import("std");`,
			new: `const std = @import("std");
const c_alloc: std.mem.Allocator = if (@import("builtin").os.tag == .freestanding) undefined else std.heap.c_allocator;`,
		},
		{
			file: "src/platform/signal.zig",
			old: `            const rip: usize = @intCast(exception_info.ContextRecord.Rip);
            if (trap_registry.classify(fault_addr, rip)) |stub| {
                exception_info.ContextRecord.Rip = stub;`,
			new: `            const pc = exception_info.ContextRecord.getRegs().ip;
            if (trap_registry.classify(fault_addr, pc)) |stub| {
                exception_info.ContextRecord.setIp(stub);`,
		},
		// 8. wasi/fd.zig, wasi/path.zig, wasi/host.zig, wasi/jit_dispatch.zig
		{
			file: "src/wasi/fd.zig",
			old:  `        self_ino = @intCast((self_file.stat(io) catch return .io).inode);`,
			new: `        const st_self = self_file.stat(io) catch return .io;
        self_ino = if (comptime @import("builtin").os.tag != .freestanding) @intCast(st_self.inode) else 0;`,
		},
		{
			file: "src/wasi/fd.zig",
			old:  `            if (!writeDirent(buf, &written, idx + 1, @intCast(entry.inode), kindToFiletype(entry.kind), entry.name)) break;`,
			new: `            const ino: u64 = if (comptime @import("builtin").os.tag != .freestanding) @intCast(entry.inode) else 0;
            if (!writeDirent(buf, &written, idx + 1, ino, kindToFiletype(entry.kind), entry.name)) break;`,
		},
		{
			file: "src/wasi/fd.zig",
			old: `                .ino = @intCast(st.inode),
                .filetype = kindToFiletype(st.kind),
                .nlink = @intCast(st.nlink),`,
			new: `                .ino = if (comptime @import("builtin").os.tag != .freestanding) @intCast(st.inode) else 0,
                .filetype = kindToFiletype(st.kind),
                .nlink = if (comptime @import("builtin").os.tag != .freestanding) @intCast(st.nlink) else 0,`,
		},
		{
			file: "src/wasi/path.zig",
			old: `        .ino = @intCast(st.inode),
        .filetype = filetypeFromKind(st.kind),
        .nlink = @intCast(st.nlink),`,
			new: `        .ino = if (comptime @import("builtin").os.tag != .freestanding) @intCast(st.inode) else 0,
        .filetype = filetypeFromKind(st.kind),
        .nlink = if (comptime @import("builtin").os.tag != .freestanding) @intCast(st.nlink) else 0,`,
		},
		{
			file: "src/wasi/host.zig",
			old: `    pub fn materializePendingPreopens(self: *Host) !void {
        if (self.pending_preopens.items.len == 0) return;
        const io = self.io orelse return error.NoHostIo;
        while (self.pending_preopens.items.len > 0) {
            const entry = self.pending_preopens.items[0];
            const dir = try std.Io.Dir.cwd().openDir(io, entry.host_path, .{ .iterate = true });
            errdefer dir.close(io);
            try self.owned_preopen_fds.append(self.alloc, dir.handle);
            errdefer _ = self.owned_preopen_fds.pop();
            _ = try self.addPreopen(dir.handle, entry.guest_path);
            self.alloc.free(entry.host_path);
            self.alloc.free(entry.guest_path);
            _ = self.pending_preopens.orderedRemove(0);
        }
    }`,
			new: `    pub fn materializePendingPreopens(self: *Host) !void {
        if (comptime @import("build_options").wasi_level == .none) {
            return;
        } else {
            if (self.pending_preopens.items.len == 0) return;
            const io = self.io orelse return error.NoHostIo;
            while (self.pending_preopens.items.len > 0) {
                const entry = self.pending_preopens.items[0];
                const dir = try std.Io.Dir.cwd().openDir(io, entry.host_path, .{ .iterate = true });
                errdefer dir.close(io);
                try self.owned_preopen_fds.append(self.alloc, dir.handle);
                errdefer _ = self.owned_preopen_fds.pop();
                _ = try self.addPreopen(dir.handle, entry.guest_path);
                self.alloc.free(entry.host_path);
                self.alloc.free(entry.guest_path);
                _ = self.pending_preopens.orderedRemove(0);
            }
        }
    }`,
		},
		{
			file: "src/wasi/jit_dispatch.zig",
			old: `pub fn lookup(module_name: []const u8, field_name: []const u8) ?usize {
    if (!std.mem.eql(u8, module_name, "wasi_snapshot_preview1") and`,
			new: `pub fn lookup(module_name: []const u8, field_name: []const u8) ?usize {
    if (comptime @import("build_options").wasi_level == .none) return null;
    if (comptime @import("build_options").wasi_level != .none) {
        if (!std.mem.eql(u8, module_name, "wasi_snapshot_preview1") and`,
		},
		{
			file: "src/wasi/jit_dispatch.zig",
			old: `    for (table) |p| {
        if (std.mem.eql(u8, p.name, field_name)) return p.ptr;
    }
    return null;
}

/// Walk imports`,
			new: `    for (table) |p| {
        if (std.mem.eql(u8, p.name, field_name)) return p.ptr;
    }
    return null;
    }
}

/// Walk imports`,
		},
		// 9. support/dbg.zig, engine/setup.zig, engine/compile.zig, engine/codegen/shared/compile.zig, ir/analysis/liveness.zig, interp/mvp.zig
		{
			file: "src/support/dbg.zig",
			old:  `    if (builtin.mode == .fast or builtin.mode == .small) {`,
			new:  `    if (builtin.mode == .fast or builtin.mode == .small or builtin.os.tag == .freestanding) {`,
		},
		{
			file: "src/support/dbg.zig",
			old: `pub fn on(comptime mod: []const u8) bool {
    return enabled(mod);
}`,
			new: `pub fn on(comptime mod: []const u8) bool {
    if (builtin.os.tag == .freestanding) return false;
    return enabled(mod);
}`,
		},
		{
			file: "src/engine/setup.zig",
			old: `        if (f_off != linker.IMPORT_SENTINEL_OFFSET and dbg.on("jit.dump")) {
            std.debug.print("[jit.dump] func={d} runtime_addr=0x{x}\n", .{ i, funcptr });
        }`,
			new: `        if (comptime @import("builtin").os.tag != .freestanding) {
            if (f_off != linker.IMPORT_SENTINEL_OFFSET and dbg.on("jit.dump")) {
                std.debug.print("[jit.dump] func={d} runtime_addr=0x{x}\n", .{ i, funcptr });
            }
        }`,
		},
		{
			file: "src/engine/compile.zig",
			old: `        if (dbg.on("jit.dump")) {
            const wasm_idx = num_imports + @as(u32, @intCast(i));
            std.debug.print("[jit.dump] func={d} len={d} hex=", .{ wasm_idx, r.out.bytes.len });
            for (r.out.bytes) |b| std.debug.print("{x:0>2}", .{b});
            std.debug.print("\n", .{});
        }`,
			new: `        if (comptime @import("builtin").os.tag != .freestanding) {
            if (dbg.on("jit.dump")) {
                const wasm_idx = num_imports + @as(u32, @intCast(i));
                std.debug.print("[jit.dump] func={d} len={d} hex=", .{ wasm_idx, r.out.bytes.len });
                for (r.out.bytes) |b| std.debug.print("{x:0>2}", .{b});
                std.debug.print("\n", .{});
            }
        }`,
		},
		{
			file: "src/engine/codegen/shared/compile.zig",
			old: `    if (dbg.on("regverify")) {
        regalloc.verifyWith(&func, alloc, scratch_reservations) catch |e| {
            std.debug.print("[regverify] func[{d}] FAIL: {s} (n_slots={d})\n", .{ func_idx, @errorName(e), alloc.n_slots });
        };
    }`,
			new: `    if (comptime @import("builtin").os.tag != .freestanding) {
        if (dbg.on("regverify")) {
            regalloc.verifyWith(&func, alloc, scratch_reservations) catch |e| {
                std.debug.print("[regverify] func[{d}] FAIL: {s} (n_slots={d})\n", .{ func_idx, @errorName(e), alloc.n_slots });
            };
        }
    }`,
		},
		{
			file: "src/ir/analysis/liveness.zig",
			old:  `std.debug.print(`,
			new:  `if (comptime @import("builtin").os.tag != .freestanding) std.debug.print(`,
		},
		{
			file: "src/interp/mvp.zig",
			old:  `std.debug.print(`,
			new:  `if (comptime @import("builtin").os.tag != .freestanding) std.debug.print(`,
		},
		// 10. runtime/instance/memory_backing.zig: fixed-base lazy-committed linear memory on freestanding
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `const std = @import("std");
const guarded_mem = @import("../../platform/guarded_mem.zig");`,
			new: `const std = @import("std");
const builtin = @import("builtin");
const guarded_mem = @import("../../platform/guarded_mem.zig");

const freestanding_fixed_mem = if (builtin.os.tag == .freestanding) struct {
    extern fn mohabbat_mem_reserve(size: usize) callconv(.c) ?[*]u8;
    extern fn mohabbat_mem_commit(ptr: [*]u8, size: usize) callconv(.c) i32;
    extern fn mohabbat_raw_free(ptr: [*]u8, size: usize) callconv(.c) void;
    const max_guest_linear_bytes: usize = 4 * 1024 * 1024 * 1024;
} else struct {};`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `pub fn allocBacking(
    alloc: std.mem.Allocator,
    bytes_total: usize,
    idx_type: sections.MemoryEntry.IdxType,
    page_size_log2: u8,
) error{OutOfMemory}!Backing {`,
			new: `pub fn allocBacking(
    alloc: std.mem.Allocator,
    bytes_total: usize,
    idx_type: sections.MemoryEntry.IdxType,
    page_size_log2: u8,
) error{OutOfMemory}!Backing {
    if (comptime builtin.os.tag == .freestanding) {
        if (bytes_total > freestanding_fixed_mem.max_guest_linear_bytes) return error.OutOfMemory;
        const raw = freestanding_fixed_mem.mohabbat_mem_reserve(freestanding_fixed_mem.max_guest_linear_bytes) orelse return error.OutOfMemory;
        if (bytes_total > 0) {
            if (freestanding_fixed_mem.mohabbat_mem_commit(raw, bytes_total) != 0) {
                freestanding_fixed_mem.mohabbat_raw_free(raw, freestanding_fixed_mem.max_guest_linear_bytes);
                return error.OutOfMemory;
            }
            @memset(raw[0..bytes_total], 0);
        }
        const aligned: [*]align(guarded_mem.page_size) u8 = @ptrCast(@alignCast(raw));
        return .{
            .bytes = raw[0..bytes_total],
            .reservation = .{
                .base = aligned,
                .reserve_len = freestanding_fixed_mem.max_guest_linear_bytes,
                .committed = bytes_total,
            },
        };
    }`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `pub fn growGuarded(res: *guarded_mem.Reservation, new_bytes: usize) ?[]u8 {
    if (new_bytes > (1 << 32)) return null;`,
			new: `pub fn growGuarded(res: *guarded_mem.Reservation, new_bytes: usize) ?[]u8 {
    if (comptime builtin.os.tag == .freestanding) {
        if (new_bytes > res.reserve_len) return null;
        if (new_bytes > res.committed) {
            const delta = new_bytes - res.committed;
            if (freestanding_fixed_mem.mohabbat_mem_commit(res.base + res.committed, delta) != 0) return null;
            @memset(res.base[res.committed..new_bytes], 0);
            res.committed = new_bytes;
        }
        return res.base[0..new_bytes];
    }
    if (new_bytes > (1 << 32)) return null;`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `pub fn freeBacking(alloc: std.mem.Allocator, b: Backing) void {
    if (b.reservation) |res| {`,
			new: `pub fn freeBacking(alloc: std.mem.Allocator, b: Backing) void {
    if (comptime builtin.os.tag == .freestanding) {
        if (b.reservation) |res| {
            freestanding_fixed_mem.mohabbat_raw_free(res.base, res.reserve_len);
            return;
        }
        if (b.bytes.len > 0) alloc.free(b.bytes);
        return;
    }
    if (b.reservation) |res| {`,
		},
		// 12. Enable .jit engine on Linker + raise jit_host_bridge MAX_ARITY to 8
		{
			file: "src/api/handles.zig",
			old: `pub const HostFuncPayload = struct {
    callback: ?WasmFuncCallback = null,
    callback_env: ?WasmFuncCallbackEnv = null,
    env: ?*anyopaque = null,
    finalizer: ?*const fn (?*anyopaque) callconv(.c) void = null,
    params: []zir.ValType,
    results: []zir.ValType,
};`,
			new: `pub const JitCallbackFn = *const fn (*anyopaque, *anyopaque, []const Val, []Val) ?*anyopaque;

pub const HostFuncPayload = struct {
    callback: ?WasmFuncCallback = null,
    callback_env: ?WasmFuncCallbackEnv = null,
    jit_callback: ?JitCallbackFn = null,
    env: ?*anyopaque = null,
    finalizer: ?*const fn (?*anyopaque) callconv(.c) void = null,
    params: []zir.ValType,
    results: []zir.ValType,
};`,
		},
		{
			file: "src/api/jit_host_bridge.zig",
			old: `const MAX_ARITY = 4;`,
			new: `const MAX_ARITY = 8;`,
		},
		{
			file: "src/api/jit_host_bridge.zig",
			old: `    const trap: ?*Trap =
        if (payload.callback_env) |cb|
            cb(payload.env, &args_vec, &res_vec)
        else if (payload.callback) |cb|
            cb(&args_vec, &res_vec)
        else
            return trapResult(rt, r);`,
			new: `    const trap: ?*Trap =
        if (payload.jit_callback) |jcb|
            @ptrCast(@alignCast(jcb(@ptrCast(rt), payload.env.?, args, res_storage[0..nr])))
        else if (payload.callback_env) |cb|
            cb(payload.env, &args_vec, &res_vec)
        else if (payload.callback) |cb|
            cb(&args_vec, &res_vec)
        else
            return trapResult(rt, r);`,
		},
		{
			file: "src/api/jit_host_bridge.zig",
			old: `fn t4(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}`,
			new: `fn t4(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}
fn t5(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3, a4 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}
fn t6(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3, a4, a5 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}
fn t7(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3, a4, a5, a6 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}
fn t8(comptime K: usize, comptime r: RetKind) *const fn (*JitRuntime, u64, u64, u64, u64, u64, u64, u64, u64) callconv(.c) RT(r) {
    return &struct {
        fn f(rt: *JitRuntime, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64, a7: u64) callconv(.c) RT(r) {
            const a = [_]u64{ a0, a1, a2, a3, a4, a5, a6, a7 };
            return bridge(rt, K, &a, r);
        }
    }.f;
}`,
		},
		{
			file: "src/api/jit_host_bridge.zig",
			old: `            4 => ptrFor(t4, r, idx),
            else => null,`,
			new: `            4 => ptrFor(t4, r, idx),
            5 => ptrFor(t5, r, idx),
            6 => ptrFor(t6, r, idx),
            7 => ptrFor(t7, r, idx),
            8 => ptrFor(t8, r, idx),
            else => null,`,
		},
		{
			file: "src/zwasm/memory.zig",
			old: `const _runner = @import("../engine/runner.zig"); // ADR-0200 JIT engine (Zone 2; ` + "`lib`" + `-exempt)`,
			new: `const _runner = @import("../engine/runner.zig"); // ADR-0200 JIT engine (Zone 2; ` + "`lib`" + `-exempt)
const _jit_abi = @import("../engine/codegen/shared/jit_abi.zig");`,
		},
		{
			file: "src/zwasm/memory.zig",
			old: `    pub const Backing = union(enum) {
        interp: *_runtime.Runtime,
        jit: *_runner.JitInstance,
    };`,
			new: `    pub const Backing = union(enum) {
        interp: *_runtime.Runtime,
        jit: *_runner.JitInstance,
        jit_rt: *_jit_abi.JitRuntime,
    };`,
		},
		{
			file: "src/zwasm/memory.zig",
			old: `            .jit => |jit| jit.owned.rt.vm_base[0..jit.owned.rt.mem_limit],`,
			new: `            .jit => |jit| jit.owned.rt.vm_base[0..jit.owned.rt.mem_limit],
            .jit_rt => |jrt| jrt.vm_base[0..jrt.mem_limit],`,
		},
		{
			file: "src/zwasm/caller.zig",
			old: `const _runtime = @import("../runtime/runtime.zig");
const _memory = @import("memory.zig");

pub const Caller = struct {
    rt: *_runtime.Runtime,
    /// Host context registered with the import via ` + "`Linker.defineFuncCtx`" + `
    /// (wasmtime's ` + "`Caller::data`" + `). Null for ` + "`defineFunc`" + `-registered host fns
    /// that need no external state. Recover the typed pointer via ` + "`data`" + `.
    host_data: ?*anyopaque = null,

    pub fn memory(self: Caller) ?_memory.Memory {
        if (self.rt.memory.len == 0) return null;
        // Linker host-fn path is interp-only (ADR-0200): wrap the runtime.
        return .{ .backing = .{ .interp = self.rt } };
    }

    pub fn allocator(self: Caller) std.mem.Allocator {
        return self.rt.alloc;
    }`,
			new: `const _runtime = @import("../runtime/runtime.zig");
const _jit_abi = @import("../engine/codegen/shared/jit_abi.zig");
const _memory = @import("memory.zig");

pub const Caller = struct {
    rt: ?*_runtime.Runtime = null,
    jit_rt: ?*_jit_abi.JitRuntime = null,
    host_data: ?*anyopaque = null,

    pub fn memory(self: Caller) ?_memory.Memory {
        if (self.jit_rt) |jrt| {
            if (jrt.mem_limit == 0) return null;
            return .{ .backing = .{ .jit_rt = jrt } };
        }
        const rt = self.rt orelse return null;
        if (rt.memory.len == 0) return null;
        return .{ .backing = .{ .interp = rt } };
    }

    pub fn allocator(self: Caller) std.mem.Allocator {
        return self.rt.?.alloc;
    }`,
		},
		{
			file: "src/zwasm/host_func_marshal.zig",
			old: `const _caller = @import("caller.zig");

pub const Caller = _caller.Caller;`,
			new: `const _caller = @import("caller.zig");
const _api_handles = @import("../api/handles.zig");
const _jit_abi = @import("../engine/codegen/shared/jit_abi.zig");

pub const Caller = _caller.Caller;`,
		},
		{
			file: "src/zwasm/host_func_marshal.zig",
			old: `/// A RUNTIME-arity host fn:`,
			new: `fn valToZig(comptime T: type, v: _api_handles.Val) T {
    return switch (T) {
        i32 => v.of.i32,
        u32 => @bitCast(v.of.i32),
        i64 => v.of.i64,
        u64 => @bitCast(v.of.i64),
        f32 => v.of.f32,
        f64 => v.of.f64,
        else => @compileError("host fn: unsupported param type " ++ @typeName(T)),
    };
}

fn zigToVal(comptime T: type, v: T) _api_handles.Val {
    return switch (T) {
        i32 => .{ .kind = .i32, .of = .{ .i32 = v } },
        u32 => .{ .kind = .i32, .of = .{ .i32 = @bitCast(v) } },
        i64 => .{ .kind = .i64, .of = .{ .i64 = v } },
        u64 => .{ .kind = .i64, .of = .{ .i64 = @bitCast(v) } },
        f32 => .{ .kind = .f32, .of = .{ .f32 = v } },
        f64 => .{ .kind = .f64, .of = .{ .f64 = v } },
        else => @compileError("host fn: unsupported result type " ++ @typeName(T)),
    };
}

pub fn jitThunkFor(comptime Sig: type) _api_handles.JitCallbackFn {
    const fn_info = @typeInfo(Sig).@"fn";
    return struct {
        fn t(jit_rt_raw: *anyopaque, ctx: *anyopaque, args_vals: []const _api_handles.Val, res_vals: []_api_handles.Val) ?*anyopaque {
            const wrapper: *HostFnCtx(Sig) = @ptrCast(@alignCast(ctx));
            const jrt: *_jit_abi.JitRuntime = @ptrCast(@alignCast(jit_rt_raw));
            const ArgsT = std.meta.ArgsTuple(Sig);
            var args: ArgsT = undefined;
            inline for (1..fn_info.param_types.len) |i| {
                const PT = fn_info.param_types[i].?;
                args[i] = valToZig(PT, args_vals[i - 1]);
            }
            var caller: Caller = .{ .jit_rt = jrt, .host_data = wrapper.host_data };
            args[0] = &caller;
            const ret = @call(.auto, wrapper.user_fn, args);
            const Ret = fn_info.return_type.?;
            if (Ret == void) return null;
            switch (@typeInfo(Ret)) {
                .error_union => |eu| {
                    const ok = ret catch {
                        jrt.trap_flag = 1;
                        jrt.trap_kind = 19;
                        return null;
                    };
                    if (eu.payload != void) res_vals[0] = zigToVal(eu.payload, ok);
                },
                else => res_vals[0] = zigToVal(Ret, ret),
            }
            return null;
        }
    }.t;
}

/// A RUNTIME-arity host fn:`,
		},
		{
			file: "src/api/instance.zig",
			old: `fn hostFuncThunk(rt: *runtime.Runtime, ctx: *anyopaque) anyerror!void {`,
			new: `pub fn hostFuncThunkPtr() *const fn (*runtime.Runtime, *anyopaque) anyerror!void {
    return &hostFuncThunk;
}

fn hostFuncThunk(rt: *runtime.Runtime, ctx: *anyopaque) anyerror!void {`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `    pub const HostFuncEntry = struct {
        thunk_fn: *const fn (*_runtime.Runtime, *anyopaque) anyerror!void,
        ctx: *anyopaque,
        params: []const _zir.ValType,
        results: []const _zir.ValType,
    };`,
			new: `    pub const HostFuncEntry = struct {
        thunk_fn: *const fn (*_runtime.Runtime, *anyopaque) anyerror!void,
        jit_thunk_fn: ?_api_handles.JitCallbackFn = null,
        ctx: *anyopaque,
        params: []const _zir.ValType,
        results: []const _zir.ValType,
    };`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `const _api_instance = @import("../api/instance.zig");`,
			new: `const _api_instance = @import("../api/instance.zig");
const _api_handles = @import("../api/handles.zig");`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `            .payload = .{ .host_func = .{
                .thunk_fn = _marshal.thunkFor(Sig),
                .ctx = ctx_ptr,
                .params = sig.params,
                .results = sig.results,
            } },`,
			new: `            .payload = .{ .host_func = .{
                .thunk_fn = _marshal.thunkFor(Sig),
                .jit_thunk_fn = _marshal.jitThunkFor(Sig),
                .ctx = ctx_ptr,
                .params = sig.params,
                .results = sig.results,
            } },`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `                                bindings_list.append(scratch, .{
                                    .func = .{
                                        .host_call = .{ .fn_ptr = host.thunk_fn, .ctx = host.ctx },
                                        .source = .wasi,
                                    },
                                }) catch return error.OutOfMemory;`,
			new: `                                if (opts.engine != .interp and host.jit_thunk_fn != null) {
                                    const payload = self.engine.alloc.create(_api_handles.HostFuncPayload) catch return error.OutOfMemory;
                                    payload.* = .{
                                        .jit_callback = host.jit_thunk_fn,
                                        .env = host.ctx,
                                        .params = @constCast(host.params),
                                        .results = @constCast(host.results),
                                    };
                                    self.ctx_storage.append(self.engine.alloc, .{
                                        .ptr = payload,
                                        .destroy_fn = struct {
                                            fn d(a: Allocator, p: *anyopaque) void {
                                                a.destroy(@as(*_api_handles.HostFuncPayload, @ptrCast(@alignCast(p))));
                                            }
                                        }.d,
                                    }) catch return error.OutOfMemory;
                                    bindings_list.append(scratch, .{
                                        .func = .{
                                            .host_call = .{ .fn_ptr = _api_instance.hostFuncThunkPtr(), .ctx = payload },
                                            .source = .wasi,
                                        },
                                    }) catch return error.OutOfMemory;
                                } else {
                                    bindings_list.append(scratch, .{
                                        .func = .{
                                            .host_call = .{ .fn_ptr = host.thunk_fn, .ctx = host.ctx },
                                            .source = .wasi,
                                        },
                                    }) catch return error.OutOfMemory;
                                }`,
		},
		{
			file: "src/zwasm/linker.zig",
			old: `        const inst_ptr = _api_instance.instantiateInternal(mod.c_store, mod.c_handle, pre.asBuilder(), null, limits, .interp) orelse return error.InstantiateFailed;`,
			new: `        const inst_ptr = _api_instance.instantiateInternal(mod.c_store, mod.c_handle, pre.asBuilder(), null, limits, opts.engine) orelse return error.InstantiateFailed;`,
		},
		// 13. zwasm/instance.zig: read-only JIT code slab + func_entities accessor for profiler symbolization
		{
			file: "src/zwasm/instance.zig",
			old: `    fn jitHandle(self: *Instance) ?*_runner.JitInstance {
        const jp = self.handle.jit orelse return null;
        return @ptrCast(@alignCast(jp));
    }`,
			new: `    pub const JitCodeInfo = struct {
        code_base: usize,
        code_len: usize,
        func_entities_ptr: usize,
        func_entities_count: usize,
        func_entity_stride: usize,
        func_idx_off: usize,
        funcptr_off: usize,
    };

    pub fn jitCodeInfo(self: *Instance) ?JitCodeInfo {
        const jit = self.jitHandle() orelse return null;
        const fe = jit.owned.func_entities;
        const FE = @TypeOf(fe[0]);
        return .{
            .code_base = @intFromPtr(jit.compiled.module.block.bytes.ptr),
            .code_len = jit.compiled.module.block.bytes.len,
            .func_entities_ptr = if (fe.len > 0) @intFromPtr(fe.ptr) else 0,
            .func_entities_count = fe.len,
            .func_entity_stride = @sizeOf(FE),
            .func_idx_off = @offsetOf(FE, "func_idx"),
            .funcptr_off = @offsetOf(FE, "funcptr"),
        };
    }

    fn jitHandle(self: *Instance) ?*_runner.JitInstance {
        const jp = self.handle.jit orelse return null;
        return @ptrCast(@alignCast(jp));
    }`,
		},
		// 14. zwasm.zig: expose setBoundsChecks + classifyGuardFault + JitSlotHost for runtime/PAL VEH & kwemu JIT
		{
			file: "src/zwasm.zig",
			old:  `pub const Caller = @import("zwasm/caller.zig").Caller;`,
			new: `pub const Caller = @import("zwasm/caller.zig").Caller;
pub const JitSlotHost = @import("zwasm/jit_slot.zig").JitSlotHost;
pub const BoundsChecks = @import("engine/compile.zig").BoundsChecks;
pub fn setBoundsChecks(mode: BoundsChecks) void {
    @import("engine/compile.zig").setBoundsChecks(mode);
}
pub fn classifyGuardFault(fault_addr: usize, pc: usize) ?usize {
    return @import("platform/trap_registry.zig").classify(fault_addr, pc);
}`,
		},
		// 15. memory_backing.zig: 8 GiB+64 KiB guard-page reservation + trap_registry on freestanding
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `const guarded_mem = @import("../../platform/guarded_mem.zig");

const freestanding_fixed_mem = if (builtin.os.tag == .freestanding) struct {
    extern fn mohabbat_mem_reserve(size: usize) callconv(.c) ?[*]u8;
    extern fn mohabbat_mem_commit(ptr: [*]u8, size: usize) callconv(.c) i32;
    extern fn mohabbat_raw_free(ptr: [*]u8, size: usize) callconv(.c) void;
    const max_guest_linear_bytes: usize = 4 * 1024 * 1024 * 1024;
} else struct {};`,
			new: `const guarded_mem = @import("../../platform/guarded_mem.zig");
const trap_registry = @import("../../platform/trap_registry.zig");

const freestanding_fixed_mem = if (builtin.os.tag == .freestanding) struct {
    extern fn mohabbat_mem_reserve(size: usize) callconv(.c) ?[*]u8;
    extern fn mohabbat_mem_commit(ptr: [*]u8, size: usize) callconv(.c) i32;
    extern fn mohabbat_raw_free(ptr: [*]u8, size: usize) callconv(.c) void;
    const max_guest_linear_bytes: usize = (1 << 32) + (1 << 32) + (64 * 1024);
} else struct {};`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `pub fn qualifies(idx_type: sections.MemoryEntry.IdxType, page_size_log2: u8) bool {
    return guarded_mem.supported and idx_type == .i32 and page_size_log2 == 16;
}`,
			new: `pub fn qualifies(idx_type: sections.MemoryEntry.IdxType, page_size_log2: u8) bool {
    if (comptime builtin.os.tag == .freestanding) {
        return idx_type == .i32 and page_size_log2 == 16;
    }
    return guarded_mem.supported and idx_type == .i32 and page_size_log2 == 16;
}`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `    if (comptime builtin.os.tag == .freestanding) {
        if (bytes_total > freestanding_fixed_mem.max_guest_linear_bytes) return error.OutOfMemory;
        const raw = freestanding_fixed_mem.mohabbat_mem_reserve(freestanding_fixed_mem.max_guest_linear_bytes) orelse return error.OutOfMemory;
        if (bytes_total > 0) {
            if (freestanding_fixed_mem.mohabbat_mem_commit(raw, bytes_total) != 0) {
                freestanding_fixed_mem.mohabbat_raw_free(raw, freestanding_fixed_mem.max_guest_linear_bytes);
                return error.OutOfMemory;
            }
            @memset(raw[0..bytes_total], 0);
        }`,
			new: `    if (comptime builtin.os.tag == .freestanding) {
        if (bytes_total > (1 << 32)) return error.OutOfMemory;
        const raw = freestanding_fixed_mem.mohabbat_mem_reserve(freestanding_fixed_mem.max_guest_linear_bytes) orelse return error.OutOfMemory;
        if (bytes_total > 0) {
            if (freestanding_fixed_mem.mohabbat_mem_commit(raw, bytes_total) != 0) {
                freestanding_fixed_mem.mohabbat_raw_free(raw, freestanding_fixed_mem.max_guest_linear_bytes);
                return error.OutOfMemory;
            }
            @memset(raw[0..bytes_total], 0);
        }
        trap_registry.registerGuarded(@intFromPtr(raw), @intFromPtr(raw) + freestanding_fixed_mem.max_guest_linear_bytes) catch {
            freestanding_fixed_mem.mohabbat_raw_free(raw, freestanding_fixed_mem.max_guest_linear_bytes);
            return error.OutOfMemory;
        };`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `    if (comptime builtin.os.tag == .freestanding) {
        if (new_bytes > res.reserve_len) return null;`,
			new: `    if (comptime builtin.os.tag == .freestanding) {
        if (new_bytes > (1 << 32)) return null;`,
		},
		{
			file: "src/runtime/instance/memory_backing.zig",
			old: `    if (comptime builtin.os.tag == .freestanding) {
        if (b.reservation) |res| {
            freestanding_fixed_mem.mohabbat_raw_free(res.base, res.reserve_len);
            return;
        }`,
			new: `    if (comptime builtin.os.tag == .freestanding) {
        if (b.reservation) |res| {
            trap_registry.unregisterGuarded(@intFromPtr(res.base));
            freestanding_fixed_mem.mohabbat_raw_free(res.base, res.reserve_len);
            return;
        }`,
		},
		// 16. arm64/inst.zig: LDRSW Xt, [Xn, Xm, LSL #2] + 32-bit ADD/SUB imm12
		{
			file: "src/engine/codegen/arm64/inst.zig",
			old: `pub fn encLdrswXReg(rt: Xn, rn: Xn, rm: Xn) u32 {
    return 0xB8A06800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rt);
}`,
			new: `pub fn encLdrswXReg(rt: Xn, rn: Xn, rm: Xn) u32 {
    return 0xB8A06800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rt);
}
pub fn encLdrswXRegLsl2(rt: Xn, rn: Xn, rm: Xn) u32 {
    return 0xB8A07800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rt);
}
pub fn encAddImm12W(rd: Xn, rn: Xn, imm12: u12) u32 {
    return 0x11000000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | @as(u32, rd);
}
pub fn encSubImm12W(rd: Xn, rn: Xn, imm12: u12) u32 {
    return 0x51000000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | @as(u32, rd);
}`,
		},
		// 17. arm64/op_control.zig: comptime fuel/interrupt elision + O(1) br_table jump table
		{
			file: "src/engine/codegen/arm64/op_control.zig",
			old: `const std = @import("std");
const dbg = @import("../../../support/dbg.zig");`,
			new: `const std = @import("std");
const build_options = @import("build_options");
const dbg = @import("../../../support/dbg.zig");
const enable_fuel = if (@hasDecl(build_options, "enable_fuel")) build_options.enable_fuel else true;
const enable_interrupt = if (@hasDecl(build_options, "enable_interrupt")) build_options.enable_interrupt else true;`,
		},
		{
			file: "src/engine/codegen/arm64/op_control.zig",
			old: `pub fn emitBackEdgeInterruptPoll(ctx: *EmitCtx, read_after: ?inst.Xn) Error!void {
    if (read_after) |r| {
        if (pollWrites(r)) {
            dbg.print("codegen", "arm64/op_control: the back-edge poll would write X{d}, read after it\n", .{r});
            return Error.UnsupportedOp;
        }
    }
    // Skip disp = 4 words (LDR W17 / CMP W17 / B.NE), or 5 when B.NE expands.
    const a = poll_scratch[0];
    const b = poll_scratch[1];
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImm(a, abi.runtime_ptr_save_gpr, jit_abi.interrupt_ptr_off));
    const interrupt_skip: u32 = @intCast(ctx.buf.items.len);
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCbz(a, 4));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImmW(b, a, 0));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegW(b, 31));
    const fixup_at = try ctx.emitBranchRelax(.{ .b_cond = .ne });
    try ctx.back_edge_interrupt_fixups.append(ctx.allocator, fixup_at);
    if (fixup_at.is_long) {
        std.mem.writeInt(u32, ctx.buf.items[interrupt_skip..][0..4], inst.encCbz(a, 5), .little);
    }
    // ADR-0179 #3b / D-314 — fuel poll, beside the interrupt poll at every
    // back-edge (prologue sibling in emit.zig). ` + "`LDR W16 ← fuel_metered;" + `
    // CBZ W16, +6 (unmetered, +7 when B.MI expands); LDR X17 ← fuel_cell;
    // SUB X17, #1; STR X17; CMP X17, XZR; B.MI → back_edge_fuel_fixups` + "`" + `
    // (code 17, POST-frame stub). 7 instrs / 28 bytes (32 when long); total
    // back-edge poll block = 48 bytes.
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImmW(a, abi.runtime_ptr_save_gpr, jit_abi.fuel_metered_off));
    const fuel_skip: u32 = @intCast(ctx.buf.items.len);
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCbzW(a, 6));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImm(b, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encSubImm12(b, b, 1));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encStrImm(b, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegX(b, 31));
    const fuel_fixup_at = try ctx.emitBranchRelax(.{ .b_cond = .mi });
    try ctx.back_edge_fuel_fixups.append(ctx.allocator, fuel_fixup_at);
    if (fuel_fixup_at.is_long) {
        std.mem.writeInt(u32, ctx.buf.items[fuel_skip..][0..4], inst.encCbzW(a, 7), .little);
    }
}`,
			new: `pub fn emitBackEdgeInterruptPoll(ctx: *EmitCtx, read_after: ?inst.Xn) Error!void {
    if (comptime !enable_interrupt and !enable_fuel) return;
    if (read_after) |r| {
        if (pollWrites(r)) {
            dbg.print("codegen", "arm64/op_control: the back-edge poll would write X{d}, read after it\n", .{r});
            return Error.UnsupportedOp;
        }
    }
    const a = poll_scratch[0];
    const b = poll_scratch[1];
    if (comptime enable_interrupt) {
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImm(a, abi.runtime_ptr_save_gpr, jit_abi.interrupt_ptr_off));
        const interrupt_skip: u32 = @intCast(ctx.buf.items.len);
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCbz(a, 4));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImmW(b, a, 0));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegW(b, 31));
        const fixup_at = try ctx.emitBranchRelax(.{ .b_cond = .ne });
        try ctx.back_edge_interrupt_fixups.append(ctx.allocator, fixup_at);
        if (fixup_at.is_long) {
            std.mem.writeInt(u32, ctx.buf.items[interrupt_skip..][0..4], inst.encCbz(a, 5), .little);
        }
    }
    if (comptime enable_fuel) {
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImmW(a, abi.runtime_ptr_save_gpr, jit_abi.fuel_metered_off));
        const fuel_skip: u32 = @intCast(ctx.buf.items.len);
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCbzW(a, 6));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrImm(b, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encSubImm12(b, b, 1));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encStrImm(b, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegX(b, 31));
        const fuel_fixup_at = try ctx.emitBranchRelax(.{ .b_cond = .mi });
        try ctx.back_edge_fuel_fixups.append(ctx.allocator, fuel_fixup_at);
        if (fuel_fixup_at.is_long) {
            std.mem.writeInt(u32, ctx.buf.items[fuel_skip..][0..4], inst.encCbzW(a, 7), .little);
        }
    }
}`,
		},
		{
			file: "src/engine/codegen/arm64/op_control.zig",
			old: `pub fn emitBrTable(ctx: *EmitCtx, ins: *const ZirInstr) Error!void {
    if (ctx.pushed_vregs.items.len < 1) return Error.AllocationMissing;
    const idx_vreg = ctx.pushed_vregs.pop().?;
    const wn = try gpr.gprLoadSpilled(ctx.allocator, ctx.buf, ctx.alloc, ctx.spill_base_off, idx_vreg, 0);
    const count = ins.payload;
    const start = ins.extra;
    const targets = ctx.func.branch_targets.items;
    if (start + count >= targets.len) return Error.UnsupportedOp;

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // D-118: per-case CMP. Cases
        // i < 4096 fit ` + "`CMP Wn, #imm12`" + ` directly; for the wider
        // range (Wasm spec §3.4.5 br_table has no upper bound on
        // case count — br_table.wast ` + "`large`" + ` declares 16149
        // targets), materialise the imm into W16 via MOVZ + MOVK
        // and CMP Wn, W16. W16 / X16 is an intra-procedure scratch
        // outside the regalloc pool, safe to clobber here.
        if (i < (@as(u32, 1) << 12)) {
            try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpImmW(wn, @intCast(i)));
        } else {
            const lo16: u16 = @intCast(i & 0xFFFF);
            const hi16: u16 = @intCast((i >> 16) & 0xFFFF);
            try gpr.writeU32(ctx.allocator, ctx.buf, inst.encMovzImm16(16, lo16));
            if (hi16 != 0) {
                try gpr.writeU32(ctx.allocator, ctx.buf, inst.encMovkImm16(16, hi16, 1));
            }
            try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegW(wn, 16));
        }
        // D-093: emitBranchToDepth may now emit MOVs +
        // B (when forward target is ` + "`.block`" + ` with merge
        // already captured). Patch B.NE-skip's disp after the
        // case body lands so it covers the actual span. Earlier code
        // used a fixed disp of 2 words (= skip a single 4-byte
        // B). Variable disp keeps the skip correct when MOVs
        // are emitted between B.NE and the per-case B.
        const bne_at: u32 = @intCast(ctx.buf.items.len);
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encBCond(.ne, 0));
        try emitBranchToDepth(ctx, targets[start + i]);
        const after: u32 = @intCast(ctx.buf.items.len);
        const disp_words = try gpr.rel(i19, bne_at, after);
        std.mem.writeInt(u32, ctx.buf.items[bne_at..][0..4], inst.encBCond(.ne, disp_words), .little);
    }
    try emitBranchToDepth(ctx, targets[start + count]);
}`,
			new: `pub fn emitBrTable(ctx: *EmitCtx, ins: *const ZirInstr) Error!void {
    if (ctx.pushed_vregs.items.len < 1) return Error.AllocationMissing;
    const idx_vreg = ctx.pushed_vregs.pop().?;
    const wn = try gpr.gprLoadSpilled(ctx.allocator, ctx.buf, ctx.alloc, ctx.spill_base_off, idx_vreg, 0);
    const count = ins.payload;
    const start = ins.extra;
    const targets = ctx.func.branch_targets.items;
    if (start + count >= targets.len) return Error.UnsupportedOp;

    if (count <= 4) {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpImmW(wn, @intCast(i)));
            const bne_at: u32 = @intCast(ctx.buf.items.len);
            try gpr.writeU32(ctx.allocator, ctx.buf, inst.encBCond(.ne, 0));
            try emitBranchToDepth(ctx, targets[start + i]);
            const after: u32 = @intCast(ctx.buf.items.len);
            const disp_words = try gpr.rel(i19, bne_at, after);
            std.mem.writeInt(u32, ctx.buf.items[bne_at..][0..4], inst.encBCond(.ne, disp_words), .little);
        }
        try emitBranchToDepth(ctx, targets[start + count]);
        return;
    }

    if (count < (@as(u32, 1) << 12)) {
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpImmW(wn, @intCast(count)));
    } else {
        const lo16: u16 = @intCast(count & 0xFFFF);
        const hi16: u16 = @intCast((count >> 16) & 0xFFFF);
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encMovzImm16(16, lo16));
        if (hi16 != 0) try gpr.writeU32(ctx.allocator, ctx.buf, inst.encMovkImm16(16, hi16, 1));
        try gpr.writeU32(ctx.allocator, ctx.buf, inst.encCmpRegW(wn, 16));
    }
    const default_fixup = try ctx.emitBranchRelax(.{ .b_cond = .hs });
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encOrrRegW(17, 31, wn));
    const adr_at: u32 = @intCast(ctx.buf.items.len);
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encAdr(16, 0));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encLdrswXRegLsl2(17, 16, 17));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encAddReg(16, 16, 17));
    try gpr.writeU32(ctx.allocator, ctx.buf, inst.encBr(16));

    const table_start: u32 = @intCast(ctx.buf.items.len);
    std.mem.writeInt(u32, ctx.buf.items[adr_at..][0..4], inst.encAdr(16, @intCast(table_start - adr_at)), .little);
    try ctx.buf.appendNTimes(ctx.allocator, 0, @as(usize, count) * 4);

    var tramp_offs = std.AutoHashMap(u32, u32).init(ctx.allocator);
    defer tramp_offs.deinit();
    var k: u32 = 0;
    while (k <= count) : (k += 1) {
        const depth = targets[start + k];
        if (!tramp_offs.contains(depth)) {
            const off: u32 = @intCast(ctx.buf.items.len);
            try emitBranchToDepth(ctx, depth);
            try tramp_offs.put(depth, off);
        }
    }
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const off = tramp_offs.get(targets[start + i]).?;
        const rel_off: i32 = @intCast(@as(i64, off) - @as(i64, table_start));
        std.mem.writeInt(i32, ctx.buf.items[table_start + i * 4 ..][0..4], rel_off, .little);
    }
    try ctx.branch_relaxation.patch(default_fixup, tramp_offs.get(targets[start + count]).?);
}

pub fn canFuseBrIf(ctx: *const EmitCtx, ins: *const ZirInstr) bool {
    if (ins.payload >= ctx.labels.items.len) return false;
    const tgt_idx = ctx.labels.items.len - 1 - ins.payload;
    const lbl = ctx.labels.items[tgt_idx];
    if (lbl.kind == .loop) {
        return !enable_interrupt and !enable_fuel and lbl.param_arity == 0;
    }
    return lbl.result_arity == 0;
}

pub fn emitBrIfCond(ctx: *EmitCtx, ins: *const ZirInstr, cond: inst.Cond) Error!void {
    const tgt_idx = ctx.labels.items.len - 1 - ins.payload;
    const fixup_at = try ctx.emitBranchRelax(.{ .b_cond = cond });
    if (ctx.labels.items[tgt_idx].kind == .loop) {
        try ctx.branch_relaxation.patch(fixup_at, ctx.labels.items[tgt_idx].target_byte_offset);
    } else {
        try ctx.labels.items[tgt_idx].pending.append(ctx.allocator, .{ .cbnz_w = fixup_at });
    }
}

pub fn emitIfCond(ctx: *EmitCtx, ins: *const ZirInstr, cond: inst.Cond) Error!void {
    const ar = merge_mov.unpackBlockArity(ins.extra);
    if (ar.results > merge_top_vregs_cap) return Error.UnsupportedOp;
    if (ar.params > merge_top_vregs_cap) return Error.UnsupportedOp;
    const skip_fixup = try ctx.emitBranchRelax(.{ .b_cond = inst.invertCond(cond) });
    var param_top_vregs: [merge_top_vregs_cap]u32 = undefined;
    if (ar.params > 0) {
        if (ctx.pushed_vregs.items.len < ar.params) return Error.AllocationMissing;
        const base = ctx.pushed_vregs.items.len - ar.params;
        var i: u32 = 0;
        while (i < ar.params) : (i += 1) {
            param_top_vregs[i] = ctx.pushed_vregs.items[base + i];
        }
    }
    const params_are_merge = zir.ifParamsAreMerge(ctx.func, ins.*);
    try ctx.labels.append(ctx.allocator, .{
        .kind = .if_then,
        .target_byte_offset = 0,
        .pending = .empty,
        .if_skip_fixup = skip_fixup,
        .merge_top_vregs = if (params_are_merge) param_top_vregs else undefined,
        .merge_captured = params_are_merge,
        .result_arity = ar.results,
        .param_arity = ar.params,
        .entry_stack_depth = @intCast(ctx.pushed_vregs.items.len),
        .param_top_vregs = param_top_vregs,
    });
}`,
		},
		// 18. arm64/emit.zig: comptime fuel/interrupt/exec_flag elision
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `const wasm_v3_plus = @backingInt(build_options.wasm_level) >=
    @backingInt(@TypeOf(build_options.wasm_level).v3_0);`,
			new: `const wasm_v3_plus = @backingInt(build_options.wasm_level) >=
    @backingInt(@TypeOf(build_options.wasm_level).v3_0);
const enable_fuel = if (@hasDecl(build_options, "enable_fuel")) build_options.enable_fuel else true;
const enable_interrupt = if (@hasDecl(build_options, "enable_interrupt")) build_options.enable_interrupt else true;
const emit_exec_flag = if (@hasDecl(build_options, "emit_exec_flag")) build_options.emit_exec_flag else true;`,
		},
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `    try gpr.writeU32(allocator, &buf, inst.encLdrImm(16, abi.runtime_ptr_save_gpr, jit_abi.interrupt_ptr_off));
    const interrupt_skip_byte: u32 = @intCast(buf.items.len);
    try gpr.writeU32(allocator, &buf, inst.encCbz(16, 4));
    try gpr.writeU32(allocator, &buf, inst.encLdrImmW(17, 16, 0));
    try gpr.writeU32(allocator, &buf, inst.encCmpRegW(17, 31));
    const interrupt_probe_fixup = try branch_relaxation.emit(.{ .b_cond = .ne });
    if (interrupt_probe_fixup.is_long) {
        std.mem.writeInt(u32, buf.items[interrupt_skip_byte..][0..4], inst.encCbz(16, 5), .little);
    }
    // ADR-0179 #3b / D-314 — fuel poll (prologue crossing). ` + "`LDR W16 ←" + `
    // fuel_metered; CBZ W16, skip (unmetered → load + not-taken branch only);
    // LDR X17 ← fuel_cell; SUB X17, #1; STR X17 → fuel_cell; CMP X17, XZR;
    // B.MI` + "` → the out-of-fuel stub (code 17, fb=0 pre-frame). Plain SUB (not" + `
    // SUBS) + CMP so the patcher sees the canonical CMP+B.cond pair. Skip
    // disp = 6 words (over LDR/SUB/STR/CMP/B.MI), or 7 when B.MI expands.
    try gpr.writeU32(allocator, &buf, inst.encLdrImmW(16, abi.runtime_ptr_save_gpr, jit_abi.fuel_metered_off));
    const fuel_skip_byte: u32 = @intCast(buf.items.len);
    try gpr.writeU32(allocator, &buf, inst.encCbzW(16, 6));
    try gpr.writeU32(allocator, &buf, inst.encLdrImm(17, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
    try gpr.writeU32(allocator, &buf, inst.encSubImm12(17, 17, 1));
    try gpr.writeU32(allocator, &buf, inst.encStrImm(17, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
    try gpr.writeU32(allocator, &buf, inst.encCmpRegX(17, 31));
    const fuel_probe_fixup = try branch_relaxation.emit(.{ .b_cond = .mi });
    if (fuel_probe_fixup.is_long) {
        std.mem.writeInt(u32, buf.items[fuel_skip_byte..][0..4], inst.encCbzW(16, 7), .little);
    }
    // JIT-execution sentinel (ADR-0034): write 1 to
    // ` + "`JitRuntime.jit_executed_flag`" + ` so post-call readers can
    // distinguish "JIT body actually ran" from "compile-passed but
    // never invoked". MOVZ X17, #1 (W17 = 1) + STR W17, [X19,
    // #flag_off]. X17 = IP1 (Arm IHI 0055 §6.4 caller-saved scratch);
    // safe to clobber since the body has not started yet. 8 bytes /
    // 2 insns; runs unconditionally per ROADMAP §A12 (no build-flag
    // gate; cost amortised below bench noise).
    try gpr.writeU32(allocator, &buf, inst.encMovzImm16(17, 1));
    try gpr.writeU32(allocator, &buf, inst.encStrImmW(17, abi.runtime_ptr_save_gpr, jit_abi.jit_executed_flag_off));`,
			new: `    const interrupt_probe_fixup = if (comptime enable_interrupt) blk: {
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(16, abi.runtime_ptr_save_gpr, jit_abi.interrupt_ptr_off));
        const interrupt_skip_byte: u32 = @intCast(buf.items.len);
        try gpr.writeU32(allocator, &buf, inst.encCbz(16, 4));
        try gpr.writeU32(allocator, &buf, inst.encLdrImmW(17, 16, 0));
        try gpr.writeU32(allocator, &buf, inst.encCmpRegW(17, 31));
        const fx = try branch_relaxation.emit(.{ .b_cond = .ne });
        if (fx.is_long) {
            std.mem.writeInt(u32, buf.items[interrupt_skip_byte..][0..4], inst.encCbz(16, 5), .little);
        }
        break :blk fx;
    } else undefined;
    const fuel_probe_fixup = if (comptime enable_fuel) blk: {
        try gpr.writeU32(allocator, &buf, inst.encLdrImmW(16, abi.runtime_ptr_save_gpr, jit_abi.fuel_metered_off));
        const fuel_skip_byte: u32 = @intCast(buf.items.len);
        try gpr.writeU32(allocator, &buf, inst.encCbzW(16, 6));
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(17, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
        try gpr.writeU32(allocator, &buf, inst.encSubImm12(17, 17, 1));
        try gpr.writeU32(allocator, &buf, inst.encStrImm(17, abi.runtime_ptr_save_gpr, jit_abi.fuel_cell_off));
        try gpr.writeU32(allocator, &buf, inst.encCmpRegX(17, 31));
        const fx = try branch_relaxation.emit(.{ .b_cond = .mi });
        if (fx.is_long) {
            std.mem.writeInt(u32, buf.items[fuel_skip_byte..][0..4], inst.encCbzW(16, 7), .little);
        }
        break :blk fx;
    } else undefined;
    if (comptime emit_exec_flag) {
        try gpr.writeU32(allocator, &buf, inst.encMovzImm16(17, 1));
        try gpr.writeU32(allocator, &buf, inst.encStrImmW(17, abi.runtime_ptr_save_gpr, jit_abi.jit_executed_flag_off));
    }`,
		},
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `                try EmitCindStub.emit(allocator, &buf, &[_]ctx_mod.BranchFixup{interrupt_probe_fixup}, 16, 0, &branch_relaxation);
                // ADR-0179 #3b / D-314 — prologue out-of-fuel stub (code 17, fb=0).
                try EmitCindStub.emit(allocator, &buf, &[_]ctx_mod.BranchFixup{fuel_probe_fixup}, 17, 0, &branch_relaxation);`,
			new: `                if (comptime enable_interrupt) {
                    try EmitCindStub.emit(allocator, &buf, &[_]ctx_mod.BranchFixup{interrupt_probe_fixup}, 16, 0, &branch_relaxation);
                }
                if (comptime enable_fuel) {
                    try EmitCindStub.emit(allocator, &buf, &[_]ctx_mod.BranchFixup{fuel_probe_fixup}, 17, 0, &branch_relaxation);
                }`,
		},
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `    try gpr.writeU32(allocator, &buf, inst.encLdrImm(28, 0, jit_abi.vm_base_off));
    try gpr.writeU32(allocator, &buf, inst.encLdrImm(27, 0, jit_abi.mem_limit_off));
    try gpr.writeU32(allocator, &buf, inst.encLdrImm(26, 0, jit_abi.funcptr_base_off));
    try gpr.writeU32(allocator, &buf, inst.encLdrImm(25, 0, jit_abi.table_size_off));
    try gpr.writeU32(allocator, &buf, inst.encLdrImm(24, 0, jit_abi.typeidx_base_off));`,
			new: `    var uses_mem = false;
    var uses_mem_limit = false;
    var uses_table = false;
    for (func.instrs.items) |scan_ins| {
			    switch (scan_ins.op) {
			        .@"i32.load", .@"i64.load", .@"f32.load", .@"f64.load",
			        .@"i32.load8_s", .@"i32.load8_u", .@"i32.load16_s", .@"i32.load16_u",
			        .@"i64.load8_s", .@"i64.load8_u", .@"i64.load16_s", .@"i64.load16_u",
			        .@"i64.load32_s", .@"i64.load32_u",
			        .@"i32.store", .@"i64.store", .@"f32.store", .@"f64.store",
			        .@"i32.store8", .@"i32.store16", .@"i64.store8", .@"i64.store16", .@"i64.store32",
			        => {
			            uses_mem = true;
			            if (!bounds_elided or memory0_idx_type == .i64) uses_mem_limit = true;
			        },
			        .@"v128.load", .@"v128.store",
			        .@"v128.load8x8_s", .@"v128.load8x8_u", .@"v128.load16x4_s", .@"v128.load16x4_u",
			        .@"v128.load32x2_s", .@"v128.load32x2_u",
			        .@"v128.load8_splat", .@"v128.load16_splat", .@"v128.load32_splat", .@"v128.load64_splat",
			        .@"v128.load32_zero", .@"v128.load64_zero",
			        .@"v128.load8_lane", .@"v128.load16_lane", .@"v128.load32_lane", .@"v128.load64_lane",
			        .@"v128.store8_lane", .@"v128.store16_lane", .@"v128.store32_lane", .@"v128.store64_lane",
			        .@"memory.size", .@"memory.grow", .@"memory.copy", .@"memory.fill", .@"memory.init",
			        .@"i32.atomic.load", .@"i64.atomic.load", .@"i32.atomic.load8_u", .@"i32.atomic.load16_u",
			        .@"i64.atomic.load8_u", .@"i64.atomic.load16_u", .@"i64.atomic.load32_u",
			        .@"i32.atomic.store", .@"i64.atomic.store", .@"i32.atomic.store8", .@"i32.atomic.store16",
			        .@"i64.atomic.store8", .@"i64.atomic.store16", .@"i64.atomic.store32",
			        .@"i32.atomic.rmw.add", .@"i64.atomic.rmw.add", .@"i32.atomic.rmw8.add_u", .@"i32.atomic.rmw16.add_u",
			        .@"i64.atomic.rmw8.add_u", .@"i64.atomic.rmw16.add_u", .@"i64.atomic.rmw32.add_u",
			        .@"i32.atomic.rmw.sub", .@"i64.atomic.rmw.sub", .@"i32.atomic.rmw8.sub_u", .@"i32.atomic.rmw16.sub_u",
			        .@"i64.atomic.rmw8.sub_u", .@"i64.atomic.rmw16.sub_u", .@"i64.atomic.rmw32.sub_u",
			        .@"i32.atomic.rmw.and", .@"i64.atomic.rmw.and", .@"i32.atomic.rmw8.and_u", .@"i32.atomic.rmw16.and_u",
			        .@"i64.atomic.rmw8.and_u", .@"i64.atomic.rmw16.and_u", .@"i64.atomic.rmw32.and_u",
			        .@"i32.atomic.rmw.or", .@"i64.atomic.rmw.or", .@"i32.atomic.rmw8.or_u", .@"i32.atomic.rmw16.or_u",
			        .@"i64.atomic.rmw8.or_u", .@"i64.atomic.rmw16.or_u", .@"i64.atomic.rmw32.or_u",
			        .@"i32.atomic.rmw.xor", .@"i64.atomic.rmw.xor", .@"i32.atomic.rmw8.xor_u", .@"i32.atomic.rmw16.xor_u",
			        .@"i64.atomic.rmw8.xor_u", .@"i64.atomic.rmw16.xor_u", .@"i64.atomic.rmw32.xor_u",
			        .@"i32.atomic.rmw.xchg", .@"i64.atomic.rmw.xchg", .@"i32.atomic.rmw8.xchg_u", .@"i32.atomic.rmw16.xchg_u",
			        .@"i64.atomic.rmw8.xchg_u", .@"i64.atomic.rmw16.xchg_u", .@"i64.atomic.rmw32.xchg_u",
			        .@"i32.atomic.rmw.cmpxchg", .@"i64.atomic.rmw.cmpxchg", .@"i32.atomic.rmw8.cmpxchg_u", .@"i32.atomic.rmw16.cmpxchg_u",
			        .@"i64.atomic.rmw8.cmpxchg_u", .@"i64.atomic.rmw16.cmpxchg_u", .@"i64.atomic.rmw32.cmpxchg_u",
			        .@"memory.atomic.wait32", .@"memory.atomic.wait64", .@"memory.atomic.notify",
			        => {
			            uses_mem = true;
                uses_mem_limit = true;
			        },
			        .call_indirect, .return_call_indirect,
			        .@"table.get", .@"table.set", .@"table.size", .@"table.grow", .@"table.fill", .@"table.copy", .@"table.init",
			        => uses_table = true,
			        else => {},
        }
    }
    if (uses_mem) {
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(28, 0, jit_abi.vm_base_off));
    }
    if (uses_mem_limit) {
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(27, 0, jit_abi.mem_limit_off));
    }
    if (uses_table) {
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(26, 0, jit_abi.funcptr_base_off));
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(25, 0, jit_abi.table_size_off));
        try gpr.writeU32(allocator, &buf, inst.encLdrImm(24, 0, jit_abi.typeidx_base_off));
    }`,
		},
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `    var dead_code: bool = false;
    const parity_on = liveness_parity.on();
    for (func.instrs.items, 0..) |ins, pc| {`,
			new: `    var dead_code: bool = false;
    const parity_on = liveness_parity.on();
    var pc: usize = 0;
    while (pc < func.instrs.items.len) : (pc += 1) {
        const ins = func.instrs.items[pc];`,
		},
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `        if (try dispatch_collector.dispatch(.arm64, ins.op, .{ &ctx, &ins })) {
            continue;
        }`,
			new: `        if (!dead_code and !parity_on and pc + 1 < func.instrs.items.len) {
            const next_ins = func.instrs.items[pc + 1];
            // 1. i32.wrap_i64 + scalar load: emitMemOp already reads low 32 bits via ORR W16, WZR, W_addr.
            if (ins.op == .@"i32.wrap_i64") {
                const is_scalar_load = switch (next_ins.op) {
                    .@"i32.load", .@"i64.load", .@"f32.load", .@"f64.load",
                    .@"i32.load8_s", .@"i32.load8_u", .@"i32.load16_s", .@"i32.load16_u",
                    .@"i64.load8_s", .@"i64.load8_u", .@"i64.load16_s", .@"i64.load16_u",
                    .@"i64.load32_s", .@"i64.load32_u", => true,
                    else => false,
                };
                if (is_scalar_load and next_vreg < alloc.slots.len) {
                    next_vreg += 1;
                    continue;
                }
            }
            // 2. Small const (0..4095) + add/sub/cmp (+ optional br_if/if)
            if (ins.op == .@"i32.const" or ins.op == .@"i64.const") {
                const is64 = ins.op == .@"i64.const";
                const imm_u64: u64 = if (is64) (@as(u64, ins.extra) << 32) | @as(u64, ins.payload) else @as(u64, @as(u32, @truncate(ins.payload)));
                if (imm_u64 <= 4095 and pushed_vregs.items.len >= 1 and next_vreg + 1 < alloc.slots.len) {
                    const imm12: u12 = @intCast(imm_u64);
                    const is_add = (!is64 and next_ins.op == .@"i32.add") or (is64 and next_ins.op == .@"i64.add");
                    const is_sub = (!is64 and next_ins.op == .@"i32.sub") or (is64 and next_ins.op == .@"i64.sub");
                    if (is_add or is_sub) {
                        const lhs = pushed_vregs.pop().?;
                        const v_res = next_vreg + 1;
                        next_vreg += 2;
                        const rn = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, lhs, 0);
                        const rd = try gpr.gprDefSpilled(alloc, v_res, 0);
                        const word = if (is64)
                            (if (is_add) inst.encAddImm12(rd, rn, imm12) else inst.encSubImm12(rd, rn, imm12))
                        else
                            (if (is_add) inst.encAddImm12W(rd, rn, imm12) else inst.encSubImm12W(rd, rn, imm12));
                        try gpr.writeU32(allocator, &buf, word);
                        try gpr.gprStoreSpilled(allocator, &buf, alloc, spill_base_off, v_res, 0);
                        try pushed_vregs.append(allocator, v_res);
                        pc += 1;
                        continue;
                    }
                    const cmp_cond: ?inst.Cond = if (!is64) switch (next_ins.op) {
                        .@"i32.eq" => .eq, .@"i32.ne" => .ne,
                        .@"i32.lt_s" => .lt, .@"i32.lt_u" => .lo,
                        .@"i32.gt_s" => .gt, .@"i32.gt_u" => .hi,
                        .@"i32.le_s" => .le, .@"i32.le_u" => .ls,
                        .@"i32.ge_s" => .ge, .@"i32.ge_u" => .hs,
                        else => null,
                    } else switch (next_ins.op) {
                        .@"i64.eq" => .eq, .@"i64.ne" => .ne,
                        .@"i64.lt_s" => .lt, .@"i64.lt_u" => .lo,
                        .@"i64.gt_s" => .gt, .@"i64.gt_u" => .hi,
                        .@"i64.le_s" => .le, .@"i64.le_u" => .ls,
                        .@"i64.ge_s" => .ge, .@"i64.ge_u" => .hs,
                        else => null,
                    };
                    if (cmp_cond) |cond| {
                        const lhs = pushed_vregs.pop().?;
                        const rn = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, lhs, 0);
                        try gpr.writeU32(allocator, &buf, if (is64) inst.encCmpImmX(rn, imm12) else inst.encCmpImmW(rn, imm12));
                        if (pc + 2 < func.instrs.items.len) {
                            const br_ins = func.instrs.items[pc + 2];
                            if (br_ins.op == .br_if and op_control.canFuseBrIf(&ctx, &br_ins)) {
                                next_vreg += 2;
                                try op_control.emitBrIfCond(&ctx, &br_ins, cond);
                                pc += 2;
                                continue;
                            } else if (br_ins.op == .@"if") {
                                const ar_check = @import("op_control_merge_mov.zig").unpackBlockArity(br_ins.extra);
                                if (ar_check.results <= 8 and ar_check.params <= 8) {
                                    next_vreg += 2;
                                    try op_control.emitIfCond(&ctx, &br_ins, cond);
                                    pc += 2;
                                    continue;
                                }
                            }
                        }
                        const v_res = next_vreg + 1;
                        next_vreg += 2;
                        const wd = try gpr.gprDefSpilled(alloc, v_res, 0);
                        try gpr.writeU32(allocator, &buf, inst.encCsetW(wd, cond));
                        try gpr.gprStoreSpilled(allocator, &buf, alloc, spill_base_off, v_res, 0);
                        try pushed_vregs.append(allocator, v_res);
                        pc += 1;
                        continue;
                    }
                }
            }
            // 3. Compare / eqz + br_if / if
            const cmp2: ?struct { is64: bool, is_eqz: bool, cond: inst.Cond } = switch (ins.op) {
                .@"i32.eqz" => .{ .is64 = false, .is_eqz = true, .cond = .eq },
                .@"i32.eq" => .{ .is64 = false, .is_eqz = false, .cond = .eq },
                .@"i32.ne" => .{ .is64 = false, .is_eqz = false, .cond = .ne },
                .@"i32.lt_s" => .{ .is64 = false, .is_eqz = false, .cond = .lt },
                .@"i32.lt_u" => .{ .is64 = false, .is_eqz = false, .cond = .lo },
                .@"i32.gt_s" => .{ .is64 = false, .is_eqz = false, .cond = .gt },
                .@"i32.gt_u" => .{ .is64 = false, .is_eqz = false, .cond = .hi },
                .@"i32.le_s" => .{ .is64 = false, .is_eqz = false, .cond = .le },
                .@"i32.le_u" => .{ .is64 = false, .is_eqz = false, .cond = .ls },
                .@"i32.ge_s" => .{ .is64 = false, .is_eqz = false, .cond = .ge },
                .@"i32.ge_u" => .{ .is64 = false, .is_eqz = false, .cond = .hs },
                .@"i64.eqz" => .{ .is64 = true, .is_eqz = true, .cond = .eq },
                .@"i64.eq" => .{ .is64 = true, .is_eqz = false, .cond = .eq },
                .@"i64.ne" => .{ .is64 = true, .is_eqz = false, .cond = .ne },
                .@"i64.lt_s" => .{ .is64 = true, .is_eqz = false, .cond = .lt },
                .@"i64.lt_u" => .{ .is64 = true, .is_eqz = false, .cond = .lo },
                .@"i64.gt_s" => .{ .is64 = true, .is_eqz = false, .cond = .gt },
                .@"i64.gt_u" => .{ .is64 = true, .is_eqz = false, .cond = .hi },
                .@"i64.le_s" => .{ .is64 = true, .is_eqz = false, .cond = .le },
                .@"i64.le_u" => .{ .is64 = true, .is_eqz = false, .cond = .ls },
                .@"i64.ge_s" => .{ .is64 = true, .is_eqz = false, .cond = .ge },
                .@"i64.ge_u" => .{ .is64 = true, .is_eqz = false, .cond = .hs },
                else => null,
            };
            if (cmp2) |c| {
                const need_ops: usize = if (c.is_eqz) 1 else 2;
                const fuse_br_if = next_ins.op == .br_if and op_control.canFuseBrIf(&ctx, &next_ins);
                const fuse_if = next_ins.op == .@"if" and blk_if: {
                    const ar_check = @import("op_control_merge_mov.zig").unpackBlockArity(next_ins.extra);
                    break :blk_if ar_check.results <= 8 and ar_check.params <= 8;
                };
                if ((fuse_br_if or fuse_if) and pushed_vregs.items.len >= need_ops and next_vreg < alloc.slots.len) {
                    if (c.is_eqz) {
                        const src = pushed_vregs.pop().?;
                        const rn = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, src, 0);
                        try gpr.writeU32(allocator, &buf, if (c.is64) inst.encCmpImmX(rn, 0) else inst.encCmpImmW(rn, 0));
                    } else {
                        const rhs = pushed_vregs.pop().?;
                        const lhs = pushed_vregs.pop().?;
                        const rn = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, lhs, 0);
                        const rm = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, rhs, 1);
                        try gpr.writeU32(allocator, &buf, if (c.is64) inst.encCmpRegX(rn, rm) else inst.encCmpRegW(rn, rm));
                    }
                    next_vreg += 1;
                    if (fuse_br_if) {
                        try op_control.emitBrIfCond(&ctx, &next_ins, c.cond);
                    } else {
                        try op_control.emitIfCond(&ctx, &next_ins, c.cond);
                    }
                    pc += 1;
                    continue;
                }
            }
        }
        if (try dispatch_collector.dispatch(.arm64, ins.op, .{ &ctx, &ins })) {
            continue;
        }`,
		},
		{
			file: "src/engine/codegen/x86_64/inst.zig",
			old:  `pub const encMovsxdR64_32MemBaseIdx = inst_mem.encMovsxdR64_32MemBaseIdx;`,
			new: `pub const encLeaR64RipRel32 = inst_mem.encLeaR64RipRel32;
pub const encMovsxdR64_32MemBaseIdxLsl2 = inst_mem.encMovsxdR64_32MemBaseIdxLsl2;
pub const encMovsxdR64_32MemBaseIdx = inst_mem.encMovsxdR64_32MemBaseIdx;`,
		},
		{
			file: "src/engine/codegen/x86_64/inst_mem.zig",
			old: `pub fn encMovsxdR64_32MemBaseIdx(dst: Gpr, base: Gpr, idx: Gpr) EncodedInsn {`,
			new: `pub fn encLeaR64RipRel32(dst: Gpr, disp: i32) EncodedInsn {
    var enc: EncodedInsn = .{};
    enc.push(encodeRex(true, dst.extBit(), 0, 0));
    enc.push(0x8D);
    enc.push(encodeModrm(0b00, dst.low3(), 0b101));
    const u: u32 = @bitCast(disp);
    enc.push(@truncate(u));
    enc.push(@truncate(u >> 8));
    enc.push(@truncate(u >> 16));
    enc.push(@truncate(u >> 24));
    return enc;
}

pub fn encMovsxdR64_32MemBaseIdxLsl2(dst: Gpr, base: Gpr, idx: Gpr) EncodedInsn {
    var enc: EncodedInsn = .{};
    enc.push(encodeRex(true, dst.extBit(), idx.extBit(), base.extBit()));
    enc.push(0x63);
    enc.push(encodeModrm(0b00, dst.low3(), 0b100));
    enc.push(encodeSib(0b10, idx.low3(), base.low3()));
    return enc;
}

pub fn encMovsxdR64_32MemBaseIdx(dst: Gpr, base: Gpr, idx: Gpr) EncodedInsn {`,
		},
		// 20. x86_64/emit.zig: comptime fuel/interrupt/exec_flag elision
		{
			file: "src/engine/codegen/x86_64/emit.zig",
			old: `const wasm_v3_plus = @backingInt(build_options.wasm_level) >=
    @backingInt(@TypeOf(build_options.wasm_level).v3_0);`,
			new: `const wasm_v3_plus = @backingInt(build_options.wasm_level) >=
    @backingInt(@TypeOf(build_options.wasm_level).v3_0);
const enable_fuel = if (@hasDecl(build_options, "enable_fuel")) build_options.enable_fuel else true;
const enable_interrupt = if (@hasDecl(build_options, "enable_interrupt")) build_options.enable_interrupt else true;
const emit_exec_flag = if (@hasDecl(build_options, "emit_exec_flag")) build_options.emit_exec_flag else true;`,
		},
		{
			file: "src/engine/codegen/x86_64/emit.zig",
			old: `        try buf.appendSlice(allocator, inst.encMovR64FromMemDisp32(.rax, .r15, @intCast(jit_abi.interrupt_ptr_off)).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.q, .rax, .rax).slice());
        const interrupt_skip_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
        try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(.rax, .rax, 0).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.d, .rax, .rax).slice());
        interrupt_fixup = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.ne, 0).slice());
        // Patch the JZ skip to land just after the JNE (skip the poll when null).
        const after_poll: u32 = @intCast(buf.items.len);
        inst.patchRel32(buf.items, interrupt_skip_at, 6, @as(i32, @intCast(after_poll)) - (@as(i32, @intCast(interrupt_skip_at)) + 6));
        // ADR-0179 #3b / D-314 — fuel poll (prologue crossing; arm64 sibling
        // in arm64/emit.zig). MOV R11D←fuel_metered; TEST; JZ skip (unmetered);
        // SUB QWORD [R15+fuel_cell_off],1 (sets SF); JS → out-of-fuel stub
        // (kind 17, fb=0 pre-frame). 30 bytes.
        try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(.r11, .r15, @intCast(jit_abi.fuel_metered_off)).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.d, .r11, .r11).slice());
        const fuel_skip_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
        try buf.appendSlice(allocator, inst.encSubMem64Disp32Imm8(.r15, @intCast(jit_abi.fuel_cell_off), 1).slice());
        fuel_fixup = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.s, 0).slice());
        const after_fuel_poll: u32 = @intCast(buf.items.len);
        inst.patchRel32(buf.items, fuel_skip_at, 6, @as(i32, @intCast(after_fuel_poll)) - (@as(i32, @intCast(fuel_skip_at)) + 6));
        // (ADR-0034) — JIT-execution sentinel: write 1
        // to ` + "`JitRuntime.jit_executed_flag`" + ` so post-call readers can
        // distinguish "JIT body actually ran" from "compile-passed
        // but never invoked". ` + "`MOV DWORD PTR [R15 + flag_off], 1`" + `
        // is 7 bytes (REX.B + C7 + ModR/M + disp32 + imm32). Gated on
        // uses_runtime_ptr because the sentinel uses R15. Mirrors
        // the ARM64 inject at d6e29ac (D-055 close).
        try buf.appendSlice(allocator, inst.encMovMemDisp32Imm32(.r15, jit_abi.jit_executed_flag_off, 1).slice());`,
			new: `        if (comptime enable_interrupt) {
            try buf.appendSlice(allocator, inst.encMovR64FromMemDisp32(.rax, .r15, @intCast(jit_abi.interrupt_ptr_off)).slice());
            try buf.appendSlice(allocator, inst.encTestRR(.q, .rax, .rax).slice());
            const interrupt_skip_at: u32 = @intCast(buf.items.len);
            try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
            try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(.rax, .rax, 0).slice());
            try buf.appendSlice(allocator, inst.encTestRR(.d, .rax, .rax).slice());
            interrupt_fixup = @intCast(buf.items.len);
            try buf.appendSlice(allocator, inst.encJccRel32(.ne, 0).slice());
            const after_poll: u32 = @intCast(buf.items.len);
            inst.patchRel32(buf.items, interrupt_skip_at, 6, @as(i32, @intCast(after_poll)) - (@as(i32, @intCast(interrupt_skip_at)) + 6));
        }
        if (comptime enable_fuel) {
            try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(.r11, .r15, @intCast(jit_abi.fuel_metered_off)).slice());
            try buf.appendSlice(allocator, inst.encTestRR(.d, .r11, .r11).slice());
            const fuel_skip_at: u32 = @intCast(buf.items.len);
            try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
            try buf.appendSlice(allocator, inst.encSubMem64Disp32Imm8(.r15, @intCast(jit_abi.fuel_cell_off), 1).slice());
            fuel_fixup = @intCast(buf.items.len);
            try buf.appendSlice(allocator, inst.encJccRel32(.s, 0).slice());
            const after_fuel_poll: u32 = @intCast(buf.items.len);
            inst.patchRel32(buf.items, fuel_skip_at, 6, @as(i32, @intCast(after_fuel_poll)) - (@as(i32, @intCast(fuel_skip_at)) + 6));
        }
        if (comptime emit_exec_flag) {
            try buf.appendSlice(allocator, inst.encMovMemDisp32Imm32(.r15, jit_abi.jit_executed_flag_off, 1).slice());
        }`,
		},
		// 21. x86_64/op_control.zig: comptime fuel/interrupt elision + O(1) br_table jump table
		{
			file: "src/engine/codegen/x86_64/op_control.zig",
			old: `const std = @import("std");

const zir = @import("../../../ir/zir.zig");`,
			new: `const std = @import("std");
const build_options = @import("build_options");
const enable_fuel = if (@hasDecl(build_options, "enable_fuel")) build_options.enable_fuel else true;
const enable_interrupt = if (@hasDecl(build_options, "enable_interrupt")) build_options.enable_interrupt else true;

const zir = @import("../../../ir/zir.zig");`,
		},
		{
			file: "src/engine/codegen/x86_64/op_control.zig",
			old: `pub fn emitBackEdgeInterruptPoll(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    back_edge_interrupt_fixups: *std.ArrayList(u32),
    back_edge_fuel_fixups: *std.ArrayList(u32),
    read_after: ?abi.Gpr,
) Error!void {
    if (read_after == poll_scratch) return types.rejectUnsupported("src/engine/codegen/x86_64/op_control.zig:poll-writes-read-after", 0);
    try buf.appendSlice(allocator, inst.encMovR64FromMemDisp32(poll_scratch, abi.runtime_ptr_save_gpr, @intCast(jit_abi.interrupt_ptr_off)).slice());
    try buf.appendSlice(allocator, inst.encTestRR(.q, poll_scratch, poll_scratch).slice());
    const skip_at: u32 = @intCast(buf.items.len);
    try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
    try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(poll_scratch, poll_scratch, 0).slice());
    try buf.appendSlice(allocator, inst.encTestRR(.d, poll_scratch, poll_scratch).slice());
    const fixup_at: u32 = @intCast(buf.items.len);
    try buf.appendSlice(allocator, inst.encJccRel32(.ne, 0).slice());
    try back_edge_interrupt_fixups.append(allocator, fixup_at);
    // Patch the JZ to land just after the JNE (skip the whole poll when
    // the host never configured an interrupt pointer).
    const after_poll: u32 = @intCast(buf.items.len);
    inst.patchRel32(buf.items, skip_at, 6, @as(i32, @intCast(after_poll)) - (@as(i32, @intCast(skip_at)) + 6));
    // ADR-0179 #3b / D-314 — fuel poll, beside the interrupt poll at every
    // back-edge (prologue sibling in emit.zig). ` + "`MOV R11D ← fuel_metered;" + `
    // TEST; JZ skip (unmetered); SUB QWORD [R15+fuel_cell_off], 1 (sets SF);
    // JS → back_edge_fuel_fixups` + "`" + ` (code 17, POST-frame emitTrapExitStub).
    // 30 bytes; total back-edge poll block = 62 bytes.
    try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(poll_scratch, abi.runtime_ptr_save_gpr, @intCast(jit_abi.fuel_metered_off)).slice());
    try buf.appendSlice(allocator, inst.encTestRR(.d, poll_scratch, poll_scratch).slice());
    const fuel_skip_at: u32 = @intCast(buf.items.len);
    try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
    try buf.appendSlice(allocator, inst.encSubMem64Disp32Imm8(abi.runtime_ptr_save_gpr, @intCast(jit_abi.fuel_cell_off), 1).slice());
    const fuel_fixup_at: u32 = @intCast(buf.items.len);
    try buf.appendSlice(allocator, inst.encJccRel32(.s, 0).slice());
    try back_edge_fuel_fixups.append(allocator, fuel_fixup_at);
    const after_fuel_poll: u32 = @intCast(buf.items.len);
    inst.patchRel32(buf.items, fuel_skip_at, 6, @as(i32, @intCast(after_fuel_poll)) - (@as(i32, @intCast(fuel_skip_at)) + 6));
}`,
			new: `pub fn emitBackEdgeInterruptPoll(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    back_edge_interrupt_fixups: *std.ArrayList(u32),
    back_edge_fuel_fixups: *std.ArrayList(u32),
    read_after: ?abi.Gpr,
) Error!void {
    if (comptime !enable_interrupt and !enable_fuel) return;
    if (read_after == poll_scratch) return types.rejectUnsupported("src/engine/codegen/x86_64/op_control.zig:poll-writes-read-after", 0);
    if (comptime enable_interrupt) {
        try buf.appendSlice(allocator, inst.encMovR64FromMemDisp32(poll_scratch, abi.runtime_ptr_save_gpr, @intCast(jit_abi.interrupt_ptr_off)).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.q, poll_scratch, poll_scratch).slice());
        const skip_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
        try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(poll_scratch, poll_scratch, 0).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.d, poll_scratch, poll_scratch).slice());
        const fixup_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.ne, 0).slice());
        try back_edge_interrupt_fixups.append(allocator, fixup_at);
        const after_poll: u32 = @intCast(buf.items.len);
        inst.patchRel32(buf.items, skip_at, 6, @as(i32, @intCast(after_poll)) - (@as(i32, @intCast(skip_at)) + 6));
    }
    if (comptime enable_fuel) {
        try buf.appendSlice(allocator, inst.encMovR32FromMemDisp32(poll_scratch, abi.runtime_ptr_save_gpr, @intCast(jit_abi.fuel_metered_off)).slice());
        try buf.appendSlice(allocator, inst.encTestRR(.d, poll_scratch, poll_scratch).slice());
        const fuel_skip_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.e, 0).slice());
        try buf.appendSlice(allocator, inst.encSubMem64Disp32Imm8(abi.runtime_ptr_save_gpr, @intCast(jit_abi.fuel_cell_off), 1).slice());
        const fuel_fixup_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.s, 0).slice());
        try back_edge_fuel_fixups.append(allocator, fuel_fixup_at);
        const after_fuel_poll: u32 = @intCast(buf.items.len);
        inst.patchRel32(buf.items, fuel_skip_at, 6, @as(i32, @intCast(after_fuel_poll)) - (@as(i32, @intCast(fuel_skip_at)) + 6));
    }
}`,
		},
		{
			file: "src/engine/codegen/x86_64/op_control.zig",
			old: `    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // D-118: per-case CMP. Cases
        // i ≤ 127 fit ` + "`CMP r32, imm8`" + `; for the wider range
        // (Wasm spec §3.4.5 br_table has no upper bound — br_table.
        // wast ` + "`large`" + ` declares 16149 targets), use ` + "`CMP r32, imm32`" + `
        // + ` + "`Jcc rel32`" + `. The JNE-skip's reach grows from imm8`,
			new: `    if (count > 4) {
        try buf.appendSlice(allocator, inst.encCmpRImm32(idx_r, count).slice());
        const default_fixup_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encJccRel32(.ae, 0).slice());
        try buf.appendSlice(allocator, inst.encMovRR(.d, .rcx, idx_r).slice());
        const lea_at: u32 = @intCast(buf.items.len);
        try buf.appendSlice(allocator, inst.encLeaR64RipRel32(.rax, 0).slice());
        try buf.appendSlice(allocator, inst.encMovsxdR64_32MemBaseIdxLsl2(.rcx, .rax, .rcx).slice());
        try buf.appendSlice(allocator, inst.encAddRR(.q, .rax, .rcx).slice());
        try buf.appendSlice(allocator, inst.encJmpReg(.rax).slice());

        const table_start: u32 = @intCast(buf.items.len);
        inst.patchRel32(buf.items, lea_at, 7, @as(i32, @intCast(table_start)) - @as(i32, @intCast(lea_at + 7)));
        try buf.appendNTimes(allocator, 0, @as(usize, count) * 4);

        var tramp_offs = std.AutoHashMap(u32, u32).init(allocator);
        defer tramp_offs.deinit();
        var k: u32 = 0;
        while (k <= count) : (k += 1) {
            const depth = targets[start + k];
            if (!tramp_offs.contains(depth)) {
                const off: u32 = @intCast(buf.items.len);
                try emitBrTableJmp(allocator, buf, alloc, pushed_vregs, labels, spill_base_off, func, frame_bytes, uses_runtime_ptr, return_is_memory_class, indirect_result_slot_neg_off, homing, home_save_base_disp, back_edge_interrupt_fixups, back_edge_fuel_fixups, depth);
                try tramp_offs.put(depth, off);
            }
        }
        var ci: u32 = 0;
        while (ci < count) : (ci += 1) {
            const off = tramp_offs.get(targets[start + ci]).?;
            const rel_off: i32 = @intCast(@as(i64, off) - @as(i64, table_start));
            std.mem.writeInt(i32, buf.items[table_start + ci * 4 ..][0..4], rel_off, .little);
        }
        const def_off = tramp_offs.get(targets[start + count]).?;
        inst.patchRel32(buf.items, default_fixup_at, 6, @as(i32, @intCast(def_off)) - @as(i32, @intCast(default_fixup_at + 6)));
        return;
    }

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // D-118: per-case CMP. Cases
        // i ≤ 127 fit ` + "`CMP r32, imm8`" + `; for the wider range
        // (Wasm spec §3.4.5 br_table has no upper bound — br_table.
        // wast ` + "`large`" + ` declares 16149 targets), use ` + "`CMP r32, imm32`" + `
        // + ` + "`Jcc rel32`" + `. The JNE-skip's reach grows from imm8`,
		},
		// 22. local_homing.zig: reserve 4 GPRs for temporaries on ARM64 (max_homed = 4) to prevent operand-stack spills
		{
			file: "src/ir/analysis/local_homing.zig",
			old:  `const temp_reserve: u32 = 2;`,
			new:  `const temp_reserve: u32 = 4;`,
		},
		// 23. arm64/emit.zig: zero-copy local.get for homed locals when consumed before any local.set/call/branch
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `                if (homing.pseudoVreg(local_idx, n_temp)) |home_vreg| {
                    const rs = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, home_vreg, 0);
                    const rd = try gpr.gprDefSpilled(alloc, vreg, 1);
                    // MOV Xd, Xs (= ORR Xd, XZR(31), Xs). i32/i64 share the
                    // X-form; an i32 home holds a zero-extended value (LDR W at
                    // prologue + W-form set MOV below), so the full X copy is
                    // correct.
                    try gpr.writeU32(allocator, &buf, inst.encOrrReg(rd, 31, rs));
                    try gpr.gprStoreSpilled(allocator, &buf, alloc, ctx.spill_base_off, vreg, 1);
                    try pushed_vregs.append(allocator, vreg);
                    continue;
                }`,
			new: `                if (homing.pseudoVreg(local_idx, n_temp)) |home_vreg| {
                    const can_alias = if (!parity_on and pc + 1 < func.instrs.items.len) blk_alias: {
                        const nop = func.instrs.items[pc + 1].op;
                        const is_direct_consumer = switch (nop) {
                            .@"i32.load", .@"i64.load", .@"f32.load", .@"f64.load",
                            .@"i32.load8_s", .@"i32.load8_u", .@"i32.load16_s", .@"i32.load16_u",
                            .@"i64.load8_s", .@"i64.load8_u", .@"i64.load16_s", .@"i64.load16_u",
                            .@"i64.load32_s", .@"i64.load32_u",
                            .@"i32.store", .@"i64.store", .@"f32.store", .@"f64.store",
                            .@"i32.store8", .@"i32.store16", .@"i64.store8", .@"i64.store16", .@"i64.store32",
                            .@"i32.wrap_i64", .@"i64.extend_i32_s", .@"i64.extend_i32_u",
                            .@"i32.eqz", .@"i64.eqz",
                            .@"i32.add", .@"i32.sub", .@"i32.mul", .@"i32.and", .@"i32.or", .@"i32.xor",
                            .@"i32.shl", .@"i32.shr_s", .@"i32.shr_u",
                            .@"i32.eq", .@"i32.ne", .@"i32.lt_s", .@"i32.lt_u", .@"i32.gt_s", .@"i32.gt_u",
                            .@"i32.le_s", .@"i32.le_u", .@"i32.ge_s", .@"i32.ge_u",
                            .@"i64.add", .@"i64.sub", .@"i64.mul", .@"i64.and", .@"i64.or", .@"i64.xor",
                            .@"i64.shl", .@"i64.shr_s", .@"i64.shr_u",
                            .@"i64.eq", .@"i64.ne", .@"i64.lt_s", .@"i64.lt_u", .@"i64.gt_s", .@"i64.gt_u",
                            .@"i64.le_s", .@"i64.le_u", .@"i64.ge_s", .@"i64.ge_u",
                            .drop,
                            => true,
                            else => false,
                        };
                        if (is_direct_consumer) break :blk_alias true;
                        if ((nop == .@"i32.const" or nop == .@"i64.const") and pc + 2 < func.instrs.items.len) {
                            const nop2 = func.instrs.items[pc + 2].op;
                            break :blk_alias switch (nop2) {
                                .@"i32.add", .@"i32.sub", .@"i32.mul", .@"i32.and", .@"i32.or", .@"i32.xor",
                                .@"i32.shl", .@"i32.shr_s", .@"i32.shr_u",
                                .@"i32.eq", .@"i32.ne", .@"i32.lt_s", .@"i32.lt_u", .@"i32.gt_s", .@"i32.gt_u",
                                .@"i32.le_s", .@"i32.le_u", .@"i32.ge_s", .@"i32.ge_u",
                                .@"i64.add", .@"i64.sub", .@"i64.mul", .@"i64.and", .@"i64.or", .@"i64.xor",
                                .@"i64.shl", .@"i64.shr_s", .@"i64.shr_u",
                                .@"i64.eq", .@"i64.ne", .@"i64.lt_s", .@"i64.lt_u", .@"i64.gt_s", .@"i64.gt_u",
                                .@"i64.le_s", .@"i64.le_u", .@"i64.ge_s", .@"i64.ge_u",
                                .@"i32.store", .@"i64.store", .@"f32.store", .@"f64.store",
                                .@"i32.store8", .@"i32.store16", .@"i64.store8", .@"i64.store16", .@"i64.store32",
                                => true,
                                else => false,
                            };
                        }
                        break :blk_alias false;
                    } else false;
                    if (can_alias) {
                        try pushed_vregs.append(allocator, home_vreg);
                        continue;
                    }
                    const rs = try gpr.gprLoadSpilled(allocator, &buf, alloc, spill_base_off, home_vreg, 0);
                    const rd = try gpr.gprDefSpilled(alloc, vreg, 1);
                    // MOV Xd, Xs (= ORR Xd, XZR(31), Xs). i32/i64 share the
                    // X-form; an i32 home holds a zero-extended value (LDR W at
                    // prologue + W-form set MOV below), so the full X copy is
                    // correct.
                    try gpr.writeU32(allocator, &buf, inst.encOrrReg(rd, 31, rs));
                    try gpr.gprStoreSpilled(allocator, &buf, alloc, ctx.spill_base_off, vreg, 1);
                    try pushed_vregs.append(allocator, vreg);
                    continue;
                }`,
		},
		// 24. ir/hoist/pass.zig: cost-model filter + per-loop deduplication + reuse threshold + cap
		{
			file: "src/ir/hoist/pass.zig",
			old: `    // Per-loop list of in-loop const PCs to hoist.
    var hoists_per_loop = try std.ArrayList(std.ArrayList(u32)).initCapacity(allocator, li.loop_headers.len);
    defer {
        for (hoists_per_loop.items) |*list| list.deinit(allocator);
        hoists_per_loop.deinit(allocator);
    }
    for (0..li.loop_headers.len) |_| {
        try hoists_per_loop.append(allocator, .empty);
    }

    var total_hoists: u32 = 0;
    for (func.instrs.items, 0..) |instr, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        if (!isConstOp(instr.op)) continue;
        const loop_idx = outermostLoopContaining(li, pc) orelse continue;
        try hoists_per_loop.items[loop_idx].append(allocator, pc);
        total_hoists += 1;
    }

    if (total_hoists == 0) return;
    // §9.8a / 8a.5-c: max_hoists_per_func cap REMOVED (D-053
    // discharged). The cap was masking a hoist bug in
    // ` + "`branch_targets[]`" + ` shift logic — depth values were being
    // PC-shifted, inflating beyond labels.items.len for funcs with
    // many hoists. Cap=4 happened to keep the inflation small
    // enough that depths often landed on valid block-stack
    // entries by coincidence. Cap=1000 confirmed the bug;
    // removing the spurious branch_targets shift (above)
    // restores the baseline AND removes the cap need.

    // Allocate one synthetic local per hoist. local_idx_at[orig_pc] gives
    // the absolute Wasm-space local index assigned to the const at orig_pc.
    var synthetic_types = try std.ArrayList(ValType).initCapacity(allocator, total_hoists);
    errdefer synthetic_types.deinit(allocator);
    var local_idx_at = try allocator.alloc(u32, func.instrs.items.len);
    defer allocator.free(local_idx_at);
    @memset(local_idx_at, std.math.maxInt(u32));

    const num_params: u32 = @intCast(func.sig.params.len);
    const orig_locals_len: u32 = @intCast(func.locals.len);
    const synthetic_base: u32 = num_params + orig_locals_len;

    for (hoists_per_loop.items) |loop_list| {
        for (loop_list.items) |orig_pc| {
            const instr = func.instrs.items[orig_pc];
            const vtype = valTypeOfConst(instr.op);
            const new_local_idx: u32 = synthetic_base + @as(u32, @intCast(synthetic_types.items.len));
            try synthetic_types.append(allocator, vtype);
            local_idx_at[orig_pc] = new_local_idx;
        }
    }`,
			new: `    const max_hoisted_slots: u32 = 16;
    const ConstKey = struct { loop_idx: u32, op: ZirOp, payload: u64, extra: u32 };
    const ConstStats = struct { count: u32, nested: bool, first_pc: u32, local_idx: u32 };

    var key_stats = std.AutoHashMap(ConstKey, ConstStats).init(allocator);
    defer key_stats.deinit();

    for (func.instrs.items, 0..) |instr, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        if (!isExpensiveConst(func, pc, instr)) continue;
        const loop_idx = outermostLoopContaining(li, pc) orelse continue;
        var loop_depth: u32 = 0;
        for (li.loop_headers, li.loop_end) |hdr, end_pc| {
            if (pc > hdr and pc < end_pc) loop_depth += 1;
        }
        const key: ConstKey = .{ .loop_idx = @intCast(loop_idx), .op = instr.op, .payload = instr.payload, .extra = instr.extra };
        const gop = try key_stats.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .count = 1, .nested = loop_depth > 1, .first_pc = pc, .local_idx = std.math.maxInt(u32) };
        } else {
            gop.value_ptr.count += 1;
            if (loop_depth > 1) gop.value_ptr.nested = true;
        }
    }
    if (key_stats.count() == 0) return;

    var hoists_per_loop = try std.ArrayList(std.ArrayList(u32)).initCapacity(allocator, li.loop_headers.len);
    defer {
        for (hoists_per_loop.items) |*list| list.deinit(allocator);
        hoists_per_loop.deinit(allocator);
    }
    for (0..li.loop_headers.len) |_| {
        try hoists_per_loop.append(allocator, .empty);
    }

    var synthetic_types = try std.ArrayList(ValType).initCapacity(allocator, max_hoisted_slots);
    errdefer synthetic_types.deinit(allocator);
    var local_idx_at = try allocator.alloc(u32, func.instrs.items.len);
    defer allocator.free(local_idx_at);
    @memset(local_idx_at, std.math.maxInt(u32));

    const num_params: u32 = @intCast(func.sig.params.len);
    const orig_locals_len: u32 = @intCast(func.locals.len);
    const synthetic_base: u32 = num_params + orig_locals_len;

    var total_hoists: u32 = 0;
    for (func.instrs.items, 0..) |instr, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        if (!isExpensiveConst(func, pc, instr)) continue;
        const loop_idx = outermostLoopContaining(li, pc) orelse continue;
        const key: ConstKey = .{ .loop_idx = @intCast(loop_idx), .op = instr.op, .payload = instr.payload, .extra = instr.extra };
        const st = key_stats.getPtr(key) orelse continue;
        if (st.count < 2 and !st.nested) continue;
        if (st.local_idx == std.math.maxInt(u32)) {
            if (total_hoists >= max_hoisted_slots) continue;
            const new_local_idx: u32 = synthetic_base + @as(u32, @intCast(synthetic_types.items.len));
            try synthetic_types.append(allocator, valTypeOfConst(instr.op));
            st.local_idx = new_local_idx;
            try hoists_per_loop.items[loop_idx].append(allocator, pc);
            total_hoists += 1;
        }
        local_idx_at[pc] = st.local_idx;
    }

    if (total_hoists == 0) {
        synthetic_types.deinit(allocator);
        return;
    }`,
		},
		{
			file: "src/ir/hoist/pass.zig",
			old: `fn isConstOp(op: ZirOp) bool {
    return switch (op) {
        .@"i32.const", .@"i64.const", .@"f32.const", .@"f64.const" => true,
        else => false,
    };
}`,
			new: `fn isConstOp(op: ZirOp) bool {
    return switch (op) {
        .@"i32.const", .@"i64.const", .@"f32.const", .@"f64.const" => true,
        else => false,
    };
}

fn isExpensiveConst(func: *const ZirFunc, pc: u32, instr: ZirInstr) bool {
    switch (instr.op) {
        .@"i32.const" => {
            const v: i32 = @bitCast(@as(u32, @truncate(instr.payload)));
            if (v >= -65536 and v <= 65535) return false;
            return true;
        },
        .@"i64.const" => {
            const v: i64 = @bitCast((@as(u64, instr.extra) << 32) | @as(u64, instr.payload));
            if (v >= -65536 and v <= 65535) return false;
            return true;
        },
        .@"f32.const", .@"f64.const" => return true,
        else => return false,
    }
    _ = func;
    _ = pc;
}`,
		},
		// 25. arm64/emit.zig: skip prologue zero-init for synthetic hoisted locals, and zero homed locals in-register
		{
			file: "src/engine/codegen/arm64/emit.zig",
			old: `    var loc_idx: u32 = num_params;
    while (loc_idx < total_locals) : (loc_idx += 1) {
        const loc_off_u: u32 = local_base_off + layout.offsets[loc_idx];
        const ty = func.localValType(loc_idx);
        if (ty == .v128) {
            // D-289/D-331(B): v128 slot zero-init = two STR XZR (8B each). Both
            // large-offset-safe via X16 — ` + "`frameStrGpr`" + ` emits the identical
            // ` + "`encStrImm(31,31,off)`" + ` for off<=32760 and routes through the X16
            // scratch base past the imm cap, so a frame with enough v128 locals
            // (offset >32760) no longer returns UnsupportedOp. X16 is dead during
            // prologue zero-init (same scratch the scalar branch below uses).
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u, false, 16);
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u + 8, false, 16);
        } else {
            // D-289: scalar slot zero-init (STR XZR), large-off-safe via X16.
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u, false, 16);
        }
    }

    // ADR-0155 stage 1 — prologue-load each register-homed local's initial
    // value from its stack slot into its pinned home register. The slot already
    // holds the correct initial value (param marshalled above, or zero-inited
    // for declared locals), so a single LDR seeds the register. From here the
    // slot is dormant; the register is the home (local.get/set are reg ops).
    // Width: i32 → LDR W (low 32, zero-extended), i64 → LDR X.
    if (homing.count > 0) {
        var hr: u32 = 0;
        while (hr < homing.count) : (hr += 1) {
            const lidx = homing.local_idx[hr];
            const home_vreg = n_temp + hr;
            const xd = try gpr.gprDefSpilled(alloc, home_vreg, 0);
            const off_u: u32 = local_base_off + layout.offsets[lidx];
            const ty = localValType(func, num_params, lidx);
            switch (ty) {
                // D-289: home-seed LDR, large-off-safe (self-computes into xd).
                .i32 => try gpr.frameLdrGpr(allocator, &buf, xd, off_u, true),
                .i64 => try gpr.frameLdrGpr(allocator, &buf, xd, off_u, false),
                // local_homing.isHomeableType only returns true for i32/i64.
                .f32, .f64, .v128, .ref => unreachable,
            }
        }
    }`,
			new: `    const declared_end: u32 = num_params + @as(u32, @intCast(func.locals.len));
    var loc_idx: u32 = num_params;
    while (loc_idx < declared_end) : (loc_idx += 1) {
        if (homing.pseudoVreg(loc_idx, n_temp) != null) continue;
        const loc_off_u: u32 = local_base_off + layout.offsets[loc_idx];
        const ty = func.localValType(loc_idx);
        if (ty == .v128) {
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u, false, 16);
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u + 8, false, 16);
        } else {
            try gpr.frameStrGpr(allocator, &buf, 31, loc_off_u, false, 16);
        }
    }

    if (homing.count > 0) {
        var hr: u32 = 0;
        while (hr < homing.count) : (hr += 1) {
            const lidx = homing.local_idx[hr];
            const home_vreg = n_temp + hr;
            const xd = try gpr.gprDefSpilled(alloc, home_vreg, 0);
            if (lidx >= num_params) {
                try gpr.writeU32(allocator, &buf, inst.encOrrReg(xd, 31, 31));
                continue;
            }
            const off_u: u32 = local_base_off + layout.offsets[lidx];
            const ty = localValType(func, num_params, lidx);
            switch (ty) {
                .i32 => try gpr.frameLdrGpr(allocator, &buf, xd, off_u, true),
                .i64 => try gpr.frameLdrGpr(allocator, &buf, xd, off_u, false),
                .f32, .f64, .v128, .ref => unreachable,
            }
        }
    }`,
		},
	}
}

func prepareZwasmOverlay(zigBuildDir string, verbose bool) (string, error) {
	upstreamDir := filepath.Join(zigBuildDir, zwasmUpstreamDir)
	overlayDir := filepath.Join(zigBuildDir, zwasmOverlayDir)
	stampPath := filepath.Join(upstreamDir, ".source-stamp")
	expectedStamp := zwasmRepoURL + "@" + zwasmRepoBranch + "@" + zwasmRepoCommit

	stampBytes, stampErr := os.ReadFile(stampPath)
	_, rootErr := os.Stat(filepath.Join(upstreamDir, "src", "zwasm.zig"))
	if stampErr != nil || strings.TrimSpace(string(stampBytes)) != expectedStamp || rootErr != nil {
		_ = os.RemoveAll(upstreamDir)
		_ = os.RemoveAll(overlayDir)
		if err := os.MkdirAll(upstreamDir, 0o755); err != nil {
			return "", fmt.Errorf("create zwasm upstream dir %s: %w", upstreamDir, err)
		}
		gitSteps := [][]string{
			{"init", "-q"},
			{"fetch", "--depth", "1", zwasmRepoURL, zwasmRepoCommit},
			{"checkout", "-q", "FETCH_HEAD"},
		}
		for _, args := range gitSteps {
			cmd := exec.Command("git", args...)
			cmd.Dir = upstreamDir
			if verbose {
				cmd.Stdout = os.Stdout
				cmd.Stderr = os.Stderr
			}
			if out, err := cmd.CombinedOutput(); err != nil {
				return "", fmt.Errorf("fetch zwasm (%v) into %s: %w\n%s", args, upstreamDir, err, string(out))
			}
		}
		_ = os.RemoveAll(filepath.Join(upstreamDir, ".git"))
		if err := os.WriteFile(stampPath, []byte(expectedStamp+"\n"), 0o644); err != nil {
			return "", fmt.Errorf("write zwasm source stamp %s: %w", stampPath, err)
		}
	}

	patchesByFile := make(map[string][]zwasmPatch)
	for _, p := range zwasmOverlayPatches() {
		patchesByFile[p.file] = append(patchesByFile[p.file], p)
	}

	upstreamSrc := filepath.Join(upstreamDir, "src")
	overlaySrc := filepath.Join(overlayDir, "src")
	err := filepath.WalkDir(upstreamSrc, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(upstreamSrc, path)
		if err != nil {
			return err
		}
		target := filepath.Join(overlaySrc, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		relKey := "src/" + filepath.ToSlash(rel)
		if plist, ok := patchesByFile[relKey]; ok {
			content := strings.ReplaceAll(string(raw), "\r\n", "\n")
			for idx, p := range plist {
				if !strings.Contains(content, p.old) {
					return fmt.Errorf("zwasm overlay patch #%d target not found in %s:\n%s", idx, p.file, p.old)
				}
				content = strings.ReplaceAll(content, p.old, p.new)
			}
			raw = []byte(content)
		}
		return writeFileIfChanged(target, raw, 0o644)
	})
	if err != nil {
		return "", fmt.Errorf("prepare zwasm overlay %s: %w", overlayDir, err)
	}

	for relPath, content := range zwasmOverlayExtraFiles() {
		target := filepath.Join(overlayDir, filepath.FromSlash(relPath))
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return "", fmt.Errorf("create dir for extra zwasm file %s: %w", target, err)
		}
		if err := writeFileIfChanged(target, []byte(content), 0o644); err != nil {
			return "", fmt.Errorf("write extra zwasm file %s: %w", target, err)
		}
	}

	return filepath.Join(overlaySrc, "zwasm.zig"), nil
}

func zwasmOverlayExtraFiles() map[string]string {
	return map[string]string{
		"src/zwasm/jit_slot.zig": `const std = @import("std");
const _instance = @import("instance.zig");
const _runner = @import("../engine/runner.zig");
const _jit_abi = @import("../engine/codegen/shared/jit_abi.zig");
const _shared_thunk = @import("../engine/codegen/shared/thunk.zig");
const _jit_mem = @import("../platform/jit_mem.zig");
const _zir = @import("../ir/zir.zig");
const _value = @import("../runtime/value.zig");

const jit_fn_params = [_]_zir.ValType{ .i64, .i64, .i64, .i64 };
const jit_fn_results = [_]_zir.ValType{.i64};
const jit_fn_sig: _zir.FuncType = .{
    .params = &jit_fn_params,
    .results = &jit_fn_results,
};

const MemGrowFn = *const fn (rt: *_jit_abi.JitRuntime, delta_pages: u32) callconv(.c) i32;

const GrowLink = struct {
    rt: ?*_jit_abi.JitRuntime = null,
    host: ?*JitSlotHost = null,
    orig_fn: ?MemGrowFn = null,
};

var g_grow_links: [8]GrowLink = @splat(.{});

fn wrappedMemoryGrow(rt: *_jit_abi.JitRuntime, delta_pages: u32) callconv(.c) i32 {
    var orig: ?MemGrowFn = null;
    var host_opt: ?*JitSlotHost = null;
    for (&g_grow_links) |*link| {
        if (link.rt == rt) {
            orig = link.orig_fn;
            host_opt = link.host;
            break;
        }
    }
    const f = orig orelse return -1;
    const res = f(rt, delta_pages);
    if (res >= 0) {
        if (host_opt) |host| {
            host.syncMemoryFromHost();
        }
    }
    return res;
}

const SlotEntry = struct {
    compiled: _runner.CompiledWasm,
    rt: _jit_abi.JitRuntime,
    globals: []_value.Value,
    thunk_arena: _jit_mem.JitBlock,
    orig_host_funcptr: u64,
    orig_view_funcptr: u64,
};

pub const JitSlotHost = struct {
    alloc: std.mem.Allocator = undefined,
    host_jit: ?*_runner.JitInstance = null,
    slots: std.AutoHashMapUnmanaged(u32, *SlotEntry) = .{},
    view_ready: bool = false,
    host_typeidx: u32 = 0,
    view_funcptrs: ?[*]u64 = null,
    view_typeidxs: ?[*]u32 = null,
    view_len: usize = 0,
    reverse_thunks: ?_jit_mem.JitBlock = null,
    table_desc: [1]_jit_abi.TableSlice = undefined,
    table_ci: [1]_jit_abi.TableJitCallInfo = undefined,
    grow_hooked: bool = false,

    pub fn bind(self: *JitSlotHost, alloc: std.mem.Allocator, host_inst: *_instance.Instance) void {
        self.alloc = alloc;
        const jp = host_inst.handle.jit orelse {
            self.host_jit = null;
            return;
        };
        self.host_jit = @ptrCast(@alignCast(jp));
    }

    pub fn deinit(self: *JitSlotHost) void {
        if (self.host_jit) |hj| {
            if (self.grow_hooked) {
                for (&g_grow_links) |*link| {
                    if (link.rt == &hj.owned.rt and link.host == self) {
                        if (link.orig_fn) |orig| {
                            hj.owned.rt.memory_grow_fn = orig;
                        }
                        link.* = .{};
                        break;
                    }
                }
                self.grow_hooked = false;
            }
            var it = self.slots.iterator();
            while (it.next()) |kv| {
                const slot = kv.key_ptr.*;
                const entry = kv.value_ptr.*;
                if (slot < hj.owned.funcptrs.len) {
                    hj.owned.funcptrs[slot] = entry.orig_host_funcptr;
                }
                if (self.view_funcptrs) |vf| {
                    if (slot < self.view_len) {
                        vf[slot] = entry.orig_view_funcptr;
                    }
                }
                self.destroySlot(entry);
            }
        }
        self.slots.deinit(self.alloc);
        self.slots = .{};
        if (self.view_ready) {
            if (self.reverse_thunks) |rt_arena| {
                _shared_thunk.freeArena(rt_arena);
                self.reverse_thunks = null;
            }
            if (self.view_funcptrs) |vf| {
                if (self.view_len > 0) self.alloc.free(vf[0..self.view_len]);
            }
            if (self.view_typeidxs) |vt| {
                if (self.view_len > 0) self.alloc.free(vt[0..self.view_len]);
            }
            self.view_funcptrs = null;
            self.view_typeidxs = null;
            self.view_len = 0;
            self.view_ready = false;
        }
        self.host_jit = null;
    }

    pub fn caps(self: *const JitSlotHost) u32 {
        const hj = self.host_jit orelse return 0;
        if (hj.owned.rt.mem_limit == 0) return 0;
        if (hj.owned.funcptrs.len == 0) return 0;
        if (!_shared_thunk.sigFitsThunk(jit_fn_sig)) return 0;
        // cap_available (1) | cap_mem32 (2) | cap_table (16) | cap_simd (32)
        return 1 | 2 | 16 | 32;
    }

    pub fn activeCount(self: *const JitSlotHost) usize {
        return self.slots.count();
    }

    pub fn compile(self: *JitSlotHost, wasm_bytes: []const u8, slot: u32, _: u32) i32 {
        self.compileImpl(wasm_bytes, slot) catch return -1;
        return 0;
    }

    pub fn free(self: *JitSlotHost, slot: u32) void {
        const hj = self.host_jit orelse return;
        const kv = self.slots.fetchRemove(slot) orelse return;
        const entry = kv.value;
        if (slot < hj.owned.funcptrs.len) {
            hj.owned.funcptrs[slot] = entry.orig_host_funcptr;
        }
        if (self.view_funcptrs) |vf| {
            if (slot < self.view_len) {
                vf[slot] = entry.orig_view_funcptr;
            }
        }
        self.destroySlot(entry);
    }

    fn syncMemoryFromHost(self: *JitSlotHost) void {
        const hj = self.host_jit orelse return;
        const base = hj.owned.rt.vm_base;
        const limit = hj.owned.rt.mem_limit;
        var it = self.slots.valueIterator();
        while (it.next()) |entry_ptr| {
            entry_ptr.*.rt.vm_base = base;
            entry_ptr.*.rt.mem_limit = limit;
        }
    }

    fn ensureViewAndGrowHook(self: *JitSlotHost, hj: *_runner.JitInstance, slot: u32) !void {
        if (slot >= hj.owned.funcptrs.len or slot >= hj.owned.typeidxs.len) {
            return error.SlotOutOfRange;
        }
        const expected_k = hj.owned.typeidxs[slot];
        if (expected_k == std.math.maxInt(u32)) return error.InvalidSlotType;

        if (!self.view_ready) {
            const n = hj.owned.funcptrs.len;
            const vf = try self.alloc.alloc(u64, n);
            errdefer self.alloc.free(vf);
            @memset(vf, 0);

            const vt = try self.alloc.alloc(u32, n);
            errdefer self.alloc.free(vt);
            @memset(vt, std.math.maxInt(u32));

            var match_count: usize = 0;
            for (0..n) |i| {
                if (hj.owned.typeidxs[i] == expected_k and hj.owned.funcptrs[i] != 0) {
                    match_count += 1;
                }
            }

            const rev_arena = try _shared_thunk.allocArena(match_count);
            errdefer _shared_thunk.freeArena(rev_arena);

            var t_idx: usize = 0;
            const host_rt_addr = @intFromPtr(&hj.owned.rt);
            for (0..n) |i| {
                if (hj.owned.typeidxs[i] == expected_k and hj.owned.funcptrs[i] != 0) {
                    const buf = _shared_thunk.thunkSlot(rev_arena, t_idx);
                    _shared_thunk.emitThunk(buf, host_rt_addr, @intCast(hj.owned.funcptrs[i]), jit_fn_sig);
                    vf[i] = @intFromPtr(buf.ptr);
                    vt[i] = 0; // type 0 in ephemeral modules is (i64,i64,i64,i64)->i64
                    t_idx += 1;
                }
            }
            if (match_count > 0) {
                try _shared_thunk.finalizeArena(rev_arena);
            }

            self.host_typeidx = expected_k;
            self.view_funcptrs = vf.ptr;
            self.view_typeidxs = vt.ptr;
            self.view_len = n;
            self.reverse_thunks = rev_arena;
            self.table_desc[0] = .{
                .refs = if (hj.owned.tables_descriptors.len > 0) hj.owned.tables_descriptors[0].refs else undefined,
                .len = n,
                .max = n,
                .funcptrs = vf.ptr,
            };
            self.table_ci[0] = .{
                .funcptr_base = vf.ptr,
                .typeidx_base = vt.ptr,
            };
            self.view_ready = true;
        } else if (expected_k != self.host_typeidx) {
            return error.InvalidSlotType;
        }

        if (!self.grow_hooked) {
            for (&g_grow_links) |*link| {
                if (link.rt == null) {
                    link.* = .{
                        .rt = &hj.owned.rt,
                        .host = self,
                        .orig_fn = hj.owned.rt.memory_grow_fn,
                    };
                    hj.owned.rt.memory_grow_fn = wrappedMemoryGrow;
                    self.grow_hooked = true;
                    break;
                }
            }
        }
    }

    fn compileImpl(self: *JitSlotHost, wasm_bytes: []const u8, slot: u32) !void {
        const hj = self.host_jit orelse return error.NotBound;
        if (wasm_bytes.len == 0) return error.EmptyModule;
        try self.ensureViewAndGrowHook(hj, slot);

        var compiled = try _runner.compileWasm(self.alloc, wasm_bytes);
        errdefer compiled.deinit(self.alloc);

        if (compiled.num_imports != 0 or compiled.func_sigs.len == 0) {
            return error.UnsupportedShape;
        }
        const sig0 = compiled.func_sigs[0];
        if (sig0.params.len != 4 or sig0.results.len != 1 or sig0.results[0] != .i64) {
            return error.UnsupportedShape;
        }
        for (sig0.params) |p| {
            if (p != .i64) return error.UnsupportedShape;
        }

        const f0_off = compiled.module.func_offsets[0];
        const f0_entry = @intFromPtr(compiled.module.block.bytes.ptr + f0_off);

        const n_globals = compiled.globals_valtypes.len;
        const globals: []_value.Value = if (n_globals > 0) try self.alloc.alloc(_value.Value, n_globals) else &.{};
        errdefer if (globals.len > 0) self.alloc.free(globals);
        for (globals) |*g| g.* = .{ .bits128 = 0 };

        const entry = try self.alloc.create(SlotEntry);
        errdefer self.alloc.destroy(entry);

        const thunk_arena = try _shared_thunk.allocArena(1);
        errdefer _shared_thunk.freeArena(thunk_arena);

        const vf = self.view_funcptrs.?;
        const vt = self.view_typeidxs.?;
        const prev_opt = self.slots.get(slot);
        const orig_host_fp: u64 = if (prev_opt) |prev| prev.orig_host_funcptr else hj.owned.funcptrs[slot];
        const orig_view_fp: u64 = if (prev_opt) |prev| prev.orig_view_funcptr else vf[slot];

        entry.* = .{
            .compiled = compiled,
            .rt = .{
                .vm_base = hj.owned.rt.vm_base,
                .mem_limit = hj.owned.rt.mem_limit,
                .funcptr_base = vf,
                .table_size = self.view_len,
                .typeidx_base = vt,
                .trap_flag = 0,
                .globals_base = if (globals.len > 0) globals.ptr else undefined,
                .globals_count = @intCast(globals.len),
                .host_dispatch_base = undefined,
                .host_dispatch_count = 0,
                .tables_ptr = &self.table_desc,
                .tables_count = 1,
                .tables_jit_ci_ptr = &self.table_ci,
                .tables_jit_ci_count = 1,
                .host_state = hj.owned.rt.host_state,
                .memory_grow_fn = hj.owned.rt.memory_grow_fn,
                .stack_limit = hj.owned.rt.stack_limit,
                .mem0_shared = hj.owned.rt.mem0_shared,
                .mem0_page_size_log2 = hj.owned.rt.mem0_page_size_log2,
            },
            .globals = globals,
            .thunk_arena = thunk_arena,
            .orig_host_funcptr = orig_host_fp,
            .orig_view_funcptr = orig_view_fp,
        };

        const thunk_buf = _shared_thunk.thunkSlot(thunk_arena, 0);
        _shared_thunk.emitThunk(thunk_buf, @intFromPtr(&entry.rt), f0_entry, jit_fn_sig);
        try _shared_thunk.finalizeArena(thunk_arena);

        try self.slots.put(self.alloc, slot, entry);

        const thunk_addr: u64 = @intFromPtr(thunk_buf.ptr);
        hj.owned.funcptrs[slot] = thunk_addr;
        vf[slot] = thunk_addr;

        if (prev_opt) |prev| {
            self.destroySlot(prev);
        }
    }

    fn destroySlot(self: *JitSlotHost, entry: *SlotEntry) void {
        _shared_thunk.freeArena(entry.thunk_arena);
        if (entry.globals.len > 0) self.alloc.free(entry.globals);
        entry.compiled.deinit(self.alloc);
        self.alloc.destroy(entry);
    }
};
`,
	}
}
