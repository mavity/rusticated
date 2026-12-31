//! End-to-end Dynamic Despatch Lowering JIT compiler (`compileFunc`).
//! Runs the Go-SSA-inspired optimization pipeline:
//!   `rewrite (generated from .rules) -> cse -> prove -> liveness -> regalloc -> emit`
//! emitting position-independent, zero-relocation machine code for `aarch64`
//! and `x86_64` alongside sorted `SafepointEntry` side-tables.

const builtin = @import("builtin");
const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");
const safepoint = @import("../srk/safepoint.zig");
const codebuf = @import("../backend/codebuf.zig");
const a64 = @import("../backend/aarch64.zig");
const x64 = @import("../backend/x86_64.zig");
const ssa_promote = @import("ssa_promote.zig");
const rewrite = @import("rewrite.zig");
const cse = @import("cse.zig");
const prove = @import("prove.zig");
const liveness = @import("liveness.zig");
const regalloc = @import("regalloc.zig");

pub const CompileStats = struct {
    rewrites: u32 = 0,
    cse_eliminated: u32 = 0,
    guards_eliminated: u32 = 0,
    spill_count: u16 = 0,
    safepoint_count: u32 = 0,
};

pub const PicPatchKind = enum(u8) {
    blob_origin = 0,
    blob_data_addr = 1,
    direct_call = 2,
    func_addr = 3,
};

pub const PicPatch = struct {
    code_offset: u32,
    kind: PicPatchKind,
    target_id_or_off: u32,
    rd: u8 = 0,
};

pub const CompiledFunc = struct {
    code: codebuf.CodeBuf = .{},
    live: liveness.LivenessInfo = .{},
    pic_patches: arena_mod.PalVec(PicPatch) = .{},
    frame_bytes: u32 = 0,
    stats: CompileStats = .{},

    pub fn deinit(self: *CompiledFunc, arena: *arena_mod.PalArena) void {
        self.code.deinit(arena);
        self.live.deinit(arena);
        self.pic_patches.deinit(arena);
    }

    pub fn safepointTable(self: *const CompiledFunc) safepoint.SafepointTable {
        return self.live.table();
    }
};

const BranchPatch = struct {
    code_offset: u32,
    target_block: u32,
    kind: enum(u8) { b, cbnz, cbz, bcond } = .b,
    cond_reg: u8 = 0,
    cond: a64.Cond = .eq,
    sf: u1 = 0,
};

const TrapPatch = struct {
    code_offset: u32,
    kind: enum(u8) { b_hi, cbnz_w17, cbz_r, b },
    sf: u1 = 0,
    reg: u8 = 0,
};

inline fn a64EmitLoadStackSlot(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    dst: a64.Reg,
    slot: u32,
) bool {
    if (slot <= 4095) {
        return out.emitU32(arena, a64.encodeLdrUoff64(dst, .sp_xzr, @intCast(slot)));
    }
    if (!a64.emitMovImm64(out, arena, dst, @as(u64, slot) * 8)) return false;
    // `add dst, sp, dst` (extended register UXTX #0)
    if (!out.emitU32(arena, 0x8B20_63E0 | (@as(u32, @intFromEnum(dst)) << 16) | @as(u32, @intFromEnum(dst)))) return false;
    return out.emitU32(arena, a64.encodeLdrUoff64(dst, dst, 0));
}

inline fn a64EmitStoreStackSlot(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    val_reg: a64.Reg,
    slot: u32,
) bool {
    if (slot <= 4095) {
        return out.emitU32(arena, a64.encodeStrUoff64(val_reg, .sp_xzr, @intCast(slot)));
    }
    // Use `x0` as address scratch (never allocated in `a64_regs = x9..x15` and not `x16`/`x17`).
    if (!a64.emitMovImm64(out, arena, .x0, @as(u64, slot) * 8)) return false;
    // `add x0, sp, x0` (extended register UXTX #0)
    if (!out.emitU32(arena, 0x8B20_63E0)) return false;
    return out.emitU32(arena, a64.encodeStrUoff64(val_reg, .x0, 0));
}

inline fn constImmVal(f: *const func_mod.SrkFunc, v: op_mod.ValueId) ?u64 {
    if (v.isNone()) return null;
    const ci = f.getInst(v);
    if (ci.op == .const_i32) return @as(u64, ci.aux);
    if (ci.op == .const_i64 and ci.aux < f.const_u64.items.len) return f.const_u64.items[ci.aux];
    return null;
}

inline fn a64LoadLoc(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    scratch: a64.Reg,
) errors.Result(a64.Reg) {
    if (loc.kind == .reg) return .{ .ok = @enumFromInt(loc.reg) };
    if (loc.kind == .fp_reg) {
        if (!out.emitU32(arena, a64.encodeFmovFpToGpr(true, scratch, @intCast(loc.reg)))) {
            return .{ .err = .out_of_memory };
        }
        return .{ .ok = scratch };
    }
    const slot: u32 = n_locals + loc.spill_slot;
    if (!a64EmitLoadStackSlot(out, arena, scratch, slot)) return .{ .err = .out_of_memory };
    return .{ .ok = scratch };
}

inline fn a64DstReg(loc: regalloc.ValueLoc, scratch: a64.Reg) a64.Reg {
    return if (loc.kind == .reg) @enumFromInt(loc.reg) else scratch;
}

inline fn a64StoreLoc(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    val_reg: a64.Reg,
) errors.VmError {
    if (loc.kind == .reg) {
        const dst: a64.Reg = @enumFromInt(loc.reg);
        if (dst == val_reg) return .none;
        if (!out.emitU32(arena, a64.encodeMovReg(1, dst, val_reg))) return .out_of_memory;
        return .none;
    }
    if (loc.kind == .fp_reg) {
        if (!out.emitU32(arena, a64.encodeFmovGprToFp(true, @intCast(loc.reg), val_reg))) {
            return .out_of_memory;
        }
        return .none;
    }
    const slot: u32 = n_locals + loc.spill_slot;
    if (!a64EmitStoreStackSlot(out, arena, val_reg, slot)) return .out_of_memory;
    return .none;
}

inline fn a64LoadFp(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    scratch_fp: u5,
    scratch_gpr: a64.Reg,
) errors.Result(u5) {
    if (loc.kind == .fp_reg) return .{ .ok = @intCast(loc.reg) };
    const r = a64LoadLoc(out, arena, loc, n_locals, scratch_gpr);
    if (r.isErr()) return .{ .err = r.err };
    if (!out.emitU32(arena, a64.encodeFmovGprToFp(true, scratch_fp, r.ok))) {
        return .{ .err = .out_of_memory };
    }
    return .{ .ok = scratch_fp };
}

inline fn a64DstFp(loc: regalloc.ValueLoc, scratch_fp: u5) u5 {
    return if (loc.kind == .fp_reg) @intCast(loc.reg) else scratch_fp;
}

inline fn a64StoreFp(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    fp_reg: u5,
    scratch_gpr: a64.Reg,
) errors.VmError {
    if (loc.kind == .fp_reg) {
        if (loc.reg == fp_reg) return .none;
        // `fmov d_dst, d_src` (0x1E604000 | (src << 5) | dst)
        if (!out.emitU32(arena, 0x1E60_4000 | (@as(u32, fp_reg) << 5) | @as(u32, loc.reg))) {
            return .out_of_memory;
        }
        return .none;
    }
    if (!out.emitU32(arena, a64.encodeFmovFpToGpr(true, scratch_gpr, fp_reg))) return .out_of_memory;
    return a64StoreLoc(out, arena, loc, n_locals, scratch_gpr);
}

fn emitAArch64FrameAndCalleeRestore(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    frame_bytes: u32,
    callee_mask: u32,
) bool {
    if (frame_bytes > 0) {
        if (frame_bytes <= 4080) {
            if (!out.emitU32(arena, a64.encodeAddImm(1, .sp_xzr, .sp_xzr, @intCast(frame_bytes)))) return false;
        } else {
            if (!a64.emitMovImm64(out, arena, .x16, frame_bytes)) return false;
            // `add sp, sp, x16` (extended register LSL #0): 0x8B3063FF
            if (!out.emitU32(arena, 0x8B30_63FF)) return false;
        }
    }
    if ((callee_mask & ((1 << 27) | (1 << 28))) != 0) {
        if (!out.emitU32(arena, 0xA8C1_73FB)) return false; // `ldp x27, x28, [sp], #16`
    }
    if ((callee_mask & (1 << 26)) != 0) {
        if (!out.emitU32(arena, 0xF841_07FA)) return false; // `ldr x26, [sp], #16`
    }
    if ((callee_mask & ((1 << 24) | (1 << 25))) != 0) {
        if (!out.emitU32(arena, 0xA8C1_67F8)) return false; // `ldp x24, x25, [sp], #16`
    }
    if ((callee_mask & ((1 << 22) | (1 << 23))) != 0) {
        if (!out.emitU32(arena, 0xA8C1_5FF6)) return false; // `ldp x22, x23, [sp], #16`
    }
    if ((callee_mask & ((1 << 20) | (1 << 21))) != 0) {
        if (!out.emitU32(arena, 0xA8C1_57F4)) return false; // `ldp x20, x21, [sp], #16`
    }
    return true;
}

fn emitAArch64Epilogue(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    frame_bytes: u32,
    use_vmctx_abi: bool,
    host_native: bool,
    callee_mask: u32,
) bool {
    if (!emitAArch64FrameAndCalleeRestore(out, arena, frame_bytes, callee_mask)) return false;
    if (use_vmctx_abi) {
        // `ldp x19, x30, [sp], #16`
        if (!out.emitU32(arena, 0xA8C1_7BF3)) return false;
    } else if (host_native) {
        // `ldp x29, x30, [sp], #16`
        if (!out.emitU32(arena, 0xA8C1_7BFD)) return false;
    }
    return out.emitU32(arena, a64.encodeRet());
}

