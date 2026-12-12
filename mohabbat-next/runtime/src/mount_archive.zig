const std = @import("std");
const mount_fs = @import("mount_fs.zig");

pub const ArchiveFormat = enum {
    zip,
    gzip,
    xz,
    zstd,
    tar,
    unknown,
};

pub fn detectFormat(bytes: []const u8) ArchiveFormat {
    if (bytes.len >= 4 and
        bytes[0] == 'P' and bytes[1] == 'K' and
        ((bytes[2] == 3 and bytes[3] == 4) or (bytes[2] == 5 and bytes[3] == 6)))
    {
        return .zip;
    }
    if (bytes.len >= 2 and bytes[0] == 0x1f and bytes[1] == 0x8b) {
        return .gzip;
    }
    if (bytes.len >= 6 and std.mem.eql(u8, bytes[0..6], &.{ 0xfd, '7', 'z', 'X', 'Z', 0x00 })) {
        return .xz;
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], &.{ 0x28, 0xb5, 0x2f, 0xfd })) {
        return .zstd;
    }
    if (bytes.len >= 263 and std.mem.eql(u8, bytes[257..262], "ustar")) {
        return .tar;
    }
    return .unknown;
}

pub fn inflateBytes(alloc: std.mem.Allocator, comp: []const u8, container: std.compress.flate.Container) ![]u8 {
    if (container != .gzip) {
        var in_reader = std.Io.Reader.fixed(comp);
        var dec = std.compress.flate.Decompress.init(&in_reader, container, &.{});
        return dec.reader.allocRemaining(alloc, .unlimited);
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < comp.len) {
        var in_reader = std.Io.Reader.fixed(comp[pos..]);
        var dec = std.compress.flate.Decompress.init(&in_reader, .gzip, &.{});
        const part = try dec.reader.allocRemaining(alloc, .unlimited);
        defer alloc.free(part);
        try out.appendSlice(alloc, part);
        if (in_reader.seek == 0) break;
        pos += in_reader.seek;
        if (pos + 2 > comp.len or comp[pos] != 0x1f or comp[pos + 1] != 0x8b) break;
    }
    return out.toOwnedSlice(alloc);
}

pub fn decompressXz(alloc: std.mem.Allocator, comp: []const u8) ![]u8 {
    var in_reader = std.Io.Reader.fixed(comp);
    var dec = try std.compress.xz.Decompress.init(&in_reader, alloc, &.{});
    defer dec.deinit();
    return dec.reader.allocRemaining(alloc, .unlimited);
}

pub fn decompressZstd(alloc: std.mem.Allocator, comp: []const u8) ![]u8 {
    var in_reader = std.Io.Reader.fixed(comp);
    var dec = std.compress.zstd.Decompress.init(&in_reader, &.{}, .{});
    return dec.reader.allocRemaining(alloc, .unlimited);
}

pub fn stripComponentsPath(alloc: std.mem.Allocator, raw: []const u8, strip_components: usize) !?[]u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(alloc);

    var it = std.mem.splitAny(u8, raw, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(alloc, seg);
    }

    if (parts.items.len <= strip_components) return null;
    const kept = parts.items[strip_components..];
    var total: usize = 0;
    for (kept, 0..) |p, idx| {
        if (idx > 0) total += 1;
        total += p.len;
    }
    const out = try alloc.alloc(u8, total);
    var pos: usize = 0;
    for (kept, 0..) |p, idx| {
        if (idx > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos..][0..p.len], p);
        pos += p.len;
    }
    return out;
}

