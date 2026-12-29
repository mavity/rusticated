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
const SYNTH_DIR_BASE: u64 = 0x5800_0000;
const BUILTIN_FILE_BASE: u64 = 0x5C00_0000;

const BUILTIN_MOHABBAT_STUB = "\x00mohabbat-builtin-node\n";

const BuiltinMohabbatKind = enum(u8) {
    none = 0,
    dir_mohabbat = 1,
    dir_bin = 2,
    file_node = 3,
    file_npm = 4,
    file_npx = 5,
    file_sh = 6,
    file_bash = 7,
};

fn pathEqlNormalized(path: []const u8, target: []const u8) bool {
    if (path.len != target.len) return false;
    for (0..path.len) |i| {
        if (target[i] == '/') {
            if (!isSep(path[i])) return false;
        } else if (path[i] != target[i]) {
            return false;
        }
    }
    return true;
}

fn classifyBuiltinMohabbat(path: []const u8) BuiltinMohabbatKind {
    if (path.len == 0 or isWindowsDrivePath(path) or !isSep(path[0])) return .none;
    var trimmed = path;
    while (trimmed.len > 1 and isSep(trimmed[trimmed.len - 1])) trimmed = trimmed[0 .. trimmed.len - 1];
    if (pathEqlNormalized(trimmed, "/.mohabbat")) return .dir_mohabbat;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin")) return .dir_bin;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin/node")) return .file_node;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin/npm")) return .file_npm;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin/npx")) return .file_npx;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin/sh")) return .file_sh;
    if (pathEqlNormalized(trimmed, "/.mohabbat/bin/bash")) return .file_bash;
    return .none;
}

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

fn isWindowsDrivePath(p: []const u8) bool {
    return p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and isSep(p[2]);
}

fn isPathOp(op: u8) bool {
    return op == pal_abi.MOUNT_OP_OPEN or
        op == pal_abi.MOUNT_OP_STAT or
        op == pal_abi.MOUNT_OP_READLINK or
        op == pal_abi.MOUNT_OP_MKDIR or
        op == pal_abi.MOUNT_OP_REMOVE;
}

fn prefixMatches(path: []const u8, prefix: []const u8) bool {
    if (prefix.len > path.len) return false;
    for (0..prefix.len) |i| {
        if (isSep(prefix[i])) {
            if (!isSep(path[i])) return false;
        } else if (path[i] != prefix[i]) {
            return false;
        }
    }
    return (prefix.len == path.len) or isSep(prefix[prefix.len - 1]) or isSep(path[prefix.len]);
}

const SynthDir = struct {
    handle: u64 = 0,
    buf: []u8 = &.{},
    off: usize = 0,
};

