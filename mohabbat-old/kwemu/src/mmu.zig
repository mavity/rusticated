//! 4-level Sv48 page table manager, physical frame allocator, and Copy-on-Write for kwemu.

const std = @import("std");
const builtin = @import("builtin");

const kw = if (builtin.is_test) struct {
    pub const KW_ACCESS_READ: u32 = 0;
    pub const KW_ACCESS_WRITE: u32 = 1;
    pub const KW_ACCESS_EXEC: u32 = 2;
    pub const struct_kw_cpu = extern struct {
        phys_base: u64 = 0,
        pgd: u64 = 0,
    };
    pub fn kw_set_pgd(cpu: *struct_kw_cpu, pgd: u64) void {
        cpu.pgd = pgd;
    }
    pub fn kw_flush_tlb_all(_: *struct_kw_cpu) void {}
    pub fn kw_flush_tlb_range(_: *struct_kw_cpu, _: u64, _: u64) void {}
} else @import("kw_h");

pub const PAGE: u64 = 4096;
pub const PA_BASE: u64 = 0x8000_0000;
pub const MAX_PHYS_BYTES: u64 = 2 << 30;
pub const MAX_FRAMES: usize = MAX_PHYS_BYTES / PAGE;

pub const PTE_V: u64 = 1 << 0;
pub const PTE_R: u64 = 1 << 1;
pub const PTE_W: u64 = 1 << 2;
pub const PTE_X: u64 = 1 << 3;
pub const PTE_U: u64 = 1 << 4;
pub const PTE_A: u64 = 1 << 6;
pub const PTE_D: u64 = 1 << 7;
pub const PTE_RESV: u64 = 1 << 8; // software: reserved, demand-zero on fault
pub const PTE_COW: u64 = 1 << 9; // software: copy-on-write
pub const PROT_BITS: u64 = PTE_R | PTE_W | PTE_X;

pub const STACK_TOP: u64 = 0x3f_ffff_0000;
pub const STACK_SIZE: u64 = 8 << 20;
pub const MMAP_BASE: u64 = 0x3f_0000_0000;
pub const MMAP_MIN_ADDR: u64 = 0x1000_0000;
pub const SIGPAGE_VA: u64 = 0x3f_ffff_8000;

pub const MAX_VMAS: usize = 512;
pub const NO_FILE: u16 = 0xFFFF;

pub const Vma = struct {
    used: bool = false,
    start: u64 = 0,
    end: u64 = 0,
    prot: u64 = 0,
    shared: bool = false,
    open_file_idx: u16 = NO_FILE,
    file_off: u64 = 0,
};

/// Kernel-global physical frame allocator with intrusive free list and per-frame refcounts.
pub const PhysAlloc = struct {
    mem: []align(4096) u8,
    next_frame: u64 = 0,
    free_head: u64 = 0,
    free_count: usize = 0,
    cpu: *kw.struct_kw_cpu,
    refcounts: [MAX_FRAMES]u16 = std.mem.zeroes([MAX_FRAMES]u16),

    pub fn initInPlace(self: *PhysAlloc, mem: []align(4096) u8, cpu: *kw.struct_kw_cpu) void {
        self.mem = mem;
        self.next_frame = 0;
        self.free_head = 0;
        self.free_count = 0;
        self.cpu = cpu;
        cpu.phys_base = @as(u64, @intFromPtr(mem.ptr)) -% PA_BASE;
    }

    pub inline fn frameIdx(pa: u64) usize {
        return @intCast((pa - PA_BASE) >> 12);
    }

    pub inline fn refcount(self: *const PhysAlloc, pa: u64) u16 {
        return self.refcounts[frameIdx(pa)];
    }

    pub inline fn usedFrames(self: *const PhysAlloc) usize {
        return @as(usize, @intCast(self.next_frame >> 12)) - self.free_count;
    }

    pub inline fn freeBytes(self: *const PhysAlloc) u64 {
        return (self.mem.len - self.next_frame) + @as(u64, self.free_count) * PAGE;
    }

    pub fn allocFrame(self: *PhysAlloc) ?u64 {
        if (self.free_head != 0) {
            const pa = self.free_head;
            const ptr = self.hostPtr(pa);
            self.free_head = std.mem.readInt(u64, ptr[0..8], .little);
            self.free_count -= 1;
            @memset(ptr[0..PAGE], 0);
            self.refcounts[frameIdx(pa)] = 1;
            return pa;
        }
        if (self.next_frame + PAGE > MAX_PHYS_BYTES) {
            return null;
        }
        if (self.next_frame + PAGE > self.mem.len) {
            if (builtin.is_test) {
                return null;
            }
            const grow_bytes: usize = 32 << 20;
            const grow_pages = grow_bytes / 65536;
            const old = @wasmMemoryGrow(0, grow_pages);
            if (old < 0) {
                const small_pages = 16;
                if (@wasmMemoryGrow(0, small_pages) < 0) {
                    return null;
                }
                self.mem = self.mem.ptr[0 .. self.mem.len + small_pages * 65536];
            } else {
                self.mem = self.mem.ptr[0 .. self.mem.len + grow_pages * 65536];
            }
        }
        const pa = PA_BASE + self.next_frame;
        self.next_frame += PAGE;
        const idx = frameIdx(pa);
        self.refcounts[idx] = 1;
        return pa;
    }

    pub fn incRef(self: *PhysAlloc, pa: u64) void {
        const idx = frameIdx(pa);
        if (self.refcounts[idx] < std.math.maxInt(u16)) {
            self.refcounts[idx] += 1;
        }
    }

    pub fn decRef(self: *PhysAlloc, pa: u64) void {
        const idx = frameIdx(pa);
        std.debug.assert(self.refcounts[idx] > 0);
        self.refcounts[idx] -= 1;
        if (self.refcounts[idx] == 0) {
            const ptr = self.hostPtr(pa);
            std.mem.writeInt(u64, ptr[0..8], self.free_head, .little);
            self.free_head = pa;
            self.free_count += 1;
        }
    }

    pub inline fn hostPtr(self: *const PhysAlloc, pa: u64) [*]u8 {
        return self.mem.ptr + @as(usize, @intCast(pa - PA_BASE));
    }

    inline fn table(self: *const PhysAlloc, pa: u64) *[512]u64 {
        return @ptrCast(@alignCast(self.hostPtr(pa)));
    }
};

