const std = @import("std");

const HANDLE = ?*anyopaque;
const MEM_COMMIT_RESERVE: u32 = 0x1000 | 0x2000;
const PAGE_READWRITE: u32 = 0x04;
const PAGE_EXECUTE_READ: u32 = 0x20;
const PAGE_SIZE: usize = 4096;

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) usize;
extern "kernel32" fn GetProcAddress(hModule: usize, lpProcName: [*:0]const u8) callconv(.winapi) usize;
extern "kernel32" fn FreeLibrary(hModule: usize) callconv(.winapi) i32;
extern "kernel32" fn SetDllDirectoryW(lpPathName: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetProcessHeap() callconv(.winapi) HANDLE;
extern "kernel32" fn HeapAlloc(hHeap: HANDLE, dwFlags: u32, dwBytes: usize) callconv(.winapi) ?[*]u8;
extern "kernel32" fn HeapReAlloc(hHeap: HANDLE, dwFlags: u32, lpMem: ?*anyopaque, dwBytes: usize) callconv(.winapi) ?[*]u8;
extern "kernel32" fn HeapFree(hHeap: HANDLE, dwFlags: u32, lpMem: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?[*]u8;
extern "kernel32" fn VirtualProtect(lpAddress: ?*anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
extern "kernel32" fn FlushInstructionCache(hProcess: HANDLE, lpBaseAddress: ?*const anyopaque, dwSize: usize) callconv(.winapi) i32;
extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn ExitProcess(uExitCode: u32) callconv(.winapi) noreturn;

// Minimal Allocator backed by GetProcessHeap / HeapAlloc / HeapReAlloc / HeapFree.
fn heapAlloc(_: *anyopaque, len: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
    const heap = GetProcessHeap() orelse return null;
    const sz = if (len == 0) 1 else len;
    return HeapAlloc(heap, 0, sz);
}

fn heapResize(_: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    _ = buf;
    _ = new_len;
    return false;
}

fn heapRemap(_: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    const heap = GetProcessHeap() orelse return null;
    const sz = if (new_len == 0) 1 else new_len;
    return HeapReAlloc(heap, 0, buf.ptr, sz);
}

fn heapFree(_: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
    const heap = GetProcessHeap() orelse return;
    _ = HeapFree(heap, 0, buf.ptr);
}

const heap_vtable: std.mem.Allocator.VTable = .{
    .alloc = heapAlloc,
    .resize = heapResize,
    .remap = heapRemap,
    .free = heapFree,
};

var dummy_ctx: u8 = 0;

pub fn allocator() std.mem.Allocator {
    return .{
        .ptr = &dummy_ctx,
        .vtable = &heap_vtable,
    };
}

pub fn exitProcess(code: i32) noreturn {
    ExitProcess(@bitCast(code));
}

pub fn sleepBrief() void {
    Sleep(1);
}

pub fn currentThreadId() u64 {
    return GetCurrentThreadId();
}

pub fn allocExecutablePage(comptime initFn: anytype, ctx: anytype) ?usize {
    const ptr = VirtualAlloc(null, PAGE_SIZE, MEM_COMMIT_RESERVE, PAGE_READWRITE) orelse return null;
    initFn(ptr[0..PAGE_SIZE], ctx);
    var old_prot: u32 = 0;
    if (VirtualProtect(ptr, PAGE_SIZE, PAGE_EXECUTE_READ, &old_prot) == 0) return null;
    _ = FlushInstructionCache(GetCurrentProcess(), ptr, PAGE_SIZE);
    return @intFromPtr(ptr);
}

fn toWideZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, s);
}

fn normalizePath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var out = try alloc.alloc(u8, path.len);
    for (path, 0..) |b, i| {
        out[i] = if (b == '/') '\\' else b;
    }
    if (out.len >= 4 and out[0] == '\\' and std.ascii.isAlphabetic(out[1]) and out[2] == ':' and out[3] == '\\') {
        const trimmed = try alloc.dupe(u8, out[1..]);
        alloc.free(out);
        return trimmed;
    }
    return out;
}

