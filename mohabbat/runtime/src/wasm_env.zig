const std = @import("std");
const zwasm = @import("zwasm");
const pal_abi = @import("pal_abi");
const pal_bridge = @import("pal_bridge.zig");
const guest_memory = @import("guest_memory.zig");
const virtual_io = @import("virtual_io.zig");
const mount_args = @import("mount_args.zig");
const mount_fs = @import("mount_fs.zig");
const mount_user = @import("mount_user.zig");

var g_mounts: ?*mount_fs.MountTable = null;
var g_reload_requested: bool = false;

pub fn isReloadRequested() bool {
    return g_reload_requested;
}

pub fn clearReloadRequested() void {
    g_reload_requested = false;
}

pub fn setMounts(m: ?*mount_fs.MountTable) void {
    g_mounts = m;
}

fn guestBridge(ctx: *GuestContext) mount_user.GuestBridge {
    return .{
        .ptr = ctx,
        .mem_slice_fn = GuestContext.memSliceFn,
        .wake_fn = GuestContext.wakeFn,
    };
}

fn allocUserOpenHandle(caller_ptr: *anyopaque, server: *mount_user.UserMountServer, fid: u64, kind: u32) error{OutOfMemory}!u64 {
    const ctx: *GuestContext = @ptrCast(@alignCast(caller_ptr));
    if (kind == pal_abi.STAT_KIND_DIR) {
        const ud = mount_user.OpenUserDir.create(ctx.alloc, server, fid) catch return error.OutOfMemory;
        return ctx.handles.allocEntry(ctx.alloc, .{ .user_dir = ud }) catch {
            ud.releaseRef();
            return error.OutOfMemory;
        };
    }
    const uf = mount_user.OpenUserFile.create(ctx.alloc, server, fid) catch return error.OutOfMemory;
    return ctx.handles.allocEntry(ctx.alloc, .{ .user_file = uf }) catch {
        uf.releaseRef();
        return error.OutOfMemory;
    };
}

fn cancelUserMountOps(owner_ptr: *anyopaque, ov_off: i32) bool {
    const mt = g_mounts orelse return false;
    for (mt.mounts.items) |m| {
        if (m.user_server) |srv| {
            if (srv.cancelOp(owner_ptr, ov_off)) return true;
        }
    }
    return false;
}

fn findUserMountHit(ctx: *GuestContext, raw: []const u8) ?mount_fs.MountTable.UserMountHit {
    const mt = activeMountsForPath(raw) orelse return null;
    var cwd_scratch: [1024]u8 = undefined;
    const cur_cwd = effectiveCwd(ctx, &cwd_scratch);
    return mt.findUserMountForPath(ctx.alloc, raw, cur_cwd) catch null;
}

fn activeMountsForPath(raw: []const u8) ?*const mount_fs.MountTable {
    const mt = g_mounts orelse return null;
    if (mt.isEmpty()) return null;
    // Windows drive-qualified paths always target the host filesystem, not POSIX mounts.
    if (mount_args.isWindowsDrivePath(raw)) return null;
    return mt;
}

pub const EntryKind = enum(u8) {
    none = 0,
    run = 1,
    initialize = 2,
    start = 3,
};

pub const PendingLazyOpen = struct {
    alloc: std.mem.Allocator,
    ctx: *GuestContext,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    raw_path: []u8,
    flags: u32,
    tc_idx: u16,
    abandoned: bool = false,

    pub fn create(
        alloc: std.mem.Allocator,
        ctx: *GuestContext,
        guest_ov_off: i32,
        raw_path: []const u8,
        flags: u32,
        tc_idx: u16,
    ) !*PendingLazyOpen {
        const op = try alloc.create(PendingLazyOpen);
        errdefer alloc.destroy(op);
        const dup = try alloc.dupe(u8, raw_path);
        op.* = .{
            .alloc = alloc,
            .ctx = ctx,
            .owner = ctx.owner(),
            .guest_ov_off = guest_ov_off,
            .raw_path = dup,
            .flags = flags,
            .tc_idx = tc_idx,
        };
        return op;
    }

    pub fn destroy(self: *PendingLazyOpen) void {
        const a = self.alloc;
        a.free(self.raw_path);
        a.destroy(self);
    }

    pub fn completeAfterLoad(self: *PendingLazyOpen) void {
        if (self.abandoned) return;
        const ov = self.owner.overlappedAt(self.guest_ov_off, pal_abi.Overlapped) orelse return;
        if (!tryMountOpenNoLazy(self.ctx, ov, self.raw_path, self.flags)) {
            continueHostPathOpen(self.ctx, ov, self.guest_ov_off, self.raw_path, self.flags);
        }
        self.owner.wake();
    }
};

pub const RuntimeCallbacks = struct {
    ptr: *anyopaque,
    submit_wrapped_fn: *const fn (*anyopaque, *virtual_io.WrappedHostOp) void,
    submit_remap_fn: *const fn (*anyopaque, *PathRemapOp) void,
    submit_lazy_open_fn: *const fn (*anyopaque, *PendingLazyOpen) void,
    request_lazy_load_fn: *const fn (*anyopaque, u16) bool,
    is_lazy_tc_ready_fn: *const fn (*anyopaque, u16) bool,
    cancel_runtime_op_fn: *const fn (*anyopaque, *anyopaque, i32) bool,
    start_spawn_fn: *const fn (*anyopaque, *GuestContext, i32, []const u8) void,
};

var g_callbacks: ?RuntimeCallbacks = null;

pub fn setRuntimeCallbacks(cb: ?RuntimeCallbacks) void {
    g_callbacks = cb;
}

pub const PathRemapKind = enum {
    path_open,
    path_stat,
    path_readlink,
};

pub const PathRemapOp = struct {
    alloc: std.mem.Allocator,
    kind: PathRemapKind,
    ctx: *GuestContext,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    sysroot_path: []u8,
    orig_path: []u8,
    flags: u32 = 0,
    out_ptr: i32 = 0,
    out_cap: i32 = 0,
    scratch: []u8 = &.{},
    host_ov: pal_abi.Overlapped = .{},
    trying_sysroot: bool = true,
    abandoned: bool = false,

    pub fn create(
        alloc: std.mem.Allocator,
        kind: PathRemapKind,
        ctx: *GuestContext,
        guest_ov_off: i32,
        sysroot_path: []u8,
        orig_path: []u8,
        flags: u32,
        out_ptr: i32,
        out_cap: i32,
    ) !*PathRemapOp {
        const op = try alloc.create(PathRemapOp);
        errdefer alloc.destroy(op);
        const scratch: []u8 = if (kind != .path_open and out_cap > 0)
            try alloc.alloc(u8, @intCast(out_cap))
        else
            &.{};
        op.* = .{
            .alloc = alloc,
            .kind = kind,
            .ctx = ctx,
            .owner = ctx.owner(),
            .guest_ov_off = guest_ov_off,
            .sysroot_path = sysroot_path,
            .orig_path = orig_path,
            .flags = flags,
            .out_ptr = out_ptr,
            .out_cap = out_cap,
            .scratch = scratch,
        };
        return op;
    }

    pub fn destroy(self: *PathRemapOp) void {
        self.alloc.free(self.sysroot_path);
        self.alloc.free(self.orig_path);
        if (self.scratch.len > 0) self.alloc.free(self.scratch);
        self.alloc.destroy(self);
    }

    pub fn submitCurrent(self: *PathRemapOp) void {
        const p = if (self.trying_sysroot) self.sysroot_path else self.orig_path;
        self.host_ov = .{};
        switch (self.kind) {
            .path_open => pal_bridge.abi().path_open(&self.host_ov, p.ptr, p.len, self.flags),
            .path_stat => pal_bridge.abi().path_stat(&self.host_ov, p.ptr, p.len, self.flags, self.scratch.ptr, self.scratch.len),
            .path_readlink => pal_bridge.abi().path_readlink(&self.host_ov, p.ptr, p.len, self.scratch.ptr, self.scratch.len),
        }
    }

    pub fn isCompleted(self: *const PathRemapOp) bool {
        return (@atomicLoad(u32, &self.host_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0;
    }

    /// Returns true when the op is completely finished and can be destroyed.
    pub fn poll(self: *PathRemapOp) bool {
        if (!self.isCompleted()) return false;
        if (self.abandoned) {
            if (self.kind == .path_open and self.host_ov.@"error" == 0) {
                pal_bridge.abi().handle_close(self.host_ov.result_ext);
            }
            return true;
        }
        if (self.trying_sysroot and self.host_ov.@"error" == pal_abi.ERROR_NOENT) {
            self.trying_sysroot = false;
            self.submitCurrent();
            if (!self.isCompleted()) return false;
            if (self.abandoned) {
                if (self.kind == .path_open and self.host_ov.@"error" == 0) {
                    pal_bridge.abi().handle_close(self.host_ov.result_ext);
                }
                return true;
            }
        }
        const ov = self.owner.overlappedAt(self.guest_ov_off, pal_abi.Overlapped) orelse return true;
        switch (self.kind) {
            .path_open => {
                if (self.host_ov.@"error" != 0) {
                    virtual_io.completeGuestOverlapped(ov, self.host_ov.@"error", self.host_ov.continued, 0);
                } else {
                    const gh = self.ctx.handles.allocOwnedHost(self.alloc, self.host_ov.result_ext, false) catch {
                        pal_bridge.abi().handle_close(self.host_ov.result_ext);
                        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                        self.owner.wake();
                        return true;
                    };
                    virtual_io.completeGuestOverlapped(ov, 0, self.host_ov.continued, gh);
                }
            },
            .path_stat, .path_readlink => {
                if (self.host_ov.@"error" == 0 and self.scratch.len > 0) {
                    if (self.owner.sliceAt(self.out_ptr, self.out_cap)) |dst| {
                        const copy_n = if (self.kind == .path_stat)
                            @min(dst.len, self.scratch.len)
                        else
                            @min(dst.len, @as(usize, @intCast(@min(self.host_ov.result_ext, self.scratch.len))));
                        @memcpy(dst[0..copy_n], self.scratch[0..copy_n]);
                    }
                }
                virtual_io.completeGuestOverlapped(ov, self.host_ov.@"error", self.host_ov.continued, self.host_ov.result_ext);
            },
        }
        self.owner.wake();
        return true;
    }
};

pub const GuestContext = struct {
    alloc: std.mem.Allocator,
    is_root: bool = false,
    linker: zwasm.Linker = undefined,
    instance: zwasm.Instance = undefined,
    owned_module: ?zwasm.Module = null,
    kw_jit: zwasm.JitSlotHost = .{},
    entry_kind: EntryKind = .none,
    started: bool = false,
    needs_step: bool = true,
    exited: bool = false,
    exit_code: i32 = 0,
    forced_exit_code: ?i32 = null,
    handles: virtual_io.HandleTable = .{},
    child_proc: ?*virtual_io.ChildProc = null,
    args_packed: []u8 = &.{},
    args_count: u32 = 0,
    has_args_override: bool = false,
    env_packed: []u8 = &.{},
    env_count: u32 = 0,
    has_env_override: bool = false,
    cwd_buf: []u8 = &.{},
    sysroot: []u8 = &.{},
    path_sep: u8 = '/',

    fn memSliceFn(ptr: *anyopaque) ?[]u8 {
        const self: *GuestContext = @ptrCast(@alignCast(ptr));
        if (self.exited) return null;
        const m = self.instance.memory() orelse return null;
        return m.slice();
    }

    fn wakeFn(ptr: *anyopaque) void {
        const self: *GuestContext = @ptrCast(@alignCast(ptr));
        self.needs_step = true;
    }

    pub fn owner(self: *GuestContext) virtual_io.GuestOwner {
        return .{
            .ptr = self,
            .mem_slice_fn = memSliceFn,
            .wake_fn = wakeFn,
        };
    }

    pub fn deinitChildResources(self: *GuestContext, close_host_fn: ?*const fn (u64) void) void {
        self.handles.deinit(self.alloc, self, close_host_fn);
        if (self.child_proc) |cp| {
            _ = cp.markExited(self.exit_code);
            cp.releaseRef();
            self.child_proc = null;
        }
        self.kw_jit.deinit();
        self.instance.deinit();
        if (self.owned_module) |*m| {
            m.deinit();
            self.owned_module = null;
        }
        self.linker.deinit();
        if (self.args_packed.len > 0) self.alloc.free(self.args_packed);
        if (self.env_packed.len > 0) self.alloc.free(self.env_packed);
        if (self.cwd_buf.len > 0) self.alloc.free(self.cwd_buf);
        if (self.sysroot.len > 0) self.alloc.free(self.sysroot);
        self.args_packed = &.{};
        self.env_packed = &.{};
        self.cwd_buf = &.{};
        self.sysroot = &.{};
    }
};

fn guestSlice(caller: *zwasm.Caller, ptr_i32: i32, len_i32: i32) ?[]u8 {
    const mem_obj = caller.memory() orelse return null;
    return guest_memory.slice(mem_obj.slice(), ptr_i32, len_i32);
}

fn guestSliceChecked(caller: *zwasm.Caller, ptr_i32: i32, len_i32: i32) []u8 {
    return guestSlice(caller, ptr_i32, len_i32) orelse {
        const msg = "rusticated guest memory span out of bounds";
        pal_bridge.abi().host_panic(msg.ptr, msg.len);
    };
}

fn guestOverlapped(caller: *zwasm.Caller, ov_i32: i32) *pal_abi.Overlapped {
    const sl = guestSliceChecked(caller, ov_i32, @sizeOf(pal_abi.Overlapped));
    return @ptrCast(@alignCast(sl.ptr));
}

fn isAbsPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/' or p[0] == '\\') return true;
    if (p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '/' or p[2] == '\\')) {
        return true;
    }
    return false;
}

