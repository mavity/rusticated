const std = @import("std");
const pal_abi = @import("pal_abi");
const guest_memory = @import("guest_memory.zig");
const mount_fs = @import("mount_fs.zig");
const mount_user = @import("mount_user.zig");

pub const GuestOwner = struct {
    ptr: *anyopaque,
    mem_slice_fn: *const fn (*anyopaque) ?[]u8,
    wake_fn: *const fn (*anyopaque) void,

    pub fn memSlice(self: GuestOwner) ?[]u8 {
        return self.mem_slice_fn(self.ptr);
    }

    pub fn wake(self: GuestOwner) void {
        self.wake_fn(self.ptr);
    }

    pub fn overlappedAt(self: GuestOwner, off: i32, comptime T: type) ?*T {
        const mem = self.memSlice() orelse return null;
        const sl = guest_memory.slice(mem, off, @sizeOf(T)) orelse return null;
        return @ptrCast(@alignCast(sl.ptr));
    }

    pub fn sliceAt(self: GuestOwner, ptr: i32, len: i32) ?[]u8 {
        const mem = self.memSlice() orelse return null;
        return guest_memory.slice(mem, ptr, len);
    }
};

pub fn completeGuestOverlapped(ov: *pal_abi.Overlapped, err: u32, continued: u64, result_ext: u64) void {
    ov.@"error" = err;
    ov.continued = continued;
    ov.result_ext = result_ext;
    @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
}

pub const HostRef = struct {
    alloc: std.mem.Allocator,
    refs: u32 = 1,
    token: u64,

    pub fn create(alloc: std.mem.Allocator, token: u64) !*HostRef {
        const hr = try alloc.create(HostRef);
        hr.* = .{ .alloc = alloc, .refs = 1, .token = token };
        return hr;
    }

    pub fn addRef(self: *HostRef) void {
        self.refs += 1;
    }

    pub fn release(self: *HostRef, close_host_fn: ?*const fn (u64) void) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            const tok = self.token;
            self.alloc.destroy(self);
            if (close_host_fn) |cf| cf(tok);
        }
    }
};

pub const HostHandle = struct {
    token: u64,
    owned: bool = true,
    is_tty: bool = false,
    ref: ?*HostRef = null,
};

pub const PendingPipeOp = struct {
    owner: GuestOwner,
    ov_off: i32,
    buf_ptr: i32,
    buf_len: i32,
    offset: usize = 0,
};