pub fn open(alloc: std.mem.Allocator, path: []const u8, _: i32, err_buf: *[]u8) ?u64 {
    const normalized = normalizePath(alloc, path) catch {
        err_buf.* = alloc.dupe(u8, "out of memory") catch &.{};
        return null;
    };
    defer alloc.free(normalized);

    var dll_dir: []const u8 = "<unchanged>";
    if (std.mem.lastIndexOfScalar(u8, normalized, '\\')) |pos| {
        const parent = normalized[0..pos];
        const w_parent = toWideZ(alloc, parent) catch {
            err_buf.* = alloc.dupe(u8, "invalid parent path") catch &.{};
            return null;
        };
        defer alloc.free(w_parent);
        if (SetDllDirectoryW(w_parent.ptr) == 0) {
            const err = GetLastError();
            err_buf.* = std.fmt.allocPrint(alloc, "SetDllDirectoryW({s}) failed with error code {d}", .{ parent, err }) catch &.{};
            return null;
        }
        dll_dir = parent;
    }

    const w_path = toWideZ(alloc, normalized) catch {
        err_buf.* = alloc.dupe(u8, "invalid library path") catch &.{};
        return null;
    };
    defer alloc.free(w_path);

    const h = LoadLibraryW(w_path.ptr);
    if (h == 0) {
        const err = GetLastError();
        err_buf.* = std.fmt.allocPrint(alloc, "LoadLibraryW({s}) failed with error code {d} (DLL directory: {s})", .{ normalized, err, dll_dir }) catch &.{};
        return null;
    }
    return @intCast(h);
}

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn sym(alloc: std.mem.Allocator, handle: u64, name: []const u8, err_buf: *[]u8) ?u64 {
    const c_name = dupeZ(alloc, name) catch {
        err_buf.* = alloc.dupe(u8, "out of memory") catch &.{};
        return null;
    };
    defer alloc.free(c_name);

    const s = GetProcAddress(@truncate(handle), c_name.ptr);
    if (s == 0) {
        const err = GetLastError();
        err_buf.* = std.fmt.allocPrint(alloc, "GetProcAddress('{s}') failed with error code {d}", .{ name, err }) catch &.{};
        return null;
    }
    return @intCast(s);
}

pub fn close(alloc: std.mem.Allocator, handle: u64, err_buf: *[]u8) bool {
    if (FreeLibrary(@truncate(handle)) == 0) {
        const err = GetLastError();
        err_buf.* = std.fmt.allocPrint(alloc, "FreeLibrary failed with error code {d}", .{err}) catch &.{};
        return false;
    }
    return true;
}

pub fn remoteAlloc(alloc: std.mem.Allocator, size: u64, err_buf: *[]u8) ?u64 {
    const heap = GetProcessHeap() orelse {
        err_buf.* = alloc.dupe(u8, "GetProcessHeap failed") catch &.{};
        return null;
    };
    const sz: usize = @intCast(if (size == 0) 1 else size);
    const p = HeapAlloc(heap, 0, sz) orelse {
        err_buf.* = alloc.dupe(u8, "HeapAlloc failed") catch &.{};
        return null;
    };
    return @intFromPtr(p);
}

pub fn remoteFree(ptr: u64) bool {
    if (ptr == 0) return true;
    const heap = GetProcessHeap() orelse return true;
    _ = HeapFree(heap, 0, @ptrFromInt(@as(usize, @truncate(ptr))));
    return true;
}

pub fn readMem(alloc: std.mem.Allocator, ptr: u64, len: u32, err_buf: *[]u8) ?[]u8 {
    if (ptr < 4096) {
        err_buf.* = alloc.dupe(u8, "invalid memory address") catch &.{};
        return null;
    }
    const out = alloc.alloc(u8, len) catch {
        err_buf.* = alloc.dupe(u8, "out of memory") catch &.{};
        return null;
    };
    if (len > 0) {
        const src: [*]const u8 = @ptrFromInt(@as(usize, @truncate(ptr)));
        @memcpy(out, src[0..len]);
    }
    return out;
}

pub fn writeMem(alloc: std.mem.Allocator, ptr: u64, data: []const u8, err_buf: *[]u8) bool {
    if (ptr < 4096) {
        err_buf.* = alloc.dupe(u8, "invalid memory address") catch &.{};
        return false;
    }
    if (data.len > 0) {
        const dst: [*]u8 = @ptrFromInt(@as(usize, @truncate(ptr)));
        @memcpy(dst[0..data.len], data);
    }
    return true;
}