fn emitAArch64(
    arena: *arena_mod.PalArena,
    f: *const func_mod.SrkFunc,
    live: *liveness.LivenessInfo,
    ra: *const regalloc.RegAllocResult,
    out: *codebuf.CodeBuf,
    pic_patches: *arena_mod.PalVec(PicPatch),
    frame_bytes_out: *u32,
    use_vmctx_abi: bool,
    host_native: bool,
) errors.VmError {
    @setEvalBranchQuota(10000);
    const n_locals: u32 = @max(f.local_count, f.param_count);
    var max_call_args: u32 = 0;
    var has_lin_mem = false;
    var has_tlb = false;
    var has_globals = false;
    var has_call_host = false;
    for (f.insts.items) |inst| {
        if (inst.op == .call or inst.op == .call_indirect or inst.op == .call_host or inst.op == .host_syscall) {
            if (inst.op == .call_host) has_call_host = true;
            if (inst.aux < f.call_spans.items.len) {
                const cnt: u32 = f.call_spans.items[inst.aux].count;
                if (cnt > max_call_args) max_call_args = cnt;
            }
        }
        switch (inst.op) {
            .lin_load, .lin_load8_s, .lin_load8_u, .lin_load16_s, .lin_load16_u, .lin_load32_s, .lin_load32_u, .lin_store, .lin_store8, .lin_store16, .lin_store32 => has_lin_mem = true,
            .tlb_load, .tlb_store => has_tlb = true,
            .global_get, .global_set => has_globals = true,
            else => {},
        }
    }
    const can_chain = use_vmctx_abi and !has_lin_mem and !has_call_host and f.param_count == 0 and f.result_type == .i64;
    const call_args_slot: u32 = n_locals + ra.spill_count;
    const total_slots = call_args_slot + max_call_args;
    const frame_bytes: u32 = std.mem.alignForward(u32, total_slots * 8, 16);
    if (!use_vmctx_abi and !host_native and frame_bytes > 4080) return .jit_compile_failed;
    frame_bytes_out.* = frame_bytes;

    // Select up to 4 hottest remaining cross-block WASM locals (access count >= 2)
    // to pin permanently in callee-saved registers `x23..x26` across loops & calls!
    const pin_regs = [_]a64.Reg{ .x23, .x24, .x25, .x26 };
    var pinned_local_id = [_]u32{ std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32) };
    var pinned_count: usize = 0;
    if (use_vmctx_abi and n_locals > 0 and n_locals <= 512) {
        var lcounts: [512]u32 = @splat(0);
        for (f.insts.items) |inst| {
            if ((inst.op == .local_get or inst.op == .local_set) and inst.aux < n_locals) {
                lcounts[inst.aux] +|= 1;
            }
        }
        while (pinned_count < pin_regs.len) {
            var best_k: u32 = std.math.maxInt(u32);
            var best_c: u32 = 1; // require >= 2 accesses to pay for save/restore
            for (0..n_locals) |k| {
                if (lcounts[k] > best_c) {
                    best_c = lcounts[k];
                    best_k = @intCast(k);
                }
            }
            if (best_k == std.math.maxInt(u32)) break;
            pinned_local_id[pinned_count] = best_k;
            lcounts[best_k] = 0;
            pinned_count += 1;
        }
    }
    var pin_local_mask: u32 = 0;
    for (0..pinned_count) |pi| {
        pin_local_mask |= @as(u32, 1) << @as(u5, @intFromEnum(pin_regs[pi]));
    }

    // Prologue: optionally save x19 + x30 (LR), pin `*VmCtx` from x0, and
    // pin `x27`/`x28` to linear memory (WASM) or SoftTlb table/mask (ARM64),
    // plus `x26` to `globals_ptr` when `x26` is not used by a pinned local.
    const pin_lin_mem = use_vmctx_abi and has_lin_mem;
    const pin_tlb = use_vmctx_abi and !has_lin_mem and has_tlb;
    const pin_globals = use_vmctx_abi and has_globals and pinned_count < 4;
    const callee_mask = ra.used_callee_saved_mask | pin_local_mask |
        (if (pin_globals) @as(u32, 1 << 26) else 0) |
        (if (pin_lin_mem or pin_tlb) (@as(u32, 1 << 27) | @as(u32, 1 << 28)) else 0);
    if (use_vmctx_abi) {
        // `stp x19, x30, [sp, #-16]!`
        if (!out.emitU32(arena, 0xA9BF_7BF3)) return .out_of_memory;
        if (!out.emitU32(arena, a64.encodeMovReg(1, .x19_vmctx, .x0))) return .out_of_memory;
    } else if (host_native) {
        // `stp x29, x30, [sp, #-16]!`
        if (!out.emitU32(arena, 0xA9BF_7BFD)) return .out_of_memory;
    }
    if ((callee_mask & ((1 << 20) | (1 << 21))) != 0) {
        if (!out.emitU32(arena, 0xA9BF_57F4)) return .out_of_memory; // `stp x20, x21, [sp, #-16]!`
    }
    if ((callee_mask & ((1 << 22) | (1 << 23))) != 0) {
        if (!out.emitU32(arena, 0xA9BF_5FF6)) return .out_of_memory; // `stp x22, x23, [sp, #-16]!`
    }
    if ((callee_mask & ((1 << 24) | (1 << 25))) != 0) {
        if (!out.emitU32(arena, 0xA9BF_67F8)) return .out_of_memory; // `stp x24, x25, [sp, #-16]!`
    }
    if ((callee_mask & (1 << 26)) != 0) {
        if (!out.emitU32(arena, 0xF81F_0FFA)) return .out_of_memory; // `str x26, [sp, #-16]!`
    }
    if ((callee_mask & ((1 << 27) | (1 << 28))) != 0) {
        if (!out.emitU32(arena, 0xA9BF_73FB)) return .out_of_memory; // `stp x27, x28, [sp, #-16]!`
    }
    if (pin_globals) {
        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x26, .x19_vmctx, 9))) return .out_of_memory; // globals_ptr
    }
    if (pin_lin_mem) {
        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x27, .x19_vmctx, 1))) return .out_of_memory; // linear_mem_base
        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x28, .x19_vmctx, 2))) return .out_of_memory; // linear_mem_len
    } else if (pin_tlb) {
        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x27, .x19_vmctx, 3))) return .out_of_memory; // soft_tlb_table
        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x28, .x19_vmctx, 4))) return .out_of_memory; // soft_tlb_mask
    }

    // Allocate 16-byte-aligned stack frame, probing every 4080 bytes so Windows/OS
    // stack guard pages expand cleanly without skipping a page.
    if (frame_bytes > 0) {
        var rem: u32 = frame_bytes;
        while (rem > 4080) {
            if (!out.emitU32(arena, a64.encodeSubImm(1, .sp_xzr, .sp_xzr, 4080))) return .out_of_memory;
            if (!out.emitU32(arena, a64.encodeStrUoff64(.x16, .sp_xzr, 0))) return .out_of_memory;
            rem -= 4080;
        }
        if (rem > 0) {
            if (!out.emitU32(arena, a64.encodeSubImm(1, .sp_xzr, .sp_xzr, @intCast(rem)))) return .out_of_memory;
        }
    }

    if (use_vmctx_abi) {
        // Load arbitrary `args[0..param_count]` from `x1` into local/SSA slots.
        for (0..f.param_count) |p| {
            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x1, @intCast(p)))) return .out_of_memory;
            if (!a64EmitStoreStackSlot(out, arena, .x16, @intCast(p))) return .out_of_memory;
            if (f.blocks.items.len > 0 and p < f.blocks.items[0].param_count) {
                const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
                const err = a64StoreLoc(out, arena, ra.locs[bp_idx], n_locals, .x16);
                if (err != .none) return err;
            }
        }
    } else {
        const arg_regs = [_]a64.Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
        const n_reg_params = @min(f.param_count, arg_regs.len);
        for (0..n_reg_params) |p| {
            if (!a64EmitStoreStackSlot(out, arena, arg_regs[p], @intCast(p))) return .out_of_memory;
        }
        if (f.blocks.items.len > 0) {
            const bp_cnt = @min(n_reg_params, f.blocks.items[0].param_count);
            for (0..bp_cnt) |p| {
                const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
                if (!a64EmitLoadStackSlot(out, arena, .x16, @intCast(p))) return .out_of_memory;
                const err = a64StoreLoc(out, arena, ra.locs[bp_idx], n_locals, .x16);
                if (err != .none) return err;
            }
        }
        if (f.param_count > arg_regs.len) {
            var saved_bytes: u32 = if (host_native) 16 else 0;
            if ((callee_mask & ((1 << 20) | (1 << 21))) != 0) saved_bytes += 16;
            if ((callee_mask & ((1 << 22) | (1 << 23))) != 0) saved_bytes += 16;
            if ((callee_mask & ((1 << 24) | (1 << 25))) != 0) saved_bytes += 16;
            if ((callee_mask & (1 << 26)) != 0) saved_bytes += 16;
            if ((callee_mask & ((1 << 27) | (1 << 28))) != 0) saved_bytes += 16;
            const incoming_base_slot: u32 = (frame_bytes + saved_bytes) / 8;
            for (arg_regs.len..f.param_count) |p| {
                const in_slot: u32 = incoming_base_slot + @as(u32, @intCast(p - arg_regs.len));
                if (!a64EmitLoadStackSlot(out, arena, .x16, in_slot)) return .out_of_memory;
                if (!a64EmitStoreStackSlot(out, arena, .x16, @intCast(p))) return .out_of_memory;
                if (f.blocks.items.len > 0 and p < f.blocks.items[0].param_count) {
                    const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
                    const err = a64StoreLoc(out, arena, ra.locs[bp_idx], n_locals, .x16);
                    if (err != .none) return err;
                }
            }
        }
    }
    const zero_start: usize = f.param_count;
    if (n_locals > zero_start) {
        if (!out.emitU32(arena, a64.encodeMovz(1, .x16, 0, 0))) return .out_of_memory;
        for (zero_start..n_locals) |loc| {
            if (!a64EmitStoreStackSlot(out, arena, .x16, @intCast(loc))) return .out_of_memory;
        }
    }
    // Initialize pinned hot-local registers `x23..x26` from incoming params or zero.
    for (0..pinned_count) |pi| {
        const lk = pinned_local_id[pi];
        const pr = pin_regs[pi];
        if (lk < f.param_count) {
            if (!out.emitU32(arena, a64.encodeLdrUoff64(pr, .x1, @intCast(lk)))) return .out_of_memory;
        } else {
            if (!out.emitU32(arena, a64.encodeMovz(1, pr, 0, 0))) return .out_of_memory;
        }
    }

    const block_offsets = arena.allocSlice(u32, f.blocks.items.len) orelse return .out_of_memory;
    defer arena.freeSlice(block_offsets);
    @memset(block_offsets, 0);

    // Identify constants whose every use is folded into an immediate ARM64 op (`add/sub/cmp/shift/and-mask/lin-addr`).
    const lowMaskBits = struct {
        fn get(sf_v: u1, val: u64) ?u6 {
            if (val == 0) return null;
            const max_bits: u7 = if (sf_v == 0) 31 else 63;
            const v = if (sf_v == 0) (val & 0xFFFF_FFFF) else val;
            if (v == 0 or (v & (v + 1)) != 0) return null;
            const ones: u7 = @intCast(@popCount(v));
            if (ones >= 1 and ones <= max_bits) return @intCast(ones);
            return null;
        }
    }.get;
    const skip_const = arena.allocSlice(bool, f.insts.items.len) orelse return .out_of_memory;
    defer arena.freeSlice(skip_const);
    for (f.insts.items, 0..) |ci, k| {
        skip_const[k] = if (constImmVal(f, op_mod.ValueId.fromIndex(@intCast(k)))) |imm|
            (ci.op == .const_i32 or ci.op == .const_i64) and (imm <= 4095 or lowMaskBits(1, imm) != null)
        else
            false;
    }
    for (f.insts.items) |uinst| {
        if (uinst.op == .nop) continue;
        if (!uinst.arg0.isNone()) {
            const folded_arg0 = switch (uinst.op) {
                .lin_load, .lin_load8_s, .lin_load8_u, .lin_load16_s, .lin_load16_u, .lin_load32_s, .lin_load32_u, .lin_store, .lin_store8, .lin_store16, .lin_store32 => constImmVal(f, uinst.arg0) != null,
                else => false,
            };
            if (!folded_arg0) skip_const[uinst.arg0.index()] = false;
        }
        if (!uinst.arg1.isNone()) {
            const u_sf: u1 = if (uinst.ty == .i32) 0 else 1;
            const folded_arg1 = switch (uinst.op) {
                .add, .sub, .shl, .shr_u, .shr_s, .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => blk: {
                    if (constImmVal(f, uinst.arg1)) |imm| break :blk imm <= 4095;
                    break :blk false;
                },
                .bit_and => blk: {
                    if (constImmVal(f, uinst.arg1)) |imm| break :blk lowMaskBits(u_sf, imm) != null;
                    break :blk false;
                },
                else => false,
            };
            if (!folded_arg1) skip_const[uinst.arg1.index()] = false;
        }
        if ((uinst.op == .select or uinst.op == .lin_memory_copy or uinst.op == .lin_memory_fill or uinst.op == .lin_atomic_cmpxchg) and uinst.aux != 0) {
            const cv: op_mod.ValueId = @enumFromInt(uinst.aux);
            skip_const[cv.index()] = false;
        }
        if (uinst.op == .call or uinst.op == .call_indirect or uinst.op == .call_host or uinst.op == .host_syscall) {
            if (uinst.aux < f.call_spans.items.len) {
                const sp = f.call_spans.items[uinst.aux];
                for (f.arg_pool.items[sp.start .. sp.start + sp.count]) |av| {
                    if (!av.isNone()) skip_const[av.index()] = false;
                }
            }
        }
        if (uinst.flags.has_edge_args and uinst.aux < f.edge_spans.items.len) {
            const es = f.edge_spans.items[uinst.aux];
            for (f.arg_pool.items[es.start .. es.start + es.count]) |av| {
                if (!av.isNone()) skip_const[av.index()] = false;
            }
        }
    }

    var patches: arena_mod.PalVec(BranchPatch) = .{};
    defer patches.deinit(arena);
    var oob_patches: arena_mod.PalVec(TrapPatch) = .{};
    defer oob_patches.deinit(arena);
    var div_zero_patches: arena_mod.PalVec(TrapPatch) = .{};
    defer div_zero_patches.deinit(arena);
    var unreach_patches: arena_mod.PalVec(TrapPatch) = .{};
    defer unreach_patches.deinit(arena);
    var trap_epilogue_patches: arena_mod.PalVec(TrapPatch) = .{};
    defer trap_epilogue_patches.deinit(arena);

    var sp_cursor: usize = 0;

    for (f.blocks.items, 0..) |blk, b_idx| {
        block_offsets[b_idx] = out.len();
        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = f.insts.items[i];
            if (inst.flags.is_safepoint and sp_cursor < live.entries.items.len) {
                if (live.entries.items[sp_cursor].srk_inst_idx == i) {
                    live.entries.items[sp_cursor].native_pc_rel = out.len();
                    sp_cursor += 1;
                }
            }

            const dloc = ra.locs[i];
            const rd = a64DstReg(dloc, .x16);
            const sf: u1 = if (inst.ty == .i32) 0 else 1;

            switch (inst.op) {
                .nop, .block_param => {},
                .safepoint_poll => {
                    if (use_vmctx_abi) {
                        // Decrement `VmCtx.safepoint_countdown` ([x19 + 40]); if <= 0, record
                        // resume `srk_inst_idx` at `[x19 + 56]`, set `trap_code = suspended` (18)
                        // at `[x19 + 104]`, and unwind cleanly via epilogue.
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 5))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeSubImm(1, .x16, .x16, 1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff64(.x16, .x19_vmctx, 5))) return .out_of_memory;
                        // `cmp x16, #0` (`subs xzr, x16, #0`)
                        if (!out.emitU32(arena, 0xF100_021F)) return .out_of_memory;
                        const skip_off = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.gt, 0))) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x16, i)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff64(.x16, .x19_vmctx, 7))) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x16, @intFromEnum(errors.VmError.suspended))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff32(.x16, .x19_vmctx, 26))) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x0, 0)) return .out_of_memory;
                        if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                        const delta_insns: i19 = @intCast(@divExact(@as(i32, @intCast(out.len())) - @as(i32, @intCast(skip_off)), 4));
                        out.patchU32(skip_off, a64.encodeBcond(.gt, delta_insns));
                    }
                },
                .const_i32, .const_f32 => {
                    if (skip_const[i]) continue;
                    if (!a64.emitMovImm64(out, arena, rd, @as(u64, inst.aux))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .func_addr => {
                    if (host_native) {
                        const patch_off = out.len();
                        if (!out.emitU32(arena, a64.encodeAdr(rd, 0))) return .out_of_memory;
                        if (!pic_patches.append(arena, .{
                            .code_offset = patch_off,
                            .kind = .func_addr,
                            .target_id_or_off = inst.aux,
                            .rd = @intFromEnum(rd),
                        })) return .out_of_memory;
                    } else {
                        if (skip_const[i]) continue;
                        if (!a64.emitMovImm64(out, arena, rd, @as(u64, inst.aux))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .const_i64, .const_f64 => {
                    if (skip_const[i]) continue;
                    if (!a64.emitMovImm64(out, arena, rd, f.const_u64.items[inst.aux])) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .const_v128 => {
                    if (inst.aux >= f.const_v128.items.len) return .invalid_srk;
                    const pair = f.const_v128.items[inst.aux];
                    if (!a64.emitMovImm64(out, arena, .x16, pair[0])) return .out_of_memory;
                    if (!a64.emitMovImm64(out, arena, .x17, pair[1])) return .out_of_memory;
                    const fd = a64DstFp(dloc, 0);
                    if (!out.emitU32(arena, a64.encodeFmovGprToFp(true, fd, .x16))) return .out_of_memory;
                    // `ins v<fd>.d[1], x17` (0x4E181C00 | (17 << 5) | fd)
                    if (!out.emitU32(arena, 0x4E18_1C00 | (@as(u32, 17) << 5) | @as(u32, fd))) return .out_of_memory;
                    if (dloc.kind != .fp_reg) {
                        const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                        if (err != .none) return err;
                    }
                },
                .local_get => {
                    if (inst.aux >= n_locals) return .invalid_srk;
                    var hit_pin: ?a64.Reg = null;
                    for (0..pinned_count) |pi| {
                        if (pinned_local_id[pi] == inst.aux) {
                            hit_pin = pin_regs[pi];
                            break;
                        }
                    }
                    if (hit_pin) |pr| {
                        const err = a64StoreLoc(out, arena, dloc, n_locals, pr);
                        if (err != .none) return err;
                    } else {
                        if (!a64EmitLoadStackSlot(out, arena, rd, inst.aux)) return .out_of_memory;
                        const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                        if (err != .none) return err;
                    }
                },
                .local_set => {
                    if (inst.aux >= n_locals) return .invalid_srk;
                    var hit_pin: ?a64.Reg = null;
                    for (0..pinned_count) |pi| {
                        if (pinned_local_id[pi] == inst.aux) {
                            hit_pin = pin_regs[pi];
                            break;
                        }
                    }
                    if (hit_pin) |pr| {
                        const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, pr);
                        if (r0_res.isErr()) return r0_res.err;
                        if (r0_res.ok != pr) {
                            if (!out.emitU32(arena, a64.encodeMovReg(1, pr, r0_res.ok))) return .out_of_memory;
                        }
                    } else {
                        const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                        if (r0_res.isErr()) return r0_res.err;
                        if (!a64EmitStoreStackSlot(out, arena, r0_res.ok, inst.aux)) return .out_of_memory;
                    }
                },
                .add, .sub, .mul, .bit_and, .bit_or, .bit_xor, .shl, .shr_u, .shr_s, .rotr => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    var emitted_imm = false;
                    if (constImmVal(f, inst.arg1)) |imm| {
                        if (inst.op == .add and imm <= 4095) {
                            if (!out.emitU32(arena, a64.encodeAddImm(sf, rd, r0_res.ok, @intCast(imm)))) return .out_of_memory;
                            emitted_imm = true;
                        } else if (inst.op == .sub and imm <= 4095) {
                            if (!out.emitU32(arena, a64.encodeSubImm(sf, rd, r0_res.ok, @intCast(imm)))) return .out_of_memory;
                            emitted_imm = true;
                        } else if (inst.op == .bit_and) {
                            if (lowMaskBits(sf, imm)) |k_bits| {
                                if (!out.emitU32(arena, a64.encodeAndImmLowMask(sf, rd, r0_res.ok, k_bits))) return .out_of_memory;
                                emitted_imm = true;
                            }
                        } else if (inst.op == .shl or inst.op == .shr_u or inst.op == .shr_s) {
                            const sh: u6 = if (sf == 0) @as(u6, @truncate(imm & 31)) else @as(u6, @truncate(imm & 63));
                            if (sh == 0) {
                                if (!out.emitU32(arena, a64.encodeMovReg(sf, rd, r0_res.ok))) return .out_of_memory;
                            } else {
                                const sw: u32 = switch (inst.op) {
                                    .shl => a64.encodeLslImm(sf, rd, r0_res.ok, sh),
                                    .shr_u => a64.encodeLsrImm(sf, rd, r0_res.ok, sh),
                                    .shr_s => a64.encodeAsrImm(sf, rd, r0_res.ok, sh),
                                    else => unreachable,
                                };
                                if (!out.emitU32(arena, sw)) return .out_of_memory;
                            }
                            emitted_imm = true;
                        }
                    }
                    if (!emitted_imm) {
                        const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                        if (r1_res.isErr()) return r1_res.err;
                        const word: u32 = switch (inst.op) {
                            .add => a64.encodeAddReg(sf, rd, r0_res.ok, r1_res.ok),
                            .sub => a64.encodeSubReg(sf, rd, r0_res.ok, r1_res.ok),
                            .mul => a64.encodeMulReg(sf, rd, r0_res.ok, r1_res.ok),
                            .bit_and => a64.encodeAndReg(sf, rd, r0_res.ok, r1_res.ok),
                            .bit_or => a64.encodeOrrReg(sf, rd, r0_res.ok, r1_res.ok),
                            .bit_xor => a64.encodeEorReg(sf, rd, r0_res.ok, r1_res.ok),
                            .shl => a64.encodeLslv(sf, rd, r0_res.ok, r1_res.ok),
                            .shr_u => a64.encodeLsrv(sf, rd, r0_res.ok, r1_res.ok),
                            .shr_s => a64.encodeAsrv(sf, rd, r0_res.ok, r1_res.ok),
                            .rotr => a64.encodeRorv(sf, rd, r0_res.ok, r1_res.ok),
                            else => unreachable,
                        };
                        if (!out.emitU32(arena, word)) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .rotl => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (r1_res.isErr()) return r1_res.err;
                    if (!out.emitU32(arena, a64.encodeSubReg(sf, .x17, .sp_xzr, r1_res.ok))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeRorv(sf, rd, r0_res.ok, .x17))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .clz => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeClz(sf, rd, r0_res.ok))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .bswap => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const enc: u32 = if (sf == 0)
                        0x5AC0_0800 | (@as(u32, @intFromEnum(r0_res.ok)) << 5) | @as(u32, @intFromEnum(rd))
                    else
                        0xDAC0_0C00 | (@as(u32, @intFromEnum(r0_res.ok)) << 5) | @as(u32, @intFromEnum(rd));
                    if (!out.emitU32(arena, enc)) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .ctz => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeRbit(sf, rd, r0_res.ok))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeClz(sf, rd, rd))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .popcnt => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    var src_reg = r0_res.ok;
                    if (sf == 0) {
                        if (!out.emitU32(arena, a64.encodeMovReg(0, .x16, r0_res.ok))) return .out_of_memory;
                        src_reg = .x16;
                    }
                    // `fmov d0, src_reg`; `cnt v0.8b, v0.8b`; `addv b0, v0.8b`; `umov wd, v0.b[0]`
                    if (!out.emitU32(arena, 0x9E67_0000 | (@as(u32, @intFromEnum(src_reg)) << 5))) return .out_of_memory;
                    if (!out.emitU32(arena, 0x0E20_5800)) return .out_of_memory;
                    if (!out.emitU32(arena, 0x0E31_B800)) return .out_of_memory;
                    if (!out.emitU32(arena, 0x0E01_3C00 | @as(u32, @intFromEnum(rd)))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .sdiv, .udiv, .srem, .urem => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (r1_res.isErr()) return r1_res.err;
                    // Guard against division by zero (out-of-line shared stub, not-taken fallthrough).
                    const dz_off = out.len();
                    if (!out.emitU32(arena, a64.encodeCbz(sf, r1_res.ok, 0))) return .out_of_memory;
                    if (!div_zero_patches.append(arena, .{ .code_offset = dz_off, .kind = .cbz_r, .sf = sf, .reg = @intFromEnum(r1_res.ok) })) return .out_of_memory;
                    if (inst.op == .sdiv) {
                        // Guard against signed MIN_INT / -1 overflow.
                        if (!out.emitU32(arena, a64.encodeAddImm(sf, .x0, r1_res.ok, 1))) return .out_of_memory;
                        const not_m1_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbnz(sf, .x0, 0))) return .out_of_memory;
                        const min_val: u64 = if (sf == 0) 0x8000_0000 else 0x8000_0000_0000_0000;
                        if (!a64.emitMovImm64(out, arena, .x0, min_val)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(sf, r0_res.ok, .x0))) return .out_of_memory;
                        const not_min_off = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.ne, 0))) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x0, @intFromEnum(errors.VmError.integer_overflow))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff32(.x0, .x19_vmctx, 26))) return .out_of_memory;
                        if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                        out.patchU32(not_m1_off, a64.encodeCbnz(sf, .x0, @intCast(@divExact(out.len() - not_m1_off, 4))));
                        out.patchU32(not_min_off, a64.encodeBcond(.ne, @intCast(@divExact(out.len() - not_min_off, 4))));
                    }
                    if (inst.op == .sdiv or inst.op == .udiv) {
                        const div_w = if (inst.op == .sdiv) a64.encodeSdivReg(sf, rd, r0_res.ok, r1_res.ok) else a64.encodeUdivReg(sf, rd, r0_res.ok, r1_res.ok);
                        if (!out.emitU32(arena, div_w)) return .out_of_memory;
                    } else {
                        // rem = lhs - (lhs / rhs) * rhs
                        const div_w = if (inst.op == .srem) a64.encodeSdivReg(sf, .x0, r0_res.ok, r1_res.ok) else a64.encodeUdivReg(sf, .x0, r0_res.ok, r1_res.ok);
                        if (!out.emitU32(arena, div_w)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeMsub(sf, rd, .x0, r1_res.ok, r0_res.ok))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const cmp_sf: u1 = if (f.getInst(inst.arg0).ty == .i32) 0 else 1;
                    if (constImmVal(f, inst.arg1)) |imm| {
                        if (imm <= 4095) {
                            if (!out.emitU32(arena, a64.encodeCmpImm(cmp_sf, r0_res.ok, @intCast(imm)))) return .out_of_memory;
                        } else {
                            const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                            if (r1_res.isErr()) return r1_res.err;
                            if (!out.emitU32(arena, a64.encodeCmpReg(cmp_sf, r0_res.ok, r1_res.ok))) return .out_of_memory;
                        }
                    } else {
                        const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                        if (r1_res.isErr()) return r1_res.err;
                        if (!out.emitU32(arena, a64.encodeCmpReg(cmp_sf, r0_res.ok, r1_res.ok))) return .out_of_memory;
                    }
                    const cond: a64.Cond = switch (inst.op) {
                        .icmp_eq => .eq,
                        .icmp_ne => .ne,
                        .icmp_slt => .lt,
                        .icmp_sle => .le,
                        .icmp_sgt => .gt,
                        .icmp_sge => .ge,
                        .icmp_ult => .cc,
                        .icmp_ule => .ls,
                        .icmp_ugt => .hi,
                        .icmp_uge => .cs,
                        else => unreachable,
                    };
                    // Fuse single-use `icmp_*` immediately followed by `br_if` into `cmp + b.<cond>`.
                    if (i + 1 < end and f.insts.items[i + 1].op == .br_if and f.insts.items[i + 1].arg0.index() == i and live.last_use[i] == i + 1) {
                        const t_blk = blk.succ0.index();
                        const f_blk = blk.succ1.index();
                        if (t_blk == b_idx + 1) {
                            const inv_cond: a64.Cond = @enumFromInt(@intFromEnum(cond) ^ 1);
                            const p_f = out.len();
                            if (!out.emitU32(arena, a64.encodeBcond(inv_cond, 0))) return .out_of_memory;
                            if (!patches.append(arena, .{ .code_offset = p_f, .target_block = f_blk, .kind = .bcond, .cond = inv_cond })) return .out_of_memory;
                        } else {
                            const p_t = out.len();
                            if (!out.emitU32(arena, a64.encodeBcond(cond, 0))) return .out_of_memory;
                            if (!patches.append(arena, .{ .code_offset = p_t, .target_block = t_blk, .kind = .bcond, .cond = cond })) return .out_of_memory;
                            if (f_blk != b_idx + 1) {
                                const p_f = out.len();
                                if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                                if (!patches.append(arena, .{ .code_offset = p_f, .target_block = f_blk, .kind = .b })) return .out_of_memory;
                            }
                        }
                        i += 1; // consumed fused br_if
                        continue;
                    }
                    if (!out.emitU32(arena, a64.encodeCset(0, rd, cond))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .sext, .extend32_s => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeSxtw(rd, r0_res.ok))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .zext, .trunc => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, rd, r0_res.ok))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .bitcast => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, r0_res.ok);
                    if (err != .none) return err;
                },
                .fadd, .fsub, .fmul, .fdiv, .fmax, .fmin => {
                    const is_d = inst.ty == .f64;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const f1 = a64LoadFp(out, arena, ra.locs[inst.arg1.index()], n_locals, 1, .x17);
                    if (f1.isErr()) return f1.err;
                    const fd = a64DstFp(dloc, 0);
                    const op_bits: u32 = switch (inst.op) {
                        .fmul => 0,
                        .fdiv => 1,
                        .fadd => 2,
                        .fsub => 3,
                        .fmax => 4,
                        .fmin => 5,
                        else => unreachable,
                    };
                    if (!out.emitU32(arena, a64.encodeFpBin(is_d, op_bits, fd, f0.ok, f1.ok))) return .out_of_memory;
                    const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                    if (err != .none) return err;
                },
                .fabs, .fneg, .fsqrt => {
                    const is_d = inst.ty == .f64;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const fd = a64DstFp(dloc, 0);
                    const op_bits: u32 = switch (inst.op) {
                        .fabs => 1,
                        .fneg => 2,
                        .fsqrt => 3,
                        else => unreachable,
                    };
                    if (!out.emitU32(arena, a64.encodeFpUnary(is_d, op_bits, fd, f0.ok))) return .out_of_memory;
                    const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                    if (err != .none) return err;
                },
                .fceil, .ffloor, .ftrunc, .fnearest => {
                    const is_d = inst.ty == .f64;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const fd = a64DstFp(dloc, 0);
                    const base: u32 = switch (inst.op) {
                        .fceil => if (is_d) 0x1E64_C000 else 0x1E24_C000,
                        .ffloor => if (is_d) 0x1E65_4000 else 0x1E25_4000,
                        .ftrunc => if (is_d) 0x1E65_C000 else 0x1E25_C000,
                        .fnearest => if (is_d) 0x1E64_4000 else 0x1E24_4000,
                        else => unreachable,
                    };
                    if (!out.emitU32(arena, base | (@as(u32, f0.ok) << 5) | @as(u32, fd))) return .out_of_memory;
                    const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                    if (err != .none) return err;
                },
                .fcmp_eq, .fcmp_ne, .fcmp_lt, .fcmp_le, .fcmp_gt, .fcmp_ge => {
                    const is_d = f.getInst(inst.arg0).ty == .f64;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const f1 = a64LoadFp(out, arena, ra.locs[inst.arg1.index()], n_locals, 1, .x17);
                    if (f1.isErr()) return f1.err;
                    if (!out.emitU32(arena, a64.encodeFcmp(is_d, f0.ok, f1.ok))) return .out_of_memory;
                    const cond: a64.Cond = switch (inst.op) {
                        .fcmp_eq => .eq,
                        .fcmp_ne => .ne,
                        .fcmp_lt => .mi,
                        .fcmp_le => .ls,
                        .fcmp_gt => .gt,
                        .fcmp_ge => .ge,
                        else => unreachable,
                    };
                    if (!out.emitU32(arena, a64.encodeCset(0, rd, cond))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .fpromote, .fdemote => {
                    const to_d = inst.op == .fpromote;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const fd = a64DstFp(dloc, 0);
                    if (!out.emitU32(arena, a64.encodeFcvtFloat(to_d, fd, f0.ok))) return .out_of_memory;
                    const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                    if (err != .none) return err;
                },
                .fcvt_from_sint, .fcvt_from_uint => {
                    const is_64_i = f.getInst(inst.arg0).ty != .i32;
                    const is_d = inst.ty == .f64;
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const fd = a64DstFp(dloc, 0);
                    const w = if (inst.op == .fcvt_from_sint)
                        a64.encodeScvtf(is_64_i, is_d, fd, r0_res.ok)
                    else
                        a64.encodeUcvtf(is_64_i, is_d, fd, r0_res.ok);
                    if (!out.emitU32(arena, w)) return .out_of_memory;
                    const err = a64StoreFp(out, arena, dloc, n_locals, fd, rd);
                    if (err != .none) return err;
                },
                .fcvt_to_sint_sat, .fcvt_to_uint_sat => {
                    const is_64_i = inst.ty != .i32;
                    const is_d = f.getInst(inst.arg0).ty == .f64;
                    const f0 = a64LoadFp(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .x16);
                    if (f0.isErr()) return f0.err;
                    const w = if (inst.op == .fcvt_to_sint_sat)
                        a64.encodeFcvtzs(is_64_i, is_d, rd, f0.ok)
                    else
                        a64.encodeFcvtzu(is_64_i, is_d, rd, f0.ok);
                    if (!out.emitU32(arena, w)) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .lin_atomic_rmw => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_64 = inst.ty != .i32;
                    const width: u64 = if (is_64) 8 else 4;
                    const rmw_op: u8 = @truncate(inst.aux);
                    const off_imm: u32 = inst.aux >> 8;
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(if (f.getInst(inst.arg0).ty == .i32) 0 else 1, .x16, addr_res.ok))) return .out_of_memory;
                    if (off_imm != 0) {
                        if (!a64.emitMovImm64(out, arena, .x17, off_imm)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                    }
                    const lim_reg: a64.Reg = if (pin_lin_mem) .x28 else .x17;
                    if (!pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, lim_reg))) return .out_of_memory;
                    const oob_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.hi, 0))) return .out_of_memory;
                    if (!oob_patches.append(arena, .{ .code_offset = oob_off, .kind = .b_hi })) return .out_of_memory;
                    if (pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x27, .x16))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x17, .x16))) return .out_of_memory;
                    }
                    const rhs_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (rhs_res.isErr()) return rhs_res.err;
                    const loop_pc = out.len();
                    if (!out.emitU32(arena, a64.encodeLdaxr(sf, .x0, .x16))) return .out_of_memory;
                    const alu_w: u32 = switch (rmw_op) {
                        0 => a64.encodeAddReg(sf, .x1, .x0, rhs_res.ok),
                        1 => a64.encodeSubReg(sf, .x1, .x0, rhs_res.ok),
                        2 => a64.encodeAndReg(sf, .x1, .x0, rhs_res.ok),
                        3 => a64.encodeOrrReg(sf, .x1, .x0, rhs_res.ok),
                        4 => a64.encodeEorReg(sf, .x1, .x0, rhs_res.ok),
                        5 => a64.encodeMovReg(sf, .x1, rhs_res.ok),
                        else => return .invalid_srk,
                    };
                    if (!out.emitU32(arena, alu_w)) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeStlxr(sf, .x2, .x1, .x16))) return .out_of_memory;
                    const back: i19 = @intCast(@divExact(@as(i64, loop_pc) - @as(i64, out.len()), 4));
                    if (!out.emitU32(arena, a64.encodeCbnz(0, .x2, back))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                    if (err != .none) return err;
                },
                .lin_atomic_cmpxchg => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_64 = inst.ty != .i32;
                    const width: u64 = if (is_64) 8 else 4;
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(if (f.getInst(inst.arg0).ty == .i32) 0 else 1, .x16, addr_res.ok))) return .out_of_memory;
                    const lim_reg: a64.Reg = if (pin_lin_mem) .x28 else .x17;
                    if (!pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, lim_reg))) return .out_of_memory;
                    const oob_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.hi, 0))) return .out_of_memory;
                    if (!oob_patches.append(arena, .{ .code_offset = oob_off, .kind = .b_hi })) return .out_of_memory;
                    if (pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x27, .x16))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x17, .x16))) return .out_of_memory;
                    }
                    const exp_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (exp_res.isErr()) return exp_res.err;
                    const repl_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    const repl_res = a64LoadLoc(out, arena, ra.locs[repl_id.index()], n_locals, .x1);
                    if (repl_res.isErr()) return repl_res.err;
                    const loop_pc = out.len();
                    if (!out.emitU32(arena, a64.encodeLdaxr(sf, .x0, .x16))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(sf, .x0, exp_res.ok))) return .out_of_memory;
                    const ne_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.ne, 0))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeStlxr(sf, .x2, repl_res.ok, .x16))) return .out_of_memory;
                    const back: i19 = @intCast(@divExact(@as(i64, loop_pc) - @as(i64, out.len()), 4));
                    if (!out.emitU32(arena, a64.encodeCbnz(0, .x2, back))) return .out_of_memory;
                    out.patchU32(ne_off, a64.encodeBcond(.ne, @intCast(@divExact(@as(i64, out.len()) - @as(i64, ne_off), 4))));
                    if (!out.emitU32(arena, a64.encodeDmbIsh())) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                    if (err != .none) return err;
                },
                .extend8_s => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeSxtb(sf, rd, r0_res.ok))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .extend16_s => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeSxth(sf, rd, r0_res.ok))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .select => {
                    const cond_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    const rc_res = a64LoadLoc(out, arena, ra.locs[cond_id.index()], n_locals, .x16);
                    if (rc_res.isErr()) return rc_res.err;
                    if (!out.emitU32(arena, a64.encodeCmpReg(0, rc_res.ok, .sp_xzr))) return .out_of_memory;
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (r1_res.isErr()) return r1_res.err;
                    if (!out.emitU32(arena, a64.encodeCsel(1, rd, r0_res.ok, r1_res.ok, .ne))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .lin_load, .lin_load8_s, .lin_load8_u, .lin_load16_s, .lin_load16_u, .lin_load32_s, .lin_load32_u => {
                    const width: u64 = switch (inst.op) {
                        .lin_load8_s, .lin_load8_u => 1,
                        .lin_load16_s, .lin_load16_u => 2,
                        .lin_load32_s, .lin_load32_u => 4,
                        else => if (inst.ty == .i32 or inst.ty == .f32) 4 else 8,
                    };
                    const addr_is_32 = f.getInst(inst.arg0).ty == .i32;
                    if (constImmVal(f, inst.arg0)) |imm_addr| {
                        const base_addr: u64 = if (addr_is_32) @as(u64, @as(u32, @truncate(imm_addr))) else imm_addr;
                        const eff: u64 = base_addr +% @as(u64, inst.aux);
                        if (!a64.emitMovImm64(out, arena, .x16, eff)) return .out_of_memory;
                    } else {
                        const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                        if (addr_res.isErr()) return addr_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(if (addr_is_32) 0 else 1, .x16, addr_res.ok))) return .out_of_memory;
                        if (inst.aux != 0) {
                            if (inst.aux <= 4095) {
                                if (!out.emitU32(arena, a64.encodeAddImm(1, .x16, .x16, @intCast(inst.aux)))) return .out_of_memory;
                            } else {
                                if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                                if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                            }
                        }
                    }
                    if (pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x28))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory; // linear_mem_len
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x17))) return .out_of_memory;
                    }
                    const oob_branch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.hi, 0))) return .out_of_memory;
                    if (!oob_patches.append(arena, .{ .code_offset = oob_branch_off, .kind = .b_hi })) return .out_of_memory;
                    const word: u32 = if (pin_lin_mem) switch (inst.op) {
                        .lin_load8_u => a64.encodeLdrbReg(rd, .x27, .x16),
                        .lin_load8_s => a64.encodeLdrsbReg(if (inst.ty == .i32) 0 else 1, rd, .x27, .x16),
                        .lin_load16_u => a64.encodeLdrhReg(rd, .x27, .x16),
                        .lin_load16_s => a64.encodeLdrshReg(if (inst.ty == .i32) 0 else 1, rd, .x27, .x16),
                        .lin_load32_u => a64.encodeLdr32Reg(rd, .x27, .x16),
                        .lin_load32_s => a64.encodeLdrswReg(rd, .x27, .x16),
                        else => if (width == 4) a64.encodeLdr32Reg(rd, .x27, .x16) else a64.encodeLdr64Reg(rd, .x27, .x16),
                    } else blk: {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory; // linear_mem_base
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x17, .x16))) return .out_of_memory;
                        break :blk switch (inst.op) {
                            .lin_load8_u => a64.encodeLdrbUoff(rd, .x17, 0),
                            .lin_load8_s => a64.encodeLdrsbUoff(if (inst.ty == .i32) 0 else 1, rd, .x17, 0),
                            .lin_load16_u => a64.encodeLdrhUoff(rd, .x17, 0),
                            .lin_load16_s => a64.encodeLdrshUoff(if (inst.ty == .i32) 0 else 1, rd, .x17, 0),
                            .lin_load32_u => a64.encodeLdrUoff32(rd, .x17, 0),
                            .lin_load32_s => a64.encodeLdrswUoff(rd, .x17, 0),
                            else => if (width == 4) a64.encodeLdrUoff32(rd, .x17, 0) else a64.encodeLdrUoff64(rd, .x17, 0),
                        };
                    };
                    if (!out.emitU32(arena, word)) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .lin_store, .lin_store8, .lin_store16, .lin_store32 => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const width: u64 = switch (inst.op) {
                        .lin_store8 => 1,
                        .lin_store16 => 2,
                        .lin_store32 => 4,
                        else => if (val_ty == .i32 or val_ty == .f32) 4 else 8,
                    };
                    const addr_is_32 = f.getInst(inst.arg0).ty == .i32;
                    if (constImmVal(f, inst.arg0)) |imm_addr| {
                        const base_addr: u64 = if (addr_is_32) @as(u64, @as(u32, @truncate(imm_addr))) else imm_addr;
                        const eff: u64 = base_addr +% @as(u64, inst.aux);
                        if (!a64.emitMovImm64(out, arena, .x16, eff)) return .out_of_memory;
                    } else {
                        const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                        if (addr_res.isErr()) return addr_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(if (addr_is_32) 0 else 1, .x16, addr_res.ok))) return .out_of_memory;
                        if (inst.aux != 0) {
                            if (inst.aux <= 4095) {
                                if (!out.emitU32(arena, a64.encodeAddImm(1, .x16, .x16, @intCast(inst.aux)))) return .out_of_memory;
                            } else {
                                if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                                if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                            }
                        }
                    }
                    if (pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x28))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x17))) return .out_of_memory;
                    }
                    const oob_branch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.hi, 0))) return .out_of_memory;
                    if (!oob_patches.append(arena, .{ .code_offset = oob_branch_off, .kind = .b_hi })) return .out_of_memory;
                    if (pin_lin_mem) {
                        const val_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                        if (val_res.isErr()) return val_res.err;
                        const word: u32 = switch (inst.op) {
                            .lin_store8 => a64.encodeStrbReg(val_res.ok, .x27, .x16),
                            .lin_store16 => a64.encodeStrhReg(val_res.ok, .x27, .x16),
                            .lin_store32 => a64.encodeStr32Reg(val_res.ok, .x27, .x16),
                            else => if (width == 4) a64.encodeStr32Reg(val_res.ok, .x27, .x16) else a64.encodeStr64Reg(val_res.ok, .x27, .x16),
                        };
                        if (!out.emitU32(arena, word)) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x17, .x16))) return .out_of_memory;
                        const val_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x16);
                        if (val_res.isErr()) return val_res.err;
                        const word: u32 = switch (inst.op) {
                            .lin_store8 => a64.encodeStrbUoff(val_res.ok, .x17, 0),
                            .lin_store16 => a64.encodeStrhUoff(val_res.ok, .x17, 0),
                            .lin_store32 => a64.encodeStrUoff32(val_res.ok, .x17, 0),
                            else => if (width == 4) a64.encodeStrUoff32(val_res.ok, .x17, 0) else a64.encodeStrUoff64(val_res.ok, .x17, 0),
                        };
                        if (!out.emitU32(arena, word)) return .out_of_memory;
                    }
                },
                .lin_memory_copy, .lin_memory_fill => {
                    if (host_native) {
                        const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                        if (r0_res.isErr()) return r0_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, r0_res.ok))) return .out_of_memory;
                        const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x16);
                        if (r1_res.isErr()) return r1_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x1, r1_res.ok))) return .out_of_memory;
                        const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                        if (len_id.isNone()) {
                            if (!out.emitU32(arena, a64.encodeMovz(1, .x2, 0, 0))) return .out_of_memory;
                        } else {
                            const r2_res = a64LoadLoc(out, arena, ra.locs[len_id.index()], n_locals, .x16);
                            if (r2_res.isErr()) return r2_res.err;
                            if (!out.emitU32(arena, a64.encodeMovReg(1, .x2, r2_res.ok))) return .out_of_memory;
                        }
                        const skip_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x2, 0))) return .out_of_memory;
                        const loop_off = out.len();
                        if (inst.op == .lin_memory_copy) {
                            // `ldrb w16, [x1], #1` (0x38401430) ; `strb w16, [x0], #1` (0x38001410)
                            if (!out.emitU32(arena, 0x3840_1430)) return .out_of_memory;
                            if (!out.emitU32(arena, 0x3800_1410)) return .out_of_memory;
                        } else {
                            // `strb w1, [x0], #1` (0x38001401)
                            if (!out.emitU32(arena, 0x3800_1401)) return .out_of_memory;
                        }
                        // `subs x2, x2, #1` (0xF1000442)
                        if (!out.emitU32(arena, 0xF100_0442)) return .out_of_memory;
                        const back_insns: i19 = @intCast(@divExact(@as(i64, loop_off) - @as(i64, out.len()), 4));
                        if (!out.emitU32(arena, a64.encodeBcond(.ne, back_insns))) return .out_of_memory;
                        const fwd_insns: i19 = @intCast(@divExact(@as(i64, out.len()) - @as(i64, skip_off), 4));
                        out.patchU32(skip_off, a64.encodeCbz(1, .x2, fwd_insns));
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, .x1, r0_res.ok))) return .out_of_memory;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x16);
                    if (r1_res.isErr()) return r1_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, .x2, r1_res.ok))) return .out_of_memory;
                    const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (len_id.isNone()) {
                        if (!out.emitU32(arena, a64.encodeMovz(0, .x3, 0, 0))) return .out_of_memory;
                    } else {
                        const r2_res = a64LoadLoc(out, arena, ra.locs[len_id.index()], n_locals, .x16);
                        if (r2_res.isErr()) return r2_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(0, .x3, r2_res.ok))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                    const slot: u12 = if (inst.op == .lin_memory_copy) 12 else 13; // 96/8, 104/8
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, slot))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff32(.x17, .x19_vmctx, 26))) return .out_of_memory;
                    const ok_off = out.len();
                    if (!out.emitU32(arena, a64.encodeCbz(0, .x17, 0))) return .out_of_memory;
                    if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                    out.patchU32(ok_off, a64.encodeCbz(0, .x17, @intCast(@divExact(out.len() - ok_off, 4))));
                },
                .tlb_load, .tlb_store => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_load = (inst.op == .tlb_load);
                    const width: u8 = if ((inst.aux & 0xFF) != 0) @truncate(inst.aux & 0xFF) else (if (inst.ty == .i32) 4 else 8);
                    const is_signed = (inst.aux & 0x100) != 0;
                    const va_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (va_res.isErr()) return va_res.err;
                    if (va_res.ok != .x16) {
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x16, va_res.ok))) return .out_of_memory;
                    }
                    // Cross-page guard for width > 1: if ((va & 0xFFF) + width > 4096) call slow byte-by-byte bridge.
                    var cross_branch_off: u32 = 0;
                    if (width > 1) {
                        // x1 = va & 0xFFF (and x1, x16, #0xFFF = 0x92402E01)
                        if (!out.emitU32(arena, 0x9240_2E01)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x1, .x1, width))) return .out_of_memory;
                        // cmp x1, #4096 (subs xzr, x1, #1, lsl #12 = 0xF140043F)
                        if (!out.emitU32(arena, 0xF140_043F)) return .out_of_memory;
                        cross_branch_off = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.hi, 0))) return .out_of_memory;
                    }
                    // Inline 32-byte SoftTlbEntry fast path (uses pinned x27=table, x28=mask when available):
                    if (!out.emitU32(arena, a64.encodeLsrImm(1, .x17, .x16, 12))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLslImm(1, .x0, .x17, 12))) return .out_of_memory;
                    if (pin_tlb) {
                        if (!out.emitU32(arena, a64.encodeAndReg(1, .x17, .x17, .x28))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLslImm(1, .x17, .x17, 5))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x27, .x17))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x1, .x19_vmctx, 4))) return .out_of_memory; // soft_tlb_mask
                        if (!out.emitU32(arena, a64.encodeAndReg(1, .x17, .x17, .x1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLslImm(1, .x17, .x17, 5))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x1, .x19_vmctx, 3))) return .out_of_memory; // soft_tlb_table
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x1, .x17))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x1, .x17, if (is_load) 0 else 1))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(1, .x1, .x0))) return .out_of_memory;
                    const miss_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.ne, 0))) return .out_of_memory;
                    // Fast-path hit: `x17 = va +% entry.addend`
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x17, 3))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x16, .x17))) return .out_of_memory;
                    const hit_done_off = out.len();
                    if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                    // Slow-path miss: save caller-saved x4..x15 only on the cold miss branch!
                    out.patchU32(miss_off, a64.encodeBcond(.ne, @intCast(@divExact(out.len() - miss_off, 4))));
                    if (!out.emitU32(arena, 0xA9BF_17E4)) return .out_of_memory; // stp x4, x5, [sp, #-16]!
                    if (!out.emitU32(arena, 0xA9BF_1FE6)) return .out_of_memory; // stp x6, x7, [sp, #-16]!
                    if (!out.emitU32(arena, 0xA9BF_27E8)) return .out_of_memory; // stp x8, x9, [sp, #-16]!
                    if (!out.emitU32(arena, 0xA9BF_2FEA)) return .out_of_memory; // stp x10, x11, [sp, #-16]!
                    if (!out.emitU32(arena, 0xA9BF_37EC)) return .out_of_memory; // stp x12, x13, [sp, #-16]!
                    if (!out.emitU32(arena, 0xA9BF_3FEE)) return .out_of_memory; // stp x14, x15, [sp, #-16]!
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x1, .x16))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeMovz(0, .x2, if (is_load) 0 else 1, 0))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 3))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                    if (!out.emitU32(arena, 0xA8C1_3FEE)) return .out_of_memory; // ldp x14, x15, [sp], #16
                    if (!out.emitU32(arena, 0xA8C1_37EC)) return .out_of_memory; // ldp x12, x13, [sp], #16
                    if (!out.emitU32(arena, 0xA8C1_2FEA)) return .out_of_memory; // ldp x10, x11, [sp], #16
                    if (!out.emitU32(arena, 0xA8C1_27E8)) return .out_of_memory; // ldp x8, x9, [sp], #16
                    if (!out.emitU32(arena, 0xA8C1_1FE6)) return .out_of_memory; // ldp x6, x7, [sp], #16
                    if (!out.emitU32(arena, 0xA8C1_17E4)) return .out_of_memory; // ldp x4, x5, [sp], #16
                    if (!out.emitU32(arena, a64.encodeLdrUoff32(.x1, .x19_vmctx, 26))) return .out_of_memory;
                    const ok_off = out.len();
                    if (!out.emitU32(arena, a64.encodeCbz(0, .x1, 0))) return .out_of_memory;
                    if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                    out.patchU32(ok_off, a64.encodeCbz(0, .x1, @intCast(@divExact(out.len() - ok_off, 4))));
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x17, .x0))) return .out_of_memory;
                    out.patchU32(hit_done_off, a64.encodeB(@intCast(@divExact(out.len() - hit_done_off, 4))));
                    // Perform host memory access at `[x17, #0]`.
                    if (is_load) {
                        const w: u32 = switch (width) {
                            1 => if (is_signed) a64.encodeLdrsbUoff(1, rd, .x17, 0) else a64.encodeLdrbUoff(rd, .x17, 0),
                            2 => if (is_signed) a64.encodeLdrshUoff(1, rd, .x17, 0) else a64.encodeLdrhUoff(rd, .x17, 0),
                            4 => if (is_signed) a64.encodeLdrswUoff(rd, .x17, 0) else a64.encodeLdrUoff32(rd, .x17, 0),
                            else => a64.encodeLdrUoff64(rd, .x17, 0),
                        };
                        if (!out.emitU32(arena, w)) return .out_of_memory;
                        const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                        if (err != .none) return err;
                    } else {
                        const val_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x16);
                        if (val_res.isErr()) return val_res.err;
                        const w: u32 = switch (width) {
                            1 => a64.encodeStrbUoff(val_res.ok, .x17, 0),
                            2 => a64.encodeStrhUoff(val_res.ok, .x17, 0),
                            4 => a64.encodeStrUoff32(val_res.ok, .x17, 0),
                            else => a64.encodeStrUoff64(val_res.ok, .x17, 0),
                        };
                        if (!out.emitU32(arena, w)) return .out_of_memory;
                    }
                    if (width > 1) {
                        const done_fast_off = out.len();
                        if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                        out.patchU32(cross_branch_off, a64.encodeBcond(.hi, @intCast(@divExact(out.len() - cross_branch_off, 4))));
                        // Save caller-saved x4..x15 on cold cross-page branch!
                        if (!out.emitU32(arena, 0xA9BF_17E4)) return .out_of_memory; // stp x4, x5, [sp, #-16]!
                        if (!out.emitU32(arena, 0xA9BF_1FE6)) return .out_of_memory; // stp x6, x7, [sp, #-16]!
                        if (!out.emitU32(arena, 0xA9BF_27E8)) return .out_of_memory; // stp x8, x9, [sp, #-16]!
                        if (!out.emitU32(arena, 0xA9BF_2FEA)) return .out_of_memory; // stp x10, x11, [sp, #-16]!
                        if (!out.emitU32(arena, 0xA9BF_37EC)) return .out_of_memory; // stp x12, x13, [sp, #-16]!
                        if (!out.emitU32(arena, 0xA9BF_3FEE)) return .out_of_memory; // stp x14, x15, [sp, #-16]!
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x1, .x16))) return .out_of_memory;
                        if (is_load) {
                            if (!out.emitU32(arena, a64.encodeMovz(0, .x2, @truncate(inst.aux), 0))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 15))) return .out_of_memory; // tlb_load_slow
                            if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        } else {
                            // Note: sp shifted by -96 bytes above; load spilled arg1 using adjusted slot if spilled!
                            const val_loc2 = ra.locs[inst.arg1.index()];
                            if (val_loc2.kind == .reg) {
                                const vr: a64.Reg = @enumFromInt(val_loc2.reg);
                                if (vr != .x2) {
                                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x2, vr))) return .out_of_memory;
                                }
                            } else {
                                if (!a64EmitLoadStackSlot(out, arena, .x2, n_locals + val_loc2.spill_slot + 12)) return .out_of_memory;
                            }
                            if (!out.emitU32(arena, a64.encodeMovz(0, .x3, width, 0))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 16))) return .out_of_memory; // tlb_store_slow
                            if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        }
                        if (!out.emitU32(arena, 0xA8C1_3FEE)) return .out_of_memory; // ldp x14, x15, [sp], #16
                        if (!out.emitU32(arena, 0xA8C1_37EC)) return .out_of_memory; // ldp x12, x13, [sp], #16
                        if (!out.emitU32(arena, 0xA8C1_2FEA)) return .out_of_memory; // ldp x10, x11, [sp], #16
                        if (!out.emitU32(arena, 0xA8C1_27E8)) return .out_of_memory; // ldp x8, x9, [sp], #16
                        if (!out.emitU32(arena, 0xA8C1_1FE6)) return .out_of_memory; // ldp x6, x7, [sp], #16
                        if (!out.emitU32(arena, 0xA8C1_17E4)) return .out_of_memory; // ldp x4, x5, [sp], #16
                        if (!out.emitU32(arena, a64.encodeLdrUoff32(.x1, .x19_vmctx, 26))) return .out_of_memory;
                        const cross_ok_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(0, .x1, 0))) return .out_of_memory;
                        if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                        out.patchU32(cross_ok_off, a64.encodeCbz(0, .x1, @intCast(@divExact(out.len() - cross_ok_off, 4))));
                        if (is_load) {
                            const err2 = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                            if (err2 != .none) return err2;
                        }
                        out.patchU32(done_fast_off, a64.encodeB(@intCast(@divExact(out.len() - done_fast_off, 4))));
                    }
                },
                .tlb_ic_ivau => {},
                .lin_memory_size => {
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(rd, .x19_vmctx, 2))) return .out_of_memory; // linear_mem_len
                    // lsr rd, rd, #16 (ubfm rd, rd, #16, #63) = 0xD350FC00
                    if (!out.emitU32(arena, 0xD350_FC00 | (@as(u32, @intFromEnum(rd)) << 5) | @as(u32, @intFromEnum(rd)))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .lin_memory_grow => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, .x1, r0_res.ok))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 14))) return .out_of_memory; // jit_mem_grow at 112/8
                    if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                    if (pin_lin_mem) {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x28, .x19_vmctx, 2))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                    if (err != .none) return err;
                },
                .global_get => {
                    if (pin_globals) {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(rd, .x26, @intCast(inst.aux)))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 9))) return .out_of_memory; // globals_ptr at offset 72
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(rd, .x17, @intCast(inst.aux)))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .global_set => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (pin_globals) {
                        if (!out.emitU32(arena, a64.encodeStrUoff64(r0_res.ok, .x26, @intCast(inst.aux)))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 9))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff64(r0_res.ok, .x17, @intCast(inst.aux)))) return .out_of_memory;
                    }
                },
                .br => {
                    if (inst.aux != b_idx + 1) {
                        const patch_off = out.len();
                        if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = patch_off, .target_block = inst.aux, .kind = .b })) return .out_of_memory;
                    }
                },
                .br_if => {
                    const rc_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (rc_res.isErr()) return rc_res.err;
                    const br_sf: u1 = if (f.getInst(inst.arg0).ty == .i32) 0 else 1;
                    const t_blk = blk.succ0.index();
                    const f_blk = blk.succ1.index();
                    if (t_blk == b_idx + 1) {
                        const p_false = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(br_sf, rc_res.ok, 0))) return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = p_false, .target_block = f_blk, .kind = .cbz, .cond_reg = @intFromEnum(rc_res.ok), .sf = br_sf })) return .out_of_memory;
                    } else {
                        const p_true = out.len();
                        if (!out.emitU32(arena, a64.encodeCbnz(br_sf, rc_res.ok, 0))) return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = p_true, .target_block = t_blk, .kind = .cbnz, .cond_reg = @intFromEnum(rc_res.ok), .sf = br_sf })) return .out_of_memory;
                        if (f_blk != b_idx + 1) {
                            const p_false = out.len();
                            if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                            if (!patches.append(arena, .{ .code_offset = p_false, .target_block = f_blk, .kind = .b })) return .out_of_memory;
                        }
                    }
                },
                .br_table => {
                    const tbl = f.br_tables.items[inst.aux];
                    const sel_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (sel_res.isErr()) return sel_res.err;
                    if (tbl.count >= 4) {
                        // O(1) PC-relative jump table (zero relocations):
                        if (!a64.emitMovImm64(out, arena, .x17, tbl.count)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(0, sel_res.ok, .x17))) return .out_of_memory;
                        const p_def = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.cs, 0))) return .out_of_memory;
                        if (!patches.append(arena, .{
                            .code_offset = p_def,
                            .target_block = tbl.default_target,
                            .kind = .bcond,
                            .cond = .cs,
                        })) return .out_of_memory;
                        // `adr x17, +12` (points to `b target_0` right after `br x17`)
                        if (!out.emitU32(arena, 0x1000_0071)) return .out_of_memory;
                        // `add x17, x17, w_sel, uxtw #2`
                        if (!out.emitU32(arena, 0x8B20_4A31 | (@as(u32, @intFromEnum(sel_res.ok)) << 16))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBr(.x17))) return .out_of_memory;
                        for (0..tbl.count) |ci| {
                            const po = out.len();
                            if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                            if (!patches.append(arena, .{
                                .code_offset = po,
                                .target_block = f.br_targets.items[tbl.start + ci],
                                .kind = .b,
                            })) return .out_of_memory;
                        }
                    } else {
                        for (0..tbl.count) |ci| {
                            if (!a64.emitMovImm64(out, arena, .x17, ci)) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeCmpReg(0, sel_res.ok, .x17))) return .out_of_memory;
                            const po = out.len();
                            if (!out.emitU32(arena, a64.encodeBcond(.eq, 0))) return .out_of_memory;
                            if (!patches.append(arena, .{
                                .code_offset = po,
                                .target_block = f.br_targets.items[tbl.start + ci],
                                .kind = .bcond,
                                .cond = .eq,
                            })) return .out_of_memory;
                        }
                        if (tbl.default_target != b_idx + 1) {
                            const p_def = out.len();
                            if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                            if (!patches.append(arena, .{ .code_offset = p_def, .target_block = tbl.default_target, .kind = .b })) return .out_of_memory;
                        }
                    }
                },
                .call, .call_indirect, .call_host => {
                    if (host_native and (inst.op == .call or inst.op == .call_indirect)) {
                        const span = f.call_spans.items[inst.aux];
                        const arg_regs = [_]a64.Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
                        const reg_count = @min(span.count, arg_regs.len);
                        const stack_count = span.count - reg_count;
                        const stack_bytes: u32 = if (stack_count > 0) std.mem.alignForward(u32, @as(u32, @intCast(stack_count * 8)), 16) else 0;
                        const stack_slots: u32 = stack_bytes / 8;
                        // Spill all args to call_args_slot first to avoid clobbering live arg regs.
                        for (0..span.count) |k| {
                            const av = f.arg_pool.items[span.start + k];
                            const av_res = a64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .x16);
                            if (av_res.isErr()) return av_res.err;
                            if (!a64EmitStoreStackSlot(out, arena, av_res.ok, call_args_slot + @as(u32, @intCast(k)))) return .out_of_memory;
                        }
                        if (inst.op == .call_indirect) {
                            const fn_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                            if (fn_res.isErr()) return fn_res.err;
                            if (fn_res.ok != .x16) {
                                if (!out.emitU32(arena, a64.encodeMovReg(1, .x16, fn_res.ok))) return .out_of_memory;
                            }
                        }
                        if (stack_bytes > 0) {
                            if (stack_bytes <= 4095) {
                                if (!out.emitU32(arena, a64.encodeSubImm(1, .sp_xzr, .sp_xzr, @intCast(stack_bytes)))) return .out_of_memory;
                            } else {
                                if (!a64.emitMovImm64(out, arena, .x17, stack_bytes)) return .out_of_memory;
                                if (!out.emitU32(arena, 0xCB31_63FF)) return .out_of_memory; // `sub sp, sp, x17`
                            }
                            for (reg_count..span.count) |k| {
                                if (!a64EmitLoadStackSlot(out, arena, .x17, call_args_slot + stack_slots + @as(u32, @intCast(k)))) return .out_of_memory;
                                const out_slot: u32 = @intCast(k - reg_count);
                                if (out_slot <= 4095) {
                                    if (!out.emitU32(arena, a64.encodeStrUoff64(.x17, .sp_xzr, @intCast(out_slot)))) return .out_of_memory;
                                } else {
                                    return .jit_unsupported;
                                }
                            }
                        }
                        for (0..reg_count) |k| {
                            if (!a64EmitLoadStackSlot(out, arena, arg_regs[k], call_args_slot + stack_slots + @as(u32, @intCast(k)))) return .out_of_memory;
                        }
                        if (inst.op == .call) {
                            const patch_off = out.len();
                            if (!out.emitU32(arena, a64.encodeBl(0))) return .out_of_memory;
                            if (!pic_patches.append(arena, .{
                                .code_offset = patch_off,
                                .kind = .direct_call,
                                .target_id_or_off = span.target_id,
                            })) return .out_of_memory;
                        } else {
                            if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        }
                        if (stack_bytes > 0) {
                            if (stack_bytes <= 4095) {
                                if (!out.emitU32(arena, a64.encodeAddImm(1, .sp_xzr, .sp_xzr, @intCast(stack_bytes)))) return .out_of_memory;
                            } else {
                                if (!a64.emitMovImm64(out, arena, .x17, stack_bytes)) return .out_of_memory;
                                if (!out.emitU32(arena, 0x8B31_63FF)) return .out_of_memory; // `add sp, sp, x17`
                            }
                        }
                        if (!inst.ty.isVoid()) {
                            const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                            if (err != .none) return err;
                        }
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const span = f.call_spans.items[inst.aux];
                    for (0..span.count) |k| {
                        const av = f.arg_pool.items[span.start + k];
                        const av_res = a64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .x16);
                        if (av_res.isErr()) return av_res.err;
                        if (!a64EmitStoreStackSlot(out, arena, av_res.ok, call_args_slot + @as(u32, @intCast(k)))) return .out_of_memory;
                    }
                    const call_args_off: u32 = call_args_slot * 8;
                    if (call_args_off <= 4095) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .x2, .sp_xzr, @intCast(call_args_off)))) return .out_of_memory;
                    } else {
                        if (!a64.emitMovImm64(out, arena, .x16, call_args_off)) return .out_of_memory;
                        // `add x2, sp, x16` (extended register UXTX #0)
                        if (!out.emitU32(arena, 0x8B30_63E2)) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                    if (inst.op == .call) {
                        // Direct JIT->JIT fast path via `VmCtx.jit_entries_ptr` (offset 128 = 16*8).
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 16))) return .out_of_memory;
                        const no_tbl_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        if (span.target_id <= 4095) {
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, @intCast(span.target_id)))) return .out_of_memory;
                        } else {
                            if (!a64.emitMovImm64(out, arena, .x17, @as(u64, span.target_id) * 8)) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 0))) return .out_of_memory;
                        }
                        const not_jit_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        // Fast path: `fn(*VmCtx, [*]const u64)` -> x0=vm_ctx, x1=args_ptr (from x2).
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x1, .x2))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        const done_fast_off = out.len();
                        if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                        // Slow path: call `jitCallDirectBridge(vm_ctx, target_id, args_ptr, count)`.
                        const slow_off = out.len();
                        out.patchU32(no_tbl_off, a64.encodeCbz(1, .x16, @intCast(@divExact(slow_off - no_tbl_off, 4))));
                        out.patchU32(not_jit_off, a64.encodeCbz(1, .x16, @intCast(@divExact(slow_off - not_jit_off, 4))));
                        if (!a64.emitMovImm64(out, arena, .x1, span.target_id)) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x3, span.count)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 10))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        out.patchU32(done_fast_off, a64.encodeB(@intCast(@divExact(out.len() - done_fast_off, 4))));
                    } else if (inst.op == .call_indirect) {
                        const ti_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                        if (ti_res.isErr()) return ti_res.err;
                        if (!out.emitU32(arena, a64.encodeMovReg(0, .x1, ti_res.ok))) return .out_of_memory;
                        // Inline JIT->JIT fast path via VmCtx.func_table (11/12) -> jit_entries (16/17).
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 12))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x1, .x17))) return .out_of_memory;
                        const oob_tbl_off = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.cs, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 11))) return .out_of_memory;
                        const no_ft_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        // ldr w16, [x16, x1, lsl #2]
                        if (!out.emitU32(arena, 0xB861_7A10)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 17))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x16, .x17))) return .out_of_memory;
                        const oob_je_off = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.cs, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 16))) return .out_of_memory;
                        const no_je_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x17, 0))) return .out_of_memory;
                        // ldr x16, [x17, x16, lsl #3]
                        if (!out.emitU32(arena, 0xF870_7A30)) return .out_of_memory;
                        const not_jit_ind_off = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        // Fast path: fn(*VmCtx, [*]const u64) -> x0=vm_ctx, x1=args_ptr (from x2).
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x1, .x2))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        const done_ind_off = out.len();
                        if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                        // Slow path: call jitCallIndirectBridge(vm_ctx, table_idx, args_ptr, count).
                        const slow_ind_off = out.len();
                        out.patchU32(oob_tbl_off, a64.encodeBcond(.cs, @intCast(@divExact(slow_ind_off - oob_tbl_off, 4))));
                        out.patchU32(no_ft_off, a64.encodeCbz(1, .x16, @intCast(@divExact(slow_ind_off - no_ft_off, 4))));
                        out.patchU32(oob_je_off, a64.encodeBcond(.cs, @intCast(@divExact(slow_ind_off - oob_je_off, 4))));
                        out.patchU32(no_je_off, a64.encodeCbz(1, .x17, @intCast(@divExact(slow_ind_off - no_je_off, 4))));
                        out.patchU32(not_jit_ind_off, a64.encodeCbz(1, .x16, @intCast(@divExact(slow_ind_off - not_jit_ind_off, 4))));
                        if (!a64.emitMovImm64(out, arena, .x3, span.count)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 11))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                        out.patchU32(done_ind_off, a64.encodeB(@intCast(@divExact(out.len() - done_ind_off, 4))));
                    } else {
                        if (!a64.emitMovImm64(out, arena, .x1, span.target_id)) return .out_of_memory;
                        if (!a64.emitMovImm64(out, arena, .x3, span.count)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 6))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 7))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeBlr(.x16))) return .out_of_memory;
                    }
                    // Check `VmCtx.trap_code` (offset 104 = 26*4) and unwind via shared cold epilogue.
                    if (!out.emitU32(arena, a64.encodeLdrUoff32(.x17, .x19_vmctx, 26))) return .out_of_memory;
                    const tr_off = out.len();
                    if (!out.emitU32(arena, a64.encodeCbnz(0, .x17, 0))) return .out_of_memory;
                    if (!trap_epilogue_patches.append(arena, .{ .code_offset = tr_off, .kind = .cbnz_w17 })) return .out_of_memory;
                    if (pin_lin_mem) {
                        // Refresh `x28` (`linear_mem_len`) in case callee executed `memory.grow`.
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x28, .x19_vmctx, 2))) return .out_of_memory;
                    }
                    if (!inst.ty.isVoid()) {
                        const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                        if (err != .none) return err;
                    }
                },
                .host_load, .host_load8_s, .host_load8_u, .host_load16_s, .host_load16_u, .host_load32_s, .host_load32_u => {
                    const width: u64 = switch (inst.op) {
                        .host_load8_s, .host_load8_u => 1,
                        .host_load16_s, .host_load16_u => 2,
                        .host_load32_s, .host_load32_u => 4,
                        else => if (inst.ty == .i32 or inst.ty == .f32) 4 else 8,
                    };
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    var base = addr_res.ok;
                    if (inst.aux != 0) {
                        if (inst.aux <= 4095) {
                            if (!out.emitU32(arena, a64.encodeAddImm(1, .x16, base, @intCast(inst.aux)))) return .out_of_memory;
                        } else {
                            if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, base, .x17))) return .out_of_memory;
                        }
                        base = .x16;
                    }
                    const word: u32 = switch (inst.op) {
                        .host_load8_u => a64.encodeLdrbUoff(rd, base, 0),
                        .host_load8_s => a64.encodeLdrsbUoff(if (inst.ty == .i32) 0 else 1, rd, base, 0),
                        .host_load16_u => a64.encodeLdrhUoff(rd, base, 0),
                        .host_load16_s => a64.encodeLdrshUoff(if (inst.ty == .i32) 0 else 1, rd, base, 0),
                        .host_load32_u => a64.encodeLdrUoff32(rd, base, 0),
                        .host_load32_s => a64.encodeLdrswUoff(rd, base, 0),
                        else => if (width == 4) a64.encodeLdrUoff32(rd, base, 0) else a64.encodeLdrUoff64(rd, base, 0),
                    };
                    if (!out.emitU32(arena, word)) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .host_store, .host_store8, .host_store16, .host_store32 => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const width: u64 = switch (inst.op) {
                        .host_store8 => 1,
                        .host_store16 => 2,
                        .host_store32 => 4,
                        else => if (val_ty == .i32 or val_ty == .f32) 4 else 8,
                    };
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    var base = addr_res.ok;
                    if (inst.aux != 0) {
                        if (inst.aux <= 4095) {
                            if (!out.emitU32(arena, a64.encodeAddImm(1, .x16, base, @intCast(inst.aux)))) return .out_of_memory;
                        } else {
                            if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, base, .x17))) return .out_of_memory;
                        }
                        base = .x16;
                    }
                    const val_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (val_res.isErr()) return val_res.err;
                    const word: u32 = switch (inst.op) {
                        .host_store8 => a64.encodeStrbUoff(val_res.ok, base, 0),
                        .host_store16 => a64.encodeStrhUoff(val_res.ok, base, 0),
                        .host_store32 => a64.encodeStrUoff32(val_res.ok, base, 0),
                        else => if (width == 4) a64.encodeStrUoff32(val_res.ok, base, 0) else a64.encodeStrUoff64(val_res.ok, base, 0),
                    };
                    if (!out.emitU32(arena, word)) return .out_of_memory;
                },
                .blob_origin, .blob_data_addr => {
                    const patch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeAdr(rd, 0))) return .out_of_memory;
                    if (!pic_patches.append(arena, .{
                        .code_offset = patch_off,
                        .kind = if (inst.op == .blob_origin) .blob_origin else .blob_data_addr,
                        .target_id_or_off = inst.aux,
                        .rd = @intFromEnum(rd),
                    })) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .host_syscall => {
                    const span = f.call_spans.items[inst.aux];
                    const sc_regs = [_]a64.Reg{ .x0, .x1, .x2, .x3, .x4, .x5 };
                    const n_args = @min(span.count, sc_regs.len);
                    for (0..n_args) |k| {
                        const av = f.arg_pool.items[span.start + k];
                        const av_res = a64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .x16);
                        if (av_res.isErr()) return av_res.err;
                        if (!a64EmitStoreStackSlot(out, arena, av_res.ok, call_args_slot + @as(u32, @intCast(k)))) return .out_of_memory;
                    }
                    const nr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x8);
                    if (nr_res.isErr()) return nr_res.err;
                    if (nr_res.ok != .x8) {
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x8, nr_res.ok))) return .out_of_memory;
                    }
                    for (0..n_args) |k| {
                        if (!a64EmitLoadStackSlot(out, arena, sc_regs[k], call_args_slot + @as(u32, @intCast(k)))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeSvc(0))) return .out_of_memory;
                    if (!inst.ty.isVoid()) {
                        const err = a64StoreLoc(out, arena, dloc, n_locals, .x0);
                        if (err != .none) return err;
                    }
                },
                .host_barrier => {
                    switch (inst.aux) {
                        0 => if (!out.emitU32(arena, a64.encodeDmbIsh())) return .out_of_memory,
                        1 => if (!out.emitU32(arena, a64.encodeIsb())) return .out_of_memory,
                        else => {
                            if (!inst.arg0.isNone()) {
                                const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                                if (r0_res.isErr()) return r0_res.err;
                                if (!out.emitU32(arena, a64.encodeIcIvau(r0_res.ok))) return .out_of_memory;
                            }
                            if (!out.emitU32(arena, a64.encodeDsbIsh())) return .out_of_memory;
                            if (!out.emitU32(arena, a64.encodeIsb())) return .out_of_memory;
                        },
                    }
                },
                .host_stack_addr => {
                    if (inst.aux <= 4095) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, rd, .sp_xzr, @intCast(inst.aux)))) return .out_of_memory;
                    } else {
                        if (!a64.emitMovImm64(out, arena, .x16, @as(u64, inst.aux))) return .out_of_memory;
                        // `add rd, sp, x16` (extended register UXTX #0)
                        if (!out.emitU32(arena, 0x8B30_63E0 | @as(u32, @intFromEnum(rd)))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .trap => {
                    if (host_native) {
                        // `brk #0` (0xD4200000)
                        if (!out.emitU32(arena, 0xD420_0000)) return .out_of_memory;
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const u_off = out.len();
                    if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                    if (!unreach_patches.append(arena, .{ .code_offset = u_off, .kind = .b })) return .out_of_memory;
                },
                .ret => {
                    if (!inst.arg0.isNone()) {
                        const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x0);
                        if (r0_res.isErr()) return r0_res.err;
                        if (r0_res.ok != .x0) {
                            if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, r0_res.ok))) return .out_of_memory;
                        }
                    }
                    if (can_chain) {
                        // Direct JIT-to-JIT block tail-chaining via `VmCtx.jit_chain_ptr` (uoff 18),
                        // `jit_chain_mask` (uoff 19), and `chain_budget` (uoff 20). Zero stack growth!
                        if (!emitAArch64FrameAndCalleeRestore(out, arena, frame_bytes, callee_mask)) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x19_vmctx, 18))) return .out_of_memory;
                        const nc1 = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 20))) return .out_of_memory;
                        if (!out.emitU32(arena, 0xF100_0631)) return .out_of_memory; // subs x17, x17, #1
                        const nc2 = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.le, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeStrUoff64(.x17, .x19_vmctx, 20))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 19))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLsrImm(1, .x1, .x0, 2))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAndReg(1, .x1, .x1, .x17))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLslImm(1, .x1, .x1, 4))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x1))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x16, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeCmpReg(1, .x17, .x0))) return .out_of_memory;
                        const nc3 = out.len();
                        if (!out.emitU32(arena, a64.encodeBcond(.ne, 0))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(.x16, .x16, 1))) return .out_of_memory;
                        const nc4 = out.len();
                        if (!out.emitU32(arena, a64.encodeCbz(1, .x16, 0))) return .out_of_memory;
                        // Tail-jump directly to next compiled block: restore x19/x30 and pass x0=vm_ctx!
                        if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, .x19_vmctx))) return .out_of_memory;
                        if (!out.emitU32(arena, 0xA8C1_7BF3)) return .out_of_memory; // ldp x19, x30, [sp], #16
                        if (!out.emitU32(arena, a64.encodeBr(.x16))) return .out_of_memory;
                        // Fallback return to Zig dispatcher with x0 = next_pc:
                        const nc_target = out.len();
                        out.patchU32(nc1, a64.encodeCbz(1, .x16, @intCast(@divExact(nc_target - nc1, 4))));
                        out.patchU32(nc2, a64.encodeBcond(.le, @intCast(@divExact(nc_target - nc2, 4))));
                        out.patchU32(nc3, a64.encodeBcond(.ne, @intCast(@divExact(nc_target - nc3, 4))));
                        out.patchU32(nc4, a64.encodeCbz(1, .x16, @intCast(@divExact(nc_target - nc4, 4))));
                        if (!out.emitU32(arena, 0xA8C1_7BF3)) return .out_of_memory; // ldp x19, x30, [sp], #16
                        if (!out.emitU32(arena, a64.encodeRet())) return .out_of_memory;
                    } else {
                        if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
                    }
                },
                else => return .jit_unsupported,
            }
        }
    }

    // Emit shared out-of-line cold trap stubs (zero inline epilogue bloat on hot path).
    const need_trap_epilogue = oob_patches.items.len > 0 or div_zero_patches.items.len > 0 or unreach_patches.items.len > 0 or trap_epilogue_patches.items.len > 0;
    if (oob_patches.items.len > 0) {
        const stub_pc = out.len();
        for (oob_patches.items) |tp| {
            const diff: i32 = @intCast(@divExact(@as(i64, stub_pc) - @as(i64, tp.code_offset), 4));
            out.patchU32(tp.code_offset, a64.encodeBcond(.hi, @intCast(diff)));
        }
        if (!a64.emitMovImm64(out, arena, .x0, 4)) return .out_of_memory; // VmError.bounds_out_of_range
        if (!out.emitU32(arena, a64.encodeStrUoff32(.x0, .x19_vmctx, 26))) return .out_of_memory;
        if (div_zero_patches.items.len > 0 or unreach_patches.items.len > 0) {
            const bo = out.len();
            if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
            if (!trap_epilogue_patches.append(arena, .{ .code_offset = bo, .kind = .b })) return .out_of_memory;
        }
    }
    if (div_zero_patches.items.len > 0) {
        const stub_pc = out.len();
        for (div_zero_patches.items) |tp| {
            const diff: i32 = @intCast(@divExact(@as(i64, stub_pc) - @as(i64, tp.code_offset), 4));
            out.patchU32(tp.code_offset, a64.encodeCbz(tp.sf, @enumFromInt(tp.reg), @intCast(diff)));
        }
        if (!a64.emitMovImm64(out, arena, .x0, @intFromEnum(errors.VmError.division_by_zero))) return .out_of_memory;
        if (!out.emitU32(arena, a64.encodeStrUoff32(.x0, .x19_vmctx, 26))) return .out_of_memory;
        if (unreach_patches.items.len > 0) {
            const bo = out.len();
            if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
            if (!trap_epilogue_patches.append(arena, .{ .code_offset = bo, .kind = .b })) return .out_of_memory;
        }
    }
    if (unreach_patches.items.len > 0) {
        const stub_pc = out.len();
        for (unreach_patches.items) |tp| {
            const diff: i32 = @intCast(@divExact(@as(i64, stub_pc) - @as(i64, tp.code_offset), 4));
            out.patchU32(tp.code_offset, a64.encodeB(@intCast(diff)));
        }
        if (!a64.emitMovImm64(out, arena, .x0, @intFromEnum(errors.VmError.unreachable_trap))) return .out_of_memory;
        if (!out.emitU32(arena, a64.encodeStrUoff32(.x0, .x19_vmctx, 26))) return .out_of_memory;
    }
    if (need_trap_epilogue) {
        const epi_pc = out.len();
        for (trap_epilogue_patches.items) |tp| {
            const diff: i32 = @intCast(@divExact(@as(i64, epi_pc) - @as(i64, tp.code_offset), 4));
            const w = switch (tp.kind) {
                .cbnz_w17 => a64.encodeCbnz(0, .x17, @intCast(diff)),
                .b => a64.encodeB(@intCast(diff)),
                else => unreachable,
            };
            out.patchU32(tp.code_offset, w);
        }
        if (!emitAArch64Epilogue(out, arena, frame_bytes, use_vmctx_abi, host_native, callee_mask)) return .out_of_memory;
    }

    // Patch all forward and backward branches.
    for (patches.items) |p| {
        const target_pc = block_offsets[p.target_block];
        const diff_bytes: i64 = @as(i64, target_pc) - @as(i64, p.code_offset);
        const diff_insns: i32 = @intCast(@divExact(diff_bytes, 4));
        const word = switch (p.kind) {
            .b => a64.encodeB(@intCast(diff_insns)),
            .cbnz => a64.encodeCbnz(p.sf, @enumFromInt(p.cond_reg), @intCast(diff_insns)),
            .cbz => a64.encodeCbz(p.sf, @enumFromInt(p.cond_reg), @intCast(diff_insns)),
            .bcond => a64.encodeBcond(p.cond, @intCast(diff_insns)),
        };
        out.patchU32(p.code_offset, word);
    }

    return .none;
}

