const std = @import("std");
const base122 = @import("base122");
const decompress = @import("decompress");
const pool = @import("pool");

extern "env" fn js_eval(ptr: [*]const u8, len: usize) callconv(.c) void;

var g_pool_ptr: ?[*]const u8 = null;
var g_pool_len: usize = 0;

const WasmAlloc = struct {
    pub fn alloc(_: @This(), len: usize) ?[]u8 {
        return std.heap.wasm_allocator.alloc(u8, len) catch null;
    }

    pub fn realloc(_: @This(), buf: []u8, new_len: usize) ?[]u8 {
        return std.heap.wasm_allocator.realloc(buf, new_len) catch null;
    }

    pub fn free(_: @This(), buf: []u8) void {
        std.heap.wasm_allocator.free(buf);
    }
};

export fn zstd_alloc(len: usize) callconv(.c) ?[*]u8 {
    const buf = std.heap.wasm_allocator.alloc(u8, len) catch return null;
    return buf.ptr;
}

export fn brot_alloc(len: usize) callconv(.c) ?[*]u8 {
    return zstd_alloc(len);
}

export fn b122_decode_inplace(ptr: [*]u8, len: usize) callconv(.c) usize {
    return base122.decodeInPlace(ptr[0..len]) catch 0;
}

export fn zstd_decompress(in_ptr: [*]const u8, in_len: usize) callconv(.c) u64 {
    const out = decompress.decompressZstd(WasmAlloc{}, in_ptr[0..in_len]) catch return 0;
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
    const raw_pool = decompress.decompressZstd(WasmAlloc{}, in_ptr[0..decoded_len]) catch return 2;
    g_pool_ptr = raw_pool.ptr;
    g_pool_len = raw_pool.len;
    const boot_js = pool.findEntry(raw_pool, "browser-boot.js") orelse return 3;
    js_eval(boot_js.ptr, boot_js.len);
    return 0;
}
