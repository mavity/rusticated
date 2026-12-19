const std = @import("std");
const builtin = @import("builtin");

extern fn dlopen(path: [*:0]const u8, flags: i32) usize;
extern fn dlsym(handle: usize, symbol: [*:0]const u8) usize;
extern fn dlclose(handle: usize) i32;
extern fn dlerror() ?[*:0]const u8;
extern fn malloc(size: usize) ?[*]u8;
extern fn realloc(ptr: ?*anyopaque, size: usize) ?[*]u8;
extern fn free(ptr: ?*anyopaque) void;
extern fn usleep(usec: u32) i32;
extern fn _exit(code: i32) noreturn;

fn cAlloc(_: *anyopaque, len: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
    return malloc(if (len == 0) 1 else len);
}

fn cResize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}

fn cRemap(_: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    return realloc(buf.ptr, if (new_len == 0) 1 else new_len);
}

fn cFree(_: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
    free(buf.ptr);
}

const c_vtable: std.mem.Allocator.VTable = .{
    .alloc = cAlloc,
    .resize = cResize,
    .remap = cRemap,
    .free = cFree,
};

var dummy_ctx: u8 = 0;

pub fn allocator() std.mem.Allocator {
    return .{
        .ptr = &dummy_ctx,
        .vtable = &c_vtable,
    };
}

pub fn exitProcess(code: i32) noreturn {
    _exit(code);
}

pub fn sleepBrief() void {
    _ = usleep(500);
}

pub fn currentThreadId() u64 {
    if (builtin.os.tag == .linux) {
        return switch (builtin.cpu.arch) {
            .x86_64 => asm volatile ("syscall"
                : [ret] "={rax}" (-> u64),
                : [num] "{rax}" (@as(usize, 186)),
                : .{ .rcx = true, .r11 = true, .memory = true }),
            .aarch64 => asm volatile ("svc #0"
                : [ret] "={x0}" (-> u64),
                : [num] "{x8}" (@as(usize, 178)),
                : .{ .memory = true }),
            .arm => asm volatile ("svc #0"
                : [ret] "={r0}" (-> u32),
                : [num] "{r7}" (@as(usize, 224)),
                : .{ .memory = true }),
            else => @compileError("unsupported linux arch"),
        };
    } else if (builtin.os.tag == .macos) {
        var sp: usize = 0;
        return @as(u64, @intFromPtr(&sp)) & ~@as(u64, 0x3fff);
    } else {
        @compileError("unsupported os");
    }
}

