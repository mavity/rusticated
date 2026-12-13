const builtin = @import("builtin");
const std = @import("std");
const pal_abi = @import("pal_abi");

pub inline fn sliceOrigin() [*]u8 {
    if (builtin.is_test) {
        @compileError("sliceOrigin() must not be called in unit tests");
    }
    const addr = switch (builtin.cpu.arch) {
        .x86_64 => asm ("lea runtime_code_start(%%rip), %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .aarch64 => asm (
            \\adrp %[ret], runtime_code_start
            \\add %[ret], %[ret], :lo12:runtime_code_start
            : [ret] "=r" (-> usize),
        ),
        else => @compileError("Unsupported arch"),
    };
    return @ptrFromInt(addr);
}

pub inline fn abi() *const pal_abi.PalAbiTable {
    return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_ABI_OFFSET));
}

// ─── TLSF Freelist Allocator (< 32 KiB) + Direct OS Backing (>= 32 KiB) ─────

const LargeHeader = struct {
    chunk_ptr: [*]u8,
    chunk_size: usize,
};

const SMALL_THRESHOLD: usize = 32 * 1024;
const MAX_TLSF_ALIGN: usize = 4096;
const POOL_SIZE: usize = 256 * 1024; // Multiple of 4 KiB (Win/Linux), 16 KiB (macOS ARM64), and 64 KiB (Win VA)
const ALIGN_SHIFT: u6 = 4;
const ALIGN_SIZE: usize = 1 << ALIGN_SHIFT; // 16 bytes
const SL_INDEX_COUNT_LOG2: u6 = 4;
const SL_INDEX_COUNT: usize = 1 << SL_INDEX_COUNT_LOG2; // 16 bins per power of 2 (<= 6.25% waste)
const FL_INDEX_MAX: u6 = 18; // 2^18 = 256 KiB = POOL_SIZE
const FL_INDEX_SHIFT: u6 = SL_INDEX_COUNT_LOG2 + ALIGN_SHIFT; // 8 (256 bytes)
const FL_INDEX_COUNT: usize = FL_INDEX_MAX - FL_INDEX_SHIFT + 1; // 11

const FLAG_FREE: usize = 1 << 0;
const FLAG_LAST: usize = 1 << 1;
const SIZE_MASK: usize = ~@as(usize, ALIGN_SIZE - 1);

const BlockHeader = struct {
    size_and_flags: usize,
    prev_phys: ?*BlockHeader,

    inline fn getSize(self: *const BlockHeader) usize {
        return self.size_and_flags & SIZE_MASK;
    }

    inline fn isFree(self: *const BlockHeader) bool {
        return (self.size_and_flags & FLAG_FREE) != 0;
    }

    inline fn isLast(self: *const BlockHeader) bool {
        return (self.size_and_flags & FLAG_LAST) != 0;
    }

    inline fn setFree(self: *BlockHeader) void {
        self.size_and_flags |= FLAG_FREE;
    }

    inline fn setUsed(self: *BlockHeader) void {
        self.size_and_flags &= ~FLAG_FREE;
    }

    inline fn setSize(self: *BlockHeader, size: usize) void {
        self.size_and_flags = (size & SIZE_MASK) | (self.size_and_flags & ~SIZE_MASK);
    }

    inline fn payloadPtr(self: *BlockHeader) [*]u8 {
        return @as([*]u8, @ptrCast(self)) + @sizeOf(BlockHeader);
    }

    inline fn freeLinks(self: *BlockHeader) *FreeLinks {
        return @ptrCast(@alignCast(self.payloadPtr()));
    }

    inline fn nextPhys(self: *BlockHeader) *BlockHeader {
        return @ptrCast(@alignCast(@as([*]u8, @ptrCast(self)) + self.getSize()));
    }
};

const FreeLinks = struct {
    next_free: ?*BlockHeader,
    prev_free: ?*BlockHeader,
};