/// Per-process Sv48 virtual address space.
pub const AddressSpace = struct {
    pgd: u64 = 0,
    brk_start: u64 = 0,
    brk: u64 = 0,
    mmap_top: u64 = MMAP_BASE,
    vmas: []Vma = &.{},
    retain_file: ?*const fn (u16) void = null,
    release_file: ?*const fn (u16) void = null,

    pub fn init(phys: *PhysAlloc, vma_buf: []Vma) ?AddressSpace {
        const pgd = phys.allocFrame() orelse return null;
        @memset(vma_buf, .{});
        return .{ .pgd = pgd, .vmas = vma_buf };
    }

    pub fn destroy(self: *AddressSpace, phys: *PhysAlloc) void {
        self.clearVmas();
        if (self.pgd == 0) return;
        destroyTable(phys, self.pgd, 3);
        phys.decRef(self.pgd);
        self.pgd = 0;
        kw.kw_flush_tlb_all(phys.cpu);
    }

    pub fn clearVmas(self: *AddressSpace) void {
        for (self.vmas) |*v| {
            if (v.used) {
                if (v.open_file_idx != NO_FILE) {
                    if (self.release_file) |rel| rel(v.open_file_idx);
                }
                v.* = .{};
            }
        }
    }

    pub fn findVma(self: *const AddressSpace, va: u64) ?*const Vma {
        for (self.vmas) |*v| {
            if (v.used and va >= v.start and va < v.end) return v;
        }
        return null;
    }

    pub fn findFreeVa(self: *const AddressSpace, len: u64, hint: u64) ?u64 {
        if (hint != 0) {
            const h = hint & ~(PAGE - 1);
            if (h >= MMAP_MIN_ADDR and h <= MMAP_BASE and len <= MMAP_BASE - h) {
                const h_end = h + len;
                var overlap = false;
                for (self.vmas) |*v| {
                    if (v.used and h < v.end and h_end > v.start) {
                        overlap = true;
                        break;
                    }
                }
                if (!overlap) return h;
            }
        }

        var cand_end: u64 = MMAP_BASE;
        while (cand_end >= MMAP_MIN_ADDR + len) {
            const cand_start = cand_end - len;
            var hit_start: ?u64 = null;
            for (self.vmas) |*v| {
                if (v.used and cand_start < v.end and cand_end > v.start) {
                    const aligned_start = v.start & ~(PAGE - 1);
                    if (hit_start == null or aligned_start > hit_start.?) {
                        hit_start = aligned_start;
                    }
                }
            }
            if (hit_start == null) {
                return cand_start;
            }
            if (hit_start.? < cand_end) {
                cand_end = hit_start.?;
            } else {
                break;
            }
        }
        return null;
    }

    pub fn addVma(self: *AddressSpace, start: u64, end: u64, prot: u64, shared: bool, open_file_idx: u16, file_off: u64) bool {
        if (end <= start) return true;
        self.removeVmas(start, end);
        if (open_file_idx == NO_FILE and !shared) {
            for (self.vmas) |*v| {
                if (v.used and v.open_file_idx == NO_FILE and !v.shared and v.prot == prot) {
                    if (v.end == start) {
                        v.end = end;
                        return true;
                    }
                    if (v.start == end) {
                        v.start = start;
                        return true;
                    }
                }
            }
        }
        for (self.vmas) |*v| {
            if (!v.used) {
                v.* = .{
                    .used = true,
                    .start = start,
                    .end = end,
                    .prot = prot,
                    .shared = shared,
                    .open_file_idx = open_file_idx,
                    .file_off = file_off,
                };
                if (open_file_idx != NO_FILE) {
                    if (self.retain_file) |ret| ret(open_file_idx);
                }
                return true;
            }
        }
        return false;
    }

    pub fn removeVmas(self: *AddressSpace, start: u64, end: u64) void {
        if (end <= start) return;
        for (self.vmas) |*v| {
            if (!v.used) continue;
            if (end <= v.start or start >= v.end) continue;
            if (start <= v.start and end >= v.end) {
                if (v.open_file_idx != NO_FILE) {
                    if (self.release_file) |rel| rel(v.open_file_idx);
                }
                v.* = .{};
            } else if (start <= v.start and end < v.end) {
                if (v.open_file_idx != NO_FILE) v.file_off += (end - v.start);
                v.start = end;
            } else if (start > v.start and end >= v.end) {
                v.end = start;
            } else {
                const orig_end = v.end;
                const orig_off = v.file_off;
                v.end = start;
                for (self.vmas) |*nv| {
                    if (!nv.used) {
                        nv.* = .{
                            .used = true,
                            .start = end,
                            .end = orig_end,
                            .prot = v.prot,
                            .shared = v.shared,
                            .open_file_idx = v.open_file_idx,
                            .file_off = if (v.open_file_idx != NO_FILE) orig_off + (end - v.start) else 0,
                        };
                        if (v.open_file_idx != NO_FILE) {
                            if (self.retain_file) |ret| ret(v.open_file_idx);
                        }
                        break;
                    }
                }
            }
        }
    }

    fn protectVmas(self: *AddressSpace, start: u64, end: u64, prot: u64) void {
        var i: usize = 0;
        while (i < self.vmas.len) : (i += 1) {
            const v = &self.vmas[i];
            if (!v.used) continue;
            if (end <= v.start or start >= v.end) continue;
            if (v.prot == prot) continue;
            if (start <= v.start and end >= v.end) {
                v.prot = prot;
            } else if (start <= v.start and end < v.end) {
                const orig_end = v.end;
                const orig_prot = v.prot;
                const orig_off = v.file_off;
                const of_idx = v.open_file_idx;
                const shared = v.shared;
                v.end = end;
                v.prot = prot;
                for (self.vmas) |*nv| {
                    if (!nv.used) {
                        nv.* = .{
                            .used = true,
                            .start = end,
                            .end = orig_end,
                            .prot = orig_prot,
                            .shared = shared,
                            .open_file_idx = of_idx,
                            .file_off = if (of_idx != NO_FILE) orig_off + (end - v.start) else 0,
                        };
                        if (of_idx != NO_FILE) {
                            if (self.retain_file) |ret| ret(of_idx);
                        }
                        break;
                    }
                }
            } else if (start > v.start and end >= v.end) {
                const orig_end = v.end;
                const orig_off = v.file_off;
                const of_idx = v.open_file_idx;
                const shared = v.shared;
                v.end = start;
                for (self.vmas) |*nv| {
                    if (!nv.used) {
                        nv.* = .{
                            .used = true,
                            .start = start,
                            .end = orig_end,
                            .prot = prot,
                            .shared = shared,
                            .open_file_idx = of_idx,
                            .file_off = if (of_idx != NO_FILE) orig_off + (start - v.start) else 0,
                        };
                        if (of_idx != NO_FILE) {
                            if (self.retain_file) |ret| ret(of_idx);
                        }
                        break;
                    }
                }
            } else {
                const orig_start = v.start;
                const orig_end = v.end;
                const orig_prot = v.prot;
                const orig_off = v.file_off;
                const of_idx = v.open_file_idx;
                const shared = v.shared;
                v.end = start;
                for (self.vmas) |*mid| {
                    if (!mid.used) {
                        mid.* = .{
                            .used = true,
                            .start = start,
                            .end = end,
                            .prot = prot,
                            .shared = shared,
                            .open_file_idx = of_idx,
                            .file_off = if (of_idx != NO_FILE) orig_off + (start - orig_start) else 0,
                        };
                        if (of_idx != NO_FILE) {
                            if (self.retain_file) |ret| ret(of_idx);
                        }
                        break;
                    }
                }
                for (self.vmas) |*tail| {
                    if (!tail.used) {
                        tail.* = .{
                            .used = true,
                            .start = end,
                            .end = orig_end,
                            .prot = orig_prot,
                            .shared = shared,
                            .open_file_idx = of_idx,
                            .file_off = if (of_idx != NO_FILE) orig_off + (end - orig_start) else 0,
                        };
                        if (of_idx != NO_FILE) {
                            if (self.retain_file) |ret| ret(of_idx);
                        }
                        break;
                    }
                }
            }
        }
    }

    fn destroyTable(phys: *PhysAlloc, table_pa: u64, level: u6) void {
        const tbl = phys.table(table_pa);
        for (tbl) |e| {
            if (e & PTE_V == 0) continue;
            const child_pa = (e >> 10) << 12;
            if (level > 0) {
                if (level > 1) {
                    destroyTable(phys, child_pa, level - 1);
                } else {
                    // level == 1: child is level 0 leaf table
                    const leaf_tbl = phys.table(child_pa);
                    for (leaf_tbl) |le| {
                        if (le & PTE_V != 0) {
                            phys.decRef((le >> 10) << 12);
                        }
                    }
                }
                phys.decRef(child_pa);
            } else {
                phys.decRef(child_pa);
            }
        }
    }

    pub fn clone(self: *AddressSpace, phys: *PhysAlloc, dst_vma_buf: []Vma) ?AddressSpace {
        return self.cloneWithShared(phys, dst_vma_buf, &.{});
    }

    pub fn cloneWithShared(self: *AddressSpace, phys: *PhysAlloc, dst_vma_buf: []Vma, shared_ranges: []const [2]u64) ?AddressSpace {
        const dst_pgd = phys.allocFrame() orelse return null;
        if (!cloneTable(phys, self.pgd, dst_pgd, 3, 0, shared_ranges)) {
            destroyTable(phys, dst_pgd, 3);
            phys.decRef(dst_pgd);
            return null;
        }
        kw.kw_flush_tlb_all(phys.cpu);
        @memset(dst_vma_buf, .{});
        const copy_len = @min(self.vmas.len, dst_vma_buf.len);
        @memcpy(dst_vma_buf[0..copy_len], self.vmas[0..copy_len]);
        const out: AddressSpace = .{
            .pgd = dst_pgd,
            .brk_start = self.brk_start,
            .brk = self.brk,
            .mmap_top = self.mmap_top,
            .vmas = dst_vma_buf,
            .retain_file = self.retain_file,
            .release_file = self.release_file,
        };
        if (out.retain_file) |ret| {
            for (out.vmas) |*v| {
                if (v.used and v.open_file_idx != NO_FILE) {
                    ret(v.open_file_idx);
                }
            }
        }
        return out;
    }

    fn isSharedVa(va: u64, shared_ranges: []const [2]u64) bool {
        for (shared_ranges) |r| {
            if (va >= r[0] and va < r[1]) return true;
        }
        return false;
    }

    fn cloneTable(phys: *PhysAlloc, src_pa: u64, dst_pa: u64, level: u6, base_va: u64, shared_ranges: []const [2]u64) bool {
        const src_tbl = phys.table(src_pa);
        const dst_tbl = phys.table(dst_pa);
        const shift: u6 = 12 + 9 * level;
        for (src_tbl, 0..) |*src_e, i| {
            const e = src_e.*;
            const entry_va = base_va | (@as(u64, i) << shift);
            if (level > 0) {
                if (e & PTE_V == 0) continue;
                const src_child = (e >> 10) << 12;
                const dst_child = phys.allocFrame() orelse return false;
                dst_tbl[i] = ((dst_child >> 12) << 10) | PTE_V;
                if (!cloneTable(phys, src_child, dst_child, level - 1, entry_va, shared_ranges)) {
                    return false;
                }
            } else {
                if (e & PTE_V != 0) {
                    const leaf_pa = (e >> 10) << 12;
                    if ((e & PTE_W != 0) and !isSharedVa(entry_va, shared_ranges)) {
                        const cow_pte = (e & ~PTE_W) | PTE_COW;
                        src_e.* = cow_pte;
                        dst_tbl[i] = cow_pte;
                    } else {
                        dst_tbl[i] = e;
                    }
                    phys.incRef(leaf_pa);
                } else if (e & PTE_RESV != 0) {
                    dst_tbl[i] = e;
                }
            }
        }
        return true;
    }

    pub fn resolvePa(self: *const AddressSpace, phys: *PhysAlloc, va: u64) ?u64 {
        const s = self.slot(phys, va, false) orelse return null;
        if (s.* & PTE_V == 0) return null;
        return ((s.* >> 10) << 12) | (va & (PAGE - 1));
    }

    pub fn slot(self: *const AddressSpace, phys: *PhysAlloc, va: u64, create: bool) ?*u64 {
        if (va >= (@as(u64, 1) << 48)) return null;
        var t = self.pgd;
        var level: u6 = 3;
        while (level > 0) : (level -= 1) {
            const e = &phys.table(t)[@intCast((va >> (12 + 9 * level)) & 511)];
            if (e.* & PTE_V == 0) {
                if (!create) return null;
                const child = phys.allocFrame() orelse return null;
                e.* = ((child >> 12) << 10) | PTE_V;
            }
            t = (e.* >> 10) << 12;
        }
        return &phys.table(t)[@intCast((va >> 12) & 511)];
    }

    pub fn protPte(prot: u64) u64 {
        var p: u64 = 0;
        if (prot & 1 != 0) p |= PTE_R;
        if (prot & 2 != 0) p |= PTE_W | PTE_R; // W requires R in Sv48
        if (prot & 4 != 0) p |= PTE_X;
        return p;
    }

    fn vmaAllowsAccess(prot: u64, access: u32) bool {
        return switch (access) {
            kw.KW_ACCESS_READ => (prot & (1 | 2)) != 0,
            kw.KW_ACCESS_WRITE => (prot & 2) != 0,
            kw.KW_ACCESS_EXEC => (prot & 4) != 0,
            else => false,
        };
    }

    pub fn reserve(self: *AddressSpace, phys: *PhysAlloc, start: u64, end: u64, prot: u64) bool {
        if (end <= start) return true;
        if (!self.addVma(start, end, prot, false, NO_FILE, 0)) return false;
        self.protectExisting(phys, start, end, prot);
        kw.kw_flush_tlb_range(phys.cpu, start, end);
        return true;
    }

    pub fn unmap(self: *AddressSpace, phys: *PhysAlloc, start: u64, end: u64) void {
        if (end <= start) return;
        self.removeVmas(start, end);
        if (self.pgd != 0) {
            _ = unmapRange(phys, self.pgd, 3, 0, start, end);
        }
        kw.kw_flush_tlb_range(phys.cpu, start, end);
    }

    pub fn dontneed(self: *AddressSpace, phys: *PhysAlloc, start: u64, end: u64) void {
        if (end <= start) return;
        if (self.pgd != 0) {
            _ = unmapRange(phys, self.pgd, 3, 0, start, end);
        }
        kw.kw_flush_tlb_range(phys.cpu, start, end);
    }

    pub fn protect(self: *AddressSpace, phys: *PhysAlloc, start: u64, end: u64, prot: u64) void {
        if (end <= start) return;
        self.protectVmas(start, end, prot);
        self.protectExisting(phys, start, end, prot);
        kw.kw_flush_tlb_range(phys.cpu, start, end);
    }

    fn protectExisting(self: *AddressSpace, phys: *PhysAlloc, start: u64, end: u64, prot: u64) void {
        if (self.pgd == 0 or end <= start) return;
        protectRange(phys, self.pgd, 3, 0, start, end, prot);
    }

    fn protectRange(phys: *PhysAlloc, table_pa: u64, level: u6, base_va: u64, start: u64, end: u64, prot: u64) void {
        const tbl = phys.table(table_pa);
        const shift: u6 = 12 + 9 * level;
        const span: u64 = @as(u64, 1) << shift;
        for (tbl, 0..) |*e_ptr, i| {
            const e = e_ptr.*;
            if (e & (PTE_V | PTE_RESV) == 0) continue;
            const entry_va = base_va + (@as(u64, i) << shift);
            const entry_end = entry_va + span;
            if (entry_end <= start or entry_va >= end) continue;
            if (level > 0) {
                if (e & PTE_V != 0) {
                    protectRange(phys, (e >> 10) << 12, level - 1, entry_va, start, end, prot);
                }
            } else if (e & PTE_V != 0) {
                const pa = (e >> 10) << 12;
                var new_pte = (e & ~PROT_BITS) | protPte(prot);
                if ((prot & 2) != 0) {
                    if ((e & PTE_COW != 0) or phys.refcount(pa) > 1) {
                        new_pte = (new_pte & ~PTE_W) | PTE_COW;
                    }
                } else {
                    new_pte &= ~PTE_COW;
                }
                e_ptr.* = new_pte;
            } else if (e & PTE_RESV != 0) {
                e_ptr.* = (e & ~PROT_BITS) | protPte(prot);
            }
        }
    }

    fn unmapRange(phys: *PhysAlloc, table_pa: u64, level: u6, base_va: u64, start: u64, end: u64) bool {
        const tbl = phys.table(table_pa);
        const shift: u6 = 12 + 9 * level;
        const span: u64 = @as(u64, 1) << shift;
        var all_empty = true;
        for (tbl, 0..) |*e_ptr, i| {
            const e = e_ptr.*;
            if (e == 0) continue;
            const entry_va = base_va + (@as(u64, i) << shift);
            const entry_end = entry_va + span;
            if (entry_end > start and entry_va < end) {
                if (level > 0) {
                    if (e & PTE_V != 0) {
                        const child_pa = (e >> 10) << 12;
                        if (unmapRange(phys, child_pa, level - 1, entry_va, start, end)) {
                            phys.decRef(child_pa);
                            e_ptr.* = 0;
                        }
                    } else {
                        e_ptr.* = 0;
                    }
                } else {
                    if (e & PTE_V != 0) {
                        phys.decRef((e >> 10) << 12);
                    }
                    e_ptr.* = 0;
                }
            }
            if (e_ptr.* != 0) {
                all_empty = false;
            }
        }
        return all_empty;
    }

    fn populateWithProt(phys: *PhysAlloc, s: *u64, prot_bits: u64) bool {
        const frame = phys.allocFrame() orelse return false;
        s.* = ((frame >> 12) << 10) | prot_bits | PTE_V | PTE_U;
        return true;
    }

    fn resolveCow(phys: *PhysAlloc, va: u64, s: *u64) bool {
        const old_pa = (s.* >> 10) << 12;
        const page_va = va & ~@as(u64, PAGE - 1);
        if (phys.refcount(old_pa) == 1) {
            s.* = (s.* & ~PTE_COW) | PTE_W | PTE_R | PTE_A | PTE_D;
        } else {
            const new_pa = phys.allocFrame() orelse return false;
            @memcpy(phys.hostPtr(new_pa)[0..PAGE], phys.hostPtr(old_pa)[0..PAGE]);
            phys.decRef(old_pa);
            const flags = (s.* & 0x3FF & ~PTE_COW) | PTE_W | PTE_R | PTE_A | PTE_D;
            s.* = ((new_pa >> 12) << 10) | flags;
        }
        kw.kw_flush_tlb_range(phys.cpu, page_va, page_va + PAGE);
        return true;
    }

    pub fn isReservedFault(self: *const AddressSpace, phys: *PhysAlloc, va: u64, access: u32) bool {
        if (self.slot(phys, va, false)) |s| {
            if (s.* & PTE_V != 0) return false;
        }
        const vma = self.findVma(va) orelse return false;
        return vmaAllowsAccess(vma.prot, access);
    }

    pub fn mapFilePage(self: *AddressSpace, phys: *PhysAlloc, va: u64, data: []const u8) bool {
        const vma = self.findVma(va) orelse return false;
        const s = self.slot(phys, va, true) orelse return false;
        if ((s.* & PTE_V) != 0) return true;
        if (!populateWithProt(phys, s, protPte(vma.prot))) return false;
        const pa = (s.* >> 10) << 12;
        if (data.len > 0) {
            @memcpy(phys.hostPtr(pa)[0..@min(data.len, PAGE)], data[0..@min(data.len, PAGE)]);
        }
        s.* |= PTE_A;
        const page_va = va & ~@as(u64, PAGE - 1);
        kw.kw_flush_tlb_range(phys.cpu, page_va, page_va + PAGE);
        return true;
    }

    pub fn handleFault(self: *AddressSpace, phys: *PhysAlloc, va: u64, access: u32) bool {
        const existing = self.slot(phys, va, false);
        if (existing != null and (existing.?.* & PTE_V) != 0) {
            const s = existing.?;
            if (access == kw.KW_ACCESS_WRITE and (s.* & PTE_COW != 0)) {
                return resolveCow(phys, va, s);
            }
            const need: u64 = switch (access) {
                kw.KW_ACCESS_READ => PTE_R,
                kw.KW_ACCESS_WRITE => PTE_W,
                kw.KW_ACCESS_EXEC => PTE_X,
                else => return false,
            };
            if (s.* & need == 0) return false;
            s.* |= PTE_A | (if (access == kw.KW_ACCESS_WRITE) PTE_D else @as(u64, 0));
            const page_va = va & ~@as(u64, PAGE - 1);
            kw.kw_flush_tlb_range(phys.cpu, page_va, page_va + PAGE);
            return true;
        }

        const vma = self.findVma(va) orelse return false;
        if (!vmaAllowsAccess(vma.prot, access)) return false;
        const s = self.slot(phys, va, true) orelse return false;
        if (!populateWithProt(phys, s, protPte(vma.prot))) return false;
        const ad = PTE_A | (if (access == kw.KW_ACCESS_WRITE) PTE_D else @as(u64, 0));
        s.* |= ad;
        const page_va = va & ~@as(u64, PAGE - 1);
        kw.kw_flush_tlb_range(phys.cpu, page_va, page_va + PAGE);
        return true;
    }

    pub fn userPage(self: *AddressSpace, phys: *PhysAlloc, va: u64, write_access: bool) ?[]u8 {
        const existing = self.slot(phys, va, false);
        const s = if (existing != null and (existing.?.* & PTE_V) != 0)
            existing.?
        else blk: {
            const vma = self.findVma(va) orelse return null;
            const slot_ptr = self.slot(phys, va, true) orelse return null;
            if (!populateWithProt(phys, slot_ptr, protPte(vma.prot))) return null;
            break :blk slot_ptr;
        };
        if (write_access and (s.* & PTE_COW != 0)) {
            if (!resolveCow(phys, va, s)) return null;
        }
        s.* |= PTE_A | (if (write_access) PTE_D else @as(u64, 0));
        const pa = ((s.* >> 10) << 12) + (va & (PAGE - 1));
        const rem: usize = @intCast(PAGE - (va & (PAGE - 1)));
        return phys.hostPtr(pa)[0..rem];
    }

    pub fn copyFromUser(self: *AddressSpace, phys: *PhysAlloc, dst: []u8, src_va: u64) bool {
        var va = src_va;
        var off: usize = 0;
        while (off < dst.len) {
            const p = self.userPage(phys, va, false) orelse return false;
            const n = @min(p.len, dst.len - off);
            @memcpy(dst[off .. off + n], p[0..n]);
            off += n;
            va += n;
        }
        return true;
    }

    pub fn copyToUser(self: *AddressSpace, phys: *PhysAlloc, dst_va: u64, src: []const u8) bool {
        var va = dst_va;
        var off: usize = 0;
        while (off < src.len) {
            const p = self.userPage(phys, va, true) orelse return false;
            const n = @min(p.len, src.len - off);
            @memcpy(p[0..n], src[off .. off + n]);
            off += n;
            va += n;
        }
        return true;
    }

    pub fn readUserCStr(self: *AddressSpace, phys: *PhysAlloc, src_va: u64, buf: []u8) ?[]const u8 {
        var va = src_va;
        var off: usize = 0;
        while (off < buf.len) {
            const p = self.userPage(phys, va, false) orelse return null;
            for (p) |b| {
                if (b == 0) return buf[0..off];
                if (off >= buf.len) return null;
                buf[off] = b;
                off += 1;
            }
            va += p.len;
        }
        return null;
    }

    pub fn writeUserU64(self: *AddressSpace, phys: *PhysAlloc, va: u64, val: u64) bool {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, val, .little);
        return self.copyToUser(phys, va, &bytes);
    }

    pub fn writeUserU32(self: *AddressSpace, phys: *PhysAlloc, va: u64, val: u32) bool {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, val, .little);
        return self.copyToUser(phys, va, &bytes);
    }

    pub fn readUserU64(self: *AddressSpace, phys: *PhysAlloc, va: u64) ?u64 {
        var bytes: [8]u8 = undefined;
        if (!self.copyFromUser(phys, &bytes, va)) return null;
        return std.mem.readInt(u64, &bytes, .little);
    }

    pub fn readUserU32(self: *AddressSpace, phys: *PhysAlloc, va: u64) ?u32 {
        var bytes: [4]u8 = undefined;
        if (!self.copyFromUser(phys, &bytes, va)) return null;
        return std.mem.readInt(u32, &bytes, .little);
    }
};

