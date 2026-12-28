//! Relocation-free ELF64 AArch64 loader (`ET_EXEC` & `ET_DYN` PIE), `PT_INTERP`
//! extraction, and Linux userland initial stack (`argc`/`argv`/`envp`/`auxv`)
//! over `Sv48Mmu` + `SoftTlb`.

const std = @import("std");
const errors = @import("../../core/errors.zig");
const soft_tlb = @import("../../mem/soft_tlb.zig");
const sv48 = @import("../../mem/sv48_mmu.zig");

pub const EI_CLASS: usize = 4;
pub const EI_DATA: usize = 5;
pub const ELFCLASS64: u8 = 2;
pub const ELFDATA2LSB: u8 = 1;
pub const ET_EXEC: u16 = 2;
pub const ET_DYN: u16 = 3;
pub const EM_AARCH64: u16 = 183;

pub const PT_LOAD: u32 = 1;
pub const PT_INTERP: u32 = 3;
pub const PT_PHDR: u32 = 6;

pub const PF_X: u32 = 1;
pub const PF_W: u32 = 2;
pub const PF_R: u32 = 4;

pub const PIE_BASE: u64 = 0x0000_0000_0040_0000;
pub const INTERP_BASE: u64 = 0x0000_0000_4000_0000;

// Linux arm64 auxv keys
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
const AT_HWCAP: u64 = 16;
const AT_CLKTCK: u64 = 17;
const AT_SECURE: u64 = 23;
const AT_RANDOM: u64 = 25;

pub const LoadedElf = struct {
    entry: u64 = 0,
    phdr_va: u64 = 0,
    phent: u16 = 0,
    phnum: u16 = 0,
    load_bias: u64 = 0,
    brk: u64 = 0,
    interp_len: usize = 0,
    interp_buf: [256]u8 = @splat(0),

    pub fn interpPath(self: *const LoadedElf) ?[]const u8 {
        if (self.interp_len == 0) return null;
        return self.interp_buf[0..self.interp_len];
    }
};

pub fn isElf64AArch64(bytes: []const u8) bool {
    if (bytes.len < 64) return false;
    if (bytes[0] != 0x7F or bytes[1] != 'E' or bytes[2] != 'L' or bytes[3] != 'F') return false;
    if (bytes[EI_CLASS] != ELFCLASS64 or bytes[EI_DATA] != ELFDATA2LSB) return false;
    const e_type = std.mem.readInt(u16, bytes[16..18], .little);
    const e_machine = std.mem.readInt(u16, bytes[18..20], .little);
    return (e_type == ET_EXEC or e_type == ET_DYN) and e_machine == EM_AARCH64;
}

/// Extracts the `PT_INTERP` path (without trailing NUL) from an ELF64 AArch64 image, if present.
pub fn extractInterpPath(bytes: []const u8) ?[]const u8 {
    if (!isElf64AArch64(bytes)) return null;
    const e_phoff = std.mem.readInt(u64, bytes[32..40], .little);
    const e_phentsize = std.mem.readInt(u16, bytes[54..56], .little);
    const e_phnum = std.mem.readInt(u16, bytes[56..58], .little);
    if (e_phentsize < 56) return null;
    const ph_end = std.math.add(u64, e_phoff, @as(u64, e_phentsize) * @as(u64, e_phnum)) catch return null;
    if (ph_end > bytes.len) return null;
    for (0..e_phnum) |i| {
        const off: usize = @intCast(e_phoff + @as(u64, @intCast(i)) * @as(u64, e_phentsize));
        const ph = bytes[off .. off + 56];
        const p_type = std.mem.readInt(u32, ph[0..4], .little);
        if (p_type == PT_INTERP) {
            const p_offset = std.mem.readInt(u64, ph[8..16], .little);
            const p_filesz = std.mem.readInt(u64, ph[32..40], .little);
            if (p_filesz == 0 or p_offset + p_filesz > bytes.len) return null;
            var sl = bytes[@intCast(p_offset)..@intCast(p_offset + p_filesz)];
            while (sl.len > 0 and sl[sl.len - 1] == 0) sl = sl[0 .. sl.len - 1];
            return if (sl.len > 0) sl else null;
        }
    }
    return null;
}

