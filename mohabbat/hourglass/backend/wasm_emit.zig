//! Dynamic WebAssembly Core 2.0 binary module emitter (`wasm_emit.zig`) for the
//! Hourglass WASM Target Backend.
//!
//! Compiles SSA Runtime Kernel (`IrFunc`) functions into valid, compact Core 2.0
//! `.wasm` modules directly into a concrete `*CodeBuf` (zero `std` vtables,
//! literal zero relocations on native targets, freestanding `wasm32` compatible).
//!
//! Supports two ABI modes:
//! - `.standalone`: exports `"f"` with the function's natural `(i32/i64...) -> i32/i64/void`
//!   signature (ideal for self-hosted tests and direct `WebAssembly.instantiate`).
//! - `.vmctx`: exports `"f"` with the uniform Hourglass JIT ABI
//!   `(vm_ctx: i32, args_ptr: i32) -> i64`, importing shared `env.memory` and
//!   `env.{call_direct, call_indirect, call_host, mem_grow}` for dynamic
//!   `WebAssembly.Table` installation in browser and Node hosts.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const context_mod = @import("../core/context.zig");
const errors = @import("../core/errors.zig");
const types = @import("../srk/types.zig");
const op_mod = @import("../srk/opcode.zig");
const func_mod = @import("../srk/func.zig");
const codebuf = @import("codebuf.zig");
const ssa_promote = @import("../jit/ssa_promote.zig");
const rewrite = @import("../jit/rewrite.zig");
const cse = @import("../jit/cse.zig");
const prove = @import("../jit/prove.zig");

pub const EmitMode = enum(u8) {
    standalone = 0,
    vmctx = 1,
    /// Ephemeral JIT module for `kw_host_jit_compile`: imports `"kwemu"."memory"`
    /// and `"kwemu"."__indirect_function_table"`, installing `"f"` at `slot_idx`
    /// via an active element segment.
    kw_jit = 2,
};

pub const EmitOptions = struct {
    mode: EmitMode = .standalone,
    run_opt_passes: bool = true,
    imported_func_count: u32 = 0,
    host_import_map: []const u32 = &.{},
    call_indirect_type_map: []const u32 = &.{},
    use_wasm_globals: bool = false,
    slot_idx: u32 = 0,
};

const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
};

const SectionId = enum(u8) {
    type_sec = 1,
    import_sec = 2,
    func_sec = 3,
    table_sec = 4,
    memory_sec = 5,
    global_sec = 6,
    export_sec = 7,
    elem_sec = 9,
    code_sec = 10,
    data_sec = 11,
};

const WasmOp = struct {
    const unreachable_op: u8 = 0x00;
    const nop: u8 = 0x01;
    const block: u8 = 0x02;
    const loop: u8 = 0x03;
    const if_op: u8 = 0x04;
    const else_op: u8 = 0x05;
    const end: u8 = 0x0B;
    const br: u8 = 0x0C;
    const br_if: u8 = 0x0D;
    const br_table: u8 = 0x0E;
    const return_op: u8 = 0x0F;
    const call: u8 = 0x10;
    const call_indirect: u8 = 0x11;
    const drop: u8 = 0x1A;
    const select: u8 = 0x1B;

    const local_get: u8 = 0x20;
    const local_set: u8 = 0x21;
    const local_tee: u8 = 0x22;
    const global_get: u8 = 0x23;
    const global_set: u8 = 0x24;

    const i32_load: u8 = 0x28;
    const i64_load: u8 = 0x29;
    const i32_load8_s: u8 = 0x2C;
    const i32_load8_u: u8 = 0x2D;
    const i32_load16_s: u8 = 0x2E;
    const i32_load16_u: u8 = 0x2F;
    const i64_load8_s: u8 = 0x30;
    const i64_load8_u: u8 = 0x31;
    const i64_load16_s: u8 = 0x32;
    const i64_load16_u: u8 = 0x33;
    const i64_load32_s: u8 = 0x34;
    const i64_load32_u: u8 = 0x35;
    const i32_store: u8 = 0x36;
    const i64_store: u8 = 0x37;
    const i32_store8: u8 = 0x3A;
    const i32_store16: u8 = 0x3B;
    const i64_store8: u8 = 0x3C;
    const i64_store16: u8 = 0x3D;
    const i64_store32: u8 = 0x3E;
    const memory_size: u8 = 0x3F;
    const memory_grow: u8 = 0x40;

    const i32_const: u8 = 0x41;
    const i64_const: u8 = 0x42;
    const f32_const: u8 = 0x43;
    const f64_const: u8 = 0x44;

    const i32_eqz: u8 = 0x45;
    const i32_eq: u8 = 0x46;
    const i32_ne: u8 = 0x47;
    const i32_lt_s: u8 = 0x48;
    const i32_lt_u: u8 = 0x49;
    const i32_gt_s: u8 = 0x4A;
    const i32_gt_u: u8 = 0x4B;
    const i32_le_s: u8 = 0x4C;
    const i32_le_u: u8 = 0x4D;
    const i32_ge_s: u8 = 0x4E;
    const i32_ge_u: u8 = 0x4F;

    const i64_eq: u8 = 0x51;
    const i64_ne: u8 = 0x52;
    const i64_lt_s: u8 = 0x53;
    const i64_lt_u: u8 = 0x54;
    const i64_gt_s: u8 = 0x55;
    const i64_gt_u: u8 = 0x56;
    const i64_le_s: u8 = 0x57;
    const i64_le_u: u8 = 0x58;
    const i64_ge_s: u8 = 0x59;
    const i64_ge_u: u8 = 0x5A;

    const f64_eq: u8 = 0x61;
    const f64_ne: u8 = 0x62;
    const f64_lt: u8 = 0x63;
    const f64_gt: u8 = 0x64;
    const f64_le: u8 = 0x65;
    const f64_ge: u8 = 0x66;

    const i32_clz: u8 = 0x67;
    const i32_ctz: u8 = 0x68;
    const i32_popcnt: u8 = 0x69;
    const i32_add: u8 = 0x6A;
    const i32_sub: u8 = 0x6B;
    const i32_mul: u8 = 0x6C;
    const i32_div_s: u8 = 0x6D;
    const i32_div_u: u8 = 0x6E;
    const i32_rem_s: u8 = 0x6F;
    const i32_rem_u: u8 = 0x70;
    const i32_and: u8 = 0x71;
    const i32_or: u8 = 0x72;
    const i32_xor: u8 = 0x73;
    const i32_shl: u8 = 0x74;
    const i32_shr_s: u8 = 0x75;
    const i32_shr_u: u8 = 0x76;
    const i32_rotl: u8 = 0x77;
    const i32_rotr: u8 = 0x78;

    const i64_clz: u8 = 0x79;
    const i64_ctz: u8 = 0x7A;
    const i64_popcnt: u8 = 0x7B;
    const i64_add: u8 = 0x7C;
    const i64_sub: u8 = 0x7D;
    const i64_mul: u8 = 0x7E;
    const i64_div_s: u8 = 0x7F;
    const i64_div_u: u8 = 0x80;
    const i64_rem_s: u8 = 0x81;
    const i64_rem_u: u8 = 0x82;
    const i64_and: u8 = 0x83;
    const i64_or: u8 = 0x84;
    const i64_xor: u8 = 0x85;
    const i64_shl: u8 = 0x86;
    const i64_shr_s: u8 = 0x87;
    const i64_shr_u: u8 = 0x88;
    const i64_rotl: u8 = 0x89;
    const i64_rotr: u8 = 0x8A;

    const f64_abs: u8 = 0x99;
    const f64_neg: u8 = 0x9A;
    const f64_sqrt: u8 = 0x9F;
    const f64_add: u8 = 0xA0;
    const f64_sub: u8 = 0xA1;
    const f64_mul: u8 = 0xA2;
    const f64_div: u8 = 0xA3;

    const i32_wrap_i64: u8 = 0xA7;
    const i64_extend_i32_s: u8 = 0xAC;
    const i64_extend_i32_u: u8 = 0xAD;
    const f64_convert_i32_s: u8 = 0xB7;
    const f64_convert_i64_s: u8 = 0xB9;
    const i64_reinterpret_f64: u8 = 0xBD;
    const f64_reinterpret_i64: u8 = 0xBF;
    const i32_extend8_s: u8 = 0xC0;
    const i32_extend16_s: u8 = 0xC1;
    const i64_extend8_s: u8 = 0xC2;
    const i64_extend16_s: u8 = 0xC3;
    const i64_extend32_s: u8 = 0xC4;

    const prefix_fc: u8 = 0xFC;
    const memory_copy_sub: u32 = 10;
    const memory_fill_sub: u32 = 11;
};

pub fn emitUleb32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, value: u32) bool {
    var v = value;
    while (true) {
        var byte: u8 = @truncate(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        if (!buf.emitU8(arena, byte)) return false;
        if (v == 0) return true;
    }
}

pub fn emitSleb32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, value: i32) bool {
    var v = value;
    while (true) {
        var byte: u8 = @truncate(@as(u32, @bitCast(v)) & 0x7F);
        v >>= 7;
        const sign_bit = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_bit) or (v == -1 and sign_bit);
        if (!done) byte |= 0x80;
        if (!buf.emitU8(arena, byte)) return false;
        if (done) return true;
    }
}

pub fn emitSleb64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, value: i64) bool {
    var v = value;
    while (true) {
        var byte: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7F);
        v >>= 7;
        const sign_bit = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_bit) or (v == -1 and sign_bit);
        if (!done) byte |= 0x80;
        if (!buf.emitU8(arena, byte)) return false;
        if (done) return true;
    }
}

fn emitName(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, name: []const u8) bool {
    if (!emitUleb32(buf, arena, @intCast(name.len))) return false;
    return buf.emitSlice(arena, name);
}

fn emitSection(
    out: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    sec: SectionId,
    payload: []const u8,
) bool {
    if (!out.emitU8(arena, @intFromEnum(sec))) return false;
    if (!emitUleb32(out, arena, @intCast(payload.len))) return false;
    return out.emitSlice(arena, payload);
}

