const std = @import("std");
const mount_fs = @import("mount_fs.zig");
const mount_archive = @import("mount_archive.zig");

pub const HeadRef = struct {
    oid_hex: [40]u8,
    oid: [20]u8,
};

fn hexToBytes20(hex: []const u8) ?[20]u8 {
    if (hex.len != 40) return null;
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

pub fn parseAdvertisement(body: []const u8) ?HeadRef {
    var pos: usize = 0;
    var head_ref: ?HeadRef = null;
    var first_branch: ?HeadRef = null;

    while (pos + 4 <= body.len) {
        const len_hex = body[pos..][0..4];
        const pkt_len = std.fmt.parseInt(usize, len_hex, 16) catch return null;
        pos += 4;
        if (pkt_len == 0) continue; // flush-pkt 0000
        if (pkt_len < 4 or pos + (pkt_len - 4) > body.len) return null;
        const payload = body[pos .. pos + (pkt_len - 4)];
        pos += pkt_len - 4;

        const line = std.mem.trimEnd(u8, payload, "\r\n");
        if (line.len == 0 or line[0] == '#') continue;

        // Strip capabilities after NUL on first ref line
        const ref_part = if (std.mem.indexOfScalar(u8, line, 0)) |nul| line[0..nul] else line;
        const sp = std.mem.indexOfScalar(u8, ref_part, ' ') orelse continue;
        const oid_str = ref_part[0..sp];
        const ref_name = ref_part[sp + 1 ..];
        const oid = hexToBytes20(oid_str) orelse continue;

        if (std.mem.eql(u8, ref_name, "HEAD")) {
            var hr: HeadRef = .{ .oid_hex = undefined, .oid = oid };
            @memcpy(&hr.oid_hex, oid_str[0..40]);
            head_ref = hr;
        } else if (first_branch == null and std.mem.startsWith(u8, ref_name, "refs/heads/")) {
            var hr: HeadRef = .{ .oid_hex = undefined, .oid = oid };
            @memcpy(&hr.oid_hex, oid_str[0..40]);
            first_branch = hr;
        }
    }
    return head_ref orelse first_branch;
}

fn appendPktLine(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, payload: []const u8) !void {
    const total = payload.len + 4;
    var hdr: [4]u8 = undefined;
    _ = try std.fmt.bufPrint(&hdr, "{x:0>4}", .{total});
    try buf.appendSlice(alloc, &hdr);
    try buf.appendSlice(alloc, payload);
}

pub fn buildUploadPackRequest(alloc: std.mem.Allocator, oid_hex: *const [40]u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    var want_line: [128]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_line, "want {s} side-band-64k ofs-delta shallow no-progress\n", .{oid_hex});
    try appendPktLine(&buf, alloc, want);
    try appendPktLine(&buf, alloc, "deepen 1\n");
    try buf.appendSlice(alloc, "0000");
    try appendPktLine(&buf, alloc, "done\n");
    return buf.toOwnedSlice(alloc);
}

pub fn demuxSideband(alloc: std.mem.Allocator, resp_body: []const u8) ![]u8 {
    if (resp_body.len >= 4 and std.mem.eql(u8, resp_body[0..4], "PACK")) {
        return alloc.dupe(u8, resp_body);
    }
    var pack: std.ArrayListUnmanaged(u8) = .empty;
    errdefer pack.deinit(alloc);

    var pos: usize = 0;
    while (pos + 4 <= resp_body.len) {
        const pkt_len = std.fmt.parseInt(usize, resp_body[pos..][0..4], 16) catch return error.InvalidGitPacket;
        pos += 4;
        if (pkt_len == 0) continue;
        if (pkt_len < 4 or pos + (pkt_len - 4) > resp_body.len) return error.TruncatedGitPacket;
        const payload = resp_body[pos .. pos + (pkt_len - 4)];
        pos += pkt_len - 4;
        if (payload.len == 0) continue;

        // Ignore NAK/shallow/unshallow control lines before side-band starts
        if (pack.items.len == 0 and (std.mem.startsWith(u8, payload, "NAK") or
            std.mem.startsWith(u8, payload, "shallow ") or
            std.mem.startsWith(u8, payload, "unshallow ")))
        {
            continue;
        }
        const ch = payload[0];
        if (ch == 1) {
            try pack.appendSlice(alloc, payload[1..]);
        } else if (ch == 2) {
            continue;
        } else if (ch == 3) {
            return error.GitRemoteError;
        }
    }
    return pack.toOwnedSlice(alloc);
}