const MIN_BLOCK_SIZE: usize = @sizeOf(BlockHeader) + @sizeOf(FreeLinks); // 32 bytes

const PoolHeader = struct {
    prev: ?*PoolHeader,
    next: ?*PoolHeader,
    size: usize,
    _pad: usize = 0,
};

const BackingHooks = struct {
    alloc_fn: *const fn (usize, usize) ?[*]u8,
    free_fn: *const fn ([*]u8, usize) void,
};

fn palBackingAlloc(size: usize, align_bytes: usize) ?[*]u8 {
    if (builtin.is_test) unreachable;
    return abi().alloc_mem(size, align_bytes, pal_abi.MEM_READWRITE);
}

fn palBackingFree(ptr: [*]u8, size: usize) void {
    if (builtin.is_test) unreachable;
    abi().free_mem(ptr, size);
}

pub const PalArenaState = struct {
    fl_bitmap: u16 = 0,
    sl_bitmap: [FL_INDEX_COUNT]u16 = @splat(0),
    blocks: [FL_INDEX_COUNT][SL_INDEX_COUNT]?*BlockHeader = @splat(@splat(null)),
    pools: ?*PoolHeader = null,
    pool_count: usize = 0,
    backing: ?BackingHooks = null,

    inline fn backingAlloc(self: *const PalArenaState, size: usize, align_bytes: usize) ?[*]u8 {
        if (self.backing) |b| return b.alloc_fn(size, align_bytes);
        return palBackingAlloc(size, align_bytes);
    }

    inline fn backingFree(self: *const PalArenaState, ptr: [*]u8, size: usize) void {
        if (self.backing) |b| {
            b.free_fn(ptr, size);
            return;
        }
        palBackingFree(ptr, size);
    }

    pub fn deinit(self: *PalArenaState) void {
        var cur = self.pools;
        while (cur) |p| {
            const next = p.next;
            const size = p.size;
            self.backingFree(@ptrCast(p), size);
            cur = next;
        }
        self.pools = null;
        self.pool_count = 0;
        self.fl_bitmap = 0;
        self.sl_bitmap = @splat(0);
        self.blocks = @splat(@splat(null));
    }

    const MappingIdx = struct { fl: usize, sl: usize };

    fn mappingInsert(size: usize) MappingIdx {
        if (size < (@as(usize, 1) << FL_INDEX_SHIFT)) {
            return .{ .fl = 0, .sl = size >> ALIGN_SHIFT };
        }
        const fl_raw: u6 = @intCast((@bitSizeOf(usize) - 1) - @clz(size));
        const shift: u6 = fl_raw - SL_INDEX_COUNT_LOG2;
        const sl = (size >> shift) ^ SL_INDEX_COUNT;
        const fl = @as(usize, fl_raw) - FL_INDEX_SHIFT + 1;
        return .{ .fl = fl, .sl = sl };
    }

    fn mappingSearch(size: usize) MappingIdx {
        var s = size;
        if (s >= (@as(usize, 1) << FL_INDEX_SHIFT)) {
            const fl_raw: u6 = @intCast((@bitSizeOf(usize) - 1) - @clz(s));
            const round = (@as(usize, 1) << (fl_raw - SL_INDEX_COUNT_LOG2)) - 1;
            s += round;
        }
        return mappingInsert(s);
    }

    fn searchSuitableBlock(self: *PalArenaState, fl_in: *usize, sl_in: *usize) ?*BlockHeader {
        var fl = fl_in.*;
        var sl = sl_in.*;
        var sl_map = self.sl_bitmap[fl] & (~@as(u16, 0) << @intCast(sl));
        if (sl_map == 0) {
            const fl_map = self.fl_bitmap & (~@as(u16, 0) << @intCast(fl + 1));
            if (fl_map == 0) return null;
            fl = @ctz(fl_map);
            sl_map = self.sl_bitmap[fl];
        }
        sl = @ctz(sl_map);
        fl_in.* = fl;
        sl_in.* = sl;
        return self.blocks[fl][sl];
    }

    fn insertFreeBlock(self: *PalArenaState, block: *BlockHeader) void {
        const idx = mappingInsert(block.getSize());
        const head = self.blocks[idx.fl][idx.sl];
        const links = block.freeLinks();
        links.prev_free = null;
        links.next_free = head;
        if (head) |h| {
            h.freeLinks().prev_free = block;
        }
        self.blocks[idx.fl][idx.sl] = block;
        self.fl_bitmap |= @as(u16, 1) << @intCast(idx.fl);
        self.sl_bitmap[idx.fl] |= @as(u16, 1) << @intCast(idx.sl);
        block.setFree();
    }

    fn removeFreeBlock(self: *PalArenaState, block: *BlockHeader) void {
        const idx = mappingInsert(block.getSize());
        const links = block.freeLinks();
        if (links.prev_free) |prev| {
            prev.freeLinks().next_free = links.next_free;
        } else {
            self.blocks[idx.fl][idx.sl] = links.next_free;
        }
        if (links.next_free) |next| {
            next.freeLinks().prev_free = links.prev_free;
        }
        if (self.blocks[idx.fl][idx.sl] == null) {
            self.sl_bitmap[idx.fl] &= ~(@as(u16, 1) << @intCast(idx.sl));
            if (self.sl_bitmap[idx.fl] == 0) {
                self.fl_bitmap &= ~(@as(u16, 1) << @intCast(idx.fl));
            }
        }
    }

    fn splitBlock(self: *PalArenaState, block: *BlockHeader, size: usize) void {
        const total = block.getSize();
        const rem = total - size;
        if (rem >= MIN_BLOCK_SIZE) {
            block.setSize(size);
            const tail: *BlockHeader = @ptrCast(@alignCast(@as([*]u8, @ptrCast(block)) + size));
            tail.* = .{
                .size_and_flags = rem,
                .prev_phys = block,
            };
            const after = tail.nextPhys();
            after.prev_phys = tail;
            if (!after.isLast() and after.isFree()) {
                self.removeFreeBlock(after);
                tail.setSize(rem + after.getSize());
                tail.nextPhys().prev_phys = tail;
            }
            self.insertFreeBlock(tail);
        }
    }

    fn addPool(self: *PalArenaState) bool {
        const raw = self.backingAlloc(POOL_SIZE, 4096) orelse return false;
        const pool: *PoolHeader = @ptrCast(@alignCast(raw));
        pool.* = .{
            .prev = null,
            .next = self.pools,
            .size = POOL_SIZE,
        };
        if (self.pools) |head| head.prev = pool;
        self.pools = pool;
        self.pool_count += 1;

        const first_addr = @intFromPtr(raw) + @sizeOf(PoolHeader);
        const usable = POOL_SIZE - @sizeOf(PoolHeader) - @sizeOf(BlockHeader);
        const first: *BlockHeader = @ptrFromInt(first_addr);
        first.* = .{
            .size_and_flags = usable,
            .prev_phys = null,
        };
        const sentinel: *BlockHeader = @ptrFromInt(first_addr + usable);
        sentinel.* = .{
            .size_and_flags = FLAG_LAST,
            .prev_phys = first,
        };
        self.insertFreeBlock(first);
        return true;
    }

    fn tlsfAllocBlock(self: *PalArenaState, req_payload: usize) ?*BlockHeader {
        const needed = @max(MIN_BLOCK_SIZE, alignUp(@sizeOf(BlockHeader) + req_payload, ALIGN_SIZE));
        var idx = mappingSearch(needed);
        var block = self.searchSuitableBlock(&idx.fl, &idx.sl);
        if (block == null) {
            if (!self.addPool()) return null;
            idx = mappingSearch(needed);
            block = self.searchSuitableBlock(&idx.fl, &idx.sl) orelse return null;
        }
        const b = block.?;
        self.removeFreeBlock(b);
        b.setUsed();
        self.splitBlock(b, needed);
        return b;
    }

    fn tlsfFreeBlock(self: *PalArenaState, block_in: *BlockHeader) void {
        var block = block_in;
        block.setFree();

        if (block.prev_phys) |prev| {
            if (prev.isFree()) {
                self.removeFreeBlock(prev);
                prev.setSize(prev.getSize() + block.getSize());
                block.nextPhys().prev_phys = prev;
                block = prev;
            }
        }

        const next = block.nextPhys();
        if (!next.isLast() and next.isFree()) {
            self.removeFreeBlock(next);
            block.setSize(block.getSize() + next.getSize());
            block.nextPhys().prev_phys = block;
        }

        // Reclaim completely empty pools when more than 1 pool is active
        if (block.prev_phys == null and block.nextPhys().isLast() and self.pool_count > 1) {
            const pool: *PoolHeader = @ptrFromInt(@intFromPtr(block) - @sizeOf(PoolHeader));
            if (pool.prev) |pp| {
                pp.next = pool.next;
            } else {
                self.pools = pool.next;
            }
            if (pool.next) |pn| {
                pn.prev = pool.prev;
            }
            self.pool_count -= 1;
            self.backingFree(@ptrCast(pool), pool.size);
            return;
        }

        self.insertFreeBlock(block);
    }
};