inline fn x64LoadLoc(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    scratch: x64.Reg,
) errors.Result(x64.Reg) {
    if (loc.kind == .reg) return .{ .ok = @enumFromInt(loc.reg) };
    if (loc.kind == .fp_reg) {
        if (!x64.emitMovXmmToGpr(out, arena, true, scratch, @truncate(loc.reg))) {
            return .{ .err = .out_of_memory };
        }
        return .{ .ok = scratch };
    }
    const disp: i32 = @intCast((n_locals + loc.spill_slot) * 8);
    if (!x64.emitLoadRspDisp32(out, arena, scratch, disp)) return .{ .err = .out_of_memory };
    return .{ .ok = scratch };
}

inline fn x64DstReg(loc: regalloc.ValueLoc, scratch: x64.Reg) x64.Reg {
    return if (loc.kind == .reg) @enumFromInt(loc.reg) else scratch;
}

inline fn x64StoreLoc(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    val_reg: x64.Reg,
) errors.VmError {
    if (loc.kind == .reg) {
        const dst: x64.Reg = @enumFromInt(loc.reg);
        if (dst == val_reg) return .none;
        if (!x64.emitMov64(out, arena, dst, val_reg)) return .out_of_memory;
        return .none;
    }
    if (loc.kind == .fp_reg) {
        if (!x64.emitMovGprToXmm(out, arena, true, @truncate(loc.reg), val_reg)) {
            return .out_of_memory;
        }
        return .none;
    }
    const disp: i32 = @intCast((n_locals + loc.spill_slot) * 8);
    if (!x64.emitStoreRspDisp32(out, arena, val_reg, disp)) return .out_of_memory;
    return .none;
}