pub fn unpackZipIntoMount(
    alloc: std.mem.Allocator,
    mount: *mount_fs.MountEntry,
    bytes: []const u8,
    strip_components: usize,
) !void {
    if (bytes.len < 22) return error.InvalidZip;
    const min_scan = if (bytes.len > 65557) bytes.len - 65557 else 0;
    var eocd_off: ?usize = null;
    var pos: usize = bytes.len - 22;
    while (true) {
        if (std.mem.readInt(u32, bytes[pos..][0..4], .little) == 0x06054b50) {
            eocd_off = pos;
            break;
        }
        if (pos == min_scan) break;
        pos -= 1;
    }
    const eocd = eocd_off orelse return error.InvalidZip;
    const total_entries = std.mem.readInt(u16, bytes[eocd + 10 ..][0..2], .little);
    const cd_offset = std.mem.readInt(u32, bytes[eocd + 16 ..][0..4], .little);
    if (cd_offset > bytes.len) return error.InvalidZip;

    var cur: usize = cd_offset;
    for (0..total_entries) |_| {
        if (cur + 46 > bytes.len) return error.InvalidZip;
        if (std.mem.readInt(u32, bytes[cur..][0..4], .little) != 0x02014b50) return error.InvalidZip;

        const made_by = std.mem.readInt(u16, bytes[cur + 4 ..][0..2], .little);
        const method = std.mem.readInt(u16, bytes[cur + 10 ..][0..2], .little);
        const comp_size = std.mem.readInt(u32, bytes[cur + 20 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, bytes[cur + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, bytes[cur + 30 ..][0..2], .little);
        const comment_len = std.mem.readInt(u16, bytes[cur + 32 ..][0..2], .little);
        const ext_attrs = std.mem.readInt(u32, bytes[cur + 38 ..][0..4], .little);
        const lfh_off = std.mem.readInt(u32, bytes[cur + 42 ..][0..4], .little);

        if (cur + 46 + name_len + extra_len + comment_len > bytes.len) return error.InvalidZip;
        const raw_name = bytes[cur + 46 ..][0..name_len];
        cur += 46 + name_len + extra_len + comment_len;

        const rel_opt = try stripComponentsPath(alloc, raw_name, strip_components);
        const rel = rel_opt orelse continue;
        defer alloc.free(rel);

        const is_dir_name = raw_name.len > 0 and (raw_name[raw_name.len - 1] == '/' or raw_name[raw_name.len - 1] == '\\');
        const unix_mode: u32 = if ((made_by >> 8) == 3) (ext_attrs >> 16) else 0;
        const is_symlink = (unix_mode & 0o170000) == 0o120000;
        const is_dir = is_dir_name or (unix_mode & 0o170000) == 0o040000;
        const perm: u32 = if ((unix_mode & 0o777) != 0) (unix_mode & 0o777) else (if (is_dir) 0o755 else 0o644);

        if (is_dir) {
            try mount_fs.MountTable.insertDir(alloc, mount, rel, perm, 0);
            continue;
        }

        if (lfh_off + 30 > bytes.len) return error.InvalidZip;
        if (std.mem.readInt(u32, bytes[lfh_off..][0..4], .little) != 0x04034b50) return error.InvalidZip;
        const lfh_name_len = std.mem.readInt(u16, bytes[lfh_off + 26 ..][0..2], .little);
        const lfh_extra_len = std.mem.readInt(u16, bytes[lfh_off + 28 ..][0..2], .little);
        const data_off = lfh_off + 30 + lfh_name_len + lfh_extra_len;
        if (data_off + comp_size > bytes.len) return error.InvalidZip;
        const comp_slice = bytes[data_off..][0..comp_size];

        const data_owned: []u8 = switch (method) {
            0 => try alloc.dupe(u8, comp_slice),
            8 => try inflateBytes(alloc, comp_slice, .raw),
            else => return error.UnsupportedZipMethod,
        };

        if (is_symlink) {
            try mount_fs.MountTable.insertSymlink(alloc, mount, rel, data_owned, 0o777, 0);
        } else {
            try mount_fs.MountTable.insertFile(alloc, mount, rel, data_owned, perm, 0);
        }
    }
}

fn parseOctal(raw: []const u8) u64 {
    const trimmed = std.mem.trim(u8, raw, " \x00");
    if (trimmed.len == 0) return 0;
    return std.fmt.parseInt(u64, trimmed, 8) catch 0;
}

fn parseTarSize(raw: []const u8) u64 {
    if (raw.len == 12 and (raw[0] & 0x80) != 0) {
        if (raw[0] == 0x80) {
            return std.mem.readInt(u64, raw[4..12], .big);
        }
        return 0;
    }
    return parseOctal(raw);
}

fn trimCString(raw: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, raw, 0)) |z| return raw[0..z];
    return raw;
}

fn parsePaxKv(data: []const u8, path_override: *?[]u8, link_override: *?[]u8, alloc: std.mem.Allocator) !void {
    var pos: usize = 0;
    while (pos < data.len) {
        const sp = std.mem.indexOfScalarPos(u8, data, pos, ' ') orelse break;
        const rec_len = std.fmt.parseInt(usize, data[pos..sp], 10) catch break;
        if (rec_len == 0 or pos + rec_len > data.len) break;
        const rec = data[sp + 1 .. pos + rec_len];
        const trimmed = std.mem.trimEnd(u8, rec, "\n");
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            const k = trimmed[0..eq];
            const v = trimmed[eq + 1 ..];
            if (std.mem.eql(u8, k, "path")) {
                if (path_override.*) |old| alloc.free(old);
                path_override.* = try alloc.dupe(u8, v);
            } else if (std.mem.eql(u8, k, "linkpath")) {
                if (link_override.*) |old| alloc.free(old);
                link_override.* = try alloc.dupe(u8, v);
            }
        }
        pos += rec_len;
    }
}

