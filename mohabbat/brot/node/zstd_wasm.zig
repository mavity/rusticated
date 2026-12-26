const std = @import("std");
const base122 = @import("base122");
const decompress = @import("decompress");
const pool = @import("pool");

extern "env" fn js_eval(ptr: [*]const u8, len: usize) callconv(.c) void;

var g_pool_ptr: ?[*]const u8 = null;
var g_pool_len: usize = 0;
var empty_sentinel: [1]u8 = .{0};

const page_size: usize = 64 * 1024;

const WasmPageAlloc = struct {
    fn pagesFor(len: usize) ?usize {
        const aligned = std.math.add(usize, len, page_size - 1) catch return null;
        return aligned / page_size;
    }

    pub fn alloc(_: @This(), len: usize) ?[]u8 {
        if (len == 0) return &.{};
        const pages = pagesFor(len) orelse return null;
        const prev = @wasmMemoryGrow(0, pages);
        if (prev < 0) return null;
        const ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(prev)) * page_size);
        return ptr[0..len];
    }

    pub fn realloc(self: @This(), buf: []u8, new_len: usize) ?[]u8 {
        if (buf.len == 0) return self.alloc(new_len);
        if (new_len == 0) return &.{};
        const old_pages = pagesFor(buf.len) orelse return null;
        const old_cap = old_pages * page_size;
        if (new_len <= old_cap) {
            return buf.ptr[0..new_len];
        }
        const needed_pages = pagesFor(new_len) orelse return null;
        const end_addr = @intFromPtr(buf.ptr) + old_cap;
        const mem_end = @wasmMemorySize(0) * page_size;
        if (end_addr == mem_end) {
            const extra_pages = needed_pages - old_pages;
            const prev = @wasmMemoryGrow(0, extra_pages);
            if (prev < 0) return null;
            return buf.ptr[0..new_len];
        }
        const new_buf = self.alloc(new_len) orelse return null;
        @memcpy(new_buf[0..buf.len], buf);
        return new_buf;
    }

    pub fn free(_: @This(), _: []u8) void {}
};

export fn zstd_alloc(len: usize) callconv(.c) ?[*]u8 {
    if (len == 0) return &empty_sentinel;
    const buf = (WasmPageAlloc{}).alloc(len) orelse return null;
    return buf.ptr;
}

export fn brot_alloc(len: usize) callconv(.c) ?[*]u8 {
    return zstd_alloc(len);
}

export fn b122_decode_inplace(ptr: [*]u8, len: usize) callconv(.c) usize {
    return base122.decodeInPlace(ptr[0..len]) catch 0;
}

export fn zstd_decompress(in_ptr: [*]const u8, in_len: usize) callconv(.c) u64 {
    const out = decompress.decompressZstd(WasmPageAlloc{}, in_ptr[0..in_len]) catch return 0;
    return (@as(u64, out.len) << 32) | @as(u64, @intFromPtr(out.ptr));
}

export fn brot_decompress_zstd(in_ptr: [*]const u8, in_len: usize) callconv(.c) u64 {
    return zstd_decompress(in_ptr, in_len);
}

export fn brot_decompress_xz(in_ptr: [*]const u8, in_len: usize) callconv(.c) u64 {
    var in_reader = std.Io.Reader.fixed(in_ptr[0..in_len]);
    var dec = std.compress.xz.Decompress.init(&in_reader, std.heap.wasm_allocator, &.{}) catch return 0;
    defer dec.deinit();
    const out = dec.reader.allocRemaining(std.heap.wasm_allocator, .unlimited) catch return 0;
    return (@as(u64, out.len) << 32) | @as(u64, @intFromPtr(out.ptr));
}

export fn pool_ptr() callconv(.c) ?[*]const u8 {
    return g_pool_ptr;
}

export fn pool_len() callconv(.c) usize {
    return g_pool_len;
}

export fn browser_boot(in_ptr: [*]u8, in_len: usize) callconv(.c) u32 {
    const decoded_len = base122.decodeInPlace(in_ptr[0..in_len]) catch return 1;
    const raw_pool = decompress.decompressZstd(WasmPageAlloc{}, in_ptr[0..decoded_len]) catch |err| {
        return if (err == error.OutOfMemory) 4 else 2;
    };
    g_pool_ptr = raw_pool.ptr;
    g_pool_len = raw_pool.len;
    const boot_js = pool.findEntry(raw_pool, "browser-boot.js") orelse return 3;
    js_eval(boot_js.ptr, boot_js.len);
    return 0;
}