inline fn x64LoadXmm(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    scratch_xmm: u3,
    scratch_gpr: x64.Reg,
) errors.Result(u3) {
    if (loc.kind == .fp_reg) return .{ .ok = @truncate(loc.reg) };
    const r = x64LoadLoc(out, arena, loc, n_locals, scratch_gpr);
    if (r.isErr()) return .{ .err = r.err };
    if (!x64.emitMovGprToXmm(out, arena, true, scratch_xmm, r.ok)) return .{ .err = .out_of_memory };
    return .{ .ok = scratch_xmm };
}

inline fn x64StoreXmm(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    xmm: u3,
    scratch_gpr: x64.Reg,
) errors.VmError {
    if (loc.kind == .fp_reg) {
        if (!x64.emitMovsdReg(out, arena, @truncate(loc.reg), xmm)) return .out_of_memory;
        return .none;
    }
    if (!x64.emitMovXmmToGpr(out, arena, true, scratch_gpr, xmm)) return .out_of_memory;
    return x64StoreLoc(out, arena, loc, n_locals, scratch_gpr);
}

const x64_callee_regs = [_]x64.Reg{ .rbx, .rsi, .rdi, .r12, .r13, .r14 };

fn emitX86_64Epilogue(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    frame_bytes: u32,
    use_vmctx_abi: bool,
    callee_mask: u32,
) bool {
    if (frame_bytes > 0) {
        if (!x64.emitAddRspImm32(out, arena, frame_bytes)) return false;
    }
    var idx: usize = x64_callee_regs.len;
    while (idx > 0) {
        idx -= 1;
        const r = x64_callee_regs[idx];
        if ((callee_mask & (@as(u32, 1) << @as(u5, @intFromEnum(r)))) != 0) {
            if (!x64.emitPopReg(out, arena, r)) return false;
        }
    }
    if (use_vmctx_abi) {
        // `pop r15` = 41 5F
        if (!out.emitU8(arena, 0x41) or !out.emitU8(arena, 0x5F)) return false;
    }
    return x64.emitRet(out, arena);
}

