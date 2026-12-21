const std = @import("std");
const pal_abi = @import("pal_abi");

comptime {
    if (@sizeOf(pal_abi.MountRequestHeader) != 40) {
        @compileError("MountRequestHeader must be 40 bytes");
    }
    if (@sizeOf(pal_abi.MountReplyHeader) != 24) {
        @compileError("MountReplyHeader must be 24 bytes");
    }
}

pub const GuestBridge = struct {
    ptr: *anyopaque,
    mem_slice_fn: *const fn (*anyopaque) ?[]u8,
    wake_fn: *const fn (*anyopaque) void,

    pub fn memSlice(self: GuestBridge) ?[]u8 {
        return self.mem_slice_fn(self.ptr);
    }

    pub fn wake(self: GuestBridge) void {
        self.wake_fn(self.ptr);
    }

    pub fn sliceAt(self: GuestBridge, off: i32, len: i32) ?[]u8 {
        if (off < 0 or len < 0) return null;
        const mem = self.memSlice() orelse return null;
        const start: usize = @intCast(off);
        const count: usize = @intCast(len);
        const end = std.math.add(usize, start, count) catch return null;
        if (end > mem.len) return null;
        return mem[start..end];
    }

    pub fn overlappedAt(self: GuestBridge, off: i32) ?*pal_abi.Overlapped {
        const sl = self.sliceAt(off, @sizeOf(pal_abi.Overlapped)) orelse return null;
        return @ptrCast(@alignCast(sl.ptr));
    }
};

fn completeOverlapped(ov: *pal_abi.Overlapped, err: u32, continued: u64, result_ext: u64) void {
    ov.@"error" = err;
    ov.continued = continued;
    ov.result_ext = result_ext;
    @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
}

pub const QueuedRequest = struct {
    frame: []u8,
};

pub const Waiter = struct {
    owner: GuestBridge,
    ov_off: i32,
    buf_ptr: i32,
    buf_len: i32,
};

pub const PendingOpKind = enum {
    stat,
    open,
    read,
    readdir,
    readlink,
    write,
    truncate,
    mkdir,
    remove,
    rename,
};

pub const PendingCaller = struct {
    req_id: u64,
    kind: PendingOpKind,
    owner: GuestBridge,
    ov_off: i32,
    out_ptr: i32 = 0,
    out_len: i32 = 0,
    open_file: ?*OpenUserFile = null,
    open_dir: ?*OpenUserDir = null,
    is_positional: bool = false,
    alloc_open_handle: ?AllocOpenHandleFn = null,
};

pub const AllocOpenHandleFn = *const fn (
    caller_ptr: *anyopaque,
    server: *UserMountServer,
    fid: u64,
    kind: u32,
) error{OutOfMemory}!u64;

pub const OpenUserFile = struct {
    alloc: std.mem.Allocator,
    server: *UserMountServer,
    fid: u64,
    offset: u64 = 0,
    refs: u32 = 1,

    pub fn create(alloc: std.mem.Allocator, server: *UserMountServer, fid: u64) !*OpenUserFile {
        const f = try alloc.create(OpenUserFile);
        server.addRef();
        f.* = .{
            .alloc = alloc,
            .server = server,
            .fid = fid,
            .offset = 0,
            .refs = 1,
        };
        return f;
    }

    pub fn addRef(self: *OpenUserFile) void {
        self.refs += 1;
    }

    pub fn releaseRef(self: *OpenUserFile) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            self.server.sendClose(self.fid);
            const srv = self.server;
            const a = self.alloc;
            a.destroy(self);
            srv.releaseRef();
        }
    }
};

pub const OpenUserDir = struct {
    alloc: std.mem.Allocator,
    server: *UserMountServer,
    fid: u64,
    offset: u64 = 0,
    refs: u32 = 1,

    pub fn create(alloc: std.mem.Allocator, server: *UserMountServer, fid: u64) !*OpenUserDir {
        const d = try alloc.create(OpenUserDir);
        server.addRef();
        d.* = .{
            .alloc = alloc,
            .server = server,
            .fid = fid,
            .offset = 0,
            .refs = 1,
        };
        return d;
    }

    pub fn addRef(self: *OpenUserDir) void {
        self.refs += 1;
    }

    pub fn releaseRef(self: *OpenUserDir) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            self.server.sendClose(self.fid);
            const srv = self.server;
            const a = self.alloc;
            a.destroy(self);
            srv.releaseRef();
        }
    }
};

