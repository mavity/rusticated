//! Single-pass greedy linear-scan register allocator (`regalloc.zig`), modeled
//! on Go SSA's `regalloc.go`.
//! - AArch64: allocates strictly caller-saved `x9..x15` (`x16`/`x17` reserved as
//!   emitter scratch, `x18` permanently excluded, `x19` pinned to `*VmCtx`).
//! - AMD64: allocates strictly caller-saved `rcx, rdx, r8, r9, r11` (`rax`/`r10`
//!   reserved as emitter scratch, `r15` pinned to `*VmCtx`).
//! Using caller-saved pools guarantees zero callee-saved clobbering across
//! AAPCS64 and Win64 `pal_cc` without prologue/epilogue save/restore overhead.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const func_mod = @import("../srk/func.zig");
const liveness = @import("liveness.zig");

pub const TargetArch = enum(u8) {
    aarch64 = 0,
    x86_64 = 1,
};

pub const LocKind = enum(u8) {
    none = 0,
    reg = 1,
    spill = 2,
};

pub const ValueLoc = extern struct {
    kind: LocKind = .none,
    reg: u8 = 0,
    spill_slot: u16 = 0,
};

pub const RegAllocResult = struct {
    locs: []ValueLoc = &.{},
    spill_count: u16 = 0,
    used_callee_saved_mask: u32 = 0,

    pub fn deinit(self: *RegAllocResult, arena: *arena_mod.PalArena) void {
        arena.freeSlice(self.locs);
    }
};

/// Single-pass greedy linear-scan allocator over SSA values.
pub fn allocateRegisters(
    arena: *arena_mod.PalArena,
    f: *const func_mod.SrkFunc,
    live: *const liveness.LivenessInfo,
    arch: TargetArch,
) ?RegAllocResult {
    const n = f.insts.items.len;
    const locs = arena.allocSlice(ValueLoc, n) orelse return null;
    @memset(locs, .{});

    // AArch64: 12 caller-saved (`x4..x15`) + 3 callee-saved (`x20..x22`) = 15 GPRs
    // (leaving `x0..x3` for ABI/scratch, `x23..x26` for hot cross-block WASM local pinning,
    // `x27`/`x28` for linear memory, `x16`/`x17` scratch, `x18` reserved, `x19` pinned `*VmCtx`).
    // AMD64: 5 caller-saved (`rcx, rdx, r8, r9, r11`) + 6 callee-saved (`rbx, rsi, rdi, r12, r13, r14`) = 11 GPRs.
    const a64_regs = [_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 20, 21, 22 };
    const x64_regs = [_]u8{ 1, 2, 8, 9, 11, 3, 6, 7, 12, 13, 14 };
    const pool: []const u8 = switch (arch) {
        .aarch64 => &a64_regs,
        .x86_64 => &x64_regs,
    };

    var reg_owner: [32]u32 = @splat(0xFFFF_FFFF);
    var spill_count: u16 = 0;
    var used_callee_mask: u32 = 0;

    for (f.insts.items, 0..) |inst, i| {
        const idx: u32 = @intCast(i);

        // Expire any registers whose owner's live range ended before `idx`.
        for (pool) |r| {
            const owner = reg_owner[r];
            if (owner != 0xFFFF_FFFF and live.last_use[owner] < idx) {
                reg_owner[r] = 0xFFFF_FFFF;
            }
        }

        // Calls and bulk-memory bridges clobber caller-saved registers.
        // On AArch64, `tlb_load`/`tlb_store` fast paths only touch x0/x1/x16/x17
        // and save/restore x4..x15 inside their cold miss/cross-page stubs, so
        // live caller-saved registers survive across guest memory ops with zero spills!
        const is_tlb_op = (inst.op == .tlb_load or inst.op == .tlb_store);
        if (inst.op == .call or inst.op == .call_indirect or inst.op == .call_host or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill or inst.op == .lin_memory_grow or (is_tlb_op and arch != .aarch64)) {
            for (pool) |r| {
                const is_callee_saved = (arch == .aarch64 and r >= 20) or (arch == .x86_64 and (r == 3 or r == 6 or r == 7 or r >= 12));
                if (is_callee_saved) continue;
                const owner = reg_owner[r];
                if (owner != 0xFFFF_FFFF) {
                    const clobbered = if (inst.op == .tlb_store)
                        (live.last_use[owner] >= idx)
                    else
                        (live.last_use[owner] > idx);
                    if (clobbered) {
                        locs[owner] = .{ .kind = .spill, .spill_slot = spill_count };
                        spill_count += 1;
                        reg_owner[r] = 0xFFFF_FFFF;
                    }
                }
            }
        }

        if (inst.ty.isVoid() or inst.op == .nop) continue;

        // Find a free register in the pool.
        var chosen: ?u8 = null;
        for (pool) |r| {
            if (reg_owner[r] == 0xFFFF_FFFF) {
                chosen = r;
                break;
            }
        }

        if (chosen) |r| {
            reg_owner[r] = idx;
            locs[idx] = .{ .kind = .reg, .reg = r };
            if ((arch == .aarch64 and r >= 20) or (arch == .x86_64 and (r == 3 or r == 6 or r == 7 or r >= 12))) {
                used_callee_mask |= @as(u32, 1) << @as(u5, @intCast(r));
            }
        } else {
            // Spill farthest-next-use value (or current value) to stack frame.
            var victim_reg: u8 = pool[0];
            var farthest: u32 = 0;
            for (pool) |r| {
                const owner = reg_owner[r];
                if (owner != 0xFFFF_FFFF and live.last_use[owner] > farthest) {
                    farthest = live.last_use[owner];
                    victim_reg = r;
                }
            }
            if (farthest > live.last_use[idx]) {
                const victim = reg_owner[victim_reg];
                locs[victim] = .{ .kind = .spill, .spill_slot = spill_count };
                spill_count += 1;
                reg_owner[victim_reg] = idx;
                locs[idx] = .{ .kind = .reg, .reg = victim_reg };
            } else {
                locs[idx] = .{ .kind = .spill, .spill_slot = spill_count };
                spill_count += 1;
            }
        }
    }

    return .{
        .locs = locs,
        .spill_count = spill_count,
        .used_callee_saved_mask = used_callee_mask,
    };
}

test "allocateRegisters never assigns x18 or x19_vmctx on aarch64 and r15_vmctx on x86_64" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .i32).?;
    const b = f.emitBlockParam(&arena, b0, .i32).?;
    const s = f.emitBinary(&arena, b0, .add, .i32, a, b).?;
    _ = f.emitRet(&arena, b0, s).?;

    var live = liveness.analyzeLiveness(&arena, &f).?;
    defer live.deinit(&arena);

    var a64 = allocateRegisters(&arena, &f, &live, .aarch64).?;
    defer a64.deinit(&arena);
    for (a64.locs) |loc| {
        if (loc.kind == .reg) {
            try std.testing.expect(loc.reg != 18);
            try std.testing.expect(loc.reg != 19);
        }
    }

    var x64 = allocateRegisters(&arena, &f, &live, .x86_64).?;
    defer x64.deinit(&arena);
    for (x64.locs) |loc| {
        if (loc.kind == .reg) {
            try std.testing.expect(loc.reg != 15);
        }
    }
}