/// Loads an ELF64 AArch64 image into `mmu` at `base_override` (for `ET_DYN` PIE/interp).
pub fn loadElf64(
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    bytes: []const u8,
    base_override: u64,
) errors.Result(LoadedElf) {
    if (!isElf64AArch64(bytes)) return .{ .err = .invalid_srk };

    const e_type = std.mem.readInt(u16, bytes[16..18], .little);
    const e_entry = std.mem.readInt(u64, bytes[24..32], .little);
    const e_phoff = std.mem.readInt(u64, bytes[32..40], .little);
    const e_phentsize = std.mem.readInt(u16, bytes[54..56], .little);
    const e_phnum = std.mem.readInt(u16, bytes[56..58], .little);

    if (e_phentsize < 56) return .{ .err = .invalid_srk };
    const ph_end = std.math.add(u64, e_phoff, @as(u64, e_phentsize) * @as(u64, e_phnum)) catch return .{ .err = .invalid_srk };
    if (ph_end > bytes.len) return .{ .err = .invalid_srk };

    const load_bias: u64 = if (e_type == ET_DYN) (if (base_override != 0) base_override else PIE_BASE) else 0;

    var res: LoadedElf = .{
        .entry = load_bias +% e_entry,
        .phent = e_phentsize,
        .phnum = e_phnum,
        .load_bias = load_bias,
    };

    var max_end: u64 = 0;
    var first_load_va: u64 = 0;
    var saw_load = false;

    for (0..e_phnum) |i| {
        const off: usize = @intCast(e_phoff + @as(u64, @intCast(i)) * @as(u64, e_phentsize));
        const ph = bytes[off .. off + 56];
        const p_type = std.mem.readInt(u32, ph[0..4], .little);
        const p_flags = std.mem.readInt(u32, ph[4..8], .little);
        const p_offset = std.mem.readInt(u64, ph[8..16], .little);
        const p_vaddr = std.mem.readInt(u64, ph[16..24], .little);
        const p_filesz = std.mem.readInt(u64, ph[32..40], .little);
        const p_memsz = std.mem.readInt(u64, ph[40..48], .little);

        if (p_type == PT_PHDR) {
            res.phdr_va = load_bias +% p_vaddr;
        } else if (p_type == PT_INTERP and p_filesz > 0) {
            if (p_offset + p_filesz > bytes.len) return .{ .err = .invalid_srk };
            var sl = bytes[@intCast(p_offset)..@intCast(p_offset + p_filesz)];
            while (sl.len > 0 and sl[sl.len - 1] == 0) sl = sl[0 .. sl.len - 1];
            const cp = @min(sl.len, res.interp_buf.len);
            @memcpy(res.interp_buf[0..cp], sl[0..cp]);
            res.interp_len = cp;
        } else if (p_type == PT_LOAD and p_memsz > 0) {
            if (p_offset + p_filesz > bytes.len) return .{ .err = .invalid_srk };
            const seg_va = load_bias +% p_vaddr;
            if (!saw_load) {
                first_load_va = seg_va;
                saw_load = true;
            }
            var prot: u64 = 0;
            if ((p_flags & PF_R) != 0) prot |= sv48.PTE_R;
            if ((p_flags & PF_W) != 0) prot |= sv48.PTE_W;
            if ((p_flags & PF_X) != 0) prot |= sv48.PTE_X;
            // Map temporarily writable so `copyIn` populates code/rodata, then tighten if needed.
            if (!mmu.mapAnonRange(phys, tlb, seg_va, p_memsz, prot | sv48.PTE_W)) {
                return .{ .err = .out_of_memory };
            }
            if (p_filesz > 0) {
                const err = mmu.copyIn(phys, tlb, seg_va, bytes[@intCast(p_offset)..@intCast(p_offset + p_filesz)]);
                if (err != .none) return .{ .err = err };
            }
            const seg_end = std.mem.alignForward(u64, seg_va + p_memsz, sv48.PAGE);
            if (seg_end > max_end) max_end = seg_end;
        }
    }

    if (res.phdr_va == 0 and saw_load) {
        res.phdr_va = first_load_va +% e_phoff;
    }
    res.brk = max_end;
    if (mmu.brk_start == 0) {
        mmu.brk_start = max_end;
        mmu.brk = max_end;
    }
    return .{ .ok = res };
}