const BuiltinFile = struct {
    handle: u64 = 0,
    off: usize = 0,
};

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
    synth_dirs: arena_mod.PalVec(SynthDir) = .{},
    builtin_files: arena_mod.PalVec(BuiltinFile) = .{},
    next_mount_handle: u64 = MOUNT_HANDLE_BASE + 1,
    next_fid_handle: u64 = FID_HANDLE_BASE + 1,
    next_synth_handle: u64 = SYNTH_DIR_BASE + 1,
    next_builtin_handle: u64 = BUILTIN_FILE_BASE + 1,
    did_complete: bool = false,

    pub fn deinit(self: *UserMountTable, arena: *arena_mod.PalArena) void {
        for (self.mounts.items) |m| {
            m.deinit(arena);
            arena.destroy(m);
        }
        self.mounts.deinit(arena);
        self.open_handles.deinit(arena);
        for (self.synth_dirs.items) |sd| {
            if (sd.buf.len > 0) arena.freeSlice(sd.buf);
        }
        self.synth_dirs.deinit(arena);
        self.builtin_files.deinit(arena);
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
        var norm_len = raw_prefix.len;
        while (norm_len > 1 and isSep(raw_prefix[norm_len - 1])) norm_len -= 1;
        const m = arena.create(UserMount) orelse {
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const dup = arena.allocSlice(u8, norm_len) orelse {
            arena.destroy(m);
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        for (0..norm_len) |i| {
            dup[i] = if (raw_prefix[i] == '\\') '/' else raw_prefix[i];
        }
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

    /// Matches absolute POSIX-style paths (accepting `/` or `\` separators, skipping Windows
    /// drive paths `X:\...`) against registered mount prefixes (longest prefix wins).
    pub fn findForPath(self: *UserMountTable, path: []const u8) ?struct { mount: *UserMount, rel: []const u8 } {
        if (path.len == 0 or isWindowsDrivePath(path)) return null;
        var trimmed = path;
        while (trimmed.len > 1 and isSep(trimmed[trimmed.len - 1])) trimmed = trimmed[0 .. trimmed.len - 1];
        var best: ?*UserMount = null;
        var best_len: usize = 0;
        for (self.mounts.items) |m| {
            if (m.closed) continue;
            const p = m.prefix;
            if (!prefixMatches(trimmed, p)) continue;
            if (p.len >= best_len) {
                best = m;
                best_len = p.len;
            }
        }
        const hit = best orelse return null;
        var rel = trimmed[hit.prefix.len..];
        while (rel.len > 0 and isSep(rel[0])) rel = rel[1..];
        return .{ .mount = hit, .rel = rel };
    }

    /// Returns true if `path` is a strict non-root ancestor of at least one active mount
    /// (e.g. `/opt` when `/opt/go` is mounted) and no mount has exact prefix `path`.
    pub fn isSyntheticAncestor(self: *const UserMountTable, path: []const u8) bool {
        if (path.len <= 1 or isWindowsDrivePath(path) or !isSep(path[0])) return false;
        var trimmed = path;
        while (trimmed.len > 1 and isSep(trimmed[trimmed.len - 1])) trimmed = trimmed[0 .. trimmed.len - 1];
        if (trimmed.len <= 1) return false;
        var has_child = false;
        for (self.mounts.items) |m| {
            if (m.closed) continue;
            if (m.prefix.len == trimmed.len and prefixMatches(trimmed, m.prefix)) return false;
            if (m.prefix.len > trimmed.len and prefixMatches(m.prefix, trimmed)) {
                has_child = true;
            }
        }
        return has_child;
    }

    pub fn statBuiltinMohabbat(ov: *pal_abi.Overlapped, path: []const u8, out_buf: []u8) bool {
        const kind = classifyBuiltinMohabbat(path);
        if (kind == .none) return false;
        if (out_buf.len >= @sizeOf(pal_abi.AbiStat)) {
            const is_dir = (kind == .dir_mohabbat or kind == .dir_bin);
            var st: pal_abi.AbiStat = .{
                .kind = if (is_dir) pal_abi.STAT_KIND_DIR else pal_abi.STAT_KIND_FILE,
                .mode = if (is_dir) 0o040755 else 0o100755,
                .nlink = if (is_dir) 2 else 1,
                .size = if (is_dir) 0 else BUILTIN_MOHABBAT_STUB.len,
                .blksize = 4096,
            };
            @memcpy(out_buf[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
        }
        completeOv(ov, 0, 0, 0);
        return true;
    }

    pub fn openBuiltinMohabbat(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        ov: *pal_abi.Overlapped,
        path: []const u8,
    ) bool {
        const kind = classifyBuiltinMohabbat(path);
        if (kind == .none) return false;
        switch (kind) {
            .dir_mohabbat, .dir_bin => {
                const raw: []const u8 = if (kind == .dir_mohabbat)
                    &.{ pal_abi.STAT_KIND_DIR, 'b', 'i', 'n', 0 }
                else
                    &.{
                        pal_abi.STAT_KIND_FILE, 'n', 'o', 'd', 'e', 0,
                        pal_abi.STAT_KIND_FILE, 'n', 'p', 'm', 0,
                        pal_abi.STAT_KIND_FILE, 'n', 'p', 'x', 0,
                        pal_abi.STAT_KIND_FILE, 's', 'h', 0,
                        pal_abi.STAT_KIND_FILE, 'b', 'a', 's', 'h', 0,
                    };
                const h = self.next_synth_handle;
                self.next_synth_handle += 1;
                const buf = arena.allocSlice(u8, raw.len) orelse {
                    completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    return true;
                };
                @memcpy(buf, raw);
                if (!self.synth_dirs.append(arena, .{ .handle = h, .buf = buf, .off = 0 })) {
                    arena.freeSlice(buf);
                    completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    return true;
                }
                completeOv(ov, 0, 0, h);
                return true;
            },
            .file_node, .file_npm, .file_npx, .file_sh, .file_bash => {
                const h = self.next_builtin_handle;
                self.next_builtin_handle += 1;
                if (!self.builtin_files.append(arena, .{ .handle = h, .off = 0 })) {
                    completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
                    return true;
                }
                completeOv(ov, 0, 0, h);
                return true;
            },
            .none => return false,
        }
    }

    pub fn readBuiltinFile(self: *UserMountTable, ov: *pal_abi.Overlapped, handle: u64, is_positional: bool, pos_off: u64, out_buf: []u8) bool {
        if (handle < BUILTIN_FILE_BASE) return false;
        for (self.builtin_files.items) |*bf| {
            if (bf.handle != handle) continue;
            const off: usize = if (is_positional) @intCast(@min(pos_off, BUILTIN_MOHABBAT_STUB.len)) else bf.off;
            if (off >= BUILTIN_MOHABBAT_STUB.len) {
                completeOv(ov, 0, 0, 0);
                return true;
            }
            const n = @min(BUILTIN_MOHABBAT_STUB.len - off, out_buf.len);
            if (n > 0) @memcpy(out_buf[0..n], BUILTIN_MOHABBAT_STUB[off..][0..n]);
            if (!is_positional) bf.off = off + n;
            completeOv(ov, 0, 0, n);
            return true;
        }
        completeOv(ov, pal_abi.ERROR_BADF, 0, 0);
        return true;
    }

    pub fn statSyntheticAncestor(ov: *pal_abi.Overlapped, out_buf: []u8) void {
        if (out_buf.len >= @sizeOf(pal_abi.AbiStat)) {
            var st: pal_abi.AbiStat = .{
                .kind = pal_abi.STAT_KIND_DIR,
                .mode = 0o040755,
                .nlink = 2,
                .size = 0,
                .blksize = 4096,
            };
            @memcpy(out_buf[0..@sizeOf(pal_abi.AbiStat)], std.mem.asBytes(&st));
        }
        completeOv(ov, 0, 0, 0);
    }

    pub fn openSyntheticAncestor(
        self: *UserMountTable,
        arena: *arena_mod.PalArena,
        ov: *pal_abi.Overlapped,
        path: []const u8,
    ) void {
        var trimmed = path;
        while (trimmed.len > 1 and isSep(trimmed[trimmed.len - 1])) trimmed = trimmed[0 .. trimmed.len - 1];
        var packed_entries: arena_mod.PalVec(u8) = .{};
        for (self.mounts.items) |m| {
            if (m.closed) continue;
            if (m.prefix.len <= trimmed.len or !prefixMatches(m.prefix, trimmed)) continue;
            var rem = m.prefix[trimmed.len..];
            while (rem.len > 0 and isSep(rem[0])) rem = rem[1..];
            if (rem.len == 0) continue;
            const slash = std.mem.indexOfScalar(u8, rem, '/') orelse rem.len;
            const seg = rem[0..slash];
            // Deduplicate immediate child directory names.
            var dup_found = false;
            var off: usize = 0;
            while (off + 1 < packed_entries.items.len) {
                const start = off + 1;
                const nul = std.mem.indexOfScalarPos(u8, packed_entries.items, start, 0) orelse packed_entries.items.len;
                if (std.mem.eql(u8, packed_entries.items[start..nul], seg)) {
                    dup_found = true;
                    break;
                }
                off = nul + 1;
            }
            if (dup_found) continue;
            if (!packed_entries.append(arena, pal_abi.STAT_KIND_DIR) or
                !packed_entries.appendSlice(arena, seg) or
                !packed_entries.append(arena, 0))
            {
                packed_entries.deinit(arena);
                completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            }
        }
        const h = self.next_synth_handle;
        self.next_synth_handle += 1;
        const buf = arena.allocSlice(u8, packed_entries.items.len) orelse {
            packed_entries.deinit(arena);
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        if (buf.len > 0) @memcpy(buf, packed_entries.items);
        packed_entries.deinit(arena);
        if (!self.synth_dirs.append(arena, .{ .handle = h, .buf = buf, .off = 0 })) {
            if (buf.len > 0) arena.freeSlice(buf);
            completeOv(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }
        completeOv(ov, 0, 0, h);
    }

    pub fn readSyntheticDir(self: *UserMountTable, ov: *pal_abi.Overlapped, handle: u64, out_buf: []u8) bool {
        if (handle < SYNTH_DIR_BASE) return false;
        for (self.synth_dirs.items) |*sd| {
            if (sd.handle != handle) continue;
            if (sd.off >= sd.buf.len) {
                completeOv(ov, 0, 0, 0);
                return true;
            }
            var end = sd.off;
            while (end + 1 < sd.buf.len) {
                const nul = std.mem.indexOfScalarPos(u8, sd.buf, end + 1, 0) orelse sd.buf.len;
                const next_end = if (nul < sd.buf.len) nul + 1 else sd.buf.len;
                if (next_end - sd.off > out_buf.len and end > sd.off) break;
                end = next_end;
            }
            const n = @min(end - sd.off, out_buf.len);
            if (n > 0) @memcpy(out_buf[0..n], sd.buf[sd.off..][0..n]);
            sd.off += n;
            completeOv(ov, 0, 0, n);
            return true;
        }
        return false;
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
            const dst = frame[@sizeOf(pal_abi.MountRequestHeader)..];
            @memcpy(dst, payload);
            if (isPathOp(op)) {
                for (dst) |*b| {
                    if (b.* == '\\') b.* = '/';
                }
            }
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
            const dst = frame[@sizeOf(pal_abi.MountRequestHeader)..];
            @memcpy(dst, payload);
            if (isPathOp(op)) {
                for (dst) |*b| {
                    if (b.* == '\\') b.* = '/';
                }
            }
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
            completeOv(caller_ov, 0, 0, n);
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
        if (handle >= BUILTIN_FILE_BASE) {
            for (self.builtin_files.items, 0..) |bf, i| {
                if (bf.handle == handle) {
                    const last = self.builtin_files.items.len - 1;
                    self.builtin_files.items[i] = self.builtin_files.items[last];
                    self.builtin_files.items.len = last;
                    return true;
                }
            }
            return true;
        }
        if (handle >= SYNTH_DIR_BASE) {
            for (self.synth_dirs.items, 0..) |sd, i| {
                if (sd.handle == handle) {
                    if (sd.buf.len > 0) arena.freeSlice(sd.buf);
                    const last = self.synth_dirs.items.len - 1;
                    self.synth_dirs.items[i] = self.synth_dirs.items[last];
                    self.synth_dirs.items.len = last;
                    return true;
                }
            }
            return true;
        }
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
                        self.did_complete = true;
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
                        self.did_complete = true;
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

test "UserMountTable normalizes Windows backslash paths, skips drive paths, and synthesizes ancestors" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var slab = linear_slab.LinearSlab.init(linear_slab.TestSlabBacking.vtable(), 1, 1).?;
    defer slab.deinit();

    var tbl: UserMountTable = .{};
    defer tbl.deinit(&arena);

    var ov: pal_abi.Overlapped = .{};
    tbl.mountOpen(&arena, &ov, "/", pal_abi.MOUNT_FLAG_READONLY);
    const root_mh = ov.result_ext;
    ov = .{};
    tbl.mountOpen(&arena, &ov, "/opt/go", pal_abi.MOUNT_FLAG_READONLY);
    ov = .{};
    tbl.mountOpen(&arena, &ov, "/opt/rust", pal_abi.MOUNT_FLAG_READONLY);

    // Windows drive paths bypass userland mounts.
    try std.testing.expect(tbl.findForPath("C:\\Windows\\System32\\cmd.exe") == null);
    try std.testing.expect(tbl.findForPath("C:/Users/mihai") == null);

    // Backslash POSIX paths match and normalize payload separators to '/'.
    const py_hit = tbl.findForPath("\\usr\\bin\\python").?;
    try std.testing.expectEqual(root_mh, py_hit.mount.handle);
    tbl.sendRequest(&arena, &slab, py_hit.mount, pal_abi.MOUNT_OP_STAT, 0, 0, 0, 64, py_hit.rel, 64, 128, 64);
    tbl.mountRead(&arena, &slab, 256, root_mh, 320, 256);
    const req_payload = slab.slice(320 + 40, "usr/bin/python".len).?;
    try std.testing.expectEqualStrings("usr/bin/python", req_payload);

    // Longest-prefix match with backslashes.
    const go_hit = tbl.findForPath("\\opt\\go\\bin\\go").?;
    try std.testing.expectEqualStrings("/opt/go", go_hit.mount.prefix);
    try std.testing.expectEqualStrings("bin\\go", go_hit.rel);

    // Synthetic ancestor /opt lists both go and rust.
    try std.testing.expect(tbl.isSyntheticAncestor("/opt"));
    try std.testing.expect(tbl.isSyntheticAncestor("\\opt"));
    try std.testing.expect(!tbl.isSyntheticAncestor("/opt/go"));
    try std.testing.expect(!tbl.isSyntheticAncestor("/"));

    ov = .{};
    tbl.openSyntheticAncestor(&arena, &ov, "/opt");
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    const dh = ov.result_ext;
    try std.testing.expect(dh >= SYNTH_DIR_BASE);

    var dir_out: [64]u8 = undefined;
    ov = .{};
    try std.testing.expect(tbl.readSyntheticDir(&ov, dh, &dir_out));
    const n: usize = @intCast(ov.result_ext);
    try std.testing.expect(std.mem.indexOf(u8, dir_out[0..n], "go\x00") != null);
    try std.testing.expect(std.mem.indexOf(u8, dir_out[0..n], "rust\x00") != null);
    try std.testing.expect(tbl.closeHandle(&arena, &slab, dh));
}