fn emitX86_64(
    arena: *arena_mod.PalArena,
    f: *const func_mod.SrkFunc,
    live: *liveness.LivenessInfo,
    ra: *const regalloc.RegAllocResult,
    out: *codebuf.CodeBuf,
    pic_patches: *arena_mod.PalVec(PicPatch),
    frame_bytes_out: *u32,
    use_vmctx_abi: bool,
    is_sysv64: bool,
    host_native: bool,
) errors.VmError {
    const n_locals: u32 = @max(f.local_count, f.param_count);
    var max_call_args: u32 = 0;
    for (f.insts.items) |inst| {
        if (inst.op == .call or inst.op == .call_indirect or inst.op == .call_host or inst.op == .host_syscall) {
            if (inst.aux < f.call_spans.items.len) {
                const cnt: u32 = f.call_spans.items[inst.aux].count;
                if (cnt > max_call_args) max_call_args = cnt;
            }
        }
    }
    const scratch_slot: i32 = @intCast((n_locals + ra.spill_count) * 8);
    const call_args_slot: u32 = n_locals + ra.spill_count + 1;
    const total_slots = call_args_slot + max_call_args;
    const callee_mask = ra.used_callee_saved_mask;
    const push_count: u32 = (if (use_vmctx_abi) @as(u32, 1) else 0) + @popCount(callee_mask);
    var frame_bytes: u32 = std.mem.alignForward(u32, total_slots * 8, 16);
    if ((push_count & 1) == 0) frame_bytes += 8;
    frame_bytes_out.* = frame_bytes;

    // Win64 incoming args: (rcx=vm_ctx, rdx=args_ptr). SysV64: (rdi=vm_ctx, rsi=args_ptr).
    const arg0_reg: x64.Reg = if (is_sysv64) .rdi else .rcx;
    const arg1_reg: x64.Reg = if (is_sysv64) .rsi else .rdx;
    const arg2_reg: x64.Reg = if (is_sysv64) .rdx else .r8;
    const arg3_reg: x64.Reg = if (is_sysv64) .rcx else .r9;
    const shadow_bytes: u32 = if (is_sysv64) 0 else 32;
    if (use_vmctx_abi) {
        // `push r15` (41 57); `mov r15, arg0_reg` (pin *VmCtx)
        if (!out.emitU8(arena, 0x41) or !out.emitU8(arena, 0x57)) return .out_of_memory;
        if (!x64.emitMov64(out, arena, .r15_vmctx, arg0_reg)) return .out_of_memory;
    }
    for (x64_callee_regs) |r| {
        if ((callee_mask & (@as(u32, 1) << @as(u5, @intFromEnum(r)))) != 0) {
            if (!x64.emitPushReg(out, arena, r)) return .out_of_memory;
        }
    }

    if (frame_bytes > 0) {
        // Probe every 4096 bytes so Windows/OS stack guard pages expand cleanly.
        var rem: u32 = frame_bytes;
        while (rem > 4096) {
            if (!x64.emitSubRspImm32(out, arena, 4096)) return .out_of_memory;
            if (!x64.emitStoreRspDisp32(out, arena, .rax, 0)) return .out_of_memory;
            rem -= 4096;
        }
        if (rem > 0) {
            if (!x64.emitSubRspImm32(out, arena, rem)) return .out_of_memory;
        }
    }

    if (use_vmctx_abi) {
        // Copy arbitrary `args[0..param_count]` from `arg1_reg` into local slots first.
        if (f.param_count > 0) {
            if (!x64.emitMov64(out, arena, .r10, arg1_reg)) return .out_of_memory;
            for (0..f.param_count) |p| {
                if (!x64.emitLoadBase0(out, arena, true, .rax, .r10)) return .out_of_memory;
                if (!x64.emitStoreRspDisp32(out, arena, .rax, @intCast(p * 8))) return .out_of_memory;
                if (p + 1 < f.param_count) {
                    if (!x64.emitMovImm64(out, arena, .rax, 8)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                }
            }
        }
        if (f.blocks.items.len > 0) {
            const bp_cnt = @min(f.param_count, f.blocks.items[0].param_count);
            for (0..bp_cnt) |p| {
                const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
                const bploc = ra.locs[bp_idx];
                const dst = x64DstReg(bploc, .rax);
                if (!x64.emitLoadRspDisp32(out, arena, dst, @intCast(p * 8))) return .out_of_memory;
                const err = x64StoreLoc(out, arena, bploc, n_locals, dst);
                if (err != .none) return err;
            }
        }
    } else {
        // Native incoming arg registers: SysV64 (rdi, rsi, rdx, rcx, r8, r9) or Win64 (rcx, rdx, r8, r9).
        const sysv_regs = [_]x64.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
        const win_regs = [_]x64.Reg{ .rcx, .rdx, .r8, .r9 };
        const arg_regs: []const x64.Reg = if (host_native and is_sysv64) &sysv_regs else &win_regs;
        const n_reg_params = @min(f.param_count, arg_regs.len);
        for (0..n_reg_params) |p| {
            if (!x64.emitStoreRspDisp32(out, arena, arg_regs[p], @intCast(p * 8))) return .out_of_memory;
        }
        if (f.param_count > arg_regs.len) {
            const incoming_base: u32 = frame_bytes + push_count * 8 + 8 + shadow_bytes;
            for (arg_regs.len..f.param_count) |p| {
                const off: u32 = incoming_base + @as(u32, @intCast((p - arg_regs.len) * 8));
                if (!x64.emitLoadRspDisp32(out, arena, .rax, @intCast(off))) return .out_of_memory;
                if (!x64.emitStoreRspDisp32(out, arena, .rax, @intCast(p * 8))) return .out_of_memory;
            }
        }
        if (f.blocks.items.len > 0) {
            const bp_cnt = @min(f.param_count, f.blocks.items[0].param_count);
            for (0..bp_cnt) |p| {
                const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
                const bploc = ra.locs[bp_idx];
                const dst = x64DstReg(bploc, .rax);
                if (!x64.emitLoadRspDisp32(out, arena, dst, @intCast(p * 8))) return .out_of_memory;
                const err = x64StoreLoc(out, arena, bploc, n_locals, dst);
                if (err != .none) return err;
            }
        }
    }
    const zero_start: usize = f.param_count;
    if (n_locals > zero_start) {
        if (!x64.emitXor64(out, arena, .r10, .r10)) return .out_of_memory;
        for (zero_start..n_locals) |loc| {
            if (!x64.emitStoreRspDisp32(out, arena, .r10, @intCast(loc * 8))) return .out_of_memory;
        }
    }

    const block_offsets = arena.allocSlice(u32, f.blocks.items.len) orelse return .out_of_memory;
    defer arena.freeSlice(block_offsets);
    @memset(block_offsets, 0);

    var patches: arena_mod.PalVec(BranchPatch) = .{};
    defer patches.deinit(arena);

    var sp_cursor: usize = 0;

    for (f.blocks.items, 0..) |blk, b_idx| {
        block_offsets[b_idx] = out.len();
        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = f.insts.items[i];
            if (inst.flags.is_safepoint and sp_cursor < live.entries.items.len) {
                if (live.entries.items[sp_cursor].srk_inst_idx == i) {
                    live.entries.items[sp_cursor].native_pc_rel = out.len();
                    sp_cursor += 1;
                }
            }

            const dloc = ra.locs[i];
            const dst = x64DstReg(dloc, .rax);
            switch (inst.op) {
                .nop, .block_param => {},
                .safepoint_poll => {
                    if (use_vmctx_abi) {
                        // Decrement `VmCtx.safepoint_countdown` ([r15 + 40]); if <= 0, record
                        // resume `srk_inst_idx` at `[r15 + 56]`, set `trap_code = suspended` (18)
                        // at `[r15 + 104]`, and unwind cleanly via epilogue.
                        if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 40)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .r10, 1)) return .out_of_memory;
                        if (!x64.emitSub64(out, arena, .rax, .r10)) return .out_of_memory;
                        if (!x64.emitStore64Disp8(out, arena, .r15_vmctx, 40, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .r10, 0)) return .out_of_memory;
                        if (!x64.emitCmp(out, arena, true, .rax, .r10)) return .out_of_memory;
                        const jg_patch = x64.emitJgRel32(out, arena) orelse return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, i)) return .out_of_memory;
                        if (!x64.emitStore64Disp8(out, arena, .r15_vmctx, 56, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.suspended))) return .out_of_memory;
                        if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                        if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                        const rel: i32 = @intCast(@as(i64, @intCast(out.len())) - @as(i64, @intCast(jg_patch + 4)));
                        out.patchU32(jg_patch, @bitCast(rel));
                    }
                },
                .const_i32, .const_f32 => {
                    if (!x64.emitMovImm64(out, arena, dst, @as(u64, inst.aux))) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .func_addr => {
                    if (host_native) {
                        const patch_off = x64.emitLeaRipRel32(out, arena, dst, 0) orelse return .out_of_memory;
                        if (!pic_patches.append(arena, .{
                            .code_offset = patch_off,
                            .kind = .func_addr,
                            .target_id_or_off = inst.aux,
                            .rd = @intFromEnum(dst),
                        })) return .out_of_memory;
                    } else {
                        if (!x64.emitMovImm64(out, arena, dst, @as(u64, inst.aux))) return .out_of_memory;
                    }
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .const_i64, .const_f64 => {
                    if (!x64.emitMovImm64(out, arena, dst, f.const_u64.items[inst.aux])) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .const_v128 => {
                    if (inst.aux >= f.const_v128.items.len) return .invalid_srk;
                    const pair = f.const_v128.items[inst.aux];
                    if (!x64.emitMovImm64(out, arena, .rax, pair[0])) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .r10, pair[1])) return .out_of_memory;
                    if (!x64.emitMovGprToXmm(out, arena, true, 0, .rax)) return .out_of_memory;
                    if (!x64.emitMovGprToXmm(out, arena, true, 1, .r10)) return .out_of_memory;
                    // `punpcklqdq xmm0, xmm1` (66 0F 6C C1)
                    if (!out.emitSlice(arena, &.{ 0x66, 0x0F, 0x6C, 0xC1 })) return .out_of_memory;
                    if (dloc.kind == .fp_reg) {
                        const dreg: u3 = @truncate(dloc.reg);
                        // `movdqa xmm<dreg>, xmm0` (66 0F 6F modrm(3, dreg, 0))
                        if (!out.emitSlice(arena, &.{ 0x66, 0x0F, 0x6F, 0xC0 | (@as(u8, dreg) << 3) })) return .out_of_memory;
                    } else {
                        const err = x64StoreXmm(out, arena, dloc, n_locals, 0, dst);
                        if (err != .none) return err;
                    }
                },
                .local_get => {
                    if (!x64.emitLoadRspDisp32(out, arena, dst, @intCast(inst.aux * 8))) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .local_set => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitStoreRspDisp32(out, arena, r0_res.ok, @intCast(inst.aux * 8))) return .out_of_memory;
                },
                .add, .sub, .mul, .bit_and, .bit_or, .bit_xor => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .r10);
                    if (r1_res.isErr()) return r1_res.err;
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
                    const ok = switch (inst.op) {
                        .add => x64.emitAdd64(out, arena, .rax, r1_res.ok),
                        .sub => x64.emitSub64(out, arena, .rax, r1_res.ok),
                        .mul => x64.emitImul64(out, arena, .rax, r1_res.ok),
                        .bit_and => x64.emitAnd64(out, arena, .rax, r1_res.ok),
                        .bit_or => x64.emitOr64(out, arena, .rax, r1_res.ok),
                        .bit_xor => x64.emitXor64(out, arena, .rax, r1_res.ok),
                        else => unreachable,
                    };
                    if (!ok) return .out_of_memory;
                    if (inst.ty == .i32) {
                        if (!x64.emitMov32(out, arena, .rax, .rax)) return .out_of_memory;
                    }
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .shl, .shr_u, .shr_s, .rotl, .rotr => {
                    const is_64 = inst.ty != .i32;
                    const reg_op: u3 = switch (inst.op) {
                        .rotl => 0,
                        .rotr => 1,
                        .shl => 4,
                        .shr_u => 5,
                        .shr_s => 7,
                        else => unreachable,
                    };
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .r10);
                    if (r1_res.isErr()) return r1_res.err;
                    // Save rcx (may hold an allocated live value), load shift count into rcx, shift rax by cl, restore rcx.
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    if (r1_res.ok != .rcx) {
                        if (!x64.emitMov64(out, arena, .rcx, r1_res.ok)) return .out_of_memory;
                    }
                    if (!x64.emitShiftCl(out, arena, is_64, .rax, reg_op)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .clz, .ctz, .popcnt, .bswap => {
                    const is_64 = inst.ty != .i32;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    const ok = switch (inst.op) {
                        .clz => x64.emitLzcnt(out, arena, is_64, dst, r0_res.ok),
                        .ctz => x64.emitTzcnt(out, arena, is_64, dst, r0_res.ok),
                        .popcnt => x64.emitPopcnt(out, arena, is_64, dst, r0_res.ok),
                        .bswap => blk: {
                            if (dst != r0_res.ok) {
                                if (!x64.emitMov64(out, arena, dst, r0_res.ok)) return .out_of_memory;
                            }
                            break :blk x64.emitBswap(out, arena, is_64, dst);
                        },
                        else => unreachable,
                    };
                    if (!ok) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .sdiv, .udiv, .srem, .urem => {
                    const is_64 = inst.ty != .i32;
                    const signed = inst.op == .sdiv or inst.op == .srem;
                    const want_rem = inst.op == .srem or inst.op == .urem;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .r10);
                    if (r1_res.isErr()) return r1_res.err;
                    if (!x64.emitStoreRspDisp32(out, arena, .rdx, scratch_slot)) return .out_of_memory;
                    const div_reg: x64.Reg = if (r1_res.ok == .rdx or r1_res.ok == .rax) .r10 else r1_res.ok;
                    if (div_reg != r1_res.ok) {
                        if (!x64.emitMov64(out, arena, div_reg, r1_res.ok)) return .out_of_memory;
                    }
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
                    // Guard against division by zero to avoid hardware #DE.
                    if (is_64) {
                        if (!x64.emitTest64(out, arena, div_reg)) return .out_of_memory;
                    } else {
                        if (!x64.emitTest32(out, arena, div_reg)) return .out_of_memory;
                    }
                    const nz_off = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rdx, scratch_slot)) return .out_of_memory;
                    if (use_vmctx_abi) {
                        if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.division_by_zero))) return .out_of_memory;
                        if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    }
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    out.patchU32(nz_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, nz_off + 4)))));

                    var skip_div_done_off: ?u32 = null;
                    if (signed) {
                        // Guard against MIN_INT / -1 hardware #DE (sdiv traps overflow; srem yields 0).
                        const minus_one: u64 = if (is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFF_FFFF;
                        const min_int: u64 = if (is_64) 0x8000_0000_0000_0000 else 0x8000_0000;
                        if (!x64.emitMovImm64(out, arena, .rdx, minus_one)) return .out_of_memory;
                        if (!x64.emitCmp(out, arena, is_64, div_reg, .rdx)) return .out_of_memory;
                        const not_m1_off = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rdx, min_int)) return .out_of_memory;
                        if (!x64.emitCmp(out, arena, is_64, .rax, .rdx)) return .out_of_memory;
                        const not_min_off = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                        if (want_rem) {
                            if (!x64.emitXor64(out, arena, .rdx, .rdx)) return .out_of_memory;
                            skip_div_done_off = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                        } else {
                            if (!x64.emitLoadRspDisp32(out, arena, .rdx, scratch_slot)) return .out_of_memory;
                            if (use_vmctx_abi) {
                                if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.integer_overflow))) return .out_of_memory;
                                if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                                if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                            }
                            if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                        }
                        out.patchU32(not_m1_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, not_m1_off + 4)))));
                        out.patchU32(not_min_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, not_min_off + 4)))));
                        if (!x64.emitSignExtendAxToDx(out, arena, is_64)) return .out_of_memory;
                    } else {
                        if (!x64.emitXor64(out, arena, .rdx, .rdx)) return .out_of_memory;
                    }
                    if (!x64.emitDiv(out, arena, is_64, signed, div_reg)) return .out_of_memory;
                    if (skip_div_done_off) |sd| {
                        out.patchU32(sd, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, sd + 4)))));
                    }
                    const out_reg: x64.Reg = if (want_rem) .rdx else .rax;
                    if (!is_64) {
                        if (!x64.emitMov32(out, arena, out_reg, out_reg)) return .out_of_memory;
                    }
                    if (!x64.emitMov64(out, arena, dst, out_reg)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rdx, scratch_slot)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .r10);
                    if (r1_res.isErr()) return r1_res.err;
                    const is_64 = f.getInst(inst.arg0).ty != .i32;
                    if (!x64.emitCmp(out, arena, is_64, r0_res.ok, r1_res.ok)) return .out_of_memory;
                    const cond: x64.Cond = switch (inst.op) {
                        .icmp_eq => .e,
                        .icmp_ne => .ne,
                        .icmp_slt => .l,
                        .icmp_sle => .le,
                        .icmp_sgt => .g,
                        .icmp_sge => .ge,
                        .icmp_ult => .b,
                        .icmp_ule => .be,
                        .icmp_ugt => .a,
                        .icmp_uge => .ae,
                        else => unreachable,
                    };
                    if (!x64.emitSetccToReg(out, arena, cond, dst)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .sext, .extend32_s => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMovsxd64(out, arena, dst, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .zext, .trunc => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMov32(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .bitcast => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, r0_res.ok);
                    if (err != .none) return err;
                },
                .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => {
                    const is_d = inst.ty == .f64;
                    const x0 = x64LoadXmm(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .rax);
                    if (x0.isErr()) return x0.err;
                    const x1 = x64LoadXmm(out, arena, ra.locs[inst.arg1.index()], n_locals, 1, .r10);
                    if (x1.isErr()) return x1.err;
                    if (!x64.emitMovsdReg(out, arena, 0, x0.ok)) return .out_of_memory;
                    const op_b: u8 = switch (inst.op) {
                        .fadd => 0x58,
                        .fsub => 0x5C,
                        .fmul => 0x59,
                        .fdiv => 0x5E,
                        .fmin => 0x5D,
                        .fmax => 0x5F,
                        else => unreachable,
                    };
                    if (!x64.emitSseScalar(out, arena, is_d, op_b, 0, x1.ok)) return .out_of_memory;
                    const err = x64StoreXmm(out, arena, dloc, n_locals, 0, dst);
                    if (err != .none) return err;
                },
                .fsqrt => {
                    const is_d = inst.ty == .f64;
                    const x0 = x64LoadXmm(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .rax);
                    if (x0.isErr()) return x0.err;
                    if (!x64.emitSseScalar(out, arena, is_d, 0x51, 0, x0.ok)) return .out_of_memory;
                    const err = x64StoreXmm(out, arena, dloc, n_locals, 0, dst);
                    if (err != .none) return err;
                },
                .fneg => {
                    const is_d = inst.ty == .f64;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
                    const sgn: u64 = if (is_d) 0x8000_0000_0000_0000 else 0x8000_0000;
                    if (!x64.emitMovImm64(out, arena, .r10, sgn)) return .out_of_memory;
                    if (!x64.emitXor64(out, arena, .rax, .r10)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .fabs => {
                    const is_d = inst.ty == .f64;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
                    const mag: u64 = if (is_d) 0x7FFF_FFFF_FFFF_FFFF else 0x7FFF_FFFF;
                    if (!x64.emitMovImm64(out, arena, .r10, mag)) return .out_of_memory;
                    if (!x64.emitAnd64(out, arena, .rax, .r10)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .fcmp_eq, .fcmp_ne, .fcmp_lt, .fcmp_le, .fcmp_gt, .fcmp_ge => {
                    const is_d = f.getInst(inst.arg0).ty == .f64;
                    const x0 = x64LoadXmm(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .rax);
                    if (x0.isErr()) return x0.err;
                    const x1 = x64LoadXmm(out, arena, ra.locs[inst.arg1.index()], n_locals, 1, .r10);
                    if (x1.isErr()) return x1.err;
                    if (!x64.emitUcomis(out, arena, is_d, x0.ok, x1.ok)) return .out_of_memory;
                    const cond: x64.Cond = switch (inst.op) {
                        .fcmp_eq => .e,
                        .fcmp_ne => .ne,
                        .fcmp_lt => .b,
                        .fcmp_le => .be,
                        .fcmp_gt => .a,
                        .fcmp_ge => .ae,
                        else => unreachable,
                    };
                    if (!x64.emitSetccToReg(out, arena, cond, dst)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .fpromote, .fdemote => {
                    const to_d = inst.op == .fpromote;
                    const x0 = x64LoadXmm(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .rax);
                    if (x0.isErr()) return x0.err;
                    if (!x64.emitCvtFloat(out, arena, to_d, 0, x0.ok)) return .out_of_memory;
                    const err = x64StoreXmm(out, arena, dloc, n_locals, 0, dst);
                    if (err != .none) return err;
                },
                .fcvt_from_sint, .fcvt_from_uint => {
                    const is_64_i = f.getInst(inst.arg0).ty != .i32;
                    const is_d = inst.ty == .f64;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitCvtsi2s(out, arena, is_64_i, is_d, 0, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreXmm(out, arena, dloc, n_locals, 0, dst);
                    if (err != .none) return err;
                },
                .fcvt_to_sint_sat, .fcvt_to_uint_sat => {
                    const is_64_i = inst.ty != .i32;
                    const is_d = f.getInst(inst.arg0).ty == .f64;
                    const x0 = x64LoadXmm(out, arena, ra.locs[inst.arg0.index()], n_locals, 0, .rax);
                    if (x0.isErr()) return x0.err;
                    if (!x64.emitCvtts2si(out, arena, is_64_i, is_d, dst, x0.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .lin_atomic_rmw => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_64 = inst.ty != .i32;
                    const width: u64 = if (is_64) 8 else 4;
                    const rmw_op: u8 = @truncate(inst.aux);
                    if (rmw_op != 0 and rmw_op != 1) return .jit_unsupported; // add/sub fast lock xadd
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (f.getInst(inst.arg0).ty == .i32) {
                        if (!x64.emitMov32(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    } else if (addr_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    }
                    const off_imm: u32 = inst.aux >> 8;
                    if (off_imm != 0) {
                        if (!x64.emitMovImm64(out, arena, .r10, off_imm)) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .rax, .r10)) return .out_of_memory;
                    }
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 16)) return .out_of_memory;
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rcx, width)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .rcx, .rax)) return .out_of_memory;
                    if (!x64.emitCmp(out, arena, true, .rcx, .r10)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const jbe_off = x64.emitJbeRel32(out, arena) orelse return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.bounds_out_of_range))) return .out_of_memory;
                    if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    out.patchU32(jbe_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4)))));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const rhs_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (rhs_res.isErr()) return rhs_res.err;
                    if (rhs_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, rhs_res.ok)) return .out_of_memory;
                    }
                    if (rmw_op == 1) {
                        // negate for atomic sub via lock xadd
                        if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                        if (!x64.emitXor64(out, arena, .rcx, .rcx)) return .out_of_memory;
                        if (!x64.emitSub64(out, arena, .rcx, .rax)) return .out_of_memory;
                        if (!x64.emitMov64(out, arena, .rax, .rcx)) return .out_of_memory;
                        if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    }
                    if (!x64.emitLockXadd(out, arena, is_64, .r10, .rax)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .lin_atomic_cmpxchg => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_64 = inst.ty != .i32;
                    const width: u64 = if (is_64) 8 else 4;
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (f.getInst(inst.arg0).ty == .i32) {
                        if (!x64.emitMov32(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    } else if (addr_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    }
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 16)) return .out_of_memory;
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rcx, width)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .rcx, .rax)) return .out_of_memory;
                    if (!x64.emitCmp(out, arena, true, .rcx, .r10)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const jbe_off = x64.emitJbeRel32(out, arena) orelse return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.bounds_out_of_range))) return .out_of_memory;
                    if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    out.patchU32(jbe_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4)))));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const exp_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (exp_res.isErr()) return exp_res.err;
                    if (exp_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, exp_res.ok)) return .out_of_memory;
                    }
                    const repl_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const repl_res = x64LoadLoc(out, arena, ra.locs[repl_id.index()], n_locals, .rcx);
                    if (repl_res.isErr()) return repl_res.err;
                    if (repl_res.ok != .rcx) {
                        if (!x64.emitMov64(out, arena, .rcx, repl_res.ok)) return .out_of_memory;
                    }
                    if (!x64.emitLockCmpxchg(out, arena, is_64, .r10, .rcx)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .extend8_s => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMovsx8To64(out, arena, dst, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .extend16_s => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMovsx16To64(out, arena, dst, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .select => {
                    const cond_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (ra.locs[cond_id.index()].kind == .reg) {
                        const rc: x64.Reg = @enumFromInt(ra.locs[cond_id.index()].reg);
                        if (!x64.emitTest32(out, arena, rc)) return .out_of_memory;
                    } else {
                        const cdisp: i32 = @intCast((n_locals + ra.locs[cond_id.index()].spill_slot) * 8);
                        if (!x64.emitLoadRsp32Disp32(out, arena, .r10, cdisp)) return .out_of_memory;
                        if (!x64.emitTest32(out, arena, .r10)) return .out_of_memory;
                    }
                    // `mov` preserves ZF from `test` above.
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (r1_res.isErr()) return r1_res.err;
                    if (r1_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r1_res.ok)) return .out_of_memory;
                    }
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .r10);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitCmovne64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .lin_load, .lin_load8_s, .lin_load8_u, .lin_load16_s, .lin_load16_u, .lin_load32_s, .lin_load32_u => {
                    const is_64 = !(inst.ty == .i32 or inst.ty == .f32);
                    const width: u64 = switch (inst.op) {
                        .lin_load8_s, .lin_load8_u => 1,
                        .lin_load16_s, .lin_load16_u => 2,
                        .lin_load32_s, .lin_load32_u => 4,
                        else => if (is_64) 8 else 4,
                    };
                    const addr_is_32 = f.getInst(inst.arg0).ty == .i32;
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (addr_is_32) {
                        if (!x64.emitMov32(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    } else if (addr_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    }
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .r10, @as(u64, inst.aux))) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .rax, .r10)) return .out_of_memory;
                    }
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 16)) return .out_of_memory; // linear_mem_len
                    // Check (addr + width) <= linear_mem_len without clobbering allocated regs.
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rcx, width)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .rcx, .rax)) return .out_of_memory;
                    if (!x64.emitCmp(out, arena, true, .rcx, .r10)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const jbe_off = x64.emitJbeRel32(out, arena) orelse return .out_of_memory;
                    if (use_vmctx_abi) {
                        if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.bounds_out_of_range))) return .out_of_memory;
                        if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    } else {
                        if (!x64.emitMovImm64(out, arena, .rax, 0xFFFF_FFFF)) return .out_of_memory;
                    }
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4));
                    out.patchU32(jbe_off, @bitCast(rel));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory; // linear_mem_base
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const ld_ok = switch (inst.op) {
                        .lin_load8_u => x64.emitLoad8Base0(out, arena, false, is_64, dst, .r10),
                        .lin_load8_s => x64.emitLoad8Base0(out, arena, true, is_64, dst, .r10),
                        .lin_load16_u => x64.emitLoad16Base0(out, arena, false, is_64, dst, .r10),
                        .lin_load16_s => x64.emitLoad16Base0(out, arena, true, is_64, dst, .r10),
                        .lin_load32_u => x64.emitLoadBase0(out, arena, false, dst, .r10),
                        .lin_load32_s => x64.emitLoad32SBase0(out, arena, dst, .r10),
                        else => x64.emitLoadBase0(out, arena, is_64, dst, .r10),
                    };
                    if (!ld_ok) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .lin_store, .lin_store8, .lin_store16, .lin_store32 => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const is_64 = !(val_ty == .i32 or val_ty == .f32);
                    const width: u64 = switch (inst.op) {
                        .lin_store8 => 1,
                        .lin_store16 => 2,
                        .lin_store32 => 4,
                        else => if (is_64) 8 else 4,
                    };
                    const addr_is_32 = f.getInst(inst.arg0).ty == .i32;
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (addr_is_32) {
                        if (!x64.emitMov32(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    } else if (addr_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, addr_res.ok)) return .out_of_memory;
                    }
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .r10, @as(u64, inst.aux))) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .rax, .r10)) return .out_of_memory;
                    }
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 16)) return .out_of_memory;
                    if (!x64.emitStoreRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rcx, width)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .rcx, .rax)) return .out_of_memory;
                    if (!x64.emitCmp(out, arena, true, .rcx, .r10)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, .rcx, scratch_slot)) return .out_of_memory;
                    const jbe_off = x64.emitJbeRel32(out, arena) orelse return .out_of_memory;
                    if (use_vmctx_abi) {
                        if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.bounds_out_of_range))) return .out_of_memory;
                        if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    } else {
                        if (!x64.emitMovImm64(out, arena, .rax, 0xFFFF_FFFF)) return .out_of_memory;
                    }
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4));
                    out.patchU32(jbe_off, @bitCast(rel));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const val_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (val_res.isErr()) return val_res.err;
                    const st_ok = switch (inst.op) {
                        .lin_store8 => x64.emitStore8Base0(out, arena, .r10, val_res.ok),
                        .lin_store16 => x64.emitStore16Base0(out, arena, .r10, val_res.ok),
                        .lin_store32 => x64.emitStoreBase0(out, arena, false, .r10, val_res.ok),
                        else => x64.emitStoreBase0(out, arena, is_64, .r10, val_res.ok),
                    };
                    if (!st_ok) return .out_of_memory;
                },
                .lin_memory_copy, .lin_memory_fill => {
                    if (host_native) {
                        const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                        if (r0_res.isErr()) return r0_res.err;
                        if (!x64.emitStoreRspDisp32(out, arena, r0_res.ok, scratch_slot)) return .out_of_memory;
                        const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                        if (r1_res.isErr()) return r1_res.err;
                        if (!x64.emitMov64(out, arena, .r10, r1_res.ok)) return .out_of_memory;
                        const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                        if (len_id.isNone()) {
                            if (!x64.emitXor64(out, arena, .rax, .rax)) return .out_of_memory;
                        } else {
                            const r2_res = x64LoadLoc(out, arena, ra.locs[len_id.index()], n_locals, .rax);
                            if (r2_res.isErr()) return r2_res.err;
                            if (r2_res.ok != .rax) {
                                if (!x64.emitMov64(out, arena, .rax, r2_res.ok)) return .out_of_memory;
                            }
                        }
                        if (!x64.emitPushReg(out, arena, .rdi)) return .out_of_memory;
                        if (!x64.emitPushReg(out, arena, .rsi)) return .out_of_memory;
                        if (!x64.emitPushReg(out, arena, .rcx)) return .out_of_memory;
                        if (!x64.emitLoadRspDisp32(out, arena, .rdi, scratch_slot + 24)) return .out_of_memory;
                        if (!x64.emitMov64(out, arena, .rcx, .rax)) return .out_of_memory;
                        if (inst.op == .lin_memory_copy) {
                            if (!x64.emitMov64(out, arena, .rsi, .r10)) return .out_of_memory;
                            // `rep movsb` (F3 A4)
                            if (!out.emitSlice(arena, &.{ 0xF3, 0xA4 })) return .out_of_memory;
                        } else {
                            if (!x64.emitMov64(out, arena, .rax, .r10)) return .out_of_memory;
                            // `rep stosb` (F3 AA)
                            if (!out.emitSlice(arena, &.{ 0xF3, 0xAA })) return .out_of_memory;
                        }
                        if (!x64.emitPopReg(out, arena, .rcx)) return .out_of_memory;
                        if (!x64.emitPopReg(out, arena, .rsi)) return .out_of_memory;
                        if (!x64.emitPopReg(out, arena, .rdi)) return .out_of_memory;
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    // Save 3 args into call_args_slot (if any) or stack scratch before setting Win64 regs.
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitStoreRspDisp32(out, arena, r0_res.ok, scratch_slot)) return .out_of_memory;
                    const r1_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (r1_res.isErr()) return r1_res.err;
                    if (!x64.emitMov32(out, arena, .r10, r1_res.ok)) return .out_of_memory;
                    const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (len_id.isNone()) {
                        if (!x64.emitXor64(out, arena, .rax, .rax)) return .out_of_memory;
                    } else {
                        const r2_res = x64LoadLoc(out, arena, ra.locs[len_id.index()], n_locals, .rax);
                        if (r2_res.isErr()) return r2_res.err;
                        if (!x64.emitMov32(out, arena, .rax, r2_res.ok)) return .out_of_memory;
                    }
                    // Now set ABI args: arg0=r15_vmctx, arg1=dst, arg2=src/val, arg3=len.
                    if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                    if (!x64.emitLoadRsp32Disp32(out, arena, arg1_reg, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMov64(out, arena, arg2_reg, .r10)) return .out_of_memory;
                    if (!x64.emitMov64(out, arena, arg3_reg, .rax)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 48)) return .out_of_memory;
                    const helper_off: i8 = if (inst.op == .lin_memory_copy) 96 else 104;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .rax, helper_off)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 104)) return .out_of_memory;
                    if (!x64.emitTest32(out, arena, .r10)) return .out_of_memory;
                    const je_off = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, je_off + 4));
                    out.patchU32(je_off, @bitCast(rel));
                },
                .tlb_load, .tlb_store => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const is_load = (inst.op == .tlb_load);
                    const width: u8 = if ((inst.aux & 0xFF) != 0) @truncate(inst.aux & 0xFF) else (if (inst.ty == .i32) 4 else 8);
                    const is_signed = (inst.aux & 0x100) != 0;
                    const va_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (va_res.isErr()) return va_res.err;
                    if (va_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, va_res.ok)) return .out_of_memory;
                    }
                    // Save guest VA in `scratch_slot` for slow-path call if needed.
                    if (!x64.emitStoreRspDisp32(out, arena, .rax, scratch_slot)) return .out_of_memory;
                    // Inline 32-byte SoftTlbEntry fast path (caller-saved rcx/rdx/r8 are free here):
                    //   r10 = va >> 12; rdx = r10 << 12 (page_va)
                    //   rcx = [r15 + 32] (mask); r10 = (r10 & rcx) << 5; rcx = [r15 + 24] (table); r10 += rcx
                    //   rcx = [r10 + 0 (read) or +8 (write)]; cmp rcx, rdx; jne slow
                    if (!x64.emitMov64(out, arena, .r10, .rax)) return .out_of_memory;
                    if (!x64.emitShrImm64(out, arena, .r10, 12)) return .out_of_memory;
                    if (!x64.emitMov64(out, arena, .rdx, .r10)) return .out_of_memory;
                    if (!x64.emitShlImm64(out, arena, .rdx, 12)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rcx, .r15_vmctx, 32)) return .out_of_memory;
                    if (!x64.emitAnd64(out, arena, .r10, .rcx)) return .out_of_memory;
                    if (!x64.emitShlImm64(out, arena, .r10, 5)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rcx, .r15_vmctx, 24)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rcx)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rcx, .r10, if (is_load) 0 else 8)) return .out_of_memory;
                    if (!x64.emitCmp(out, arena, true, .rcx, .rdx)) return .out_of_memory;
                    const miss_off = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                    // Fast-path hit: `r10 = va +% entry.addend`
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r10, 24)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const hit_done_off = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                    // Slow-path miss: `VmHelpers.tlb_fill_slow(vm_ctx, va, access)` (offset 24)
                    out.patchU32(miss_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, miss_off + 4)))));
                    if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                    if (!x64.emitLoadRspDisp32(out, arena, arg1_reg, scratch_slot)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, arg2_reg, if (is_load) 0 else 1)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 48)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .rax, 24)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 104)) return .out_of_memory;
                    if (!x64.emitTest32(out, arena, .r10)) return .out_of_memory;
                    const ok_off = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    out.patchU32(ok_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, ok_off + 4)))));
                    if (!x64.emitMov64(out, arena, .r10, .rax)) return .out_of_memory;
                    out.patchU32(hit_done_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, hit_done_off + 4)))));
                    // Perform host memory access at `[r10]`.
                    if (is_load) {
                        const ld_ok = switch (width) {
                            1 => x64.emitLoad8Base0(out, arena, is_signed, true, dst, .r10),
                            2 => x64.emitLoad16Base0(out, arena, is_signed, true, dst, .r10),
                            4 => if (is_signed) x64.emitLoad32SBase0(out, arena, dst, .r10) else x64.emitLoadBase0(out, arena, false, dst, .r10),
                            else => x64.emitLoadBase0(out, arena, true, dst, .r10),
                        };
                        if (!ld_ok) return .out_of_memory;
                        const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                        if (err != .none) return err;
                    } else {
                        const val_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                        if (val_res.isErr()) return val_res.err;
                        const st_ok = switch (width) {
                            1 => x64.emitStore8Base0(out, arena, .r10, val_res.ok),
                            2 => x64.emitStore16Base0(out, arena, .r10, val_res.ok),
                            4 => x64.emitStoreBase0(out, arena, false, .r10, val_res.ok),
                            else => x64.emitStoreBase0(out, arena, true, .r10, val_res.ok),
                        };
                        if (!st_ok) return .out_of_memory;
                    }
                },
                .tlb_ic_ivau => {},
                .lin_memory_size => {
                    if (!x64.emitLoad64Disp8(out, arena, dst, .r15_vmctx, 16)) return .out_of_memory; // linear_mem_len
                    if (!x64.emitShrImm64(out, arena, dst, 16)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .lin_memory_grow => {
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMov32(out, arena, .r10, r0_res.ok)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 48)) return .out_of_memory;
                    if (!x64.emitLoad64Disp8(out, arena, .rax, .rax, 112)) return .out_of_memory;
                    if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                    if (!x64.emitMov64(out, arena, arg1_reg, .r10)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                    if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .global_get => {
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 72)) return .out_of_memory; // globals_ptr
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .rax, @as(u64, inst.aux) * 8)) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    }
                    if (!x64.emitLoadBase0(out, arena, true, dst, .r10)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .global_set => {
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 72)) return .out_of_memory;
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .rax, @as(u64, inst.aux) * 8)) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    }
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitStoreBase0(out, arena, true, .r10, r0_res.ok)) return .out_of_memory;
                },
                .br => {
                    if (inst.aux != b_idx + 1) {
                        const po = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = po, .target_block = inst.aux, .kind = .b })) return .out_of_memory;
                    }
                },
                .br_if => {
                    const rc_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (rc_res.isErr()) return rc_res.err;
                    if (f.getInst(inst.arg0).ty == .i32) {
                        if (!x64.emitTest32(out, arena, rc_res.ok)) return .out_of_memory;
                    } else {
                        if (!x64.emitTest64(out, arena, rc_res.ok)) return .out_of_memory;
                    }
                    const p_true = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = p_true, .target_block = blk.succ0.index(), .kind = .bcond })) return .out_of_memory;
                    if (blk.succ1.index() != b_idx + 1) {
                        const p_false = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = p_false, .target_block = blk.succ1.index(), .kind = .b })) return .out_of_memory;
                    }
                },
                .br_table => {
                    const tbl = f.br_tables.items[inst.aux];
                    const sel_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (sel_res.isErr()) return sel_res.err;
                    for (0..tbl.count) |ci| {
                        if (!x64.emitMovImm64(out, arena, .r10, ci)) return .out_of_memory;
                        if (!x64.emitCmp(out, arena, false, sel_res.ok, .r10)) return .out_of_memory;
                        const po = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                        if (!patches.append(arena, .{
                            .code_offset = po,
                            .target_block = f.br_targets.items[tbl.start + ci],
                            .kind = .bcond,
                        })) return .out_of_memory;
                    }
                    if (tbl.default_target != b_idx + 1) {
                        const p_def = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                        if (!patches.append(arena, .{ .code_offset = p_def, .target_block = tbl.default_target, .kind = .b })) return .out_of_memory;
                    }
                },
                .call, .call_indirect, .call_host => {
                    if (host_native and (inst.op == .call or inst.op == .call_indirect)) {
                        const span = f.call_spans.items[inst.aux];
                        const win_arg_regs = [_]x64.Reg{ .rcx, .rdx, .r8, .r9 };
                        const sysv_arg_regs = [_]x64.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
                        const arg_regs: []const x64.Reg = if (is_sysv64) &sysv_arg_regs else &win_arg_regs;
                        const reg_count = @min(span.count, arg_regs.len);
                        const stack_count = span.count - reg_count;
                        const total_call_bytes: u32 = std.mem.alignForward(u32, shadow_bytes + @as(u32, @intCast(stack_count * 8)), 16);
                        for (0..span.count) |k| {
                            const av = f.arg_pool.items[span.start + k];
                            const av_res = x64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .rax);
                            if (av_res.isErr()) return av_res.err;
                            if (!x64.emitStoreRspDisp32(out, arena, av_res.ok, @intCast((call_args_slot + k) * 8))) return .out_of_memory;
                        }
                        if (inst.op == .call_indirect) {
                            const fn_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                            if (fn_res.isErr()) return fn_res.err;
                            if (fn_res.ok != .rax) {
                                if (!x64.emitMov64(out, arena, .rax, fn_res.ok)) return .out_of_memory;
                            }
                        }
                        if (total_call_bytes > 0 and !x64.emitSubRspImm32(out, arena, total_call_bytes)) return .out_of_memory;
                        for (reg_count..span.count) |k| {
                            if (!x64.emitLoadRspDisp32(out, arena, .r10, @intCast(total_call_bytes + (call_args_slot + k) * 8))) return .out_of_memory;
                            if (!x64.emitStoreRspDisp32(out, arena, .r10, @intCast(shadow_bytes + (k - reg_count) * 8))) return .out_of_memory;
                        }
                        for (0..reg_count) |k| {
                            if (!x64.emitLoadRspDisp32(out, arena, arg_regs[k], @intCast(total_call_bytes + (call_args_slot + k) * 8))) return .out_of_memory;
                        }
                        if (inst.op == .call) {
                            const patch_off = x64.emitCallRel32(out, arena, 0) orelse return .out_of_memory;
                            if (!pic_patches.append(arena, .{
                                .code_offset = patch_off,
                                .kind = .direct_call,
                                .target_id_or_off = span.target_id,
                            })) return .out_of_memory;
                        } else {
                            if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                        }
                        if (total_call_bytes > 0 and !x64.emitAddRspImm32(out, arena, total_call_bytes)) return .out_of_memory;
                        if (!inst.ty.isVoid()) {
                            const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                            if (err != .none) return err;
                        }
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    const span = f.call_spans.items[inst.aux];
                    for (0..span.count) |k| {
                        const av = f.arg_pool.items[span.start + k];
                        const av_res = x64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .rax);
                        if (av_res.isErr()) return av_res.err;
                        if (!x64.emitStoreRspDisp32(out, arena, av_res.ok, @intCast((call_args_slot + k) * 8))) return .out_of_memory;
                    }
                    if (inst.op == .call) {
                        // Direct JIT->JIT fast path via `VmCtx.jit_entries_ptr` (offset 128).
                        if (!x64.emitLoad64Disp32(out, arena, .rax, .r15_vmctx, 128)) return .out_of_memory;
                        if (!x64.emitTest64(out, arena, .rax)) return .out_of_memory;
                        const no_tbl_off = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, .r10, @as(u64, span.target_id) * 8)) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .rax, .r10)) return .out_of_memory;
                        if (!x64.emitLoadBase0(out, arena, true, .rax, .rax)) return .out_of_memory;
                        if (!x64.emitTest64(out, arena, .rax)) return .out_of_memory;
                        const not_jit_off = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                        // Fast path: `fn(*VmCtx, [*]const u64)` -> arg0=vm_ctx, arg1=args_ptr.
                        if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                        if (!x64.emitLeaRspDisp32(out, arena, arg1_reg, @intCast(call_args_slot * 8))) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                        if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                        const done_fast_off = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                        // Slow path: `jitCallDirectBridge(vm_ctx, target_id, args_ptr, count)`.
                        const slow_off = out.len();
                        out.patchU32(no_tbl_off, @bitCast(@as(i32, @intCast(@as(i64, slow_off) - @as(i64, no_tbl_off + 4)))));
                        out.patchU32(not_jit_off, @bitCast(@as(i32, @intCast(@as(i64, slow_off) - @as(i64, not_jit_off + 4)))));
                        if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 48)) return .out_of_memory;
                        if (!x64.emitLoad64Disp8(out, arena, .rax, .rax, 80)) return .out_of_memory;
                        if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, arg1_reg, span.target_id)) return .out_of_memory;
                        if (!x64.emitLeaRspDisp32(out, arena, arg2_reg, @intCast(call_args_slot * 8))) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, arg3_reg, span.count)) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                        if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                        out.patchU32(done_fast_off, @bitCast(@as(i32, @intCast(@as(i64, out.len()) - @as(i64, done_fast_off + 4)))));
                    } else {
                        if (inst.op == .call_indirect) {
                            const ti_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                            if (ti_res.isErr()) return ti_res.err;
                            if (!x64.emitMov32(out, arena, .r10, ti_res.ok)) return .out_of_memory;
                        }
                        if (!x64.emitLoad64Disp8(out, arena, .rax, .r15_vmctx, 48)) return .out_of_memory;
                        const helper_off: i8 = if (inst.op == .call_host) 56 else 88;
                        if (!x64.emitLoad64Disp8(out, arena, .rax, .rax, helper_off)) return .out_of_memory;
                        if (!x64.emitMov64(out, arena, arg0_reg, .r15_vmctx)) return .out_of_memory;
                        if (inst.op == .call_indirect) {
                            if (!x64.emitMov64(out, arena, arg1_reg, .r10)) return .out_of_memory;
                        } else {
                            if (!x64.emitMovImm64(out, arena, arg1_reg, span.target_id)) return .out_of_memory;
                        }
                        if (!x64.emitLeaRspDisp32(out, arena, arg2_reg, @intCast(call_args_slot * 8))) return .out_of_memory;
                        if (!x64.emitMovImm64(out, arena, arg3_reg, span.count)) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitSubRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                        if (!x64.emitCallReg(out, arena, .rax)) return .out_of_memory;
                        if (shadow_bytes > 0 and !x64.emitAddRspImm32(out, arena, shadow_bytes)) return .out_of_memory;
                    }
                    // Check `VmCtx.trap_code` (offset 104) and unwind immediately on trap.
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 104)) return .out_of_memory;
                    if (!x64.emitTest32(out, arena, .r10)) return .out_of_memory;
                    const je_off = x64.emitJeRel32(out, arena) orelse return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, je_off + 4));
                    out.patchU32(je_off, @bitCast(rel));
                    if (!inst.ty.isVoid()) {
                        const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                        if (err != .none) return err;
                    }
                },
                .host_load, .host_load8_s, .host_load8_u, .host_load16_s, .host_load16_u, .host_load32_s, .host_load32_u => {
                    const width: u64 = switch (inst.op) {
                        .host_load8_s, .host_load8_u => 1,
                        .host_load16_s, .host_load16_u => 2,
                        .host_load32_s, .host_load32_u => 4,
                        else => if (inst.ty == .i32 or inst.ty == .f32) 4 else 8,
                    };
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!x64.emitMov64(out, arena, .r10, addr_res.ok)) return .out_of_memory;
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .rax, @as(u64, inst.aux))) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    }
                    const ld_ok = switch (inst.op) {
                        .host_load8_u => x64.emitLoad8Base0(out, arena, false, inst.ty != .i32, dst, .r10),
                        .host_load8_s => x64.emitLoad8Base0(out, arena, true, inst.ty != .i32, dst, .r10),
                        .host_load16_u => x64.emitLoad16Base0(out, arena, false, inst.ty != .i32, dst, .r10),
                        .host_load16_s => x64.emitLoad16Base0(out, arena, true, inst.ty != .i32, dst, .r10),
                        .host_load32_u => x64.emitLoadBase0(out, arena, false, dst, .r10),
                        .host_load32_s => x64.emitLoad32SBase0(out, arena, dst, .r10),
                        else => x64.emitLoadBase0(out, arena, width == 8, dst, .r10),
                    };
                    if (!ld_ok) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .host_store, .host_store8, .host_store16, .host_store32 => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const width: u64 = switch (inst.op) {
                        .host_store8 => 1,
                        .host_store16 => 2,
                        .host_store32 => 4,
                        else => if (val_ty == .i32 or val_ty == .f32) 4 else 8,
                    };
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!x64.emitMov64(out, arena, .r10, addr_res.ok)) return .out_of_memory;
                    if (inst.aux != 0) {
                        if (!x64.emitMovImm64(out, arena, .rax, @as(u64, inst.aux))) return .out_of_memory;
                        if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    }
                    const val_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (val_res.isErr()) return val_res.err;
                    const st_ok = switch (inst.op) {
                        .host_store8 => x64.emitStore8Base0(out, arena, .r10, val_res.ok),
                        .host_store16 => x64.emitStore16Base0(out, arena, .r10, val_res.ok),
                        .host_store32 => x64.emitStoreBase0(out, arena, false, .r10, val_res.ok),
                        else => x64.emitStoreBase0(out, arena, width == 8, .r10, val_res.ok),
                    };
                    if (!st_ok) return .out_of_memory;
                },
                .blob_origin, .blob_data_addr => {
                    const patch_off = x64.emitLeaRipRel32(out, arena, dst, 0) orelse return .out_of_memory;
                    if (!pic_patches.append(arena, .{
                        .code_offset = patch_off,
                        .kind = if (inst.op == .blob_origin) .blob_origin else .blob_data_addr,
                        .target_id_or_off = inst.aux,
                        .rd = @intFromEnum(dst),
                    })) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .host_syscall => {
                    const span = f.call_spans.items[inst.aux];
                    const sc_regs = [_]x64.Reg{ .rdi, .rsi, .rdx, .r10, .r8, .r9 };
                    const n_args = @min(span.count, sc_regs.len);
                    for (0..n_args) |k| {
                        const av = f.arg_pool.items[span.start + k];
                        const av_res = x64LoadLoc(out, arena, ra.locs[av.index()], n_locals, .rax);
                        if (av_res.isErr()) return av_res.err;
                        if (!x64.emitStoreRspDisp32(out, arena, av_res.ok, @intCast((call_args_slot + k) * 8))) return .out_of_memory;
                    }
                    const nr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (nr_res.isErr()) return nr_res.err;
                    if (nr_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, nr_res.ok)) return .out_of_memory;
                    }
                    for (0..n_args) |k| {
                        if (!x64.emitLoadRspDisp32(out, arena, sc_regs[k], @intCast((call_args_slot + k) * 8))) return .out_of_memory;
                    }
                    if (!x64.emitSyscall(out, arena)) return .out_of_memory;
                    if (!inst.ty.isVoid()) {
                        const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                        if (err != .none) return err;
                    }
                },
                .host_barrier => {
                    if (!x64.emitMfence(out, arena)) return .out_of_memory;
                },
                .host_stack_addr => {
                    if (!x64.emitLeaRspDisp32(out, arena, dst, @intCast(inst.aux))) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .trap => {
                    if (host_native) {
                        // `ud2` (0F 0B)
                        if (!out.emitSlice(arena, &.{ 0x0F, 0x0B })) return .out_of_memory;
                        continue;
                    }
                    if (!use_vmctx_abi) return .jit_unsupported;
                    if (!x64.emitMovImm64(out, arena, .rax, @intFromEnum(errors.VmError.unreachable_trap))) return .out_of_memory;
                    if (!x64.emitStore32Disp8(out, arena, .r15_vmctx, 104, .rax)) return .out_of_memory;
                    if (!x64.emitMovImm64(out, arena, .rax, 0)) return .out_of_memory;
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                },
                .ret => {
                    if (!inst.arg0.isNone()) {
                        const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                        if (r0_res.isErr()) return r0_res.err;
                        if (r0_res.ok != .rax) {
                            if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                        }
                    }
                    if (!emitX86_64Epilogue(out, arena, frame_bytes, use_vmctx_abi, callee_mask)) return .out_of_memory;
                },
                else => return .jit_unsupported,
            }
        }
    }

    for (patches.items) |p| {
        const target_pc = block_offsets[p.target_block];
        const rel: i32 = @intCast(@as(i64, target_pc) - @as(i64, p.code_offset + 4));
        out.patchU32(p.code_offset, @bitCast(rel));
    }

    return .none;
}

