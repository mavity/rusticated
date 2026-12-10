//! Linux aarch64 signal state, rt_sigframe delivery, and rt_sigreturn.

const std = @import("std");
const kw = @import("kw_h");
const mmu_mod = @import("mmu.zig");
const PhysAlloc = mmu_mod.PhysAlloc;
const AddressSpace = mmu_mod.AddressSpace;

pub const NSIG: usize = 64;

pub const SA_NOCLDSTOP: u64 = 1;
pub const SA_NOCLDWAIT: u64 = 2;
pub const SA_SIGINFO: u64 = 4;
pub const SA_ONSTACK: u64 = 0x0800_0000;
pub const SA_RESTART: u64 = 0x1000_0000;
pub const SA_NODEFER: u64 = 0x4000_0000;
pub const SA_RESETHAND: u64 = 0x8000_0000;
pub const SA_RESTORER: u64 = 0x0400_0000;

pub const SIG_DFL: u64 = 0;
pub const SIG_IGN: u64 = 1;

pub const SIGILL: u32 = 4;
pub const SIGTRAP: u32 = 5;
pub const SIGBUS: u32 = 7;
pub const SIGKILL: u32 = 9;
pub const SIGSEGV: u32 = 11;
pub const SIGSTOP: u32 = 19;

pub const SIG_BLOCK: u64 = 0;
pub const SIG_UNBLOCK: u64 = 1;
pub const SIG_SETMASK: u64 = 2;

pub const SS_ONSTACK: i32 = 1;
pub const SS_DISABLE: i32 = 2;

const FPSIMD_MAGIC: u32 = 0x46508001;
const FPSIMD_SIZE: u32 = 528;