pub fn allocExecutablePage(comptime initFn: anytype, ctx: anytype) ?usize {
    if (builtin.os.tag == .linux) {
        const PAGE_SIZE: usize = 4096;
        const ptr: usize = switch (builtin.cpu.arch) {
            .x86_64 => asm volatile ("syscall"
                : [ret] "={rax}" (-> usize),
                : [num] "{rax}" (@as(usize, 9)), // SYS_mmap
                  [a0] "{rdi}" (@as(usize, 0)),
                  [a1] "{rsi}" (PAGE_SIZE),
                  [a2] "{rdx}" (@as(usize, 3)), // PROT_READ | PROT_WRITE
                  [a3] "{r10}" (@as(usize, 0x22)), // MAP_PRIVATE | MAP_ANONYMOUS
                  [a4] "{r8}" (@as(usize, @bitCast(@as(isize, -1)))),
                  [a5] "{r9}" (@as(usize, 0)),
                : .{ .rcx = true, .r11 = true, .memory = true }),
            .aarch64 => asm volatile ("svc #0"
                : [ret] "={x0}" (-> usize),
                : [num] "{x8}" (@as(usize, 222)), // SYS_mmap
                  [a0] "{x0}" (@as(usize, 0)),
                  [a1] "{x1}" (PAGE_SIZE),
                  [a2] "{x2}" (@as(usize, 3)),
                  [a3] "{x3}" (@as(usize, 0x22)),
                  [a4] "{x4}" (@as(usize, @bitCast(@as(isize, -1)))),
                  [a5] "{x5}" (@as(usize, 0)),
                : .{ .memory = true }),
            .arm => asm volatile ("svc #0"
                : [ret] "={r0}" (-> usize),
                : [num] "{r7}" (@as(usize, 192)), // SYS_mmap2
                  [a0] "{r0}" (@as(usize, 0)),
                  [a1] "{r1}" (PAGE_SIZE),
                  [a2] "{r2}" (@as(usize, 3)),
                  [a3] "{r3}" (@as(usize, 0x22)),
                  [a4] "{r4}" (@as(usize, @bitCast(@as(isize, -1)))),
                  [a5] "{r5}" (@as(usize, 0)),
                : .{ .memory = true }),
            else => @compileError("unsupported linux arch"),
        };
        const signed: isize = @bitCast(ptr);
        if (ptr == 0 or (signed < 0 and signed >= -4096)) return null;

        const slice: []u8 = @as([*]u8, @ptrFromInt(ptr))[0..PAGE_SIZE];
        initFn(slice, ctx);

        const rc: isize = switch (builtin.cpu.arch) {
            .x86_64 => asm volatile ("syscall"
                : [ret] "={rax}" (-> isize),
                : [num] "{rax}" (@as(usize, 10)), // SYS_mprotect
                  [a0] "{rdi}" (ptr),
                  [a1] "{rsi}" (PAGE_SIZE),
                  [a2] "{rdx}" (@as(usize, 5)), // PROT_READ | PROT_EXEC
                : .{ .rcx = true, .r11 = true, .memory = true }),
            .aarch64 => asm volatile ("svc #0"
                : [ret] "={x0}" (-> isize),
                : [num] "{x8}" (@as(usize, 226)), // SYS_mprotect
                  [a0] "{x0}" (ptr),
                  [a1] "{x1}" (PAGE_SIZE),
                  [a2] "{x2}" (@as(usize, 5)),
                : .{ .memory = true }),
            .arm => asm volatile ("svc #0"
                : [ret] "={r0}" (-> isize),
                : [num] "{r7}" (@as(usize, 125)), // SYS_mprotect
                  [a0] "{r0}" (ptr),
                  [a1] "{r1}" (PAGE_SIZE),
                  [a2] "{r2}" (@as(usize, 5)),
                : .{ .memory = true }),
            else => @compileError("unsupported linux arch"),
        };
        if (rc < 0) return null;

        if (builtin.cpu.arch == .aarch64) {
            var addr: usize = ptr;
            const end = ptr + PAGE_SIZE;
            while (addr < end) : (addr += 64) {
                asm volatile ("dc cvau, %[a]" :: [a] "r" (addr) : .{ .memory = true });
            }
            asm volatile ("dsb ish" ::: .{ .memory = true });
            addr = ptr;
            while (addr < end) : (addr += 64) {
                asm volatile ("ic ivau, %[a]" :: [a] "r" (addr) : .{ .memory = true });
            }
            asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
        } else if (builtin.cpu.arch == .arm) {
            _ = asm volatile ("svc #0"
                : [ret] "={r0}" (-> usize),
                : [num] "{r7}" (@as(usize, 0x0f0002)), // __ARM_NR_cacheflush
                  [a0] "{r0}" (ptr),
                  [a1] "{r1}" (ptr + PAGE_SIZE),
                  [a2] "{r2}" (@as(usize, 0)),
                : .{ .memory = true });
        }
        return ptr;
    } else if (builtin.os.tag == .macos) {
        const c = struct {
            extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) ?[*]u8;
            extern "c" fn mprotect(addr: *anyopaque, len: usize, prot: i32) i32;
            extern "c" fn sys_icache_invalidate(start: *const anyopaque, len: usize) void;
        };
        const PAGE_SIZE: usize = 16384; // Apple Silicon uses 16 KB pages
        const ptr = c.mmap(null, PAGE_SIZE, 3, 0x1002, -1, 0) orelse return null;
        if (@intFromPtr(ptr) == std.math.maxInt(usize)) return null;
        initFn(ptr[0..PAGE_SIZE], ctx);
        if (c.mprotect(ptr, PAGE_SIZE, 5) != 0) return null;
        c.sys_icache_invalidate(ptr, PAGE_SIZE);
        return @intFromPtr(ptr);
    } else {
        @compileError("unsupported os");
    }
}

fn lastDlerror(alloc: std.mem.Allocator) []u8 {
    const p = dlerror() orelse return alloc.dupe(u8, "unknown dynamic linker error") catch &.{};
    return alloc.dupe(u8, std.mem.span(p)) catch &.{};
}

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn open(alloc: std.mem.Allocator, path: []const u8, flags_in: i32, err_buf: *[]u8) ?u64 {
    const flags: i32 = if (flags_in == 0) 2 else flags_in; // RTLD_NOW = 2
    const c_path = dupeZ(alloc, path) catch {
        err_buf.* = alloc.dupe(u8, "out of memory") catch &.{};
        return null;
    };
    defer alloc.free(c_path);

    _ = dlerror();
    const h = dlopen(c_path.ptr, flags);
    if (h == 0) {
        err_buf.* = lastDlerror(alloc);
        return null;
    }
    return @intCast(h);
}

pub fn sym(alloc: std.mem.Allocator, handle: u64, name: []const u8, err_buf: *[]u8) ?u64 {
    const c_name = dupeZ(alloc, name) catch {
        err_buf.* = alloc.dupe(u8, "out of memory") catch &.{};
        return null;
    };
    defer alloc.free(c_name);

    _ = dlerror();
    const s = dlsym(@truncate(handle), c_name.ptr);
    if (s == 0) {
        err_buf.* = lastDlerror(alloc);
        return null;
    }
    return @intCast(s);
}

pub fn close(alloc: std.mem.Allocator, handle: u64, err_buf: *[]u8) bool {
    _ = dlerror();
    if (dlclose(@truncate(handle)) != 0) {
        err_buf.* = lastDlerror(alloc);
        return false;
    }
    return true;
}

pub fn remoteAlloc(alloc: std.mem.Allocator, size: u64, err_buf: *[]u8) ?u64 {
    const sz: usize = @intCast(if (size == 0) 1 else size);
    const p = malloc(sz) orelse {
        err_buf.* = alloc.dupe(u8, "malloc failed") catch &.{};
        return null;
    };
    return @intFromPtr(p);
}

pub fn remoteFree(ptr: u64) bool {
    if (ptr != 0) {
        free(@ptrFromInt(@as(usize, @truncate(ptr))));
    }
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