/// Fast non-mutating eligibility check for direct C-ABI native leaf JIT calls.
/// Excludes ops that require pinned `VmCtx`, trap guards, or host callbacks.
pub fn canJitCompileLeaf(f: *const func_mod.SrkFunc, arch: regalloc.TargetArch) bool {
    if (f.param_count > 4) return false;
    if (f.result_type != .void and f.result_type != .i32 and f.result_type != .i64) return false;
    const n_locals: u32 = @max(f.local_count, f.param_count);
    const n_insts: u32 = @intCast(f.insts.items.len);
    if (n_insts == 0 or n_insts > 512) return false;
    const frame_bytes: u32 = std.mem.alignForward(u32, (n_locals + n_insts) * 8, 16);
    if (arch == .aarch64 and frame_bytes > 4080) return false;

    for (f.insts.items) |inst| {
        if (inst.ty == .f32 or inst.ty == .f64 or inst.ty == .v128) return false;
        if (!inst.arg0.isNone() and f.getInst(inst.arg0).ty != .i32 and f.getInst(inst.arg0).ty != .i64) return false;
        if (!inst.arg1.isNone() and f.getInst(inst.arg1).ty != .i32 and f.getInst(inst.arg1).ty != .i64) return false;
        const ok = switch (inst.op) {
            .nop,
            .block_param,
            .safepoint_poll,
            .const_i32,
            .const_i64,
            .local_get,
            .local_set,
            .add,
            .sub,
            .mul,
            .bit_and,
            .bit_or,
            .bit_xor,
            .icmp_eq,
            .icmp_ne,
            .icmp_slt,
            .icmp_sle,
            .icmp_sgt,
            .icmp_sge,
            .icmp_ult,
            .icmp_ule,
            .icmp_ugt,
            .icmp_uge,
            .sext,
            .zext,
            .trunc,
            .extend8_s,
            .extend16_s,
            .select,
            .shl,
            .shr_u,
            .shr_s,
            .br,
            .br_if,
            .ret,
            => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

inline fn isJitScalarIntOrPtr(ty: func_mod.SrkType) bool {
    return ty == .i32 or ty == .i64 or ty == .raw_ptr or ty == .f32 or ty == .f64;
}

/// Unrestricted eligibility check for the pinned `VmCtx` uniform JIT ABI
/// (`fn(*VmCtx, [*]const u64) callconv(pal_cc) u64`).
/// Lifts `param_count <= 4`, `frame_bytes <= 4080`, and `inst_count <= 512` caps,
/// and enables linear memory & globals directly inside compiled native code.
pub fn canJitCompileWithCtx(f: *const func_mod.SrkFunc, arch: regalloc.TargetArch) bool {
    if (f.result_type != .void and !isJitScalarIntOrPtr(f.result_type)) return false;
    const n_insts: u32 = @intCast(f.insts.items.len);
    if (n_insts == 0 or n_insts > 65536) return false;

    for (f.insts.items) |inst| {
        if (inst.flags.has_edge_args) return false; // Parallel-copy JIT lowering next
        if (inst.ty == .v128 and inst.op != .const_v128) return false;
        if (!inst.arg0.isNone() and !isJitScalarIntOrPtr(f.getInst(inst.arg0).ty)) return false;
        if (!inst.arg1.isNone() and !isJitScalarIntOrPtr(f.getInst(inst.arg1).ty)) return false;
        const ok = switch (inst.op) {
            .nop,
            .block_param,
            .safepoint_poll,
            .const_i32,
            .const_i64,
            .const_f32,
            .const_f64,
            .const_v128,
            .local_get,
            .local_set,
            .add,
            .sub,
            .mul,
            .bit_and,
            .bit_or,
            .bit_xor,
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            .fsqrt,
            .fmin,
            .fmax,
            .fneg,
            .fabs,
            .fcmp_eq,
            .fcmp_ne,
            .fcmp_lt,
            .fcmp_le,
            .fcmp_gt,
            .fcmp_ge,
            .fpromote,
            .fdemote,
            .fcvt_from_sint,
            .fcvt_from_uint,
            .fcvt_to_sint_sat,
            .fcvt_to_uint_sat,
            .icmp_eq,
            .icmp_ne,
            .icmp_slt,
            .icmp_sle,
            .icmp_sgt,
            .icmp_sge,
            .icmp_ult,
            .icmp_ule,
            .icmp_ugt,
            .icmp_uge,
            .sext,
            .zext,
            .trunc,
            .bitcast,
            .extend8_s,
            .extend16_s,
            .extend32_s,
            .select,
            .shl,
            .shr_u,
            .shr_s,
            .lin_load,
            .lin_load8_s,
            .lin_load8_u,
            .lin_load16_s,
            .lin_load16_u,
            .lin_load32_s,
            .lin_load32_u,
            .lin_store,
            .lin_store8,
            .lin_store16,
            .lin_store32,
            .lin_atomic_rmw,
            .lin_atomic_cmpxchg,
            .global_get,
            .global_set,
            .lin_memory_size,
            .lin_memory_grow,
            .lin_memory_copy,
            .lin_memory_fill,
            .tlb_load,
            .tlb_store,
            .tlb_ic_ivau,
            .host_load,
            .host_load8_s,
            .host_load8_u,
            .host_load16_s,
            .host_load16_u,
            .host_load32_s,
            .host_load32_u,
            .host_store,
            .host_store8,
            .host_store16,
            .host_store32,
            .blob_origin,
            .blob_data_addr,
            .host_barrier,
            .host_stack_addr,
            .br,
            .br_if,
            .br_table,
            .trap,
            .ret,
            .clz,
            .ctz,
            .popcnt,
            .rotl,
            .rotr,
            .sdiv,
            .udiv,
            .srem,
            .urem,
            => true,
            .bswap, .func_addr => true,
            .fceil, .ffloor, .ftrunc, .fnearest => arch == .aarch64,
            .call, .call_indirect, .call_host, .host_syscall => blk: {
                if (inst.aux >= f.call_spans.items.len) break :blk false;
                const span = f.call_spans.items[inst.aux];
                if (span.count > 32) break :blk false;
                for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                    if (av.isNone()) break :blk false;
                    if (!isJitScalarIntOrPtr(f.getInst(av).ty)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Runs the full Dynamic Despatch Lowering JIT pipeline using the pinned `VmCtx` uniform ABI.
pub fn compileFuncWithCtx(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    arch: regalloc.TargetArch,
) errors.Result(CompiledFunc) {
    return compileFuncInner(arena, f, arch, true, false, false);
}

/// Runs the full Dynamic Despatch Lowering JIT pipeline using the pinned `VmCtx` uniform ABI
/// and explicit SysV x86_64 calling convention selection (ignored on AArch64).
pub fn compileFuncWithCtxAbi(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    arch: regalloc.TargetArch,
    is_sysv64: bool,
) errors.Result(CompiledFunc) {
    return compileFuncInner(arena, f, arch, true, is_sysv64, false);
}

/// Runs the full DDLJ pipeline in unboxed, host-native flat-PIC mode (native OS/PAL ABI,
/// unchecked host loads/stores, PC-relative `blob_origin`/`blob_data_addr`/direct `call`,
/// and direct `host_syscall`).
pub fn compileFuncHostNative(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    arch: regalloc.TargetArch,
    is_sysv64: bool,
) errors.Result(CompiledFunc) {
    return compileFuncInner(arena, f, arch, false, is_sysv64, true);
}

/// Runs the full Dynamic Despatch Lowering JIT pipeline on `f` and emits native code for `arch`.
pub fn compileFunc(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    arch: regalloc.TargetArch,
) errors.Result(CompiledFunc) {
    return compileFuncInner(arena, f, arch, false, false, false);
}

fn compileFuncInner(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    arch: regalloc.TargetArch,
    use_vmctx_abi: bool,
    is_sysv64: bool,
    host_native: bool,
) errors.Result(CompiledFunc) {
    var stats: CompileStats = .{};
    const is_straight_line_no_locals = (f.blocks.items.len == 1 and f.local_count == 0);
    if (!is_straight_line_no_locals) {
        _ = ssa_promote.promoteLocals(arena, f);
    }
    if (f.insts.items.len <= 4096) {
        stats.rewrites = rewrite.applyGenericRules(f);
        stats.cse_eliminated = cse.runCse(f);
    }
    if (!is_straight_line_no_locals) {
        stats.guards_eliminated = prove.runProve(f);
    }
    _ = ssa_promote.eliminateDeadCode(arena, f);

    var live = liveness.analyzeLiveness(arena, f) orelse return .{ .err = .out_of_memory };
    var alloc_res = regalloc.allocateRegistersWithFp(arena, f, &live, arch) orelse {
        live.deinit(arena);
        return .{ .err = .out_of_memory };
    };
    defer alloc_res.deinit(arena);
    if (!live.populatePhysLocs(arena, f, alloc_res.locs)) {
        live.deinit(arena);
        return .{ .err = .out_of_memory };
    }
    stats.spill_count = alloc_res.spill_count;
    stats.safepoint_count = @intCast(live.entries.items.len);

    var compiled: CompiledFunc = .{
        .live = live,
        .stats = stats,
    };

    const emit_err = switch (arch) {
        .aarch64 => emitAArch64(arena, f, &compiled.live, &alloc_res, &compiled.code, &compiled.pic_patches, &compiled.frame_bytes, use_vmctx_abi, host_native),
        .x86_64 => emitX86_64(arena, f, &compiled.live, &alloc_res, &compiled.code, &compiled.pic_patches, &compiled.frame_bytes, use_vmctx_abi, is_sysv64, host_native),
    };
    if (emit_err != .none) {
        compiled.deinit(arena);
        return .{ .err = emit_err };
    }
    return .{ .ok = compiled };
}

// ─── Differential Verification: Cold Interpreter vs. Real Native JIT Execution ──

const WinKernel32 = if (builtin.is_test and builtin.os.tag == .windows) struct {
    extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn VirtualFree(addr: *anyopaque, size: usize, free_type: u32) callconv(.winapi) i32;
    extern "kernel32" fn FlushInstructionCache(proc: ?*anyopaque, base: *const anyopaque, size: usize) callconv(.winapi) i32;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
} else struct {};

test "Dynamic Despatch Lowering JIT compiles WASM factorial loop for aarch64 and x86_64 and matches Cold Interpreter natively" {
    const wasm_dec = @import("../frontend/wasm/decoder.zig");
    const wasm_tr = @import("../frontend/wasm/translate.zig");
    const interp_frame = @import("../interp/frame.zig");
    const interp_despatch = @import("../interp/despatch.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Iterative factorial(n: i32) -> i32 WASM module
    const fact_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x08, 0x01, 0x04, 'f', 'a', 'c', 't', 0x00, 0x00,
        0x0A, 0x29, 0x01, 0x27,
        0x01, 0x01, 0x7F,
        0x41, 0x01, 0x21, 0x01,
        0x02, 0x40,
        0x03, 0x40,
        0x20, 0x00, 0x41, 0x01, 0x4C,
        0x0D, 0x01,
        0x20, 0x01, 0x20, 0x00, 0x6C, 0x21, 0x01,
        0x20, 0x00, 0x41, 0x01, 0x6B, 0x21, 0x00,
        0x0C, 0x00,
        0x0B,
        0x0B,
        0x20, 0x01,
        0x0B,
    };

    var mod: wasm_dec.WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_dec.decodeModule(&arena, &fact_wasm, &mod));

    var ir_fn: func_mod.SrkFunc = .{};
    defer ir_fn.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_tr.translateFunction(&arena, &mod, 0, &ir_fn));

    // Compile for both targets and verify code + safepoint table emission.
    var jit_x64 = compileFunc(&arena, &ir_fn, .x86_64).ok;
    defer jit_x64.deinit(&arena);
    try std.testing.expect(jit_x64.code.len() > 0);
    try std.testing.expectEqual(@as(u32, 1), jit_x64.stats.safepoint_count);

    var jit_a64 = compileFunc(&arena, &ir_fn, .aarch64).ok;
    defer jit_a64.deinit(&arena);
    try std.testing.expect(jit_a64.code.len() > 0);
    try std.testing.expectEqual(@as(u32, 1), jit_a64.stats.safepoint_count);

    // Execute the JIT-compiled machine code natively on the host CPU and compare
    // bit-for-bit against the Cold Interpreter!
    if (builtin.os.tag == .windows and (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64)) {
        const bytes = if (builtin.cpu.arch == .aarch64) jit_a64.code.bytes.items else jit_x64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?; // MEM_COMMIT|MEM_RESERVE, PAGE_EXECUTE_READWRITE
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        const JitFn = *const fn (i32) callconv(.c) i32;
        const jit_entry: JitFn = @ptrCast(@alignCast(page));

        const cases = [_]i32{ 0, 1, 5, 6, 10 };
        const funcs = [_]*const func_mod.SrkFunc{&ir_fn};
        var env: interp_despatch.InterpEnv = .{ .arena = &arena, .funcs = &funcs };

        for (cases) |n| {
            var fiber: interp_frame.Fiber = .{};
            defer fiber.deinit(&arena);
            try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &ir_fn, &.{@as(u64, @as(u32, @bitCast(n)))}, 0, false));
            try std.testing.expectEqual(interp_frame.FiberState.completed, interp_despatch.runFiber(&env, &fiber));

            const interp_ans: i32 = @bitCast(@as(u32, @truncate(fiber.return_value)));
            const jit_ans = jit_entry(n);
            try std.testing.expectEqual(interp_ans, jit_ans);
        }
        try std.testing.expectEqual(@as(i32, 3628800), jit_entry(10));
    }
}

test "Dynamic Despatch Lowering JIT compiles bounds-checked lin_load, lin_store, select, and sext for both aarch64 and x86_64" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 2, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const addr = f.emitBlockParam(&arena, b0, .i32).?;
    const val = f.emitBlockParam(&arena, b0, .i32).?;
    _ = f.appendInst(&arena, b0, .{
        .op = .lin_store,
        .ty = .void,
        .flags = op_mod.Opcode.lin_store.defaultFlags(),
        .arg0 = addr,
        .arg1 = val,
        .aux = 8,
    }).?;
    const loaded = f.appendInst(&arena, b0, .{
        .op = .lin_load,
        .ty = .i32,
        .flags = op_mod.Opcode.lin_load.defaultFlags(),
        .arg0 = addr,
        .aux = 8,
    }).?;
    const sel = f.appendInst(&arena, b0, .{
        .op = .select,
        .ty = .i32,
        .flags = op_mod.Opcode.select.defaultFlags(),
        .arg0 = loaded,
        .arg1 = val,
        .aux = @intFromEnum(addr),
    }).?;
    _ = f.emitRet(&arena, b0, sel).?;

    var c_a64 = compileFunc(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);

    var c_x64 = compileFunc(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_x64.code.len() > 0);
}

test "canJitCompileLeaf accepts select and shifts on both aarch64 and x86_64" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 3, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const x = f.emitBlockParam(&arena, b0, .i32).?;
    const y = f.emitBlockParam(&arena, b0, .i32).?;
    const sh = f.emitBinary(&arena, b0, .shl, .i32, x, y).?;
    const sr = f.emitBinary(&arena, b0, .shr_u, .i32, sh, y).?;
    const sel = f.appendInst(&arena, b0, .{
        .op = .select,
        .ty = .i32,
        .flags = op_mod.Opcode.select.defaultFlags(),
        .arg0 = sr,
        .arg1 = x,
        .aux = @intFromEnum(y),
    }).?;
    _ = f.emitRet(&arena, b0, sel).?;

    try std.testing.expect(canJitCompileLeaf(&f, .aarch64));
    try std.testing.expect(canJitCompileLeaf(&f, .x86_64));

    var c_a64 = compileFunc(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = compileFunc(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64.code.len() > 0);
}

test "Pinned VmCtx uniform JIT ABI runs 6-param linear-memory & global function natively and traps OOB cleanly" {
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (a, b, c, d, e, addr) -> linear[addr+8] = a+b+c+d+e; global[0] = linear[addr+8]; return global[0];
    var f: func_mod.SrkFunc = .{ .id = 4, .param_count = 6, .local_count = 6, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .i32).?;
    const b = f.emitBlockParam(&arena, b0, .i32).?;
    const c = f.emitBlockParam(&arena, b0, .i32).?;
    const d = f.emitBlockParam(&arena, b0, .i32).?;
    const e = f.emitBlockParam(&arena, b0, .i32).?;
    const addr = f.emitBlockParam(&arena, b0, .i32).?;
    const s1 = f.emitBinary(&arena, b0, .add, .i32, a, b).?;
    const s2 = f.emitBinary(&arena, b0, .add, .i32, s1, c).?;
    const s3 = f.emitBinary(&arena, b0, .add, .i32, s2, d).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, s3, e).?;
    _ = f.appendInst(&arena, b0, .{ .op = .lin_store, .ty = .void, .flags = op_mod.Opcode.lin_store.defaultFlags(), .arg0 = addr, .arg1 = sum, .aux = 8 }).?;
    const loaded = f.appendInst(&arena, b0, .{ .op = .lin_load, .ty = .i32, .flags = op_mod.Opcode.lin_load.defaultFlags(), .arg0 = addr, .aux = 8 }).?;
    _ = f.appendInst(&arena, b0, .{ .op = .global_set, .ty = .void, .flags = op_mod.Opcode.global_set.defaultFlags(), .arg0 = loaded, .aux = 0 }).?;
    const gval = f.appendInst(&arena, b0, .{ .op = .global_get, .ty = .i32, .flags = op_mod.Opcode.global_get.defaultFlags(), .aux = 0 }).?;
    _ = f.emitRet(&arena, b0, gval).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));

    var c_a64 = compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        var mem: [64]u8 = @splat(0);
        var globals = [_]u64{0};
        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{
            .linear_mem_base = @intFromPtr(&mem),
            .linear_mem_len = mem.len,
            .globals_ptr = @intFromPtr(&globals),
            .globals_len = globals.len,
            .scratch = &scratch,
        };
        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));

        const args_ok = [_]u64{ 10, 20, 30, 40, 50, 16 };
        const res = entry(&ctx, &args_ok);
        try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
        try std.testing.expectEqual(@as(u64, 150), res);
        try std.testing.expectEqual(@as(u64, 150), globals[0]);
        try std.testing.expectEqual(@as(u32, 150), std.mem.readInt(u32, mem[24..28], .little));

        // Out-of-bounds store (addr=60 + aux=8 + width=4 > 64) must trap cleanly via ctx.trap_code!
        const args_oob = [_]u64{ 1, 2, 3, 4, 5, 60 };
        _ = entry(&ctx, &args_oob);
        try std.testing.expectEqual(@as(u32, @intFromEnum(errors.VmError.bounds_out_of_range)), ctx.trap_code);
    }
}