// ---- Unit tests ----

test "frame reuse across 1000 create/destroy cycles" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 4 << 20);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    var cpu: kw.struct_kw_cpu = .{};
    const phys = try std.testing.allocator.create(PhysAlloc);
    defer std.testing.allocator.destroy(phys);
    phys.refcounts = std.mem.zeroes([MAX_FRAMES]u16);
    phys.initInPlace(mem, &cpu);

    for (0..1000) |_| {
        var vma_buf: [MAX_VMAS]Vma = undefined;
        var as = AddressSpace.init(phys, &vma_buf).?;
        try std.testing.expect(as.reserve(phys, 0x10_0000, 0x10_4000, 1 | 2));
        try std.testing.expect(as.writeUserU64(phys, 0x10_0000, 0xdeadbeef_cafebabe));
        try std.testing.expect(as.writeUserU64(phys, 0x10_3000, 0x12345678_9abcdef0));
        as.unmap(phys, 0x10_0000, 0x10_1000);
        as.destroy(phys);
        try std.testing.expectEqual(@as(usize, 0), phys.usedFrames());
    }
}

test "COW write isolation via handleFault and copyToUser, zero-copy promotion, and mprotect" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 4 << 20);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    var cpu: kw.struct_kw_cpu = .{};
    const phys = try std.testing.allocator.create(PhysAlloc);
    defer std.testing.allocator.destroy(phys);
    phys.refcounts = std.mem.zeroes([MAX_FRAMES]u16);
    phys.initInPlace(mem, &cpu);

    var p_vmas: [MAX_VMAS]Vma = undefined;
    var parent = AddressSpace.init(phys, &p_vmas).?;
    try std.testing.expect(parent.reserve(phys, 0x20_0000, 0x20_3000, 1 | 2));
    try std.testing.expect(parent.writeUserU64(phys, 0x20_0000, 111));
    try std.testing.expect(parent.writeUserU64(phys, 0x20_1000, 222));
    try std.testing.expect(parent.writeUserU64(phys, 0x20_2000, 333));

    var c_vmas: [MAX_VMAS]Vma = undefined;
    var child = parent.clone(phys, &c_vmas).?;

    // 1. Both pages are COW and share the same physical frame (refcount == 2)
    const p_s0 = parent.slot(phys, 0x20_0000, false).?;
    const c_s0 = child.slot(phys, 0x20_0000, false).?;
    try std.testing.expect((p_s0.* & PTE_COW) != 0 and (p_s0.* & PTE_W) == 0);
    try std.testing.expect((c_s0.* & PTE_COW) != 0 and (c_s0.* & PTE_W) == 0);
    try std.testing.expectEqual(@as(u16, 2), phys.refcount((p_s0.* >> 10) << 12));

    // 2. Child writes page 0 via handleFault -> isolated copy
    try std.testing.expect(child.handleFault(phys, 0x20_0000, kw.KW_ACCESS_WRITE));
    try std.testing.expect(child.writeUserU64(phys, 0x20_0000, 999));
    try std.testing.expectEqual(@as(?u64, 111), parent.readUserU64(phys, 0x20_0000));
    try std.testing.expectEqual(@as(?u64, 999), child.readUserU64(phys, 0x20_0000));

    // Parent's page 0 now has refcount == 1 -> handleFault promotes in place (zero-copy)
    const old_pa0 = (p_s0.* >> 10) << 12;
    try std.testing.expectEqual(@as(u16, 1), phys.refcount(old_pa0));
    try std.testing.expect(parent.handleFault(phys, 0x20_0000, kw.KW_ACCESS_WRITE));
    try std.testing.expectEqual(old_pa0, (p_s0.* >> 10) << 12);
    try std.testing.expect((p_s0.* & PTE_COW) == 0 and (p_s0.* & PTE_W) != 0);

    // 3. Kernel copyToUser into child page 1 resolves COW without corrupting parent
    try std.testing.expect(child.writeUserU64(phys, 0x20_1000, 888));
    try std.testing.expectEqual(@as(?u64, 222), parent.readUserU64(phys, 0x20_1000));
    try std.testing.expectEqual(@as(?u64, 888), child.readUserU64(phys, 0x20_1000));

    // 4. mprotect(RO) then mprotect(RW) on shared page 2 must preserve COW protection!
    child.protect(phys, 0x20_2000, 0x20_3000, 1); // PROT_READ
    const c_s2 = child.slot(phys, 0x20_2000, false).?;
    try std.testing.expect((c_s2.* & (PTE_W | PTE_COW)) == 0);
    child.protect(phys, 0x20_2000, 0x20_3000, 1 | 2); // PROT_READ | PROT_WRITE
    try std.testing.expect((c_s2.* & PTE_W) == 0 and (c_s2.* & PTE_COW) != 0);
    try std.testing.expect(child.handleFault(phys, 0x20_2000, kw.KW_ACCESS_WRITE));
    try std.testing.expect(child.writeUserU64(phys, 0x20_2000, 777));
    try std.testing.expectEqual(@as(?u64, 333), parent.readUserU64(phys, 0x20_2000));

    child.destroy(phys);
    parent.destroy(phys);
    try std.testing.expectEqual(@as(usize, 0), phys.usedFrames());
}

