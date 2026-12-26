//! ELF64 AArch64 loader (ET_EXEC & ET_DYN PIE), auxv, and [sigpage].

const std = @import("std");
const kw = @import("kw_h");
const env = @import("rusticated.zig");
const mmu_mod = @import("mmu.zig");
const PhysAlloc = mmu_mod.PhysAlloc;
const AddressSpace = mmu_mod.AddressSpace;

pub const LoadError = error{
    NotElf64AArch64,
    Truncated,
    TooManyArgs,
    MapFailed,
};

const EI_CLASS = 4;
const EI_DATA = 5;
const ELFCLASS64 = 2;
const ELFDATA2LSB = 1;
const ET_EXEC = 2;
const ET_DYN = 3;
const EM_AARCH64 = 183;
const PT_LOAD = 1;
const PT_INTERP = 3;
const PT_PHDR = 6;

pub const PIE_BASE: u64 = 0x0000_0040_0000;
pub const INTERP_BASE: u64 = 0x0000_4000_0000;

// Linux auxv tags
const AT_NULL: u64 = 0;
const AT_PHDR: u64 = 3;
const AT_PHENT: u64 = 4;
const AT_PHNUM: u64 = 5;
const AT_PAGESZ: u64 = 6;
const AT_BASE: u64 = 7;
const AT_ENTRY: u64 = 9;
const AT_UID: u64 = 11;
const AT_EUID: u64 = 12;
const AT_GID: u64 = 13;
const AT_EGID: u64 = 14;
const AT_PLATFORM: u64 = 15;
const AT_HWCAP: u64 = 16;
const AT_CLKTCK: u64 = 17;
const AT_SECURE: u64 = 23;
const AT_RANDOM: u64 = 25;
const AT_HWCAP2: u64 = 26;
const AT_EXECFN: u64 = 31;
const AT_MINSIGSTKSZ: u64 = 51;

// arm64 HWCAP bits matching arch/wasm/kernel/cpu.c
const HWCAP_FP: u64 = 1 << 0;
const HWCAP_ASIMD: u64 = 1 << 1;
const HWCAP_AES: u64 = 1 << 3;
const HWCAP_PMULL: u64 = 1 << 4;
const HWCAP_SHA1: u64 = 1 << 5;
const HWCAP_SHA2: u64 = 1 << 6;
const HWCAP_CRC32: u64 = 1 << 7;
const HWCAP_ATOMICS: u64 = 1 << 8;
const HWCAP_FPHP: u64 = 1 << 9;
const HWCAP_ASIMDHP: u64 = 1 << 10;
const HWCAP_CPUID: u64 = 1 << 11;
const HWCAP_JSCVT: u64 = 1 << 13;
const HWCAP_LRCPC: u64 = 1 << 15;
const HWCAP_SHA3: u64 = 1 << 17;
const HWCAP_ASIMDDP: u64 = 1 << 20;
const HWCAP_SHA512: u64 = 1 << 21;
const HWCAP_ILRCPC: u64 = 1 << 26;

pub fn hwcapFromIsa(isa: u64) u64 {
    var h: u64 = HWCAP_FP | HWCAP_ASIMD | HWCAP_CPUID;
    if (isa & kw.KW_ISA_AES != 0) h |= HWCAP_AES;
    if (isa & kw.KW_ISA_PMULL != 0) h |= HWCAP_PMULL;
    if (isa & kw.KW_ISA_SHA1 != 0) h |= HWCAP_SHA1;
    if (isa & kw.KW_ISA_SHA2 != 0) h |= HWCAP_SHA2;
    if (isa & kw.KW_ISA_CRC32 != 0) h |= HWCAP_CRC32;
    if (isa & kw.KW_ISA_LSE != 0) h |= HWCAP_ATOMICS;
    if (isa & kw.KW_ISA_SHA512 != 0) h |= HWCAP_SHA512;
    if (isa & kw.KW_ISA_SHA3 != 0) h |= HWCAP_SHA3;
    if (isa & kw.KW_ISA_JSCVT != 0) h |= HWCAP_JSCVT;
    if (isa & kw.KW_ISA_DOTPROD != 0) h |= HWCAP_ASIMDDP;
    if (isa & kw.KW_ISA_LRCPC != 0) h |= HWCAP_LRCPC | HWCAP_ILRCPC;
    if (isa & kw.KW_ISA_FP16 != 0) h |= HWCAP_FPHP | HWCAP_ASIMDHP;
    return h;
}