pub fn unpackTarIntoMount(
    alloc: std.mem.Allocator,
    mount: *mount_fs.MountEntry,
    tar_bytes: []const u8,
    strip_components: usize,
) !void {
    var off: usize = 0;
    var next_long_name: ?[]u8 = null;
    defer if (next_long_name) |p| alloc.free(p);
    var next_long_link: ?[]u8 = null;
    defer if (next_long_link) |p| alloc.free(p);

    while (off + 512 <= tar_bytes.len) {
        const hdr = tar_bytes[off..][0..512];
        off += 512;

        var all_zero = true;
        for (hdr) |b| {
            if (b != 0) {
                all_zero = false;
                break;
            }
        }
        if (all_zero) continue;

        const size_u64 = parseTarSize(hdr[124..136]);
        const size: usize = std.math.cast(usize, size_u64) orelse return error.TarEntryTooLarge;
        if (off + size > tar_bytes.len) return error.TruncatedTar;
        const payload = tar_bytes[off..][0..size];
        const padded = (size + 511) & ~@as(usize, 511);
        off += @min(padded, tar_bytes.len - off);

        const typeflag = hdr[156];
        if (typeflag == 'L') {
            if (next_long_name) |old| alloc.free(old);
            next_long_name = try alloc.dupe(u8, trimCString(payload));
            continue;
        }
        if (typeflag == 'K') {
            if (next_long_link) |old| alloc.free(old);
            next_long_link = try alloc.dupe(u8, trimCString(payload));
            continue;
        }
        if (typeflag == 'x') {
            try parsePaxKv(payload, &next_long_name, &next_long_link, alloc);
            continue;
        }
        if (typeflag == 'g') {
            continue;
        }

        const raw_name = if (next_long_name) |ln|
            ln
        else blk: {
            const name_part = trimCString(hdr[0..100]);
            const prefix_part = if (std.mem.eql(u8, hdr[257..262], "ustar")) trimCString(hdr[345..500]) else "";
            if (prefix_part.len > 0) {
                const combined = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix_part, name_part });
                next_long_name = combined;
                break :blk combined;
            }
            break :blk name_part;
        };
        defer {
            if (next_long_name) |ln| {
                alloc.free(ln);
                next_long_name = null;
            }
        }

        const raw_link = if (next_long_link) |ll| ll else trimCString(hdr[157..257]);
        defer {
            if (next_long_link) |ll| {
                alloc.free(ll);
                next_long_link = null;
            }
        }

        const rel_opt = try stripComponentsPath(alloc, raw_name, strip_components);
        const rel = rel_opt orelse continue;
        defer alloc.free(rel);

        if (std.mem.startsWith(u8, rel, ".PKGINFO") or std.mem.startsWith(u8, rel, ".SIGN.")) {
            continue;
        }

        const mode: u32 = @intCast(parseOctal(hdr[100..108]) & 0o777);
        const mtime_ns: i64 = @as(i64, @intCast(parseOctal(hdr[136..148]))) * std.time.ns_per_s;

        switch (typeflag) {
            '5' => {
                try mount_fs.MountTable.insertDir(alloc, mount, rel, if (mode != 0) mode else 0o755, mtime_ns);
            },
            '2' => {
                try mount_fs.MountTable.insertSymlink(alloc, mount, rel, try alloc.dupe(u8, raw_link), 0o777, mtime_ns);
            },
            '1' => {
                const target_rel = (try stripComponentsPath(alloc, raw_link, strip_components)) orelse continue;
                defer alloc.free(target_rel);
                const mount_base = std.mem.trimEnd(u8, mount.mount_path, "/");
                const abs_target = if (mount_base.len == 0)
                    try std.fmt.allocPrint(alloc, "/{s}", .{target_rel})
                else
                    try std.fmt.allocPrint(alloc, "{s}/{s}", .{ mount_base, target_rel });
                try mount_fs.MountTable.insertSymlink(alloc, mount, rel, abs_target, 0o777, mtime_ns);
            },
            0, '0', '7' => {
                try mount_fs.MountTable.insertFile(
                    alloc,
                    mount,
                    rel,
                    try alloc.dupe(u8, payload),
                    if (mode != 0) mode else 0o644,
                    mtime_ns,
                );
            },
            else => {},
        }
    }
}