fn allocResolvedPath(ctx: *const GuestContext, raw: []const u8) !?[]u8 {
    if (ctx.is_root) return null;
    if (!isAbsPath(raw) and ctx.cwd_buf.len > 0) {
        const base = std.mem.trimEnd(u8, ctx.cwd_buf, "/\\");
        const out = try ctx.alloc.alloc(u8, base.len + 1 + raw.len);
        @memcpy(out[0..base.len], base);
        out[base.len] = ctx.path_sep;
        @memcpy(out[base.len + 1 ..], raw);
        return out;
    }
    return null;
}

fn allocSysrootCandidate(ctx: *const GuestContext, raw: []const u8) !?[]u8 {
    if (ctx.is_root or ctx.sysroot.len == 0) return null;
    if (raw.len > 1 and raw[0] == '/') {
        const base = std.mem.trimEnd(u8, ctx.sysroot, "/\\");
        const sub = std.mem.trimStart(u8, raw, "/");
        if (sub.len == 0) return null;
        const out = try ctx.alloc.alloc(u8, base.len + 1 + sub.len);
        @memcpy(out[0..base.len], base);
        out[base.len] = ctx.path_sep;
        @memcpy(out[base.len + 1 ..], sub);
        return out;
    }
    return null;
}

fn envHostPanic(caller: *zwasm.Caller, msg_ptr: i32, msg_len: i32) !void {
    const ctx = caller.data(GuestContext);
    if (!ctx.is_root) {
        ctx.forced_exit_code = 101;
        ctx.exited = true;
        return error.GuestExit;
    }
    if (guestSlice(caller, msg_ptr, msg_len)) |s| {
        pal_bridge.abi().host_panic(s.ptr, s.len);
    }
    const fallback = "guest panic (invalid span)";
    pal_bridge.abi().host_panic(fallback.ptr, fallback.len);
}

fn envRusticatedDebug(_: *zwasm.Caller, val: i32) void {
    pal_bridge.abi().rusticated_debug(val);
}

const GuestReloadRequest = extern struct {
    pal_ptr: u32,
    pal_len: u32,
    runtime_ptr: u32,
    runtime_len: u32,
    wasm_ptr: u32,
    wasm_len: u32,
    kwemu_ptr: u32,
    kwemu_len: u32,
    state_ptr: u32,
    state_len: u32,
};

fn envProcessExit(caller: *zwasm.Caller, code: i32, req_ptr: i32) !i32 {
    const ctx = caller.data(GuestContext);
    if (req_ptr == 0) {
        if (ctx.is_root) {
            _ = pal_bridge.abi().process_exit(code, null);
            while (true) {}
        }
        ctx.forced_exit_code = code;
        ctx.exit_code = code;
        ctx.exited = true;
        return error.GuestExit;
    }

    if (!ctx.is_root) return @intCast(pal_abi.ERROR_PERM);

    const raw = guestSlice(caller, req_ptr, @sizeOf(GuestReloadRequest)) orelse
        return @intCast(pal_abi.ERROR_INVALID);
    var greq: GuestReloadRequest = undefined;
    @memcpy(std.mem.asBytes(&greq), raw);

    const pal_slice = guestSlice(caller, @bitCast(greq.pal_ptr), @bitCast(greq.pal_len)) orelse
        return @intCast(pal_abi.ERROR_INVALID);
    const rt_slice = guestSlice(caller, @bitCast(greq.runtime_ptr), @bitCast(greq.runtime_len)) orelse
        return @intCast(pal_abi.ERROR_INVALID);
    const wasm_slice = guestSlice(caller, @bitCast(greq.wasm_ptr), @bitCast(greq.wasm_len)) orelse
        return @intCast(pal_abi.ERROR_INVALID);

    const kwemu_slice: ?[]u8 = if (greq.kwemu_len > 0)
        (guestSlice(caller, @bitCast(greq.kwemu_ptr), @bitCast(greq.kwemu_len)) orelse
            return @intCast(pal_abi.ERROR_INVALID))
    else
        null;

    const state_slice: ?[]u8 = if (greq.state_len > 0)
        (guestSlice(caller, @bitCast(greq.state_ptr), @bitCast(greq.state_len)) orelse
            return @intCast(pal_abi.ERROR_INVALID))
    else
        null;

    if (pal_slice.len == 0 or rt_slice.len == 0 or wasm_slice.len == 0) {
        return @intCast(pal_abi.ERROR_INVALID);
    }

    const req: pal_abi.ReloadRequest = .{
        .pal_ptr = pal_slice.ptr,
        .pal_len = pal_slice.len,
        .runtime_ptr = rt_slice.ptr,
        .runtime_len = rt_slice.len,
        .wasm_ptr = wasm_slice.ptr,
        .wasm_len = wasm_slice.len,
        .kwemu_ptr = if (kwemu_slice) |ks| ks.ptr else null,
        .kwemu_len = if (kwemu_slice) |ks| ks.len else 0,
        .node_ptr = pal_bridge.abi().node_bytes,
        .node_len = pal_bridge.abi().node_len,
        .state_ptr = if (state_slice) |ss| ss.ptr else null,
        .state_len = if (state_slice) |ss| ss.len else 0,
    };

    const rc = pal_bridge.abi().process_exit(code, &req);
    if (rc == 0) {
        g_reload_requested = true;
    }
    return @intCast(rc);
}

fn envGetTime(_: *zwasm.Caller) i64 {
    return @bitCast(pal_bridge.abi().get_time());
}

fn envGetRandom(caller: *zwasm.Caller, buf_ptr: i32, buf_len: i32) void {
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    pal_bridge.abi().get_random(s.ptr, s.len);
}

fn envGetArgs(caller: *zwasm.Caller, buf_ptr: i32, buf_cap: i32) i64 {
    const ctx = caller.data(GuestContext);
    const s = guestSliceChecked(caller, buf_ptr, buf_cap);
    if (ctx.is_root and !ctx.has_args_override) {
        return @bitCast(pal_bridge.abi().get_args(s.ptr, s.len));
    }
    const needed = ctx.args_packed.len;
    if (needed <= s.len and needed > 0) {
        @memcpy(s[0..needed], ctx.args_packed);
    }
    return @bitCast((@as(u64, ctx.args_count) << 32) | @as(u64, needed));
}

fn envGetEnv(caller: *zwasm.Caller, buf_ptr: i32, buf_cap: i32) i64 {
    const ctx = caller.data(GuestContext);
    const s = guestSliceChecked(caller, buf_ptr, buf_cap);
    if (!ctx.has_env_override) {
        return @bitCast(pal_bridge.abi().get_env(s.ptr, s.len));
    }
    const needed = ctx.env_packed.len;
    if (needed <= s.len) {
        if (needed > 0) @memcpy(s[0..needed], ctx.env_packed);
    } else if (s.len > 0) {
        var off: usize = 0;
        var it = std.mem.splitScalar(u8, ctx.env_packed, 0);
        while (it.next()) |kv| {
            if (kv.len == 0) continue;
            if (off + kv.len + 1 > s.len) break;
            @memcpy(s[off..][0..kv.len], kv);
            s[off + kv.len] = 0;
            off += kv.len + 1;
        }
    }
    return @bitCast((@as(u64, ctx.env_count) << 32) | @as(u64, needed));
}

fn envGetCwd(caller: *zwasm.Caller, buf_ptr: i32, buf_cap: i32) i64 {
    const ctx = caller.data(GuestContext);
    const s = guestSliceChecked(caller, buf_ptr, buf_cap);
    if (ctx.is_root and ctx.cwd_buf.len == 0) {
        return @bitCast(pal_bridge.abi().get_cwd(s.ptr, s.len));
    }
    const n = ctx.cwd_buf.len;
    if (n <= s.len and n > 0) {
        @memcpy(s[0..n], ctx.cwd_buf);
    }
    return @bitCast(@as(u64, n));
}

fn effectiveCwd(ctx: *const GuestContext, scratch: []u8) []const u8 {
    if (ctx.cwd_buf.len > 0) return ctx.cwd_buf;
    const got: usize = @intCast(pal_bridge.abi().get_cwd(scratch.ptr, scratch.len));
    return scratch[0..@min(got, scratch.len)];
}

