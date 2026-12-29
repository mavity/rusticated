//! Lean self-hosted relocation-free AMD64 (`x86_64`) instruction encoder over
//! `CodeBuf`. Pins `r15` to `*VmCtx` and follows Win64 `pal_cc` conventions.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const codebuf = @import("codebuf.zig");

pub const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15_vmctx = 15,

    pub inline fn low3(self: Reg) u8 {
        return @intFromEnum(self) & 7;
    }

    pub inline fn ext(self: Reg) u8 {
        return (@intFromEnum(self) >> 3) & 1;
    }
};

inline fn rex(w: u1, r: Reg, b: Reg) u8 {
    return 0x40 | (@as(u8, w) << 3) | (r.ext() << 2) | b.ext();
}

inline fn modrm(mod: u2, reg_field: u3, rm_field: u3) u8 {
    return (@as(u8, mod) << 6) | (@as(u8, reg_field) << 3) | @as(u8, rm_field);
}

/// `mov dst, src` (64-bit)
pub fn emitMov64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `mov dst32, src32` (32-bit, zero-extends into 64-bit `dst`)
pub fn emitMov32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    if (src.ext() != 0 or dst.ext() != 0) {
        if (!buf.emitU8(arena, rex(0, src, dst))) return false;
    }
    return buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `add dst, src` (64-bit)
pub fn emitAdd64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x01) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `sub dst, src` (64-bit)
pub fn emitSub64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x29) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `imul dst, src` (64-bit)
pub fn emitImul64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xAF) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `mov dst, [base + disp32]` (64-bit)
pub fn emitLoad64Disp32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, base: Reg, disp32: i32) bool {
    if (!buf.emitU8(arena, rex(1, dst, base))) return false;
    if (!buf.emitU8(arena, 0x8B)) return false;
    if (!buf.emitU8(arena, modrm(0b10, @truncate(dst.low3()), @truncate(base.low3())))) return false;
    if (base.low3() == 4) { // rsp / r12 require SIB byte
        if (!buf.emitU8(arena, 0x24)) return false;
    }
    return buf.emitU32(arena, @bitCast(disp32));
}

/// `push reg` (64-bit)
pub fn emitPushReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, reg: Reg) bool {
    if (reg.ext() != 0 and !buf.emitU8(arena, 0x41)) return false;
    return buf.emitU8(arena, 0x50 | reg.low3());
}

/// `pop reg` (64-bit)
pub fn emitPopReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, reg: Reg) bool {
    if (reg.ext() != 0 and !buf.emitU8(arena, 0x41)) return false;
    return buf.emitU8(arena, 0x58 | reg.low3());
}

/// `test reg64, reg64`
pub fn emitTest64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, reg: Reg) bool {
    return buf.emitU8(arena, rex(1, reg, reg)) and
        buf.emitU8(arena, 0x85) and
        buf.emitU8(arena, modrm(0b11, @truncate(reg.low3()), @truncate(reg.low3())));
}

/// `mov dst, [base + disp8]` (64-bit, e.g. loading from pinned `r15_vmctx`)
pub fn emitLoad64Disp8(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, base: Reg, disp8: i8) bool {
    if (!buf.emitU8(arena, rex(1, dst, base))) return false;
    if (!buf.emitU8(arena, 0x8B)) return false;
    if (!buf.emitU8(arena, modrm(0b01, @truncate(dst.low3()), @truncate(base.low3())))) return false;
    if (base.low3() == 4) { // rsp / r12 require SIB byte
        if (!buf.emitU8(arena, 0x24)) return false;
    }
    return buf.emitU8(arena, @bitCast(disp8));
}

/// `mov dword ptr [base + disp8], src` (32-bit, e.g. storing `VmCtx.trap_code`)
pub fn emitStore32Disp8(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, base: Reg, disp8: i8, src: Reg) bool {
    if (src.ext() != 0 or base.ext() != 0) {
        if (!buf.emitU8(arena, rex(0, src, base))) return false;
    }
    if (!buf.emitU8(arena, 0x89)) return false;
    if (!buf.emitU8(arena, modrm(0b01, @truncate(src.low3()), @truncate(base.low3())))) return false;
    if (base.low3() == 4) { // rsp / r12 require SIB byte
        if (!buf.emitU8(arena, 0x24)) return false;
    }
    return buf.emitU8(arena, @bitCast(disp8));
}