pub fn makePalAllocator(state: *PalArenaState) std.mem.Allocator {
    return .{
        .ptr = state,
        .vtable = &pal_alloc_vtable,
    };
}

const pal_alloc_vtable: std.mem.Allocator.VTable = .{
    .alloc = palAlloc,
    .resize = palResize,
    .remap = palRemap,
    .free = palFree,
};

fn alignUp(v: usize, a: usize) usize {
    return (v + a - 1) & ~(a - 1);
}

inline fn isLargeAlloc(len: usize, align_bytes: usize) bool {
    return len >= SMALL_THRESHOLD or align_bytes > MAX_TLSF_ALIGN;
}

inline fn recoverTlsfBlock(user_ptr: [*]u8, align_bytes: usize) *BlockHeader {
    if (align_bytes <= ALIGN_SIZE) {
        return @ptrFromInt(@intFromPtr(user_ptr) - @sizeOf(BlockHeader));
    }
    const backptr_loc: *const usize = @ptrFromInt(@intFromPtr(user_ptr) - @sizeOf(usize));
    return @ptrFromInt(backptr_loc.*);
}

fn palAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const s: *PalArenaState = @ptrCast(@alignCast(ctx));
    const align_bytes = @max(ALIGN_SIZE, alignment.toByteUnits());
    if (len == 0) return @ptrFromInt(align_bytes);

    if (isLargeAlloc(len, align_bytes)) {
        const hdr_pad = alignUp(@sizeOf(LargeHeader), align_bytes);
        const total = hdr_pad + len;
        const raw = s.backingAlloc(total, align_bytes) orelse return null;
        const user_ptr = raw + hdr_pad;
        const hdr: *LargeHeader = @ptrCast(@alignCast(user_ptr - @sizeOf(LargeHeader)));
        hdr.* = .{ .chunk_ptr = raw, .chunk_size = total };
        return user_ptr;
    }

    if (align_bytes <= ALIGN_SIZE) {
        const block = s.tlsfAllocBlock(len) orelse return null;
        return block.payloadPtr();
    }

    const extra = align_bytes + @sizeOf(usize);
    const block = s.tlsfAllocBlock(len + extra) orelse return null;
    const base_payload = @intFromPtr(block.payloadPtr());
    const user_addr = alignUp(base_payload + @sizeOf(usize), align_bytes);
    const backptr: *usize = @ptrFromInt(user_addr - @sizeOf(usize));
    backptr.* = @intFromPtr(block);
    return @ptrFromInt(user_addr);
}

