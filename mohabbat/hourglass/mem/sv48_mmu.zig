//! 4-level Sv48 virtual memory manager (`Sv48Mmu`), physical frame allocator
//! with refcounted Copy-on-Write (`PTE_COW`), demand-zero (`PTE_RESV`), and
//! direct integration with `SoftTlb` (32-byte QEMU-style entries).
//! Zero relocations; backed by concrete `*PalArena` (zero `std` vtables).

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const soft_tlb = @import("soft_tlb.zig");

pub const PAGE: u64 = 4096;
pub const PAGE_MASK: u64 = ~(PAGE - 1);
pub const PA_BASE: u64 = 0x8000_0000;

pub const PTE_V: u64 = 1 << 0;
pub const PTE_R: u64 = 1 << 1;
pub const PTE_W: u64 = 1 << 2;
pub const PTE_X: u64 = 1 << 3;
pub const PTE_U: u64 = 1 << 4;
pub const PTE_A: u64 = 1 << 6;
pub const PTE_D: u64 = 1 << 7;
pub const PTE_RESV: u64 = 1 << 8; // demand-zero on first fault
pub const PTE_COW: u64 = 1 << 9; // copy-on-write on write fault
pub const PROT_BITS: u64 = PTE_R | PTE_W | PTE_X;

pub const STACK_TOP: u64 = 0x0000_003F_FFFF_0000;
pub const STACK_SIZE: u64 = 8 << 20;
pub const MMAP_BASE: u64 = 0x0000_003F_0000_0000;
pub const MMAP_MIN_ADDR: u64 = 0x0000_0000_1000_0000;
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