/// `mov qword ptr [base + disp8], src` (64-bit, e.g. storing `VmCtx.safepoint_countdown` or `active_frame`)
pub fn emitStore64Disp8(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, base: Reg, disp8: i8, src: Reg) bool {
    if (!buf.emitU8(arena, rex(1, src, base))) return false;
    if (!buf.emitU8(arena, 0x89)) return false;
    if (!buf.emitU8(arena, modrm(0b01, @truncate(src.low3()), @truncate(base.low3())))) return false;
    if (base.low3() == 4) { // rsp / r12 require SIB byte
        if (!buf.emitU8(arena, 0x24)) return false;
    }
    return buf.emitU8(arena, @bitCast(disp8));
}

/// `call reg` (indirect call via `VmHelpers`)
pub fn emitCallReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, target: Reg) bool {
    if (target.ext() != 0) {
        if (!buf.emitU8(arena, 0x41)) return false;
    }
    return buf.emitU8(arena, 0xFF) and
        buf.emitU8(arena, modrm(0b11, 2, @truncate(target.low3())));
}

pub const Cond = enum(u8) {
    e = 0x94,
    ne = 0x95,
    l = 0x9C,
    ge = 0x9D,
    le = 0x9E,
    g = 0x9F,
    b = 0x92,
    ae = 0x93,
    be = 0x96,
    a = 0x97,
};

/// `mov dst, imm64`
pub fn emitMovImm64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, imm: u64) bool {
    return buf.emitU8(arena, 0x48 | dst.ext()) and
        buf.emitU8(arena, 0xB8 | dst.low3()) and
        buf.emitU64(arena, imm);
}

/// `and dst, src` (64-bit)
pub fn emitAnd64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x21) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `or dst, src` (64-bit)
pub fn emitOr64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x09) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `xor dst, src` (64-bit)
pub fn emitXor64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x31) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `cmp lhs, rhs` (32-bit or 64-bit)
pub fn emitCmp(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, lhs: Reg, rhs: Reg) bool {
    const r = rex(if (is_64) 1 else 0, rhs, lhs);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x39) and
        buf.emitU8(arena, modrm(0b11, @truncate(rhs.low3()), @truncate(lhs.low3())));
}

/// `setcc al; movzx dst, al`
pub fn emitSetccToReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, cond: Cond, dst: Reg) bool {
    // setcc al -> 0F <cond> C0
    if (!buf.emitU8(arena, 0x0F) or !buf.emitU8(arena, @intFromEnum(cond)) or !buf.emitU8(arena, 0xC0)) return false;
    // movzx dst, al -> [REX] 0F B6 ModRM(dst, al)
    const r = rex(0, dst, .rax);
    if (r != 0x40 and !buf.emitU8(arena, r)) return false;
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0xB6) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), 0));
}

/// `test reg32, reg32`
pub fn emitTest32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, reg: Reg) bool {
    const r = rex(0, reg, reg);
    if (r != 0x40 and !buf.emitU8(arena, r)) return false;
    return buf.emitU8(arena, 0x85) and
        buf.emitU8(arena, modrm(0b11, @truncate(reg.low3()), @truncate(reg.low3())));
}

/// `jmp rel32` -> returns offset of the 4-byte displacement for later patching.
pub fn emitJmpRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) ?u32 {
    if (!buf.emitU8(arena, 0xE9)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, 0)) return null;
    return patch_off;
}

/// `je rel32` -> returns offset of the 4-byte displacement for later patching.
pub fn emitJeRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) ?u32 {
    if (!buf.emitU8(arena, 0x0F) or !buf.emitU8(arena, 0x84)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, 0)) return null;
    return patch_off;
}

/// `jne rel32` -> returns offset of the 4-byte displacement for later patching.
pub fn emitJneRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) ?u32 {
    if (!buf.emitU8(arena, 0x0F) or !buf.emitU8(arena, 0x85)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, 0)) return null;
    return patch_off;
}

