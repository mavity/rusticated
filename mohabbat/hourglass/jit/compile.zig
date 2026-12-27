//! End-to-end Hot Optimizing JIT compiler (`compileFunc`).
//! Runs the Go-SSA-inspired optimization pipeline:
//!   `rewrite (generated from .rules) -> cse -> prove -> liveness -> regalloc -> emit`
//! emitting position-independent, zero-relocation machine code for `aarch64`
//! and `x86_64` alongside sorted `SafepointEntry` side-tables.

const builtin = @import("builtin");
const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../ir/func.zig");
const op_mod = @import("../ir/opcode.zig");
const safepoint = @import("../ir/safepoint.zig");
const codebuf = @import("../backend/codebuf.zig");
const a64 = @import("../backend/aarch64.zig");
const x64 = @import("../backend/x86_64.zig");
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

pub const CompiledFunc = struct {
    code: codebuf.CodeBuf = .{},
    live: liveness.LivenessInfo = .{},
    frame_bytes: u32 = 0,
    stats: CompileStats = .{},

    pub fn deinit(self: *CompiledFunc, arena: *arena_mod.PalArena) void {
        self.code.deinit(arena);
        self.live.deinit(arena);
    }

    pub fn safepointTable(self: *const CompiledFunc) safepoint.SafepointTable {
        return self.live.table();
    }
};

const BranchPatch = struct {
    code_offset: u32,
    target_block: u32,
    is_cond: bool,
    cond_reg: u8 = 0,
};

inline fn a64LoadLoc(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    loc: regalloc.ValueLoc,
    n_locals: u32,
    scratch: a64.Reg,
) errors.Result(a64.Reg) {
    if (loc.kind == .reg) return .{ .ok = @enumFromInt(loc.reg) };
    const slot: u12 = @intCast(n_locals + loc.spill_slot);
    if (!out.emitU32(arena, a64.encodeLdrUoff64(scratch, .sp_xzr, slot))) return .{ .err = .out_of_memory };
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
    const slot: u12 = @intCast(n_locals + loc.spill_slot);
    if (!out.emitU32(arena, a64.encodeStrUoff64(val_reg, .sp_xzr, slot))) return .out_of_memory;
    return .none;
}

