//! Relocation-free, concrete `*PalArena` virtual I/O layer (`VirtualPipe` and
//! `VirtualHandleTable`) for in-process child processes (`LinuxGuest` and
//! nested `WasmInstance`) with strictly asynchronous `Overlapped` completion.
//! Zero `std.mem.Allocator` vtables, zero relocations.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");

/// Positive 31-bit `i32`-safe tag distinguishing in-runtime virtual handles
/// from OS PAL handles and `mount_user` handles (`0x4000_0000`/`0x5000_0000`).
pub const VIRTUAL_HANDLE_BIT: u64 = 0x6000_0000;
pub const HANDLE_TAG_MASK: u64 = 0xFF00_0000;
pub const HANDLE_INDEX_MASK: u64 = 0x00FF_FFFF;
pub const PIPE_READ_TAG: u64 = 0x6100_0000;
pub const PIPE_WRITE_TAG: u64 = 0x6200_0000;
pub const CHILD_PROC_TAG: u64 = 0x6300_0000;
pub const PTY_MASTER_TAG: u64 = 0x6400_0000;

pub inline fn isVirtualHandle(h: u64) bool {
    return (h & 0xF800_0000) == VIRTUAL_HANDLE_BIT and (h >> 32) == 0;
}

pub inline fn completeOverlapped(ov: *pal_abi.Overlapped, err: u32, continued: u64, result_ext: u64) void {
    ov.@"error" = err;
    if (continued != 0) ov.continued = continued;
    ov.result_ext = result_ext;
    @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
}

pub const PendingOp = struct {
    ov: *pal_abi.Overlapped,
    buf_ptr: [*]u8,
    buf_len: usize,
};