/// `jg rel32` (signed greater-than) -> returns offset of the 4-byte displacement for later patching.
pub fn emitJgRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) ?u32 {
    if (!buf.emitU8(arena, 0x0F) or !buf.emitU8(arena, 0x8F)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, 0)) return null;
    return patch_off;
}

/// `shr dst, imm8` (64-bit)
pub fn emitShrImm64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, imm: u8) bool {
    return buf.emitU8(arena, rex(1, .rax, dst)) and
        buf.emitU8(arena, 0xC1) and
        buf.emitU8(arena, modrm(0b11, 5, @truncate(dst.low3()))) and
        buf.emitU8(arena, imm);
}

/// `shl dst, imm8` (64-bit)
pub fn emitShlImm64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, imm: u8) bool {
    return buf.emitU8(arena, rex(1, .rax, dst)) and
        buf.emitU8(arena, 0xC1) and
        buf.emitU8(arena, modrm(0b11, 4, @truncate(dst.low3()))) and
        buf.emitU8(arena, imm);
}

/// `sub rsp, imm32`
pub fn emitSubRspImm32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, imm: u32) bool {
    return buf.emitU8(arena, 0x48) and buf.emitU8(arena, 0x81) and buf.emitU8(arena, 0xEC) and buf.emitU32(arena, imm);
}

/// `add rsp, imm32`
pub fn emitAddRspImm32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, imm: u32) bool {
    return buf.emitU8(arena, 0x48) and buf.emitU8(arena, 0x81) and buf.emitU8(arena, 0xC4) and buf.emitU32(arena, imm);
}

/// `lea dst, [rsp + disp32]` (64-bit)
pub fn emitLeaRspDisp32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, disp: i32) bool {
    return buf.emitU8(arena, rex(1, dst, .rsp)) and
        buf.emitU8(arena, 0x8D) and
        buf.emitU8(arena, modrm(0b10, @truncate(dst.low3()), 4)) and
        buf.emitU8(arena, 0x24) and
        buf.emitU32(arena, @bitCast(disp));
}

/// `mov dst, [rsp + disp32]` (64-bit)
pub fn emitLoadRspDisp32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, disp: i32) bool {
    return buf.emitU8(arena, rex(1, dst, .rsp)) and
        buf.emitU8(arena, 0x8B) and
        buf.emitU8(arena, modrm(0b10, @truncate(dst.low3()), 4)) and
        buf.emitU8(arena, 0x24) and
        buf.emitU32(arena, @bitCast(disp));
}

/// `mov [rsp + disp32], src` (64-bit)
pub fn emitStoreRspDisp32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, src: Reg, disp: i32) bool {
    return buf.emitU8(arena, rex(1, src, .rsp)) and
        buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b10, @truncate(src.low3()), 4)) and
        buf.emitU8(arena, 0x24) and
        buf.emitU32(arena, @bitCast(disp));
}

/// `mov dst, [rsp + disp32]` (32-bit zero-extended to 64-bit)
pub fn emitLoadRsp32Disp32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, disp: i32) bool {
    if (dst.ext() != 0 and !buf.emitU8(arena, rex(0, dst, .rsp))) return false;
    return buf.emitU8(arena, 0x8B) and
        buf.emitU8(arena, modrm(0b10, @truncate(dst.low3()), 4)) and
        buf.emitU8(arena, 0x24) and
        buf.emitU32(arena, @bitCast(disp));
}

/// `movsxd dst, src32` (sign-extend 32 -> 64)
pub fn emitMovsxd64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x63) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `movsx dst, src8` (sign-extend 8 -> 64)
pub fn emitMovsx8To64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xBE) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `movsx dst, src16` (sign-extend 16 -> 64)
pub fn emitMovsx16To64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xBF) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `cmovne dst, src` (64-bit)
pub fn emitCmovne64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0x45) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `jbe rel32` -> returns offset of 4-byte displacement for patching.
pub fn emitJbeRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) ?u32 {
    if (!buf.emitU8(arena, 0x0F) or !buf.emitU8(arena, 0x86)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, 0)) return null;
    return patch_off;
}

/// `mov dst, [base]` (32-bit zero-extended or 64-bit; base != rsp/rbp/r12/r13)
pub fn emitLoadBase0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, base: Reg) bool {
    const r = rex(if (is_64) 1 else 0, dst, base);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x8B) and
        buf.emitU8(arena, modrm(0b00, @truncate(dst.low3()), @truncate(base.low3())));
}