/// Maps the guest stack and writes the Linux arm64 initial stack frame
/// (`argc`, `argv[]`, `NULL`, `envp[]`, `NULL`, `auxv[]`, strings, 16-byte aligned `sp`).
pub fn setupInitialStack(
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    elf: *const LoadedElf,
    interp_base: u64,
    argv: []const []const u8,
    envp: []const []const u8,
    random16: [16]u8,
) errors.Result(u64) {
    const stack_top = sv48.STACK_TOP;
    const stack_size: u64 = 1 << 20; // 1 MiB demand-zero stack
    if (!mmu.mapAnonRange(phys, tlb, stack_top - stack_size, stack_size, sv48.PTE_R | sv48.PTE_W)) {
        return .{ .err = .out_of_memory };
    }

    var sp = stack_top - 16;

    // 16 random bytes for AT_RANDOM
    sp -= 16;
    const rand_va = sp;
    const rerr = mmu.copyIn(phys, tlb, rand_va, &random16);
    if (rerr != .none) return .{ .err = rerr };

    // Copy argv and envp strings onto stack
    var argv_vas: [64]u64 = @splat(0);
    const n_argc = @min(argv.len, argv_vas.len);
    for (0..n_argc) |i| {
        const s = argv[i];
        sp -= s.len + 1;
        argv_vas[i] = sp;
        const e1 = mmu.copyIn(phys, tlb, sp, s);
        if (e1 != .none) return .{ .err = e1 };
        const nul = [_]u8{0};
        const e2 = mmu.copyIn(phys, tlb, sp + s.len, &nul);
        if (e2 != .none) return .{ .err = e2 };
    }

    var envp_vas: [256]u64 = @splat(0);
    const n_envc = @min(envp.len, envp_vas.len);
    for (0..n_envc) |i| {
        const s = envp[i];
        sp -= s.len + 1;
        envp_vas[i] = sp;
        const e1 = mmu.copyIn(phys, tlb, sp, s);
        if (e1 != .none) return .{ .err = e1 };
        const nul = [_]u8{0};
        const e2 = mmu.copyIn(phys, tlb, sp + s.len, &nul);
        if (e2 != .none) return .{ .err = e2 };
    }

    const auxv = [_][2]u64{
        .{ AT_PHDR, elf.phdr_va },
        .{ AT_PHENT, elf.phent },
        .{ AT_PHNUM, elf.phnum },
        .{ AT_PAGESZ, sv48.PAGE },
        .{ AT_BASE, interp_base },
        .{ AT_ENTRY, elf.entry },
        .{ AT_UID, 1000 },
        .{ AT_EUID, 1000 },
        .{ AT_GID, 1000 },
        .{ AT_EGID, 1000 },
        .{ AT_HWCAP, 3 }, // FP | ASIMD
        .{ AT_CLKTCK, 100 },
        .{ AT_SECURE, 0 },
        .{ AT_RANDOM, rand_va },
        .{ AT_NULL, 0 },
    };

    const total_words = 1 + n_argc + 1 + n_envc + 1 + auxv.len * 2;
    sp = (sp - @as(u64, total_words) * 8) & ~@as(u64, 15);
    var cur = sp;

    const pushU64 = struct {
        fn go(m: *sv48.AddressSpace, p: *sv48.PhysAlloc, t: *soft_tlb.SoftTlb, addr: *u64, val: u64) errors.VmError {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, val, .little);
            const e = m.copyIn(p, t, addr.*, &buf);
            addr.* += 8;
            return e;
        }
    }.go;

    if (pushU64(mmu, phys, tlb, &cur, n_argc) != .none) return .{ .err = .tlb_fault };
    for (0..n_argc) |i| {
        if (pushU64(mmu, phys, tlb, &cur, argv_vas[i]) != .none) return .{ .err = .tlb_fault };
    }
    if (pushU64(mmu, phys, tlb, &cur, 0) != .none) return .{ .err = .tlb_fault };
    for (0..n_envc) |i| {
        if (pushU64(mmu, phys, tlb, &cur, envp_vas[i]) != .none) return .{ .err = .tlb_fault };
    }
    if (pushU64(mmu, phys, tlb, &cur, 0) != .none) return .{ .err = .tlb_fault };
    for (auxv) |pair| {
        if (pushU64(mmu, phys, tlb, &cur, pair[0]) != .none) return .{ .err = .tlb_fault };
        if (pushU64(mmu, phys, tlb, &cur, pair[1]) != .none) return .{ .err = .tlb_fault };
    }

    return .{ .ok = sp };
}