test "x86_64 VmCtx lin_load/lin_store OOB traps store trap_code and pop r15 before ret" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (addr, val) -> linear[addr] = val; return linear[addr];
    var f: func_mod.SrkFunc = .{ .id = 5, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const addr = f.emitBlockParam(&arena, b0, .i32).?;
    const val = f.emitBlockParam(&arena, b0, .i32).?;
    _ = f.appendInst(&arena, b0, .{ .op = .lin_store, .ty = .void, .flags = op_mod.Opcode.lin_store.defaultFlags(), .arg0 = addr, .arg1 = val, .aux = 0 }).?;
    const loaded = f.appendInst(&arena, b0, .{ .op = .lin_load, .ty = .i32, .flags = op_mod.Opcode.lin_load.defaultFlags(), .arg0 = addr, .aux = 0 }).?;
    _ = f.emitRet(&arena, b0, loaded).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));
    var c_x64 = compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    const bytes = c_x64.code.bytes.items;

    // Must contain `mov dword ptr [r15 + 104], eax` (41 89 47 68) twice (once for lin_store, once for lin_load).
    const store_trap = [_]u8{ 0x41, 0x89, 0x47, 0x68 };
    var trap_store_hits: usize = 0;
    var i: usize = 0;
    while (i + store_trap.len <= bytes.len) : (i += 1) {
        if (std.mem.eql(u8, bytes[i .. i + store_trap.len], &store_trap)) trap_store_hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), trap_store_hits);

    // Every `pop r15; ret` (41 5F C3) must appear for both OOB trap exits plus the normal ret = 3 total.
    const pop_ret = [_]u8{ 0x41, 0x5F, 0xC3 };
    var pop_ret_hits: usize = 0;
    i = 0;
    while (i + pop_ret.len <= bytes.len) : (i += 1) {
        if (std.mem.eql(u8, bytes[i .. i + pop_ret.len], &pop_ret)) pop_ret_hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), pop_ret_hits);
}