pub const Phdr = struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_filesz: u64,
    p_memsz: u64,
};

pub const ElfHeader = struct {
    e_type: u16,
    e_entry: u64,
    e_phoff: u64,
    e_phentsize: u16,
    e_phnum: u16,
};

pub fn parseHeader(bytes: []const u8) LoadError!ElfHeader {
    if (!isArm64Elf(bytes)) return error.NotElf64AArch64;
    const e_type = std.mem.readInt(u16, bytes[16..18], .little);
    if (e_type != ET_EXEC and e_type != ET_DYN) return error.NotElf64AArch64;
    const e_phentsize = std.mem.readInt(u16, bytes[54..56], .little);
    if (e_phentsize < 56) return error.Truncated;
    return .{
        .e_type = e_type,
        .e_entry = std.mem.readInt(u64, bytes[24..32], .little),
        .e_phoff = std.mem.readInt(u64, bytes[32..40], .little),
        .e_phentsize = e_phentsize,
        .e_phnum = std.mem.readInt(u16, bytes[56..58], .little),
    };
}

pub fn parsePhdr(ph: []const u8) Phdr {
    return .{
        .p_type = std.mem.readInt(u32, ph[0..4], .little),
        .p_flags = std.mem.readInt(u32, ph[4..8], .little),
        .p_offset = std.mem.readInt(u64, ph[8..16], .little),
        .p_vaddr = std.mem.readInt(u64, ph[16..24], .little),
        .p_filesz = std.mem.readInt(u64, ph[32..40], .little),
        .p_memsz = std.mem.readInt(u64, ph[40..48], .little),
    };
}

pub fn protFromFlags(p_flags: u32) u64 {
    var prot: u64 = 0;
    if (p_flags & 4 != 0) prot |= 1;
    if (p_flags & 2 != 0) prot |= 2;
    if (p_flags & 1 != 0) prot |= 4;
    return prot;
}