/// Lazily-grown multi-slab physical frame allocator with intrusive free list
/// and u16 refcounts. Starts small (1 slab) and grows on demand up to
/// `MAX_SLABS * SLAB_SIZE` (512 MiB) with zero copying so guest `pa`s never move.
pub const PhysAlloc = struct {
    pub const SLAB_SHIFT: u6 = 22; // 4 MiB per slab
    pub const SLAB_SIZE: usize = 1 << SLAB_SHIFT;
    pub const SLAB_MASK: u64 = SLAB_SIZE - 1;
    pub const FRAMES_PER_SLAB: usize = SLAB_SIZE / @as(usize, PAGE);
    pub const MAX_SLABS: usize = 128; // 512 MiB addressable guest RAM

    const Slab = struct {
        mem: ?[*]align(4096) u8 = null,
        refcounts: ?[*]u16 = null,
        used_bytes: usize = 0,
    };

    backing: arena_mod.BackingVtable,
    slabs: [MAX_SLABS]Slab = @splat(.{}),
    slab_count: usize = 0,
    free_head: u64 = 0,
    free_count: usize = 0,

    pub fn init(backing: arena_mod.BackingVtable, initial_bytes: usize) ?PhysAlloc {
        var pa: PhysAlloc = .{ .backing = backing };
        const initial_slabs = @min(MAX_SLABS, @max(@as(usize, 1), (initial_bytes + SLAB_SIZE - 1) / SLAB_SIZE));
        // Reserve lazily: allocate just the first slab up front (or initial_slabs if small).
        _ = initial_slabs;
        if (!pa.growSlab()) return null;
        return pa;
    }

    fn growSlab(self: *PhysAlloc) bool {
        if (self.slab_count >= MAX_SLABS) return false;
        const raw_mem = self.backing.alloc_fn(self.backing.ctx, SLAB_SIZE, 4096) orelse return false;
        const rc_bytes = std.mem.alignForward(usize, FRAMES_PER_SLAB * @sizeOf(u16), 4096);
        const raw_rc = self.backing.alloc_fn(self.backing.ctx, rc_bytes, 4096) orelse {
            self.backing.free_fn(self.backing.ctx, raw_mem, SLAB_SIZE);
            return false;
        };
        @memset(raw_mem[0..SLAB_SIZE], 0);
        @memset(raw_rc[0..rc_bytes], 0);
        self.slabs[self.slab_count] = .{
            .mem = @as([*]align(4096) u8, @alignCast(raw_mem)),
            .refcounts = @ptrCast(@alignCast(raw_rc)),
            .used_bytes = 0,
        };
        self.slab_count += 1;
        return true;
    }

    pub fn deinit(self: *PhysAlloc) void {
        const rc_bytes = std.mem.alignForward(usize, FRAMES_PER_SLAB * @sizeOf(u16), 4096);
        for (0..self.slab_count) |i| {
            if (self.slabs[i].refcounts) |rc| {
                self.backing.free_fn(self.backing.ctx, @ptrCast(rc), rc_bytes);
            }
            if (self.slabs[i].mem) |m| {
                self.backing.free_fn(self.backing.ctx, m, SLAB_SIZE);
            }
            self.slabs[i] = .{};
        }
        self.slab_count = 0;
        self.free_head = 0;
        self.free_count = 0;
    }

    pub inline fn totalBytes(self: *const PhysAlloc) u64 {
        return @as(u64, self.slab_count) * @as(u64, SLAB_SIZE);
    }

    pub inline fn freeBytes(self: *const PhysAlloc) u64 {
        var avail: u64 = @as(u64, self.free_count) * PAGE;
        for (0..self.slab_count) |i| {
            avail += @as(u64, SLAB_SIZE - self.slabs[i].used_bytes);
        }
        return avail;
    }

    pub inline fn slabOf(pa: u64) usize {
        return @intCast((pa - PA_BASE) >> SLAB_SHIFT);
    }

    pub inline fn offsetInSlab(pa: u64) usize {
        return @intCast((pa - PA_BASE) & SLAB_MASK);
    }

    pub inline fn frameInSlab(pa: u64) usize {
        return @intCast(((pa - PA_BASE) & SLAB_MASK) >> 12);
    }

    pub inline fn hostPtr(self: *const PhysAlloc, pa: u64) [*]u8 {
        const s = self.slabs[slabOf(pa)].mem.?;
        return s + offsetInSlab(pa);
    }

    pub inline fn table(self: *const PhysAlloc, pa: u64) *[512]u64 {
        return @ptrCast(@alignCast(self.hostPtr(pa)));
    }

    pub inline fn refcount(self: *const PhysAlloc, pa: u64) u16 {
        return self.slabs[slabOf(pa)].refcounts.?[frameInSlab(pa)];
    }

    pub fn allocFrame(self: *PhysAlloc) ?u64 {
        if (self.free_head != 0) {
            const pa = self.free_head;
            const ptr = self.hostPtr(pa);
            self.free_head = std.mem.readInt(u64, ptr[0..8], .little);
            self.free_count -= 1;
            @memset(ptr[0..PAGE], 0);
            self.slabs[slabOf(pa)].refcounts.?[frameInSlab(pa)] = 1;
            return pa;
        }
        if (self.slab_count == 0 or self.slabs[self.slab_count - 1].used_bytes + PAGE > SLAB_SIZE) {
            if (!self.growSlab()) return null;
        }
        const sidx = self.slab_count - 1;
        const off = self.slabs[sidx].used_bytes;
        self.slabs[sidx].used_bytes = off + @as(usize, PAGE);
        const pa = PA_BASE + (@as(u64, sidx) << SLAB_SHIFT) + @as(u64, off);
        self.slabs[sidx].refcounts.?[off >> 12] = 1;
        return pa;
    }

    pub fn incRef(self: *PhysAlloc, pa: u64) void {
        const rc = &self.slabs[slabOf(pa)].refcounts.?[frameInSlab(pa)];
        if (rc.* < std.math.maxInt(u16)) {
            rc.* += 1;
        }
    }

    pub fn decRef(self: *PhysAlloc, pa: u64) void {
        const rc = &self.slabs[slabOf(pa)].refcounts.?[frameInSlab(pa)];
        if (rc.* == 0) return;
        rc.* -= 1;
        if (rc.* == 0) {
            const ptr = self.hostPtr(pa);
            std.mem.writeInt(u64, ptr[0..8], self.free_head, .little);
            self.free_head = pa;
            self.free_count += 1;
        }
    }
};