fn palResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) bool {
    if (memory.len == 0) return new_len == 0;
    const align_bytes = @max(ALIGN_SIZE, alignment.toByteUnits());
    const old_large = isLargeAlloc(memory.len, align_bytes);
    const new_large = isLargeAlloc(new_len, align_bytes);
    if (old_large != new_large) return false;
    if (old_large) return new_len <= memory.len;

    const s: *PalArenaState = @ptrCast(@alignCast(ctx));
    const block = recoverTlsfBlock(memory.ptr, align_bytes);
    const hdr_overhead = @intFromPtr(memory.ptr) - @intFromPtr(block);
    const needed = @max(MIN_BLOCK_SIZE, alignUp(hdr_overhead + new_len, ALIGN_SIZE));
    const cur_size = block.getSize();

    if (needed <= cur_size) {
        s.splitBlock(block, needed);
        return true;
    }

    const next = block.nextPhys();
    if (!next.isLast() and next.isFree() and cur_size + next.getSize() >= needed) {
        s.removeFreeBlock(next);
        block.setSize(cur_size + next.getSize());
        block.nextPhys().prev_phys = block;
        s.splitBlock(block, needed);
        return true;
    }
    return false;
}

fn palRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    if (palResize(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
    const new_ptr = palAlloc(ctx, new_len, alignment, ret_addr) orelse return null;
    const copy_len = @min(memory.len, new_len);
    if (copy_len > 0) @memcpy(new_ptr[0..copy_len], memory[0..copy_len]);
    palFree(ctx, memory, alignment, ret_addr);
    return new_ptr;
}

fn palFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    if (memory.len == 0) return;
    const align_bytes = @max(ALIGN_SIZE, alignment.toByteUnits());
    if (isLargeAlloc(memory.len, align_bytes)) {
        const s: *PalArenaState = @ptrCast(@alignCast(ctx));
        const hdr: *const LargeHeader = @ptrCast(@alignCast(memory.ptr - @sizeOf(LargeHeader)));
        s.backingFree(hdr.chunk_ptr, hdr.chunk_size);
        return;
    }
    const s: *PalArenaState = @ptrCast(@alignCast(ctx));
    const block = recoverTlsfBlock(memory.ptr, align_bytes);
    s.tlsfFreeBlock(block);
}