pub const VirtualPipe = struct {
    pub const CAP: usize = 65536;

    buf: [CAP]u8 = undefined,
    rpos: usize = 0,
    wpos: usize = 0,
    len: usize = 0,
    readers: u32 = 1,
    writers: u32 = 1,
    pending_reads: arena_mod.PalVec(PendingOp) = .{},
    pending_writes: arena_mod.PalVec(PendingOp) = .{},

    pub fn deinit(self: *VirtualPipe, arena: *arena_mod.PalArena) void {
        self.pending_reads.deinit(arena);
        self.pending_writes.deinit(arena);
    }

    fn readRing(self: *VirtualPipe, dst: []u8) usize {
        const n = @min(dst.len, self.len);
        if (n == 0) return 0;
        const first = @min(n, CAP - self.rpos);
        @memcpy(dst[0..first], self.buf[self.rpos .. self.rpos + first]);
        if (n > first) {
            @memcpy(dst[first..n], self.buf[0 .. n - first]);
        }
        self.rpos = (self.rpos + n) % CAP;
        self.len -= n;
        return n;
    }

    fn writeRing(self: *VirtualPipe, src: []const u8) usize {
        const n = @min(src.len, CAP - self.len);
        if (n == 0) return 0;
        const first = @min(n, CAP - self.wpos);
        @memcpy(self.buf[self.wpos .. self.wpos + first], src[0..first]);
        if (n > first) {
            @memcpy(self.buf[0 .. n - first], src[first..n]);
        }
        self.wpos = (self.wpos + n) % CAP;
        self.len += n;
        return n;
    }

    /// Pumps queued async readers/writers whenever data or space becomes available.
    pub fn drain(self: *VirtualPipe) void {
        while (self.pending_reads.items.len > 0) {
            const op = self.pending_reads.items[0];
            if (self.len > 0) {
                const n = self.readRing(op.buf_ptr[0..op.buf_len]);
                shiftLeft(&self.pending_reads);
                completeOverlapped(op.ov, 0, 0, n);
            } else if (self.writers == 0) {
                shiftLeft(&self.pending_reads);
                completeOverlapped(op.ov, 0, 0, 0); // EOF
            } else {
                break;
            }
        }
        while (self.pending_writes.items.len > 0) {
            const op = self.pending_writes.items[0];
            if (self.readers == 0) {
                shiftLeft(&self.pending_writes);
                completeOverlapped(op.ov, pal_abi.ERROR_PIPE, 0, 0);
            } else if (self.len < CAP) {
                const n = self.writeRing(op.buf_ptr[0..op.buf_len]);
                shiftLeft(&self.pending_writes);
                completeOverlapped(op.ov, 0, 0, n);
            } else {
                break;
            }
        }
    }

    fn shiftLeft(vec: *arena_mod.PalVec(PendingOp)) void {
        if (vec.items.len == 0) return;
        for (1..vec.items.len) |i| {
            vec.items[i - 1] = vec.items[i];
        }
        vec.items.len -= 1;
    }

    pub fn submitRead(self: *VirtualPipe, arena: *arena_mod.PalArena, ov: *pal_abi.Overlapped, dst: []u8) void {
        if (self.len > 0) {
            const n = self.readRing(dst);
            completeOverlapped(ov, 0, 0, n);
            self.drain();
            return;
        }
        if (self.writers == 0) {
            completeOverlapped(ov, 0, 0, 0);
            return;
        }
        _ = self.pending_reads.append(arena, .{ .ov = ov, .buf_ptr = dst.ptr, .buf_len = dst.len });
    }

    pub fn submitWrite(self: *VirtualPipe, arena: *arena_mod.PalArena, ov: *pal_abi.Overlapped, src: []const u8) void {
        if (self.readers == 0) {
            completeOverlapped(ov, pal_abi.ERROR_PIPE, 0, 0);
            return;
        }
        if (self.len < CAP or src.len == 0) {
            const n = self.writeRing(src);
            completeOverlapped(ov, 0, 0, n);
            self.drain();
            return;
        }
        _ = self.pending_writes.append(arena, .{
            .ov = ov,
            .buf_ptr = @constCast(src.ptr),
            .buf_len = src.len,
        });
    }

    pub fn closeReader(self: *VirtualPipe) void {
        if (self.readers > 0) self.readers -= 1;
        self.drain();
    }

    pub fn closeWriter(self: *VirtualPipe) void {
        if (self.writers > 0) self.writers -= 1;
        self.drain();
    }

    fn cancelInVec(vec: *arena_mod.PalVec(PendingOp), ov: *pal_abi.Overlapped) bool {
        for (vec.items, 0..) |op, i| {
            if (op.ov == ov) {
                var j = i + 1;
                while (j < vec.items.len) : (j += 1) {
                    vec.items[j - 1] = vec.items[j];
                }
                vec.items.len -= 1;
                completeOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                return true;
            }
        }
        return false;
    }

    pub fn cancel(self: *VirtualPipe, ov: *pal_abi.Overlapped) bool {
        if (cancelInVec(&self.pending_reads, ov)) return true;
        if (cancelInVec(&self.pending_writes, ov)) return true;
        return false;
    }
};

pub const VirtualPty = struct {
    read_h: u64 = 0, // child stdout/stderr -> parent reads here
    write_h: u64 = 0, // parent writes keystrokes here -> child stdin
    closed: bool = false,
};

