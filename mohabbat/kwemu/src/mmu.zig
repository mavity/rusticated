//! 4-level Sv48 page table manager and physical frame allocator for kwemu.

const std = @import("std");
const kw = @import("kw_h");

pub const PAGE: u64 = 4096;
pub const PA_BASE: u64 = 0x8000_0000;

pub const PTE_V: u64 = 1 << 0;
pub const PTE_R: u64 = 1 << 1;
pub const PTE_W: u64 = 1 << 2;
pub const PTE_X: u64 = 1 << 3;
pub const PTE_U: u64 = 1 << 4;
pub const PTE_A: u64 = 1 << 6;
pub const PTE_D: u64 = 1 << 7;
pub const PTE_RESV: u64 = 1 << 8; // software: reserved, demand-zero on fault
pub const PROT_BITS: u64 = PTE_R | PTE_W | PTE_X;

pub const STACK_TOP: u64 = 0x3f_ffff_0000;
pub const STACK_SIZE: u64 = 8 << 20;
pub const MMAP_BASE: u64 = 0x3f_0000_0000;
pub const SIGPAGE_VA: u64 = 0x3f_fffe_0000;

pub const Mmu = struct {
    mem: []align(4096) u8,
    next_frame: u64 = 0,
    root: u64 = 0,
    cpu: *kw.struct_kw_cpu,
    brk_start: u64 = 0,
    brk: u64 = 0,
    mmap_top: u64 = MMAP_BASE,

    pub fn init(mem: []align(4096) u8, cpu: *kw.struct_kw_cpu) Mmu {
        var m: Mmu = .{ .mem = mem, .cpu = cpu };
        cpu.phys_base = @as(u64, @intFromPtr(mem.ptr)) -% PA_BASE;
        m.root = m.allocFrame();
        kw.kw_set_pgd(cpu, m.root);
        return m;
    }

    pub fn reset(self: *Mmu) void {
        const used: usize = @intCast(self.next_frame);
        @memset(self.mem[0..used], 0);
        self.next_frame = 0;
        self.brk_start = 0;
        self.brk = 0;
        self.mmap_top = MMAP_BASE;
        self.root = self.allocFrame();
        kw.kw_set_pgd(self.cpu, self.root);
        kw.kw_flush_tlb_all(self.cpu);
    }

    pub fn allocFrame(self: *Mmu) u64 {
        if (self.next_frame + PAGE > self.mem.len) {
            const grow_bytes: usize = 32 << 20;
            const grow_pages = grow_bytes / 65536;
            const old = @wasmMemoryGrow(0, grow_pages);
            if (old < 0) {
                // Try smaller 1 MiB growth
                const small_pages = 16;
                if (@wasmMemoryGrow(0, small_pages) < 0) {
                    @panic("kwemu: out of physical memory");
                }
                self.mem = self.mem.ptr[0 .. self.mem.len + small_pages * 65536];
            } else {
                self.mem = self.mem.ptr[0 .. self.mem.len + grow_pages * 65536];
            }
        }
        const pa = PA_BASE + self.next_frame;
        self.next_frame += PAGE;
        return pa;
    }

    pub fn hostPtr(self: *Mmu, pa: u64) [*]u8 {
        return self.mem.ptr + @as(usize, @intCast(pa - PA_BASE));
    }

    fn table(self: *Mmu, pa: u64) *[512]u64 {
        return @ptrCast(@alignCast(self.hostPtr(pa)));
    }

    pub fn slot(self: *Mmu, va: u64, create: bool) ?*u64 {
        if (va >= (@as(u64, 1) << 48)) return null;
        var t = self.root;
        var level: u6 = 3;
        while (level > 0) : (level -= 1) {
            const e = &self.table(t)[@intCast((va >> (12 + 9 * level)) & 511)];
            if (e.* & PTE_V == 0) {
                if (!create) return null;
                e.* = ((self.allocFrame() >> 12) << 10) | PTE_V;
            }
            t = (e.* >> 10) << 12;
        }
        return &self.table(t)[@intCast((va >> 12) & 511)];
    }

    pub fn protPte(prot: u64) u64 {
        var p: u64 = 0;
        if (prot & 1 != 0) p |= PTE_R;
        if (prot & 2 != 0) p |= PTE_W | PTE_R; // W requires R in Sv48
        if (prot & 4 != 0) p |= PTE_X;
        return p;
    }

    pub fn reserve(self: *Mmu, start: u64, end: u64, prot: u64) void {
        var va = start;
        while (va < end) : (va += PAGE) {
            const s = self.slot(va, true) orelse break;
            if (s.* & PTE_V != 0) {
                s.* = (s.* & ~PROT_BITS) | protPte(prot);
            } else {
                s.* = PTE_RESV | protPte(prot);
            }
        }
        kw.kw_flush_tlb_range(self.cpu, start, end);
    }

    pub fn unmap(self: *Mmu, start: u64, end: u64) void {
        var va = start;
        while (va < end) : (va += PAGE) {
            if (self.slot(va, false)) |s| s.* = 0;
        }
        kw.kw_flush_tlb_range(self.cpu, start, end);
    }

    pub fn protect(self: *Mmu, start: u64, end: u64, prot: u64) void {
        var va = start;
        while (va < end) : (va += PAGE) {
            const s = self.slot(va, false) orelse continue;
            if (s.* & (PTE_V | PTE_RESV) != 0) {
                s.* = (s.* & ~PROT_BITS) | protPte(prot);
            }
        }
        kw.kw_flush_tlb_range(self.cpu, start, end);
    }

    fn populate(self: *Mmu, s: *u64) void {
        const frame = self.allocFrame();
        s.* = ((frame >> 12) << 10) | (s.* & PROT_BITS) | PTE_V | PTE_U;
    }

    pub fn handleFault(self: *Mmu, va: u64, access: u32) bool {
        const s = self.slot(va, false) orelse return false;
        const need: u64 = switch (access) {
            kw.KW_ACCESS_READ => PTE_R,
            kw.KW_ACCESS_WRITE => PTE_W,
            kw.KW_ACCESS_EXEC => PTE_X,
            else => return false,
        };
        if (s.* & (PTE_V | PTE_RESV) == 0) return false;
        if (s.* & need == 0) return false;
        if (s.* & PTE_V == 0) {
            self.populate(s);
        }
        const ad = PTE_A | (if (access == kw.KW_ACCESS_WRITE) PTE_D else @as(u64, 0));
        s.* |= ad;
        const page_va = va & ~@as(u64, PAGE - 1);
        kw.kw_flush_tlb_range(self.cpu, page_va, page_va + PAGE);
        return true;
    }

    pub fn userPage(self: *Mmu, va: u64, write_access: bool) ?[]u8 {
        const s = self.slot(va, false) orelse return null;
        if (s.* & (PTE_V | PTE_RESV) == 0) return null;
        if (s.* & PTE_V == 0) {
            self.populate(s);
        }
        s.* |= PTE_A | (if (write_access) PTE_D else @as(u64, 0));
        const pa = ((s.* >> 10) << 12) + (va & (PAGE - 1));
        const rem: usize = @intCast(PAGE - (va & (PAGE - 1)));
        return self.hostPtr(pa)[0..rem];
    }

    pub fn copyFromUser(self: *Mmu, dst: []u8, src_va: u64) bool {
        var va = src_va;
        var off: usize = 0;
        while (off < dst.len) {
            const p = self.userPage(va, false) orelse return false;
            const n = @min(p.len, dst.len - off);
            @memcpy(dst[off .. off + n], p[0..n]);
            off += n;
            va += n;
        }
        return true;
    }

    pub fn copyToUser(self: *Mmu, dst_va: u64, src: []const u8) bool {
        var va = dst_va;
        var off: usize = 0;
        while (off < src.len) {
            const p = self.userPage(va, true) orelse return false;
            const n = @min(p.len, src.len - off);
            @memcpy(p[0..n], src[off .. off + n]);
            off += n;
            va += n;
        }
        return true;
    }

    pub fn readUserCStr(self: *Mmu, src_va: u64, buf: []u8) ?[]const u8 {
        var va = src_va;
        var off: usize = 0;
        while (off < buf.len) {
            const p = self.userPage(va, false) orelse return null;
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

    pub fn writeUserU64(self: *Mmu, va: u64, val: u64) bool {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, val, .little);
        return self.copyToUser(va, &bytes);
    }

    pub fn writeUserU32(self: *Mmu, va: u64, val: u32) bool {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, val, .little);
        return self.copyToUser(va, &bytes);
    }

    pub fn readUserU64(self: *Mmu, va: u64) ?u64 {
        var bytes: [8]u8 = undefined;
        if (!self.copyFromUser(&bytes, va)) return null;
        return std.mem.readInt(u64, &bytes, .little);
    }

    pub fn readUserU32(self: *Mmu, va: u64) ?u32 {
        var bytes: [4]u8 = undefined;
        if (!self.copyFromUser(&bytes, va)) return null;
        return std.mem.readInt(u32, &bytes, .little);
    }
};