fn emitAArch64(
    arena: *arena_mod.PalArena,
    f: *const func_mod.IrFunc,
    live: *liveness.LivenessInfo,
    ra: *const regalloc.RegAllocResult,
    out: *codebuf.CodeBuf,
    frame_bytes_out: *u32,
) errors.VmError {
    const n_locals: u32 = @max(f.local_count, f.param_count);
    const total_slots = n_locals + ra.spill_count;
    const frame_bytes: u32 = std.mem.alignForward(u32, total_slots * 8, 16);
    if (frame_bytes > 4080) return .jit_compile_failed;
    frame_bytes_out.* = frame_bytes;

    // Prologue: allocate stack frame (16-byte aligned) and store incoming AAPCS64 args x0..x7.
    if (frame_bytes > 0) {
        if (!out.emitU32(arena, a64.encodeSubImm(1, .sp_xzr, .sp_xzr, @intCast(frame_bytes)))) return .out_of_memory;
    }
    const arg_regs = [_]a64.Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
    const n_params = @min(f.param_count, arg_regs.len);
    for (0..n_params) |p| {
        if (!out.emitU32(arena, a64.encodeStrUoff64(arg_regs[p], .sp_xzr, @intCast(p)))) return .out_of_memory;
        if (f.blocks.items.len > 0 and p < f.blocks.items[0].param_count) {
            const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
            const err = a64StoreLoc(out, arena, ra.locs[bp_idx], n_locals, arg_regs[p]);
            if (err != .none) return err;
        }
    }
    // Zero-initialize non-param local slots using scratch x16 (never allocated by regalloc).
    if (n_locals > n_params) {
        if (!out.emitU32(arena, a64.encodeMovz(1, .x16, 0, 0))) return .out_of_memory;
        for (n_params..n_locals) |loc| {
            if (!out.emitU32(arena, a64.encodeStrUoff64(.x16, .sp_xzr, @intCast(loc)))) return .out_of_memory;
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
                if (live.entries.items[sp_cursor].ir_inst_idx == i) {
                    live.entries.items[sp_cursor].native_pc_rel = out.len();
                    sp_cursor += 1;
                }
            }

            const dloc = ra.locs[i];
            const rd = a64DstReg(dloc, .x16);
            const sf: u1 = if (inst.ty == .i32) 0 else 1;

            switch (inst.op) {
                .nop, .block_param, .safepoint_poll => {},
                .const_i32 => {
                    if (!a64.emitMovImm64(out, arena, rd, @as(u64, inst.aux))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .const_i64 => {
                    if (!a64.emitMovImm64(out, arena, rd, f.const_u64.items[inst.aux])) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .local_get => {
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(rd, .sp_xzr, @intCast(inst.aux)))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .local_set => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!out.emitU32(arena, a64.encodeStrUoff64(r0_res.ok, .sp_xzr, @intCast(inst.aux)))) return .out_of_memory;
                },
                .add, .sub, .mul, .sdiv, .udiv, .bit_and, .bit_or, .bit_xor, .shl, .shr_u, .shr_s => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (r1_res.isErr()) return r1_res.err;
                    const word: u32 = switch (inst.op) {
                        .add => a64.encodeAddReg(sf, rd, r0_res.ok, r1_res.ok),
                        .sub => a64.encodeSubReg(sf, rd, r0_res.ok, r1_res.ok),
                        .mul => a64.encodeMulReg(sf, rd, r0_res.ok, r1_res.ok),
                        .sdiv => a64.encodeSdivReg(sf, rd, r0_res.ok, r1_res.ok),
                        .udiv => a64.encodeUdivReg(sf, rd, r0_res.ok, r1_res.ok),
                        .bit_and => a64.encodeAndReg(sf, rd, r0_res.ok, r1_res.ok),
                        .bit_or => a64.encodeOrrReg(sf, rd, r0_res.ok, r1_res.ok),
                        .bit_xor => a64.encodeEorReg(sf, rd, r0_res.ok, r1_res.ok),
                        .shl => a64.encodeLslv(sf, rd, r0_res.ok, r1_res.ok),
                        .shr_u => a64.encodeLsrv(sf, rd, r0_res.ok, r1_res.ok),
                        .shr_s => a64.encodeAsrv(sf, rd, r0_res.ok, r1_res.ok),
                        else => unreachable,
                    };
                    if (!out.emitU32(arena, word)) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => {
                    const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (r0_res.isErr()) return r0_res.err;
                    const r1_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x17);
                    if (r1_res.isErr()) return r1_res.err;
                    const cmp_sf: u1 = if (f.getInst(inst.arg0).ty == .i32) 0 else 1;
                    if (!out.emitU32(arena, a64.encodeCmpReg(cmp_sf, r0_res.ok, r1_res.ok))) return .out_of_memory;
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
                    if (!out.emitU32(arena, a64.encodeCset(0, rd, cond))) return .out_of_memory;
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .sext => {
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
                .lin_load => {
                    const width: u64 = if (inst.ty == .i32 or inst.ty == .f32) 4 else 8;
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, .x16, addr_res.ok))) return .out_of_memory;
                    if (inst.aux != 0) {
                        if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory; // linear_mem_len
                    if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x17))) return .out_of_memory;
                    const oob_branch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.ls, 0))) return .out_of_memory;
                    if (!a64.emitMovImm64(out, arena, .x0, 0xFFFF_FFFF)) return .out_of_memory;
                    if (frame_bytes > 0) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .sp_xzr, .sp_xzr, @intCast(frame_bytes)))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeRet())) return .out_of_memory;
                    out.patchU32(oob_branch_off, a64.encodeBcond(.ls, @intCast(@divExact(out.len() - oob_branch_off, 4))));
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory; // linear_mem_base
                    if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x17, .x16))) return .out_of_memory;
                    if (width == 4) {
                        if (!out.emitU32(arena, a64.encodeLdrUoff32(rd, .x17, 0))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeLdrUoff64(rd, .x17, 0))) return .out_of_memory;
                    }
                    const err = a64StoreLoc(out, arena, dloc, n_locals, rd);
                    if (err != .none) return err;
                },
                .lin_store => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const width: u64 = if (val_ty == .i32 or val_ty == .f32) 4 else 8;
                    const addr_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (addr_res.isErr()) return addr_res.err;
                    if (!out.emitU32(arena, a64.encodeMovReg(0, .x16, addr_res.ok))) return .out_of_memory;
                    if (inst.aux != 0) {
                        if (!a64.emitMovImm64(out, arena, .x17, @as(u64, inst.aux))) return .out_of_memory;
                        if (!out.emitU32(arena, a64.encodeAddReg(1, .x16, .x16, .x17))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 2))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeAddImm(1, .x0, .x16, @intCast(width)))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeCmpReg(1, .x0, .x17))) return .out_of_memory;
                    const oob_branch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeBcond(.ls, 0))) return .out_of_memory;
                    if (!a64.emitMovImm64(out, arena, .x0, 0xFFFF_FFFF)) return .out_of_memory;
                    if (frame_bytes > 0) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .sp_xzr, .sp_xzr, @intCast(frame_bytes)))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeRet())) return .out_of_memory;
                    out.patchU32(oob_branch_off, a64.encodeBcond(.ls, @intCast(@divExact(out.len() - oob_branch_off, 4))));
                    if (!out.emitU32(arena, a64.encodeLdrUoff64(.x17, .x19_vmctx, 1))) return .out_of_memory;
                    if (!out.emitU32(arena, a64.encodeAddReg(1, .x17, .x17, .x16))) return .out_of_memory;
                    const val_res = a64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .x16);
                    if (val_res.isErr()) return val_res.err;
                    if (width == 4) {
                        if (!out.emitU32(arena, a64.encodeStrUoff32(val_res.ok, .x17, 0))) return .out_of_memory;
                    } else {
                        if (!out.emitU32(arena, a64.encodeStrUoff64(val_res.ok, .x17, 0))) return .out_of_memory;
                    }
                },
                .br => {
                    const patch_off = out.len();
                    if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = patch_off, .target_block = inst.aux, .is_cond = false })) return .out_of_memory;
                },
                .br_if => {
                    const rc_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x16);
                    if (rc_res.isErr()) return rc_res.err;
                    const p_true = out.len();
                    if (!out.emitU32(arena, a64.encodeCbnz(0, rc_res.ok, 0))) return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = p_true, .target_block = blk.succ0.index(), .is_cond = true, .cond_reg = @intFromEnum(rc_res.ok) })) return .out_of_memory;
                    const p_false = out.len();
                    if (!out.emitU32(arena, a64.encodeB(0))) return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = p_false, .target_block = blk.succ1.index(), .is_cond = false })) return .out_of_memory;
                },
                .ret => {
                    if (!inst.arg0.isNone()) {
                        const r0_res = a64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .x0);
                        if (r0_res.isErr()) return r0_res.err;
                        if (r0_res.ok != .x0) {
                            if (!out.emitU32(arena, a64.encodeMovReg(1, .x0, r0_res.ok))) return .out_of_memory;
                        }
                    }
                    if (frame_bytes > 0) {
                        if (!out.emitU32(arena, a64.encodeAddImm(1, .sp_xzr, .sp_xzr, @intCast(frame_bytes)))) return .out_of_memory;
                    }
                    if (!out.emitU32(arena, a64.encodeRet())) return .out_of_memory;
                },
                else => return .jit_unsupported,
            }
        }
    }

    // Patch all forward and backward branches.
    for (patches.items) |p| {
        const target_pc = block_offsets[p.target_block];
        const diff_bytes: i64 = @as(i64, target_pc) - @as(i64, p.code_offset);
        const diff_insns: i32 = @intCast(@divExact(diff_bytes, 4));
        const word = if (p.is_cond)
            a64.encodeCbnz(0, @enumFromInt(p.cond_reg), @intCast(diff_insns))
        else
            a64.encodeB(@intCast(diff_insns));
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
    const disp: i32 = @intCast((n_locals + loc.spill_slot) * 8);
    if (!x64.emitStoreRspDisp32(out, arena, val_reg, disp)) return .out_of_memory;
    return .none;
}

