//! 32-byte Software TLB (`SoftTlbEntry`) for ARM64 and WASM virtual memory.
//! Completely invisible to the Managed Heap GC and independent of OS signals.

const std = @import("std");

pub const PAGE_BITS: u6 = 12;
pub const PAGE_SIZE: u64 = 1 << PAGE_BITS;
pub const PAGE_MASK: u64 = ~(PAGE_SIZE - 1);
pub const INVALID_TAG: u64 = ~@as(u64, 0);

pub const SoftTlbEntry = extern struct {
    addr_read: u64 = INVALID_TAG,
    addr_write: u64 = INVALID_TAG,
    addr_exec: u64 = INVALID_TAG,
    addend: u64 = 0, // Wrapping 64-bit addend: host_or_linear_addr = guest_va +% addend
};

comptime {
    if (@sizeOf(SoftTlbEntry) != 32) @compileError("SoftTlbEntry must be exactly 32 bytes");
}

pub const AccessKind = enum(u8) {
    read = 0,
    write = 1,
    exec = 2,
};

pub const SoftTlb = struct {
    entries: []SoftTlbEntry = &.{},
    index_mask: u64 = 0, // (entries.len - 1), entries.len must be a power of 2

    pub fn init(storage: []SoftTlbEntry) ?SoftTlb {
        if (storage.len == 0 or !std.math.isPowerOfTwo(storage.len)) return null;
        var tlb: SoftTlb = .{
            .entries = storage,
            .index_mask = @as(u64, storage.len - 1),
        };
        tlb.flushAll();
        return tlb;
    }

    pub fn flushAll(self: *SoftTlb) void {
        for (self.entries) |*e| {
            e.* = .{};
        }
    }

    pub inline fn indexFor(self: *const SoftTlb, guest_va: u64) usize {
        return @intCast((guest_va >> PAGE_BITS) & self.index_mask);
    }

    pub fn invalidatePage(self: *SoftTlb, guest_va: u64) void {
        const idx = self.indexFor(guest_va);
        const page = guest_va & PAGE_MASK;
        const e = &self.entries[idx];
        if (e.addr_read == page or e.addr_write == page or e.addr_exec == page) {
            e.* = .{};
        }
    }

    pub fn fill(
        self: *SoftTlb,
        guest_va: u64,
        host_page_addr: u64,
        readable: bool,
        writable: bool,
        executable: bool,
    ) void {
        const page = guest_va & PAGE_MASK;
        const idx = self.indexFor(guest_va);
        self.entries[idx] = .{
            .addr_read = if (readable) page else INVALID_TAG,
            .addr_write = if (writable) page else INVALID_TAG,
            .addr_exec = if (executable) page else INVALID_TAG,
            .addend = host_page_addr -% page,
        };
    }

    /// Fast-path lookup matching the 5-6 instruction JIT sequence.
    pub inline fn lookup(self: *const SoftTlb, guest_va: u64, access: AccessKind) ?u64 {
        const idx = self.indexFor(guest_va);
        const page = guest_va & PAGE_MASK;
        const e = &self.entries[idx];
        const tag = switch (access) {
            .read => e.addr_read,
            .write => e.addr_write,
            .exec => e.addr_exec,
        };
        if (tag != page) return null;
        return guest_va +% e.addend;
    }
};

test "SoftTlbEntry is 32 bytes and translates read/write/exec permissions accurately" {
    var storage: [64]SoftTlbEntry = undefined;
    var tlb = SoftTlb.init(&storage).?;

    const guest_va: u64 = 0x0000_003F_FFFF_1234;
    const host_page: u64 = 0x0000_7000_1000_0000;

    // Miss before fill.
    try std.testing.expect(tlb.lookup(guest_va, .read) == null);

    // Fill read-only (e.g. COW page).
    tlb.fill(guest_va, host_page, true, false, false);
    try std.testing.expectEqual(host_page + 0x234, tlb.lookup(guest_va, .read).?);
    try std.testing.expect(tlb.lookup(guest_va, .write) == null);
    try std.testing.expect(tlb.lookup(guest_va, .exec) == null);

    // Invalidate and verify miss.
    tlb.invalidatePage(guest_va);
    try std.testing.expect(tlb.lookup(guest_va, .read) == null);
}
