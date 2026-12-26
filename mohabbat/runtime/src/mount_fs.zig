const std = @import("std");
const pal_abi = @import("pal_abi");
const mount_args = @import("mount_args.zig");
const mount_user = @import("mount_user.zig");

pub const NodeKind = enum {
    file,
    dir,
    symlink,
};

pub const VfsNode = struct {
    kind: NodeKind,
    mode: u32,
    mtime_ns: i64 = 0,
    size_override: ?u64 = null,
    borrowed: bool = false,
    data: []u8 = &.{},
    target: []u8 = &.{},
    children: std.StringHashMapUnmanaged(*VfsNode) = .empty,

    pub fn deinit(self: *VfsNode, alloc: std.mem.Allocator) void {
        switch (self.kind) {
            .file => if (!self.borrowed and self.data.len > 0) alloc.free(self.data),
            .symlink => if (self.target.len > 0) alloc.free(self.target),
            .dir => {
                var it = self.children.iterator();
                while (it.next()) |entry| {
                    alloc.free(entry.key_ptr.*);
                    entry.value_ptr.*.deinit(alloc);
                    alloc.destroy(entry.value_ptr.*);
                }
                self.children.deinit(alloc);
            },
        }
    }
};

pub const MountEntry = struct {
    mount_path: []u8,
    root: *VfsNode,
    lazy_tc_idx: ?u16 = null,
    lazy_loaded: bool = true,
    lazy_failed: bool = false,
    lazy_root_prefixes: []const []const u8 = &.{},
    user_server: ?*mount_user.UserMountServer = null,

    pub fn deinit(self: *MountEntry, alloc: std.mem.Allocator) void {
        if (self.user_server) |srv| {
            srv.close();
            srv.releaseRef();
            self.user_server = null;
        }
        self.root.deinit(alloc);
        alloc.destroy(self.root);
        alloc.free(self.mount_path);
    }

    pub fn covers(self: *const MountEntry, norm_path: []const u8) bool {
        if (std.mem.eql(u8, self.mount_path, "/")) return true;
        if (std.mem.eql(u8, norm_path, self.mount_path)) return true;
        if (norm_path.len > self.mount_path.len and
            std.mem.startsWith(u8, norm_path, self.mount_path) and
            norm_path[self.mount_path.len] == '/')
        {
            return true;
        }
        return false;
    }

    pub fn relPath(self: *const MountEntry, norm_path: []const u8) ?[]const u8 {
        if (!self.covers(norm_path)) return null;
        if (std.mem.eql(u8, self.mount_path, "/")) {
            if (norm_path.len <= 1) return "";
            return norm_path[1..];
        }
        if (norm_path.len == self.mount_path.len) return "";
        return norm_path[self.mount_path.len + 1 ..];
    }

    fn lookupDirect(self: *const MountEntry, rel: []const u8) ?*VfsNode {
        var cur: *VfsNode = self.root;
        if (rel.len == 0) return cur;
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (cur.kind != .dir) return null;
            cur = cur.children.get(seg) orelse return null;
        }
        return cur;
    }
};

pub const DirItem = struct {
    name: []u8,
    kind: u32,
};

pub const OpenMemFile = struct {
    alloc: std.mem.Allocator,
    data: []const u8,
    offset: usize = 0,

    pub fn deinit(self: *OpenMemFile) void {
        self.alloc.destroy(self);
    }
};