pub const VirtualIoTable = struct {
    pipes: arena_mod.PalVec(?*VirtualPipe) = .{},
    ptys: arena_mod.PalVec(VirtualPty) = .{},

    pub fn deinit(self: *VirtualIoTable, arena: *arena_mod.PalArena) void {
        for (self.pipes.items) |slot| {
            if (slot) |p| {
                p.deinit(arena);
                arena.destroy(p);
            }
        }
        self.pipes.deinit(arena);
        self.ptys.deinit(arena);
    }

    pub fn createPtyMaster(self: *VirtualIoTable, arena: *arena_mod.PalArena, out_read_h: u64, in_write_h: u64) ?u64 {
        const idx: u64 = @intCast(self.ptys.items.len);
        if (!self.ptys.append(arena, .{ .read_h = out_read_h, .write_h = in_write_h })) return null;
        return PTY_MASTER_TAG | idx;
    }

    pub fn createPipe(self: *VirtualIoTable, arena: *arena_mod.PalArena) ?struct { read_h: u64, write_h: u64 } {
        const pipe = arena.create(VirtualPipe) orelse return null;
        pipe.* = .{};
        const idx: u64 = @intCast(self.pipes.items.len);
        if (!self.pipes.append(arena, pipe)) {
            arena.destroy(pipe);
            return null;
        }
        return .{
            .read_h = PIPE_READ_TAG | idx,
            .write_h = PIPE_WRITE_TAG | idx,
        };
    }

    fn pipeFor(self: *VirtualIoTable, h: u64) ?*VirtualPipe {
        const idx: usize = @intCast(h & HANDLE_INDEX_MASK);
        if (idx >= self.pipes.items.len) return null;
        return self.pipes.items[idx];
    }

    pub fn read(self: *VirtualIoTable, arena: *arena_mod.PalArena, ov: *pal_abi.Overlapped, h: u64, dst: []u8) bool {
        if ((h & HANDLE_TAG_MASK) == PTY_MASTER_TAG) {
            const idx: usize = @intCast(h & HANDLE_INDEX_MASK);
            if (idx >= self.ptys.items.len or self.ptys.items[idx].closed) {
                completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return true;
            }
            return self.read(arena, ov, self.ptys.items[idx].read_h, dst);
        }
        if ((h & HANDLE_TAG_MASK) != PIPE_READ_TAG) return false;
        const p = self.pipeFor(h) orelse {
            completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        };
        p.submitRead(arena, ov, dst);
        return true;
    }

    pub fn tryRead(self: *VirtualIoTable, h: u64, dst: []u8) isize {
        if ((h & HANDLE_TAG_MASK) != PIPE_READ_TAG) return -9; // EBADF
        const p = self.pipeFor(h) orelse return 0;
        const n = p.readRing(dst);
        if (n > 0) {
            p.drain();
            return @intCast(n);
        }
        if (p.writers == 0) return 0; // EOF
        return -11; // EAGAIN
    }

    pub fn write(self: *VirtualIoTable, arena: *arena_mod.PalArena, ov: *pal_abi.Overlapped, h: u64, src: []const u8) bool {
        if ((h & HANDLE_TAG_MASK) == PTY_MASTER_TAG) {
            const idx: usize = @intCast(h & HANDLE_INDEX_MASK);
            if (idx >= self.ptys.items.len or self.ptys.items[idx].closed) {
                completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return true;
            }
            return self.write(arena, ov, self.ptys.items[idx].write_h, src);
        }
        if ((h & HANDLE_TAG_MASK) != PIPE_WRITE_TAG) return false;
        const p = self.pipeFor(h) orelse {
            completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        };
        p.submitWrite(arena, ov, src);
        return true;
    }

    pub fn cancel(self: *VirtualIoTable, ov: *pal_abi.Overlapped) bool {
        for (self.pipes.items) |slot| {
            if (slot) |p| {
                if (p.cancel(ov)) return true;
            }
        }
        return false;
    }

    pub fn close(self: *VirtualIoTable, arena: *arena_mod.PalArena, h: u64) bool {
        if (!isVirtualHandle(h)) return false;
        const tag = h & HANDLE_TAG_MASK;
        const idx: usize = @intCast(h & HANDLE_INDEX_MASK);
        if (tag == PTY_MASTER_TAG) {
            if (idx < self.ptys.items.len and !self.ptys.items[idx].closed) {
                self.ptys.items[idx].closed = true;
                const rh = self.ptys.items[idx].read_h;
                const wh = self.ptys.items[idx].write_h;
                if (rh != 0) _ = self.close(arena, rh);
                if (wh != 0) _ = self.close(arena, wh);
            }
            return true;
        }
        if (idx >= self.pipes.items.len) return true;
        const p = self.pipes.items[idx] orelse return true;
        if (tag == PIPE_READ_TAG) p.closeReader() else if (tag == PIPE_WRITE_TAG) p.closeWriter();
        if (p.readers == 0 and p.writers == 0) {
            p.deinit(arena);
            arena.destroy(p);
            self.pipes.items[idx] = null;
        }
        return true;
    }
};