const PackObjType = enum(u3) {
    commit = 1,
    tree = 2,
    blob = 3,
    tag = 4,
    ofs_delta = 6,
    ref_delta = 7,
    _,
};

const ResolvedObj = struct {
    kind: PackObjType,
    data: []u8,
};

fn readVarintLe(buf: []const u8, pos: *usize) !usize {
    var val: usize = 0;
    var shift: u6 = 0;
    while (pos.* < buf.len) {
        const b = buf[pos.*];
        pos.* += 1;
        val |= @as(usize, b & 0x7f) << shift;
        if ((b & 0x80) == 0) return val;
        shift += 7;
    }
    return error.TruncatedDelta;
}

fn applyGitDelta(alloc: std.mem.Allocator, base: []const u8, delta: []const u8) ![]u8 {
    var pos: usize = 0;
    const base_len = try readVarintLe(delta, &pos);
    if (base_len != base.len) return error.DeltaBaseSizeMismatch;
    const out_len = try readVarintLe(delta, &pos);
    const out = try alloc.alloc(u8, out_len);
    errdefer alloc.free(out);

    var out_pos: usize = 0;
    while (pos < delta.len) {
        const cmd = delta[pos];
        pos += 1;
        if ((cmd & 0x80) != 0) {
            var copy_off: usize = 0;
            var copy_sz: usize = 0;
            if ((cmd & 0x01) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_off |= @as(usize, delta[pos]);
                pos += 1;
            }
            if ((cmd & 0x02) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_off |= @as(usize, delta[pos]) << 8;
                pos += 1;
            }
            if ((cmd & 0x04) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_off |= @as(usize, delta[pos]) << 16;
                pos += 1;
            }
            if ((cmd & 0x08) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_off |= @as(usize, delta[pos]) << 24;
                pos += 1;
            }
            if ((cmd & 0x10) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_sz |= @as(usize, delta[pos]);
                pos += 1;
            }
            if ((cmd & 0x20) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_sz |= @as(usize, delta[pos]) << 8;
                pos += 1;
            }
            if ((cmd & 0x40) != 0) {
                if (pos >= delta.len) return error.TruncatedDelta;
                copy_sz |= @as(usize, delta[pos]) << 16;
                pos += 1;
            }
            if (copy_sz == 0) copy_sz = 0x10000;
            if (copy_off + copy_sz > base.len or out_pos + copy_sz > out.len) {
                return error.InvalidDeltaCopy;
            }
            @memcpy(out[out_pos..][0..copy_sz], base[copy_off..][0..copy_sz]);
            out_pos += copy_sz;
        } else if (cmd != 0) {
            const lit_len: usize = cmd;
            if (pos + lit_len > delta.len or out_pos + lit_len > out.len) {
                return error.InvalidDeltaInsert;
            }
            @memcpy(out[out_pos..][0..lit_len], delta[pos..][0..lit_len]);
            pos += lit_len;
            out_pos += lit_len;
        } else {
            return error.InvalidDeltaOpcode;
        }
    }
    if (out_pos != out.len) return error.DeltaResultSizeMismatch;
    return out;
}

fn computeGitOid(kind: PackObjType, data: []const u8) [20]u8 {
    const type_name = switch (kind) {
        .commit => "commit",
        .tree => "tree",
        .blob => "blob",
        .tag => "tag",
        else => "blob",
    };
    var hasher = std.crypto.hash.Sha1.init(.{});
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "{s} {d}\x00", .{ type_name, data.len }) catch unreachable;
    hasher.update(hdr);
    hasher.update(data);
    var out: [20]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn inflatePackObject(alloc: std.mem.Allocator, pack: []const u8, pos: *usize) ![]u8 {
    var in_reader = std.Io.Reader.fixed(pack[pos.*..]);
    var dec = std.compress.flate.Decompress.init(&in_reader, .zlib, &.{});
    const out = try dec.reader.allocRemaining(alloc, .unlimited);
    pos.* += in_reader.seek;
    return out;
}