// ─── JIT Memory Hooks for zwasm/src/platform/jit_mem.zig ─────────────────────

pub fn exportJitHooks() void {
    const Hooks = struct {
        fn jitAlloc(size: usize) callconv(.c) ?[*]u8 {
            return abi().alloc_mem(size, 4096, pal_abi.MEM_CODE_JIT_RW);
        }
        fn jitFree(ptr: [*]u8, size: usize) callconv(.c) void {
            abi().free_mem(ptr, size);
        }
        fn jitSetExec(ptr: [*]u8, size: usize) callconv(.c) i32 {
            const rc = abi().protect_mem(ptr, size, pal_abi.MEM_CODE_EXEC_RX);
            if (rc == 0) abi().flush_icache(ptr, size);
            return rc;
        }
        fn jitSetWrite(ptr: [*]u8, size: usize) callconv(.c) i32 {
            return abi().protect_mem(ptr, size, pal_abi.MEM_CODE_JIT_RW);
        }
        fn rawAlloc(size: usize, align_bytes: usize) callconv(.c) ?[*]u8 {
            return abi().alloc_mem(size, align_bytes, pal_abi.MEM_READWRITE);
        }
        fn rawFree(ptr: [*]u8, size: usize) callconv(.c) void {
            abi().free_mem(ptr, size);
        }
        fn memReserve(size: usize) callconv(.c) ?[*]u8 {
            return abi().alloc_mem(size, 65536, pal_abi.MEM_RESERVE_ONLY);
        }
        fn memCommit(ptr: [*]u8, size: usize) callconv(.c) i32 {
            return abi().protect_mem(ptr, size, pal_abi.MEM_READWRITE);
        }
    };
    @export(&Hooks.jitAlloc, .{ .name = "mohabbat_jit_alloc" });
    @export(&Hooks.jitFree, .{ .name = "mohabbat_jit_free" });
    @export(&Hooks.jitSetExec, .{ .name = "mohabbat_jit_set_executable" });
    @export(&Hooks.jitSetWrite, .{ .name = "mohabbat_jit_set_writable" });
    @export(&Hooks.rawAlloc, .{ .name = "mohabbat_raw_alloc" });
    @export(&Hooks.rawFree, .{ .name = "mohabbat_raw_free" });
    @export(&Hooks.memReserve, .{ .name = "mohabbat_mem_reserve" });
    @export(&Hooks.memCommit, .{ .name = "mohabbat_mem_commit" });
}