fn envSetCwd(caller: *zwasm.Caller, path_ptr: i32, path_len: i32) i32 {
    const ctx = caller.data(GuestContext);
    const s = guestSliceChecked(caller, path_ptr, path_len);
    if (activeMountsForPath(s)) |mt| {
        var cwd_scratch: [1024]u8 = undefined;
        const cur_cwd = effectiveCwd(ctx, &cwd_scratch);
        if (mt.resolve(ctx.alloc, s, cur_cwd, true)) |res| {
            switch (res) {
                .found => |f| {
                    if (f.node.kind == .dir) {
                        const norm = mount_fs.MountTable.normalizeGuestPath(ctx.alloc, s, cur_cwd) catch return @bitCast(pal_abi.ERROR_NOMEM);
                        if (ctx.cwd_buf.len > 0) ctx.alloc.free(ctx.cwd_buf);
                        ctx.cwd_buf = norm;
                        return 0;
                    }
                    return @bitCast(pal_abi.ERROR_NOTDIR);
                },
                .synthetic_dir => {
                    const norm = mount_fs.MountTable.normalizeGuestPath(ctx.alloc, s, cur_cwd) catch return @bitCast(pal_abi.ERROR_NOMEM);
                    if (ctx.cwd_buf.len > 0) ctx.alloc.free(ctx.cwd_buf);
                    ctx.cwd_buf = norm;
                    return 0;
                },
                .err => |e| return @bitCast(e),
                .not_found => {},
            }
        } else |_| {}
    }
    if (ctx.is_root) {
        if (ctx.cwd_buf.len > 0) {
            ctx.alloc.free(ctx.cwd_buf);
            ctx.cwd_buf = &.{};
        }
        return @bitCast(pal_bridge.abi().set_cwd(s.ptr, s.len));
    }
    if (s.len == 0) return @bitCast(pal_abi.ERROR_INVALID);
    const dup = ctx.alloc.dupe(u8, s) catch return @bitCast(pal_abi.ERROR_NOMEM);
    if (ctx.cwd_buf.len > 0) ctx.alloc.free(ctx.cwd_buf);
    ctx.cwd_buf = dup;
    return 0;
}

fn envGetPlatformInfo(caller: *zwasm.Caller, out_ptr: i32, out_cap: i32) i32 {
    const s = guestSliceChecked(caller, out_ptr, out_cap);
    return @bitCast(pal_bridge.abi().get_platform_info(s.ptr, s.len));
}

fn envTimerSet(caller: *zwasm.Caller, ov_ptr: i32, delay_ms: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    pal_bridge.abi().timer_set(ov, @bitCast(delay_ms));
    if ((@atomicLoad(u32, &ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
        ctx.owner().wake();
    }
}

fn envCancel(caller: *zwasm.Caller, ov_ptr: i32) void {
    const ctx = caller.data(GuestContext);
    if (ctx.handles.cancelOp(ctx, ov_ptr)) return;
    if (cancelUserMountOps(ctx, ov_ptr)) return;
    if (g_callbacks) |cb| {
        if (cb.cancel_runtime_op_fn(cb.ptr, ctx, ov_ptr)) return;
    }
    pal_bridge.abi().cancel(guestOverlapped(caller, ov_ptr));
}

fn envRead(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    if ((ov.flags & pal_abi.READ_FLAG_POSITIONAL) != 0) {
        _ = guestSliceChecked(caller, ov_ptr, @sizeOf(pal_abi.Overlapped) + 8);
    }
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    const h_u64: u64 = @bitCast(handle);
    const entry = ctx.handles.get(h_u64) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().read(ov, h.token, s.ptr, s.len),
        .pipe_read => |p| {
            _ = p.readAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .pty => |p| {
            _ = p.child_to_parent.readAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .pty_child_read => |p| {
            _ = p.parent_to_child.readAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .mem_file => |mf| {
            const is_pos = (ov.flags & pal_abi.READ_FLAG_POSITIONAL) != 0;
            const pos: usize = if (is_pos) blk: {
                const pos_sl = guestSliceChecked(caller, ov_ptr + @sizeOf(pal_abi.Overlapped), 8);
                const raw_off = std.mem.readInt(i64, pos_sl[0..8], .little);
                break :blk if (raw_off < 0) 0 else @intCast(@min(@as(u64, @intCast(raw_off)), mf.data.len));
            } else mf.offset;
            const avail = if (pos < mf.data.len) mf.data.len - pos else 0;
            const n = @min(avail, s.len);
            if (n > 0) @memcpy(s[0..n], mf.data[pos..][0..n]);
            if (!is_pos) mf.offset = pos + n;
            virtual_io.completeGuestOverlapped(ov, 0, 0, n);
        },
        .user_file => |uf| {
            const is_pos = (ov.flags & pal_abi.READ_FLAG_POSITIONAL) != 0;
            const pos: u64 = if (is_pos) blk: {
                const pos_sl = guestSliceChecked(caller, ov_ptr + @sizeOf(pal_abi.Overlapped), 8);
                const raw_off = std.mem.readInt(i64, pos_sl[0..8], .little);
                break :blk if (raw_off < 0) 0 else @intCast(raw_off);
            } else uf.offset;
            _ = uf.server.submitRequest(
                pal_abi.MOUNT_OP_READ,
                ov.flags,
                uf.fid,
                pos,
                @intCast(s.len),
                &.{},
                .{
                    .req_id = 0,
                    .kind = .read,
                    .owner = guestBridge(ctx),
                    .ov_off = ov_ptr,
                    .out_ptr = buf_ptr,
                    .out_len = buf_len,
                    .open_file = uf,
                    .is_positional = is_pos,
                },
            ) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .mount_server => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0),
        .null_stream => virtual_io.completeGuestOverlapped(ov, 0, 0, 0),
        .free, .pipe_write, .pty_child_write, .child_proc, .mem_dir, .user_dir => {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        },
    }
}

fn envWrite(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    const ov = guestOverlapped(caller, ov_ptr);
    if ((ov.flags & pal_abi.WRITE_FLAG_POSITIONAL) != 0) {
        _ = guestSliceChecked(caller, ov_ptr, @sizeOf(pal_abi.Overlapped) + 8);
    }
    const h_u64: u64 = @bitCast(handle);
    const entry = ctx.handles.get(h_u64) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().write(ov, h.token, s.ptr, s.len),
        .pipe_write => |p| {
            _ = p.writeAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .pty => |p| {
            _ = p.parent_to_child.writeAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .pty_child_write => |p| {
            _ = p.child_to_parent.writeAsync(ctx.owner(), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .user_file => |uf| {
            if (uf.server.readonly) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
                return;
            }
            const is_pos = (ov.flags & pal_abi.WRITE_FLAG_POSITIONAL) != 0;
            const pos: u64 = if (is_pos) blk: {
                const pos_sl = guestSliceChecked(caller, ov_ptr + @sizeOf(pal_abi.Overlapped), 8);
                const raw_off = std.mem.readInt(i64, pos_sl[0..8], .little);
                break :blk if (raw_off < 0) 0 else @intCast(raw_off);
            } else uf.offset;
            _ = uf.server.submitRequest(
                pal_abi.MOUNT_OP_WRITE,
                ov.flags,
                uf.fid,
                pos,
                @intCast(s.len),
                s,
                .{
                    .req_id = 0,
                    .kind = .write,
                    .owner = guestBridge(ctx),
                    .ov_off = ov_ptr,
                    .open_file = uf,
                    .is_positional = is_pos,
                },
            ) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        .mount_server => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0),
        .null_stream => virtual_io.completeGuestOverlapped(ov, 0, 0, s.len),
        .free, .pipe_read, .pty_child_read, .child_proc, .mem_file, .mem_dir, .user_dir => {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        },
    }
}

fn envSeek(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, offset: i64, whence: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().seek(ov, h.token, offset, @bitCast(whence)),
        .pipe_read, .pipe_write, .pty, .pty_child_read, .pty_child_write => {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_SPIPE, 0, 0);
        },
        .mem_file => |mf| {
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(mf.offset),
                2 => @intCast(mf.data.len),
                else => {
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                    return;
                },
            };
            const target = base + offset;
            if (target < 0) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                return;
            }
            mf.offset = @intCast(target);
            virtual_io.completeGuestOverlapped(ov, 0, 0, @intCast(target));
        },
        .user_file => |uf| {
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(uf.offset),
                else => {
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
                    return;
                },
            };
            const target = base + offset;
            if (target < 0) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                return;
            }
            uf.offset = @intCast(target);
            virtual_io.completeGuestOverlapped(ov, 0, 0, @intCast(target));
        },
        .null_stream => virtual_io.completeGuestOverlapped(ov, 0, 0, 0),
        .free, .child_proc, .mem_dir, .mount_server, .user_dir => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0),
    }
}

fn envHandleTruncate(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, size: i64) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().handle_truncate(ov, h.token, size),
        .user_file => |uf| {
            if (uf.server.readonly) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
                return;
            }
            const target: u64 = if (size < 0) 0 else @intCast(size);
            _ = uf.server.submitRequest(
                pal_abi.MOUNT_OP_TRUNCATE,
                0,
                uf.fid,
                target,
                0,
                &.{},
                .{
                    .req_id = 0,
                    .kind = .truncate,
                    .owner = guestBridge(ctx),
                    .ov_off = ov_ptr,
                    .open_file = uf,
                },
            ) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0),
    }
}

fn closeHostHandle(token: u64) void {
    pal_bridge.abi().handle_close(token);
}

fn envHandleClose(caller: *zwasm.Caller, handle: i64) void {
    const ctx = caller.data(GuestContext);
    const h_u64: u64 = @bitCast(handle);
    if (ctx.handles.get(h_u64)) |entry| {
        if (entry == .mount_server) {
            if (g_mounts) |mt| {
                mt.removeUserMountByServer(ctx.alloc, entry.mount_server);
            }
        }
    }
    ctx.handles.close(h_u64, ctx, closeHostHandle);
}

fn tryMountOpen(ctx: *GuestContext, ov: *pal_abi.Overlapped, ov_ptr: i32, raw: []const u8, flags: u32) bool {
    return tryMountOpenImpl(ctx, ov, ov_ptr, raw, flags, true);
}

fn tryMountOpenNoLazy(ctx: *GuestContext, ov: *pal_abi.Overlapped, raw: []const u8, flags: u32) bool {
    return tryMountOpenImpl(ctx, ov, 0, raw, flags, false);
}

