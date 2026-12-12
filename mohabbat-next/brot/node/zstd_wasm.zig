const std = @import("std");
const decompress = @import("decompress");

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

export fn zstd_decompress(in_ptr: [*]const u8, in_len: usize) callconv(.c) u64 {
    const out = decompress.decompressZstd(WasmAlloc{}, in_ptr[0..in_len]) catch return 0;
    return (@as(u64, out.len) << 32) | @as(u64, @intFromPtr(out.ptr));
}