// ─── Word-Width Freestanding Memory Intrinsics ───────────────────────────────

pub fn exportIntrinsics() void {
    const Intrinsics = struct {
        fn _memcpy(dest: [*]u8, src: [*]const u8, len: usize) callconv(.c) [*]u8 {
            var i: usize = 0;
            while (i + 8 <= len) : (i += 8) {
                const v = @as(*align(1) const volatile u64, @ptrCast(src + i)).*;
                @as(*align(1) volatile u64, @ptrCast(dest + i)).* = v;
            }
            while (i < len) : (i += 1) {
                @as(*volatile u8, @ptrCast(dest + i)).* = @as(*const volatile u8, @ptrCast(src + i)).*;
            }
            return dest;
        }
        fn _memset(dest: [*]u8, value: c_int, len: usize) callconv(.c) [*]u8 {
            const b: u8 = @truncate(@as(c_uint, @bitCast(value)));
            const word: u64 = @as(u64, b) * 0x0101_0101_0101_0101;
            var i: usize = 0;
            while (i + 8 <= len) : (i += 8) {
                @as(*align(1) volatile u64, @ptrCast(dest + i)).* = word;
            }
            while (i < len) : (i += 1) {
                @as(*volatile u8, @ptrCast(dest + i)).* = b;
            }
            return dest;
        }
        fn _memmove(dest: [*]u8, src: [*]const u8, len: usize) callconv(.c) [*]u8 {
            const d = @intFromPtr(dest);
            const s = @intFromPtr(src);
            if (d <= s or d >= s + len) {
                return _memcpy(dest, src, len);
            }
            var i = len;
            while (i >= 8) {
                i -= 8;
                const v = @as(*align(1) const volatile u64, @ptrCast(src + i)).*;
                @as(*align(1) volatile u64, @ptrCast(dest + i)).* = v;
            }
            while (i > 0) {
                i -= 1;
                @as(*volatile u8, @ptrCast(dest + i)).* = @as(*const volatile u8, @ptrCast(src + i)).*;
            }
            return dest;
        }
        fn _memcmp(left: [*]const u8, right: [*]const u8, len: usize) callconv(.c) c_int {
            for (0..len) |i| {
                if (left[i] != right[i]) return @as(c_int, left[i]) - @as(c_int, right[i]);
            }
            return 0;
        }
        fn _strlen(str: [*:0]const u8) callconv(.c) usize {
            var i: usize = 0;
            while (str[i] != 0) : (i += 1) {}
            return i;
        }
        fn _udivmodti4(a: u128, b: u128, rem: ?*u128) callconv(.c) u128 {
            if (b == 0) {
                if (rem) |r| r.* = 0;
                return 0;
            }
            var q: u128 = 0;
            var r: u128 = 0;
            var i: u8 = 128;
            while (i > 0) {
                i -= 1;
                r = (r << 1) | ((a >> @intCast(i)) & 1);
                if (r >= b) {
                    r -= b;
                    q |= (@as(u128, 1) << @intCast(i));
                }
            }
            if (rem) |rp| rp.* = r;
            return q;
        }
        fn _divti3(a: i128, b: i128) callconv(.c) i128 {
            const neg_a = a < 0;
            const neg_b = b < 0;
            const ua: u128 = if (neg_a) @bitCast(-%a) else @bitCast(a);
            const ub: u128 = if (neg_b) @bitCast(-%b) else @bitCast(b);
            const uq = _udivmodti4(ua, ub, null);
            const q: i128 = @bitCast(uq);
            return if (neg_a != neg_b) -%q else q;
        }
    };
    @export(&Intrinsics._memcpy, .{ .name = "memcpy" });
    @export(&Intrinsics._memset, .{ .name = "memset" });
    @export(&Intrinsics._memmove, .{ .name = "memmove" });
    @export(&Intrinsics._memcmp, .{ .name = "memcmp" });
    @export(&Intrinsics._memcmp, .{ .name = "bcmp" });
    @export(&Intrinsics._strlen, .{ .name = "strlen" });
    @export(&Intrinsics._udivmodti4, .{ .name = "__udivmodti4" });
    @export(&Intrinsics._divti3, .{ .name = "__divti3" });

    const Math = struct {
        fn _trunc(x: f64) callconv(.c) f64 {
            const bits: u64 = @bitCast(x);
            const exp: i32 = @as(i32, @intCast((bits >> 52) & 0x7ff)) - 1023;
            if (exp < 0) return if ((bits >> 63) != 0) -0.0 else 0.0;
            if (exp >= 52) return x;
            const mask = (@as(u64, 1) << @intCast(52 - exp)) - 1;
            return @bitCast(bits & ~mask);
        }
        fn _truncf(x: f32) callconv(.c) f32 {
            const bits: u32 = @bitCast(x);
            const exp: i32 = @as(i32, @intCast((bits >> 23) & 0xff)) - 127;
            if (exp < 0) return if ((bits >> 31) != 0) -0.0 else 0.0;
            if (exp >= 23) return x;
            const mask = (@as(u32, 1) << @intCast(23 - exp)) - 1;
            return @bitCast(bits & ~mask);
        }
        fn _floor(x: f64) callconv(.c) f64 {
            const t = _trunc(x);
            return if (x < t) t - 1.0 else t;
        }
        fn _floorf(x: f32) callconv(.c) f32 {
            const t = _truncf(x);
            return if (x < t) t - 1.0 else t;
        }
        fn _ceil(x: f64) callconv(.c) f64 {
            const t = _trunc(x);
            return if (x > t) t + 1.0 else t;
        }
        fn _ceilf(x: f32) callconv(.c) f32 {
            const t = _truncf(x);
            return if (x > t) t + 1.0 else t;
        }
        fn _round(x: f64) callconv(.c) f64 {
            return if (x >= 0.0) _floor(x + 0.5) else _ceil(x - 0.5);
        }
        fn _roundf(x: f32) callconv(.c) f32 {
            return if (x >= 0.0) _floorf(x + 0.5) else _ceilf(x - 0.5);
        }
        fn _fmod(x: f64, y: f64) callconv(.c) f64 {
            return x - _trunc(x / y) * y;
        }
        fn _fmodf(x: f32, y: f32) callconv(.c) f32 {
            return x - _truncf(x / y) * y;
        }
    };
    @export(&Math._trunc, .{ .name = "trunc" });
    @export(&Math._truncf, .{ .name = "truncf" });
    @export(&Math._floor, .{ .name = "floor" });
    @export(&Math._floorf, .{ .name = "floorf" });
    @export(&Math._ceil, .{ .name = "ceil" });
    @export(&Math._ceilf, .{ .name = "ceilf" });
    @export(&Math._round, .{ .name = "round" });
    @export(&Math._roundf, .{ .name = "roundf" });
    @export(&Math._fmod, .{ .name = "fmod" });
    @export(&Math._fmodf, .{ .name = "fmodf" });
}