pub const VirtualPipe = struct {
    pub const cap: usize = 65536;

    alloc: std.mem.Allocator,
    buf: [cap]u8 = undefined,
    read_pos: usize = 0,
    write_pos: usize = 0,
    len: usize = 0,
    read_refs: u32 = 0,
    write_refs: u32 = 0,
    read_closed: bool = false,
    write_closed: bool = false,
    pending_reads: std.ArrayListUnmanaged(PendingPipeOp) = .empty,
    pending_writes: std.ArrayListUnmanaged(PendingPipeOp) = .empty,

    pub fn create(alloc: std.mem.Allocator) !*VirtualPipe {
        const p = try alloc.create(VirtualPipe);
        p.* = .{ .alloc = alloc };
        return p;
    }

    fn maybeDestroy(self: *VirtualPipe) void {
        if (self.read_refs == 0 and self.write_refs == 0 and
            self.pending_reads.items.len == 0 and self.pending_writes.items.len == 0)
        {
            const a = self.alloc;
            self.pending_reads.deinit(a);
            self.pending_writes.deinit(a);
            a.destroy(self);
        }
    }

    pub fn addReadRef(self: *VirtualPipe) void {
        self.read_refs += 1;
        self.read_closed = false;
    }

    pub fn addWriteRef(self: *VirtualPipe) void {
        self.write_refs += 1;
        self.write_closed = false;
    }

    pub fn releaseReadRef(self: *VirtualPipe) void {
        if (self.read_refs > 0) self.read_refs -= 1;
        if (self.read_refs == 0) {
            self.read_closed = true;
            _ = self.pump();
        }
        self.maybeDestroy();
    }

    pub fn releaseWriteRef(self: *VirtualPipe) void {
        if (self.write_refs > 0) self.write_refs -= 1;
        if (self.write_refs == 0) {
            self.write_closed = true;
            _ = self.pump();
        }
        self.maybeDestroy();
    }

    fn writeRing(self: *VirtualPipe, src: []const u8) usize {
        const avail = cap - self.len;
        const n = @min(avail, src.len);
        if (n == 0) return 0;
        const first = @min(n, cap - self.write_pos);
        @memcpy(self.buf[self.write_pos..][0..first], src[0..first]);
        if (n > first) {
            @memcpy(self.buf[0 .. n - first], src[first..n]);
        }
        self.write_pos = (self.write_pos + n) % cap;
        self.len += n;
        return n;
    }

    fn readRing(self: *VirtualPipe, dst: []u8) usize {
        const n = @min(self.len, dst.len);
        if (n == 0) return 0;
        const first = @min(n, cap - self.read_pos);
        @memcpy(dst[0..first], self.buf[self.read_pos..][0..first]);
        if (n > first) {
            @memcpy(dst[first..n], self.buf[0 .. n - first]);
        }
        self.read_pos = (self.read_pos + n) % cap;
        self.len -= n;
        return n;
    }

    pub fn readAsync(self: *VirtualPipe, owner: GuestOwner, ov_off: i32, buf_ptr: i32, buf_len: i32) !bool {
        const ov = owner.overlappedAt(ov_off, pal_abi.Overlapped) orelse return false;
        const dst = owner.sliceAt(buf_ptr, buf_len) orelse {
            completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
            return true;
        };
        if (dst.len == 0) {
            completeGuestOverlapped(ov, 0, 0, 0);
            return true;
        }
        try self.pending_reads.append(self.alloc, .{
            .owner = owner,
            .ov_off = ov_off,
            .buf_ptr = buf_ptr,
            .buf_len = buf_len,
        });
        return self.pump();
    }

    pub fn writeAsync(self: *VirtualPipe, owner: GuestOwner, ov_off: i32, buf_ptr: i32, buf_len: i32) !bool {
        const ov = owner.overlappedAt(ov_off, pal_abi.Overlapped) orelse return false;
        const src = owner.sliceAt(buf_ptr, buf_len) orelse {
            completeGuestOverlapped(ov, pal_abi.ERROR_INVALID, 0, 0);
            return true;
        };
        if (self.read_closed) {
            completeGuestOverlapped(ov, pal_abi.ERROR_PIPE, 0, 0);
            return true;
        }
        if (src.len == 0) {
            completeGuestOverlapped(ov, 0, 0, 0);
            return true;
        }
        try self.pending_writes.append(self.alloc, .{
            .owner = owner,
            .ov_off = ov_off,
            .buf_ptr = buf_ptr,
            .buf_len = buf_len,
        });
        return self.pump();
    }

    pub fn pump(self: *VirtualPipe) bool {
        var progress = false;

        // 1. Drain pending writes into ring buffer.
        while (self.pending_writes.items.len > 0) {
            if (self.read_closed) {
                const w = self.pending_writes.orderedRemove(0);
                if (w.owner.overlappedAt(w.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_PIPE, 0, 0);
                    w.owner.wake();
                }
                progress = true;
                continue;
            }
            const w = &self.pending_writes.items[0];
            const src = w.owner.sliceAt(w.buf_ptr, w.buf_len) orelse {
                const dropped = self.pending_writes.orderedRemove(0);
                _ = dropped;
                progress = true;
                continue;
            };
            const rem = src[w.offset..];
            const written = self.writeRing(rem);
            if (written == 0) break;
            w.offset += written;
            progress = true;
            if (w.offset >= src.len) {
                const done = self.pending_writes.orderedRemove(0);
                if (done.owner.overlappedAt(done.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, 0, 0, src.len);
                    done.owner.wake();
                }
            }
        }

        // 2. Drain ring buffer into pending reads.
        while (self.pending_reads.items.len > 0) {
            const r = &self.pending_reads.items[0];
            const dst = r.owner.sliceAt(r.buf_ptr, r.buf_len) orelse {
                _ = self.pending_reads.orderedRemove(0);
                progress = true;
                continue;
            };
            const got = self.readRing(dst);
            if (got > 0) {
                const done = self.pending_reads.orderedRemove(0);
                if (done.owner.overlappedAt(done.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, 0, 0, got);
                    done.owner.wake();
                }
                progress = true;
                continue;
            }
            if (self.write_closed) {
                const done = self.pending_reads.orderedRemove(0);
                if (done.owner.overlappedAt(done.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, 0, 0, 0);
                    done.owner.wake();
                }
                progress = true;
                continue;
            }
            break;
        }

        // 3. If readers opened space, pull more from pending writes.
        while (self.pending_writes.items.len > 0 and self.len < cap and !self.read_closed) {
            const w = &self.pending_writes.items[0];
            const src = w.owner.sliceAt(w.buf_ptr, w.buf_len) orelse {
                _ = self.pending_writes.orderedRemove(0);
                progress = true;
                continue;
            };
            const written = self.writeRing(src[w.offset..]);
            if (written == 0) break;
            w.offset += written;
            progress = true;
            if (w.offset >= src.len) {
                const done = self.pending_writes.orderedRemove(0);
                if (done.owner.overlappedAt(done.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, 0, 0, src.len);
                    done.owner.wake();
                }
            }
        }

        return progress;
    }

    pub fn cancelOp(self: *VirtualPipe, owner_ptr: *anyopaque, ov_off: i32) bool {
        for (self.pending_reads.items, 0..) |op, i| {
            if (op.owner.ptr == owner_ptr and op.ov_off == ov_off) {
                const removed = self.pending_reads.orderedRemove(i);
                if (removed.owner.overlappedAt(removed.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
                return true;
            }
        }
        for (self.pending_writes.items, 0..) |op, i| {
            if (op.owner.ptr == owner_ptr and op.ov_off == ov_off) {
                const removed = self.pending_writes.orderedRemove(i);
                if (removed.owner.overlappedAt(removed.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
                return true;
            }
        }
        return false;
    }

    pub fn purgeOwner(self: *VirtualPipe, owner_ptr: *anyopaque) void {
        var i: usize = self.pending_reads.items.len;
        while (i > 0) {
            i -= 1;
            if (self.pending_reads.items[i].owner.ptr == owner_ptr) {
                const removed = self.pending_reads.orderedRemove(i);
                if (removed.owner.overlappedAt(removed.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
            }
        }
        i = self.pending_writes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.pending_writes.items[i].owner.ptr == owner_ptr) {
                const removed = self.pending_writes.orderedRemove(i);
                if (removed.owner.overlappedAt(removed.ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    removed.owner.wake();
                }
            }
        }
    }
};

pub const VirtualPty = struct {
    alloc: std.mem.Allocator,
    parent_to_child: *VirtualPipe,
    child_to_parent: *VirtualPipe,
    cols: u32 = 80,
    rows: u32 = 24,
    refs: u32 = 0,

    pub fn create(alloc: std.mem.Allocator, cols: u32, rows: u32) !*VirtualPty {
        const p2c = try VirtualPipe.create(alloc);
        errdefer p2c.maybeDestroy();
        const c2p = try VirtualPipe.create(alloc);
        errdefer c2p.maybeDestroy();

        const pty = try alloc.create(VirtualPty);
        pty.* = .{
            .alloc = alloc,
            .parent_to_child = p2c,
            .child_to_parent = c2p,
            .cols = if (cols == 0) 80 else cols,
            .rows = if (rows == 0) 24 else rows,
            .refs = 1,
        };
        // Parent end reads child_to_parent and writes parent_to_child.
        p2c.addWriteRef();
        c2p.addReadRef();
        return pty;
    }

    pub fn addRef(self: *VirtualPty) void {
        self.refs += 1;
    }

    pub fn releaseRef(self: *VirtualPty) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            self.parent_to_child.releaseWriteRef();
            self.child_to_parent.releaseReadRef();
            self.alloc.destroy(self);
        }
    }

    pub fn getSizePacked(self: *const VirtualPty) u32 {
        return (self.cols << 16) | (self.rows & 0xffff);
    }

    pub fn setSize(self: *VirtualPty, cols: u32, rows: u32) u32 {
        if (cols == 0 or rows == 0 or cols > 32767 or rows > 32767) {
            return pal_abi.ERROR_INVALID;
        }
        self.cols = cols;
        self.rows = rows;
        return 0;
    }
};

pub const ChildProc = struct {
    alloc: std.mem.Allocator,
    refs: u32 = 1,
    exited: bool = false,
    exit_code: i32 = 0,
    waiter_owner: ?GuestOwner = null,
    waiter_ov_off: i32 = 0,
    target_ptr: ?*anyopaque = null,
    signal_fn: ?*const fn (*anyopaque, u32) void = null,
    pty: ?*VirtualPty = null,

    pub fn create(
        alloc: std.mem.Allocator,
        target_ptr: *anyopaque,
        signal_fn: *const fn (*anyopaque, u32) void,
        pty: ?*VirtualPty,
    ) !*ChildProc {
        const cp = try alloc.create(ChildProc);
        cp.* = .{
            .alloc = alloc,
            .target_ptr = target_ptr,
            .signal_fn = signal_fn,
            .pty = pty,
        };
        if (pty) |p| p.addRef();
        return cp;
    }

    pub fn addRef(self: *ChildProc) void {
        self.refs += 1;
    }

    pub fn releaseRef(self: *ChildProc) void {
        if (self.refs > 0) self.refs -= 1;
        if (self.refs == 0) {
            if (self.pty) |p| p.releaseRef();
            self.alloc.destroy(self);
        }
    }

    pub fn waitAsync(self: *ChildProc, owner: GuestOwner, ov_off: i32) void {
        const ov = owner.overlappedAt(ov_off, pal_abi.Overlapped) orelse return;
        if (self.exited) {
            const code_u32: u32 = @bitCast(self.exit_code);
            completeGuestOverlapped(ov, 0, 0, code_u32);
            owner.wake();
            return;
        }
        self.waiter_owner = owner;
        self.waiter_ov_off = ov_off;
    }

    pub fn markExited(self: *ChildProc, exit_code: i32) bool {
        if (self.exited) return false;
        self.exited = true;
        self.exit_code = exit_code;
        self.target_ptr = null;
        if (self.waiter_owner) |owner| {
            self.waiter_owner = null;
            if (owner.overlappedAt(self.waiter_ov_off, pal_abi.Overlapped)) |ov| {
                const code_u32: u32 = @bitCast(exit_code);
                completeGuestOverlapped(ov, 0, 0, code_u32);
                owner.wake();
                return true;
            }
        }
        return false;
    }

    pub fn signal(self: *ChildProc, signum: u32) void {
        if (self.exited) return;
        if (self.target_ptr) |tp| {
            if (self.signal_fn) |sf| sf(tp, signum);
        }
    }

    pub fn cancelWaiter(self: *ChildProc, owner_ptr: *anyopaque, ov_off: i32) bool {
        if (self.waiter_owner) |owner| {
            if (owner.ptr == owner_ptr and self.waiter_ov_off == ov_off) {
                self.waiter_owner = null;
                if (owner.overlappedAt(ov_off, pal_abi.Overlapped)) |ov| {
                    completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                    owner.wake();
                }
                return true;
            }
        }
        return false;
    }

    pub fn purgeOwner(self: *ChildProc, owner_ptr: *anyopaque) void {
        if (self.waiter_owner) |owner| {
            if (owner.ptr == owner_ptr) self.waiter_owner = null;
        }
    }
};

pub const PtyEndpoint = struct {
    pty: *VirtualPty,
    is_child_side: bool,
    is_read_end: bool,
};

pub const HandleEntry = union(enum) {
    free,
    host: HostHandle,
    pipe_read: *VirtualPipe,
    pipe_write: *VirtualPipe,
    pty: *VirtualPty,
    pty_child_read: *VirtualPty,
    pty_child_write: *VirtualPty,
    child_proc: *ChildProc,
    mem_file: *mount_fs.OpenMemFile,
    mem_dir: *mount_fs.OpenMemDir,
    mount_server: *mount_user.UserMountServer,
    user_file: *mount_user.OpenUserFile,
    user_dir: *mount_user.OpenUserDir,
    null_stream,
};

pub const HandleTable = struct {
    entries: std.ArrayListUnmanaged(HandleEntry) = .empty,

    pub fn initRoot(alloc: std.mem.Allocator) !HandleTable {
        var ht: HandleTable = .{};
        try ht.entries.appendSlice(alloc, &.{
            .{ .host = .{ .token = 0, .owned = false, .is_tty = true } },
            .{ .host = .{ .token = 1, .owned = false, .is_tty = true } },
            .{ .host = .{ .token = 2, .owned = false, .is_tty = true } },
        });
        return ht;
    }

    pub fn initEmptyStdio(alloc: std.mem.Allocator) !HandleTable {
        var ht: HandleTable = .{};
        try ht.entries.appendSlice(alloc, &.{ .null_stream, .null_stream, .null_stream });
        return ht;
    }

    pub fn deinit(self: *HandleTable, alloc: std.mem.Allocator, owner_ptr: *anyopaque, close_host_fn: ?*const fn (u64) void) void {
        for (self.entries.items) |*e| {
            releaseEntry(e, owner_ptr, close_host_fn);
        }
        self.entries.deinit(alloc);
        self.entries = .empty;
    }

    pub fn allocEntry(self: *HandleTable, alloc: std.mem.Allocator, entry: HandleEntry) !u64 {
        for (self.entries.items[3..], 3..) |*slot, idx| {
            if (slot.* == .free) {
                slot.* = entry;
                return @intCast(idx);
            }
        }
        const idx = self.entries.items.len;
        try self.entries.append(alloc, entry);
        return @intCast(idx);
    }

    pub fn allocOwnedHost(self: *HandleTable, alloc: std.mem.Allocator, token: u64, is_tty: bool) !u64 {
        const hr = try HostRef.create(alloc, token);
        errdefer alloc.destroy(hr);
        return self.allocEntry(alloc, .{
            .host = .{ .token = token, .owned = true, .is_tty = is_tty, .ref = hr },
        });
    }

    pub fn setFixed(self: *HandleTable, idx: usize, entry: HandleEntry, owner_ptr: *anyopaque, close_host_fn: ?*const fn (u64) void) void {
        if (idx >= self.entries.items.len) return;
        releaseEntry(&self.entries.items[idx], owner_ptr, close_host_fn);
        self.entries.items[idx] = entry;
    }

    pub fn get(self: *const HandleTable, handle: u64) ?HandleEntry {
        if (handle >= self.entries.items.len) return null;
        const e = self.entries.items[@intCast(handle)];
        if (e == .free) return null;
        return e;
    }

    pub fn close(self: *HandleTable, handle: u64, owner_ptr: *anyopaque, close_host_fn: ?*const fn (u64) void) void {
        if (handle >= self.entries.items.len) return;
        releaseEntry(&self.entries.items[@intCast(handle)], owner_ptr, close_host_fn);
    }

    pub fn cloneForChild(entry: HandleEntry) HandleEntry {
        return switch (entry) {
            .free => .free,
            .host => |h| blk: {
                if (h.ref) |hr| {
                    hr.addRef();
                    break :blk .{ .host = .{ .token = h.token, .owned = true, .is_tty = h.is_tty, .ref = hr } };
                }
                break :blk .{ .host = .{ .token = h.token, .owned = false, .is_tty = h.is_tty } };
            },
            .pipe_read => |p| blk: {
                p.addReadRef();
                break :blk .{ .pipe_read = p };
            },
            .pipe_write => |p| blk: {
                p.addWriteRef();
                break :blk .{ .pipe_write = p };
            },
            .pty => |p| blk: {
                p.addRef();
                break :blk .{ .pty = p };
            },
            .pty_child_read => |p| blk: {
                p.addRef();
                p.parent_to_child.addReadRef();
                break :blk .{ .pty_child_read = p };
            },
            .pty_child_write => |p| blk: {
                p.addRef();
                p.child_to_parent.addWriteRef();
                break :blk .{ .pty_child_write = p };
            },
            .child_proc => |c| blk: {
                c.addRef();
                break :blk .{ .child_proc = c };
            },
            .mem_file => |mf| blk: {
                const dup = mf.alloc.create(mount_fs.OpenMemFile) catch break :blk .null_stream;
                dup.* = .{ .alloc = mf.alloc, .data = mf.data, .offset = mf.offset };
                break :blk .{ .mem_file = dup };
            },
            .mem_dir => .null_stream,
            .mount_server => .null_stream,
            .user_file => |uf| blk: {
                uf.addRef();
                break :blk .{ .user_file = uf };
            },
            .user_dir => |ud| blk: {
                ud.addRef();
                break :blk .{ .user_dir = ud };
            },
            .null_stream => .null_stream,
        };
    }

    fn releaseEntry(slot: *HandleEntry, owner_ptr: *anyopaque, close_host_fn: ?*const fn (u64) void) void {
        const prev = slot.*;
        slot.* = .free;
        switch (prev) {
            .free, .null_stream => {},
            .mem_file => |mf| mf.deinit(),
            .mem_dir => |md| md.deinit(),
            .mount_server => |srv| {
                srv.close();
                srv.releaseRef();
            },
            .user_file => |uf| uf.releaseRef(),
            .user_dir => |ud| ud.releaseRef(),
            .host => |h| {
                if (h.ref) |hr| {
                    hr.release(close_host_fn);
                } else if (h.owned) {
                    if (close_host_fn) |cf| cf(h.token);
                }
            },
            .pipe_read => |p| {
                p.purgeOwner(owner_ptr);
                p.releaseReadRef();
            },
            .pipe_write => |p| {
                p.purgeOwner(owner_ptr);
                p.releaseWriteRef();
            },
            .pty => |p| {
                p.child_to_parent.purgeOwner(owner_ptr);
                p.parent_to_child.purgeOwner(owner_ptr);
                p.releaseRef();
            },
            .pty_child_read => |p| {
                p.parent_to_child.purgeOwner(owner_ptr);
                p.parent_to_child.releaseReadRef();
                p.releaseRef();
            },
            .pty_child_write => |p| {
                p.child_to_parent.purgeOwner(owner_ptr);
                p.child_to_parent.releaseWriteRef();
                p.releaseRef();
            },
            .child_proc => |c| {
                c.purgeOwner(owner_ptr);
                c.releaseRef();
            },
        }
    }

    pub fn cancelOp(self: *HandleTable, owner_ptr: *anyopaque, ov_off: i32) bool {
        for (self.entries.items) |entry| {
            switch (entry) {
                .pipe_read => |p| if (p.cancelOp(owner_ptr, ov_off)) return true,
                .pipe_write => |p| if (p.cancelOp(owner_ptr, ov_off)) return true,
                .pty => |p| {
                    if (p.child_to_parent.cancelOp(owner_ptr, ov_off)) return true;
                    if (p.parent_to_child.cancelOp(owner_ptr, ov_off)) return true;
                },
                .pty_child_read => |p| if (p.parent_to_child.cancelOp(owner_ptr, ov_off)) return true,
                .pty_child_write => |p| if (p.child_to_parent.cancelOp(owner_ptr, ov_off)) return true,
                .child_proc => |c| if (c.cancelWaiter(owner_ptr, ov_off)) return true,
                .mount_server => |srv| if (srv.cancelOp(owner_ptr, ov_off)) return true,
                .user_file => |uf| if (uf.server.cancelOp(owner_ptr, ov_off)) return true,
                .user_dir => |ud| if (ud.server.cancelOp(owner_ptr, ov_off)) return true,
                .free, .host, .null_stream, .mem_file, .mem_dir => {},
            }
        }
        return false;
    }
};

pub const WrappedOpKind = enum {
    single_handle,
    pipe_pair,
    host_spawn,
    generic_async,
};

pub const WrappedHostOp = struct {
    kind: WrappedOpKind,
    owner: GuestOwner,
    guest_ov_off: i32,
    abandoned: bool = false,
    owned_buf1: []u8 = &.{},
    owned_buf2: []u8 = &.{},
    host_ov: pal_abi.ProcessSpawnOverlapped = .{},

    pub fn create(alloc: std.mem.Allocator, kind: WrappedOpKind, owner: GuestOwner, guest_ov_off: i32) !*WrappedHostOp {
        const op = try alloc.create(WrappedHostOp);
        op.* = .{
            .kind = kind,
            .owner = owner,
            .guest_ov_off = guest_ov_off,
        };
        return op;
    }

    pub fn destroy(self: *WrappedHostOp, alloc: std.mem.Allocator) void {
        if (self.owned_buf1.len > 0) alloc.free(self.owned_buf1);
        if (self.owned_buf2.len > 0) alloc.free(self.owned_buf2);
        alloc.destroy(self);
    }

    pub fn headerPtr(self: *WrappedHostOp) *pal_abi.Overlapped {
        return &self.host_ov.header;
    }

    pub fn isCompleted(self: *const WrappedHostOp) bool {
        return (@atomicLoad(u32, &self.host_ov.header.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0;
    }
};

// ─── Unit Tests ─────────────────────────────────────────────────────────────

const MockGuest = struct {
    mem: [4096]u8 = @splat(0),
    wakes: usize = 0,

    fn memSliceFn(ptr: *anyopaque) ?[]u8 {
        const self: *MockGuest = @ptrCast(@alignCast(ptr));
        return &self.mem;
    }

    fn wakeFn(ptr: *anyopaque) void {
        const self: *MockGuest = @ptrCast(@alignCast(ptr));
        self.wakes += 1;
    }

    fn owner(self: *MockGuest) GuestOwner {
        return .{
            .ptr = self,
            .mem_slice_fn = memSliceFn,
            .wake_fn = wakeFn,
        };
    }
};

test "VirtualPipe async read/write, backpressure, and EOF on close" {
    const alloc = std.testing.allocator;
    var parent: MockGuest = .{};
    var child: MockGuest = .{};

    const pipe = try VirtualPipe.create(alloc);
    pipe.addReadRef();
    pipe.addWriteRef();

    var p_ht = try HandleTable.initRoot(alloc);
    defer p_ht.deinit(alloc, &parent, null);
    var c_ht = try HandleTable.initEmptyStdio(alloc);
    defer c_ht.deinit(alloc, &child, null);

    const p_read = try p_ht.allocEntry(alloc, .{ .pipe_read = pipe });
    c_ht.setFixed(1, .{ .pipe_write = pipe }, &child, null);

    // Parent starts read at ov=0, buf=256..288 before child writes.
    _ = try pipe.readAsync(parent.owner(), 0, 256, 32);
    const p_ov = parent.owner().overlappedAt(0, pal_abi.Overlapped).?;
    try std.testing.expectEqual(@as(u32, 0), p_ov.flags);

    // Child writes "hello" at ov=0, buf=512..517.
    @memcpy(child.mem[512..517], "hello");
    _ = try pipe.writeAsync(child.owner(), 0, 512, 5);
    const c_ov = child.owner().overlappedAt(0, pal_abi.Overlapped).?;
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, c_ov.flags);
    try std.testing.expectEqual(@as(u64, 5), c_ov.result_ext);

    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, p_ov.flags);
    try std.testing.expectEqual(@as(u64, 5), p_ov.result_ext);
    try std.testing.expectEqualStrings("hello", parent.mem[256..261]);

    // Next read pends, then child closes stdout -> parent gets 0-byte EOF.
    p_ov.* = .{};
    _ = try pipe.readAsync(parent.owner(), 0, 256, 32);
    try std.testing.expectEqual(@as(u32, 0), p_ov.flags);

    c_ht.close(1, &child, null);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, p_ov.flags);
    try std.testing.expectEqual(@as(u64, 0), p_ov.result_ext);
    p_ht.close(p_read, &parent, null);
}

test "VirtualPty close cancels an outstanding read for its owner" {
    const alloc = std.testing.allocator;
    var parent: MockGuest = .{};

    const pty = try VirtualPty.create(alloc, 80, 24);
    const output = pty.child_to_parent;
    const input = pty.parent_to_child;
    output.addWriteRef();

    var handles = try HandleTable.initRoot(alloc);
    defer handles.deinit(alloc, &parent, null);
    const pty_handle = try handles.allocEntry(alloc, .{ .pty = pty });

    _ = try output.readAsync(parent.owner(), 0, 256, 16);
    const ov = parent.owner().overlappedAt(0, pal_abi.Overlapped).?;
    try std.testing.expectEqual(@as(u32, 0), ov.flags);

    const full = try alloc.alloc(u8, VirtualPipe.cap);
    defer alloc.free(full);
    @memset(full, 0);
    _ = input.writeRing(full);
    _ = try input.writeAsync(parent.owner(), 32, 512, 16);
    const write_ov = parent.owner().overlappedAt(32, pal_abi.Overlapped).?;
    try std.testing.expectEqual(@as(u32, 0), write_ov.flags);

    handles.close(pty_handle, &parent, null);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, write_ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, write_ov.@"error");
    try std.testing.expectEqual(@as(usize, 2), parent.wakes);
    output.releaseWriteRef();
}

test "VirtualPty resize, packed size, and ChildProc wait/signal" {
    const alloc = std.testing.allocator;
    var parent: MockGuest = .{};

    const pty = try VirtualPty.create(alloc, 120, 40);
    try std.testing.expectEqual((@as(u32, 120) << 16) | 40, pty.getSizePacked());
    try std.testing.expectEqual(@as(u32, 0), pty.setSize(100, 30));
    try std.testing.expectEqual((@as(u32, 100) << 16) | 30, pty.getSizePacked());
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, pty.setSize(0, 24));

    const SignalRec = struct {
        sig: u32 = 0,
        fn onSig(ptr: *anyopaque, s: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.sig = s;
        }
    };
    var rec: SignalRec = .{};
    const cp = try ChildProc.create(alloc, &rec, SignalRec.onSig, pty);
    pty.releaseRef(); // ChildProc retains its ref.

    cp.signal(15);
    try std.testing.expectEqual(@as(u32, 15), rec.sig);

    cp.waitAsync(parent.owner(), 0);
    const ov = parent.owner().overlappedAt(0, pal_abi.Overlapped).?;
    try std.testing.expectEqual(@as(u32, 0), ov.flags);

    try std.testing.expect(cp.markExited(42));
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(@as(u64, 42), ov.result_ext);
    cp.releaseRef();
}

