//! Relocation-free in-process userland mount bridge (`mount_open`, `mount_read`,
//! `mount_reply`) for Hourglass `WasmEnvAdapter`.
//! Allows guests such as Kabibi (`--mount /opt/test:sample.zip`) to serve VFS
//! operations directly over Rusticated `Overlapped` completions without host
//! OS mounts or extra `PalAbiTable` slots.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const linear_slab = @import("../mem/linear_slab.zig");

const MOUNT_HANDLE_BASE: u64 = 0x4000_0000;
const FID_HANDLE_BASE: u64 = 0x5000_0000;

comptime {
    if (@sizeOf(pal_abi.MountRequestHeader) != 40) {
        @compileError("MountRequestHeader must be 40 bytes");
    }
    if (@sizeOf(pal_abi.MountReplyHeader) != 24) {
        @compileError("MountReplyHeader must be 24 bytes");
    }
}

pub fn completeOv(ov: *pal_abi.Overlapped, err: u32, continued: u64, result_ext: u64) void {
    ov.@"error" = err;
    if (continued != 0) ov.continued = continued;
    ov.result_ext = result_ext;
    @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
}

const Waiter = struct {
    ov_off: u32 = 0,
    buf_off: u32 = 0,
    buf_len: u32 = 0,
};

const QueuedReq = struct {
    bytes: []u8,
};

const PendingCaller = struct {
    req_id: u64,
    op: u8,
    ov_off: u32 = 0,
    out_off: u32 = 0,
    out_len: u32 = 0,
    mount_handle: u64,
    open_handle: u64 = 0,
    is_positional: bool = false,
    host_ov: ?*pal_abi.Overlapped = null,
    host_out: ?[*]u8 = null,
};

pub const OpenHandle = struct {
    handle: u64,
    mount_handle: u64,
    fid: u64,
    kind: u32,
    offset: u64 = 0,
};

pub const UserMount = struct {
    handle: u64 = 0,
    prefix: []u8 = &.{},
    flags: u32 = 0,
    closed: bool = false,
    waiter: ?Waiter = null,
    queue: arena_mod.PalVec(QueuedReq) = .{},
    pending: arena_mod.PalVec(PendingCaller) = .{},
    next_req_id: u64 = 1,

    fn deinit(self: *UserMount, arena: *arena_mod.PalArena) void {
        for (self.queue.items) |q| arena.freeSlice(q.bytes);
        self.queue.deinit(arena);
        self.pending.deinit(arena);
        arena.freeSlice(self.prefix);
        self.prefix = &.{};
    }

    fn deliverOrQueue(self: *UserMount, arena: *arena_mod.PalArena, slab: *linear_slab.LinearSlab, frame: []u8) bool {
        if (self.waiter) |w| {
            self.waiter = null;
            const ov_bytes = slab.slice(w.ov_off, @sizeOf(pal_abi.Overlapped)) orelse {
                arena.freeSlice(frame);
                return false;
            };
            const ov: *pal_abi.Overlapped = @ptrCast(@alignCast(ov_bytes.ptr));
            if (frame.len > w.buf_len) {
                completeOv(ov, pal_abi.ERROR_MSGSIZE, 0, frame.len);
                arena.freeSlice(frame);
                return false;
            }
            const dst = slab.slice(w.buf_off, frame.len) orelse {
                completeOv(ov, pal_abi.ERROR_INVALID, 0, 0);
                arena.freeSlice(frame);
                return false;
            };
            @memcpy(dst, frame);
            completeOv(ov, 0, 0, frame.len);
            arena.freeSlice(frame);
            return true;
        }
        if (!self.queue.append(arena, .{ .bytes = frame })) {
            arena.freeSlice(frame);
            return false;
        }
        return true;
    }
};