inline fn ptePa(pte: u64) u64 {
    return ((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12;
}

inline fn makePte(pa: u64, flags: u64) u64 {
    return ((pa >> 12) << 10) | flags;
}

inline fn vpn(va: u64, level: u2) usize {
    const shift: u6 = 12 + @as(u6, level) * 9;
    return @intCast((va >> shift) & 0x1FF);
}

/// Per-process 4-level Sv48 virtual address space bound to a `SoftTlb`.
pub const AddressSpace = struct {
    pgd: u64 = 0,
    brk_start: u64 = 0,
    brk: u64 = 0,
    mmap_top: u64 = MMAP_BASE,
    vmas: arena_mod.PalVec(Vma) = .{},

    pub fn init(phys: *PhysAlloc) ?AddressSpace {
        const pgd = phys.allocFrame() orelse return null;
        return .{ .pgd = pgd };
    }

    pub fn deinit(self: *AddressSpace, arena: *arena_mod.PalArena, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb) void {
        self.vmas.deinit(arena);
        if (self.pgd != 0) {
            destroyTable(phys, self.pgd, 3);
            phys.decRef(self.pgd);
            self.pgd = 0;
        }
        if (tlb) |t| t.flushAll();
    }

    fn destroyTable(phys: *PhysAlloc, tbl_pa: u64, level: u2) void {
        const entries = phys.table(tbl_pa);
        for (entries) |pte| {
            if ((pte & PTE_V) == 0) continue;
            if ((pte & PTE_RESV) != 0) continue;
            const child_pa = ptePa(pte);
            if (level > 0) {
                destroyTable(phys, child_pa, level - 1);
            }
            phys.decRef(child_pa);
        }
    }

    fn walkPte(self: *const AddressSpace, phys: *PhysAlloc, va: u64, create: bool) ?*u64 {
        if (self.pgd == 0) return null;
        var cur = self.pgd;
        var lvl: u2 = 3;
        while (lvl > 0) : (lvl -= 1) {
            const entries = phys.table(cur);
            const idx = vpn(va, lvl);
            var pte = entries[idx];
            if ((pte & PTE_V) == 0) {
                if (!create) return null;
                const child = phys.allocFrame() orelse return null;
                pte = makePte(child, PTE_V);
                entries[idx] = pte;
            }
            cur = ptePa(pte);
        }
        return &phys.table(cur)[vpn(va, 0)];
    }

    /// Maps a single 4 KiB page at `va` to `pa` with `prot` (`PTE_R|PTE_W|PTE_X`).
    pub fn mapPage(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, pa: u64, prot: u64) bool {
        const pte_ptr = self.walkPte(phys, va, true) orelse return false;
        const old = pte_ptr.*;
        if ((old & PTE_V) != 0 and (old & PTE_RESV) == 0) {
            phys.decRef(ptePa(old));
        }
        pte_ptr.* = makePte(pa, PTE_V | PTE_U | PTE_A | PTE_D | (prot & PROT_BITS));
        if (tlb) |t| t.invalidatePage(va);
        return true;
    }

    /// Reserves a demand-zero page (`PTE_RESV`) without allocating a physical frame yet.
    pub fn reservePage(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, prot: u64) bool {
        const pte_ptr = self.walkPte(phys, va, true) orelse return false;
        const old = pte_ptr.*;
        if ((old & PTE_V) != 0 and (old & PTE_RESV) == 0) {
            phys.decRef(ptePa(old));
        }
        pte_ptr.* = PTE_V | PTE_U | PTE_RESV | (prot & PROT_BITS);
        if (tlb) |t| t.invalidatePage(va);
        return true;
    }

    /// Maps a range `[va, va+len)` as demand-zero anonymous pages.
    pub fn mapAnonRange(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, len: u64, prot: u64) bool {
        var cur = va & PAGE_MASK;
        const end = std.mem.alignForward(u64, va + len, PAGE);
        while (cur < end) : (cur += PAGE) {
            if (!self.reservePage(phys, tlb, cur, prot)) return false;
        }
        return true;
    }

    /// Updates protection bits on mapped pages in `[va, va+len)` and invalidates SoftTlb.
    pub fn protectRange(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, len: u64, prot: u64) void {
        var cur = va & PAGE_MASK;
        const end = std.mem.alignForward(u64, va + len, PAGE);
        const mask = prot & PROT_BITS;
        while (cur < end) : (cur += PAGE) {
            if (self.walkPte(phys, cur, false)) |pte_ptr| {
                const pte = pte_ptr.*;
                if ((pte & PTE_V) == 0) continue;
                var new_pte = (pte & ~PROT_BITS) | mask;
                if ((mask & PTE_W) == 0) new_pte &= ~PTE_COW;
                pte_ptr.* = new_pte;
                if (tlb) |t| t.invalidatePage(cur);
            }
        }
    }

    /// Unmaps pages in `[va, va+len)`, decrementing physical frame refcounts and flushing SoftTlb.
    pub fn unmapRange(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, len: u64) void {
        var cur = va & PAGE_MASK;
        const end = std.mem.alignForward(u64, va + len, PAGE);
        while (cur < end) : (cur += PAGE) {
            if (self.walkPte(phys, cur, false)) |pte_ptr| {
                const pte = pte_ptr.*;
                if ((pte & PTE_V) == 0) continue;
                if ((pte & PTE_RESV) == 0) {
                    phys.decRef(ptePa(pte));
                }
                pte_ptr.* = 0;
                if (tlb) |t| t.invalidatePage(cur);
            }
        }
    }

    /// Resolves a Soft-TLB miss at `va` for `access`, performing demand-zero allocation
    /// or Copy-on-Write split as needed, and fills `tlb` on success.
    /// Returns the host address of `va` or `null` on page fault (`SIGSEGV`).
    pub fn resolveFault(
        self: *AddressSpace,
        phys: *PhysAlloc,
        tlb: ?*soft_tlb.SoftTlb,
        va: u64,
        access: soft_tlb.AccessKind,
    ) ?u64 {
        const pte_ptr = self.walkPte(phys, va, false) orelse return null;
        var pte = pte_ptr.*;
        if ((pte & PTE_V) == 0) return null;

        // Permission check
        switch (access) {
            .read => if ((pte & PTE_R) == 0) return null,
            .exec => if ((pte & PTE_X) == 0) return null,
            .write => if ((pte & (PTE_W | PTE_COW)) == 0) return null,
        }

        // Demand-zero allocation
        if ((pte & PTE_RESV) != 0) {
            const pa = phys.allocFrame() orelse return null;
            pte = makePte(pa, (pte & ~PTE_RESV) | PTE_A | PTE_D);
            pte_ptr.* = pte;
        }

        // Copy-on-Write split on write fault
        if (access == .write and (pte & PTE_COW) != 0) {
            const old_pa = ptePa(pte);
            if (phys.refcount(old_pa) == 1) {
                pte = (pte & ~PTE_COW) | PTE_W | PTE_D;
                pte_ptr.* = pte;
            } else {
                const new_pa = phys.allocFrame() orelse return null;
                @memcpy(phys.hostPtr(new_pa)[0..PAGE], phys.hostPtr(old_pa)[0..PAGE]);
                phys.decRef(old_pa);
                pte = makePte(new_pa, ((pte & ~PTE_COW) | PTE_W | PTE_D) & 0x3FF);
                pte_ptr.* = pte;
            }
        }

        const pa = ptePa(pte);
        const host_page = @intFromPtr(phys.hostPtr(pa));
        if (tlb) |t| {
            t.fill(
                va,
                host_page,
                (pte & PTE_R) != 0,
                (pte & PTE_W) != 0 and (pte & PTE_COW) == 0,
                (pte & PTE_X) != 0,
            );
        }
        return host_page + (va & (PAGE - 1));
    }

    /// Forks this address space into `child` with Copy-on-Write on all writable pages.
    pub fn cloneCow(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb) ?AddressSpace {
        var child = AddressSpace.init(phys) orelse return null;
        child.brk_start = self.brk_start;
        child.brk = self.brk;
        child.mmap_top = self.mmap_top;
        if (!cloneTableCow(phys, self.pgd, child.pgd, 3)) {
            destroyTable(phys, child.pgd, 3);
            phys.decRef(child.pgd);
            return null;
        }
        if (tlb) |t| t.flushAll();
        return child;
    }

    fn cloneTableCow(phys: *PhysAlloc, src_pa: u64, dst_pa: u64, level: u2) bool {
        const src = phys.table(src_pa);
        const dst = phys.table(dst_pa);
        for (src, 0..) |*spte, idx| {
            const pte = spte.*;
            if ((pte & PTE_V) == 0) continue;
            if (level > 0) {
                const new_child = phys.allocFrame() orelse return false;
                dst[idx] = makePte(new_child, PTE_V);
                if (!cloneTableCow(phys, ptePa(pte), new_child, level - 1)) return false;
            } else if ((pte & PTE_RESV) != 0) {
                dst[idx] = pte;
            } else {
                const pa = ptePa(pte);
                phys.incRef(pa);
                if ((pte & PTE_W) != 0) {
                    const cow_pte = (pte & ~PTE_W) | PTE_COW;
                    spte.* = cow_pte;
                    dst[idx] = cow_pte;
                } else {
                    dst[idx] = pte;
                }
            }
        }
        return true;
    }

    /// Copies bytes from host slice `src` into guest virtual address `va` (allocating demand-zero/COW pages).
    pub fn copyIn(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, src: []const u8) errors.VmError {
        var rem = src;
        var cur_va = va;
        while (rem.len > 0) {
            const haddr = self.resolveFault(phys, tlb, cur_va, .write) orelse return .tlb_fault;
            const page_rem: usize = @intCast(PAGE - (cur_va & (PAGE - 1)));
            const chunk = @min(rem.len, page_rem);
            const dst_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
            @memcpy(dst_ptr[0..chunk], rem[0..chunk]);
            rem = rem[chunk..];
            cur_va += chunk;
        }
        return .none;
    }

    /// Copies bytes from guest virtual address `va` into host slice `dst`.
    pub fn copyOut(self: *AddressSpace, phys: *PhysAlloc, tlb: ?*soft_tlb.SoftTlb, va: u64, dst: []u8) errors.VmError {
        var rem = dst;
        var cur_va = va;
        while (rem.len > 0) {
            const haddr = self.resolveFault(phys, tlb, cur_va, .read) orelse return .tlb_fault;
            const page_rem: usize = @intCast(PAGE - (cur_va & (PAGE - 1)));
            const chunk = @min(rem.len, page_rem);
            const src_ptr: [*]const u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
            @memcpy(rem[0..chunk], src_ptr[0..chunk]);
            rem = rem[chunk..];
            cur_va += chunk;
        }
        return .none;
    }
};

test "Sv48Mmu handles demand-zero, SoftTlb fill, and Copy-on-Write fork isolation" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var phys = PhysAlloc.init(arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer phys.deinit();

    var tlb_buf: [64]soft_tlb.SoftTlbEntry = undefined;
    var tlb = soft_tlb.SoftTlb.init(&tlb_buf).?;

    var parent = AddressSpace.init(&phys).?;
    defer parent.deinit(&arena, &phys, &tlb);

    const va: u64 = 0x0000_0000_0040_1000;
    try std.testing.expect(parent.mapAnonRange(&phys, &tlb, va, PAGE, PTE_R | PTE_W));
    try std.testing.expectEqual(errors.VmError.none, parent.copyIn(&phys, &tlb, va, "parent-v1"));

    // Fast-path SoftTlb hit after demand-zero fill.
    try std.testing.expect(tlb.lookup(va, .read) != null);
    try std.testing.expect(tlb.lookup(va, .write) != null);

    // Fork with COW: child mutating `va` must not affect parent!
    var child = parent.cloneCow(&phys, &tlb).?;
    defer child.deinit(&arena, &phys, &tlb);

    var cbuf: [9]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, child.copyOut(&phys, &tlb, va, &cbuf));
    try std.testing.expectEqualStrings("parent-v1", &cbuf);

    try std.testing.expectEqual(errors.VmError.none, child.copyIn(&phys, &tlb, va, "child!-v2"));

    var pbuf: [9]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, parent.copyOut(&phys, &tlb, va, &pbuf));
    try std.testing.expectEqualStrings("parent-v1", &pbuf);
    try std.testing.expectEqual(errors.VmError.none, child.copyOut(&phys, &tlb, va, &cbuf));
    try std.testing.expectEqualStrings("child!-v2", &cbuf);
}