test "ELF64 AArch64 loader maps PT_LOAD segments and builds 16-byte aligned Linux stack" {
    const arena_mod = @import("../../core/arena.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var phys = sv48.PhysAlloc.init(arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer phys.deinit();
    var tlb_buf: [64]soft_tlb.SoftTlbEntry = undefined;
    var tlb = soft_tlb.SoftTlb.init(&tlb_buf).?;
    var mmu = sv48.AddressSpace.init(&phys).?;
    defer mmu.deinit(&arena, &phys, &tlb);

    // Build a minimal valid ELF64 AArch64 ET_DYN binary (64B ehdr + 56B phdr + 8B code)
    var elf_img: [128]u8 = @splat(0);
    elf_img[0] = 0x7F;
    elf_img[1] = 'E';
    elf_img[2] = 'L';
    elf_img[3] = 'F';
    elf_img[EI_CLASS] = ELFCLASS64;
    elf_img[EI_DATA] = ELFDATA2LSB;
    elf_img[6] = 1;
    std.mem.writeInt(u16, elf_img[16..18], ET_DYN, .little);
    std.mem.writeInt(u16, elf_img[18..20], EM_AARCH64, .little);
    std.mem.writeInt(u32, elf_img[20..24], 1, .little);
    std.mem.writeInt(u64, elf_img[24..32], 120, .little); // e_entry
    std.mem.writeInt(u64, elf_img[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, elf_img[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, elf_img[56..58], 1, .little); // e_phnum

    // PT_LOAD at offset 64
    std.mem.writeInt(u32, elf_img[64..68], PT_LOAD, .little);
    std.mem.writeInt(u32, elf_img[68..72], PF_R | PF_X, .little);
    std.mem.writeInt(u64, elf_img[72..80], 0, .little); // p_offset
    std.mem.writeInt(u64, elf_img[80..88], 0, .little); // p_vaddr
    std.mem.writeInt(u64, elf_img[96..104], 128, .little); // p_filesz
    std.mem.writeInt(u64, elf_img[104..112], 128, .little); // p_memsz
    std.mem.writeInt(u32, elf_img[120..124], 0xD503_201F, .little); // nop
    std.mem.writeInt(u32, elf_img[124..128], 0xD400_0001, .little); // svc #0

    const lres = loadElf64(&mmu, &phys, &tlb, &elf_img, 0);
    try std.testing.expect(!lres.isErr());
    try std.testing.expectEqual(PIE_BASE + 120, lres.ok.entry);

    const sp_res = setupInitialStack(&mmu, &phys, &tlb, &lres.ok, 0, &.{"/bin/test"}, &.{"HOME=/"}, @splat(0xAB));
    try std.testing.expect(!sp_res.isErr());
    try std.testing.expectEqual(@as(u64, 0), sp_res.ok & 15);

    // Verify argc == 1 at [sp]
    var argc_buf: [8]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, mmu.copyOut(&phys, &tlb, sp_res.ok, &argc_buf));
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, &argc_buf, .little));
}