pub fn unpackPackIntoMount(
    alloc: std.mem.Allocator,
    pack_bytes: []const u8,
    head_oid: [20]u8,
    mount: *mount_fs.MountEntry,
) !void {
    if (pack_bytes.len < 12) return error.InvalidPack;
    if (!std.mem.eql(u8, pack_bytes[0..4], "PACK")) return error.InvalidPack;
    const version = std.mem.readInt(u32, pack_bytes[4..8], .big);
    if (version != 2) return error.UnsupportedPackVersion;
    const num_objs = std.mem.readInt(u32, pack_bytes[8..12], .big);

    var oid_map: std.AutoHashMapUnmanaged([20]u8, ResolvedObj) = .empty;
    defer {
        var it = oid_map.valueIterator();
        while (it.next()) |obj| alloc.free(obj.data);
        oid_map.deinit(alloc);
    }

    var offset_map: std.AutoHashMapUnmanaged(usize, [20]u8) = .empty;
    defer offset_map.deinit(alloc);

    const PendingRefDelta = struct {
        base_oid: [20]u8,
        delta: []u8,
        obj_offset: usize,
    };
    var pending_refs: std.ArrayListUnmanaged(PendingRefDelta) = .empty;
    defer {
        for (pending_refs.items) |p| alloc.free(p.delta);
        pending_refs.deinit(alloc);
    }

    var pos: usize = 12;
    for (0..num_objs) |_| {
        if (pos >= pack_bytes.len) return error.TruncatedPack;
        const obj_offset = pos;
        var b = pack_bytes[pos];
        pos += 1;
        const kind: PackObjType = @enumFromInt(@as(u3, @truncate((b >> 4) & 0x07)));
        while ((b & 0x80) != 0) {
            if (pos >= pack_bytes.len) return error.TruncatedPack;
            b = pack_bytes[pos];
            pos += 1;
        }

        switch (kind) {
            .commit, .tree, .blob, .tag => {
                const data = try inflatePackObject(alloc, pack_bytes, &pos);
                const oid = computeGitOid(kind, data);
                try oid_map.put(alloc, oid, .{ .kind = kind, .data = data });
                try offset_map.put(alloc, obj_offset, oid);
            },
            .ofs_delta => {
                if (pos >= pack_bytes.len) return error.TruncatedPack;
                var ob = pack_bytes[pos];
                pos += 1;
                var back_off: usize = ob & 0x7f;
                while ((ob & 0x80) != 0) {
                    if (pos >= pack_bytes.len) return error.TruncatedPack;
                    ob = pack_bytes[pos];
                    pos += 1;
                    back_off = ((back_off + 1) << 7) | (ob & 0x7f);
                }
                const delta = try inflatePackObject(alloc, pack_bytes, &pos);
                defer alloc.free(delta);

                if (back_off > obj_offset) return error.InvalidOfsDelta;
                const base_oid = offset_map.get(obj_offset - back_off) orelse return error.MissingDeltaBase;
                const base_obj = oid_map.get(base_oid) orelse return error.MissingDeltaBase;
                const resolved = try applyGitDelta(alloc, base_obj.data, delta);
                const oid = computeGitOid(base_obj.kind, resolved);
                try oid_map.put(alloc, oid, .{ .kind = base_obj.kind, .data = resolved });
                try offset_map.put(alloc, obj_offset, oid);
            },
            .ref_delta => {
                if (pos + 20 > pack_bytes.len) return error.TruncatedPack;
                var base_oid: [20]u8 = undefined;
                @memcpy(&base_oid, pack_bytes[pos..][0..20]);
                pos += 20;
                const delta = try inflatePackObject(alloc, pack_bytes, &pos);
                if (oid_map.get(base_oid)) |base_obj| {
                    defer alloc.free(delta);
                    const resolved = try applyGitDelta(alloc, base_obj.data, delta);
                    const oid = computeGitOid(base_obj.kind, resolved);
                    try oid_map.put(alloc, oid, .{ .kind = base_obj.kind, .data = resolved });
                    try offset_map.put(alloc, obj_offset, oid);
                } else {
                    try pending_refs.append(alloc, .{
                        .base_oid = base_oid,
                        .delta = delta,
                        .obj_offset = obj_offset,
                    });
                }
            },
            else => return error.UnsupportedPackObject,
        }
    }

    // Resolve any out-of-order REF_DELTA objects.
    var progress = true;
    while (pending_refs.items.len > 0 and progress) {
        progress = false;
        var i: usize = pending_refs.items.len;
        while (i > 0) {
            i -= 1;
            const p = pending_refs.items[i];
            if (oid_map.get(p.base_oid)) |base_obj| {
                const resolved = try applyGitDelta(alloc, base_obj.data, p.delta);
                const oid = computeGitOid(base_obj.kind, resolved);
                try oid_map.put(alloc, oid, .{ .kind = base_obj.kind, .data = resolved });
                try offset_map.put(alloc, p.obj_offset, oid);
                alloc.free(p.delta);
                _ = pending_refs.swapRemove(i);
                progress = true;
            }
        }
    }
    if (pending_refs.items.len > 0) return error.MissingDeltaBase;

    const commit_obj = oid_map.get(head_oid) orelse return error.MissingHeadCommit;
    if (commit_obj.kind != .commit) return error.InvalidHeadCommit;
    const root_tree_oid = parseCommitTreeOid(commit_obj.data) orelse return error.InvalidCommitTree;
    try checkoutTreeRecursive(alloc, &oid_map, root_tree_oid, "", mount);
}

