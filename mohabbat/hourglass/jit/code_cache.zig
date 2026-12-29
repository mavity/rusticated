//! Strict W^X executable code cache (`JitCodeCache`) for the Dynamic Despatch Lowering JIT.
//! Allocates RW slabs via `PalAbiTable.alloc_mem(MEM_CODE_JIT_RW)`, transitions
//! between `MEM_CODE_JIT_RW` and `MEM_CODE_EXEC_RX` via `protect_mem`, and
//! calls `flush_icache` on every installed function. Zero RWX mappings.

const std = @import("std");
const pal_abi = @import("pal_abi");

pub const ExecBacking = struct {
    ctx: ?*anyopaque = null,
    alloc_rw_fn: *const fn (?*anyopaque, usize) ?[*]u8,
    protect_rw_fn: *const fn (?*anyopaque, [*]u8, usize) bool,
    protect_rx_fn: *const fn (?*anyopaque, [*]u8, usize) bool,
    flush_icache_fn: *const fn (?*anyopaque, [*]const u8, usize) void,
    free_fn: *const fn (?*anyopaque, [*]u8, usize) void,
};

const CodeSlab = struct {
    prev: ?*CodeSlab,
    base: [*]u8,
    capacity: usize,
    used: usize,
    is_exec: bool,
};

pub const JitCodeCache = struct {
    const SLAB_SIZE: usize = 256 * 1024;
    const PAGE_SIZE: usize = 4096;
    const ALIGN_BYTES: usize = 16;

    backing: ExecBacking,
    current_base: ?[*]u8 = null,
    current_cap: usize = 0,
    current_used: usize = 0,
    /// Page-aligned byte offset into `current_base` up to which pages have been
    /// transitioned from RW to RX. Pages `[0..rx_end_page)` are RX; pages
    /// `[rx_end_page..current_cap)` are still fresh RW.
    rx_end_page: usize = 0,
    installed_funcs: u32 = 0,
    installed_bytes: usize = 0,
    failed_allocs: u32 = 0,

    pub fn init(backing: ExecBacking) JitCodeCache {
        return .{ .backing = backing };
    }

    pub fn deinit(self: *JitCodeCache) void {
        if (self.current_base) |base| {
            self.backing.free_fn(self.backing.ctx, base, self.current_cap);
        }
        self.current_base = null;
        self.current_cap = 0;
        self.current_used = 0;
        self.rx_end_page = 0;
    }

    /// Installs compiled machine code bytes into strict RX memory and returns
    /// the executable entry address, or `null` if the PAL cannot provide W^X memory.
    /// Restricts W^X `protect_mem` transitions to only the touched 4 KiB page(s)
    /// rather than the entire 256 KiB slab.
    pub fn install(self: *JitCodeCache, code: []const u8) ?usize {
        if (code.len == 0) return null;

        const aligned_used = std.mem.alignForward(usize, self.current_used, ALIGN_BYTES);
        const need = std.math.add(usize, aligned_used, code.len) catch return null;

        if (self.current_base == null or need > self.current_cap) {
            const new_cap = std.mem.alignForward(usize, @max(SLAB_SIZE, code.len), PAGE_SIZE);
            const raw = self.backing.alloc_rw_fn(self.backing.ctx, new_cap) orelse {
                self.failed_allocs +|= 1;
                return null;
            };
            // Keep previous slab live and RX (functions inside it may still be called).
            self.current_base = raw;
            self.current_cap = new_cap;
            self.current_used = 0;
            self.rx_end_page = 0;
        }

        const base = self.current_base.?;
        const off = std.mem.alignForward(usize, self.current_used, ALIGN_BYTES);
        const page_start = std.mem.alignBackward(usize, off, PAGE_SIZE);
        const page_end = std.mem.alignForward(usize, off + code.len, PAGE_SIZE);
        const prot_len = page_end - page_start;

        if (page_start < self.rx_end_page) {
            const rw_end = @min(page_end, self.rx_end_page);
            if (!self.backing.protect_rw_fn(self.backing.ctx, base + page_start, rw_end - page_start)) {
                return null;
            }
        }

        const dst = base + off;
        @memcpy(dst[0..code.len], code);

        if (!self.backing.protect_rx_fn(self.backing.ctx, base + page_start, prot_len)) {
            return null;
        }
        if (page_end > self.rx_end_page) self.rx_end_page = page_end;
        self.backing.flush_icache_fn(self.backing.ctx, dst, code.len);

        self.current_used = off + code.len;
        self.installed_funcs += 1;
        self.installed_bytes += code.len;
        return @intFromPtr(dst);
    }
};