fn tryMountOpenImpl(ctx: *GuestContext, ov: *pal_abi.Overlapped, ov_ptr: i32, raw: []const u8, flags: u32, allow_lazy: bool) bool {
    const mt = activeMountsForPath(raw) orelse return false;
    var cwd_scratch: [1024]u8 = undefined;
    const cur_cwd = effectiveCwd(ctx, &cwd_scratch);

    const access_mode = flags & 3;
    const is_write = access_mode != 0 or (flags & (pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC | pal_abi.OPEN_FLAG_APPEND)) != 0;

    const res = mt.resolve(ctx.alloc, raw, cur_cwd, true) catch return false;
    switch (res) {
        .found => |f| {
            if ((flags & pal_abi.OPEN_FLAG_CREATE) != 0 and (flags & pal_abi.OPEN_FLAG_EXCL) != 0) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_EXIST, 0, 0);
                return true;
            }
            if (is_write) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
                return true;
            }
            if (f.node.kind == .dir) {
                const md = (mt.openDirEntries(ctx.alloc, raw, cur_cwd) catch {
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    return true;
                }) orelse {
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
                    return true;
                };
                const gh = ctx.handles.allocEntry(ctx.alloc, .{ .mem_dir = md }) catch {
                    md.deinit();
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    return true;
                };
                virtual_io.completeGuestOverlapped(ov, 0, 0, gh);
                return true;
            }
            if ((flags & pal_abi.OPEN_FLAG_DIRECTORY) != 0) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOTDIR, 0, 0);
                return true;
            }
            if (f.mount.lazy_failed) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_IO, 0, 0);
                return true;
            }
            if (allow_lazy and !f.mount.lazy_loaded) {
                if (f.mount.lazy_tc_idx) |tc_idx| {
                    if (g_callbacks) |cb| {
                        if (!cb.request_lazy_load_fn(cb.ptr, tc_idx)) {
                            const lop = PendingLazyOpen.create(ctx.alloc, ctx, ov_ptr, raw, flags, tc_idx) catch {
                                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                                return true;
                            };
                            cb.submit_lazy_open_fn(cb.ptr, lop);
                            return true;
                        }
                        return tryMountOpenNoLazy(ctx, ov, raw, flags);
                    }
                }
            }
            const mf = ctx.alloc.create(mount_fs.OpenMemFile) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return true;
            };
            mf.* = .{ .alloc = ctx.alloc, .data = f.node.data, .offset = 0 };
            const gh = ctx.handles.allocEntry(ctx.alloc, .{ .mem_file = mf }) catch {
                mf.deinit();
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return true;
            };
            virtual_io.completeGuestOverlapped(ov, 0, 0, gh);
            return true;
        },
        .synthetic_dir => {
            if (is_write) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
                return true;
            }
            const md = (mt.openDirEntries(ctx.alloc, raw, cur_cwd) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return true;
            }) orelse return false;
            const gh = ctx.handles.allocEntry(ctx.alloc, .{ .mem_dir = md }) catch {
                md.deinit();
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return true;
            };
            virtual_io.completeGuestOverlapped(ov, 0, 0, gh);
            return true;
        },
        .err => |e| {
            virtual_io.completeGuestOverlapped(ov, e, 0, 0);
            return true;
        },
        .not_found => {
            if (allow_lazy) {
                if (mt.unloadedToolchainForPath(ctx.alloc, raw, cur_cwd)) |tc_idx| {
                    if (g_callbacks) |cb| {
                        if (!cb.request_lazy_load_fn(cb.ptr, tc_idx)) {
                            const lop = PendingLazyOpen.create(ctx.alloc, ctx, ov_ptr, raw, flags, tc_idx) catch {
                                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                                return true;
                            };
                            cb.submit_lazy_open_fn(cb.ptr, lop);
                            return true;
                        }
                        return tryMountOpenNoLazy(ctx, ov, raw, flags);
                    }
                }
            }
            if (mt.isReadOnlyTarget(ctx.alloc, raw, cur_cwd)) {
                virtual_io.completeGuestOverlapped(ov, if (is_write) pal_abi.ERROR_ACCES else pal_abi.ERROR_NOENT, 0, 0);
                return true;
            }
            return false;
        },
    }
}

fn tryMountStat(ctx: *GuestContext, ov: *pal_abi.Overlapped, raw: []const u8, flags: u32, out: []u8) bool {
    const mt = activeMountsForPath(raw) orelse return false;
    if (out.len < @sizeOf(pal_abi.AbiStat)) return false;
    var cwd_scratch: [1024]u8 = undefined;
    const cur_cwd = effectiveCwd(ctx, &cwd_scratch);
    const follow = (flags & pal_abi.PATH_STAT_FLAG_NOFOLLOW) == 0;
    const res = mt.resolve(ctx.alloc, raw, cur_cwd, follow) catch return false;
    switch (res) {
        .found => |f| {
            var st: pal_abi.AbiStat = .{};
            mount_fs.MountTable.fillStat(f.node, &st);
            @memcpy(out[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
            virtual_io.completeGuestOverlapped(ov, 0, 0, 0);
            return true;
        },
        .synthetic_dir => {
            var st: pal_abi.AbiStat = .{};
            mount_fs.MountTable.fillSyntheticDirStat(&st);
            @memcpy(out[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
            virtual_io.completeGuestOverlapped(ov, 0, 0, 0);
            return true;
        },
        .err => |e| {
            virtual_io.completeGuestOverlapped(ov, e, 0, 0);
            return true;
        },
        .not_found => return false,
    }
}

fn tryMountReadlink(ctx: *GuestContext, ov: *pal_abi.Overlapped, raw: []const u8, out: []u8) bool {
    const mt = activeMountsForPath(raw) orelse return false;
    var cwd_scratch: [1024]u8 = undefined;
    const cur_cwd = effectiveCwd(ctx, &cwd_scratch);
    const res = mt.resolve(ctx.alloc, raw, cur_cwd, false) catch return false;
    switch (res) {
        .found => |f| {
            if (f.node.kind != .symlink) {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                return true;
            }
            const n = @min(f.node.target.len, out.len);
            if (n > 0) @memcpy(out[0..n], f.node.target[0..n]);
            virtual_io.completeGuestOverlapped(ov, 0, 0, f.node.target.len);
            return true;
        },
        .synthetic_dir => {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
            return true;
        },
        .err => |e| {
            virtual_io.completeGuestOverlapped(ov, e, 0, 0);
            return true;
        },
        .not_found => return false,
    }
}

fn isMountReadOnly(ctx: *const GuestContext, raw: []const u8) bool {
    const mt = activeMountsForPath(raw) orelse return false;
    var cwd_scratch: [1024]u8 = undefined;
    const cur_cwd = effectiveCwd(ctx, &cwd_scratch);
    return mt.isReadOnlyTarget(ctx.alloc, raw, cur_cwd);
}

fn envMountOpen(caller: *zwasm.Caller, ov_ptr: i32, path_ptr: i32, path_len: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const raw = guestSliceChecked(caller, path_ptr, path_len);
    const mt = g_mounts orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    };
    const readonly = (@as(u32, @bitCast(flags)) & pal_abi.MOUNT_FLAG_READONLY) != 0;
    const srv = mount_user.UserMountServer.create(ctx.alloc, raw, readonly) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    _ = mt.addUserMount(ctx.alloc, raw, srv) catch |err| {
        srv.releaseRef();
        const code: u32 = switch (err) {
            error.AlreadyExists => pal_abi.ERROR_EXIST,
            error.InvalidMountPath => pal_abi.ERROR_INVALID,
            else => pal_abi.ERROR_NOMEM,
        };
        virtual_io.completeGuestOverlapped(ov, code, 0, 0);
        return;
    };
    const gh = ctx.handles.allocEntry(ctx.alloc, .{ .mount_server = srv }) catch {
        mt.removeUserMountByServer(ctx.alloc, srv);
        srv.releaseRef();
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    virtual_io.completeGuestOverlapped(ov, 0, 0, gh);
}

fn envMountRead(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    _ = guestSliceChecked(caller, buf_ptr, buf_len);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .mount_server => |srv| {
            srv.readAsync(guestBridge(ctx), ov_ptr, buf_ptr, buf_len) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0),
    }
}

fn envMountReply(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .mount_server => |srv| {
            const err = srv.reply(s, allocUserOpenHandle);
            virtual_io.completeGuestOverlapped(ov, err, 0, if (err == 0) s.len else 0);
        },
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0),
    }
}

fn envPathOpen(caller: *zwasm.Caller, ov_ptr: i32, path_ptr: i32, path_len: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const raw = guestSliceChecked(caller, path_ptr, path_len);

    if (findUserMountHit(ctx, raw)) |hit| {
        defer ctx.alloc.free(hit.rel_path);
        const uflags: u32 = @bitCast(flags);
        const access_mode = uflags & 3;
        const is_write = access_mode != 0 or (uflags & (pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC | pal_abi.OPEN_FLAG_APPEND)) != 0;
        if (hit.server.readonly and is_write) {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            return;
        }
        _ = hit.server.submitRequest(
            pal_abi.MOUNT_OP_OPEN,
            uflags,
            0,
            0,
            0,
            hit.rel_path,
            .{
                .req_id = 0,
                .kind = .open,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }

    if (tryMountOpen(ctx, ov, ov_ptr, raw, @bitCast(flags))) return;
    continueHostPathOpen(ctx, ov, ov_ptr, raw, @bitCast(flags));
}

fn continueHostPathOpen(ctx: *GuestContext, ov: *pal_abi.Overlapped, ov_ptr: i32, raw: []const u8, flags: u32) void {
    if (allocSysrootCandidate(ctx, raw) catch null) |sys_path| {
        const orig_dup = ctx.alloc.dupe(u8, raw) catch {
            ctx.alloc.free(sys_path);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const remap = PathRemapOp.create(ctx.alloc, .path_open, ctx, ov_ptr, sys_path, orig_dup, flags, 0, 0) catch {
            ctx.alloc.free(sys_path);
            ctx.alloc.free(orig_dup);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        remap.submitCurrent();
        if (!remap.poll()) {
            if (g_callbacks) |cb| {
                cb.submit_remap_fn(cb.ptr, remap);
                return;
            }
        }
        remap.destroy();
        return;
    }

    const resolved_opt = allocResolvedPath(ctx, raw) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const eff_path = resolved_opt orelse raw;

    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .single_handle, ctx.owner(), ov_ptr) catch {
        if (resolved_opt) |r| ctx.alloc.free(r);
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    if (resolved_opt) |r| wop.owned_buf1 = r;
    pal_bridge.abi().path_open(wop.headerPtr(), eff_path.ptr, eff_path.len, flags);
    if (!pollOneWrappedOp(wop, ctx)) {
        if (g_callbacks) |cb| {
            cb.submit_wrapped_fn(cb.ptr, wop);
            return;
        }
    }
    wop.destroy(ctx.alloc);
}

fn envDirRead(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().dir_read(ov, h.token, s.ptr, s.len),
        .mem_dir => |md| {
            const written = md.readPacked(s);
            virtual_io.completeGuestOverlapped(ov, 0, 0, written);
        },
        .user_dir => |ud| {
            _ = ud.server.submitRequest(
                pal_abi.MOUNT_OP_READDIR,
                0,
                ud.fid,
                ud.offset,
                @intCast(s.len),
                &.{},
                .{
                    .req_id = 0,
                    .kind = .readdir,
                    .owner = guestBridge(ctx),
                    .ov_off = ov_ptr,
                    .out_ptr = buf_ptr,
                    .out_len = buf_len,
                    .open_dir = ud,
                },
            ) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            };
        },
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOTDIR, 0, 0),
    }
}

fn envWatchRead(caller: *zwasm.Caller, ov_ptr: i32, handle: i64, buf_ptr: i32, buf_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const s = guestSliceChecked(caller, buf_ptr, buf_len);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .host => |h| pal_bridge.abi().watch_read(ov, h.token, s.ptr, s.len),
        .mem_dir, .mem_file => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0),
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0),
    }
}

fn finishWrappedOrSubmit(ctx: *GuestContext, wop: *virtual_io.WrappedHostOp) void {
    if (!pollOneWrappedOp(wop, ctx)) {
        if (g_callbacks) |cb| {
            cb.submit_wrapped_fn(cb.ptr, wop);
            return;
        }
    }
    wop.destroy(ctx.alloc);
}