fn emitX86_64(
    arena: *arena_mod.PalArena,
    f: *const func_mod.IrFunc,
    live: *liveness.LivenessInfo,
    ra: *const regalloc.RegAllocResult,
    out: *codebuf.CodeBuf,
    frame_bytes_out: *u32,
) errors.VmError {
    const n_locals: u32 = @max(f.local_count, f.param_count);
    const scratch_slot: i32 = @intCast((n_locals + ra.spill_count) * 8);
    const total_slots = n_locals + ra.spill_count + 1;
    const frame_bytes: u32 = std.mem.alignForward(u32, total_slots * 8, 16);
    frame_bytes_out.* = frame_bytes;

    if (frame_bytes > 0) {
        if (!x64.emitSubRspImm32(out, arena, frame_bytes)) return .out_of_memory;
    }

    // Win64 `pal_cc` incoming arg registers: rcx, rdx, r8, r9.
    // Save all incoming args to their local slots FIRST so moving into
    // allocated registers (which share rcx, rdx, r8, r9) never clobbers another arg.
    const arg_regs = [_]x64.Reg{ .rcx, .rdx, .r8, .r9 };
    const n_params = @min(f.param_count, arg_regs.len);
    for (0..n_params) |p| {
        if (!x64.emitStoreRspDisp32(out, arena, arg_regs[p], @intCast(p * 8))) return .out_of_memory;
    }
    if (f.blocks.items.len > 0) {
        const bp_cnt = @min(n_params, f.blocks.items[0].param_count);
        for (0..bp_cnt) |p| {
            const bp_idx = f.blocks.items[0].param_start + @as(u32, @intCast(p));
            const bploc = ra.locs[bp_idx];
            const dst = x64DstReg(bploc, .rax);
            if (!x64.emitLoadRspDisp32(out, arena, dst, @intCast(p * 8))) return .out_of_memory;
            const err = x64StoreLoc(out, arena, bploc, n_locals, dst);
            if (err != .none) return err;
        }
    }
    if (n_locals > n_params) {
        if (!x64.emitXor64(out, arena, .r10, .r10)) return .out_of_memory;
        for (n_params..n_locals) |loc| {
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
                if (live.entries.items[sp_cursor].ir_inst_idx == i) {
                    live.entries.items[sp_cursor].native_pc_rel = out.len();
                    sp_cursor += 1;
                }
            }

            const dloc = ra.locs[i];
            const dst = x64DstReg(dloc, .rax);
            switch (inst.op) {
                .nop, .block_param, .safepoint_poll => {},
                .const_i32 => {
                    if (!x64.emitMovImm64(out, arena, dst, @as(u64, inst.aux))) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .const_i64 => {
                    if (!x64.emitMovImm64(out, arena, dst, f.const_u64.items[inst.aux])) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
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
                    const err = x64StoreLoc(out, arena, dloc, n_locals, .rax);
                    if (err != .none) return err;
                },
                .shl, .shr_u, .shr_s => {
                    const is_64 = inst.ty != .i32;
                    const reg_op: u3 = switch (inst.op) {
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
                .sext => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (!x64.emitMovsxd64(out, arena, dst, r0_res.ok)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .zext, .trunc => {
                    const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (r0_res.isErr()) return r0_res.err;
                    if (r0_res.ok != .rax) {
                        if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                    }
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
                .lin_load => {
                    const is_64 = !(inst.ty == .i32 or inst.ty == .f32);
                    const width: u64 = if (is_64) 8 else 4;
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (addr_res.ok != .rax) {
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
                    if (!x64.emitMovImm64(out, arena, .rax, 0xFFFF_FFFF)) return .out_of_memory;
                    if (frame_bytes > 0) {
                        if (!x64.emitAddRspImm32(out, arena, frame_bytes)) return .out_of_memory;
                    }
                    if (!x64.emitRet(out, arena)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4));
                    out.patchU32(jbe_off, @bitCast(rel));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory; // linear_mem_base
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    if (!x64.emitLoadBase0(out, arena, is_64, dst, .r10)) return .out_of_memory;
                    const err = x64StoreLoc(out, arena, dloc, n_locals, dst);
                    if (err != .none) return err;
                },
                .lin_store => {
                    const val_ty = f.getInst(inst.arg1).ty;
                    const is_64 = !(val_ty == .i32 or val_ty == .f32);
                    const width: u64 = if (is_64) 8 else 4;
                    const addr_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (addr_res.isErr()) return addr_res.err;
                    if (addr_res.ok != .rax) {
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
                    if (!x64.emitMovImm64(out, arena, .rax, 0xFFFF_FFFF)) return .out_of_memory;
                    if (frame_bytes > 0) {
                        if (!x64.emitAddRspImm32(out, arena, frame_bytes)) return .out_of_memory;
                    }
                    if (!x64.emitRet(out, arena)) return .out_of_memory;
                    const rel: i32 = @intCast(@as(i64, out.len()) - @as(i64, jbe_off + 4));
                    out.patchU32(jbe_off, @bitCast(rel));
                    if (!x64.emitLoad64Disp8(out, arena, .r10, .r15_vmctx, 8)) return .out_of_memory;
                    if (!x64.emitAdd64(out, arena, .r10, .rax)) return .out_of_memory;
                    const val_res = x64LoadLoc(out, arena, ra.locs[inst.arg1.index()], n_locals, .rax);
                    if (val_res.isErr()) return val_res.err;
                    if (!x64.emitStoreBase0(out, arena, is_64, .r10, val_res.ok)) return .out_of_memory;
                },
                .br => {
                    const po = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = po, .target_block = inst.aux, .is_cond = false })) return .out_of_memory;
                },
                .br_if => {
                    const rc_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                    if (rc_res.isErr()) return rc_res.err;
                    if (!x64.emitTest32(out, arena, rc_res.ok)) return .out_of_memory;
                    const p_true = x64.emitJneRel32(out, arena) orelse return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = p_true, .target_block = blk.succ0.index(), .is_cond = true })) return .out_of_memory;
                    const p_false = x64.emitJmpRel32(out, arena) orelse return .out_of_memory;
                    if (!patches.append(arena, .{ .code_offset = p_false, .target_block = blk.succ1.index(), .is_cond = false })) return .out_of_memory;
                },
                .ret => {
                    if (!inst.arg0.isNone()) {
                        const r0_res = x64LoadLoc(out, arena, ra.locs[inst.arg0.index()], n_locals, .rax);
                        if (r0_res.isErr()) return r0_res.err;
                        if (r0_res.ok != .rax) {
                            if (!x64.emitMov64(out, arena, .rax, r0_res.ok)) return .out_of_memory;
                        }
                    }
                    if (frame_bytes > 0) {
                        if (!x64.emitAddRspImm32(out, arena, frame_bytes)) return .out_of_memory;
                    }
                    if (!x64.emitRet(out, arena)) return .out_of_memory;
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
pub fn canJitCompileLeaf(f: *const func_mod.IrFunc, arch: regalloc.TargetArch) bool {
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

/// Runs the full Hot Optimizing JIT pipeline on `f` and emits native code for `arch`.
pub fn compileFunc(
    arena: *arena_mod.PalArena,
    f: *func_mod.IrFunc,
    arch: regalloc.TargetArch,
) errors.Result(CompiledFunc) {
    var stats: CompileStats = .{};
    stats.rewrites = rewrite.applyGenericRules(f);
    stats.cse_eliminated = cse.runCse(f);
    stats.guards_eliminated = prove.runProve(f);

    var live = liveness.analyzeLiveness(arena, f) orelse return .{ .err = .out_of_memory };
    var alloc_res = regalloc.allocateRegisters(arena, f, &live, arch) orelse {
        live.deinit(arena);
        return .{ .err = .out_of_memory };
    };
    defer alloc_res.deinit(arena);
    stats.spill_count = alloc_res.spill_count;
    stats.safepoint_count = @intCast(live.entries.items.len);

    var compiled: CompiledFunc = .{
        .live = live,
        .stats = stats,
    };

    const emit_err = switch (arch) {
        .aarch64 => emitAArch64(arena, f, &compiled.live, &alloc_res, &compiled.code, &compiled.frame_bytes),
        .x86_64 => emitX86_64(arena, f, &compiled.live, &alloc_res, &compiled.code, &compiled.frame_bytes),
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

test "Hot Optimizing JIT compiles WASM factorial loop for aarch64 and x86_64 and matches Cold Interpreter natively" {
    const wasm_dec = @import("../frontend/wasm/decoder.zig");
    const wasm_tr = @import("../frontend/wasm/translate.zig");
    const interp_frame = @import("../interp/frame.zig");
    const interp_dispatch = @import("../interp/dispatch.zig");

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

    var ir_fn: func_mod.IrFunc = .{};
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
        const funcs = [_]*const func_mod.IrFunc{&ir_fn};
        var env: interp_dispatch.InterpEnv = .{ .arena = &arena, .funcs = &funcs };

        for (cases) |n| {
            var fiber: interp_frame.Fiber = .{};
            defer fiber.deinit(&arena);
            try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &ir_fn, &.{@as(u64, @as(u32, @bitCast(n)))}, 0, false));
            try std.testing.expectEqual(interp_frame.FiberState.completed, interp_dispatch.runFiber(&env, &fiber));

            const interp_ans: i32 = @bitCast(@as(u32, @truncate(fiber.return_value)));
            const jit_ans = jit_entry(n);
            try std.testing.expectEqual(interp_ans, jit_ans);
        }
        try std.testing.expectEqual(@as(i32, 3628800), jit_entry(10));
    }
}

test "Hot Optimizing JIT compiles bounds-checked lin_load, lin_store, select, and sext for both aarch64 and x86_64" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.IrFunc = .{ .id = 2, .param_count = 2, .local_count = 2, .result_type = .i32 };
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

    var f: func_mod.IrFunc = .{ .id = 3, .param_count = 2, .local_count = 2, .result_type = .i32 };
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