fn srkTypeToWasm(ty: types.SrkType) ?ValType {
    return switch (ty) {
        .i32 => .i32,
        .i64, .raw_ptr, .gc_ref, .dyn_val => .i64,
        .f32 => .f32,
        .f64 => .f64,
        else => null,
    };
}

/// Returns true if `f` can be lowered by the WASM Dynamic Emitter.
pub fn canEmitWasm(f: *const func_mod.SrkFunc, mode: EmitMode) bool {
    if (f.insts.items.len == 0 or f.blocks.items.len == 0) return false;
    if (f.result_type != .void and srkTypeToWasm(f.result_type) == null) return false;
    for (f.insts.items) |inst| {
        if (inst.flags.has_edge_args) return false;
        if (inst.ty == .v128) return false;
        if (!inst.arg0.isNone() and srkTypeToWasm(f.getInst(inst.arg0).ty) == null) return false;
        if (!inst.arg1.isNone() and srkTypeToWasm(f.getInst(inst.arg1).ty) == null) return false;

        const ok = switch (inst.op) {
            .nop,
            .block_param,
            .safepoint_poll,
            .const_i32,
            .const_i64,
            .const_f32,
            .const_f64,
            .const_dyn,
            .func_addr,
            .local_get,
            .local_set,
            .global_get,
            .global_set,
            .add,
            .sub,
            .mul,
            .sdiv,
            .udiv,
            .srem,
            .urem,
            .bit_and,
            .bit_or,
            .bit_xor,
            .shl,
            .shr_u,
            .shr_s,
            .rotl,
            .rotr,
            .clz,
            .ctz,
            .popcnt,
            .bswap,
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            .fsqrt,
            .fneg,
            .fabs,
            .fmin,
            .fmax,
            .fpromote,
            .fdemote,
            .fcmp_eq,
            .fcmp_ne,
            .fcmp_lt,
            .fcmp_le,
            .fcmp_gt,
            .fcmp_ge,
            .fcvt_from_sint,
            .fcvt_from_uint,
            .fcvt_to_sint,
            .fcvt_to_uint,
            .fcvt_to_sint_sat,
            .fcvt_to_uint_sat,
            .box_i32,
            .unbox_i32,
            .box_f64,
            .unbox_f64,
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
            .lin_memory_size,
            .lin_memory_grow,
            .lin_memory_copy,
            .lin_memory_fill,
            .br,
            .br_if,
            .br_table,
            .call,
            .call_indirect,
            .call_host,
            .trap,
            .ret,
            => true,
            .tlb_load, .tlb_store => mode == .vmctx or mode == .kw_jit,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

const LocalMap = struct {
    /// Local index for each SSA `ValueId` (`0xFFFF_FFFF` if void/unused).
    ssa_local: []u32,
    /// Local index for each mutable WASM local `0..n_locals`.
    var_local: []u32,
    /// Dispatch `$pc` local index (multi-block only).
    pc_local: u32,
    /// Declared extra locals (after function parameters).
    extra_types: arena_mod.PalVec(ValType) = .{},

    fn deinit(self: *LocalMap, arena: *arena_mod.PalArena) void {
        arena.freeSlice(self.ssa_local);
        arena.freeSlice(self.var_local);
        self.extra_types.deinit(arena);
    }
};

fn emitGetVal(
    code: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    f: *const func_mod.SrkFunc,
    lmap: *const LocalMap,
    v: op_mod.ValueId,
    want_ty: ValType,
) bool {
    const loc = lmap.ssa_local[v.index()];
    if (!code.emitU8(arena, WasmOp.local_get) or !emitUleb32(code, arena, loc)) return false;
    const have_ty = srkTypeToWasm(f.getInst(v).ty) orelse .i32;
    if (have_ty == .i64 and want_ty == .i32) {
        return code.emitU8(arena, WasmOp.i32_wrap_i64);
    }
    if (have_ty == .i32 and want_ty == .i64) {
        return code.emitU8(arena, WasmOp.i64_extend_i32_u);
    }
    return true;
}

fn emitSetLocal(code: *codebuf.CodeBuf, arena: *arena_mod.PalArena, loc: u32) bool {
    return code.emitU8(arena, WasmOp.local_set) and emitUleb32(code, arena, loc);
}

fn emitJumpToBlock(
    code: *codebuf.CodeBuf,
    arena: *arena_mod.PalArena,
    pc_local: u32,
    target_blk: u32,
    despatch_depth: u32,
) bool {
    if (!code.emitU8(arena, WasmOp.i32_const) or !emitSleb32(code, arena, @intCast(target_blk))) return false;
    if (!emitSetLocal(code, arena, pc_local)) return false;
    return code.emitU8(arena, WasmOp.br) and emitUleb32(code, arena, despatch_depth);
}

/// Emits a complete, valid Core 2.0 WebAssembly binary module for `f` into `out`.
pub fn emitWasmModule(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    opts: EmitOptions,
    out: *codebuf.CodeBuf,
) errors.VmError {
    if (!canEmitWasm(f, opts.mode)) return .jit_unsupported;

    if (opts.run_opt_passes) {
        _ = ssa_promote.promoteLocals(arena, f);
        if (f.insts.items.len <= 4096) {
            _ = rewrite.applyGenericRules(f);
            _ = cse.runCse(f);
        }
        _ = prove.runProve(f);
        _ = ssa_promote.eliminateDeadCode(arena, f);
    }

    const is_vmctx = (opts.mode == .vmctx or opts.mode == .kw_jit);
    var uses_mem = is_vmctx;
    var uses_tlb = false;
    for (f.insts.items) |inst| {
        switch (inst.op) {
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
            .lin_memory_size,
            .lin_memory_grow,
            .lin_memory_copy,
            .lin_memory_fill,
            => uses_mem = true,
            .tlb_load, .tlb_store => {
                uses_mem = true;
                uses_tlb = true;
            },
            else => {},
        }
    }

    // Build local index mapping.
    const n_insts = f.insts.items.len;
    const n_locals: usize = @max(f.local_count, f.param_count);
    const ssa_local = arena.allocSlice(u32, n_insts) orelse return .out_of_memory;
    @memset(ssa_local, 0xFFFF_FFFF);
    const var_local = arena.allocSlice(u32, n_locals) orelse {
        arena.freeSlice(ssa_local);
        return .out_of_memory;
    };
    @memset(var_local, 0xFFFF_FFFF);

    var lmap: LocalMap = .{
        .ssa_local = ssa_local,
        .var_local = var_local,
        .pc_local = 0,
    };
    defer lmap.deinit(arena);

    // Parameter types for the exported function `"f"`.
    var param_types: arena_mod.PalVec(ValType) = .{};
    defer param_types.deinit(arena);

    var next_local: u32 = 0;
    if (is_vmctx) {
        // Uniform ABI: (vm_ctx: i32, args_ptr: i32) -> i64
        if (!param_types.append(arena, .i32) or !param_types.append(arena, .i32)) return .out_of_memory;
        next_local = 2;
    } else {
        const b0 = f.blocks.items[0];
        for (0..f.param_count) |p| {
            const pty: ValType = if (p < b0.param_count)
                (srkTypeToWasm(f.insts.items[b0.param_start + p].ty) orelse .i32)
            else
                .i32;
            if (!param_types.append(arena, pty)) return .out_of_memory;
            if (p < b0.param_count) {
                lmap.ssa_local[b0.param_start + p] = next_local;
            }
            next_local += 1;
        }
    }

    // Allocate mutable WASM local slots (`local_get`/`local_set`).
    // Infer each local's type from its first `local_get`/`local_set` (default i64 in vmctx, i32 in standalone).
    for (0..n_locals) |k| {
        var lty: ValType = if (is_vmctx) .i64 else .i32;
        if (!is_vmctx and k < param_types.items.len) {
            lty = param_types.items[k];
        } else {
            for (f.insts.items) |inst| {
                if (inst.op == .local_get and inst.aux == k) {
                    lty = srkTypeToWasm(inst.ty) orelse lty;
                    break;
                }
                if (inst.op == .local_set and inst.aux == k and !inst.arg0.isNone()) {
                    lty = srkTypeToWasm(f.getInst(inst.arg0).ty) orelse lty;
                    break;
                }
            }
        }
        lmap.var_local[k] = next_local;
        if (!lmap.extra_types.append(arena, lty)) return .out_of_memory;
        next_local += 1;
    }

    // Allocate SSA value locals.
    for (f.insts.items, 0..) |inst, i| {
        if (lmap.ssa_local[i] != 0xFFFF_FFFF) continue;
        if (inst.op == .nop or inst.ty.isVoid()) continue;
        const wty = srkTypeToWasm(inst.ty) orelse return .jit_unsupported;
        lmap.ssa_local[i] = next_local;
        if (!lmap.extra_types.append(arena, wty)) return .out_of_memory;
        next_local += 1;
    }

    const multi_block = f.blocks.items.len > 1;
    if (multi_block) {
        lmap.pc_local = next_local;
        if (!lmap.extra_types.append(arena, .i32)) return .out_of_memory;
        next_local += 1;
    }

    var tlb_va_local: u32 = 0xFFFF_FFFF;
    var tlb_ha_local: u32 = 0xFFFF_FFFF;
    var tlb_ent_local: u32 = 0xFFFF_FFFF;
    if (uses_tlb) {
        tlb_va_local = next_local;
        if (!lmap.extra_types.append(arena, .i64)) return .out_of_memory;
        next_local += 1;
        tlb_ha_local = next_local;
        if (!lmap.extra_types.append(arena, .i64)) return .out_of_memory;
        next_local += 1;
        tlb_ent_local = next_local;
        if (!lmap.extra_types.append(arena, .i32)) return .out_of_memory;
        next_local += 1;
    }

    // 1. Emit WASM header: `\0asm` + version 1
    if (!out.emitSlice(arena, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 })) return .out_of_memory;

    // 2. Type section (type 0 = `"f"`, optional type 1 = `tlb_fill_slow(i32, i64, i32) -> i64`)
    var sec_buf: codebuf.CodeBuf = .{};
    defer sec_buf.deinit(arena);

    if (!emitUleb32(&sec_buf, arena, if (uses_tlb) 2 else 1)) return .out_of_memory;
    if (!sec_buf.emitU8(arena, 0x60)) return .out_of_memory; // func
    if (!emitUleb32(&sec_buf, arena, @intCast(param_types.items.len))) return .out_of_memory;
    for (param_types.items) |pt| {
        if (!sec_buf.emitU8(arena, @intFromEnum(pt))) return .out_of_memory;
    }
    if (is_vmctx) {
        if (!emitUleb32(&sec_buf, arena, 1) or !sec_buf.emitU8(arena, @intFromEnum(ValType.i64))) return .out_of_memory;
    } else if (f.result_type == .void) {
        if (!emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
    } else {
        const rty = srkTypeToWasm(f.result_type) orelse return .jit_unsupported;
        if (!emitUleb32(&sec_buf, arena, 1) or !sec_buf.emitU8(arena, @intFromEnum(rty))) return .out_of_memory;
    }
    if (uses_tlb) {
        // type 1: (vm_ctx: i32, va: i64, access: i32) -> i64
        if (!sec_buf.emitSlice(arena, &.{ 0x60, 0x03, 0x7F, 0x7E, 0x7F, 0x01, 0x7E })) return .out_of_memory;
    }
    if (!emitSection(out, arena, .type_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 3. Import section (`env.memory` or `kwemu.{memory,__indirect_function_table}`, plus optional `env.tlb_fill_slow`)
    const func_idx_self: u32 = if (uses_tlb) 1 else 0;
    if (uses_mem or uses_tlb or opts.mode == .kw_jit) {
        sec_buf.bytes.clearRetainingCapacity();
        const imp_ns: []const u8 = if (opts.mode == .kw_jit) "kwemu" else "env";
        const imp_count: u32 = (if (uses_mem) @as(u32, 1) else 0) + (if (opts.mode == .kw_jit) @as(u32, 1) else 0) + (if (uses_tlb) @as(u32, 1) else 0);
        if (!emitUleb32(&sec_buf, arena, imp_count)) return .out_of_memory;
        if (uses_mem) {
            if (!emitName(&sec_buf, arena, imp_ns)) return .out_of_memory;
            if (!emitName(&sec_buf, arena, "memory")) return .out_of_memory;
            if (!sec_buf.emitU8(arena, 0x02)) return .out_of_memory; // mem import
            if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // limits: min only
            if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory; // min 1 page
        }
        if (opts.mode == .kw_jit) {
            if (!emitName(&sec_buf, arena, "kwemu")) return .out_of_memory;
            if (!emitName(&sec_buf, arena, "__indirect_function_table")) return .out_of_memory;
            if (!sec_buf.emitU8(arena, 0x01)) return .out_of_memory; // table import
            if (!sec_buf.emitU8(arena, 0x70)) return .out_of_memory; // funcref
            if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // limits: min only
            if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory; // min 1 elem
        }
        if (uses_tlb) {
            if (!emitName(&sec_buf, arena, imp_ns)) return .out_of_memory;
            if (!emitName(&sec_buf, arena, "tlb_fill_slow")) return .out_of_memory;
            if (!sec_buf.emitU8(arena, 0x00) or !emitUleb32(&sec_buf, arena, 1)) return .out_of_memory; // func of type 1
        }
        if (!emitSection(out, arena, .import_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    // 4. Function section (1 function of type 0)
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, 1) or !emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
    if (!emitSection(out, arena, .func_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 5. Export section: export `"f"` -> func_idx_self
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
    if (!emitName(&sec_buf, arena, "f")) return .out_of_memory;
    if (!sec_buf.emitU8(arena, 0x00) or !emitUleb32(&sec_buf, arena, func_idx_self)) return .out_of_memory;
    if (!emitSection(out, arena, .export_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 5b. Element section (`.kw_jit` only): install `func_idx_self` into `__indirect_function_table[slot_idx]`.
    if (opts.mode == .kw_jit) {
        sec_buf.bytes.clearRetainingCapacity();
        if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory; // 1 elem segment
        if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // active, table 0
        if (!sec_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&sec_buf, arena, @intCast(opts.slot_idx))) return .out_of_memory;
        if (!sec_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
        if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory; // 1 func index
        if (!emitUleb32(&sec_buf, arena, func_idx_self)) return .out_of_memory;
        if (!emitSection(out, arena, .elem_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    // 6. Code section: build function body into `body_buf`.
    var body_buf: codebuf.CodeBuf = .{};
    defer body_buf.deinit(arena);

    // Run-length encode extra local declarations for compact bytecode.
    var run_count: u32 = 0;
    {
        var idx: usize = 0;
        while (idx < lmap.extra_types.items.len) {
            const ty = lmap.extra_types.items[idx];
            while (idx < lmap.extra_types.items.len and lmap.extra_types.items[idx] == ty) : (idx += 1) {}
            run_count += 1;
        }
    }
    if (!emitUleb32(&body_buf, arena, run_count)) return .out_of_memory;
    {
        var idx: usize = 0;
        while (idx < lmap.extra_types.items.len) {
            const ty = lmap.extra_types.items[idx];
            var cnt: u32 = 0;
            while (idx < lmap.extra_types.items.len and lmap.extra_types.items[idx] == ty) : (idx += 1) {
                cnt += 1;
            }
            if (!emitUleb32(&body_buf, arena, cnt) or !body_buf.emitU8(arena, @intFromEnum(ty))) return .out_of_memory;
        }
    }

    // Prologue: bind entry parameters into mutable locals (and SSA block params in vmctx mode).
    const b0 = f.blocks.items[0];
    if (is_vmctx) {
        for (0..f.param_count) |p| {
            // Load 64-bit arg from `[args_ptr + p*8]`.
            if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 1)) return .out_of_memory;
            if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @intCast(p * 8))) return .out_of_memory;
            if (!emitSetLocal(&body_buf, arena, lmap.var_local[p])) return .out_of_memory;
            if (p < b0.param_count) {
                const bp_idx = b0.param_start + @as(u32, @intCast(p));
                const bp_loc = lmap.ssa_local[bp_idx];
                if (bp_loc != 0xFFFF_FFFF) {
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, lmap.var_local[p])) return .out_of_memory;
                    if (srkTypeToWasm(f.insts.items[bp_idx].ty) == .i32) {
                        if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    }
                    if (!emitSetLocal(&body_buf, arena, bp_loc)) return .out_of_memory;
                }
            }
        }
    } else {
        for (0..f.param_count) |p| {
            if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, @intCast(p))) return .out_of_memory;
            if (!emitSetLocal(&body_buf, arena, lmap.var_local[p])) return .out_of_memory;
        }
    }

    // Structured control-flow wrapper for multi-block functions.
    const n_blocks: u32 = @intCast(f.blocks.items.len);
    if (multi_block) {
        if (!body_buf.emitU8(arena, WasmOp.loop) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
        for (0..n_blocks) |_| {
            if (!body_buf.emitU8(arena, WasmOp.block) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
        }
        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, lmap.pc_local)) return .out_of_memory;
        if (!body_buf.emitU8(arena, WasmOp.br_table) or !emitUleb32(&body_buf, arena, n_blocks)) return .out_of_memory;
        for (0..n_blocks) |bi| {
            if (!emitUleb32(&body_buf, arena, @intCast(bi))) return .out_of_memory;
        }
        if (!emitUleb32(&body_buf, arena, 0)) return .out_of_memory; // default -> block 0
    }

    for (f.blocks.items, 0..) |blk, b_idx| {
        if (multi_block) {
            if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
        }
        const despatch_depth: u32 = if (multi_block) (n_blocks - 1 - @as(u32, @intCast(b_idx))) else 0;

        const end_i = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end_i) : (i += 1) {
            const inst = f.insts.items[i];
            const dst_loc = lmap.ssa_local[i];
            const is_64 = (srkTypeToWasm(inst.ty) orelse .i32) == .i64;
            const wty: ValType = if (is_64) .i64 else .i32;

            switch (inst.op) {
                .nop, .block_param => {},
                .safepoint_poll => {
                    if (is_vmctx) {
                        // Decrement `VmCtx.safepoint_countdown` ([vm_ctx + 40]); if <= 0,
                        // store resume `srk_inst_idx` at `[vm_ctx + 56]`, set `trap_code = suspended` (18)
                        // at `[vm_ctx + 104]`, and return 0 so the host/interpreter suspends cleanly.
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "safepoint_countdown"))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 1)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_sub)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_store) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "safepoint_countdown"))) return .out_of_memory;

                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "safepoint_countdown"))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_le_s)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.if_op) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, @intCast(i))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_store) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "active_frame"))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, @intFromEnum(errors.VmError.suspended))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_store) or !emitUleb32(&body_buf, arena, 2) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "trap_code"))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.return_op)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
                    }
                },
                .const_i32 => {
                    if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, @bitCast(inst.aux))) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .func_addr => {
                    if (is_64) {
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, @intCast(inst.aux))) return .out_of_memory;
                    } else {
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, @bitCast(inst.aux))) return .out_of_memory;
                    }
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .const_i64, .const_dyn => {
                    const v64: i64 = @bitCast(f.const_u64.items[inst.aux]);
                    if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, v64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .const_f32 => {
                    if (!body_buf.emitU8(arena, WasmOp.f32_const) or !body_buf.emitU32(arena, inst.aux)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .const_f64 => {
                    const v64: u64 = f.const_u64.items[inst.aux];
                    if (!body_buf.emitU8(arena, WasmOp.f64_const) or !body_buf.emitU64(arena, v64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .box_i32 => {
                    // (0xFFFB << 48) | zext(i32)
                    if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, @bitCast(@as(u64, 0xFFFB_0000_0000_0000)))) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_extend_i32_u)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_or)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .unbox_i32 => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .box_f64 => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .f64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_reinterpret_f64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .unbox_f64 => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.f64_reinterpret_i64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .local_get => {
                    if (inst.aux >= n_locals) return .invalid_srk;
                    const vloc = lmap.var_local[inst.aux];
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, vloc)) return .out_of_memory;
                    const vty = lmap.extra_types.items[vloc - @as(u32, @intCast(param_types.items.len))];
                    if (vty == .i64 and wty == .i32) {
                        if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    } else if (vty == .i32 and wty == .i64) {
                        if (!body_buf.emitU8(arena, WasmOp.i64_extend_i32_u)) return .out_of_memory;
                    }
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .local_set => {
                    if (inst.aux >= n_locals) return .invalid_srk;
                    const vloc = lmap.var_local[inst.aux];
                    const vty = lmap.extra_types.items[vloc - @as(u32, @intCast(param_types.items.len))];
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, vty)) return .out_of_memory;
                    if (!emitSetLocal(&body_buf, arena, vloc)) return .out_of_memory;
                },
                .global_get => {
                    if (opts.mode == .standalone) {
                        if (!opts.use_wasm_globals) return .jit_unsupported;
                        if (!body_buf.emitU8(arena, WasmOp.global_get) or !emitUleb32(&body_buf, arena, inst.aux)) return .out_of_memory;
                        if (!is_64) {
                            if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                        }
                        if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                    } else {
                        // Load `globals_ptr` from `[vm_ctx + offset]`, then `i64.load [globals_ptr + aux*8]`.
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_load) or !emitUleb32(&body_buf, arena, 2) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "globals_ptr"))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, inst.aux * 8)) return .out_of_memory;
                        if (!is_64) {
                            if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                        }
                        if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                    }
                },
                .global_set => {
                    if (opts.mode == .standalone) {
                        if (!opts.use_wasm_globals) return .jit_unsupported;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.global_set) or !emitUleb32(&body_buf, arena, inst.aux)) return .out_of_memory;
                    } else {
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_load) or !emitUleb32(&body_buf, arena, 2) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "globals_ptr"))) return .out_of_memory;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_store) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, inst.aux * 8)) return .out_of_memory;
                    }
                },
                .tlb_load, .tlb_store => {
                    // Inline 32-byte SoftTlbEntry fast path + `env.tlb_fill_slow` miss fallback.
                    const is_load = (inst.op == .tlb_load);
                    const width: u8 = @truncate(inst.aux & 0xFF);
                    const is_signed = (inst.aux & 0x100) != 0;
                    const tag_off: u32 = if (is_load) 0 else 8;
                    const access_kind: i32 = if (is_load) 0 else 1;

                    // tmp_va = arg0 (i64)
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                    if (!emitSetLocal(&body_buf, arena, tlb_va_local)) return .out_of_memory;

                    // tmp_ent = i32(vm_ctx.soft_tlb_table) + (i32((tmp_va >> 12) & vm_ctx.soft_tlb_mask) << 5)
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_load) or !emitUleb32(&body_buf, arena, 2) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "soft_tlb_table"))) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_va_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 12)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_shr_u)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, @offsetOf(context_mod.VmCtx, "soft_tlb_mask"))) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_and)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 5)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_shl)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_add)) return .out_of_memory;
                    if (!emitSetLocal(&body_buf, arena, tlb_ent_local)) return .out_of_memory;

                    // if (i64.load(tmp_ent + tag_off) == (tmp_va & ~0xFFF))
                    //   tmp_ha = tmp_va + i64.load(tmp_ent + 24)
                    // else
                    //   tmp_ha = call env.tlb_fill_slow(vm_ctx, tmp_va, access_kind)
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_ent_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, tag_off)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_va_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, -4096)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_and)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_eq)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.if_op) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_va_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_ent_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_load) or !emitUleb32(&body_buf, arena, 3) or !emitUleb32(&body_buf, arena, 24)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_add)) return .out_of_memory;
                    if (!emitSetLocal(&body_buf, arena, tlb_ha_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.else_op)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_va_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, access_kind)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.call) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory; // func 0 = tlb_fill_slow
                    if (!emitSetLocal(&body_buf, arena, tlb_ha_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;

                    // Perform load or store at `i32.wrap_i64(tmp_ha)`.
                    if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, tlb_ha_local)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    if (is_load) {
                        const lop: u8 = switch (width) {
                            1 => if (is_signed) WasmOp.i64_load8_s else WasmOp.i64_load8_u,
                            2 => if (is_signed) WasmOp.i64_load16_s else WasmOp.i64_load16_u,
                            4 => if (is_signed) WasmOp.i64_load32_s else WasmOp.i64_load32_u,
                            else => WasmOp.i64_load,
                        };
                        if (!body_buf.emitU8(arena, lop) or !emitUleb32(&body_buf, arena, 0) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!is_64) {
                            if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                        }
                        if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                    } else {
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, .i64)) return .out_of_memory;
                        const sop: u8 = switch (width) {
                            1 => WasmOp.i64_store8,
                            2 => WasmOp.i64_store16,
                            4 => WasmOp.i64_store32,
                            else => WasmOp.i64_store,
                        };
                        if (!body_buf.emitU8(arena, sop) or !emitUleb32(&body_buf, arena, 0) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                    }
                },
                .add, .sub, .mul, .sdiv, .udiv, .srem, .urem, .bit_and, .bit_or, .bit_xor, .shl, .shr_s, .shr_u, .rotl, .rotr => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, wty)) return .out_of_memory;
                    const wop: u8 = if (is_64) switch (inst.op) {
                        .add => WasmOp.i64_add,
                        .sub => WasmOp.i64_sub,
                        .mul => WasmOp.i64_mul,
                        .sdiv => WasmOp.i64_div_s,
                        .udiv => WasmOp.i64_div_u,
                        .srem => WasmOp.i64_rem_s,
                        .urem => WasmOp.i64_rem_u,
                        .bit_and => WasmOp.i64_and,
                        .bit_or => WasmOp.i64_or,
                        .bit_xor => WasmOp.i64_xor,
                        .shl => WasmOp.i64_shl,
                        .shr_s => WasmOp.i64_shr_s,
                        .shr_u => WasmOp.i64_shr_u,
                        .rotl => WasmOp.i64_rotl,
                        .rotr => WasmOp.i64_rotr,
                        else => unreachable,
                    } else switch (inst.op) {
                        .add => WasmOp.i32_add,
                        .sub => WasmOp.i32_sub,
                        .mul => WasmOp.i32_mul,
                        .sdiv => WasmOp.i32_div_s,
                        .udiv => WasmOp.i32_div_u,
                        .srem => WasmOp.i32_rem_s,
                        .urem => WasmOp.i32_rem_u,
                        .bit_and => WasmOp.i32_and,
                        .bit_or => WasmOp.i32_or,
                        .bit_xor => WasmOp.i32_xor,
                        .shl => WasmOp.i32_shl,
                        .shr_s => WasmOp.i32_shr_s,
                        .shr_u => WasmOp.i32_shr_u,
                        .rotl => WasmOp.i32_rotl,
                        .rotr => WasmOp.i32_rotr,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .clz, .ctz, .popcnt => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    const wop: u8 = if (is_64) switch (inst.op) {
                        .clz => WasmOp.i64_clz,
                        .ctz => WasmOp.i64_ctz,
                        .popcnt => WasmOp.i64_popcnt,
                        else => unreachable,
                    } else switch (inst.op) {
                        .clz => WasmOp.i32_clz,
                        .ctz => WasmOp.i32_ctz,
                        .popcnt => WasmOp.i32_popcnt,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .bswap => {
                    // Synthesize byte-swap using shifts/masks (zero extra locals via arg0 local).
                    if (!is_64) {
                        // ((x << 24) | ((x & 0xFF00) << 8) | ((x >> 8) & 0xFF00) | (x >> 24))
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 24)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_shl)) return .out_of_memory;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 0xFF00)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_and)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 8)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_shl)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_or)) return .out_of_memory;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 8)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_shr_u)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 0xFF00)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_and)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_or)) return .out_of_memory;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, 24)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_shr_u)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_or)) return .out_of_memory;
                    } else {
                        const shifts = [_]struct { dir_l: bool, mask: i64, sh: i64 }{
                            .{ .dir_l = true, .mask = 0x0000_0000_0000_00FF, .sh = 56 },
                            .{ .dir_l = true, .mask = 0x0000_0000_0000_FF00, .sh = 40 },
                            .{ .dir_l = true, .mask = 0x0000_0000_00FF_0000, .sh = 24 },
                            .{ .dir_l = true, .mask = 0x0000_0000_FF00_0000, .sh = 8 },
                            .{ .dir_l = false, .mask = 0x0000_0000_FF00_0000, .sh = 8 },
                            .{ .dir_l = false, .mask = 0x0000_0000_00FF_0000, .sh = 24 },
                            .{ .dir_l = false, .mask = 0x0000_0000_0000_FF00, .sh = 40 },
                            .{ .dir_l = false, .mask = 0x0000_0000_0000_00FF, .sh = 56 },
                        };
                        for (shifts, 0..) |s, si| {
                            if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                            if (s.dir_l) {
                                if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, s.mask)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_and)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, s.sh)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_shl)) return .out_of_memory;
                            } else {
                                if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, s.sh)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_shr_u)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, s.mask)) return .out_of_memory;
                                if (!body_buf.emitU8(arena, WasmOp.i64_and)) return .out_of_memory;
                            }
                            if (si > 0) {
                                if (!body_buf.emitU8(arena, WasmOp.i64_or)) return .out_of_memory;
                            }
                        }
                    }
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => {
                    const fty: ValType = if (inst.ty == .f64) .f64 else .f32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, fty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, fty)) return .out_of_memory;
                    const wop: u8 = if (fty == .f64) switch (inst.op) {
                        .fadd => 0xA0,
                        .fsub => 0xA1,
                        .fmul => 0xA2,
                        .fdiv => 0xA3,
                        .fmin => 0xA4,
                        .fmax => 0xA5,
                        else => unreachable,
                    } else switch (inst.op) {
                        .fadd => 0x92,
                        .fsub => 0x93,
                        .fmul => 0x94,
                        .fdiv => 0x95,
                        .fmin => 0x96,
                        .fmax => 0x97,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fsqrt, .fneg, .fabs => {
                    const fty: ValType = if (inst.ty == .f64) .f64 else .f32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, fty)) return .out_of_memory;
                    const wop: u8 = if (fty == .f64) switch (inst.op) {
                        .fabs => 0x99,
                        .fneg => 0x9A,
                        .fsqrt => 0x9F,
                        else => unreachable,
                    } else switch (inst.op) {
                        .fabs => 0x8B,
                        .fneg => 0x8C,
                        .fsqrt => 0x91,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fpromote => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .f32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, 0xBB)) return .out_of_memory; // f64.promote_f32
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fdemote => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .f64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, 0xB6)) return .out_of_memory; // f32.demote_f64
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fcmp_eq, .fcmp_ne, .fcmp_lt, .fcmp_le, .fcmp_gt, .fcmp_ge => {
                    const is_f64 = f.getInst(inst.arg0).ty == .f64;
                    const cty: ValType = if (is_f64) .f64 else .f32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, cty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, cty)) return .out_of_memory;
                    const wop: u8 = if (is_f64) switch (inst.op) {
                        .fcmp_eq => 0x61,
                        .fcmp_ne => 0x62,
                        .fcmp_lt => 0x63,
                        .fcmp_gt => 0x64,
                        .fcmp_le => 0x65,
                        .fcmp_ge => 0x66,
                        else => unreachable,
                    } else switch (inst.op) {
                        .fcmp_eq => 0x5B,
                        .fcmp_ne => 0x5C,
                        .fcmp_lt => 0x5D,
                        .fcmp_gt => 0x5E,
                        .fcmp_le => 0x5F,
                        .fcmp_ge => 0x60,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fcvt_from_sint, .fcvt_from_uint => {
                    const src_is_64 = (srkTypeToWasm(f.getInst(inst.arg0).ty) orelse .i32) == .i64;
                    const sty: ValType = if (src_is_64) .i64 else .i32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, sty)) return .out_of_memory;
                    const is_f64 = inst.ty == .f64;
                    const is_signed = inst.op == .fcvt_from_sint;
                    const wop: u8 = if (is_f64)
                        (if (src_is_64) (if (is_signed) 0xB9 else 0xBA) else (if (is_signed) 0xB7 else 0xB8))
                    else
                        (if (src_is_64) (if (is_signed) 0xB4 else 0xB5) else (if (is_signed) 0xB2 else 0xB3));
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fcvt_to_sint, .fcvt_to_uint => {
                    const src_is_f64 = f.getInst(inst.arg0).ty == .f64;
                    const sty: ValType = if (src_is_f64) .f64 else .f32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, sty)) return .out_of_memory;
                    const is_signed = inst.op == .fcvt_to_sint;
                    const wop: u8 = if (is_64)
                        (if (src_is_f64) (if (is_signed) 0xB0 else 0xB1) else (if (is_signed) 0xAE else 0xAF))
                    else
                        (if (src_is_f64) (if (is_signed) 0xAA else 0xAB) else (if (is_signed) 0xA8 else 0xA9));
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .fcvt_to_sint_sat, .fcvt_to_uint_sat => {
                    const src_is_f64 = f.getInst(inst.arg0).ty == .f64;
                    const sty: ValType = if (src_is_f64) .f64 else .f32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, sty)) return .out_of_memory;
                    const is_signed = inst.op == .fcvt_to_sint_sat;
                    const sub: u32 = if (is_64)
                        (if (src_is_f64) (if (is_signed) 6 else 7) else (if (is_signed) 4 else 5))
                    else
                        (if (src_is_f64) (if (is_signed) 2 else 3) else (if (is_signed) 0 else 1));
                    if (!body_buf.emitU8(arena, WasmOp.prefix_fc) or !emitUleb32(&body_buf, arena, sub)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => {
                    const cmp_is_64 = (srkTypeToWasm(f.getInst(inst.arg0).ty) orelse .i32) == .i64;
                    const cty: ValType = if (cmp_is_64) .i64 else .i32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, cty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, cty)) return .out_of_memory;
                    const wop: u8 = if (cmp_is_64) switch (inst.op) {
                        .icmp_eq => WasmOp.i64_eq,
                        .icmp_ne => WasmOp.i64_ne,
                        .icmp_slt => WasmOp.i64_lt_s,
                        .icmp_sle => WasmOp.i64_le_s,
                        .icmp_sgt => WasmOp.i64_gt_s,
                        .icmp_sge => WasmOp.i64_ge_s,
                        .icmp_ult => WasmOp.i64_lt_u,
                        .icmp_ule => WasmOp.i64_le_u,
                        .icmp_ugt => WasmOp.i64_gt_u,
                        .icmp_uge => WasmOp.i64_ge_u,
                        else => unreachable,
                    } else switch (inst.op) {
                        .icmp_eq => WasmOp.i32_eq,
                        .icmp_ne => WasmOp.i32_ne,
                        .icmp_slt => WasmOp.i32_lt_s,
                        .icmp_sle => WasmOp.i32_le_s,
                        .icmp_sgt => WasmOp.i32_gt_s,
                        .icmp_sge => WasmOp.i32_ge_s,
                        .icmp_ult => WasmOp.i32_lt_u,
                        .icmp_ule => WasmOp.i32_le_u,
                        .icmp_ugt => WasmOp.i32_gt_u,
                        .icmp_uge => WasmOp.i32_ge_u,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .sext => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_extend_i32_s)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .zext => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_extend_i32_u)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .trunc => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i32_wrap_i64)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .bitcast => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .extend8_s => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, if (is_64) WasmOp.i64_extend8_s else WasmOp.i32_extend8_s)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .extend16_s => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, if (is_64) WasmOp.i64_extend16_s else WasmOp.i32_extend16_s)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .extend32_s => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.i64_extend32_s)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .select => {
                    const cond_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, wty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, wty)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, cond_id, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.select)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .lin_load, .lin_load8_s, .lin_load8_u, .lin_load16_s, .lin_load16_u, .lin_load32_s, .lin_load32_u => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    const wop: u8 = switch (inst.op) {
                        .lin_load => if (is_64) WasmOp.i64_load else WasmOp.i32_load,
                        .lin_load8_s => if (is_64) WasmOp.i64_load8_s else WasmOp.i32_load8_s,
                        .lin_load8_u => if (is_64) WasmOp.i64_load8_u else WasmOp.i32_load8_u,
                        .lin_load16_s => if (is_64) WasmOp.i64_load16_s else WasmOp.i32_load16_s,
                        .lin_load16_u => if (is_64) WasmOp.i64_load16_u else WasmOp.i32_load16_u,
                        .lin_load32_s => WasmOp.i64_load32_s,
                        .lin_load32_u => WasmOp.i64_load32_u,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop) or !emitUleb32(&body_buf, arena, 0) or !emitUleb32(&body_buf, arena, inst.aux)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .lin_store, .lin_store8, .lin_store16, .lin_store32 => {
                    const val_is_64 = (srkTypeToWasm(f.getInst(inst.arg1).ty) orelse .i32) == .i64;
                    const vty: ValType = if (val_is_64) .i64 else .i32;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, vty)) return .out_of_memory;
                    const wop: u8 = switch (inst.op) {
                        .lin_store => if (val_is_64) WasmOp.i64_store else WasmOp.i32_store,
                        .lin_store8 => if (val_is_64) WasmOp.i64_store8 else WasmOp.i32_store8,
                        .lin_store16 => if (val_is_64) WasmOp.i64_store16 else WasmOp.i32_store16,
                        .lin_store32 => if (val_is_64) WasmOp.i64_store32 else WasmOp.i32_store,
                        else => unreachable,
                    };
                    if (!body_buf.emitU8(arena, wop) or !emitUleb32(&body_buf, arena, 0) or !emitUleb32(&body_buf, arena, inst.aux)) return .out_of_memory;
                },
                .lin_memory_size => {
                    if (!body_buf.emitU8(arena, WasmOp.memory_size) or !body_buf.emitU8(arena, 0x00)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .lin_memory_grow => {
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.memory_grow) or !body_buf.emitU8(arena, 0x00)) return .out_of_memory;
                    if (dst_loc != 0xFFFF_FFFF and !emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                },
                .lin_memory_copy => {
                    const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, .i32)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, len_id, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.prefix_fc) or !emitUleb32(&body_buf, arena, WasmOp.memory_copy_sub)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, 0x00) or !body_buf.emitU8(arena, 0x00)) return .out_of_memory;
                },
                .lin_memory_fill => {
                    const len_id: op_mod.ValueId = @enumFromInt(inst.aux);
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg1, .i32)) return .out_of_memory;
                    if (!emitGetVal(&body_buf, arena, f, &lmap, len_id, .i32)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, WasmOp.prefix_fc) or !emitUleb32(&body_buf, arena, WasmOp.memory_fill_sub)) return .out_of_memory;
                    if (!body_buf.emitU8(arena, 0x00)) return .out_of_memory;
                },
                .br => {
                    if (multi_block) {
                        if (!emitJumpToBlock(&body_buf, arena, lmap.pc_local, inst.aux, despatch_depth)) return .out_of_memory;
                    }
                },
                .br_if => {
                    if (multi_block) {
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.if_op) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
                        if (!emitJumpToBlock(&body_buf, arena, lmap.pc_local, blk.succ0.index(), despatch_depth + 1)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.else_op)) return .out_of_memory;
                        if (!emitJumpToBlock(&body_buf, arena, lmap.pc_local, blk.succ1.index(), despatch_depth + 1)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
                    }
                },
                .br_table => {
                    if (multi_block) {
                        const tbl = f.br_tables.items[inst.aux];
                        for (0..tbl.count) |ci| {
                            if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                            if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, @intCast(ci))) return .out_of_memory;
                            if (!body_buf.emitU8(arena, WasmOp.i32_eq)) return .out_of_memory;
                            if (!body_buf.emitU8(arena, WasmOp.if_op) or !body_buf.emitU8(arena, 0x40)) return .out_of_memory;
                            if (!emitJumpToBlock(&body_buf, arena, lmap.pc_local, f.br_targets.items[tbl.start + ci], despatch_depth + 1)) return .out_of_memory;
                            if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
                        }
                        if (!emitJumpToBlock(&body_buf, arena, lmap.pc_local, tbl.default_target, despatch_depth)) return .out_of_memory;
                    }
                },
                .call => {
                    if (opts.mode == .standalone and inst.aux < f.call_spans.items.len) {
                        const span = f.call_spans.items[inst.aux];
                        for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                            const aty = srkTypeToWasm(f.getInst(av).ty) orelse .i32;
                            if (!emitGetVal(&body_buf, arena, f, &lmap, av, aty)) return .out_of_memory;
                        }
                        if (!body_buf.emitU8(arena, WasmOp.call) or !emitUleb32(&body_buf, arena, opts.imported_func_count + span.target_id)) return .out_of_memory;
                        if (inst.ty != .void and dst_loc != 0xFFFF_FFFF) {
                            if (!emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                        } else if (inst.ty != .void) {
                            if (!body_buf.emitU8(arena, WasmOp.drop)) return .out_of_memory;
                        }
                    } else {
                        return .jit_unsupported;
                    }
                },
                .call_indirect => {
                    if (opts.mode == .standalone and inst.aux < f.call_spans.items.len and inst.aux < opts.call_indirect_type_map.len) {
                        const span = f.call_spans.items[inst.aux];
                        for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                            const aty = srkTypeToWasm(f.getInst(av).ty) orelse .i32;
                            if (!emitGetVal(&body_buf, arena, f, &lmap, av, aty)) return .out_of_memory;
                        }
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i32)) return .out_of_memory;
                        const type_idx = opts.call_indirect_type_map[inst.aux];
                        if (!body_buf.emitU8(arena, 0x11) or !emitUleb32(&body_buf, arena, type_idx) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (inst.ty != .void and dst_loc != 0xFFFF_FFFF) {
                            if (!emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                        } else if (inst.ty != .void) {
                            if (!body_buf.emitU8(arena, WasmOp.drop)) return .out_of_memory;
                        }
                    } else {
                        return .jit_unsupported;
                    }
                },
                .call_host => {
                    if (opts.mode == .standalone and inst.aux < f.call_spans.items.len and spanTargetMapped(opts.host_import_map, f.call_spans.items[inst.aux].target_id)) {
                        const span = f.call_spans.items[inst.aux];
                        for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                            const aty = srkTypeToWasm(f.getInst(av).ty) orelse .i32;
                            if (!emitGetVal(&body_buf, arena, f, &lmap, av, aty)) return .out_of_memory;
                        }
                        const imp_idx = opts.host_import_map[span.target_id];
                        if (!body_buf.emitU8(arena, WasmOp.call) or !emitUleb32(&body_buf, arena, imp_idx)) return .out_of_memory;
                        if (inst.ty != .void and dst_loc != 0xFFFF_FFFF) {
                            if (!emitSetLocal(&body_buf, arena, dst_loc)) return .out_of_memory;
                        } else if (inst.ty != .void) {
                            if (!body_buf.emitU8(arena, WasmOp.drop)) return .out_of_memory;
                        }
                    } else {
                        return .jit_unsupported;
                    }
                },
                .trap => {
                    if (is_vmctx) {
                        // Store `VmError.unreachable_trap` (7) at `[vm_ctx + 104]` and return 0.
                        if (!body_buf.emitU8(arena, WasmOp.local_get) or !emitUleb32(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&body_buf, arena, @intFromEnum(errors.VmError.unreachable_trap))) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i32_store) or !emitUleb32(&body_buf, arena, 2) or !emitUleb32(&body_buf, arena, 104)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 0)) return .out_of_memory;
                        if (!body_buf.emitU8(arena, WasmOp.return_op)) return .out_of_memory;
                    } else {
                        if (!body_buf.emitU8(arena, WasmOp.unreachable_op)) return .out_of_memory;
                    }
                },
                .ret => {
                    if (is_vmctx) {
                        if (!inst.arg0.isNone()) {
                            if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, .i64)) return .out_of_memory;
                        } else {
                            if (!body_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&body_buf, arena, 0)) return .out_of_memory;
                        }
                    } else if (f.result_type != .void) {
                        const rty = srkTypeToWasm(f.result_type) orelse return .jit_unsupported;
                        if (!emitGetVal(&body_buf, arena, f, &lmap, inst.arg0, rty)) return .out_of_memory;
                    }
                    if (!body_buf.emitU8(arena, WasmOp.return_op)) return .out_of_memory;
                },
                else => return .jit_unsupported,
            }
        }
    }

    if (multi_block) {
        if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory; // end $dispatch loop
        if (!body_buf.emitU8(arena, WasmOp.unreachable_op)) return .out_of_memory;
    }
    if (!body_buf.emitU8(arena, WasmOp.end)) return .out_of_memory; // end function

    // Wrap function body inside Code section (1 body).
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
    if (!emitUleb32(&sec_buf, arena, @intCast(body_buf.bytes.items.len))) return .out_of_memory;
    if (!sec_buf.emitSlice(arena, body_buf.bytes.items)) return .out_of_memory;
    if (!emitSection(out, arena, .code_sec, sec_buf.bytes.items)) return .out_of_memory;

    return .none;
}