pub const UserMountTable = struct {
    mounts: arena_mod.PalVec(*UserMount) = .{},
    open_handles: arena_mod.PalVec(OpenHandle) = .{},
    next_mount_handle: u64 = MOUNT_HANDLE_BASE + 1,
    next_fid_handle: u64 = FID_HANDLE_BASE + 1,
    did_complete: bool = false,

    pub fn deinit(self: *UserMountTable, arena: *arena_mod.PalArena) void {
        for (self.mounts.items) |m| {
            m.deinit(arena);
            arena.destroy(m);
        }
        self.mounts.deinit(arena);
        self.open_handles.deinit(arena);
    }

    pub fn mountOpen(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        ov: *pal_abi.Overlapped,
        raw_prefix: []const u8,
        flags: u32,
    ) void {
        if (raw_prefix.len == 0) {
            completeOv(ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        const m = arena.create(UserMount) orelse {
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const dup = arena.allocSlice(u8, raw_prefix.len) orelse {
            arena.destroy(m);
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        @memcpy(dup, raw_prefix);
        const h = self.next_mount_handle;
        self.next_mount_handle += 1;
        m.* = .{
            .handle = h,
            .prefix = dup,
            .flags = flags,
        };
        if (!self.mounts.append(arena, m)) {
            m.deinit(arena);
            arena.destroy(m);
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }
        completeOv(ov, 0, 0, h);
    }

    pub fn findByHandle(self: *UserMountTable, handle: u64) ?*UserMount {
        if (handle < MOUNT_HANDLE_BASE or handle >= FID_HANDLE_BASE) return null;
        for (self.mounts.items) |m| {
            if (m.handle == handle and !m.closed) return m;
        }
        return null;
    }

    pub fn findOpenHandle(self: *UserMountTable, handle: u64) ?*OpenHandle {
        if (handle < FID_HANDLE_BASE) return null;
        for (self.open_handles.items) |*oh| {
            if (oh.handle == handle) return oh;
        }
        return null;
    }

    /// Matches absolute POSIX-style paths against registered mount prefixes (longest prefix wins).
    pub fn findForPath(self: *UserMountTable, path: []const u8) ?struct { mount: *UserMount, rel: []const u8 } {
        var best: ?*UserMount = null;
        var best_len: usize = 0;
        for (self.mounts.items) |m| {
            if (m.closed) continue;
            const p = m.prefix;
            if (p.len > path.len) continue;
            if (!std.mem.eql(u8, path[0..p.len], p)) continue;
            const is_boundary = (p.len == path.len) or (p[p.len - 1] == '/') or (path[p.len] == '/');
            if (is_boundary and p.len >= best_len) {
                best = m;
                best_len = p.len;
            }
        }
        const hit = best orelse return null;
        var rel = path[hit.prefix.len..];
        while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
        return .{ .mount = hit, .rel = rel };
    }

    pub fn mountRead(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        slab: *linear_slab.LinearSlab,
        ov_off: u32,
        handle: u64,
        buf_off: u32,
        buf_len: u32,
    ) void {
        const ov_bytes = slab.slice(ov_off, @sizeOf(pal_abi.Overlapped)) orelse return;
        const ov: *pal_abi.Overlapped = @ptrCast(@alignCast(ov_bytes.ptr));
        const m = self.findByHandle(handle) orelse {
            completeOv(ov, pal_abi.ERROR_BADF, 0, 0);
            return;
        };
        if (m.queue.items.len > 0) {
            const first = m.queue.items[0];
            if (first.bytes.len > buf_len) {
                completeOv(ov, pal_abi.ERROR_MSGSIZE, 0, first.bytes.len);
                return;
            }
            const dst = slab.slice(buf_off, first.bytes.len) orelse {
                completeOv(ov, pal_abi.ERROR_INVALID, 0, 0);
                return;
            };
            @memcpy(dst, first.bytes);
            arena.freeSlice(first.bytes);
            for (1..m.queue.items.len) |i| {
                m.queue.items[i - 1] = m.queue.items[i];
            }
            m.queue.items.len -= 1;
            completeOv(ov, 0, 0, dst.len);
            return;
        }
        m.waiter = .{ .ov_off = ov_off, .buf_off = buf_off, .buf_len = buf_len };
    }

    pub fn sendRequest(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        slab: *linear_slab.LinearSlab,
        m: *UserMount,
        op: u8,
        fid: u64,
        offset: u64,
        flags: u32,
        max_len: u32,
        payload: []const u8,
        caller_ov_off: u32,
        out_off: u32,
        out_len: u32,
    ) void {
        self.sendRequestForHandle(arena, slab, m, op, fid, 0, false, offset, flags, max_len, payload, caller_ov_off, out_off, out_len);
    }

    pub fn sendRequestForHandle(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        slab: *linear_slab.LinearSlab,
        m: *UserMount,
        op: u8,
        fid: u64,
        open_handle: u64,
        is_positional: bool,
        offset: u64,
        flags: u32,
        max_len: u32,
        payload: []const u8,
        caller_ov_off: u32,
        out_off: u32,
        out_len: u32,
    ) void {
        const req_id = m.next_req_id;
        m.next_req_id += 1;

        const frame_len = @sizeOf(pal_abi.MountRequestHeader) + payload.len;
        const frame = arena.allocSlice(u8, frame_len) orelse {
            if (slab.slice(caller_ov_off, @sizeOf(pal_abi.Overlapped))) |ob| {
                completeOv(@ptrCast(@alignCast(ob.ptr)), pal_abi.ERROR_NOMEM, 0, 0);
            }
            return;
        };
        const hdr: *pal_abi.MountRequestHeader = @ptrCast(@alignCast(frame.ptr));
        hdr.* = .{
            .req_id = req_id,
            .fid = fid,
            .offset = offset,
            .flags = flags,
            .max_len = max_len,
            .payload_len = @intCast(payload.len),
            .op = op,
        };
        if (payload.len > 0) {
            @memcpy(frame[@sizeOf(pal_abi.MountRequestHeader)..], payload);
        }

        if (op != pal_abi.MOUNT_OP_CLOSE) {
            if (!m.pending.append(arena, .{
                .req_id = req_id,
                .op = op,
                .ov_off = caller_ov_off,
                .out_off = out_off,
                .out_len = out_len,
                .mount_handle = m.handle,
                .open_handle = open_handle,
                .is_positional = is_positional,
            })) {
                arena.freeSlice(frame);
                if (slab.slice(caller_ov_off, @sizeOf(pal_abi.Overlapped))) |ob| {
                    completeOv(@ptrCast(@alignCast(ob.ptr)), pal_abi.ERROR_NOMEM, 0, 0);
                }
                return;
            }
        }
            if (m.deliverOrQueue(arena, slab, frame)) {
                self.did_complete = true;
            }
    }

    /// Sends an async userland mount request on behalf of an in-process host
    /// caller (`ChildProcManager` / `LinuxGuest`) whose `Overlapped` and output
    /// buffer live in host memory rather than the root WASM `LinearSlab`.
    pub fn sendHostRequest(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        slab: *linear_slab.LinearSlab,
        m: *UserMount,
        op: u8,
        fid: u64,
        open_handle: u64,
        offset: u64,
        flags: u32,
        max_len: u32,
        payload: []const u8,
        host_ov: ?*pal_abi.Overlapped,
        host_out: ?[*]u8,
        out_len: u32,
    ) void {
        const req_id = m.next_req_id;
        m.next_req_id += 1;

        const frame_len = @sizeOf(pal_abi.MountRequestHeader) + payload.len;
        const frame = arena.allocSlice(u8, frame_len) orelse {
            if (host_ov) |ov| completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const hdr: *pal_abi.MountRequestHeader = @ptrCast(@alignCast(frame.ptr));
        hdr.* = .{
            .req_id = req_id,
            .fid = fid,
            .offset = offset,
            .flags = flags,
            .max_len = max_len,
            .payload_len = @intCast(payload.len),
            .op = op,
        };
        if (payload.len > 0) {
            @memcpy(frame[@sizeOf(pal_abi.MountRequestHeader)..], payload);
        }

        if (op != pal_abi.MOUNT_OP_CLOSE) {
            if (!m.pending.append(arena, .{
                .req_id = req_id,
                .op = op,
                .out_len = out_len,
                .mount_handle = m.handle,
                .open_handle = open_handle,
                .host_ov = host_ov,
                .host_out = host_out,
            })) {
                arena.freeSlice(frame);
                if (host_ov) |ov| completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            }
        }
        if (m.deliverOrQueue(arena, slab, frame)) {
            self.did_complete = true;
        }
    }

    pub fn mountReply(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        slab: *linear_slab.LinearSlab,
        reply_ov: *pal_abi.Overlapped,
        handle: u64,
        buf: []const u8,
    ) void {
        const m = self.findByHandle(handle) orelse {
            completeOv(reply_ov, pal_abi.ERROR_BADF, 0, 0);
            return;
        };
        if (buf.len < @sizeOf(pal_abi.MountReplyHeader)) {
            completeOv(reply_ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        var hdr_copy: pal_abi.MountReplyHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr_copy), buf[0..@sizeOf(pal_abi.MountReplyHeader)]);
        const payload = buf[@sizeOf(pal_abi.MountReplyHeader)..];
        const copy_len = @min(payload.len, hdr_copy.payload_len);

        var found_idx: ?usize = null;
        for (m.pending.items, 0..) |p, i| {
            if (p.req_id == hdr_copy.req_id) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse {
            completeOv(reply_ov, 0, 0, 0);
            return;
        };
        const pc = m.pending.items[idx];
        // Swap-remove pending entry.
        const last = m.pending.items.len - 1;
        m.pending.items[idx] = m.pending.items[last];
        m.pending.items.len = last;

        const caller_ov: *pal_abi.Overlapped = if (pc.host_ov) |hov| hov else blk_ov: {
            const caller_ov_bytes = slab.slice(pc.ov_off, @sizeOf(pal_abi.Overlapped)) orelse {
                completeOv(reply_ov, 0, 0, 0);
                return;
            };
            break :blk_ov @ptrCast(@alignCast(caller_ov_bytes.ptr));
        };

        if (hdr_copy.@"error" != 0) {
            completeOv(caller_ov, hdr_copy.@"error", 0, 0);
            completeOv(reply_ov, 0, 0, 0);
            self.did_complete = true;
            return;
        }

        if (pc.op == pal_abi.MOUNT_OP_OPEN) {
            const h = self.next_fid_handle;
            self.next_fid_handle += 1;
            const kind: u32 = if (copy_len >= 4)
                std.mem.readInt(u32, payload[0..4], .little)
            else
                pal_abi.STAT_KIND_FILE;
            const fid: u64 = hdr_copy.aux;
            if (!self.open_handles.append(arena, .{
                .handle = h,
                .mount_handle = m.handle,
                .fid = fid,
                .kind = kind,
                .offset = 0,
            })) {
                completeOv(caller_ov, pal_abi.ERROR_NOMEM, 0, 0);
                completeOv(reply_ov, 0, 0, 0);
                self.did_complete = true;
                return;
            }
            completeOv(caller_ov, 0, 0, h);
        } else if (pc.op == pal_abi.MOUNT_OP_STAT) {
            if (copy_len < @sizeOf(pal_abi.AbiStat) or pc.out_len < @sizeOf(pal_abi.AbiStat)) {
                completeOv(caller_ov, pal_abi.ERROR_IO, 0, 0);
            } else if (pc.host_out) |ho| {
                @memcpy(ho[0..@sizeOf(pal_abi.AbiStat)], payload[0..@sizeOf(pal_abi.AbiStat)]);
                completeOv(caller_ov, 0, 0, 0);
            } else if (slab.slice(pc.out_off, @sizeOf(pal_abi.AbiStat))) |dst| {
                @memcpy(dst, payload[0..@sizeOf(pal_abi.AbiStat)]);
                completeOv(caller_ov, 0, 0, 0);
            } else {
                completeOv(caller_ov, pal_abi.ERROR_INVALID, 0, 0);
            }
        } else if (pc.op == pal_abi.MOUNT_OP_READDIR) {
            const n = @min(copy_len, pc.out_len);
            if (n > 0) {
                if (pc.host_out) |ho| {
                    @memcpy(ho[0..n], payload[0..n]);
                } else if (slab.slice(pc.out_off, n)) |dst| {
                    @memcpy(dst, payload[0..n]);
                }
            }
            if (self.findOpenHandle(pc.open_handle)) |oh| {
                if (hdr_copy.aux > oh.offset) oh.offset = hdr_copy.aux;
            }
            completeOv(caller_ov, 0, hdr_copy.aux, n);
        } else if (pc.op == pal_abi.MOUNT_OP_READ) {
            const n = @min(copy_len, pc.out_len);
            if (n > 0) {
                if (pc.host_out) |ho| {
                    @memcpy(ho[0..n], payload[0..n]);
                } else if (slab.slice(pc.out_off, n)) |dst| {
                    @memcpy(dst, payload[0..n]);
                }
            }
            if (!pc.is_positional) {
                if (self.findOpenHandle(pc.open_handle)) |oh| {
                    oh.offset += n;
                }
            }
            completeOv(caller_ov, 0, 0, n);
        } else {
            if (copy_len > 0 and pc.out_len > 0) {
                const n = @min(copy_len, pc.out_len);
                if (pc.host_out) |ho| {
                    @memcpy(ho[0..n], payload[0..n]);
                } else if (slab.slice(pc.out_off, n)) |dst| {
                    @memcpy(dst, payload[0..n]);
                }
            }
            const res_ext: u64 = if (pc.op == pal_abi.MOUNT_OP_READLINK)
                @min(copy_len, pc.out_len)
            else
                hdr_copy.aux;
            completeOv(caller_ov, 0, 0, res_ext);
        }

        completeOv(reply_ov, 0, 0, 0);
        self.did_complete = true;
    }

    pub fn closeHandle(self: *UserMountTable, arena: *arena_mod.PalArena, slab: *linear_slab.LinearSlab, handle: u64) bool {
        if (handle >= FID_HANDLE_BASE) {
            for (self.open_handles.items, 0..) |oh, i| {
                if (oh.handle == handle) {
                    if (self.findByHandle(oh.mount_handle)) |m| {
                        self.sendRequest(arena, slab, m, pal_abi.MOUNT_OP_CLOSE, oh.fid, 0, 0, 0, &.{}, 0, 0, 0);
                    }
                    const last = self.open_handles.items.len - 1;
                    self.open_handles.items[i] = self.open_handles.items[last];
                    self.open_handles.items.len = last;
                    return true;
                }
            }
            return true;
        }
        if (handle >= MOUNT_HANDLE_BASE) {
            if (self.findByHandle(handle)) |m| {
                m.closed = true;
                if (m.waiter) |w| {
                    m.waiter = null;
                    if (slab.slice(w.ov_off, @sizeOf(pal_abi.Overlapped))) |ob| {
                        completeOv(@ptrCast(@alignCast(ob.ptr)), pal_abi.ERROR_CANCELED, 0, 0);
                    }
                }
            }
            return true;
        }
        return false;
    }

    pub fn cancelOp(self: *UserMountTable, slab: *linear_slab.LinearSlab, ov_off: u32) bool {
        for (self.mounts.items) |m| {
            if (m.waiter) |w| {
                if (w.ov_off == ov_off) {
                    m.waiter = null;
                    if (slab.slice(w.ov_off, @sizeOf(pal_abi.Overlapped))) |ob| {
                        completeOv(@ptrCast(@alignCast(ob.ptr)), pal_abi.ERROR_CANCELED, 0, 0);
                    }
                    return true;
                }
            }
        }
        return false;
    }
};

test "UserMountTable registers mount, delivers queued request, and routes reply" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var slab = linear_slab.LinearSlab.init(linear_slab.TestSlabBacking.vtable(), 1, 1).?;
    defer slab.deinit();

    var tbl: UserMountTable = .{};
    defer tbl.deinit(&arena);

    const mount_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(slab.slice(0, 24).?.ptr));
    tbl.mountOpen(&arena, mount_ov, "/opt/test", pal_abi.MOUNT_FLAG_READONLY);
    try std.testing.expectEqual(@as(u32, 0), mount_ov.@"error");
    try std.testing.expect((mount_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    const mh = mount_ov.result_ext;

    // Guest reads from /opt/test/hello.txt -> queues request onto mount.
    const hit = tbl.findForPath("/opt/test/hello.txt").?;
    try std.testing.expectEqualStrings("hello.txt", hit.rel);

    tbl.sendRequest(&arena, &slab, hit.mount, pal_abi.MOUNT_OP_OPEN, 0, 0, 0, 0, hit.rel, 64, 0, 0);
    // Server polls mount_read into offset 256.
    tbl.mountRead(&arena, &slab, 128, mh, 256, 512);
    const read_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(slab.slice(128, 24).?.ptr));
    try std.testing.expectEqual(@as(u32, pal_abi.FLAG_COMPLETED), read_ov.flags);
    try std.testing.expectEqual(@as(u64, 40 + 9), read_ov.result_ext);

    // Server replies with fid = 7 in aux and kind = FILE (1) in 4-byte payload.
    var reply_buf: [28]u8 = undefined;
    const rh: *pal_abi.MountReplyHeader = @ptrCast(@alignCast(&reply_buf));
    rh.* = .{ .req_id = 1, .aux = 7, .@"error" = 0, .payload_len = 4 };
    std.mem.writeInt(u32, reply_buf[24..28], pal_abi.STAT_KIND_FILE, .little);
    const rep_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(slab.slice(192, 24).?.ptr));
    tbl.mountReply(&arena, &slab, rep_ov, mh, &reply_buf);

    const open_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(slab.slice(64, 24).?.ptr));
    try std.testing.expectEqual(@as(u32, pal_abi.FLAG_COMPLETED), open_ov.flags);
    try std.testing.expect(open_ov.result_ext >= FID_HANDLE_BASE);
}