fn envPathStat(caller: *zwasm.Caller, ov_ptr: i32, path_ptr: i32, path_len: i32, flags: i32, out_ptr: i32, out_cap: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, path_ptr, path_len);
    const o = guestSliceChecked(caller, out_ptr, out_cap);

    if (findUserMountHit(ctx, p)) |hit| {
        defer ctx.alloc.free(hit.rel_path);
        _ = hit.server.submitRequest(
            pal_abi.MOUNT_OP_STAT,
            @bitCast(flags),
            0,
            0,
            @intCast(o.len),
            hit.rel_path,
            .{
                .req_id = 0,
                .kind = .stat,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
                .out_ptr = out_ptr,
                .out_len = out_cap,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }

    if (tryMountStat(ctx, ov, p, @bitCast(flags), o)) return;

    if (allocSysrootCandidate(ctx, p) catch null) |sys_path| {
        const orig_dup = ctx.alloc.dupe(u8, p) catch {
            ctx.alloc.free(sys_path);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const remap = PathRemapOp.create(ctx.alloc, .path_stat, ctx, ov_ptr, sys_path, orig_dup, @bitCast(flags), out_ptr, out_cap) catch {
            ctx.alloc.free(sys_path);
            ctx.alloc.free(orig_dup);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        remap.submitCurrent();
        if (!remap.poll()) {
            if (g_callbacks) |cb| {
                cb.submit_remap_fn(cb.ptr, remap);
                return;
            }
        }
        remap.destroy();
        return;
    }

    const resolved_opt = allocResolvedPath(ctx, p) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    if (resolved_opt) |r| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r;
        pal_bridge.abi().path_stat(wop.headerPtr(), r.ptr, r.len, @bitCast(flags), o.ptr, o.len);
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_stat(ov, p.ptr, p.len, @bitCast(flags), o.ptr, o.len);
}

fn envPathLink(caller: *zwasm.Caller, ov_ptr: i32, s_ptr: i32, s_len: i32, d_ptr: i32, d_len: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const s = guestSliceChecked(caller, s_ptr, s_len);
    const d = guestSliceChecked(caller, d_ptr, d_len);
    if (isMountReadOnly(ctx, d)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    const r_s = allocResolvedPath(ctx, s) catch null;
    const r_d = allocResolvedPath(ctx, d) catch null;
    if (r_s != null or r_d != null) {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            if (r_s) |x| ctx.alloc.free(x);
            if (r_d) |x| ctx.alloc.free(x);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        if (r_s) |x| wop.owned_buf1 = x;
        if (r_d) |x| wop.owned_buf2 = x;
        const es = r_s orelse s;
        const ed = r_d orelse d;
        pal_bridge.abi().path_link(wop.headerPtr(), es.ptr, es.len, ed.ptr, ed.len, @bitCast(flags));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_link(ov, s.ptr, s.len, d.ptr, d.len, @bitCast(flags));
}

fn envPathSymlink(caller: *zwasm.Caller, ov_ptr: i32, t_ptr: i32, t_len: i32, l_ptr: i32, l_len: i32, kind: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const t = guestSliceChecked(caller, t_ptr, t_len);
    const l = guestSliceChecked(caller, l_ptr, l_len);
    if (isMountReadOnly(ctx, l)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    if (allocResolvedPath(ctx, l) catch null) |r_l| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_l);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_l;
        pal_bridge.abi().path_symlink(wop.headerPtr(), t.ptr, t.len, r_l.ptr, r_l.len, @bitCast(kind));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_symlink(ov, t.ptr, t.len, l.ptr, l.len, @bitCast(kind));
}

fn envPathReadlink(caller: *zwasm.Caller, ov_ptr: i32, p_ptr: i32, p_len: i32, o_ptr: i32, o_cap: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, p_ptr, p_len);
    const o = guestSliceChecked(caller, o_ptr, o_cap);

    if (findUserMountHit(ctx, p)) |hit| {
        defer ctx.alloc.free(hit.rel_path);
        _ = hit.server.submitRequest(
            pal_abi.MOUNT_OP_READLINK,
            0,
            0,
            0,
            @intCast(o.len),
            hit.rel_path,
            .{
                .req_id = 0,
                .kind = .readlink,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
                .out_ptr = o_ptr,
                .out_len = o_cap,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }

    if (tryMountReadlink(ctx, ov, p, o)) return;

    if (allocSysrootCandidate(ctx, p) catch null) |sys_path| {
        const orig_dup = ctx.alloc.dupe(u8, p) catch {
            ctx.alloc.free(sys_path);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const remap = PathRemapOp.create(ctx.alloc, .path_readlink, ctx, ov_ptr, sys_path, orig_dup, 0, o_ptr, o_cap) catch {
            ctx.alloc.free(sys_path);
            ctx.alloc.free(orig_dup);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        remap.submitCurrent();
        if (!remap.poll()) {
            if (g_callbacks) |cb| {
                cb.submit_remap_fn(cb.ptr, remap);
                return;
            }
        }
        remap.destroy();
        return;
    }

    if (allocResolvedPath(ctx, p) catch null) |r_p| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_p);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_p;
        pal_bridge.abi().path_readlink(wop.headerPtr(), r_p.ptr, r_p.len, o.ptr, o.len);
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_readlink(ov, p.ptr, p.len, o.ptr, o.len);
}

fn envPathChmod(caller: *zwasm.Caller, ov_ptr: i32, p_ptr: i32, p_len: i32, mode: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, p_ptr, p_len);
    if (isMountReadOnly(ctx, p)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    if (allocResolvedPath(ctx, p) catch null) |r_p| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_p);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_p;
        pal_bridge.abi().path_chmod(wop.headerPtr(), r_p.ptr, r_p.len, @bitCast(mode));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_chmod(ov, p.ptr, p.len, @bitCast(mode));
}

fn envPathSetTimes(caller: *zwasm.Caller, ov_ptr: i32, p_ptr: i32, p_len: i32, at_sec: i64, at_nsec: i32, mt_sec: i64, mt_nsec: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, p_ptr, p_len);
    if (isMountReadOnly(ctx, p)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    if (allocResolvedPath(ctx, p) catch null) |r_p| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_p);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_p;
        pal_bridge.abi().path_set_times(wop.headerPtr(), r_p.ptr, r_p.len, at_sec, @bitCast(at_nsec), mt_sec, @bitCast(mt_nsec), @bitCast(flags));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_set_times(ov, p.ptr, p.len, at_sec, @bitCast(at_nsec), mt_sec, @bitCast(mt_nsec), @bitCast(flags));
}

fn envPathRemove(caller: *zwasm.Caller, ov_ptr: i32, p_ptr: i32, p_len: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, p_ptr, p_len);
    if (findUserMountHit(ctx, p)) |hit| {
        defer ctx.alloc.free(hit.rel_path);
        if (hit.server.readonly) {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            return;
        }
        _ = hit.server.submitRequest(
            pal_abi.MOUNT_OP_REMOVE,
            @bitCast(flags),
            0,
            0,
            0,
            hit.rel_path,
            .{
                .req_id = 0,
                .kind = .remove,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }
    if (isMountReadOnly(ctx, p)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    if (allocResolvedPath(ctx, p) catch null) |r_p| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_p);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_p;
        pal_bridge.abi().path_remove(wop.headerPtr(), r_p.ptr, r_p.len, @bitCast(flags));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_remove(ov, p.ptr, p.len, @bitCast(flags));
}

fn envPathMkdir(caller: *zwasm.Caller, ov_ptr: i32, p_ptr: i32, p_len: i32, mode: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const p = guestSliceChecked(caller, p_ptr, p_len);
    if (findUserMountHit(ctx, p)) |hit| {
        defer ctx.alloc.free(hit.rel_path);
        if (hit.server.readonly) {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            return;
        }
        _ = hit.server.submitRequest(
            pal_abi.MOUNT_OP_MKDIR,
            @bitCast(mode),
            0,
            0,
            0,
            hit.rel_path,
            .{
                .req_id = 0,
                .kind = .mkdir,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }
    if (isMountReadOnly(ctx, p)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    if (allocResolvedPath(ctx, p) catch null) |r_p| {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            ctx.alloc.free(r_p);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        wop.owned_buf1 = r_p;
        pal_bridge.abi().path_mkdir(wop.headerPtr(), r_p.ptr, r_p.len, @bitCast(mode));
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_mkdir(ov, p.ptr, p.len, @bitCast(mode));
}

fn envPathRename(caller: *zwasm.Caller, ov_ptr: i32, o_ptr: i32, o_len: i32, n_ptr: i32, n_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const o = guestSliceChecked(caller, o_ptr, o_len);
    const n = guestSliceChecked(caller, n_ptr, n_len);
    const hit_o = findUserMountHit(ctx, o);
    const hit_n = findUserMountHit(ctx, n);
    if (hit_o != null or hit_n != null) {
        defer if (hit_o) |h| ctx.alloc.free(h.rel_path);
        defer if (hit_n) |h| ctx.alloc.free(h.rel_path);
        if (hit_o == null or hit_n == null or hit_o.?.server != hit_n.?.server) {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
            return;
        }
        const srv = hit_o.?.server;
        if (srv.readonly) {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            return;
        }
        const payload = ctx.alloc.alloc(u8, 4 + hit_o.?.rel_path.len + hit_n.?.rel_path.len) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        defer ctx.alloc.free(payload);
        std.mem.writeInt(u32, payload[0..4], @intCast(hit_o.?.rel_path.len), .little);
        @memcpy(payload[4..][0..hit_o.?.rel_path.len], hit_o.?.rel_path);
        @memcpy(payload[4 + hit_o.?.rel_path.len ..], hit_n.?.rel_path);
        _ = srv.submitRequest(
            pal_abi.MOUNT_OP_RENAME,
            0,
            0,
            0,
            0,
            payload,
            .{
                .req_id = 0,
                .kind = .rename,
                .owner = guestBridge(ctx),
                .ov_off = ov_ptr,
            },
        ) catch {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        };
        return;
    }
    if (isMountReadOnly(ctx, o) or isMountReadOnly(ctx, n)) {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_ACCES, 0, 0);
        return;
    }
    const r_o = allocResolvedPath(ctx, o) catch null;
    const r_n = allocResolvedPath(ctx, n) catch null;
    if (r_o != null or r_n != null) {
        const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
            if (r_o) |x| ctx.alloc.free(x);
            if (r_n) |x| ctx.alloc.free(x);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        if (r_o) |x| wop.owned_buf1 = x;
        if (r_n) |x| wop.owned_buf2 = x;
        const eo = r_o orelse o;
        const en = r_n orelse n;
        pal_bridge.abi().path_rename(wop.headerPtr(), eo.ptr, eo.len, en.ptr, en.len);
        finishWrappedOrSubmit(ctx, wop);
        return;
    }
    pal_bridge.abi().path_rename(ov, o.ptr, o.len, n.ptr, n.len);
}

fn envNetOpen(caller: *zwasm.Caller, ov_ptr: i32, a_ptr: i32, a_len: i32, port: i32, flags: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const a = guestSliceChecked(caller, a_ptr, a_len);
    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .single_handle, ctx.owner(), ov_ptr) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    pal_bridge.abi().net_open(wop.headerPtr(), a.ptr, a.len, @bitCast(port), @bitCast(flags));
    if (!pollOneWrappedOp(wop, ctx)) {
        if (g_callbacks) |cb| {
            cb.submit_wrapped_fn(cb.ptr, wop);
            return;
        }
    }
    wop.destroy(ctx.alloc);
}

fn envNetAccept(caller: *zwasm.Caller, ov_ptr: i32, listener: i64) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const entry = ctx.handles.get(@bitCast(listener)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    const tok = switch (entry) {
        .host => |h| h.token,
        else => {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return;
        },
    };
    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .single_handle, ctx.owner(), ov_ptr) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    pal_bridge.abi().net_accept(wop.headerPtr(), tok);
    if (!pollOneWrappedOp(wop, ctx)) {
        if (g_callbacks) |cb| {
            cb.submit_wrapped_fn(cb.ptr, wop);
            return;
        }
    }
    wop.destroy(ctx.alloc);
}

fn envNetLookup(caller: *zwasm.Caller, ov_ptr: i32, n_ptr: i32, n_len: i32, o_ptr: i32, o_cap: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const n = guestSliceChecked(caller, n_ptr, n_len);
    _ = guestSliceChecked(caller, o_ptr, o_cap);
    const name_copy = ctx.alloc.dupe(u8, n) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
        ctx.alloc.free(name_copy);
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    wop.owned_buf1 = name_copy;
    const out = guestSliceChecked(caller, o_ptr, o_cap);
    pal_bridge.abi().net_lookup(wop.headerPtr(), name_copy.ptr, name_copy.len, out.ptr, out.len);
    finishWrappedOrSubmit(ctx, wop);
}

fn envNetCertVerify(caller: *zwasm.Caller, ov_ptr: i32, n_ptr: i32, n_len: i32, c_ptr: i32, c_len: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const n = guestSliceChecked(caller, n_ptr, n_len);
    const c = guestSliceChecked(caller, c_ptr, c_len);
    const name_copy = ctx.alloc.dupe(u8, n) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const chain_copy = ctx.alloc.dupe(u8, c) catch {
        ctx.alloc.free(name_copy);
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
        ctx.alloc.free(name_copy);
        ctx.alloc.free(chain_copy);
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    wop.owned_buf1 = name_copy;
    wop.owned_buf2 = chain_copy;
    pal_bridge.abi().net_cert_verify(wop.headerPtr(), name_copy.ptr, name_copy.len, chain_copy.ptr, chain_copy.len);
    finishWrappedOrSubmit(ctx, wop);
}

fn envProcessSpawn(caller: *zwasm.Caller, ov_ptr: i32, cfg_ptr: i32, cfg_len: i32) void {
    const ctx = caller.data(GuestContext);
    _ = guestSliceChecked(caller, ov_ptr, @sizeOf(pal_abi.ProcessSpawnOverlapped));
    const cfg = guestSliceChecked(caller, cfg_ptr, cfg_len);
    if (g_callbacks) |cb| {
        cb.start_spawn_fn(cb.ptr, ctx, ov_ptr, cfg);
        return;
    }
    forwardHostSpawn(ctx, ov_ptr, cfg);
}

fn translateHostSpawnCfg(alloc: std.mem.Allocator, ctx: *GuestContext, cfg: []const u8) !?[]u8 {
    // cfg layout:
    //   prog\0 arg...\0 \0 env...\0 \0 cwd\0 \0 stdio...\0 \0
    // If any stdio entry is "fd:<guest_tok>" where guest_tok maps to a .host handle,
    // rewrite it to "fd:<host_tok>".
    var pos: usize = 0;
    const nextStr = struct {
        fn call(buf: []const u8, p: *usize) ?[]const u8 {
            if (p.* >= buf.len) return null;
            const start = p.*;
            while (p.* < buf.len and buf[p.*] != 0) : (p.* += 1) {}
            const end = p.*;
            if (p.* < buf.len) p.* += 1;
            return buf[start..end];
        }
    }.call;

    _ = nextStr(cfg, &pos) orelse return null; // prog
    while (nextStr(cfg, &pos)) |a| {
        if (a.len == 0) break;
    }
    while (nextStr(cfg, &pos)) |e| {
        if (e.len == 0) break;
    }
    if (nextStr(cfg, &pos)) |c| {
        if (c.len > 0 and pos < cfg.len and cfg[pos] == 0) pos += 1;
    }
    const stdio_start = pos;
    if (stdio_start >= cfg.len) return null;

    var needs_rewrite = false;
    var scan = stdio_start;
    while (nextStr(cfg, &scan)) |spec| {
        if (spec.len == 0) break;
        if (std.mem.startsWith(u8, spec, "fd:")) {
            needs_rewrite = true;
            break;
        }
    }
    if (!needs_rewrite) return null;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, cfg[0..stdio_start]);

    var p2 = stdio_start;
    while (nextStr(cfg, &p2)) |spec| {
        if (spec.len == 0) {
            try out.append(alloc, 0);
            break;
        }
        if (std.mem.startsWith(u8, spec, "fd:")) {
            const gtok = std.fmt.parseInt(u64, spec[3..], 10) catch 0;
            if (ctx.handles.get(gtok)) |entry| {
                switch (entry) {
                    .host => |h| {
                        var buf: [32]u8 = undefined;
                        const rewritten = std.fmt.bufPrint(&buf, "fd:{d}", .{h.token}) catch spec;
                        try out.appendSlice(alloc, rewritten);
                        try out.append(alloc, 0);
                        continue;
                    },
                    else => {},
                }
            }
        }
        try out.appendSlice(alloc, spec);
        try out.append(alloc, 0);
    }
    return try out.toOwnedSlice(alloc);
}

pub fn forwardHostSpawn(ctx: *GuestContext, ov_ptr: i32, cfg: []const u8) void {
    const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .host_spawn, ctx.owner(), ov_ptr) catch {
        if (ctx.owner().overlappedAt(ov_ptr, pal_abi.Overlapped)) |ov| {
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        }
        return;
    };
    const translated = translateHostSpawnCfg(ctx.alloc, ctx, cfg) catch null;
    if (translated) |t| {
        wop.owned_buf1 = t;
    }
    const use_cfg = translated orelse cfg;
    pal_bridge.abi().process_spawn(wop.headerPtr(), use_cfg.ptr, use_cfg.len);
    if (!pollOneWrappedOp(wop, ctx)) {
        if (g_callbacks) |cb| {
            cb.submit_wrapped_fn(cb.ptr, wop);
            return;
        }
    }
    wop.destroy(ctx.alloc);
}

fn envProcessPipe(caller: *zwasm.Caller, ov_ptr: i32) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    var host_ov: pal_abi.Overlapped = .{};
    pal_bridge.abi().process_pipe(&host_ov);
    if (@atomicLoad(u32, &host_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED != 0) {
        if (host_ov.@"error" != 0) {
            virtual_io.completeGuestOverlapped(ov, host_ov.@"error", host_ov.continued, 0);
            return;
        }
        const host_r: u64 = host_ov.result_ext & 0xffff_ffff;
        const host_w: u64 = host_ov.result_ext >> 32;
        const r_h = ctx.handles.allocOwnedHost(ctx.alloc, host_r, false) catch {
            pal_bridge.abi().handle_close(host_r);
            pal_bridge.abi().handle_close(host_w);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const w_h = ctx.handles.allocOwnedHost(ctx.alloc, host_w, false) catch {
            ctx.handles.close(r_h, ctx, closeHostHandle);
            pal_bridge.abi().handle_close(host_w);
            virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const packed_handles: u64 = (w_h << 32) | (r_h & 0xffff_ffff);
        virtual_io.completeGuestOverlapped(ov, 0, 0, packed_handles);
        return;
    }
    // Fallback to VirtualPipe if host process_pipe did not complete inline
    const pipe = virtual_io.VirtualPipe.create(ctx.alloc) catch {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    pipe.addReadRef();
    pipe.addWriteRef();
    const r_h = ctx.handles.allocEntry(ctx.alloc, .{ .pipe_read = pipe }) catch {
        pipe.releaseReadRef();
        pipe.releaseWriteRef();
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const w_h = ctx.handles.allocEntry(ctx.alloc, .{ .pipe_write = pipe }) catch {
        ctx.handles.close(r_h, ctx, closeHostHandle);
        pipe.releaseWriteRef();
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const packed_handles: u64 = (w_h << 32) | (r_h & 0xffff_ffff);
    virtual_io.completeGuestOverlapped(ov, 0, 0, packed_handles);
}

fn envProcessWait(caller: *zwasm.Caller, ov_ptr: i32, proc_handle: i64) void {
    const ctx = caller.data(GuestContext);
    const ov = guestOverlapped(caller, ov_ptr);
    const entry = ctx.handles.get(@bitCast(proc_handle)) orelse {
        virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    switch (entry) {
        .child_proc => |cp| cp.waitAsync(ctx.owner(), ov_ptr),
        .host => |h| {
            const wop = virtual_io.WrappedHostOp.create(ctx.alloc, .generic_async, ctx.owner(), ov_ptr) catch {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            pal_bridge.abi().process_wait(wop.headerPtr(), h.token);
            finishWrappedOrSubmit(ctx, wop);
        },
        else => virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_BADF, 0, 0),
    }
}

fn envProcessSignal(caller: *zwasm.Caller, proc_handle: i64, signum: i32) void {
    const ctx = caller.data(GuestContext);
    const entry = ctx.handles.get(@bitCast(proc_handle)) orelse return;
    switch (entry) {
        .child_proc => |cp| cp.signal(@bitCast(signum)),
        .host => |h| pal_bridge.abi().process_signal(h.token, @bitCast(signum)),
        else => {},
    }
}

fn envSignalWait(caller: *zwasm.Caller, ov_ptr: i32, signum: i32) void {
    pal_bridge.abi().signal_wait(guestOverlapped(caller, ov_ptr), @bitCast(signum));
}

fn envTtySetMode(caller: *zwasm.Caller, handle: i64, raw_mode: i32) void {
    const ctx = caller.data(GuestContext);
    const entry = ctx.handles.get(@bitCast(handle)) orelse return;
    switch (entry) {
        .host => |h| pal_bridge.abi().tty_set_mode(h.token, @bitCast(raw_mode)),
        else => {},
    }
}

fn envTtyGetSize(caller: *zwasm.Caller, handle: i64) i32 {
    const ctx = caller.data(GuestContext);
    const entry = ctx.handles.get(@bitCast(handle)) orelse {
        return @bitCast((@as(u32, 80) << 16) | 24);
    };
    return switch (entry) {
        .pty, .pty_child_read, .pty_child_write => |p| @bitCast(p.getSizePacked()),
        .host => |h| @bitCast(pal_bridge.abi().tty_get_size(h.token)),
        else => @bitCast((@as(u32, 80) << 16) | 24),
    };
}

fn envTtySetSize(caller: *zwasm.Caller, handle: i64, cols: i32, rows: i32) i32 {
    const ctx = caller.data(GuestContext);
    const entry = ctx.handles.get(@bitCast(handle)) orelse return @bitCast(pal_abi.ERROR_BADF);
    return switch (entry) {
        .pty, .pty_child_read, .pty_child_write => |p| @bitCast(p.setSize(@bitCast(cols), @bitCast(rows))),
        .host => |h| @bitCast(pal_bridge.abi().tty_set_size(h.token, @bitCast(cols), @bitCast(rows))),
        else => @bitCast(pal_abi.ERROR_NOTTY),
    };
}

fn envFdIsatty(caller: *zwasm.Caller, handle: i32) i32 {
    const ctx = caller.data(GuestContext);
    const h_u32: u32 = @bitCast(handle);
    const entry = ctx.handles.get(h_u32) orelse return 0;
    return switch (entry) {
        .pty, .pty_child_read, .pty_child_write => 1,
        .host => |h| if (h.token <= 2)
            @bitCast(pal_bridge.abi().fd_isatty(@truncate(h.token)))
        else
            @intFromBool(h.is_tty),
        else => 0,
    };
}

fn envSystemInfoWait(caller: *zwasm.Caller, ov_ptr: i32) void {
    pal_bridge.abi().system_info_wait(guestOverlapped(caller, ov_ptr));
}

pub fn pollOneWrappedOp(wop: *virtual_io.WrappedHostOp, ctx: *GuestContext) bool {
    if (!wop.isCompleted()) return false;
    const hdr = &wop.host_ov.header;
    if (wop.abandoned) {
        if (hdr.@"error" == 0) {
            switch (wop.kind) {
                .generic_async => {},
                .single_handle => closeHostHandle(hdr.result_ext),
                .pipe_pair => {
                    closeHostHandle(hdr.result_ext & 0xffff_ffff);
                    closeHostHandle(hdr.result_ext >> 32);
                },
                .host_spawn => {
                    const s = &wop.host_ov;
                    if (s.child_handle != 0) closeHostHandle(s.child_handle);
                    if (s.pty_handle != 0) closeHostHandle(s.pty_handle);
                    if (s.in_handle != 0) closeHostHandle(s.in_handle);
                    if (s.out_handle != 0 and s.out_handle != s.pty_handle) closeHostHandle(s.out_handle);
                    if (s.err_handle != 0) closeHostHandle(s.err_handle);
                },
            }
        }
        return true;
    }

    switch (wop.kind) {
        .generic_async => {
            const ov = wop.owner.overlappedAt(wop.guest_ov_off, pal_abi.Overlapped) orelse return true;
            virtual_io.completeGuestOverlapped(ov, hdr.@"error", hdr.continued, hdr.result_ext);
        },
        .single_handle => {
            const ov = wop.owner.overlappedAt(wop.guest_ov_off, pal_abi.Overlapped) orelse return true;
            if (hdr.@"error" != 0) {
                virtual_io.completeGuestOverlapped(ov, hdr.@"error", hdr.continued, 0);
            } else {
                const gh = ctx.handles.allocOwnedHost(ctx.alloc, hdr.result_ext, false) catch {
                    closeHostHandle(hdr.result_ext);
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    wop.owner.wake();
                    return true;
                };
                virtual_io.completeGuestOverlapped(ov, 0, hdr.continued, gh);
            }
        },
        .pipe_pair => {
            const ov = wop.owner.overlappedAt(wop.guest_ov_off, pal_abi.Overlapped) orelse return true;
            if (hdr.@"error" != 0) {
                virtual_io.completeGuestOverlapped(ov, hdr.@"error", hdr.continued, 0);
            } else {
                const r_tok = hdr.result_ext & 0xffff_ffff;
                const w_tok = hdr.result_ext >> 32;
                const gr = ctx.handles.allocOwnedHost(ctx.alloc, r_tok, false) catch {
                    closeHostHandle(r_tok);
                    closeHostHandle(w_tok);
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    wop.owner.wake();
                    return true;
                };
                const gw = ctx.handles.allocOwnedHost(ctx.alloc, w_tok, false) catch {
                    ctx.handles.close(gr, ctx, closeHostHandle);
                    closeHostHandle(w_tok);
                    virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    wop.owner.wake();
                    return true;
                };
                virtual_io.completeGuestOverlapped(ov, 0, hdr.continued, (gw << 32) | (gr & 0xffff_ffff));
            }
        },
        .host_spawn => {
            const gov = wop.owner.overlappedAt(wop.guest_ov_off, pal_abi.ProcessSpawnOverlapped) orelse return true;
            if (hdr.@"error" != 0) {
                gov.* = .{};
                virtual_io.completeGuestOverlapped(&gov.header, hdr.@"error", hdr.continued, 0);
            } else {
                const src = &wop.host_ov;
                const g_child = if (src.child_handle != 0)
                    (ctx.handles.allocOwnedHost(ctx.alloc, src.child_handle, false) catch 0)
                else
                    0;
                const g_pty = if (src.pty_handle != 0)
                    (ctx.handles.allocOwnedHost(ctx.alloc, src.pty_handle, true) catch 0)
                else
                    0;
                const g_in = if (src.in_handle != 0)
                    (ctx.handles.allocOwnedHost(ctx.alloc, src.in_handle, false) catch 0)
                else
                    0;
                const g_out = if (src.out_handle != 0)
                    (if (src.out_handle == src.pty_handle and g_pty != 0)
                        g_pty
                    else
                        (ctx.handles.allocOwnedHost(ctx.alloc, src.out_handle, false) catch 0))
                else
                    0;
                const g_err = if (src.err_handle != 0)
                    (ctx.handles.allocOwnedHost(ctx.alloc, src.err_handle, false) catch 0)
                else
                    0;
                gov.child_handle = g_child;
                gov.pty_handle = g_pty;
                gov.in_handle = g_in;
                gov.out_handle = g_out;
                gov.err_handle = g_err;
                virtual_io.completeGuestOverlapped(&gov.header, 0, hdr.continued, g_child);
            }
        },
    }
    wop.owner.wake();
    return true;
}

fn envKwHostJitCaps(caller: *zwasm.Caller) i32 {
    const ctx = caller.data(GuestContext);
    return @bitCast(ctx.kw_jit.caps());
}

fn envKwHostJitCompile(caller: *zwasm.Caller, ptr: i32, len: i32, slot: i32, flags: i32) i32 {
    const ctx = caller.data(GuestContext);
    const bytes = guestSlice(caller, ptr, len) orelse return -1;
    return ctx.kw_jit.compile(bytes, @bitCast(slot), @bitCast(flags));
}

fn envKwHostJitFree(caller: *zwasm.Caller, slot: i32) void {
    const ctx = caller.data(GuestContext);
    ctx.kw_jit.free(@bitCast(slot));
}

fn regCtx(linker: *zwasm.Linker, ctx: *GuestContext, name: []const u8, comptime f: anytype) !void {
    try linker.defineFuncCtx("env", name, ctx, @TypeOf(f), f);
}

pub fn registerKwJit(linker: *zwasm.Linker, ctx: *GuestContext) !void {
    try regCtx(linker, ctx, "kw_host_jit_caps", envKwHostJitCaps);
    try regCtx(linker, ctx, "kw_host_jit_compile", envKwHostJitCompile);
    try regCtx(linker, ctx, "kw_host_jit_free", envKwHostJitFree);
}

pub fn registerForContext(linker: *zwasm.Linker, ctx: *GuestContext) !void {
    try regCtx(linker, ctx, "host_panic", envHostPanic);
    try regCtx(linker, ctx, "rusticated_debug", envRusticatedDebug);
    try regCtx(linker, ctx, "process_exit", envProcessExit);
    try regCtx(linker, ctx, "get_time", envGetTime);
    try regCtx(linker, ctx, "get_random", envGetRandom);
    try regCtx(linker, ctx, "get_args", envGetArgs);
    try regCtx(linker, ctx, "get_env", envGetEnv);
    try regCtx(linker, ctx, "get_cwd", envGetCwd);
    try regCtx(linker, ctx, "set_cwd", envSetCwd);
    try regCtx(linker, ctx, "get_platform_info", envGetPlatformInfo);
    try regCtx(linker, ctx, "timer_set", envTimerSet);
    try regCtx(linker, ctx, "cancel", envCancel);
    try regCtx(linker, ctx, "read", envRead);
    try regCtx(linker, ctx, "write", envWrite);
    try regCtx(linker, ctx, "seek", envSeek);
    try regCtx(linker, ctx, "handle_truncate", envHandleTruncate);
    try regCtx(linker, ctx, "handle_close", envHandleClose);
    try regCtx(linker, ctx, "path_open", envPathOpen);
    try regCtx(linker, ctx, "dir_read", envDirRead);
    try regCtx(linker, ctx, "path_stat", envPathStat);
    try regCtx(linker, ctx, "path_link", envPathLink);
    try regCtx(linker, ctx, "path_symlink", envPathSymlink);
    try regCtx(linker, ctx, "path_readlink", envPathReadlink);
    try regCtx(linker, ctx, "path_chmod", envPathChmod);
    try regCtx(linker, ctx, "path_set_times", envPathSetTimes);
    try regCtx(linker, ctx, "path_remove", envPathRemove);
    try regCtx(linker, ctx, "path_mkdir", envPathMkdir);
    try regCtx(linker, ctx, "path_rename", envPathRename);
    try regCtx(linker, ctx, "net_open", envNetOpen);
    try regCtx(linker, ctx, "net_accept", envNetAccept);
    try regCtx(linker, ctx, "net_lookup", envNetLookup);
    try regCtx(linker, ctx, "net_cert_verify", envNetCertVerify);
    try regCtx(linker, ctx, "process_spawn", envProcessSpawn);
    try regCtx(linker, ctx, "process_pipe", envProcessPipe);
    try regCtx(linker, ctx, "process_wait", envProcessWait);
    try regCtx(linker, ctx, "process_signal", envProcessSignal);
    try regCtx(linker, ctx, "signal_wait", envSignalWait);
    try regCtx(linker, ctx, "tty_set_mode", envTtySetMode);
    try regCtx(linker, ctx, "tty_get_size", envTtyGetSize);
    try regCtx(linker, ctx, "tty_set_size", envTtySetSize);
    try regCtx(linker, ctx, "fd_isatty", envFdIsatty);
    try regCtx(linker, ctx, "system_info_wait", envSystemInfoWait);
    try regCtx(linker, ctx, "watch_read", envWatchRead);
    try regCtx(linker, ctx, "mount_open", envMountOpen);
    try regCtx(linker, ctx, "mount_read", envMountRead);
    try regCtx(linker, ctx, "mount_reply", envMountReply);
    try registerKwJit(linker, ctx);
}

// ─── Unit Tests ─────────────────────────────────────────────────────────────

test {
    _ = virtual_io;
}

test "guestSlice validates spans against zwasm caller memory" {
    const RtPtr = @typeInfo(@TypeOf(@as(zwasm.Caller, undefined).rt)).optional.child;
    const Runtime = @typeInfo(RtPtr).pointer.child;
    var memory = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var runtime: Runtime = .{ .alloc = std.testing.allocator, .memory = memory[0..] };
    var caller: zwasm.Caller = .{ .rt = &runtime };

    const SpanCase = struct {
        ptr: i32,
        len: i32,
        valid: bool,
        start: usize = 0,
        length: usize = 0,
    };
    const cases = [_]SpanCase{
        .{ .ptr = 2, .len = 3, .valid = true, .start = 2, .length = 3 },
        .{ .ptr = 12, .len = 4, .valid = true, .start = 12, .length = 4 },
        .{ .ptr = 16, .len = 0, .valid = true, .start = 16 },
        .{ .ptr = -1, .len = 1, .valid = false },
        .{ .ptr = 0, .len = -1, .valid = false },
        .{ .ptr = 15, .len = 2, .valid = false },
        .{ .ptr = 17, .len = 0, .valid = false },
    };

    for (cases) |case| {
        const span = guestSlice(&caller, case.ptr, case.len);
        try std.testing.expectEqual(case.valid, span != null);
        if (span) |bytes| {
            try std.testing.expectEqualSlices(
                u8,
                memory[case.start..][0..case.length],
                bytes,
            );
        }
    }

    runtime.memory = &.{};
    try std.testing.expect(guestSlice(&caller, 0, 0) == null);
}

const TestWasmBuf = struct {
    bytes: [512]u8 = @splat(0),
    len: usize = 0,
    fn put(self: *TestWasmBuf, s: []const u8) void {
        @memcpy(self.bytes[self.len..][0..s.len], s);
        self.len += s.len;
    }
    fn slice(self: *const TestWasmBuf) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn buildKwJitTestHostWasm() TestWasmBuf {
    var b: TestWasmBuf = .{};
    b.put("\x00asm\x01\x00\x00\x00");
    const types_body = [_]u8{
        5,
        0x60, 4, 0x7e, 0x7e, 0x7e, 0x7e, 1, 0x7e,
        0x60, 0, 1, 0x7f,
        0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f,
        0x60, 1, 0x7f, 0,
        0x60, 5, 0x7f, 0x7e, 0x7e, 0x7e, 0x7e, 1, 0x7e,
    };
    b.put(&.{ 1, types_body.len });
    b.put(&types_body);

    const imp_body =
        "\x03" ++
        "\x03env\x10kw_host_jit_caps\x00\x01" ++
        "\x03env\x13kw_host_jit_compile\x00\x02" ++
        "\x03env\x10kw_host_jit_free\x00\x03";
    b.put(&.{ 2, imp_body.len });
    b.put(imp_body);

    const fn_body = [_]u8{ 6, 0, 0, 4, 1, 2, 3 };
    b.put(&.{ 3, fn_body.len });
    b.put(&fn_body);

    const tbl_body = [_]u8{ 1, 0x70, 0x00, 4 };
    b.put(&.{ 4, tbl_body.len });
    b.put(&tbl_body);

    const mem_body = [_]u8{ 1, 0x00, 1 };
    b.put(&.{ 5, mem_body.len });
    b.put(&mem_body);

    const exp_body =
        "\x05" ++
        "\x06memory\x02\x00" ++
        "\x09call_slot\x00\x05" ++
        "\x04caps\x00\x06" ++
        "\x07compile\x00\x07" ++
        "\x04free\x00\x08";
    b.put(&.{ 7, exp_body.len });
    b.put(exp_body);

    const elem_body = [_]u8{ 1, 0, 0x41, 0, 0x0b, 2, 3, 4 };
    b.put(&.{ 9, elem_body.len });
    b.put(&elem_body);

    const body3 = [_]u8{ 0, 0x20, 0, 0x20, 1, 0x7c, 0x42, 0xe8, 0x07, 0x7c, 0x0b };
    const body4 = [_]u8{ 0, 0x42, 0xe3, 0x00, 0x0b };
    const body5 = [_]u8{ 0, 0x20, 1, 0x20, 2, 0x20, 3, 0x20, 4, 0x20, 0, 0x11, 0, 0, 0x0b };
    const body6 = [_]u8{ 0, 0x10, 0, 0x0b };
    const body7 = [_]u8{ 0, 0x20, 0, 0x20, 1, 0x20, 2, 0x20, 3, 0x10, 1, 0x0b };
    const body8 = [_]u8{ 0, 0x20, 0, 0x10, 2, 0x0b };
    const code_len: u8 = 1 +
        (1 + body3.len) + (1 + body4.len) + (1 + body5.len) +
        (1 + body6.len) + (1 + body7.len) + (1 + body8.len);
    b.put(&.{ 10, code_len, 6 });
    b.put(&.{body3.len});
    b.put(&body3);
    b.put(&.{body4.len});
    b.put(&body4);
    b.put(&.{body5.len});
    b.put(&body5);
    b.put(&.{body6.len});
    b.put(&body6);
    b.put(&.{body7.len});
    b.put(&body7);
    b.put(&.{body8.len});
    b.put(&body8);
    return b;
}

fn buildKwJitTestEphemeralWasm(comptime mode: enum { store_and_callback, load_and_add }) TestWasmBuf {
    var b: TestWasmBuf = .{};
    b.put("\x00asm\x01\x00\x00\x00");
    const types_body = [_]u8{ 1, 0x60, 4, 0x7e, 0x7e, 0x7e, 0x7e, 1, 0x7e };
    b.put(&.{ 1, types_body.len });
    b.put(&types_body);

    const imp_body =
        "\x02" ++
        "\x05kwemu\x06memory\x02\x00\x00" ++
        "\x05kwemu\x19__indirect_function_table\x01\x70\x00\x00";
    b.put(&.{ 2, imp_body.len });
    b.put(imp_body);

    put3: {
        b.put(&.{ 3, 2, 1, 0 });
        break :put3;
    }
    b.put(&.{ 7, 5, 1, 1, 'f', 0, 0 });
    b.put(&.{ 9, 7, 1, 0, 0x41, 1, 0x0b, 1, 0 });

    const body = switch (mode) {
        .store_and_callback => [_]u8{
            0,
            0x41, 0, 0x20, 0, 0x37, 3, 0,
            0x20, 0, 0x20, 1, 0x20, 2, 0x20, 3, 0x41, 0, 0x11, 0, 0,
            0x20, 2, 0x7c, 0x0b,
        },
        .load_and_add => [_]u8{
            0,
            0x41, 0, 0x29, 3, 0,
            0x20, 3, 0x7c, 0x0b,
        },
    };
    b.put(&.{ 10, 1 + 1 + body.len, 1, body.len });
    b.put(&body);
    return b;
}

test "kw_host_jit compile, reverse callback, replace, and free lifecycle across two contexts" {
    const alloc = std.testing.allocator;
    var engine = try zwasm.Engine.init(alloc, .{});
    defer engine.deinit();

    const host_buf = buildKwJitTestHostWasm();
    var mod = try engine.compile(host_buf.slice());
    defer mod.deinit();

    const ctx1 = try alloc.create(GuestContext);
    defer alloc.destroy(ctx1);
    ctx1.* = .{ .alloc = alloc };
    ctx1.linker = zwasm.Linker.init(&engine);
    defer ctx1.linker.deinit();
    try registerKwJit(&ctx1.linker, ctx1);
    ctx1.instance = try ctx1.linker.instantiate(&mod, .{ .fuel = .unmetered, .engine = .jit });
    defer ctx1.instance.deinit();
    ctx1.kw_jit.bind(alloc, &ctx1.instance);
    defer ctx1.kw_jit.deinit();

    const ctx2 = try alloc.create(GuestContext);
    defer alloc.destroy(ctx2);
    ctx2.* = .{ .alloc = alloc };
    ctx2.linker = zwasm.Linker.init(&engine);
    defer ctx2.linker.deinit();
    try registerKwJit(&ctx2.linker, ctx2);
    ctx2.instance = try ctx2.linker.instantiate(&mod, .{ .fuel = .unmetered, .engine = .jit });
    defer ctx2.instance.deinit();
    ctx2.kw_jit.bind(alloc, &ctx2.instance);
    defer ctx2.kw_jit.deinit();

    var res1: [1]zwasm.Value = undefined;
    try ctx1.instance.invoke("caps", &.{}, &res1);
    try std.testing.expectEqual(@as(i32, 1 | 2 | 16 | 32), res1[0].i32);

    try ctx1.instance.invoke("call_slot", &.{
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI64(10),
        zwasm.Value.fromI64(20),
        zwasm.Value.fromI64(30),
        zwasm.Value.fromI64(40),
    }, &res1);
    try std.testing.expectEqual(@as(i64, 99), res1[0].i64);

    const eph1_buf = buildKwJitTestEphemeralWasm(.store_and_callback);
    const eph1 = eph1_buf.slice();
    const mem1 = ctx1.instance.memory().?;
    @memcpy(mem1.slice()[1024..][0..eph1.len], eph1);

    try ctx1.instance.invoke("compile", &.{
        zwasm.Value.fromI32(1024),
        zwasm.Value.fromI32(@intCast(eph1.len)),
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI32(1),
    }, &res1);
    try std.testing.expectEqual(@as(i32, 0), res1[0].i32);
    try std.testing.expectEqual(@as(usize, 1), ctx1.kw_jit.activeCount());
    try std.testing.expectEqual(@as(usize, 0), ctx2.kw_jit.activeCount());

    // ctx2 still executes its uncompiled stub (99) independently of ctx1.
    try ctx2.instance.invoke("call_slot", &.{
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI64(10),
        zwasm.Value.fromI64(20),
        zwasm.Value.fromI64(30),
        zwasm.Value.fromI64(40),
    }, &res1);
    try std.testing.expectEqual(@as(i64, 99), res1[0].i64);

    try ctx1.instance.invoke("call_slot", &.{
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI64(10),
        zwasm.Value.fromI64(20),
        zwasm.Value.fromI64(30),
        zwasm.Value.fromI64(40),
    }, &res1);
    try std.testing.expectEqual(@as(i64, 1060), res1[0].i64);
    try std.testing.expectEqual(@as(u64, 10), std.mem.readInt(u64, mem1.slice()[0..8], .little));

    const eph2_buf = buildKwJitTestEphemeralWasm(.load_and_add);
    const eph2 = eph2_buf.slice();
    @memcpy(mem1.slice()[2048..][0..eph2.len], eph2);

    try ctx1.instance.invoke("compile", &.{
        zwasm.Value.fromI32(2048),
        zwasm.Value.fromI32(@intCast(eph2.len)),
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI32(0),
    }, &res1);
    try std.testing.expectEqual(@as(i32, 0), res1[0].i32);

    try ctx1.instance.invoke("call_slot", &.{
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI64(10),
        zwasm.Value.fromI64(20),
        zwasm.Value.fromI64(30),
        zwasm.Value.fromI64(40),
    }, &res1);
    try std.testing.expectEqual(@as(i64, 50), res1[0].i64);

    var empty: [0]zwasm.Value = .{};
    try ctx1.instance.invoke("free", &.{zwasm.Value.fromI32(1)}, &empty);
    try std.testing.expectEqual(@as(usize, 0), ctx1.kw_jit.activeCount());

    try ctx1.instance.invoke("call_slot", &.{
        zwasm.Value.fromI32(1),
        zwasm.Value.fromI64(10),
        zwasm.Value.fromI64(20),
        zwasm.Value.fromI64(30),
        zwasm.Value.fromI64(40),
    }, &res1);
    try std.testing.expectEqual(@as(i64, 99), res1[0].i64);
}