/// `mov [base], src` (32-bit or 64-bit; base != rsp/rbp/r12/r13)
pub fn emitStoreBase0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, base: Reg, src: Reg) bool {
    const r = rex(if (is_64) 1 else 0, src, base);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `movzx`/`movsx` byte load from `[base]` (base != rsp/rbp/r12/r13)
pub fn emitLoad8Base0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_signed: bool, is_64: bool, dst: Reg, base: Reg) bool {
    const r = rex(if (is_signed and is_64) 1 else 0, dst, base);
    if ((is_signed and is_64) or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, if (is_signed) 0xBE else 0xB6) and
        buf.emitU8(arena, modrm(0b00, @truncate(dst.low3()), @truncate(base.low3())));
}

/// `movzx`/`movsx` 16-bit load from `[base]` (base != rsp/rbp/r12/r13)
pub fn emitLoad16Base0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_signed: bool, is_64: bool, dst: Reg, base: Reg) bool {
    const r = rex(if (is_signed and is_64) 1 else 0, dst, base);
    if ((is_signed and is_64) or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, if (is_signed) 0xBF else 0xB7) and
        buf.emitU8(arena, modrm(0b00, @truncate(dst.low3()), @truncate(base.low3())));
}

/// `movsxd dst, dword ptr [base]` (base != rsp/rbp/r12/r13)
pub fn emitLoad32SBase0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, base: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, base)) and
        buf.emitU8(arena, 0x63) and
        buf.emitU8(arena, modrm(0b00, @truncate(dst.low3()), @truncate(base.low3())));
}

/// `mov byte ptr [base], src` (base != rsp/rbp/r12/r13)
pub fn emitStore8Base0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, base: Reg, src: Reg) bool {
    // Always emit REX when src is spl/bpl/sil/dil (>= 4) or any ext reg.
    if (src.ext() != 0 or base.ext() != 0 or @intFromEnum(src) >= 4) {
        if (!buf.emitU8(arena, rex(0, src, base))) return false;
    }
    return buf.emitU8(arena, 0x88) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `mov word ptr [base], src` (base != rsp/rbp/r12/r13)
pub fn emitStore16Base0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, base: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0x66)) return false;
    const r = rex(0, src, base);
    if (r != 0x40 and !buf.emitU8(arena, r)) return false;
    return buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `shl`/`shr`/`sar`/`rol`/`ror dst, cl` (32-bit or 64-bit)
/// reg_op: 0 = rol, 1 = ror, 4 = shl, 5 = shr (logical), 7 = sar (arithmetic)
pub fn emitShiftCl(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, reg_op: u3) bool {
    const r = rex(if (is_64) 1 else 0, .rax, dst);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0xD3) and
        buf.emitU8(arena, modrm(0b11, reg_op, @truncate(dst.low3())));
}

/// `bswap dst` (32-bit or 64-bit)
pub fn emitBswap(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg) bool {
    const r = rex(if (is_64) 1 else 0, .rax, dst);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xC8 | dst.low3());
}

/// `bsr dst, src` (32-bit or 64-bit; sets ZF=1 if src==0)
pub fn emitBsr(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, src: Reg) bool {
    const r = rex(if (is_64) 1 else 0, dst, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0xBD) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `bsf dst, src` (32-bit or 64-bit; sets ZF=1 if src==0)
pub fn emitBsf(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, src: Reg) bool {
    const r = rex(if (is_64) 1 else 0, dst, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0xBC) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `popcnt dst, src` (F3 [REX] 0F B8 /r)
pub fn emitPopcnt(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0xF3)) return false;
    const r = rex(if (is_64) 1 else 0, dst, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xB8) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `lzcnt dst, src` (F3 [REX] 0F BD /r)
pub fn emitLzcnt(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0xF3)) return false;
    const r = rex(if (is_64) 1 else 0, dst, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xBD) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `tzcnt dst, src` (F3 [REX] 0F BC /r)
pub fn emitTzcnt(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, dst: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0xF3)) return false;
    const r = rex(if (is_64) 1 else 0, dst, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xBC) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `cdq` (32-bit) or `cqo` (64-bit) — sign-extend `rax`/`eax` into `rdx:rax`/`edx:eax`.