pub fn setupInitialStack(
    as: *AddressSpace,
    phys: *PhysAlloc,
    regs: *kw.struct_kw_regs,
    argv: []const []const u8,
    envp: []const []const u8,
    hwcap: u64,
    phdr_va: u64,
    e_phentsize: u16,
    e_phnum: u16,
    at_base: u64,
    e_entry: u64,
    start_pc: u64,
) LoadError!void {
    // Map [sigpage]: mov x8, #139 (__NR_rt_sigreturn); svc #0
    if (!as.reserve(phys, mmu_mod.SIGPAGE_VA, mmu_mod.SIGPAGE_VA + mmu_mod.PAGE, 1 | 4)) return error.MapFailed;
    const sigcode = [8]u8{ 0x68, 0x11, 0x80, 0xd2, 0x01, 0x00, 0x00, 0xd4 };
    if (!as.copyToUser(phys, mmu_mod.SIGPAGE_VA, &sigcode)) return error.MapFailed;

    // Reserve user stack (RW)
    if (!as.reserve(phys, mmu_mod.STACK_TOP - mmu_mod.STACK_SIZE, mmu_mod.STACK_TOP, 1 | 2)) return error.MapFailed;

    var sp: u64 = mmu_mod.STACK_TOP;

    var rand_bytes: [16]u8 = undefined;
    env.get_random(&rand_bytes, 16);
    sp -= 16;
    const rand_va = sp;
    if (!as.copyToUser(phys, rand_va, &rand_bytes)) return error.MapFailed;

    const platform_str = "aarch64\x00";
    sp -= platform_str.len;
    const platform_va = sp;
    if (!as.copyToUser(phys, platform_va, platform_str)) return error.MapFailed;

    var arg_vas: [256]u64 = undefined;
    var env_vas: [256]u64 = undefined;
    if (argv.len > arg_vas.len or envp.len > env_vas.len) return error.TooManyArgs;

    var idx: usize = envp.len;
    while (idx > 0) {
        idx -= 1;
        const s = envp[idx];
        sp -= s.len + 1;
        env_vas[idx] = sp;
        if (!as.copyToUser(phys, sp, s)) return error.MapFailed;
        if (!as.copyToUser(phys, sp + s.len, "\x00")) return error.MapFailed;
    }

    idx = argv.len;
    while (idx > 0) {
        idx -= 1;
        const s = argv[idx];
        sp -= s.len + 1;
        arg_vas[idx] = sp;
        if (!as.copyToUser(phys, sp, s)) return error.MapFailed;
        if (!as.copyToUser(phys, sp + s.len, "\x00")) return error.MapFailed;
    }

    const execfn_va: u64 = if (argv.len > 0) arg_vas[0] else platform_va;
    const auxv = [_][2]u64{
        .{ AT_PHDR, phdr_va },
        .{ AT_PHENT, e_phentsize },
        .{ AT_PHNUM, e_phnum },
        .{ AT_PAGESZ, mmu_mod.PAGE },
        .{ AT_BASE, at_base },
        .{ AT_ENTRY, e_entry },
        .{ AT_UID, 0 },
        .{ AT_EUID, 0 },
        .{ AT_GID, 0 },
        .{ AT_EGID, 0 },
        .{ AT_PLATFORM, platform_va },
        .{ AT_HWCAP, hwcap },
        .{ AT_HWCAP2, 0 },
        .{ AT_CLKTCK, 100 },
        .{ AT_SECURE, 0 },
        .{ AT_RANDOM, rand_va },
        .{ AT_EXECFN, execfn_va },
        .{ AT_MINSIGSTKSZ, 4720 },
        .{ AT_NULL, 0 },
    };

    const words: u64 = 1 + argv.len + 1 + envp.len + 1 + auxv.len * 2;
    sp = (sp - words * 8) & ~@as(u64, 15);
    var p = sp;

    if (!as.writeUserU64(phys, p, argv.len)) return error.MapFailed;
    p += 8;
    for (0..argv.len) |j| {
        if (!as.writeUserU64(phys, p, arg_vas[j])) return error.MapFailed;
        p += 8;
    }
    if (!as.writeUserU64(phys, p, 0)) return error.MapFailed;
    p += 8;
    for (0..envp.len) |j| {
        if (!as.writeUserU64(phys, p, env_vas[j])) return error.MapFailed;
        p += 8;
    }
    if (!as.writeUserU64(phys, p, 0)) return error.MapFailed;
    p += 8;
    for (auxv) |pair| {
        if (!as.writeUserU64(phys, p, pair[0])) return error.MapFailed;
        if (!as.writeUserU64(phys, p + 8, pair[1])) return error.MapFailed;
        p += 16;
    }

    regs.* = std.mem.zeroes(kw.struct_kw_regs);
    regs.pc = start_pc;
    regs.sp = sp;
    kw.kw_flush_tlb_all(phys.cpu);
}

pub fn isArm64Elf(bytes: []const u8) bool {
    if (bytes.len < 64) return false;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return false;
    if (bytes[EI_CLASS] != ELFCLASS64 or bytes[EI_DATA] != ELFDATA2LSB) return false;
    const e_machine = std.mem.readInt(u16, bytes[18..20], .little);
    return e_machine == EM_AARCH64;
}