pub const OpenMemDir = struct {
    alloc: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(DirItem) = .empty,
    cursor: usize = 0,

    pub fn deinit(self: *OpenMemDir) void {
        for (self.entries.items) |e| self.alloc.free(e.name);
        self.entries.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn readPacked(self: *OpenMemDir, out_buf: []u8) usize {
        var written: usize = 0;
        while (self.cursor < self.entries.items.len) {
            const item = self.entries.items[self.cursor];
            const need = 1 + item.name.len + 1;
            if (written + need > out_buf.len) {
                break;
            }
            out_buf[written] = @intCast(item.kind);
            @memcpy(out_buf[written + 1 ..][0..item.name.len], item.name);
            out_buf[written + 1 + item.name.len] = 0;
            written += need;
            self.cursor += 1;
        }
        return written;
    }
};

pub const ResolveResult = union(enum) {
    found: struct {
        node: *VfsNode,
        mount: *MountEntry,
        synthetic_dir: bool = false,
    },
    synthetic_dir,
    not_found,
    err: u32,
};

pub const MountTable = struct {
    mounts: std.ArrayListUnmanaged(*MountEntry) = .empty,

    pub fn deinit(self: *MountTable, alloc: std.mem.Allocator) void {
        for (self.mounts.items) |m| {
            m.deinit(alloc);
            alloc.destroy(m);
        }
        self.mounts.deinit(alloc);
        self.* = .{};
    }

    pub fn isEmpty(self: *const MountTable) bool {
        return self.mounts.items.len == 0;
    }

    pub fn addMount(self: *MountTable, alloc: std.mem.Allocator, mount_path: []const u8) !*MountEntry {
        const norm = try mount_args.normalizePosixMountPath(alloc, mount_path);
        errdefer alloc.free(norm);

        const root = try alloc.create(VfsNode);
        errdefer alloc.destroy(root);
        root.* = .{
            .kind = .dir,
            .mode = 0o755,
        };

        const m = try alloc.create(MountEntry);
        errdefer alloc.destroy(m);
        m.* = .{
            .mount_path = norm,
            .root = root,
        };
        try self.mounts.append(alloc, m);
        return m;
    }

    pub fn removeMount(self: *MountTable, alloc: std.mem.Allocator, target: *MountEntry) void {
        for (self.mounts.items, 0..) |m, idx| {
            if (m == target) {
                _ = self.mounts.orderedRemove(idx);
                m.deinit(alloc);
                alloc.destroy(m);
                return;
            }
        }
    }

    pub fn addUserMount(self: *MountTable, alloc: std.mem.Allocator, mount_path: []const u8, server: *mount_user.UserMountServer) !*MountEntry {
        const norm = try mount_args.normalizePosixMountPath(alloc, mount_path);
        errdefer alloc.free(norm);

        for (self.mounts.items) |existing| {
            if (std.mem.eql(u8, existing.mount_path, norm)) {
                return error.AlreadyExists;
            }
        }

        const root = try alloc.create(VfsNode);
        errdefer alloc.destroy(root);
        root.* = .{
            .kind = .dir,
            .mode = 0o755,
        };

        const m = try alloc.create(MountEntry);
        errdefer alloc.destroy(m);
        server.addRef();
        m.* = .{
            .mount_path = norm,
            .root = root,
            .user_server = server,
        };
        try self.mounts.append(alloc, m);
        return m;
    }

    pub fn removeUserMountByServer(self: *MountTable, alloc: std.mem.Allocator, server: *mount_user.UserMountServer) void {
        for (self.mounts.items, 0..) |m, idx| {
            if (m.user_server == server) {
                _ = self.mounts.orderedRemove(idx);
                m.deinit(alloc);
                alloc.destroy(m);
                return;
            }
        }
    }

    pub const UserMountHit = struct {
        server: *mount_user.UserMountServer,
        rel_path: []u8,
    };

    pub fn findUserMountForPath(self: *const MountTable, alloc: std.mem.Allocator, raw_path: []const u8, cwd: []const u8) !?UserMountHit {
        if (self.mounts.items.len == 0) return null;
        const norm = normalizeGuestPath(alloc, raw_path, cwd) catch return null;
        defer alloc.free(norm);

        var i: usize = self.mounts.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.mounts.items[i];
            if (m.user_server) |srv| {
                if (m.relPath(norm)) |rel| {
                    return .{
                        .server = srv,
                        .rel_path = try alloc.dupe(u8, rel),
                    };
                }
            } else if (m.relPath(norm)) |rel| {
                if (m.lookupDirect(rel) != null) return null;
            }
        }
        return null;
    }

    fn ensureParentDir(alloc: std.mem.Allocator, root: *VfsNode, rel: []const u8, mtime_ns: i64) !struct { parent: *VfsNode, leaf: []const u8 } {
        var cur = root;
        var last_slash: ?usize = std.mem.lastIndexOfScalar(u8, rel, '/');
        _ = &last_slash;
        var it = std.mem.splitScalar(u8, rel, '/');
        var prev_seg: ?[]const u8 = null;
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (prev_seg) |dir_name| {
                if (cur.children.get(dir_name)) |existing| {
                    if (existing.kind != .dir) return error.NotDir;
                    cur = existing;
                } else {
                    const key = try alloc.dupe(u8, dir_name);
                    errdefer alloc.free(key);
                    const node = try alloc.create(VfsNode);
                    errdefer alloc.destroy(node);
                    node.* = .{
                        .kind = .dir,
                        .mode = 0o755,
                        .mtime_ns = mtime_ns,
                    };
                    try cur.children.put(alloc, key, node);
                    cur = node;
                }
            }
            prev_seg = seg;
        }
        return .{ .parent = cur, .leaf = prev_seg orelse "" };
    }

    pub fn insertDir(alloc: std.mem.Allocator, mount: *MountEntry, rel_path: []const u8, mode: u32, mtime_ns: i64) !void {
        const trimmed = std.mem.trim(u8, rel_path, "/");
        if (trimmed.len == 0) return;
        const p = try ensureParentDir(alloc, mount.root, trimmed, mtime_ns);
        if (p.leaf.len == 0) return;
        if (p.parent.children.get(p.leaf)) |existing| {
            if (existing.kind == .dir) {
                if (mode != 0) existing.mode = mode;
                return;
            }
            return;
        }
        const key = try alloc.dupe(u8, p.leaf);
        errdefer alloc.free(key);
        const node = try alloc.create(VfsNode);
        errdefer alloc.destroy(node);
        node.* = .{
            .kind = .dir,
            .mode = if (mode != 0) mode else 0o755,
            .mtime_ns = mtime_ns,
        };
        try p.parent.children.put(alloc, key, node);
    }

    pub fn insertFile(alloc: std.mem.Allocator, mount: *MountEntry, rel_path: []const u8, data_owned: []u8, mode: u32, mtime_ns: i64) !void {
        const trimmed = std.mem.trim(u8, rel_path, "/");
        if (trimmed.len == 0) {
            alloc.free(data_owned);
            return;
        }
        const p = try ensureParentDir(alloc, mount.root, trimmed, mtime_ns);
        if (p.leaf.len == 0) {
            alloc.free(data_owned);
            return;
        }
        if (p.parent.children.fetchRemove(p.leaf)) |old| {
            alloc.free(old.key);
            old.value.deinit(alloc);
            alloc.destroy(old.value);
        }
        const key = try alloc.dupe(u8, p.leaf);
        errdefer alloc.free(key);
        const node = try alloc.create(VfsNode);
        errdefer alloc.destroy(node);
        node.* = .{
            .kind = .file,
            .mode = if (mode != 0) mode else 0o644,
            .mtime_ns = mtime_ns,
            .data = data_owned,
        };
        try p.parent.children.put(alloc, key, node);
    }

    pub fn insertStaticFile(alloc: std.mem.Allocator, mount: *MountEntry, rel_path: []const u8, data_borrowed: []const u8, mode: u32, mtime_ns: i64) !void {
        const trimmed = std.mem.trim(u8, rel_path, "/");
        if (trimmed.len == 0) return;
        const p = try ensureParentDir(alloc, mount.root, trimmed, mtime_ns);
        if (p.leaf.len == 0) return;
        if (p.parent.children.fetchRemove(p.leaf)) |old| {
            alloc.free(old.key);
            old.value.deinit(alloc);
            alloc.destroy(old.value);
        }
        const key = try alloc.dupe(u8, p.leaf);
        errdefer alloc.free(key);
        const node = try alloc.create(VfsNode);
        errdefer alloc.destroy(node);
        node.* = .{
            .kind = .file,
            .mode = if (mode != 0) mode else 0o755,
            .mtime_ns = mtime_ns,
            .borrowed = true,
            .data = @constCast(data_borrowed),
        };
        try p.parent.children.put(alloc, key, node);
    }

    pub fn insertSymlink(alloc: std.mem.Allocator, mount: *MountEntry, rel_path: []const u8, target_owned: []u8, mode: u32, mtime_ns: i64) !void {
        const trimmed = std.mem.trim(u8, rel_path, "/");
        if (trimmed.len == 0) {
            alloc.free(target_owned);
            return;
        }
        const p = try ensureParentDir(alloc, mount.root, trimmed, mtime_ns);
        if (p.leaf.len == 0) {
            alloc.free(target_owned);
            return;
        }
        if (p.parent.children.fetchRemove(p.leaf)) |old| {
            alloc.free(old.key);
            old.value.deinit(alloc);
            alloc.destroy(old.value);
        }
        const key = try alloc.dupe(u8, p.leaf);
        errdefer alloc.free(key);
        const node = try alloc.create(VfsNode);
        errdefer alloc.destroy(node);
        node.* = .{
            .kind = .symlink,
            .mode = if (mode != 0) mode else 0o777,
            .mtime_ns = mtime_ns,
            .target = target_owned,
        };
        try p.parent.children.put(alloc, key, node);
    }

    pub fn isAncestorOfAnyMount(self: *const MountTable, norm_path: []const u8) bool {
        if (std.mem.eql(u8, norm_path, "/")) return self.mounts.items.len > 0;
        for (self.mounts.items) |m| {
            if (std.mem.eql(u8, m.mount_path, norm_path)) return true;
            if (m.mount_path.len > norm_path.len and
                std.mem.startsWith(u8, m.mount_path, norm_path) and
                m.mount_path[norm_path.len] == '/')
            {
                return true;
            }
        }
        return false;
    }

    /// Normalize a guest path relative to `cwd`. Accepts `/` or `\` separators.
    pub fn normalizeGuestPath(alloc: std.mem.Allocator, raw: []const u8, cwd: []const u8) ![]u8 {
        if (raw.len == 0) return error.InvalidPath;
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        defer parts.deinit(alloc);

        const is_abs = raw[0] == '/' or raw[0] == '\\';
        if (!is_abs and cwd.len > 0) {
            var cwd_it = std.mem.splitAny(u8, cwd, "/\\");
            while (cwd_it.next()) |seg| {
                if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
                if (std.mem.eql(u8, seg, "..")) {
                    if (parts.items.len > 0) _ = parts.pop();
                    continue;
                }
                try parts.append(alloc, seg);
            }
        }

        var it = std.mem.splitAny(u8, raw, "/\\");
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                if (parts.items.len > 0) _ = parts.pop();
                continue;
            }
            try parts.append(alloc, seg);
        }
        if (parts.items.len == 0) return alloc.dupe(u8, "/");
        var total: usize = 0;
        for (parts.items) |p| total += 1 + p.len;
        const out = try alloc.alloc(u8, total);
        var pos: usize = 0;
        for (parts.items) |p| {
            out[pos] = '/';
            pos += 1;
            @memcpy(out[pos..][0..p.len], p);
            pos += p.len;
        }
        return out;
    }

    const LookupHit = struct {
        node: *VfsNode,
        mount: *MountEntry,
    };

    fn lookupDirectWithMount(self: *const MountTable, norm_path: []const u8) ?LookupHit {
        var i: usize = self.mounts.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.mounts.items[i];
            if (m.relPath(norm_path)) |rel| {
                if (m.lookupDirect(rel)) |node| return .{ .node = node, .mount = m };
            }
        }
        return null;
    }

    pub fn insertShallowNode(
        alloc: std.mem.Allocator,
        mount: *MountEntry,
        rel_path: []const u8,
        kind: NodeKind,
        mode: u32,
        size: u64,
        mtime_ns: i64,
        link_target: []const u8,
    ) !void {
        if (rel_path.len == 0) {
            mount.root.mode = mode;
            mount.root.mtime_ns = mtime_ns;
            return;
        }
        switch (kind) {
            .dir => try insertDir(alloc, mount, rel_path, mode, mtime_ns),
            .symlink => {
                const target_dup = try alloc.dupe(u8, link_target);
                errdefer alloc.free(target_dup);
                try insertSymlink(alloc, mount, rel_path, target_dup, mode, mtime_ns);
            },
            .file => {
                const res = try ensureParentDir(alloc, mount.root, rel_path, mtime_ns);
                if (res.leaf.len == 0) return;
                if (res.parent.children.get(res.leaf)) |existing| {
                    if (existing.kind == .file and existing.data.len == 0) {
                        existing.mode = mode;
                        existing.mtime_ns = mtime_ns;
                        existing.size_override = size;
                    }
                    return;
                }
                const key = try alloc.dupe(u8, res.leaf);
                errdefer alloc.free(key);
                const node = try alloc.create(VfsNode);
                errdefer alloc.destroy(node);
                node.* = .{
                    .kind = .file,
                    .mode = mode,
                    .mtime_ns = mtime_ns,
                    .size_override = size,
                };
                try res.parent.children.put(alloc, key, node);
            },
        }
    }

    pub fn unloadedToolchainForPath(self: *const MountTable, alloc: std.mem.Allocator, raw_path: []const u8, cwd: []const u8) ?u16 {
        if (self.mounts.items.len == 0) return null;
        const norm = normalizeGuestPath(alloc, raw_path, cwd) catch return null;
        defer alloc.free(norm);
        // Never trigger an unloaded toolchain (e.g. rust's /opt/rust/lib) from ld-musl LD_LIBRARY_PATH .so probes.
        if (std.mem.endsWith(u8, norm, ".so") or std.mem.indexOf(u8, norm, ".so.") != null) {
            return null;
        }
        var i: usize = self.mounts.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.mounts.items[i];
            if (!m.lazy_loaded) {
                if (m.lazy_tc_idx) |tc_idx| {
                    if (!std.mem.eql(u8, m.mount_path, "/") and m.covers(norm)) {
                        return tc_idx;
                    }
                    if (std.mem.eql(u8, m.mount_path, "/")) {
                        for (m.lazy_root_prefixes) |pfx| {
                            if (std.mem.startsWith(u8, norm, pfx)) return tc_idx;
                        }
                    }
                }
            }
        }
        return null;
    }

    pub fn resolve(self: *const MountTable, alloc: std.mem.Allocator, raw_path: []const u8, cwd: []const u8, follow_final: bool) !ResolveResult {
        if (self.mounts.items.len == 0) return .not_found;
        var cur_path = try normalizeGuestPath(alloc, raw_path, cwd);
        defer alloc.free(cur_path);

        var hops: usize = 0;
        while (true) {
            // Walk components of cur_path to follow intermediate symlinks inside mounts.
            var prefix_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer prefix_buf.deinit(alloc);

            var it = std.mem.splitScalar(u8, cur_path[1..], '/');
            var restarted = false;
            var final_hit: ?LookupHit = null;

            if (cur_path.len == 1) {
                final_hit = self.lookupDirectWithMount("/");
            } else {
                while (it.next()) |seg| {
                    if (seg.len == 0) continue;
                    try prefix_buf.append(alloc, '/');
                    try prefix_buf.appendSlice(alloc, seg);
                    const has_more = it.rest().len > 0;
                    if (self.lookupDirectWithMount(prefix_buf.items)) |hit| {
                        const node = hit.node;
                        if (node.kind == .symlink and (has_more or follow_final)) {
                            hops += 1;
                            if (hops > 40) return .{ .err = pal_abi.ERROR_IO };
                            const parent = if (std.mem.lastIndexOfScalar(u8, prefix_buf.items, '/')) |idx|
                                (if (idx == 0) "/" else prefix_buf.items[0..idx])
                            else
                                "/";
                            const resolved_target = if (node.target.len > 0 and node.target[0] == '/')
                                try normalizeGuestPath(alloc, node.target, "/")
                            else
                                try normalizeGuestPath(alloc, node.target, parent);
                            defer alloc.free(resolved_target);

                            const next_full = if (has_more)
                                try std.fmt.allocPrint(alloc, "{s}/{s}", .{
                                    if (std.mem.eql(u8, resolved_target, "/")) "" else resolved_target,
                                    it.rest(),
                                })
                            else
                                try alloc.dupe(u8, resolved_target);
                            alloc.free(cur_path);
                            cur_path = try normalizeGuestPath(alloc, next_full, "/");
                            alloc.free(next_full);
                            restarted = true;
                            break;
                        }
                        if (has_more and node.kind != .dir) {
                            return .{ .err = pal_abi.ERROR_NOTDIR };
                        }
                        if (!has_more) final_hit = hit;
                    } else {
                        final_hit = null;
                    }
                }
            }

            if (restarted) continue;
            if (final_hit) |h| {
                return .{ .found = .{ .node = h.node, .mount = h.mount } };
            }
            if (self.isAncestorOfAnyMount(cur_path)) {
                return .synthetic_dir;
            }
            return .not_found;
        }
    }

    pub fn fillStat(node: *const VfsNode, out_stat: *pal_abi.AbiStat) void {
        out_stat.* = .{
            .kind = switch (node.kind) {
                .file => pal_abi.STAT_KIND_FILE,
                .dir => pal_abi.STAT_KIND_DIR,
                .symlink => pal_abi.STAT_KIND_SYMLINK,
            },
            .mode = node.mode,
            .size = switch (node.kind) {
                .file => node.size_override orelse node.data.len,
                .symlink => node.target.len,
                .dir => 0,
            },
            .mtime_ns = node.mtime_ns,
            .nlink = 1,
            .ino = @intFromPtr(node),
            .dev = 0x4d484254,
            .blksize = 4096,
            .valid_mask = (1 << 0) | (1 << 1) | (1 << 3) | (1 << 6) | (1 << 10),
        };
    }

    pub fn fillSyntheticDirStat(out_stat: *pal_abi.AbiStat) void {
        out_stat.* = .{
            .kind = pal_abi.STAT_KIND_DIR,
            .mode = 0o755,
            .nlink = 1,
            .blksize = 4096,
            .valid_mask = (1 << 6) | (1 << 10),
        };
    }

    pub fn isReadOnlyTarget(self: *const MountTable, alloc: std.mem.Allocator, raw_path: []const u8, cwd: []const u8) bool {
        if (self.mounts.items.len == 0) return false;
        const norm = normalizeGuestPath(alloc, raw_path, cwd) catch return false;
        defer alloc.free(norm);

        var i: usize = self.mounts.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.mounts.items[i];
            if (m.user_server) |srv| {
                if (m.covers(norm)) return srv.readonly;
                continue;
            }
            if (std.mem.eql(u8, m.mount_path, "/")) {
                if (m.relPath(norm)) |rel| {
                    if (m.lookupDirect(rel) != null) return true;
                }
            } else if (m.covers(norm)) {
                return true;
            }
        }
        return false;
    }

    pub fn openDirEntries(self: *const MountTable, alloc: std.mem.Allocator, raw_path: []const u8, cwd: []const u8) !?*OpenMemDir {
        if (self.mounts.items.len == 0) return null;
        const norm = try normalizeGuestPath(alloc, raw_path, cwd);
        defer alloc.free(norm);

        var seen: std.StringHashMapUnmanaged(u32) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| alloc.free(k.*);
            seen.deinit(alloc);
        }

        var matched_any = false;
        var i: usize = self.mounts.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.mounts.items[i];
            if (m.relPath(norm)) |rel| {
                if (m.lookupDirect(rel)) |node| {
                    if (node.kind == .dir) {
                        matched_any = true;
                        var cit = node.children.iterator();
                        while (cit.next()) |entry| {
                            if (!seen.contains(entry.key_ptr.*)) {
                                const k = try alloc.dupe(u8, entry.key_ptr.*);
                                const kind: u32 = switch (entry.value_ptr.*.kind) {
                                    .file => pal_abi.STAT_KIND_FILE,
                                    .dir => pal_abi.STAT_KIND_DIR,
                                    .symlink => pal_abi.STAT_KIND_SYMLINK,
                                };
                                try seen.put(alloc, k, kind);
                            }
                        }
                    }
                }
            }
        }

        const prefix = if (std.mem.eql(u8, norm, "/")) "/" else norm;
        for (self.mounts.items) |m| {
            if (std.mem.eql(u8, m.mount_path, "/")) continue;
            if (std.mem.eql(u8, prefix, "/")) {
                const rest = m.mount_path[1..];
                const child = if (std.mem.indexOfScalar(u8, rest, '/')) |sl| rest[0..sl] else rest;
                if (child.len > 0) {
                    matched_any = true;
                    if (!seen.contains(child)) {
                        try seen.put(alloc, try alloc.dupe(u8, child), pal_abi.STAT_KIND_DIR);
                    }
                }
            } else if (m.mount_path.len > prefix.len and
                std.mem.startsWith(u8, m.mount_path, prefix) and
                m.mount_path[prefix.len] == '/')
            {
                const rest = m.mount_path[prefix.len + 1 ..];
                const child = if (std.mem.indexOfScalar(u8, rest, '/')) |sl| rest[0..sl] else rest;
                if (child.len > 0) {
                    matched_any = true;
                    if (!seen.contains(child)) {
                        try seen.put(alloc, try alloc.dupe(u8, child), pal_abi.STAT_KIND_DIR);
                    }
                }
            }
        }

        if (!matched_any) return null;
        const dir = try alloc.create(OpenMemDir);
        errdefer alloc.destroy(dir);
        dir.* = .{ .alloc = alloc };
        errdefer dir.deinit();

        var sit = seen.iterator();
        while (sit.next()) |e| {
            try dir.entries.append(alloc, .{
                .name = try alloc.dupe(u8, e.key_ptr.*),
                .kind = e.value_ptr.*,
            });
        }
        return dir;
    }
};