pub fn emitCqoCdq(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool) bool {
    return emitSignExtendAxToDx(buf, arena, is_64);
}

/// `cdq` (32-bit) or `cqo` (64-bit) — sign-extend `rax`/`eax` into `rdx:rax`/`edx:eax`.
pub fn emitSignExtendAxToDx(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool) bool {
    if (is_64 and !buf.emitU8(arena, 0x48)) return false;
    return buf.emitU8(arena, 0x99);
}

/// `idiv src` (signed) or `div src` (unsigned) dividing `rdx:rax` (or `edx:eax`) by `src`.
pub fn emitDiv(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, signed: bool, src: Reg) bool {
    const r = rex(if (is_64) 1 else 0, .rax, src);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    const ext_op: u3 = if (signed) 7 else 6;
    return buf.emitU8(arena, 0xF7) and
        buf.emitU8(arena, modrm(0b11, ext_op, @truncate(src.low3())));
}

/// `lock xadd [base], src` (atomic fetch-and-add; `base != rsp/rbp/r12/r13`)
pub fn emitLockXadd(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, base: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0xF0)) return false;
    const r = rex(if (is_64) 1 else 0, src, base);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xC1) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `lock cmpxchg [base], src` (atomic compare-and-exchange with `rax`/`eax`; `base != rsp/rbp/r12/r13`)
pub fn emitLockCmpxchg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, base: Reg, src: Reg) bool {
    if (!buf.emitU8(arena, 0xF0)) return false;
    const r = rex(if (is_64) 1 else 0, src, base);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xB1) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `movd/movq xmm, gpr` (66 [REX.W] 0F 6E /r)
pub fn emitMovGprToXmm(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_double: bool, xmm: u3, src: Reg) bool {
    if (!buf.emitU8(arena, 0x66)) return false;
    const r = rex(if (is_double) 1 else 0, .rax, src);
    if (is_double or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x6E) and
        buf.emitU8(arena, modrm(0b11, xmm, @truncate(src.low3())));
}

/// `movd/movq gpr, xmm` (66 [REX.W] 0F 7E /r)
pub fn emitMovXmmToGpr(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_double: bool, dst: Reg, xmm: u3) bool {
    if (!buf.emitU8(arena, 0x66)) return false;
    const r = rex(if (is_double) 1 else 0, .rax, dst);
    if (is_double or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x7E) and
        buf.emitU8(arena, modrm(0b11, xmm, @truncate(dst.low3())));
}

/// `movsd dst, src` (F2 0F 10 /r) — register-to-register 64-bit XMM copy (preserves f32/f64 bits).
pub fn emitMovsdReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: u3, src: u3) bool {
    if (dst == src) return true;
    return buf.emitU8(arena, 0xF2) and buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x10) and
        buf.emitU8(arena, modrm(0b11, dst, src));
}

/// Scalar SSE2 binary op (`F3` for f32, `F2` for f64): `0x58`=add, `0x5C`=sub, `0x59`=mul, `0x5E`=div, `0x5D`=min, `0x5F`=max, `0x51`=sqrt.
pub fn emitSseScalar(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_double: bool, op: u8, dst: u3, src: u3) bool {
    return buf.emitU8(arena, if (is_double) 0xF2 else 0xF3) and
        buf.emitU8(arena, 0x0F) and buf.emitU8(arena, op) and
        buf.emitU8(arena, modrm(0b11, dst, src));
}

/// `ucomiss` / `ucomisd` (`0F 2E` / `66 0F 2E`).
pub fn emitUcomis(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_double: bool, lhs: u3, rhs: u3) bool {
    if (is_double and !buf.emitU8(arena, 0x66)) return false;
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x2E) and
        buf.emitU8(arena, modrm(0b11, lhs, rhs));
}

/// `xchg [base], src` (implicitly locked atomic exchange; `base != rsp/rbp/r12/r13`)
pub fn emitXchgBase0(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64: bool, base: Reg, src: Reg) bool {
    const r = rex(if (is_64) 1 else 0, src, base);
    if (is_64 or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x87) and
        buf.emitU8(arena, modrm(0b00, @truncate(src.low3()), @truncate(base.low3())));
}