fn parseCommitTreeOid(commit_data: []const u8) ?[20]u8 {
    var it = std.mem.splitScalar(u8, commit_data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.startsWith(u8, line, "tree ")) {
            return hexToBytes20(line[5..]);
        }
    }
    return null;
}

fn checkoutTreeRecursive(
    alloc: std.mem.Allocator,
    oid_map: *const std.AutoHashMapUnmanaged([20]u8, ResolvedObj),
    tree_oid: [20]u8,
    prefix: []const u8,
    mount: *mount_fs.MountEntry,
) !void {
    const tree_obj = oid_map.get(tree_oid) orelse return error.MissingTreeObject;
    if (tree_obj.kind != .tree) return error.InvalidTreeObject;

    const data = tree_obj.data;
    var pos: usize = 0;
    while (pos < data.len) {
        const sp = std.mem.indexOfScalarPos(u8, data, pos, ' ') orelse return error.InvalidTreeEntry;
        const mode_str = data[pos..sp];
        const nul = std.mem.indexOfScalarPos(u8, data, sp + 1, 0) orelse return error.InvalidTreeEntry;
        const name = data[sp + 1 .. nul];
        if (nul + 1 + 20 > data.len) return error.TruncatedTreeEntry;
        var child_oid: [20]u8 = undefined;
        @memcpy(&child_oid, data[nul + 1 ..][0..20]);
        pos = nul + 1 + 20;

        const rel = if (prefix.len == 0)
            try alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, name });
        defer alloc.free(rel);

        if (std.mem.eql(u8, mode_str, "40000") or std.mem.eql(u8, mode_str, "040000")) {
            try mount_fs.MountTable.insertDir(alloc, mount, rel, 0o755, 0);
            try checkoutTreeRecursive(alloc, oid_map, child_oid, rel, mount);
        } else if (std.mem.eql(u8, mode_str, "120000")) {
            const blob = oid_map.get(child_oid) orelse return error.MissingBlobObject;
            try mount_fs.MountTable.insertSymlink(alloc, mount, rel, try alloc.dupe(u8, blob.data), 0o777, 0);
        } else {
            const blob = oid_map.get(child_oid) orelse return error.MissingBlobObject;
            const perm: u32 = if (std.mem.eql(u8, mode_str, "100755")) 0o755 else 0o644;
            try mount_fs.MountTable.insertFile(alloc, mount, rel, try alloc.dupe(u8, blob.data), perm, 0);
        }
    }
}