test "VirtualPipe completes async parked Overlapped reads when writer pushes data and EOF on close" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var vio: VirtualIoTable = .{};
    defer vio.deinit(&arena);

    const pair = vio.createPipe(&arena).?;
    try std.testing.expect(isVirtualHandle(pair.read_h));
    try std.testing.expect(isVirtualHandle(pair.write_h));

    // Park a reader before any data is written.
    var r_ov: pal_abi.Overlapped = .{};
    var r_buf: [16]u8 = @splat(0);
    try std.testing.expect(vio.read(&arena, &r_ov, pair.read_h, &r_buf));
    try std.testing.expectEqual(@as(u32, 0), r_ov.flags & pal_abi.FLAG_COMPLETED);

    // Writer pushes "ASYNC" -> completes both write and parked reader!
    var w_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(vio.write(&arena, &w_ov, pair.write_h, "ASYNC"));
    try std.testing.expect((w_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 5), w_ov.result_ext);
    try std.testing.expect((r_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 5), r_ov.result_ext);
    try std.testing.expectEqualStrings("ASYNC", r_buf[0..5]);

    // Closing writer delivers EOF (0 bytes) to parked reader.
    var eof_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(vio.read(&arena, &eof_ov, pair.read_h, &r_buf));
    try std.testing.expectEqual(@as(u32, 0), eof_ov.flags & pal_abi.FLAG_COMPLETED);
    try std.testing.expect(vio.close(&arena, pair.write_h));
    try std.testing.expect((eof_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 0), eof_ov.result_ext);
    try std.testing.expect(vio.close(&arena, pair.read_h));
}

test "VirtualPipe cancel removes parked Overlapped read without losing subsequent bytes" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var vio: VirtualIoTable = .{};
    defer vio.deinit(&arena);

    const pair = vio.createPipe(&arena).?;
    var r1_ov: pal_abi.Overlapped = .{};
    var r1_buf: [16]u8 = @splat(0);
    try std.testing.expect(vio.read(&arena, &r1_ov, pair.read_h, &r1_buf));
    try std.testing.expectEqual(@as(u32, 0), r1_ov.flags & pal_abi.FLAG_COMPLETED);

    // Cancel parked read (as happens when rt::select drops the losing branch).
    try std.testing.expect(vio.cancel(&r1_ov));
    try std.testing.expect((r1_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, r1_ov.@"error");

    // Subsequent write must stay buffered for the next real reader, not lost to r1_buf.
    var w_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(vio.write(&arena, &w_ov, pair.write_h, "KEPT"));
    try std.testing.expectEqual(@as(u8, 0), r1_buf[0]);

    var r2_ov: pal_abi.Overlapped = .{};
    var r2_buf: [16]u8 = @splat(0);
    try std.testing.expect(vio.read(&arena, &r2_ov, pair.read_h, &r2_buf));
    try std.testing.expect((r2_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 4), r2_ov.result_ext);
    try std.testing.expectEqualStrings("KEPT", r2_buf[0..4]);
    try std.testing.expect(vio.close(&arena, pair.write_h));
    try std.testing.expect(vio.close(&arena, pair.read_h));
}

test "VirtualPty master multiplexes bidirectional read and write handles" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var vio: VirtualIoTable = .{};
    defer vio.deinit(&arena);

    const in_pair = vio.createPipe(&arena).?;
    const out_pair = vio.createPipe(&arena).?;
    const pty_h = vio.createPtyMaster(&arena, out_pair.read_h, in_pair.write_h).?;
    try std.testing.expect(isVirtualHandle(pty_h));

    // Parent writes keystroke to pty_h -> child reads from in_pair.read_h.
    var w_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(vio.write(&arena, &w_ov, pty_h, "k"));
    var cin: [4]u8 = @splat(0);
    try std.testing.expectEqual(@as(isize, 1), vio.tryRead(in_pair.read_h, &cin));
    try std.testing.expectEqual(@as(u8, 'k'), cin[0]);

    // Child writes output to out_pair.write_h -> parent reads from pty_h.
    var cw_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(vio.write(&arena, &cw_ov, out_pair.write_h, "Python 3.14"));
    var r_ov: pal_abi.Overlapped = .{};
    var pout: [32]u8 = @splat(0);
    try std.testing.expect(vio.read(&arena, &r_ov, pty_h, &pout));
    try std.testing.expectEqual(@as(u64, 11), r_ov.result_ext);
    try std.testing.expectEqualStrings("Python 3.14", pout[0..11]);

    try std.testing.expect(vio.close(&arena, pty_h));
    try std.testing.expect(vio.close(&arena, in_pair.read_h));
    try std.testing.expect(vio.close(&arena, out_pair.write_h));
}