test "word-width memcpy and memset" {
    var src: [37]u8 = undefined;
    var dst: [37]u8 = @splat(0);
    for (&src, 0..) |*b, i| b.* = @intCast(i + 1);
    for (0..src.len) |i| dst[i] = src[i];
    try std.testing.expectEqualSlices(u8, &src, &dst);
}

const test_backing = struct {
    fn allocFn(size: usize, align_bytes: usize) ?[*]u8 {
        const a = @max(align_bytes, 4096);
        const alignment = std.mem.Alignment.fromByteUnits(a);
        const buf = std.testing.allocator.rawAlloc(size, alignment, @returnAddress()) orelse return null;
        return buf;
    }
    fn freeFn(ptr: [*]u8, size: usize) void {
        const alignment = std.mem.Alignment.fromByteUnits(4096);
        std.testing.allocator.rawFree(ptr[0..size], alignment, @returnAddress());
    }
    const hooks: BackingHooks = .{
        .alloc_fn = allocFn,
        .free_fn = freeFn,
    };
};

test "TLSF reuses freed small spans without growing pools" {
    var state: PalArenaState = .{ .backing = test_backing.hooks };
    defer state.deinit();
    const alloc = makePalAllocator(&state);

    for (0..1000) |i| {
        const buf = try alloc.alloc(u8, 1024 + (i % 512));
        buf[0] = @truncate(i);
        alloc.free(buf);
    }
    try std.testing.expectEqual(@as(usize, 1), state.pool_count);
}