fn spanTargetMapped(map: []const u32, host_id: u16) bool {
    return host_id < map.len and map[host_id] != 0xFFFF_FFFF;
}

/// Emits a complete, self-contained multi-function Core 2.0 `.wasm` module
/// from a decoded `SrkModule` (emitting `"env"` host imports, shifting defined
/// function indices, wiring mutable `SP_GLOBAL_ID = 0`, merging `data_slab`
/// into an active data segment, exporting all `fn_export` symbols, and emitting
/// `func_table` as a `funcref` table + active element segment).
pub fn emitWasmSrkModule(
    arena: *arena_mod.PalArena,
    mod: *@import("../srk/wire.zig").SrkModule,
    out: *codebuf.CodeBuf,
) errors.VmError {
    const wire = @import("../srk/wire.zig");
    out.bytes.clearRetainingCapacity();

    // Wasm magic + version 1
    if (!out.emitSlice(arena, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 })) return .out_of_memory;

    var sec_buf: codebuf.CodeBuf = .{};
    defer sec_buf.deinit(arena);

    const n_imports: u32 = @intCast(mod.host_imports.items.len);
    const n_funcs: u32 = @intCast(mod.funcs.items.len);

    var host_import_map: [64]u32 = @splat(0xFFFF_FFFF);
    for (mod.host_imports.items, 0..) |imp, idx| {
        if (imp.host_id < host_import_map.len) {
            host_import_map[imp.host_id] = @intCast(idx);
        }
    }

    var indirect_type_count: u32 = 0;
    for (mod.funcs.items) |*f| {
        for (f.insts.items) |inst| {
            if (inst.op == .call_indirect and inst.aux < f.call_spans.items.len) {
                indirect_type_count += 1;
            }
        }
    }

    // 1. Type section: `n_imports` host import types, `n_funcs` defined function types,
    // then `indirect_type_count` call_indirect site types.
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, n_imports + n_funcs + indirect_type_count)) return .out_of_memory;
    for (mod.host_imports.items) |imp| {
        // Infer parameter/result types from the first `call_host` site targeting `imp.host_id`.
        var found_sig = false;
        for (mod.funcs.items) |*f| {
            for (f.insts.items) |inst| {
                if (inst.op == .call_host and inst.aux < f.call_spans.items.len) {
                    const span = f.call_spans.items[inst.aux];
                    if (span.target_id == imp.host_id) {
                        if (!sec_buf.emitU8(arena, 0x60)) return .out_of_memory;
                        if (!emitUleb32(&sec_buf, arena, span.count)) return .out_of_memory;
                        for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                            const aty = srkTypeToWasm(f.getInst(av).ty) orelse .i32;
                            if (!sec_buf.emitU8(arena, @intFromEnum(aty))) return .out_of_memory;
                        }
                        if (inst.ty == .void) {
                            if (!emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
                        } else {
                            const rty = srkTypeToWasm(inst.ty) orelse .i32;
                            if (!emitUleb32(&sec_buf, arena, 1) or !sec_buf.emitU8(arena, @intFromEnum(rty))) return .out_of_memory;
                        }
                        found_sig = true;
                        break;
                    }
                }
            }
            if (found_sig) break;
        }
        if (!found_sig) {
            // Fallback empty signature `() -> ()` if host import is declared but unreferenced.
            if (!sec_buf.emitSlice(arena, &.{ 0x60, 0x00, 0x00 })) return .out_of_memory;
        }
    }
    for (mod.funcs.items) |*f| {
        if (!sec_buf.emitU8(arena, 0x60)) return .out_of_memory;
        if (!emitUleb32(&sec_buf, arena, f.param_count)) return .out_of_memory;
        const b0 = if (f.blocks.items.len > 0) f.blocks.items[0] else func_mod.SrkBlock{};
        for (0..f.param_count) |p| {
            const pty: ValType = if (p < b0.param_count and (b0.param_start + p) < f.insts.items.len)
                (srkTypeToWasm(f.insts.items[b0.param_start + p].ty) orelse .i32)
            else
                .i64;
            if (!sec_buf.emitU8(arena, @intFromEnum(pty))) return .out_of_memory;
        }
        if (f.result_type == .void) {
            if (!emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
        } else {
            const rty = srkTypeToWasm(f.result_type) orelse .i32;
            if (!emitUleb32(&sec_buf, arena, 1) or !sec_buf.emitU8(arena, @intFromEnum(rty))) return .out_of_memory;
        }
    }
    var indirect_type_cursor: u32 = n_imports + n_funcs;
    var indirect_type_maps = arena.allocSlice([]u32, n_funcs) orelse return .out_of_memory;
    defer {
        for (indirect_type_maps) |sl| {
            if (sl.len > 0) arena.freeSlice(sl);
        }
        arena.freeSlice(indirect_type_maps);
    }
    for (mod.funcs.items, 0..) |*f, fi| {
        if (f.call_spans.items.len == 0) {
            indirect_type_maps[fi] = &.{};
            continue;
        }
        const tmap = arena.allocSlice(u32, f.call_spans.items.len) orelse return .out_of_memory;
        @memset(tmap, 0);
        indirect_type_maps[fi] = tmap;
        for (f.insts.items) |inst| {
            if (inst.op == .call_indirect and inst.aux < f.call_spans.items.len) {
                const span = f.call_spans.items[inst.aux];
                if (!sec_buf.emitU8(arena, 0x60)) return .out_of_memory;
                if (!emitUleb32(&sec_buf, arena, span.count)) return .out_of_memory;
                for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                    const aty = srkTypeToWasm(f.getInst(av).ty) orelse .i32;
                    if (!sec_buf.emitU8(arena, @intFromEnum(aty))) return .out_of_memory;
                }
                if (inst.ty == .void) {
                    if (!emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
                } else {
                    const rty = srkTypeToWasm(inst.ty) orelse .i32;
                    if (!emitUleb32(&sec_buf, arena, 1) or !sec_buf.emitU8(arena, @intFromEnum(rty))) return .out_of_memory;
                }
                tmap[inst.aux] = indirect_type_cursor;
                indirect_type_cursor += 1;
            }
        }
    }
    if (!emitSection(out, arena, .type_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 2. Import section (`env.<host_import>` functions)
    if (n_imports > 0) {
        sec_buf.bytes.clearRetainingCapacity();
        if (!emitUleb32(&sec_buf, arena, n_imports)) return .out_of_memory;
        for (mod.host_imports.items, 0..) |*imp, idx| {
            if (!emitName(&sec_buf, arena, "env")) return .out_of_memory;
            if (!emitName(&sec_buf, arena, imp.name.items)) return .out_of_memory;
            if (!sec_buf.emitU8(arena, 0x00) or !emitUleb32(&sec_buf, arena, @intCast(idx))) return .out_of_memory;
        }
        if (!emitSection(out, arena, .import_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    // 3. Function section (defined func i uses type `n_imports + i`)
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, n_funcs)) return .out_of_memory;
    for (0..n_funcs) |fi| {
        if (!emitUleb32(&sec_buf, arena, n_imports + @as(u32, @intCast(fi)))) return .out_of_memory;
    }
    if (!emitSection(out, arena, .func_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 4. Table section (funcref table when func_table is non-empty)
    if (mod.func_table.items.len > 0) {
        const tlen: u32 = @intCast(mod.func_table.items.len);
        sec_buf.bytes.clearRetainingCapacity();
        if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
        if (!sec_buf.emitU8(arena, 0x70)) return .out_of_memory; // funcref
        if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // min only
        if (!emitUleb32(&sec_buf, arena, tlen)) return .out_of_memory;
        if (!emitSection(out, arena, .table_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    // 5. Memory section (covering data_slab + 1 MiB linear stack)
    const min_pages: u32 = @max(16, @as(u32, @intCast((mod.data_slab.items.len + 1024 * 1024 + 65535) / 65536)));
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
    if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // min only
    if (!emitUleb32(&sec_buf, arena, min_pages)) return .out_of_memory;
    if (!emitSection(out, arena, .memory_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 6. Global section: mutable i64 global 0 (`SP_GLOBAL_ID`) initialized to linear stack top.
    const stack_top: i64 = @intCast((@as(u64, min_pages) * 65536) & ~@as(u64, 15));
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
    if (!sec_buf.emitU8(arena, @intFromEnum(ValType.i64))) return .out_of_memory;
    if (!sec_buf.emitU8(arena, 0x01)) return .out_of_memory; // mutable
    if (!sec_buf.emitU8(arena, WasmOp.i64_const) or !emitSleb64(&sec_buf, arena, stack_top) or !sec_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
    if (!emitSection(out, arena, .global_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 7. Export section (all fn_export symbols + "memory")
    var exp_count: u32 = 1; // memory
    for (mod.symbols.items) |*sym| {
        if (sym.kind == wire.SymbolKind.fn_export and sym.target_idx < n_funcs) exp_count += 1;
    }
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, exp_count)) return .out_of_memory;
    if (!emitName(&sec_buf, arena, "memory")) return .out_of_memory;
    if (!sec_buf.emitU8(arena, 0x02) or !emitUleb32(&sec_buf, arena, 0)) return .out_of_memory;
    for (mod.symbols.items) |*sym| {
        if (sym.kind == wire.SymbolKind.fn_export and sym.target_idx < n_funcs) {
            if (!emitName(&sec_buf, arena, sym.name.items)) return .out_of_memory;
            if (!sec_buf.emitU8(arena, 0x00) or !emitUleb32(&sec_buf, arena, n_imports + sym.target_idx)) return .out_of_memory;
        }
    }
    if (!emitSection(out, arena, .export_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 8. Element section (active segment populating funcref table)
    if (mod.func_table.items.len > 0) {
        const tlen: u32 = @intCast(mod.func_table.items.len);
        sec_buf.bytes.clearRetainingCapacity();
        if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
        if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // active, table 0
        if (!sec_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&sec_buf, arena, 0) or !sec_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
        if (!emitUleb32(&sec_buf, arena, tlen)) return .out_of_memory;
        for (mod.func_table.items) |fn_idx| {
            if (!emitUleb32(&sec_buf, arena, n_imports + fn_idx)) return .out_of_memory;
        }
        if (!emitSection(out, arena, .elem_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    // 9. Code section: compile each function body (standalone multi-function ABI).
    sec_buf.bytes.clearRetainingCapacity();
    if (!emitUleb32(&sec_buf, arena, n_funcs)) return .out_of_memory;
    var tmp_mod: codebuf.CodeBuf = .{};
    defer tmp_mod.deinit(arena);
    for (mod.funcs.items, 0..) |*f_mut, fi| {
        tmp_mod.bytes.clearRetainingCapacity();
        const err = emitWasmModule(arena, f_mut, .{
            .mode = .standalone,
            .run_opt_passes = true,
            .imported_func_count = n_imports,
            .host_import_map = &host_import_map,
            .call_indirect_type_map = indirect_type_maps[fi],
            .use_wasm_globals = true,
        }, &tmp_mod);
        if (err != .none) return err;
        // Extract the single function body from the trailing Code section of `tmp_mod`.
        const body = extractSingleCodeBody(tmp_mod.bytes.items) orelse return .jit_compile_failed;
        if (!emitUleb32(&sec_buf, arena, @intCast(body.len))) return .out_of_memory;
        if (!sec_buf.emitSlice(arena, body)) return .out_of_memory;
    }
    if (!emitSection(out, arena, .code_sec, sec_buf.bytes.items)) return .out_of_memory;

    // 8. Data section (active segment at offset 0 for mod.data_slab)
    if (mod.data_slab.items.len > 0) {
        sec_buf.bytes.clearRetainingCapacity();
        if (!emitUleb32(&sec_buf, arena, 1)) return .out_of_memory;
        if (!sec_buf.emitU8(arena, 0x00)) return .out_of_memory; // active, mem 0
        if (!sec_buf.emitU8(arena, WasmOp.i32_const) or !emitSleb32(&sec_buf, arena, 0) or !sec_buf.emitU8(arena, WasmOp.end)) return .out_of_memory;
        if (!emitUleb32(&sec_buf, arena, @intCast(mod.data_slab.items.len))) return .out_of_memory;
        if (!sec_buf.emitSlice(arena, mod.data_slab.items)) return .out_of_memory;
        if (!emitSection(out, arena, .data_sec, sec_buf.bytes.items)) return .out_of_memory;
    }

    return .none;
}

fn readUleb32Slice(bytes: []const u8, pos: *usize) ?u32 {
    var result: u32 = 0;
    var shift: u5 = 0;
    while (pos.* < bytes.len) {
        const b = bytes[pos.*];
        pos.* += 1;
        result |= @as(u32, b & 0x7F) << shift;
        if ((b & 0x80) == 0) return result;
        if (shift >= 28) return null;
        shift += 7;
    }
    return null;
}

fn extractSingleCodeBody(wasm: []const u8) ?[]const u8 {
    if (wasm.len < 8) return null;
    var pos: usize = 8;
    while (pos < wasm.len) {
        const sec_id = wasm[pos];
        pos += 1;
        const sec_len = readUleb32Slice(wasm, &pos) orelse return null;
        if (pos + sec_len > wasm.len) return null;
        if (sec_id == @intFromEnum(SectionId.code_sec)) {
            var cpos = pos;
            const count = readUleb32Slice(wasm, &cpos) orelse return null;
            if (count != 1) return null;
            const blen = readUleb32Slice(wasm, &cpos) orelse return null;
            if (cpos + blen > pos + sec_len) return null;
            return wasm[cpos .. cpos + blen];
        }
        pos += sec_len;
    }
    return null;
}

test "WASM Dynamic Emitter compiles multi-block factorial loop and round-trips through WASM frontend identically to Cold Interpreter" {
    const wasm_decoder = @import("../frontend/wasm/decoder.zig");
    const wasm_translate = @import("../frontend/wasm/translate.zig");
    const frame_mod = @import("../interp/frame.zig");
    const despatch = @import("../interp/despatch.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Build iterative factorial(n: i32) -> i32 in SSA Runtime Kernel:
    //   acc = 1; i = n;
    //   while (i > 1) { acc = acc * i; i = i - 1; }
    //   return acc;
    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);

    const b_entry = f.createBlock(&arena).?;
    const b_loop = f.createBlock(&arena).?;
    const b_body = f.createBlock(&arena).?;
    const b_exit = f.createBlock(&arena).?;

    const pn = f.emitBlockParam(&arena, b_entry, .i32).?;
    const c1 = f.emitConstI32(&arena, b_entry, 1).?;
    _ = f.appendInst(&arena, b_entry, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = pn, .aux = 0 }).?;
    _ = f.appendInst(&arena, b_entry, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = c1, .aux = 1 }).?;
    _ = f.emitBr(&arena, b_entry, b_loop).?;

    f.beginBlock(b_loop);
    const cur_i = f.appendInst(&arena, b_loop, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 0 }).?;
    const one_cmp = f.emitConstI32(&arena, b_loop, 1).?;
    const cond = f.emitBinary(&arena, b_loop, .icmp_sgt, .i32, cur_i, one_cmp).?;
    _ = f.emitBrIf(&arena, b_loop, cond, b_body, b_exit).?;

    f.beginBlock(b_body);
    const acc0 = f.appendInst(&arena, b_body, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 1 }).?;
    const iv0 = f.appendInst(&arena, b_body, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 0 }).?;
    const acc1 = f.emitBinary(&arena, b_body, .mul, .i32, acc0, iv0).?;
    const one_sub = f.emitConstI32(&arena, b_body, 1).?;
    const iv1 = f.emitBinary(&arena, b_body, .sub, .i32, iv0, one_sub).?;
    _ = f.appendInst(&arena, b_body, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = acc1, .aux = 1 }).?;
    _ = f.appendInst(&arena, b_body, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = iv1, .aux = 0 }).?;
    _ = f.emitBr(&arena, b_body, b_loop).?;

    f.beginBlock(b_exit);
    const res = f.appendInst(&arena, b_exit, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 1 }).?;
    _ = f.emitRet(&arena, b_exit, res).?;

    // Emit valid Core 2.0 WASM module!
    var wasm_bytes: codebuf.CodeBuf = .{};
    defer wasm_bytes.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitWasmModule(&arena, &f, .{ .mode = .standalone }, &wasm_bytes));
    try std.testing.expect(wasm_bytes.bytes.items.len > 16);

    // Decode & instantiate the emitted WASM module via our own WASM frontend and run f(7) == 5040!
    var mod: wasm_decoder.WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_decoder.decodeModule(&arena, wasm_bytes.bytes.items, &mod));
    const export_idx = mod.findExportFunc("f").?;

    const inst_res = wasm_translate.WasmInstance.init(&arena, &mod, null);
    try std.testing.expect(!inst_res.isErr());
    var inst = inst_res.ok;
    defer inst.deinit(&arena);

    const rt_fn = inst.ensureTranslated(export_idx).?;
    var env: despatch.InterpEnv = .{
        .arena = &arena,
        .funcs = inst.func_ptrs,
    };
    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, rt_fn, &.{7}, 0, false));
    try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 5040), fiber.return_value);
}

test "WASM Dynamic Emitter emits valid VmCtx ABI module with globals and trap_code" {
    const wasm_decoder = @import("../frontend/wasm/decoder.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .i32).?;
    const b = f.emitBlockParam(&arena, b0, .i32).?;
    const s = f.emitBinary(&arena, b0, .add, .i32, a, b).?;
    _ = f.appendInst(&arena, b0, .{ .op = .global_set, .ty = .void, .flags = op_mod.Opcode.global_set.defaultFlags(), .arg0 = s, .aux = 0 }).?;
    const g = f.appendInst(&arena, b0, .{ .op = .global_get, .ty = .i32, .flags = op_mod.Opcode.global_get.defaultFlags(), .aux = 0 }).?;
    _ = f.emitRet(&arena, b0, g).?;

    var wasm_bytes: codebuf.CodeBuf = .{};
    defer wasm_bytes.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitWasmModule(&arena, &f, .{ .mode = .vmctx }, &wasm_bytes));

    var mod: wasm_decoder.WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_decoder.decodeModule(&arena, wasm_bytes.bytes.items, &mod));
    try std.testing.expect(mod.findExportFunc("f") != null);
}

test "emitWasmSrkModule runs multi-function bswap and f64 inside Hourglass WASM runtime" {
    const wasm_decoder = @import("../frontend/wasm/decoder.zig");
    const wasm_translate = @import("../frontend/wasm/translate.zig");
    const frame_mod = @import("../interp/frame.zig");
    const despatch = @import("../interp/despatch.zig");
    const wire = @import("../srk/wire.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: wire.SrkModule = .{};
    defer mod.deinit(&arena);
    const zero_slab: [16]u8 = @splat(0);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, &zero_slab));
    var sym: wire.Symbol = .{ .kind = .fn_export, .target_idx = 0 };
    try std.testing.expect(sym.name.appendSlice(&arena, "main"));
    try std.testing.expect(mod.symbols.append(&arena, sym));

    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 0, .local_count = 0, .result_type = .i32 };
    const b0 = f.createBlock(&arena).?;
    const c_val = f.emitConstI32(&arena, b0, @bitCast(@as(u32, 0x1234_5678))).?;
    const sw = f.appendInst(&arena, b0, .{ .op = .bswap, .ty = .i32, .flags = op_mod.Opcode.bswap.defaultFlags(), .arg0 = c_val }).?;
    const f_a = f.emitConstF64(&arena, b0, 1.5).?;
    const f_b = f.emitConstF64(&arena, b0, 2.75).?;
    const f_sum = f.emitBinary(&arena, b0, .fadd, .f64, f_a, f_b).?;
    const f_gt = f.emitBinary(&arena, b0, .fcmp_gt, .i32, f_sum, f_b).?;
    const f_int = f.appendInst(&arena, b0, .{ .op = .fcvt_to_sint_sat, .ty = .i32, .flags = op_mod.Opcode.fcvt_to_sint_sat.defaultFlags(), .arg0 = f_sum }).?;
    const comb = f.emitBinary(&arena, b0, .add, .i32, f_int, f_gt).?; // int(4.25) + 1 = 5
    const out_val = f.emitBinary(&arena, b0, .add, .i32, sw, comb).?; // 0x78563412 + 5 = 0x78563417
    // Call helper function (func 1) indirectly via func_table[0] -> returns 10.
    try std.testing.expect(mod.func_table.append(&arena, 1));
    const slot0 = f.appendInst(&arena, b0, .{ .op = .func_addr, .ty = .i32, .flags = op_mod.Opcode.func_addr.defaultFlags(), .aux = 0 }).?;
    const a_start: u32 = @intCast(f.arg_pool.items.len);
    try std.testing.expect(f.arg_pool.append(&arena, comb)); // arg = 5
    const sp_idx: u32 = @intCast(f.call_spans.items.len);
    try std.testing.expect(f.call_spans.append(&arena, .{ .start = a_start, .count = 1, .target_id = 0 }));
    const ind_res = f.appendInst(&arena, b0, .{ .op = .call_indirect, .ty = .i32, .flags = op_mod.Opcode.call_indirect.defaultFlags(), .arg0 = slot0, .aux = sp_idx }).?;
    const total = f.emitBinary(&arena, b0, .add, .i32, out_val, ind_res).?; // 0x78563417 + 10 = 0x78563421
    _ = f.emitRet(&arena, b0, total).?;
    try std.testing.expect(mod.funcs.append(&arena, f));

    var callee: func_mod.SrkFunc = .{ .id = 1, .param_count = 1, .local_count = 1, .result_type = .i32 };
    const cb0 = callee.createBlock(&arena).?;
    const cp0 = callee.emitBlockParam(&arena, cb0, .i32).?;
    const c2 = callee.emitConstI32(&arena, cb0, 2).?;
    const c_prod = callee.emitBinary(&arena, cb0, .mul, .i32, cp0, c2).?;
    _ = callee.emitRet(&arena, cb0, c_prod).?;
    try std.testing.expect(mod.funcs.append(&arena, callee));

    var wasm_bytes: codebuf.CodeBuf = .{};
    defer wasm_bytes.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitWasmSrkModule(&arena, &mod, &wasm_bytes));

    var wmod: wasm_decoder.WasmModule = .{};
    defer wmod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_decoder.decodeModule(&arena, wasm_bytes.bytes.items, &wmod));
    const exp = wmod.findExportFunc("main").?;

    const TestMem = struct {
        fn reserve(ctx: ?*anyopaque, size: usize) ?[*]u8 {
            const ar: *arena_mod.PalArena = @ptrCast(@alignCast(ctx.?));
            const sl = ar.allocSlice(u8, size) orelse return null;
            return sl.ptr;
        }
        fn commit(_: ?*anyopaque, _: [*]u8, _: usize) bool {
            return true;
        }
        fn release(ctx: ?*anyopaque, ptr: [*]u8, size: usize) void {
            const ar: *arena_mod.PalArena = @ptrCast(@alignCast(ctx.?));
            ar.freeSlice(ptr[0..size]);
        }
    };
    const linear_slab = @import("../mem/linear_slab.zig");
    const backing: linear_slab.SlabBacking = .{
        .ctx = &arena,
        .reserve_fn = &TestMem.reserve,
        .commit_fn = &TestMem.commit,
        .release_fn = &TestMem.release,
    };
    const inst_res = wasm_translate.WasmInstance.init(&arena, &wmod, backing);
    try std.testing.expect(!inst_res.isErr());
    var inst = inst_res.ok;
    defer inst.deinit(&arena);

    const rt_fn = inst.ensureTranslated(exp - wmod.imported_func_count).?;
    var env: despatch.InterpEnv = .{
        .arena = &arena,
        .funcs = inst.func_ptrs,
        .lazy_ctx = &inst,
        .lazy_resolve_fn = &wasm_translate.WasmInstance.lazyResolveCallback,
        .globals = inst.globals,
        .func_table = inst.func_table,
    };
    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, rt_fn, &.{}, 0, false));
    try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u32, 0x7856_3421), @as(u32, @truncate(fiber.return_value)));
}