pub const MergedEnv = struct {
    packed_buf: []u8 = &.{},
    count: u32 = 0,

    pub fn deinit(self: *MergedEnv, alloc: std.mem.Allocator) void {
        if (self.packed_buf.len > 0) alloc.free(self.packed_buf);
        self.* = .{};
    }
};

pub fn buildMergedEnv(alloc: std.mem.Allocator, base_env_packed: []const u8, specs: []const mount_args.MountSpec, path_list_sep: u8) !MergedEnv {
    return buildMergedEnvWithPath(alloc, base_env_packed, specs, path_list_sep, null);
}

pub fn buildMergedEnvWithPath(alloc: std.mem.Allocator, base_env_packed: []const u8, specs: []const mount_args.MountSpec, path_list_sep: u8, extra_path_dir: ?[]const u8) !MergedEnv {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    defer keys.deinit(alloc);
    var vals: std.ArrayListUnmanaged([]const u8) = .empty;
    defer vals.deinit(alloc);
    var owned_strings: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned_strings.items) |s| alloc.free(s);
        owned_strings.deinit(alloc);
    }

    var it = std.mem.splitScalar(u8, base_env_packed, 0);
    while (it.next()) |kv| {
        if (kv.len == 0) continue;
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            try keys.append(alloc, kv[0..eq]);
            try vals.append(alloc, kv[eq + 1 ..]);
        }
    }

    const setIfMissing = struct {
        fn call(
            a: std.mem.Allocator,
            ks: *std.ArrayListUnmanaged([]const u8),
            vs: *std.ArrayListUnmanaged([]const u8),
            k: []const u8,
            v: []const u8,
        ) !void {
            for (ks.items) |ek| {
                if (std.ascii.eqlIgnoreCase(ek, k)) return;
            }
            try ks.append(a, k);
            try vs.append(a, v);
        }
    }.call;

    var extra_bins: std.ArrayListUnmanaged([]u8) = .empty;
    defer extra_bins.deinit(alloc);

    if (extra_path_dir) |ep| {
        if (ep.len > 0) {
            const b = try alloc.dupe(u8, ep);
            try owned_strings.append(alloc, b);
            try extra_bins.append(alloc, b);
        }
    }

    for (specs) |sp| {
        switch (sp.kind) {
            .toolchain_zig => {
                const b = try alloc.dupe(u8, sp.mount_path);
                try owned_strings.append(alloc, b);
                try extra_bins.append(alloc, b);
                try setIfMissing(alloc, &keys, &vals, "ZIG_GLOBAL_CACHE_DIR", "/tmp/zig-cache");
            },
            .toolchain_go => {
                const b = try std.fmt.allocPrint(alloc, "{s}/bin", .{std.mem.trimEnd(u8, sp.mount_path, "/")});
                try owned_strings.append(alloc, b);
                try extra_bins.append(alloc, b);
                try setIfMissing(alloc, &keys, &vals, "GOROOT", sp.mount_path);
                try setIfMissing(alloc, &keys, &vals, "CGO_ENABLED", "0");
                try setIfMissing(alloc, &keys, &vals, "GOCACHE", "/tmp/go-cache");
                try setIfMissing(alloc, &keys, &vals, "GOPATH", "/home/user/go");
            },
            .toolchain_rust => {
                const b = try std.fmt.allocPrint(alloc, "{s}/bin", .{std.mem.trimEnd(u8, sp.mount_path, "/")});
                try owned_strings.append(alloc, b);
                try extra_bins.append(alloc, b);
                try setIfMissing(alloc, &keys, &vals, "CARGO_HOME", "/home/user/.cargo");
                const ld = try std.fmt.allocPrint(alloc, "/lib:/usr/lib:{s}/lib", .{std.mem.trimEnd(u8, sp.mount_path, "/")});
                try owned_strings.append(alloc, ld);
                try setIfMissing(alloc, &keys, &vals, "LD_LIBRARY_PATH", ld);
                try extra_bins.append(alloc, @constCast("/usr/bin"));
            },
            .toolchain_c, .toolchain_python => {
                const base = std.mem.trimEnd(u8, sp.mount_path, "/");
                const b = if (base.len == 0)
                    try alloc.dupe(u8, "/usr/bin")
                else
                    try std.fmt.allocPrint(alloc, "{s}/usr/bin", .{base});
                try owned_strings.append(alloc, b);
                try extra_bins.append(alloc, b);
                if (sp.kind == .toolchain_python) {
                    try setIfMissing(alloc, &keys, &vals, "PYTHONDONTWRITEBYTECODE", "1");
                    try setIfMissing(alloc, &keys, &vals, "SSL_CERT_FILE", "/etc/ssl/certs/ca-certificates.crt");
                    try setIfMissing(alloc, &keys, &vals, "LD_LIBRARY_PATH", "/lib:/usr/lib");
                }
            },
            else => {},
        }
    }

    if (extra_bins.items.len > 0) {
        var path_idx: ?usize = null;
        for (keys.items, 0..) |ek, idx| {
            if (std.ascii.eqlIgnoreCase(ek, "PATH")) {
                path_idx = idx;
                break;
            }
        }
        var new_path: std.ArrayListUnmanaged(u8) = .empty;
        defer new_path.deinit(alloc);
        for (extra_bins.items, 0..) |eb, bi| {
            if (bi > 0) try new_path.append(alloc, path_list_sep);
            try new_path.appendSlice(alloc, eb);
        }
        if (path_idx) |pi| {
            if (vals.items[pi].len > 0) {
                try new_path.append(alloc, path_list_sep);
                try new_path.appendSlice(alloc, vals.items[pi]);
            }
            const owned = try new_path.toOwnedSlice(alloc);
            try owned_strings.append(alloc, owned);
            vals.items[pi] = owned;
        } else {
            const owned = try new_path.toOwnedSlice(alloc);
            try owned_strings.append(alloc, owned);
            try keys.append(alloc, "PATH");
            try vals.append(alloc, owned);
        }
    }

    var packed_list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer packed_list.deinit(alloc);
    for (keys.items, vals.items) |k, v| {
        try packed_list.appendSlice(alloc, k);
        try packed_list.append(alloc, '=');
        try packed_list.appendSlice(alloc, v);
        try packed_list.append(alloc, 0);
    }

    return .{
        .packed_buf = try packed_list.toOwnedSlice(alloc),
        .count = @intCast(keys.items.len),
    };
}