test "PhysAlloc grows lazily across multiple 4 MiB slabs without relocating existing frames" {
    var phys = PhysAlloc.init(arena_mod.TestBacking.vtable(), 4096).?;
    defer phys.deinit();

    try std.testing.expectEqual(@as(usize, 1), phys.slab_count);
    const first_pa = phys.allocFrame().?;
    const first_ptr = phys.hostPtr(first_pa);
    first_ptr[0] = 0xAB;
    first_ptr[4095] = 0xCD;

    // Allocate more than one full 4 MiB slab -> must automatically grow to slab 2.
    var last_pa: u64 = 0;
    for (0..PhysAlloc.FRAMES_PER_SLAB + 4) |_| {
        last_pa = phys.allocFrame().?;
    }
    try std.testing.expect(phys.slab_count >= 2);
    // Existing frame pointer and contents are completely stable!
    try std.testing.expectEqual(first_ptr, phys.hostPtr(first_pa));
    try std.testing.expectEqual(@as(u8, 0xAB), phys.hostPtr(first_pa)[0]);
    try std.testing.expectEqual(@as(u8, 0xCD), phys.hostPtr(first_pa)[4095]);
    try std.testing.expect(phys.freeBytes() > 0);
    try std.testing.expect(last_pa > first_pa);
}