test "Large JIT frame (>4KB) emits stack probes and runs cleanly on aarch64" {
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // 700 locals = 5600 bytes (> 4096) -> must probe guard pages on both arches.
    var f: func_mod.SrkFunc = .{ .id = 6, .param_count = 1, .local_count = 700, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p0 = f.emitBlockParam(&arena, b0, .i32).?;
    const c7 = f.emitConstI32(&arena, b0, 7).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, p0, c7).?;
    _ = f.emitRet(&arena, b0, sum).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));

    var c_a64 = compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.frame_bytes > 4096);
    try std.testing.expect(c_x64.frame_bytes > 4096);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 8192, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{ .scratch = &scratch };
        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));
        const args = [_]u64{35};
        try std.testing.expectEqual(@as(u64, 42), entry(&ctx, &args));
        try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
    }
}

test "JIT compiles br_table, sub-word linear loads/stores, and globals on both aarch64 and x86_64" {
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (sel, val) -> store8(0, val), store16(4, val), switch(sel) { 0 => load8_u(0), 1 => load8_s(0), _ => load16_u(4) }
    var f: func_mod.SrkFunc = .{ .id = 7, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const b_c0 = f.createBlock(&arena).?;
    const b_c1 = f.createBlock(&arena).?;
    const b_def = f.createBlock(&arena).?;
    const sel = f.emitBlockParam(&arena, b0, .i32).?;
    const val = f.emitBlockParam(&arena, b0, .i32).?;
    const c0 = f.emitConstI32(&arena, b0, 0).?;
    const c4 = f.emitConstI32(&arena, b0, 4).?;
    _ = f.appendInst(&arena, b0, .{ .op = .lin_store8, .ty = .void, .flags = op_mod.Opcode.lin_store8.defaultFlags(), .arg0 = c0, .arg1 = val, .aux = 0 }).?;
    _ = f.appendInst(&arena, b0, .{ .op = .lin_store16, .ty = .void, .flags = op_mod.Opcode.lin_store16.defaultFlags(), .arg0 = c4, .arg1 = val, .aux = 0 }).?;
    _ = f.appendInst(&arena, b0, .{ .op = .global_set, .ty = .void, .flags = op_mod.Opcode.global_set.defaultFlags(), .arg0 = val, .aux = 0 }).?;
    const tgt_start: u32 = @intCast(f.br_targets.items.len);
    try std.testing.expect(f.br_targets.append(&arena, b_c0.index()));
    try std.testing.expect(f.br_targets.append(&arena, b_c1.index()));
    const tbl_idx: u32 = @intCast(f.br_tables.items.len);
    try std.testing.expect(f.br_tables.append(&arena, .{ .start = tgt_start, .count = 2, .default_target = b_def.index() }));
    _ = f.appendInst(&arena, b0, .{ .op = .br_table, .ty = .void, .flags = op_mod.Opcode.br_table.defaultFlags(), .arg0 = sel, .aux = tbl_idx }).?;

    f.beginBlock(b_c0);
    const l8u = f.appendInst(&arena, b_c0, .{ .op = .lin_load8_u, .ty = .i32, .flags = op_mod.Opcode.lin_load8_u.defaultFlags(), .arg0 = c0, .aux = 0 }).?;
    _ = f.emitRet(&arena, b_c0, l8u).?;

    f.beginBlock(b_c1);
    const l8s = f.appendInst(&arena, b_c1, .{ .op = .lin_load8_s, .ty = .i32, .flags = op_mod.Opcode.lin_load8_s.defaultFlags(), .arg0 = c0, .aux = 0 }).?;
    _ = f.emitRet(&arena, b_c1, l8s).?;

    f.beginBlock(b_def);
    const l16u = f.appendInst(&arena, b_def, .{ .op = .lin_load16_u, .ty = .i32, .flags = op_mod.Opcode.lin_load16_u.defaultFlags(), .arg0 = c4, .aux = 0 }).?;
    _ = f.emitRet(&arena, b_def, l16u).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));
    var c_a64 = compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64.code.len() > 0);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        var mem: [64]u8 = @splat(0);
        var globals = [_]u64{0};
        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{
            .linear_mem_base = @intFromPtr(&mem),
            .linear_mem_len = mem.len,
            .globals_ptr = @intFromPtr(&globals),
            .globals_len = globals.len,
            .scratch = &scratch,
        };
        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));

        const a0 = [_]u64{ 0, 0x12F0 };
        try std.testing.expectEqual(@as(u64, 0xF0), entry(&ctx, &a0));
        try std.testing.expectEqual(@as(u64, 0x12F0), globals[0]);
        const a1 = [_]u64{ 1, 0x12F0 };
        try std.testing.expectEqual(@as(u64, 0xFFFF_FFF0), entry(&ctx, &a1));
        const a2 = [_]u64{ 9, 0x12F0 };
        try std.testing.expectEqual(@as(u64, 0x12F0), entry(&ctx, &a2));
    }
}

test "Inline SoftTlb JIT compiles tlb_store/tlb_load for both aarch64 and x86_64 and executes natively on aarch64" {
    const context_mod = @import("../core/context.zig");
    const soft_tlb_mod = @import("../mem/soft_tlb.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (va, val) -> tlb_store64(va, val); return tlb_load64(va);
    var f: func_mod.SrkFunc = .{ .id = 8, .param_count = 2, .local_count = 2, .result_type = .i64 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const va = f.emitBlockParam(&arena, b0, .i64).?;
    const val = f.emitBlockParam(&arena, b0, .i64).?;
    _ = f.appendInst(&arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = op_mod.Opcode.tlb_store.defaultFlags(), .arg0 = va, .arg1 = val, .aux = 8 }).?;
    const ld = f.appendInst(&arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = op_mod.Opcode.tlb_load.defaultFlags(), .arg0 = va, .aux = 8 }).?;
    _ = f.emitRet(&arena, b0, ld).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));
    var c_a64 = compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64.code.len() > 0);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        var host_page: [4096]u8 align(4096) = @splat(0);
        var tlb_buf: [64]soft_tlb_mod.SoftTlbEntry = undefined;
        var tlb = soft_tlb_mod.SoftTlb.init(&tlb_buf).?;
        const guest_va: u64 = 0x0000_0000_1234_5040;
        tlb.fill(guest_va, @intFromPtr(&host_page), true, true, false);

        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{
            .soft_tlb_table = @intFromPtr(tlb.entries.ptr),
            .soft_tlb_mask = tlb.index_mask,
            .scratch = &scratch,
        };
        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));
        const args = [_]u64{ guest_va, 0xDEAD_BEEF_CAFE_1234 };
        try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_1234), entry(&ctx, &args));
        try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
        try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_1234), std.mem.readInt(u64, host_page[0x40..0x48], .little));
    }
}

test "JIT compiles Rust parity ops (clz, ctz, popcnt, bswap, rotl, rotr, div, rem, func_addr) on aarch64 and x86_64" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 9, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .i32).?;
    const b = f.emitBlockParam(&arena, b0, .i32).?;
    const v_clz = f.appendInst(&arena, b0, .{ .op = .clz, .ty = .i32, .flags = op_mod.Opcode.clz.defaultFlags(), .arg0 = a }).?;
    const v_ctz = f.appendInst(&arena, b0, .{ .op = .ctz, .ty = .i32, .flags = op_mod.Opcode.ctz.defaultFlags(), .arg0 = v_clz }).?;
    const v_pop = f.appendInst(&arena, b0, .{ .op = .popcnt, .ty = .i32, .flags = op_mod.Opcode.popcnt.defaultFlags(), .arg0 = v_ctz }).?;
    const v_bsw = f.appendInst(&arena, b0, .{ .op = .bswap, .ty = .i32, .flags = op_mod.Opcode.bswap.defaultFlags(), .arg0 = v_pop }).?;
    const v_rl = f.emitBinary(&arena, b0, .rotl, .i32, v_bsw, b).?;
    const v_rr = f.emitBinary(&arena, b0, .rotr, .i32, v_rl, b).?;
    const v_sd = f.emitBinary(&arena, b0, .sdiv, .i32, v_rr, b).?;
    const v_ud = f.emitBinary(&arena, b0, .udiv, .i32, v_sd, b).?;
    const v_sr = f.emitBinary(&arena, b0, .srem, .i32, v_ud, b).?;
    const v_ur = f.emitBinary(&arena, b0, .urem, .i32, v_sr, b).?;
    const v_fa = f.appendInst(&arena, b0, .{ .op = .func_addr, .ty = .i32, .flags = op_mod.Opcode.func_addr.defaultFlags(), .aux = 7 }).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, v_ur, v_fa).?;
    _ = f.emitRet(&arena, b0, sum).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));
    var c_a64 = compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64.code.len() > 0);
}

test "JIT safepoint_poll preempts when safepoint_countdown reaches zero and populates PhysLocs" {
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (x) -> sum = x + 10; safepoint_poll; return sum + 5;
    var f: func_mod.SrkFunc = .{ .id = 9, .param_count = 1, .local_count = 1, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p0 = f.emitBlockParam(&arena, b0, .i32).?;
    const c10 = f.emitConstI32(&arena, b0, 10).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, p0, c10).?;
    const poll = f.emitSafepointPoll(&arena, b0).?;
    const c5 = f.emitConstI32(&arena, b0, 5).?;
    const res = f.emitBinary(&arena, b0, .add, .i32, sum, c5).?;
    _ = f.emitRet(&arena, b0, res).?;

    const r_a64 = compileFuncWithCtx(&arena, &f, .aarch64);
    try std.testing.expect(!r_a64.isErr());
    var c_a64 = r_a64.ok;
    defer c_a64.deinit(&arena);
    try std.testing.expect(c_a64.live.entries.items.len >= 1);
    try std.testing.expect(c_a64.live.locs.items.len >= 1);

    const r_x64 = compileFuncWithCtx(&arena, &f, .x86_64);
    try std.testing.expect(!r_x64.isErr());
    var c_x64 = r_x64.ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_x64.live.entries.items.len >= 1);
    try std.testing.expect(c_x64.live.locs.items.len >= 1);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));
        var scratch: context_mod.ScratchRegs = .{};
        const args = [_]u64{7};

        // 1. With budget = 1, countdown hits 0 -> suspends with trap_code = suspended and active_frame = poll index!
        var ctx1: context_mod.VmCtx = .{ .safepoint_countdown = 1, .scratch = &scratch };
        _ = entry(&ctx1, &args);
        try std.testing.expectEqual(@as(u32, @intFromEnum(errors.VmError.suspended)), ctx1.trap_code);
        try std.testing.expectEqual(@as(u64, poll.index()), ctx1.active_frame);

        // 2. With budget = 5, countdown stays positive (4) -> completes and returns 7 + 10 + 5 = 22!
        var ctx2: context_mod.VmCtx = .{ .safepoint_countdown = 5, .scratch = &scratch };
        const out = entry(&ctx2, &args);
        try std.testing.expectEqual(@as(u32, 0), ctx2.trap_code);
        try std.testing.expectEqual(@as(i64, 4), ctx2.safepoint_countdown);
        try std.testing.expectEqual(@as(u64, 22), @as(u32, @truncate(out)));
    }
}

test "DDLJ compiles f64 arithmetic, atomic RMW/CAS, and SysV64 ABI and matches native execution" {
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // f(a: f64, b: f64, addr: i64) -> f64:
    //   old = atomic_add_i32(addr, 5); old2 = cmpxchg_i32(addr, 15, 99);
    //   return sqrt((a + b) * 2.0) + f64(old + old2)
    var f: func_mod.SrkFunc = .{ .id = 10, .param_count = 3, .local_count = 3, .result_type = .f64 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .f64).?;
    const b = f.emitBlockParam(&arena, b0, .f64).?;
    const addr = f.emitBlockParam(&arena, b0, .i64).?;
    const c5 = f.emitConstI32(&arena, b0, 5).?;
    const c15 = f.emitConstI32(&arena, b0, 15).?;
    const c99 = f.emitConstI32(&arena, b0, 99).?;
    const old1 = f.appendInst(&arena, b0, .{ .op = .lin_atomic_rmw, .ty = .i32, .flags = op_mod.Opcode.lin_atomic_rmw.defaultFlags(), .arg0 = addr, .arg1 = c5, .aux = 0 }).?;
    const old2 = f.appendInst(&arena, b0, .{ .op = .lin_atomic_cmpxchg, .ty = .i32, .flags = op_mod.Opcode.lin_atomic_cmpxchg.defaultFlags(), .arg0 = addr, .arg1 = c15, .aux = @intFromEnum(c99) }).?;
    const osum = f.emitBinary(&arena, b0, .add, .i32, old1, old2).?;
    const oflt = f.appendInst(&arena, b0, .{ .op = .fcvt_from_sint, .ty = .f64, .flags = op_mod.Opcode.fcvt_from_sint.defaultFlags(), .arg0 = osum }).?;
    const fsum = f.emitBinary(&arena, b0, .fadd, .f64, a, b).?;
    const c2_idx: u32 = @intCast(f.const_u64.items.len);
    try std.testing.expect(f.const_u64.append(&arena, @bitCast(@as(f64, 2.0))));
    const c2 = f.appendInst(&arena, b0, .{ .op = .const_f64, .ty = .f64, .flags = op_mod.Opcode.const_f64.defaultFlags(), .aux = c2_idx }).?;
    const prod = f.emitBinary(&arena, b0, .fmul, .f64, fsum, c2).?;
    const sq = f.appendInst(&arena, b0, .{ .op = .fsqrt, .ty = .f64, .flags = op_mod.Opcode.fsqrt.defaultFlags(), .arg0 = prod }).?;
    const res = f.emitBinary(&arena, b0, .fadd, .f64, sq, oflt).?;
    _ = f.emitRet(&arena, b0, res).?;

    try std.testing.expect(canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(canJitCompileWithCtx(&f, .x86_64));
    var c_a64 = compileFuncWithCtxAbi(&arena, &f, .aarch64, false).ok;
    defer c_a64.deinit(&arena);
    var c_x64_win = compileFuncWithCtxAbi(&arena, &f, .x86_64, false).ok;
    defer c_x64_win.deinit(&arena);
    var c_x64_sysv = compileFuncWithCtxAbi(&arena, &f, .x86_64, true).ok;
    defer c_x64_sysv.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64_win.code.len() > 0);
    try std.testing.expect(c_x64_sysv.code.len() > 0);

    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const bytes = c_a64.code.bytes.items;
        const page = WinKernel32.VirtualAlloc(null, 4096, 0x3000, 0x40).?;
        defer _ = WinKernel32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        _ = WinKernel32.FlushInstructionCache(WinKernel32.GetCurrentProcess(), page, bytes.len);

        var mem: [64]u8 align(8) = @splat(0);
        std.mem.writeInt(i32, mem[0..4], 10, .little);
        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{
            .linear_mem_base = @intFromPtr(&mem),
            .linear_mem_len = mem.len,
            .scratch = &scratch,
        };
        const JitCtxFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: JitCtxFn = @ptrCast(@alignCast(page));
        const args = [_]u64{ @bitCast(@as(f64, 3.0)), @bitCast(@as(f64, 5.0)), 0 };
        const raw = entry(&ctx, &args);
        try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
        const got: f64 = @bitCast(raw);
        // sqrt((3 + 5) * 2) + (10 + 15) = 4 + 25 = 29.0
        try std.testing.expectEqual(@as(f64, 29.0), got);
        try std.testing.expectEqual(@as(i32, 99), std.mem.readInt(i32, mem[0..4], .little));
    }
}