test "MountTable overlay, symlinks, synthetic dirs, and EROFS" {
    const alloc = std.testing.allocator;
    var mt: MountTable = .{};
    defer mt.deinit(alloc);

    const m_go = try mt.addMount(alloc, "/opt/go");
    try MountTable.insertFile(alloc, m_go, "bin/go", try alloc.dupe(u8, "ELF_GO"), 0o755, 100);
    try MountTable.insertSymlink(alloc, m_go, "bin/go-link", try alloc.dupe(u8, "go"), 0o777, 100);

    const m_c = try mt.addMount(alloc, "/");
    try MountTable.insertFile(alloc, m_c, "lib/libc.so", try alloc.dupe(u8, "MUSL"), 0o755, 200);

    // Synthetic /opt directory
    switch (try mt.resolve(alloc, "/opt", "/", true)) {
        .synthetic_dir => {},
        else => return error.TestUnexpectedResult,
    }

    // Symlink resolution
    switch (try mt.resolve(alloc, "/opt/go/bin/go-link", "/", true)) {
        .found => |f| {
            try std.testing.expectEqual(NodeKind.file, f.node.kind);
            try std.testing.expectEqualStrings("ELF_GO", f.node.data);
        },
        else => return error.TestUnexpectedResult,
    }

    // Read-only checks: /opt/go/new is read-only, /tmp/work is writable even with / overlay
    try std.testing.expect(mt.isReadOnlyTarget(alloc, "/opt/go/new", "/"));
    try std.testing.expect(mt.isReadOnlyTarget(alloc, "/lib/libc.so", "/"));
    try std.testing.expect(!mt.isReadOnlyTarget(alloc, "/tmp/work", "/"));

    // Merged directory listing at /
    const dir = (try mt.openDirEntries(alloc, "/", "/")).?;
    defer dir.deinit();
    var buf: [512]u8 = undefined;
    const n = dir.readPacked(&buf);
    try std.testing.expect(n > 0);
}

test "buildMergedEnv uses platform PATH list separator" {
    const alloc = std.testing.allocator;
    var specs = [_]mount_args.MountSpec{
        .{
            .mount_path = try alloc.dupe(u8, "/opt/go"),
            .source = try alloc.dupe(u8, "go"),
            .kind = .toolchain_go,
        },
    };
    defer for (&specs) |*sp| sp.deinit(alloc);

    var merged = try buildMergedEnv(alloc, "PATH=C:\\Windows\\System32;C:\\Tools\x00", &specs, ';');
    defer merged.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, merged.packed_buf, "PATH=/opt/go/bin;C:\\Windows\\System32;C:\\Tools\x00") != null);
}