test "lazy multi-GiB PROT_NONE reservation, page-table reclamation, and VA reuse" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 2 << 20);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    var cpu: kw.struct_kw_cpu = .{};
    const phys = try std.testing.allocator.create(PhysAlloc);
    defer std.testing.allocator.destroy(phys);
    phys.refcounts = std.mem.zeroes([MAX_FRAMES]u16);
    phys.initInPlace(mem, &cpu);

    var vma_buf: [MAX_VMAS]Vma = undefined;
    var as = AddressSpace.init(phys, &vma_buf).?;
    defer as.destroy(phys);

    // Reserve a 4 GiB PROT_NONE cage: only the root pgd (1 frame) should be allocated!
    const cage_start: u64 = 0x10_0000_0000;
    const cage_end: u64 = cage_start + (@as(u64, 4) << 30);
    try std.testing.expect(as.reserve(phys, cage_start, cage_end, 0));
    try std.testing.expectEqual(@as(usize, 1), phys.usedFrames());

    // Faulting on PROT_NONE must fail.
    try std.testing.expect(!as.handleFault(phys, cage_start, kw.KW_ACCESS_READ));
    try std.testing.expectEqual(@as(usize, 1), phys.usedFrames());

    // mprotect one page to RW, fault it in, then unmap -> all intermediate page-table frames reclaimed!
    as.protect(phys, cage_start + 0x1000, cage_start + 0x2000, 1 | 2);
    try std.testing.expect(as.handleFault(phys, cage_start + 0x1000, kw.KW_ACCESS_WRITE));
    try std.testing.expect(phys.usedFrames() > 1);
    as.unmap(phys, cage_start, cage_end);
    try std.testing.expectEqual(@as(usize, 1), phys.usedFrames());

    // VA reuse and hint honoring via findFreeVa
    const va1 = as.findFreeVa(0x1_0000, 0).?;
    try std.testing.expect(as.reserve(phys, va1, va1 + 0x1_0000, 1 | 2));
    const va2 = as.findFreeVa(0x1_0000, 0).?;
    try std.testing.expect(va2 != va1);
    try std.testing.expect(as.reserve(phys, va2, va2 + 0x1_0000, 1 | 2));
    as.unmap(phys, va1, va1 + 0x1_0000);
    const va_reused = as.findFreeVa(0x1_0000, 0).?;
    try std.testing.expectEqual(va1, va_reused);

    const hint_va: u64 = 0x20_0000_0000;
    try std.testing.expectEqual(hint_va, as.findFreeVa(0x4000, hint_va).?);
}