pub fn unpackArchiveIntoMount(
    alloc: std.mem.Allocator,
    mount: *mount_fs.MountEntry,
    bytes: []const u8,
    strip_components: usize,
) !void {
    switch (detectFormat(bytes)) {
        .zip => try unpackZipIntoMount(alloc, mount, bytes, strip_components),
        .tar => try unpackTarIntoMount(alloc, mount, bytes, strip_components),
        .gzip => {
            const decompressed = try inflateBytes(alloc, bytes, .gzip);
            defer alloc.free(decompressed);
            if (detectFormat(decompressed) == .tar) {
                try unpackTarIntoMount(alloc, mount, decompressed, strip_components);
            } else {
                return error.UnsupportedArchiveFormat;
            }
        },
        .xz => {
            const decompressed = try decompressXz(alloc, bytes);
            defer alloc.free(decompressed);
            if (detectFormat(decompressed) == .tar) {
                try unpackTarIntoMount(alloc, mount, decompressed, strip_components);
            } else {
                return error.UnsupportedArchiveFormat;
            }
        },
        .zstd => {
            const decompressed = try decompressZstd(alloc, bytes);
            defer alloc.free(decompressed);
            if (detectFormat(decompressed) == .tar) {
                try unpackTarIntoMount(alloc, mount, decompressed, strip_components);
            } else {
                return error.UnsupportedArchiveFormat;
            }
        },
        .unknown => return error.UnsupportedArchiveFormat,
    }
}

test "unpackArchiveIntoMount handles synthetic ZIP and TAR" {
    const alloc = std.testing.allocator;
    var mt: mount_fs.MountTable = .{};
    defer mt.deinit(alloc);

    // Build a minimal uncompressed ZIP with one file "hello/world.txt" (0o755)
    const name = "hello/world.txt";
    const data = "hi";
    var zip_buf: [256]u8 = undefined;
    var zlen: usize = 0;

    // LFH
    std.mem.writeInt(u32, zip_buf[zlen..][0..4], 0x04034b50, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 8 ..][0..2], 0, .little); // STORE
    std.mem.writeInt(u16, zip_buf[zlen + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 14 ..][0..4], 0, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 18 ..][0..4], data.len, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 22 ..][0..4], data.len, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 26 ..][0..2], name.len, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 28 ..][0..2], 0, .little);
    @memcpy(zip_buf[zlen + 30 ..][0..name.len], name);
    @memcpy(zip_buf[zlen + 30 + name.len ..][0..data.len], data);
    const cd_off: u32 = @intCast(30 + name.len + data.len);
    zlen = cd_off;

    // CDFH
    std.mem.writeInt(u32, zip_buf[zlen..][0..4], 0x02014b50, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 4 ..][0..2], (3 << 8) | 20, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 6 ..][0..2], 20, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 8 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 14 ..][0..2], 0, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 16 ..][0..4], 0, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 20 ..][0..4], data.len, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 24 ..][0..4], data.len, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 28 ..][0..2], name.len, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 30 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 32 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 36 ..][0..2], 0, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 38 ..][0..4], 0o100755 << 16, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 42 ..][0..4], 0, .little);
    @memcpy(zip_buf[zlen + 46 ..][0..name.len], name);
    const cd_size: u32 = @intCast(46 + name.len);
    zlen += cd_size;

    // EOCD
    std.mem.writeInt(u32, zip_buf[zlen..][0..4], 0x06054b50, .little);
    @memset(zip_buf[zlen + 4 .. zlen + 8], 0);
    std.mem.writeInt(u16, zip_buf[zlen + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 12 ..][0..4], cd_size, .little);
    std.mem.writeInt(u32, zip_buf[zlen + 16 ..][0..4], cd_off, .little);
    std.mem.writeInt(u16, zip_buf[zlen + 20 ..][0..2], 0, .little);
    zlen += 22;

    const m = try mt.addMount(alloc, "/opt/test");
    try unpackArchiveIntoMount(alloc, m, zip_buf[0..zlen], 0);

    switch (try mt.resolve(alloc, "/opt/test/hello/world.txt", "/", true)) {
        .found => |f| {
            try std.testing.expectEqualStrings("hi", f.node.data);
            try std.testing.expectEqual(@as(u32, 0o755), f.node.mode);
        },
        else => return error.TestUnexpectedResult,
    }
}