test "HostRef keeps cloned host handle open until both parent and child close" {
    const alloc = std.testing.allocator;
    const Tracker = struct {
        var closed_count: u32 = 0;
        var last_closed: u64 = 0;
        fn closeFn(tok: u64) void {
            closed_count += 1;
            last_closed = tok;
        }
    };
    Tracker.closed_count = 0;
    Tracker.last_closed = 0;

    var parent_ht = try HandleTable.initRoot(alloc);
    defer parent_ht.deinit(alloc, &parent_ht, Tracker.closeFn);

    var child_ht = try HandleTable.initEmptyStdio(alloc);
    defer child_ht.deinit(alloc, &child_ht, Tracker.closeFn);

    const p_tok = try parent_ht.allocOwnedHost(alloc, 77, false);
    const cloned = HandleTable.cloneForChild(parent_ht.get(p_tok).?);
    child_ht.setFixed(1, cloned, &child_ht, Tracker.closeFn);

    // Parent closes its copy -> host token 77 must NOT be closed yet.
    parent_ht.close(p_tok, &parent_ht, Tracker.closeFn);
    try std.testing.expectEqual(@as(u32, 0), Tracker.closed_count);

    // Child closes its copy -> host token 77 is closed now.
    child_ht.close(1, &child_ht, Tracker.closeFn);
    try std.testing.expectEqual(@as(u32, 1), Tracker.closed_count);
    try std.testing.expectEqual(@as(u64, 77), Tracker.last_closed);
}
