const builtin = @import("builtin");
const std = @import("std");

const PAGE_SIZE: usize = 4096;

extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
extern "c" fn munmap(addr: ?*anyopaque, len: usize) c_int;

fn pageAlign(n: usize) usize {
    return (n + PAGE_SIZE - 1) & ~(PAGE_SIZE - 1);
}

fn osMmap(len: usize, prot_rw: bool) ?[*]u8 {
    if (builtin.os.tag == .linux) {
        const prot: std.os.linux.PROT = .{ .READ = true, .WRITE = prot_rw };
        const res = std.os.linux.mmap(null, len, prot, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        const signed: isize = @bitCast(res);
        if (signed < 0) return null;
        return @ptrFromInt(res);
    } else if (builtin.os.tag == .macos) {
        const prot: c_int = if (prot_rw) 0x3 else 0x1;
        const ptr = mmap(null, len, prot, 0x1002, -1, 0);
        if (ptr == null or @intFromPtr(ptr) == std.math.maxInt(usize)) return null;
        return @ptrCast(ptr.?);
    } else {
        @compileError("Unsupported OS in brot/unix allocator");
    }
}

fn osMunmap(ptr: [*]u8, len: usize) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.munmap(ptr, len);
    } else if (builtin.os.tag == .macos) {
        _ = munmap(ptr, len);
    }
}

const HEADER_SIZE: usize = 16;

pub fn allocBytes(len: usize) ?[]u8 {
    if (len == 0) return &.{};
    const total = pageAlign(len + HEADER_SIZE);
    const base = osMmap(total, true) orelse return null;
    const hdr: *usize = @ptrCast(@alignCast(base));
    hdr.* = total;
    return (base + HEADER_SIZE)[0..len];
}

pub fn allocSlice(comptime T: type, count: usize) ?[]T {
    const bytes = allocBytes(count * @sizeOf(T)) orelse return null;
    const ptr: [*]T = @ptrCast(@alignCast(bytes.ptr));
    return ptr[0..count];
}

pub fn reallocBytes(memory: []u8, new_len: usize) ?[]u8 {
    if (memory.len == 0) return allocBytes(new_len);
    const base = memory.ptr - HEADER_SIZE;
    const hdr: *usize = @ptrCast(@alignCast(base));
    if (new_len + HEADER_SIZE <= hdr.*) {
        return memory.ptr[0..new_len];
    }
    const new_slice = allocBytes(new_len) orelse return null;
    const copy_len = @min(memory.len, new_len);
    @memcpy(new_slice[0..copy_len], memory[0..copy_len]);
    freeBytes(memory);
    return new_slice;
}

pub fn freeBytes(memory: []u8) void {
    if (memory.len == 0) return;
    const base = memory.ptr - HEADER_SIZE;
    const hdr: *usize = @ptrCast(@alignCast(base));
    osMunmap(base, hdr.*);
}

pub const OsAlloc = struct {
    pub fn alloc(_: @This(), len: usize) ?[]u8 {
        return allocBytes(len);
    }
    pub fn realloc(_: @This(), buf: []u8, new_len: usize) ?[]u8 {
        return reallocBytes(buf, new_len);
    }
    pub fn free(_: @This(), buf: []u8) void {
        freeBytes(buf);
    }
};