/// `cvtss2sd` (`F3 0F 5A`, `to_double=true`) or `cvtsd2ss` (`F2 0F 5A`, `to_double=false`).
pub fn emitCvtFloat(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, to_double: bool, dst: u3, src: u3) bool {
    return buf.emitU8(arena, if (to_double) 0xF3 else 0xF2) and
        buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x5A) and
        buf.emitU8(arena, modrm(0b11, dst, src));
}

/// `cvtsi2ss/sd xmm, gpr`.
pub fn emitCvtsi2s(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64_int: bool, is_double: bool, dst: u3, src: Reg) bool {
    if (!buf.emitU8(arena, if (is_double) 0xF2 else 0xF3)) return false;
    const r = rex(if (is_64_int) 1 else 0, .rax, src);
    if (is_64_int or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x2A) and
        buf.emitU8(arena, modrm(0b11, dst, @truncate(src.low3())));
}

/// `cvttss/sd2si gpr, xmm`.
pub fn emitCvtts2si(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, is_64_int: bool, is_double: bool, dst: Reg, src: u3) bool {
    if (!buf.emitU8(arena, if (is_double) 0xF2 else 0xF3)) return false;
    const r = rex(if (is_64_int) 1 else 0, dst, .rax);
    if (is_64_int or r != 0x40) {
        if (!buf.emitU8(arena, r)) return false;
    }
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x2C) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), src));
}

/// `lea dst, [rip + disp32]` (REX.W 8D ModRM(00, dst, 101) disp32). Returns patch offset of `disp32`.
pub fn emitLeaRipRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, disp32: i32) ?u32 {
    const r = rex(1, dst, .rax);
    if (!buf.emitU8(arena, r)) return null;
    if (!buf.emitU8(arena, 0x8D)) return null;
    if (!buf.emitU8(arena, modrm(0b00, @truncate(dst.low3()), 0b101))) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, @bitCast(disp32))) return null;
    return patch_off;
}

/// `call rel32` (E8 disp32). Returns patch offset of `disp32`.
pub fn emitCallRel32(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, disp32: i32) ?u32 {
    if (!buf.emitU8(arena, 0xE8)) return null;
    const patch_off = buf.len();
    if (!buf.emitU32(arena, @bitCast(disp32))) return null;
    return patch_off;
}

/// `syscall` (0F 05).
pub fn emitSyscall(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) bool {
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0x05);
}

/// `mfence` (0F AE F0).
pub fn emitMfence(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) bool {
    return buf.emitU8(arena, 0x0F) and buf.emitU8(arena, 0xAE) and buf.emitU8(arena, 0xF0);
}

/// `ret`
pub fn emitRet(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) bool {
    return buf.emitU8(arena, 0xC3);
}

test "AMD64 encoder emits exact x86_64 machine code bytes" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var buf: codebuf.CodeBuf = .{};
    defer buf.deinit(&arena);

    // `mov rax, rcx` -> 48 89 C8
    try std.testing.expect(emitMov64(&buf, &arena, .rax, .rcx));
    // `add rax, rdx` -> 48 01 D0
    try std.testing.expect(emitAdd64(&buf, &arena, .rax, .rdx));
    // `mov r10, [r15 + 48]` (VmCtx.helpers) -> 4D 8B 57 30
    try std.testing.expect(emitLoad64Disp8(&buf, &arena, .r10, .r15_vmctx, 48));
    // `ret` -> C3
    try std.testing.expect(emitRet(&buf, &arena));

    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0x89, 0xC8,
        0x48, 0x01, 0xD0,
        0x4D, 0x8B, 0x57, 0x30,
        0xC3,
    }, buf.bytes.items);

    buf.bytes.clearRetainingCapacity();
    try std.testing.expect(emitLockXadd(&buf, &arena, false, .rcx, .rdx));
    try std.testing.expect(emitLockCmpxchg(&buf, &arena, true, .rcx, .rdx));
    try std.testing.expectEqualSlices(u8, &.{
        0xF0, 0x0F, 0xC1, 0x11,
        0xF0, 0x48, 0x0F, 0xB1, 0x11,
    }, buf.bytes.items);
}