pub const UserMountServer = struct {
    alloc: std.mem.Allocator,
    refs: u32 = 1,
    mount_path: []u8,
    readonly: bool,
    closed: bool = false,
    next_req_id: u64 = 1,
    req_queue: std.ArrayListUnmanaged(QueuedRequest) = .empty,
    waiters: std.ArrayListUnmanaged(Waiter) = .empty,
    pending: std.ArrayListUnmanaged(PendingCaller) = .empty,

    pub fn create(alloc: std.mem.Allocator, mount_path: []const u8, readonly: bool) !*UserMountServer {
        const path_dup = try alloc.dupe(u8, mount_path);
        errdefer alloc.free(path_dup);
        const srv = try alloc.create(UserMountServer);
        srv.* = .{
            .alloc = alloc,
            .mount_path = path_dup,
            .readonly = readonly,
        };
        return srv;
    }

    pub fn addRef(self: *UserMountServer) void {
        self.refs += 1;
    }

    pub fn releaseRef(self: *UserMountServer) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            for (self.req_queue.items) |q| self.alloc.free(q.frame);
            self.req_queue.deinit(self.alloc);
            self.waiters.deinit(self.alloc);
            self.pending.deinit(self.alloc);
            self.alloc.free(self.mount_path);
            self.alloc.destroy(self);
        }
    }

    pub fn close(self: *UserMountServer) void {
        if (self.closed) return;
        self.closed = true;

        for (self.req_queue.items) |q| self.alloc.free(q.frame);
        self.req_queue.clearRetainingCapacity();

        while (self.waiters.items.len > 0) {
            const w = self.waiters.orderedRemove(0);
            if (w.owner.overlappedAt(w.ov_off)) |ov| {
                completeOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                w.owner.wake();
            }
        }

        while (self.pending.items.len > 0) {
            const p = self.pending.orderedRemove(0);
            if (p.open_file) |f| f.releaseRef();
            if (p.open_dir) |d| d.releaseRef();
            if (p.owner.overlappedAt(p.ov_off)) |ov| {
                completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
                p.owner.wake();
            }
        }
    }

    fn buildRequestFrame(
        self: *UserMountServer,
        req_id: u64,
        op: u8,
        flags: u32,
        fid: u64,
        offset: u64,
        max_len: u32,
        payload: []const u8,
    ) ![]u8 {
        const hdr_len = @sizeOf(pal_abi.MountRequestHeader);
        const frame = try self.alloc.alloc(u8, hdr_len + payload.len);
        var hdr: pal_abi.MountRequestHeader = .{
            .req_id = req_id,
            .fid = fid,
            .offset = offset,
            .flags = flags,
            .max_len = max_len,
            .payload_len = @intCast(payload.len),
            .op = op,
        };
        @memcpy(frame[0..hdr_len], std.mem.asBytes(&hdr));
        if (payload.len > 0) {
            @memcpy(frame[hdr_len..], payload);
        }
        return frame;
    }

    pub fn sendClose(self: *UserMountServer, fid: u64) void {
        if (self.closed) return;
        const req_id = self.next_req_id;
        self.next_req_id += 1;
        const frame = self.buildRequestFrame(req_id, pal_abi.MOUNT_OP_CLOSE, 0, fid, 0, 0, &.{}) catch return;
        self.req_queue.append(self.alloc, .{ .frame = frame }) catch {
            self.alloc.free(frame);
            return;
        };
        self.pumpWaiters();
    }

    pub fn submitRequest(
        self: *UserMountServer,
        op: u8,
        flags: u32,
        fid: u64,
        offset: u64,
        max_len: u32,
        payload: []const u8,
        pending_opt: PendingCaller,
    ) !u64 {
        if (self.closed) {
            if (pending_opt.owner.overlappedAt(pending_opt.ov_off)) |ov| {
                completeOverlapped(ov, pal_abi.ERROR_NOENT, 0, 0);
            }
            return 0;
        }
        if (self.readonly and isWriteOp(op)) {
            if (pending_opt.owner.overlappedAt(pending_opt.ov_off)) |ov| {
                completeOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            }
            return 0;
        }

        const req_id = self.next_req_id;
        self.next_req_id += 1;

        var p = pending_opt;
        p.req_id = req_id;
        if (p.open_file) |f| f.addRef();
        if (p.open_dir) |d| d.addRef();

        try self.pending.append(self.alloc, p);
        errdefer {
            _ = self.pending.pop();
            if (p.open_file) |f| f.releaseRef();
            if (p.open_dir) |d| d.releaseRef();
        }

        const frame = try self.buildRequestFrame(req_id, op, flags, fid, offset, max_len, payload);
        errdefer self.alloc.free(frame);
        try self.req_queue.append(self.alloc, .{ .frame = frame });

        self.pumpWaiters();
        return req_id;
    }

    pub fn readAsync(self: *UserMountServer, owner: GuestBridge, ov_off: i32, buf_ptr: i32, buf_len: i32) !void {
        const ov = owner.overlappedAt(ov_off) orelse return;
        if (owner.sliceAt(buf_ptr, buf_len) == null) {
            completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        if (self.closed) {
            completeOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
            return;
        }
        try self.waiters.append(self.alloc, .{
            .owner = owner,
            .ov_off = ov_off,
            .buf_ptr = buf_ptr,
            .buf_len = buf_len,
        });
        self.pumpWaiters();
    }

    fn pumpWaiters(self: *UserMountServer) void {
        while (self.waiters.items.len > 0 and self.req_queue.items.len > 0) {
            const w = self.waiters.orderedRemove(0);
            const ov = w.owner.overlappedAt(w.ov_off) orelse continue;
            const dst = w.owner.sliceAt(w.buf_ptr, w.buf_len) orelse {
                completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                w.owner.wake();
                continue;
            };
            const head_len = self.req_queue.items[0].frame.len;
            if (dst.len < head_len) {
                completeOverlapped(ov, pal_abi.ERROR_MSGSIZE, head_len, 0);
                w.owner.wake();
                continue;
            }
            const item = self.req_queue.orderedRemove(0);
            defer self.alloc.free(item.frame);
            @memcpy(dst[0..head_len], item.frame);
            completeOverlapped(ov, 0, 0, head_len);
            w.owner.wake();
        }
    }

    pub fn reply(self: *UserMountServer, buf: []const u8, alloc_open_handle: ?AllocOpenHandleFn) u32 {
        if (self.closed) return pal_abi.ERROR_BADF;
        const hdr_len = @sizeOf(pal_abi.MountReplyHeader);
        if (buf.len < hdr_len) return pal_abi.ERROR_INVALID;

        var hdr: pal_abi.MountReplyHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), buf[0..hdr_len]);
        const expected = std.math.add(usize, hdr_len, hdr.payload_len) catch return pal_abi.ERROR_INVALID;
        if (buf.len != expected) return pal_abi.ERROR_INVALID;
        const payload = buf[hdr_len..expected];

        const idx = self.findPending(hdr.req_id) orelse {
            return 0;
        };
        const p = self.pending.orderedRemove(idx);
        defer {
            if (p.open_file) |f| f.releaseRef();
            if (p.open_dir) |d| d.releaseRef();
        }

        const ov = p.owner.overlappedAt(p.ov_off) orelse return 0;
        if (hdr.@"error" != 0) {
            completeOverlapped(ov, hdr.@"error", hdr.aux, 0);
            p.owner.wake();
            return 0;
        }

        switch (p.kind) {
            .stat => {
                const dst = p.owner.sliceAt(p.out_ptr, p.out_len) orelse {
                    completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                if (payload.len < @sizeOf(pal_abi.AbiStat) or dst.len < @sizeOf(pal_abi.AbiStat)) {
                    completeOverlapped(ov, pal_abi.ERROR_IO, 0, 0);
                    p.owner.wake();
                    return 0;
                }
                @memcpy(dst[0..@sizeOf(pal_abi.AbiStat)], payload[0..@sizeOf(pal_abi.AbiStat)]);
                completeOverlapped(ov, 0, 0, 0);
            },
            .open => {
                const alloc_fn = p.alloc_open_handle orelse alloc_open_handle orelse {
                    completeOverlapped(ov, pal_abi.ERROR_IO, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                const kind: u32 = if (payload.len >= 4)
                    std.mem.readInt(u32, payload[0..4], .little)
                else
                    pal_abi.STAT_KIND_FILE;
                const gh = alloc_fn(p.owner.ptr, self, hdr.aux, kind) catch {
                    self.sendClose(hdr.aux);
                    completeOverlapped(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                completeOverlapped(ov, 0, 0, gh);
            },
            .read => {
                const dst = p.owner.sliceAt(p.out_ptr, p.out_len) orelse {
                    completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                const n = @min(dst.len, payload.len);
                if (n > 0) @memcpy(dst[0..n], payload[0..n]);
                if (!p.is_positional) {
                    if (p.open_file) |f| f.offset += n;
                }
                completeOverlapped(ov, 0, 0, n);
            },
            .readdir => {
                const dst = p.owner.sliceAt(p.out_ptr, p.out_len) orelse {
                    completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                const n = @min(dst.len, payload.len);
                if (n > 0) @memcpy(dst[0..n], payload[0..n]);
                if (p.open_dir) |d| {
                    if (hdr.aux > d.offset) d.offset = hdr.aux;
                }
                completeOverlapped(ov, 0, hdr.aux, n);
            },
            .readlink => {
                const dst = p.owner.sliceAt(p.out_ptr, p.out_len) orelse {
                    completeOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
                    p.owner.wake();
                    return 0;
                };
                const n = @min(dst.len, payload.len);
                if (n > 0) @memcpy(dst[0..n], payload[0..n]);
                completeOverlapped(ov, 0, 0, payload.len);
            },
            .write => {
                if (!p.is_positional) {
                    if (p.open_file) |f| f.offset += hdr.aux;
                }
                completeOverlapped(ov, 0, 0, hdr.aux);
            },
            .truncate, .mkdir, .remove, .rename => {
                completeOverlapped(ov, 0, hdr.aux, 0);
            },
        }
        p.owner.wake();
        return 0;
    }

    pub fn cancelOp(self: *UserMountServer, owner_ptr: *anyopaque, ov_off: i32) bool {
        for (self.waiters.items, 0..) |w, i| {
            if (w.owner.ptr == owner_ptr and w.ov_off == ov_off) {
                const removed = self.waiters.orderedRemove(i);
                if (removed.owner.overlappedAt(removed.ov_off)) |ov| {
                    completeOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
                return true;
            }
        }
        for (self.pending.items, 0..) |p, i| {
            if (p.owner.ptr == owner_ptr and p.ov_off == ov_off) {
                const removed = self.pending.orderedRemove(i);
                if (removed.open_file) |f| f.releaseRef();
                if (removed.open_dir) |d| d.releaseRef();
                if (removed.owner.overlappedAt(removed.ov_off)) |ov| {
                    completeOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
                return true;
            }
        }
        return false;
    }

    fn findPending(self: *const UserMountServer, req_id: u64) ?usize {
        for (self.pending.items, 0..) |p, i| {
            if (p.req_id == req_id) return i;
        }
        return null;
    }
};

pub fn isWriteOp(op: u8) bool {
    return switch (op) {
        pal_abi.MOUNT_OP_WRITE,
        pal_abi.MOUNT_OP_TRUNCATE,
        pal_abi.MOUNT_OP_MKDIR,
        pal_abi.MOUNT_OP_REMOVE,
        pal_abi.MOUNT_OP_RENAME,
        => true,
        else => false,
    };
}

// ─── Unit Tests ─────────────────────────────────────────────────────────────

const MockGuest = struct {
    mem: [4096]u8 = @splat(0),
    wakes: usize = 0,
    last_handle: u64 = 10,

    fn memSliceFn(ptr: *anyopaque) ?[]u8 {
        const self: *MockGuest = @ptrCast(@alignCast(ptr));
        return &self.mem;
    }

    fn wakeFn(ptr: *anyopaque) void {
        const self: *MockGuest = @ptrCast(@alignCast(ptr));
        self.wakes += 1;
    }

    fn bridge(self: *MockGuest) GuestBridge {
        return .{
            .ptr = self,
            .mem_slice_fn = memSliceFn,
            .wake_fn = wakeFn,
        };
    }

    fn ovAt(self: *MockGuest, off: i32) *pal_abi.Overlapped {
        return self.bridge().overlappedAt(off).?;
    }
};

fn buildReply(alloc: std.mem.Allocator, req_id: u64, err: u32, aux: u64, payload: []const u8) ![]u8 {
    const hdr_len = @sizeOf(pal_abi.MountReplyHeader);
    const out = try alloc.alloc(u8, hdr_len + payload.len);
    const hdr: pal_abi.MountReplyHeader = .{
        .req_id = req_id,
        .aux = aux,
        .@"error" = err,
        .payload_len = @intCast(payload.len),
    };
    @memcpy(out[0..hdr_len], std.mem.asBytes(&hdr));
    if (payload.len > 0) @memcpy(out[hdr_len..], payload);
    return out;
}

fn mockAllocOpenHandle(caller_ptr: *anyopaque, _: *UserMountServer, fid: u64, _: u32) error{OutOfMemory}!u64 {
    const g: *MockGuest = @ptrCast(@alignCast(caller_ptr));
    g.last_handle += 1;
    return g.last_handle + fid;
}

test "user mount round-trip stat/open/read/close and EMSGSIZE preservation" {
    const alloc = std.testing.allocator;
    var server_guest: MockGuest = .{};
    var caller_guest: MockGuest = .{};

    const srv = try UserMountServer.create(alloc, "/mnt/test", true);
    defer srv.releaseRef();

    const req_id = try srv.submitRequest(
        pal_abi.MOUNT_OP_STAT,
        0,
        0,
        0,
        0,
        "README.md",
        .{
            .req_id = 0,
            .kind = .stat,
            .owner = caller_guest.bridge(),
            .ov_off = 0,
            .out_ptr = 128,
            .out_len = @sizeOf(pal_abi.AbiStat),
        },
    );
    try std.testing.expect(req_id != 0);

    try srv.readAsync(server_guest.bridge(), 0, 256, 16);
    const short_ov = server_guest.ovAt(0);
    try std.testing.expect((short_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(pal_abi.ERROR_MSGSIZE, short_ov.@"error");
    try std.testing.expectEqual(@as(u64, @sizeOf(pal_abi.MountRequestHeader) + "README.md".len), short_ov.continued);

    server_guest.ovAt(0).* = .{};
    try srv.readAsync(server_guest.bridge(), 0, 256, 256);
    const read_ov = server_guest.ovAt(0);
    try std.testing.expectEqual(@as(u32, 0), read_ov.@"error");
    try std.testing.expectEqual(@as(u64, @sizeOf(pal_abi.MountRequestHeader) + "README.md".len), read_ov.result_ext);

    var hdr: pal_abi.MountRequestHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr), server_guest.mem[256..][0..@sizeOf(pal_abi.MountRequestHeader)]);
    try std.testing.expectEqual(req_id, hdr.req_id);
    try std.testing.expectEqual(pal_abi.MOUNT_OP_STAT, hdr.op);
    try std.testing.expectEqualStrings("README.md", server_guest.mem[256 + @sizeOf(pal_abi.MountRequestHeader) ..][0..hdr.payload_len]);

    var st: pal_abi.AbiStat = .{ .kind = pal_abi.STAT_KIND_FILE, .size = 42, .mode = 0o644 };
    const stat_reply = try buildReply(alloc, req_id, 0, 0, std.mem.asBytes(&st));
    defer alloc.free(stat_reply);
    try std.testing.expectEqual(@as(u32, 0), srv.reply(stat_reply, null));
    try std.testing.expectEqual(@as(u32, 0), caller_guest.ovAt(0).@"error");
    try std.testing.expect((caller_guest.ovAt(0).flags & pal_abi.FLAG_COMPLETED) != 0);

    var got_st: pal_abi.AbiStat = undefined;
    @memcpy(std.mem.asBytes(&got_st), caller_guest.mem[128..][0..@sizeOf(pal_abi.AbiStat)]);
    try std.testing.expectEqual(@as(u64, 42), got_st.size);
    try std.testing.expectEqual(pal_abi.STAT_KIND_FILE, got_st.kind);

    caller_guest.ovAt(0).* = .{};
    const open_id = try srv.submitRequest(
        pal_abi.MOUNT_OP_OPEN,
        0,
        0,
        0,
        0,
        "README.md",
        .{
            .req_id = 0,
            .kind = .open,
            .owner = caller_guest.bridge(),
            .ov_off = 0,
        },
    );
    var kind_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &kind_bytes, pal_abi.STAT_KIND_FILE, .little);
    const open_reply = try buildReply(alloc, open_id, 0, 7, &kind_bytes);
    defer alloc.free(open_reply);
    try std.testing.expectEqual(@as(u32, 0), srv.reply(open_reply, mockAllocOpenHandle));
    try std.testing.expectEqual(@as(u64, 18), caller_guest.ovAt(0).result_ext);

    server_guest.ovAt(0).* = .{};
    try srv.readAsync(server_guest.bridge(), 0, 256, 256);
    const uf = try OpenUserFile.create(alloc, srv, 7);
    uf.releaseRef();
    server_guest.ovAt(0).* = .{};
    try srv.readAsync(server_guest.bridge(), 0, 256, 256);
    @memcpy(std.mem.asBytes(&hdr), server_guest.mem[256..][0..@sizeOf(pal_abi.MountRequestHeader)]);
    try std.testing.expectEqual(pal_abi.MOUNT_OP_CLOSE, hdr.op);
    try std.testing.expectEqual(@as(u64, 7), hdr.fid);
}

test "user mount readonly rejects write ops and cancel ignores late reply" {
    const alloc = std.testing.allocator;
    var caller: MockGuest = .{};
    var waiter: MockGuest = .{};

    const srv = try UserMountServer.create(alloc, "/mnt/ro", true);
    defer srv.releaseRef();

    const w_id = try srv.submitRequest(
        pal_abi.MOUNT_OP_MKDIR,
        0o755,
        0,
        0,
        0,
        "newdir",
        .{
            .req_id = 0,
            .kind = .mkdir,
            .owner = caller.bridge(),
            .ov_off = 0,
        },
    );
    try std.testing.expectEqual(@as(u64, 0), w_id);
    try std.testing.expectEqual(pal_abi.ERROR_ROFS, caller.ovAt(0).@"error");

    caller.ovAt(0).* = .{};
    const r_id = try srv.submitRequest(
        pal_abi.MOUNT_OP_READ,
        0,
        1,
        0,
        16,
        &.{},
        .{
            .req_id = 0,
            .kind = .read,
            .owner = caller.bridge(),
            .ov_off = 0,
            .out_ptr = 128,
            .out_len = 16,
        },
    );
    try std.testing.expect(r_id != 0);
    try std.testing.expect(srv.cancelOp(caller.bridge().ptr, 0));
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, caller.ovAt(0).@"error");

    const late_reply = try buildReply(alloc, r_id, 0, 0, "hello");
    defer alloc.free(late_reply);
    try std.testing.expectEqual(@as(u32, 0), srv.reply(late_reply, null));
    try std.testing.expectEqual(@as(u8, 0), caller.mem[128]);

    caller.ovAt(0).* = .{};
    _ = try srv.submitRequest(
        pal_abi.MOUNT_OP_STAT,
        0,
        0,
        0,
        0,
        "x",
        .{
            .req_id = 0,
            .kind = .stat,
            .owner = caller.bridge(),
            .ov_off = 0,
            .out_ptr = 128,
            .out_len = @sizeOf(pal_abi.AbiStat),
        },
    );
    srv.close();
    try std.testing.expectEqual(pal_abi.ERROR_NOENT, caller.ovAt(0).@"error");

    waiter.ovAt(0).* = .{};
    try srv.readAsync(waiter.bridge(), 0, 256, 256);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, waiter.ovAt(0).@"error");
}