test "parseAdvertisement and unpackPackIntoMount with commit, tree, blob, and OFS_DELTA" {
    const alloc = std.testing.allocator;
    const adv = "001e# service=git-upload-pack\n0000003c0123456789abcdef0123456789abcdef01234567 HEAD\x00ofs-delta\n0000";
    const head = parseAdvertisement(adv).?;
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", &head.oid_hex);

    // Build synthetic objects: blob1 ("hello"), blob2 (OFS_DELTA -> "hello!"), tree, commit
    const blob1_data = "hello";
    const blob1_oid = computeGitOid(.blob, blob1_data);

    // Delta: base_len=5, out_len=6, copy(0, 5), insert(1, "!")
    const delta_bytes = [_]u8{ 5, 6, 0x80 | 0x10, 5, 1, '!' };
    const blob2_data = "hello!";
    const blob2_oid = computeGitOid(.blob, blob2_data);

    var tree_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer tree_buf.deinit(alloc);
    try tree_buf.appendSlice(alloc, "100644 a.txt\x00");
    try tree_buf.appendSlice(alloc, &blob1_oid);
    try tree_buf.appendSlice(alloc, "100755 b.sh\x00");
    try tree_buf.appendSlice(alloc, &blob2_oid);
    const tree_oid = computeGitOid(.tree, tree_buf.items);
    var tree_hex: [40]u8 = undefined;
    _ = try std.fmt.bufPrint(&tree_hex, "{x}", .{&tree_oid});

    const commit_data = try std.fmt.allocPrint(alloc, "tree {s}\n\ninit\n", .{tree_hex});
    defer alloc.free(commit_data);
    const commit_oid = computeGitOid(.commit, commit_data);

    // Compress each object with zlib
    const compressZlib = struct {
        fn call(a: std.mem.Allocator, raw: []const u8) ![]u8 {
            var out = try std.Io.Writer.Allocating.initCapacity(a, 64);
            errdefer out.deinit();
            var win: [std.compress.flate.max_window_len]u8 = undefined;
            var comp = try std.compress.flate.Compress.init(&out.writer, &win, .zlib, .default);
            try comp.writer.writeAll(raw);
            try comp.writer.flush();
            try comp.finish();
            return out.toOwnedSlice();
        }
    }.call;

    const z_blob1 = try compressZlib(alloc, blob1_data);
    defer alloc.free(z_blob1);
    const z_delta = try compressZlib(alloc, &delta_bytes);
    defer alloc.free(z_delta);
    const z_tree = try compressZlib(alloc, tree_buf.items);
    defer alloc.free(z_tree);
    const z_commit = try compressZlib(alloc, commit_data);
    defer alloc.free(z_commit);

    var pack: std.ArrayListUnmanaged(u8) = .empty;
    defer pack.deinit(alloc);
    try pack.appendSlice(alloc, "PACK");
    try pack.appendSlice(alloc, &.{ 0, 0, 0, 2 });
    try pack.appendSlice(alloc, &.{ 0, 0, 0, 4 });

    const blob1_off = pack.items.len;
    try pack.append(alloc, (@as(u8, 3) << 4) | @as(u8, @truncate(blob1_data.len)));
    try pack.appendSlice(alloc, z_blob1);

    const ofs_off = pack.items.len;
    const back = ofs_off - blob1_off;
    try pack.append(alloc, (@as(u8, 6) << 4) | @as(u8, @truncate(delta_bytes.len)));
    try pack.append(alloc, @intCast(back));
    try pack.appendSlice(alloc, z_delta);

    try pack.append(alloc, (@as(u8, 2) << 4) | 0x80 | @as(u8, @truncate(tree_buf.items.len & 0x0f)));
    try pack.append(alloc, @intCast(tree_buf.items.len >> 4));
    try pack.appendSlice(alloc, z_tree);

    try pack.append(alloc, (@as(u8, 1) << 4) | 0x80 | @as(u8, @truncate(commit_data.len & 0x0f)));
    try pack.append(alloc, @intCast(commit_data.len >> 4));
    try pack.appendSlice(alloc, z_commit);

    var mt: mount_fs.MountTable = .{};
    defer mt.deinit(alloc);
    const m = try mt.addMount(alloc, "/opt/repo");
    try unpackPackIntoMount(alloc, pack.items, commit_oid, m);

    switch (try mt.resolve(alloc, "/opt/repo/a.txt", "/", true)) {
        .found => |f| try std.testing.expectEqualStrings("hello", f.node.data),
        else => return error.TestUnexpectedResult,
    }
    switch (try mt.resolve(alloc, "/opt/repo/b.sh", "/", true)) {
        .found => |f| {
            try std.testing.expectEqualStrings("hello!", f.node.data);
            try std.testing.expectEqual(@as(u32, 0o755), f.node.mode);
        },
        else => return error.TestUnexpectedResult,
    }
}