pub const SigAction = struct {
    handler: u64 = SIG_DFL,
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

pub const SigAltStack = struct {
    sp: u64 = 0,
    flags: i32 = SS_DISABLE,
    size: u64 = 0,
};

// Layout of rt_sigframe on Linux arm64:
//   0..128:   siginfo_t (128 bytes)
//   128..4800: ucontext_t:
//     +0:   uc_flags (u64)
//     +8:   uc_link (u64)
//     +16:  uc_stack (ss_sp u64, ss_flags i32, pad i32, ss_size u64) [24 bytes]
//     +40:  uc_sigmask (u64) + 120 bytes unused = 128 bytes
//     +168: 8 bytes pad -> uc_mcontext at +176 (16-byte aligned!)
//     +176: sigcontext:
//       +0:   fault_address (u64)
//       +8:   regs[31] (248 bytes)
//       +256: sp (u64)
//       +264: pc (u64)
//       +272: pstate (u64)
//       +280: 8 bytes pad
//       +288: __reserved[4096]:
//         +0:   fpsimd_context (magic u32, size u32, fpsr u32, fpcr u32, vregs[32][2] u64 = 528 bytes)
//         +528: terminator (magic=0, size=0)
const SIGINFO_SIZE: usize = 128;
const UC_STACK_OFF: usize = 16;
const UC_SIGMASK_OFF: usize = 40;
const UC_MCONTEXT_OFF: usize = 176;
const SC_REGS_OFF: usize = UC_MCONTEXT_OFF + 8;
const SC_SP_OFF: usize = UC_MCONTEXT_OFF + 256;
const SC_PC_OFF: usize = UC_MCONTEXT_OFF + 264;
const SC_PSTATE_OFF: usize = UC_MCONTEXT_OFF + 272;
const SC_RESERVED_OFF: usize = UC_MCONTEXT_OFF + 288;
const RT_SIGFRAME_SIZE: usize = SIGINFO_SIZE + UC_MCONTEXT_OFF + 288 + 544; // aligned to 16

pub fn deliverSignal(
    as: *AddressSpace,
    phys: *PhysAlloc,
    regs: *kw.struct_kw_regs,
    sig: u32,
    sa: *const SigAction,
    sigmask: *u64,
    altstack: *const SigAltStack,
    fault_addr: u64,
) bool {
    var sp = regs.sp;
    const on_altstack = (altstack.flags & SS_DISABLE) == 0 and
        altstack.sp != 0 and altstack.size > 0 and
        regs.sp >= altstack.sp and regs.sp < altstack.sp + altstack.size;
    if ((sa.flags & SA_ONSTACK) != 0 and (altstack.flags & SS_DISABLE) == 0 and
        altstack.sp != 0 and altstack.size >= RT_SIGFRAME_SIZE and !on_altstack)
    {
        sp = altstack.sp + altstack.size;
    }

    const frame_va = (sp - RT_SIGFRAME_SIZE) & ~@as(u64, 15);
    var frame: [RT_SIGFRAME_SIZE]u8 = std.mem.zeroes([RT_SIGFRAME_SIZE]u8);

    // siginfo_t
    std.mem.writeInt(i32, frame[0..4], @intCast(sig), .little);
    if (fault_addr != 0) {
        std.mem.writeInt(i32, frame[8..12], 1, .little); // SEGV_MAPERR
        std.mem.writeInt(u64, frame[16..24], fault_addr, .little);
    }

    // ucontext_t
    const uc = SIGINFO_SIZE;
    std.mem.writeInt(u64, frame[uc + UC_STACK_OFF ..][0..8], altstack.sp, .little);
    std.mem.writeInt(i32, frame[uc + UC_STACK_OFF + 8 ..][0..4], if (on_altstack) SS_ONSTACK else altstack.flags, .little);
    std.mem.writeInt(u64, frame[uc + UC_STACK_OFF + 16 ..][0..8], altstack.size, .little);
    std.mem.writeInt(u64, frame[uc + UC_SIGMASK_OFF ..][0..8], sigmask.*, .little);

    // sigcontext
    std.mem.writeInt(u64, frame[uc + UC_MCONTEXT_OFF ..][0..8], fault_addr, .little);
    for (0..31) |i| {
        std.mem.writeInt(u64, frame[uc + SC_REGS_OFF + i * 8 ..][0..8], regs.x[i], .little);
    }
    std.mem.writeInt(u64, frame[uc + SC_SP_OFF ..][0..8], regs.sp, .little);
    std.mem.writeInt(u64, frame[uc + SC_PC_OFF ..][0..8], regs.pc, .little);
    std.mem.writeInt(u64, frame[uc + SC_PSTATE_OFF ..][0..8], regs.nzcv, .little);

    // fpsimd_context
    const fp = uc + SC_RESERVED_OFF;
    std.mem.writeInt(u32, frame[fp..][0..4], FPSIMD_MAGIC, .little);
    std.mem.writeInt(u32, frame[fp + 4 ..][0..4], FPSIMD_SIZE, .little);
    std.mem.writeInt(u32, frame[fp + 8 ..][0..4], regs.fpsr, .little);
    std.mem.writeInt(u32, frame[fp + 12 ..][0..4], regs.fpcr, .little);
    for (0..32) |i| {
        std.mem.writeInt(u64, frame[fp + 16 + i * 16 ..][0..8], regs.v[i][0], .little);
        std.mem.writeInt(u64, frame[fp + 16 + i * 16 + 8 ..][0..8], regs.v[i][1], .little);
    }

    if (!as.copyToUser(phys, frame_va, &frame)) return false;

    // Block sa_mask (and self unless SA_NODEFER)
    sigmask.* |= sa.mask;
    if ((sa.flags & SA_NODEFER) == 0 and sig >= 1 and sig <= 64) {
        sigmask.* |= (@as(u64, 1) << @intCast(sig - 1));
    }

    regs.sp = frame_va;
    regs.pc = sa.handler;
    regs.x[0] = sig;
    regs.x[1] = frame_va;
    regs.x[2] = frame_va + SIGINFO_SIZE;
    regs.x[30] = if ((sa.flags & SA_RESTORER) != 0 and sa.restorer != 0) sa.restorer else mmu_mod.SIGPAGE_VA;
    return true;
}

pub fn restoreSigframe(as: *AddressSpace, phys: *PhysAlloc, regs: *kw.struct_kw_regs, sigmask: *u64) bool {
    const frame_va = regs.sp;
    var frame: [RT_SIGFRAME_SIZE]u8 = undefined;
    if (!as.copyFromUser(phys, &frame, frame_va)) return false;

    const uc = SIGINFO_SIZE;
    const restored_mask = std.mem.readInt(u64, frame[uc + UC_SIGMASK_OFF ..][0..8], .little);
    sigmask.* = restored_mask & ~((@as(u64, 1) << (SIGKILL - 1)) | (@as(u64, 1) << (SIGSTOP - 1)));

    for (0..31) |i| {
        regs.x[i] = std.mem.readInt(u64, frame[uc + SC_REGS_OFF + i * 8 ..][0..8], .little);
    }
    regs.sp = std.mem.readInt(u64, frame[uc + SC_SP_OFF ..][0..8], .little);
    regs.pc = std.mem.readInt(u64, frame[uc + SC_PC_OFF ..][0..8], .little);
    regs.nzcv = @truncate(std.mem.readInt(u64, frame[uc + SC_PSTATE_OFF ..][0..8], .little) & 0xF000_0000);

    const fp = uc + SC_RESERVED_OFF;
    const magic = std.mem.readInt(u32, frame[fp..][0..4], .little);
    if (magic == FPSIMD_MAGIC) {
        regs.fpsr = std.mem.readInt(u32, frame[fp + 8 ..][0..4], .little);
        regs.fpcr = std.mem.readInt(u32, frame[fp + 12 ..][0..4], .little);
        for (0..32) |i| {
            regs.v[i][0] = std.mem.readInt(u64, frame[fp + 16 + i * 16 ..][0..8], .little);
            regs.v[i][1] = std.mem.readInt(u64, frame[fp + 16 + i * 16 + 8 ..][0..8], .little);
        }
    }
    return true;
}