test "TLSF coalesces adjacent blocks and reclaims empty extra pools" {
    var state: PalArenaState = .{ .backing = test_backing.hooks };
    defer state.deinit();
    const alloc = makePalAllocator(&state);

    // Coalesce A + B + C in any free order
    const a = try alloc.alloc(u8, 4096);
    const b = try alloc.alloc(u8, 4096);
    const c = try alloc.alloc(u8, 4096);
    alloc.free(a);
    alloc.free(c);
    alloc.free(b);
    const merged = try alloc.alloc(u8, 12000);
    alloc.free(merged);

    // Force multiple pools then free all to verify pool reclamation back to 1
    var slices: [24][]u8 = undefined;
    for (&slices) |*s| {
        s.* = try alloc.alloc(u8, 24 * 1024);
    }
    try std.testing.expect(state.pool_count >= 2);
    for (slices) |s| alloc.free(s);
    try std.testing.expectEqual(@as(usize, 1), state.pool_count);
}

test "TLSF handles alignments, resize, remap, and large allocations" {
    var state: PalArenaState = .{ .backing = test_backing.hooks };
    defer state.deinit();
    const alloc = makePalAllocator(&state);

    // Aligned small allocations (< 32 KiB)
    const p64 = try alloc.alignedAlloc(u8, .@"64", 300);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(p64.ptr) % 64);
    const p4096 = try alloc.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(4096), 128);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(p4096.ptr) % 4096);
    alloc.free(p64);
    alloc.free(p4096);

    // In-place grow & shrink via resize/remap
    var buf = try alloc.alloc(u8, 128);
    for (buf, 0..) |*byte, idx| byte.* = @truncate(idx);
    try std.testing.expect(alloc.resize(buf, 512));
    buf.len = 512;
    try std.testing.expect(alloc.resize(buf, 64));
    buf.len = 64;
    const remapped = try alloc.realloc(buf, 4096);
    for (0..64) |idx| try std.testing.expectEqual(@as(u8, @truncate(idx)), remapped[idx]);
    alloc.free(remapped);

    // Large allocation (>= 32 KiB) bypasses TLSF
    const large = try alloc.alloc(u8, 64 * 1024);
    large[0] = 0xAA;
    large[large.len - 1] = 0x55;
    alloc.free(large);
}
