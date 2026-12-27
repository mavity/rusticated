//! Strict W^X executable code cache (`JitCodeCache`) for the Hot Optimizing JIT.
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
    const ALIGN_BYTES: usize = 16;

    backing: ExecBacking,
    current_base: ?[*]u8 = null,
    current_cap: usize = 0,
    current_used: usize = 0,
    current_exec: bool = false,
    installed_funcs: u32 = 0,
    installed_bytes: usize = 0,
    failed_alloc: bool = false,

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
        self.current_exec = false;
    }

    /// Installs compiled machine code bytes into strict RX memory and returns
    /// the executable entry address, or `null` if the PAL cannot provide W^X memory.
    pub fn install(self: *JitCodeCache, code: []const u8) ?usize {
        if (code.len == 0 or self.failed_alloc) return null;

        const aligned_used = std.mem.alignForward(usize, self.current_used, ALIGN_BYTES);
        const need = std.math.add(usize, aligned_used, code.len) catch return null;

        if (self.current_base == null or need > self.current_cap) {
            const new_cap = std.mem.alignForward(usize, @max(SLAB_SIZE, code.len), 4096);
            const raw = self.backing.alloc_rw_fn(self.backing.ctx, new_cap) orelse {
                self.failed_alloc = true;
                return null;
            };
            // Keep previous slab live and RX (functions inside it may still be called).
            self.current_base = raw;
            self.current_cap = new_cap;
            self.current_used = 0;
            self.current_exec = false;
        }

        const base = self.current_base.?;
        const off = std.mem.alignForward(usize, self.current_used, ALIGN_BYTES);
        if (self.current_exec) {
            if (!self.backing.protect_rw_fn(self.backing.ctx, base, self.current_cap)) {
                return null;
            }
            self.current_exec = false;
        }

        const dst = base + off;
        @memcpy(dst[0..code.len], code);

        if (!self.backing.protect_rx_fn(self.backing.ctx, base, self.current_cap)) {
            return null;
        }
        self.current_exec = true;
        self.backing.flush_icache_fn(self.backing.ctx, dst, code.len);

        self.current_used = off + code.len;
        self.installed_funcs += 1;
        self.installed_bytes += code.len;
        return @intFromPtr(dst);
    }
};