pub fn findInterp(elf: []const u8) ?[]const u8 {
    if (!isArm64Elf(elf)) return null;
    const e_phoff = std.mem.readInt(u64, elf[32..40], .little);
    const e_phentsize = std.mem.readInt(u16, elf[54..56], .little);
    const e_phnum = std.mem.readInt(u16, elf[56..58], .little);
    if (e_phentsize < 56) return null;
    if (e_phoff + @as(u64, e_phentsize) * @as(u64, e_phnum) > elf.len) return null;
    var i: usize = 0;
    while (i < e_phnum) : (i += 1) {
        const off: usize = @intCast(e_phoff + i * e_phentsize);
        const ph = elf[off .. off + 56];
        const p_type = std.mem.readInt(u32, ph[0..4], .little);
        if (p_type != PT_INTERP) continue;
        const p_offset = std.mem.readInt(u64, ph[8..16], .little);
        const p_filesz = std.mem.readInt(u64, ph[32..40], .little);
        if (p_offset + p_filesz > elf.len or p_filesz == 0) return null;
        const slice = elf[@intCast(p_offset)..@intCast(p_offset + p_filesz)];
        const end = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
        return slice[0..end];
    }
    return null;
}

pub fn loadElfWithInterp(
    as: *AddressSpace,
    phys: *PhysAlloc,
    regs: *kw.struct_kw_regs,
    elf: []const u8,
    interp_elf: ?[]const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    hwcap: u64,
    pie_base: u64,
) LoadError!void {
    if (!isArm64Elf(elf)) return error.NotElf64AArch64;

    const e_type = std.mem.readInt(u16, elf[16..18], .little);
    if (e_type != ET_EXEC and e_type != ET_DYN) return error.NotElf64AArch64;
    const base: u64 = if (e_type == ET_DYN) pie_base else 0;

    const e_entry = base + std.mem.readInt(u64, elf[24..32], .little);
    const e_phoff = std.mem.readInt(u64, elf[32..40], .little);
    const e_phentsize = std.mem.readInt(u16, elf[54..56], .little);
    const e_phnum = std.mem.readInt(u16, elf[56..58], .little);

    if (e_phentsize < 56) return error.Truncated;
    if (e_phoff + @as(u64, e_phentsize) * @as(u64, e_phnum) > elf.len) return error.Truncated;

    var max_va: u64 = 0;
    var phdr_va: u64 = 0;

    var i: usize = 0;
    while (i < e_phnum) : (i += 1) {
        const off: usize = @intCast(e_phoff + i * e_phentsize);
        const ph = elf[off .. off + 56];
        const p_type = std.mem.readInt(u32, ph[0..4], .little);
        const p_flags = std.mem.readInt(u32, ph[4..8], .little);
        const p_offset = std.mem.readInt(u64, ph[8..16], .little);
        const p_vaddr = base + std.mem.readInt(u64, ph[16..24], .little);
        const p_filesz = std.mem.readInt(u64, ph[32..40], .little);
        const p_memsz = std.mem.readInt(u64, ph[40..48], .little);

        if (p_type == PT_PHDR) {
            phdr_va = p_vaddr;
            continue;
        }
        if (p_type != PT_LOAD or p_memsz == 0) continue;
        if (p_offset + p_filesz > elf.len) return error.Truncated;

        if (phdr_va == 0 and p_offset <= e_phoff and e_phoff < p_offset + p_filesz) {
            phdr_va = p_vaddr + (e_phoff - p_offset);
        }

        // Convert ELF PF_X/PF_W/PF_R to Linux PROT_R/PROT_W/PROT_X
        var prot: u64 = 0;
        if (p_flags & 4 != 0) prot |= 1; // PF_R -> PROT_READ
        if (p_flags & 2 != 0) prot |= 2; // PF_W -> PROT_WRITE
        if (p_flags & 1 != 0) prot |= 4; // PF_X -> PROT_EXEC

        const seg_start = p_vaddr & ~@as(u64, mmu_mod.PAGE - 1);
        const seg_end = (p_vaddr + p_memsz + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
        if (!as.reserve(phys, seg_start, seg_end, prot)) return error.MapFailed;

        if (p_filesz > 0) {
            const foff: usize = @intCast(p_offset);
            const flen: usize = @intCast(p_filesz);
            if (!as.copyToUser(phys, p_vaddr, elf[foff .. foff + flen])) return error.MapFailed;
        }
        if (seg_end > max_va) max_va = seg_end;
    }

    as.brk_start = max_va;
    as.brk = max_va;

    // Map [sigpage]: mov x8, #139 (__NR_rt_sigreturn); svc #0
    if (!as.reserve(phys, mmu_mod.SIGPAGE_VA, mmu_mod.SIGPAGE_VA + mmu_mod.PAGE, 1 | 4)) return error.MapFailed;
    const sigcode = [8]u8{ 0x68, 0x11, 0x80, 0xd2, 0x01, 0x00, 0x00, 0xd4 };
    if (!as.copyToUser(phys, mmu_mod.SIGPAGE_VA, &sigcode)) return error.MapFailed;

    // Reserve user stack (RW)
    if (!as.reserve(phys, mmu_mod.STACK_TOP - mmu_mod.STACK_SIZE, mmu_mod.STACK_TOP, 1 | 2)) return error.MapFailed;

    // Build initial stack: strings + random + platform, then auxv, envp, argv, argc
    var sp: u64 = mmu_mod.STACK_TOP;

    // 16 random bytes for AT_RANDOM
    var rand_bytes: [16]u8 = undefined;
    env.get_random(&rand_bytes, 16);
    sp -= 16;
    const rand_va = sp;
    if (!as.copyToUser(phys, rand_va, &rand_bytes)) return error.MapFailed;

    // "aarch64\0" for AT_PLATFORM
    const platform_str = "aarch64\x00";
    sp -= platform_str.len;
    const platform_va = sp;
    if (!as.copyToUser(phys, platform_va, platform_str)) return error.MapFailed;

    var arg_vas: [256]u64 = undefined;
    var env_vas: [256]u64 = undefined;
    if (argv.len > arg_vas.len or envp.len > env_vas.len) return error.TooManyArgs;

    var idx: usize = envp.len;
    while (idx > 0) {
        idx -= 1;
        const s = envp[idx];
        sp -= s.len + 1;
        env_vas[idx] = sp;
        if (!as.copyToUser(phys, sp, s)) return error.MapFailed;
        if (!as.copyToUser(phys, sp + s.len, "\x00")) return error.MapFailed;
    }

    idx = argv.len;
    while (idx > 0) {
        idx -= 1;
        const s = argv[idx];
        sp -= s.len + 1;
        arg_vas[idx] = sp;
        if (!as.copyToUser(phys, sp, s)) return error.MapFailed;
        if (!as.copyToUser(phys, sp + s.len, "\x00")) return error.MapFailed;
    }

    var at_base: u64 = 0;
    var start_pc: u64 = e_entry;
    if (interp_elf) |iel| {
        if (!isArm64Elf(iel)) return error.NotElf64AArch64;
        const ie_type = std.mem.readInt(u16, iel[16..18], .little);
        const ibase: u64 = if (ie_type == ET_DYN) INTERP_BASE else 0;
        const ie_entry = ibase + std.mem.readInt(u64, iel[24..32], .little);
        const ie_phoff = std.mem.readInt(u64, iel[32..40], .little);
        const ie_phentsize = std.mem.readInt(u16, iel[54..56], .little);
        const ie_phnum = std.mem.readInt(u16, iel[56..58], .little);
        if (ie_phentsize < 56 or ie_phoff + @as(u64, ie_phentsize) * @as(u64, ie_phnum) > iel.len) {
            return error.Truncated;
        }
        var j: usize = 0;
        while (j < ie_phnum) : (j += 1) {
            const off: usize = @intCast(ie_phoff + j * ie_phentsize);
            const ph = iel[off .. off + 56];
            const p_type = std.mem.readInt(u32, ph[0..4], .little);
            const p_flags = std.mem.readInt(u32, ph[4..8], .little);
            const p_offset = std.mem.readInt(u64, ph[8..16], .little);
            const p_vaddr = ibase + std.mem.readInt(u64, ph[16..24], .little);
            const p_filesz = std.mem.readInt(u64, ph[32..40], .little);
            const p_memsz = std.mem.readInt(u64, ph[40..48], .little);
            if (p_type != PT_LOAD or p_memsz == 0) continue;
            if (p_offset + p_filesz > iel.len) return error.Truncated;
            var prot: u64 = 0;
            if (p_flags & 4 != 0) prot |= 1;
            if (p_flags & 2 != 0) prot |= 2;
            if (p_flags & 1 != 0) prot |= 4;
            const seg_start = p_vaddr & ~@as(u64, mmu_mod.PAGE - 1);
            const seg_end = (p_vaddr + p_memsz + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (!as.reserve(phys, seg_start, seg_end, prot)) return error.MapFailed;
            if (p_filesz > 0) {
                const foff: usize = @intCast(p_offset);
                const flen: usize = @intCast(p_filesz);
                if (!as.copyToUser(phys, p_vaddr, iel[foff .. foff + flen])) return error.MapFailed;
            }
        }
        at_base = ibase;
        start_pc = ie_entry;
    }

    const execfn_va: u64 = if (argv.len > 0) arg_vas[0] else platform_va;
    const auxv = [_][2]u64{
        .{ AT_PHDR, phdr_va },
        .{ AT_PHENT, e_phentsize },
        .{ AT_PHNUM, e_phnum },
        .{ AT_PAGESZ, mmu_mod.PAGE },
        .{ AT_BASE, at_base },
        .{ AT_ENTRY, e_entry },
        .{ AT_UID, 0 },
        .{ AT_EUID, 0 },
        .{ AT_GID, 0 },
        .{ AT_EGID, 0 },
        .{ AT_PLATFORM, platform_va },
        .{ AT_HWCAP, hwcap },
        .{ AT_HWCAP2, 0 },
        .{ AT_CLKTCK, 100 },
        .{ AT_SECURE, 0 },
        .{ AT_RANDOM, rand_va },
        .{ AT_EXECFN, execfn_va },
        .{ AT_MINSIGSTKSZ, 4720 },
        .{ AT_NULL, 0 },
    };

    const words: u64 = 1 + argv.len + 1 + envp.len + 1 + auxv.len * 2;
    sp = (sp - words * 8) & ~@as(u64, 15);
    var p = sp;

    if (!as.writeUserU64(phys, p, argv.len)) return error.MapFailed;
    p += 8;
    for (0..argv.len) |j| {
        if (!as.writeUserU64(phys, p, arg_vas[j])) return error.MapFailed;
        p += 8;
    }
    if (!as.writeUserU64(phys, p, 0)) return error.MapFailed;
    p += 8;
    for (0..envp.len) |j| {
        if (!as.writeUserU64(phys, p, env_vas[j])) return error.MapFailed;
        p += 8;
    }
    if (!as.writeUserU64(phys, p, 0)) return error.MapFailed;
    p += 8;
    for (auxv) |pair| {
        if (!as.writeUserU64(phys, p, pair[0])) return error.MapFailed;
        if (!as.writeUserU64(phys, p + 8, pair[1])) return error.MapFailed;
        p += 16;
    }

    regs.* = std.mem.zeroes(kw.struct_kw_regs);
    regs.pc = start_pc;
    regs.sp = sp;
    kw.kw_flush_tlb_all(phys.cpu);
}

pub fn loadElf(
    as: *AddressSpace,
    phys: *PhysAlloc,
    regs: *kw.struct_kw_regs,
    elf: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    hwcap: u64,
    pie_base: u64,
) LoadError!void {
    return loadElfWithInterp(as, phys, regs, elf, null, argv, envp, hwcap, pie_base);
}