test "graceful OOM returns null/false without panicking" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 8 * PAGE);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    var cpu: kw.struct_kw_cpu = .{};
    const phys = try std.testing.allocator.create(PhysAlloc);
    defer std.testing.allocator.destroy(phys);
    phys.refcounts = std.mem.zeroes([MAX_FRAMES]u16);
    phys.initInPlace(mem, &cpu);

    var vma_buf: [MAX_VMAS]Vma = undefined;
    var as = AddressSpace.init(phys, &vma_buf).?;
    defer as.destroy(phys);
    try std.testing.expect(as.reserve(phys, 0x10_0000, 0x20_0000, 1 | 2));

    // Exhaust the 8-frame pool via faults; must return false cleanly instead of panicking.
    var va: u64 = 0x10_0000;
    var ok_count: usize = 0;
    while (va < 0x20_0000) : (va += PAGE) {
        if (!as.handleFault(phys, va, kw.KW_ACCESS_WRITE)) break;
        ok_count += 1;
    }
    try std.testing.expect(ok_count > 0 and ok_count < 8);
    var vma_buf2: [MAX_VMAS]Vma = undefined;
    try std.testing.expect(AddressSpace.init(phys, &vma_buf2) == null);
    try std.testing.expect(as.clone(phys, &vma_buf2) == null);
}
