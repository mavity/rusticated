const std = @import("std");
const pal_abi = @import("pal_abi");
const pal_bridge = @import("pal_bridge.zig");
const pal_http = @import("pal_http.zig");
const mount_args = @import("mount_args.zig");
const mount_fs = @import("mount_fs.zig");
const mount_archive = @import("mount_archive.zig");
const mount_git = @import("mount_git.zig");

pub const ResolvedDownload = struct {
    url: []u8,
    expected_sha256: [64]u8 = @splat(0),
    has_sha256: bool = false,
    strip_components: usize = 0,

    pub fn deinit(self: *ResolvedDownload, alloc: std.mem.Allocator) void {
        alloc.free(self.url);
    }
};

fn trimC(buf: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, buf, 0)) |z| return buf[0..z];
    return buf;
}

pub fn buildCacheBaseDir(alloc: std.mem.Allocator, pinfo: *const pal_abi.AbiPlatformInfo) ![]u8 {
    const home = trimC(&pinfo.user_home_dir);
    const tmp = trimC(&pinfo.temp_dir);
    const sep = if (pinfo.path_separator != 0) pinfo.path_separator else '/';
    if (home.len > 0) {
        const trimmed = std.mem.trimEnd(u8, home, "/\\");
        return std.fmt.allocPrint(alloc, "{s}{c}.cache{c}mohabbat{c}mounts", .{ trimmed, sep, sep, sep });
    }
    const base_tmp = if (tmp.len > 0) std.mem.trimEnd(u8, tmp, "/\\") else "/tmp";
    return std.fmt.allocPrint(alloc, "{s}{c}mohabbat-mounts", .{ base_tmp, sep });
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&digest}) catch unreachable;
    return hex;
}

fn basenameOfUrl(url: []const u8) []const u8 {
    var s = url;
    if (std.mem.indexOfScalar(u8, s, '?')) |q| s = s[0..q];
    if (std.mem.lastIndexOfScalar(u8, s, '/')) |sl| return s[sl + 1 ..];
    return "archive.bin";
}

// ---------------------------------------------------------------------------
// Upstream metadata parsers (Zig JSON, Go JSON, Rust TOML, Alpine APKINDEX)
// ---------------------------------------------------------------------------

pub fn parseZigIndexJson(alloc: std.mem.Allocator, json_bytes: []const u8) !ResolvedDownload {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidZigIndex,
    };

    var best_ver: [3]u32 = .{ 0, 0, 0 };
    var has_best = false;
    var best_url: []const u8 = "";
    var best_sha: []const u8 = "";

    var it = root_obj.iterator();
    while (it.next()) |entry| {
        const ver_str = entry.key_ptr.*;
        if (std.mem.eql(u8, ver_str, "master")) continue;
        var vit = std.mem.splitScalar(u8, ver_str, '.');
        const p0 = std.fmt.parseInt(u32, vit.next() orelse continue, 10) catch continue;
        const p1 = std.fmt.parseInt(u32, vit.next() orelse continue, 10) catch continue;
        const p2 = std.fmt.parseInt(u32, vit.next() orelse continue, 10) catch continue;
        if (vit.next() != null) continue;

        const rel_obj = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };
        const tgt_val = rel_obj.get("aarch64-linux") orelse continue;
        const tgt_obj = switch (tgt_val) {
            .object => |o| o,
            else => continue,
        };
        const tarball = switch (tgt_obj.get("tarball") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const shasum = switch (tgt_obj.get("shasum") orelse std.json.Value{ .string = "" }) {
            .string => |s| s,
            else => "",
        };

        const cur: [3]u32 = .{ p0, p1, p2 };
        const better = !has_best or
            cur[0] > best_ver[0] or
            (cur[0] == best_ver[0] and cur[1] > best_ver[1]) or
            (cur[0] == best_ver[0] and cur[1] == best_ver[1] and cur[2] > best_ver[2]);
        if (better) {
            has_best = true;
            best_ver = cur;
            best_url = tarball;
            best_sha = shasum;
        }
    }
    if (!has_best or best_url.len == 0) return error.ZigTargetNotFound;
    var out: ResolvedDownload = .{
        .url = try alloc.dupe(u8, best_url),
        .strip_components = 1,
    };
    if (best_sha.len == 64) {
        @memcpy(&out.expected_sha256, best_sha[0..64]);
        out.has_sha256 = true;
    }
    return out;
}

pub fn parseGoDlJson(alloc: std.mem.Allocator, json_bytes: []const u8) !ResolvedDownload {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    const arr = switch (parsed.value) {
        .array => |a| a,
        else => return error.InvalidGoIndex,
    };
    for (arr.items) |rel_val| {
        const rel = switch (rel_val) {
            .object => |o| o,
            else => continue,
        };
        const is_stable = switch (rel.get("stable") orelse continue) {
            .bool => |b| b,
            else => false,
        };
        if (!is_stable) continue;
        const files = switch (rel.get("files") orelse continue) {
            .array => |a| a,
            else => continue,
        };
        for (files.items) |f_val| {
            const f = switch (f_val) {
                .object => |o| o,
                else => continue,
            };
            const os_s = switch (f.get("os") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            const arch_s = switch (f.get("arch") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            const kind_s = switch (f.get("kind") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            const fname = switch (f.get("filename") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            if (std.mem.eql(u8, os_s, "linux") and std.mem.eql(u8, arch_s, "arm64") and
                std.mem.eql(u8, kind_s, "archive") and std.mem.endsWith(u8, fname, ".tar.gz"))
            {
                const sha_s = switch (f.get("sha256") orelse std.json.Value{ .string = "" }) {
                    .string => |s| s,
                    else => "",
                };
                var out: ResolvedDownload = .{
                    .url = try std.fmt.allocPrint(alloc, "https://go.dev/dl/{s}", .{fname}),
                    .strip_components = 1,
                };
                if (sha_s.len == 64) {
                    @memcpy(&out.expected_sha256, sha_s[0..64]);
                    out.has_sha256 = true;
                }
                return out;
            }
        }
    }
    return error.GoTargetNotFound;
}

pub fn parseRustChannelToml(alloc: std.mem.Allocator, toml_bytes: []const u8) ![]ResolvedDownload {
    const sections = [_][]const u8{
        "[pkg.rustc.target.aarch64-unknown-linux-musl]",
        "[pkg.rust-std.target.aarch64-unknown-linux-musl]",
        "[pkg.cargo.target.aarch64-unknown-linux-musl]",
    };
    var urls: [3][]const u8 = @splat("");
    var hashes: [3][]const u8 = @splat("");
    var cur_idx: ?usize = null;

    var lines = std.mem.splitScalar(u8, toml_bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') {
            cur_idx = null;
            for (sections, 0..) |sec, idx| {
                if (std.mem.eql(u8, line, sec)) {
                    cur_idx = idx;
                    break;
                }
            }
            continue;
        }
        if (cur_idx) |idx| {
            if (std.mem.startsWith(u8, line, "xz_url")) {
                if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                    urls[idx] = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
                }
            } else if (std.mem.startsWith(u8, line, "xz_hash")) {
                if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                    hashes[idx] = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
                }
            }
        }
    }

    var out = try alloc.alloc(ResolvedDownload, 3);
    errdefer alloc.free(out);
    for (0..3) |i| {
        if (urls[i].len == 0) return error.RustTargetNotFound;
        out[i] = .{
            .url = try alloc.dupe(u8, urls[i]),
            .strip_components = 2,
        };
        if (hashes[i].len == 64) {
            @memcpy(&out[i].expected_sha256, hashes[i][0..64]);
            out[i].has_sha256 = true;
        }
    }
    return out;
}

pub fn parseAlpineApkIndex(
    alloc: std.mem.Allocator,
    main_tar_gz: []const u8,
    comm_tar_gz: []const u8,
    roots: []const []const u8,
) ![]ResolvedDownload {
    const repos = [_]struct { base: []const u8, gz: []const u8 }{
        .{ .base = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/", .gz = main_tar_gz },
        .{ .base = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/", .gz = comm_tar_gz },
    };

    const Pkg = struct {
        name: []u8,
        version: []u8,
        base: []const u8,
        deps: std.ArrayListUnmanaged([]u8) = .empty,
    };
    var pkgs: std.StringHashMapUnmanaged(Pkg) = .empty;
    defer {
        var it = pkgs.iterator();
        while (it.next()) |e| {
            alloc.free(e.value_ptr.name);
            alloc.free(e.value_ptr.version);
            for (e.value_ptr.deps.items) |d| alloc.free(d);
            e.value_ptr.deps.deinit(alloc);
        }
        pkgs.deinit(alloc);
    }
    var provides: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var pit = provides.keyIterator();
        while (pit.next()) |k| alloc.free(k.*);
        provides.deinit(alloc);
    }

    for (repos) |repo| {
        const tar_bytes = try mount_archive.inflateBytes(alloc, repo.gz, .gzip);
        defer alloc.free(tar_bytes);

        // Extract APKINDEX file from tar
        var index_data: []const u8 = "";
        var off: usize = 0;
        while (off + 512 <= tar_bytes.len) {
            const hdr = tar_bytes[off..][0..512];
            off += 512;
            var zero = true;
            for (hdr) |b| if (b != 0) {
                zero = false;
                break;
            };
            if (zero) continue;
            const n_end = std.mem.indexOfScalar(u8, hdr[0..100], 0) orelse 100;
            const name = hdr[0..n_end];
            const sz_s = std.mem.trim(u8, hdr[124..136], " \x00");
            const sz: usize = if (sz_s.len > 0) std.fmt.parseInt(usize, sz_s, 8) catch 0 else 0;
            if (off + sz > tar_bytes.len) break;
            if (std.mem.eql(u8, name, "APKINDEX")) {
                index_data = tar_bytes[off..][0..sz];
                break;
            }
            off += (sz + 511) & ~@as(usize, 511);
        }

        var cur_name: []const u8 = "";
        var cur_ver: []const u8 = "";
        var cur_deps: []const u8 = "";
        var cur_prov: []const u8 = "";

        const flushPkg = struct {
            fn call(
                a: std.mem.Allocator,
                ps: *std.StringHashMapUnmanaged(Pkg),
                pr: *std.StringHashMapUnmanaged([]const u8),
                base: []const u8,
                n: []const u8,
                v: []const u8,
                d_str: []const u8,
                p_str: []const u8,
            ) !void {
                if (n.len == 0 or v.len == 0 or ps.contains(n)) return;
                const n_dup = try a.dupe(u8, n);
                errdefer a.free(n_dup);
                var pkg: Pkg = .{
                    .name = n_dup,
                    .version = try a.dupe(u8, v),
                    .base = base,
                };
                var dit = std.mem.tokenizeScalar(u8, d_str, ' ');
                while (dit.next()) |dep| {
                    if (dep.len > 0 and dep[0] != '!') {
                        const cut = std.mem.indexOfAny(u8, dep, "=<>~") orelse dep.len;
                        try pkg.deps.append(a, try a.dupe(u8, dep[0..cut]));
                    }
                }
                try ps.put(a, n_dup, pkg);
                if (!pr.contains(n_dup)) try pr.put(a, try a.dupe(u8, n_dup), n_dup);
                var pit = std.mem.tokenizeScalar(u8, p_str, ' ');
                while (pit.next()) |pv| {
                    const cut = std.mem.indexOfScalar(u8, pv, '=') orelse pv.len;
                    const pname = pv[0..cut];
                    if (pname.len > 0 and !pr.contains(pname)) {
                        try pr.put(a, try a.dupe(u8, pname), n_dup);
                    }
                }
            }
        }.call;

        var lines = std.mem.splitScalar(u8, index_data, '\n');
        while (lines.next()) |raw_l| {
            const line = std.mem.trimEnd(u8, raw_l, "\r");
            if (line.len == 0) {
                try flushPkg(alloc, &pkgs, &provides, repo.base, cur_name, cur_ver, cur_deps, cur_prov);
                cur_name = "";
                cur_ver = "";
                cur_deps = "";
                cur_prov = "";
                continue;
            }
            if (std.mem.startsWith(u8, line, "P:")) cur_name = line[2..];
            if (std.mem.startsWith(u8, line, "V:")) cur_ver = line[2..];
            if (std.mem.startsWith(u8, line, "D:")) cur_deps = line[2..];
            if (std.mem.startsWith(u8, line, "p:")) cur_prov = line[2..];
        }
        try flushPkg(alloc, &pkgs, &provides, repo.base, cur_name, cur_ver, cur_deps, cur_prov);
    }

    var stack: std.ArrayListUnmanaged([]const u8) = .empty;
    defer stack.deinit(alloc);
    for (roots) |r| try stack.append(alloc, r);

    var resolved: std.StringHashMapUnmanaged(void) = .empty;
    defer resolved.deinit(alloc);
    var out: std.ArrayListUnmanaged(ResolvedDownload) = .empty;
    errdefer {
        for (out.items) |*d| d.deinit(alloc);
        out.deinit(alloc);
    }

    while (stack.items.len > 0) {
        const n = stack.pop().?;
        if (resolved.contains(n)) continue;
        const pkg = pkgs.get(n) orelse continue;
        try resolved.put(alloc, pkg.name, {});
        try out.append(alloc, .{
            .url = try std.fmt.allocPrint(alloc, "{s}{s}-{s}.apk", .{ pkg.base, pkg.name, pkg.version }),
            .strip_components = 0,
        });
        for (pkg.deps.items) |dep| {
            if (provides.get(dep)) |target| {
                if (!resolved.contains(target)) try stack.append(alloc, target);
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Async PAL File Reader / Writer helpers
// ---------------------------------------------------------------------------

const AsyncFileRead = struct {
    alloc: std.mem.Allocator,
    ov: pal_abi.Overlapped = .{},
    handle: u64 = 0,
    has_handle: bool = false,
    phase: enum { open, read, done, failed } = .open,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    chunk: [65536]u8 = undefined,

    fn create(alloc: std.mem.Allocator, path: []const u8) !*AsyncFileRead {
        const self = try alloc.create(AsyncFileRead);
        self.* = .{ .alloc = alloc };
        pal_bridge.abi().path_open(&self.ov, path.ptr, path.len, 0);
        return self;
    }

    fn deinit(self: *AsyncFileRead) void {
        if (self.has_handle) pal_bridge.abi().handle_close(self.handle);
        self.buf.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    fn poll(self: *AsyncFileRead) bool {
        while (true) {
            if (self.phase == .done or self.phase == .failed) return true;
            if ((@atomicLoad(u32, &self.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
            switch (self.phase) {
                .open => {
                    if (self.ov.@"error" != 0) {
                        self.phase = .failed;
                        return true;
                    }
                    self.handle = self.ov.result_ext;
                    self.has_handle = true;
                    self.ov = .{};
                    self.phase = .read;
                    pal_bridge.abi().read(&self.ov, self.handle, &self.chunk, self.chunk.len);
                },
                .read => {
                    if (self.ov.@"error" != 0) {
                        self.phase = .failed;
                        return true;
                    }
                    const n: usize = @intCast(self.ov.result_ext);
                    if (n == 0) {
                        pal_bridge.abi().handle_close(self.handle);
                        self.has_handle = false;
                        self.phase = .done;
                        return true;
                    }
                    self.buf.appendSlice(self.alloc, self.chunk[0..n]) catch {
                        self.phase = .failed;
                        return true;
                    };
                    self.ov = .{};
                    pal_bridge.abi().read(&self.ov, self.handle, &self.chunk, self.chunk.len);
                },
                else => return true,
            }
        }
    }
};

const AsyncFileWrite = struct {
    alloc: std.mem.Allocator,
    ov: pal_abi.Overlapped = .{},
    handle: u64 = 0,
    has_handle: bool = false,
    data: []const u8,
    off: usize = 0,
    phase: enum { open, write, done, failed } = .open,

    fn create(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !*AsyncFileWrite {
        const self = try alloc.create(AsyncFileWrite);
        self.* = .{ .alloc = alloc, .data = data };
        const flags = 1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC;
        pal_bridge.abi().path_open(&self.ov, path.ptr, path.len, flags);
        return self;
    }

    fn deinit(self: *AsyncFileWrite) void {
        if (self.has_handle) pal_bridge.abi().handle_close(self.handle);
        self.alloc.destroy(self);
    }

    fn poll(self: *AsyncFileWrite) bool {
        while (true) {
            if (self.phase == .done or self.phase == .failed) return true;
            if ((@atomicLoad(u32, &self.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
            switch (self.phase) {
                .open => {
                    if (self.ov.@"error" != 0) {
                        self.phase = .failed;
                        return true;
                    }
                    self.handle = self.ov.result_ext;
                    self.has_handle = true;
                    if (self.data.len == 0) {
                        pal_bridge.abi().handle_close(self.handle);
                        self.has_handle = false;
                        self.phase = .done;
                        return true;
                    }
                    self.ov = .{};
                    self.phase = .write;
                    pal_bridge.abi().write(&self.ov, self.handle, self.data.ptr, self.data.len);
                },
                .write => {
                    if (self.ov.@"error" != 0) {
                        self.phase = .failed;
                        return true;
                    }
                    self.off += @intCast(self.ov.result_ext);
                    if (self.off < self.data.len) {
                        self.ov = .{};
                        const rem = self.data[self.off..];
                        pal_bridge.abi().write(&self.ov, self.handle, rem.ptr, rem.len);
                        continue;
                    }
                    pal_bridge.abi().handle_close(self.handle);
                    self.has_handle = false;
                    self.phase = .done;
                    return true;
                },
                else => return true,
            }
        }
    }
};

// ---------------------------------------------------------------------------
// MountBootstrap: orchestrates all --mount specs asynchronously
// ---------------------------------------------------------------------------

pub const MountBootstrap = struct {
    const TaskKind = enum {
        local_file,
        url_probe_git,
        url_probe_git_dotgit,
        url_git_pack,
        url_archive,
        tc_resolve,
        tc_resolve_alpine_comm,
        tc_cache_read_sha,
        tc_cache_read_bin,
        tc_download,
        tc_cache_mkdir,
        tc_cache_write_tmp,
        tc_cache_rename,
        tc_cache_write_sha,
    };

    alloc: std.mem.Allocator,
    table: *mount_fs.MountTable,
    specs: []const mount_args.MountSpec,
    cache_base: []u8,
    path_sep: u8,

    spec_idx: usize = 0,
    cur_mount: ?*mount_fs.MountEntry = null,
    task: TaskKind = .local_file,

    http: ?*pal_http.HttpFetch = null,
    http2: ?*pal_http.HttpFetch = null,
    file_read: ?*AsyncFileRead = null,
    file_write: ?*AsyncFileWrite = null,
    mkdir_ov: pal_abi.Overlapped = .{},
    rename_ov: pal_abi.Overlapped = .{},

    git_head: ?mount_git.HeadRef = null,
    git_base_url: []u8 = &.{},

    downloads: []ResolvedDownload = &.{},
    dl_idx: usize = 0,
    alpine_main_gz: []u8 = &.{},
    dl_bytes: []u8 = &.{},
    cache_dir_path: []u8 = &.{},
    cache_file_path: []u8 = &.{},
    cache_tmp_path: []u8 = &.{},
    cache_sha_path: []u8 = &.{},
    mkdir_depth: usize = 0,

    finished: bool = false,
    err_msg: []u8 = &.{},

    pub fn create(
        alloc: std.mem.Allocator,
        table: *mount_fs.MountTable,
        specs: []const mount_args.MountSpec,
        pinfo: *const pal_abi.AbiPlatformInfo,
    ) !*MountBootstrap {
        const self = try alloc.create(MountBootstrap);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .table = table,
            .specs = specs,
            .cache_base = try buildCacheBaseDir(alloc, pinfo),
            .path_sep = if (pinfo.path_separator != 0) pinfo.path_separator else '/',
        };
        self.startNextSpec();
        return self;
    }

    pub fn deinit(self: *MountBootstrap) void {
        self.clearPerItem();
        if (self.cache_base.len > 0) self.alloc.free(self.cache_base);
        if (self.err_msg.len > 0) self.alloc.free(self.err_msg);
        self.alloc.destroy(self);
    }

    fn clearPerItem(self: *MountBootstrap) void {
        if (self.http) |h| {
            h.deinit();
            self.http = null;
        }
        if (self.http2) |h| {
            h.deinit();
            self.http2 = null;
        }
        if (self.file_read) |fr| {
            fr.deinit();
            self.file_read = null;
        }
        if (self.file_write) |fw| {
            fw.deinit();
            self.file_write = null;
        }
        if (self.git_base_url.len > 0) {
            self.alloc.free(self.git_base_url);
            self.git_base_url = &.{};
        }
        for (self.downloads) |*d| d.deinit(self.alloc);
        if (self.downloads.len > 0) {
            self.alloc.free(self.downloads);
            self.downloads = &.{};
        }
        if (self.alpine_main_gz.len > 0) {
            self.alloc.free(self.alpine_main_gz);
            self.alpine_main_gz = &.{};
        }
        self.clearCacheStrings();
    }

    fn clearCacheStrings(self: *MountBootstrap) void {
        if (self.dl_bytes.len > 0) {
            self.alloc.free(self.dl_bytes);
            self.dl_bytes = &.{};
        }
        if (self.cache_dir_path.len > 0) {
            self.alloc.free(self.cache_dir_path);
            self.cache_dir_path = &.{};
        }
        if (self.cache_file_path.len > 0) {
            self.alloc.free(self.cache_file_path);
            self.cache_file_path = &.{};
        }
        if (self.cache_tmp_path.len > 0) {
            self.alloc.free(self.cache_tmp_path);
            self.cache_tmp_path = &.{};
        }
        if (self.cache_sha_path.len > 0) {
            self.alloc.free(self.cache_sha_path);
            self.cache_sha_path = &.{};
        }
    }

    fn fail(self: *MountBootstrap, msg: []const u8) void {
        self.err_msg = self.alloc.dupe(u8, msg) catch &.{};
        self.finished = true;
    }

    fn startNextSpec(self: *MountBootstrap) void {
        self.clearPerItem();
        if (self.spec_idx >= self.specs.len) {
            self.finished = true;
            return;
        }
        const sp = self.specs[self.spec_idx];
        self.cur_mount = self.table.addMount(self.alloc, sp.mount_path) catch {
            self.fail("OOM addMount");
            return;
        };

        switch (sp.kind) {
            .local_file => {
                self.task = .local_file;
                self.file_read = AsyncFileRead.create(self.alloc, sp.source) catch {
                    self.fail("OOM local_file read");
                    return;
                };
            },
            .url => {
                self.task = .url_probe_git;
                const trimmed = std.mem.trimEnd(u8, sp.source, "/");
                const probe_url = std.fmt.allocPrint(self.alloc, "{s}/info/refs?service=git-upload-pack", .{trimmed}) catch {
                    self.fail("OOM probe URL");
                    return;
                };
                defer self.alloc.free(probe_url);
                self.git_base_url = self.alloc.dupe(u8, trimmed) catch {
                    self.fail("OOM git_base_url");
                    return;
                };
                self.http = pal_http.HttpFetch.create(self.alloc, "GET", probe_url, "Accept: application/x-git-upload-pack-advertisement\r\n", "") catch {
                    self.fail("OOM HttpFetch");
                    return;
                };
            },
            .toolchain_zig => {
                self.task = .tc_resolve;
                self.http = pal_http.HttpFetch.create(self.alloc, "GET", "https://ziglang.org/download/index.json", "", "") catch {
                    self.fail("OOM zig index");
                    return;
                };
            },
            .toolchain_go => {
                self.task = .tc_resolve;
                self.http = pal_http.HttpFetch.create(self.alloc, "GET", "https://go.dev/dl/?mode=json", "", "") catch {
                    self.fail("OOM go index");
                    return;
                };
            },
            .toolchain_rust => {
                self.task = .tc_resolve;
                self.http = pal_http.HttpFetch.create(self.alloc, "GET", "https://static.rust-lang.org/dist/channel-rust-stable.toml", "", "") catch {
                    self.fail("OOM rust channel");
                    return;
                };
            },
            .toolchain_c, .toolchain_python, .toolchain_node => {
                self.task = .tc_resolve;
                self.http = pal_http.HttpFetch.create(self.alloc, "GET", "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/APKINDEX.tar.gz", "", "") catch {
                    self.fail("OOM alpine main");
                    return;
                };
            },
        }
    }

    fn startNextToolchainDownload(self: *MountBootstrap) void {
        self.clearCacheStrings();
        if (self.dl_idx >= self.downloads.len) {
            self.spec_idx += 1;
            self.startNextSpec();
            return;
        }
        const dl = self.downloads[self.dl_idx];
        const tc_name = switch (self.specs[self.spec_idx].kind) {
            .toolchain_go => "go",
            .toolchain_zig => "zig",
            .toolchain_rust => "rust",
            .toolchain_c => "c",
            .toolchain_python => "python",
            .toolchain_node => "node",
            else => "other",
        };
        const fname = basenameOfUrl(dl.url);
        self.cache_dir_path = std.fmt.allocPrint(self.alloc, "{s}{c}{s}", .{ self.cache_base, self.path_sep, tc_name }) catch {
            self.fail("OOM cache_dir");
            return;
        };
        self.cache_file_path = std.fmt.allocPrint(self.alloc, "{s}{c}{s}", .{ self.cache_dir_path, self.path_sep, fname }) catch {
            self.fail("OOM cache_file");
            return;
        };
        self.cache_tmp_path = std.fmt.allocPrint(self.alloc, "{s}.tmp", .{self.cache_file_path}) catch {
            self.fail("OOM cache_tmp");
            return;
        };
        self.cache_sha_path = std.fmt.allocPrint(self.alloc, "{s}.sha256", .{self.cache_file_path}) catch {
            self.fail("OOM cache_sha");
            return;
        };

        self.task = .tc_cache_read_sha;
        self.file_read = AsyncFileRead.create(self.alloc, self.cache_sha_path) catch {
            self.startDownloadCurrent();
            return;
        };
    }

    fn startDownloadCurrent(self: *MountBootstrap) void {
        if (self.file_read) |fr| {
            fr.deinit();
            self.file_read = null;
        }
        const dl = self.downloads[self.dl_idx];
        self.task = .tc_download;
        self.http = pal_http.HttpFetch.create(self.alloc, "GET", dl.url, "", "") catch {
            self.fail("OOM tc download");
            return;
        };
    }

    fn submitNextMkdir(self: *MountBootstrap) bool {
        // Walk path segments up to self.mkdir_depth
        var pos: usize = 0;
        var count: usize = 0;
        if (self.cache_dir_path.len >= 3 and self.cache_dir_path[1] == ':') pos = 3;
        if (pos == 0 and self.cache_dir_path.len > 0 and self.cache_dir_path[0] == '/') pos = 1;
        while (pos < self.cache_dir_path.len) {
            const next_sep = std.mem.indexOfAnyPos(u8, self.cache_dir_path, pos, "/\\") orelse self.cache_dir_path.len;
            if (count == self.mkdir_depth) {
                const sub = self.cache_dir_path[0..next_sep];
                self.mkdir_ov = .{};
                pal_bridge.abi().path_mkdir(&self.mkdir_ov, sub.ptr, sub.len, 0o755);
                return true;
            }
            count += 1;
            pos = if (next_sep < self.cache_dir_path.len) next_sep + 1 else self.cache_dir_path.len;
        }
        return false;
    }

    pub fn poll(self: *MountBootstrap) bool {
        while (!self.finished) {
            const sp = self.specs[self.spec_idx];
            switch (self.task) {
                .local_file => {
                    const fr = self.file_read.?;
                    if (!fr.poll()) return false;
                    if (fr.phase == .failed) {
                        var msg_buf: [512]u8 = undefined;
                        const detail = std.fmt.bufPrint(&msg_buf, "failed reading local mount file '{s}' (mount point '{s}')", .{ sp.source, sp.mount_path }) catch "failed reading local mount file";
                        self.fail(detail);
                        return true;
                    }
                    mount_archive.unpackArchiveIntoMount(self.alloc, self.cur_mount.?, fr.buf.items, 0) catch {
                        var msg_buf: [512]u8 = undefined;
                        const detail = std.fmt.bufPrint(&msg_buf, "failed unpacking local mount archive '{s}' (mount point '{s}')", .{ sp.source, sp.mount_path }) catch "failed unpacking local mount archive";
                        self.fail(detail);
                        return true;
                    };
                    self.spec_idx += 1;
                    self.startNextSpec();
                },
                .url_probe_git => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .done) {
                        const r = h.response.?;
                        if (r.status == 200 and std.mem.startsWith(u8, r.content_type, "application/x-git-upload-pack-advertisement")) {
                            if (mount_git.parseAdvertisement(r.body)) |head| {
                                self.git_head = head;
                                self.startGitPackFetch();
                                continue;
                            }
                        }
                        if (!std.mem.endsWith(u8, self.git_base_url, ".git")) {
                            const dotgit_base = std.fmt.allocPrint(self.alloc, "{s}.git", .{self.git_base_url}) catch {
                                self.fail("OOM dotgit");
                                return true;
                            };
                            self.alloc.free(self.git_base_url);
                            self.git_base_url = dotgit_base;
                            const probe_url = std.fmt.allocPrint(self.alloc, "{s}/info/refs?service=git-upload-pack", .{self.git_base_url}) catch {
                                self.fail("OOM dotgit probe");
                                return true;
                            };
                            defer self.alloc.free(probe_url);
                            h.deinit();
                            self.task = .url_probe_git_dotgit;
                            self.http = pal_http.HttpFetch.create(self.alloc, "GET", probe_url, "Accept: application/x-git-upload-pack-advertisement\r\n", "") catch {
                                self.fail("OOM HttpFetch");
                                return true;
                            };
                            continue;
                        }
                    }
                    self.startUrlArchiveFetch(sp.source);
                },
                .url_probe_git_dotgit => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .done) {
                        const r = h.response.?;
                        if (r.status == 200 and std.mem.startsWith(u8, r.content_type, "application/x-git-upload-pack-advertisement")) {
                            if (mount_git.parseAdvertisement(r.body)) |head| {
                                self.git_head = head;
                                self.startGitPackFetch();
                                continue;
                            }
                        }
                    }
                    self.startUrlArchiveFetch(sp.source);
                },
                .url_git_pack => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .failed or h.response == null or h.response.?.status != 200) {
                        self.fail("git-upload-pack failed");
                        return true;
                    }
                    const pack = mount_git.demuxSideband(self.alloc, h.response.?.body) catch {
                        self.fail("git sideband demux failed");
                        return true;
                    };
                    defer self.alloc.free(pack);
                    mount_git.unpackPackIntoMount(self.alloc, pack, self.git_head.?.oid, self.cur_mount.?) catch {
                        self.fail("git PACK unpack failed");
                        return true;
                    };
                    self.spec_idx += 1;
                    self.startNextSpec();
                },
                .url_archive => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .failed or h.response == null or h.response.?.status != 200) {
                        self.fail("URL archive download failed");
                        return true;
                    }
                    mount_archive.unpackArchiveIntoMount(self.alloc, self.cur_mount.?, h.response.?.body, 0) catch {
                        self.fail("URL archive unpack failed");
                        return true;
                    };
                    self.spec_idx += 1;
                    self.startNextSpec();
                },
                .tc_resolve => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .failed or h.response == null or h.response.?.status != 200) {
                        self.fail("toolchain index fetch failed");
                        return true;
                    }
                    const body = h.response.?.body;
                    switch (sp.kind) {
                        .toolchain_zig => {
                            const d = parseZigIndexJson(self.alloc, body) catch {
                                self.fail("parse zig index failed");
                                return true;
                            };
                            self.downloads = self.alloc.alloc(ResolvedDownload, 1) catch {
                                self.fail("OOM");
                                return true;
                            };
                            self.downloads[0] = d;
                        },
                        .toolchain_go => {
                            const d = parseGoDlJson(self.alloc, body) catch {
                                self.fail("parse go index failed");
                                return true;
                            };
                            self.downloads = self.alloc.alloc(ResolvedDownload, 1) catch {
                                self.fail("OOM");
                                return true;
                            };
                            self.downloads[0] = d;
                        },
                        .toolchain_rust => {
                            self.downloads = parseRustChannelToml(self.alloc, body) catch {
                                self.fail("parse rust channel failed");
                                return true;
                            };
                        },
                        .toolchain_c, .toolchain_python, .toolchain_node => {
                            self.alpine_main_gz = self.alloc.dupe(u8, body) catch {
                                self.fail("OOM");
                                return true;
                            };
                            h.deinit();
                            self.task = .tc_resolve_alpine_comm;
                            self.http = pal_http.HttpFetch.create(self.alloc, "GET", "https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/APKINDEX.tar.gz", "", "") catch {
                                self.fail("OOM alpine comm");
                                return true;
                            };
                            continue;
                        },
                        else => {},
                    }
                    h.deinit();
                    self.http = null;
                    self.dl_idx = 0;
                    self.startNextToolchainDownload();
                },
                .tc_resolve_alpine_comm => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .failed or h.response == null or h.response.?.status != 200) {
                        self.fail("alpine community index fetch failed");
                        return true;
                    }
                    const c_roots = [_][]const u8{ "musl", "musl-dev", "libgcc", "binutils", "gcc", "ca-certificates-bundle" };
                    const py_roots = [_][]const u8{ "python3", "ca-certificates-bundle" };
                    const node_roots = [_][]const u8{ "nodejs", "npm", "ca-certificates-bundle" };
                    const roots: []const []const u8 = switch (sp.kind) {
                        .toolchain_python => &py_roots,
                        .toolchain_node => &node_roots,
                        else => &c_roots,
                    };
                    self.downloads = parseAlpineApkIndex(self.alloc, self.alpine_main_gz, h.response.?.body, roots) catch {
                        self.fail("parse alpine APKINDEX failed");
                        return true;
                    };
                    h.deinit();
                    self.http = null;
                    self.dl_idx = 0;
                    self.startNextToolchainDownload();
                },
                .tc_cache_read_sha => {
                    const fr = self.file_read.?;
                    if (!fr.poll()) return false;
                    if (fr.phase == .failed or fr.buf.items.len < 64) {
                        self.startDownloadCurrent();
                        continue;
                    }
                    const dl = &self.downloads[self.dl_idx];
                    const sha_txt = std.mem.trim(u8, fr.buf.items, " \t\r\n");
                    if (dl.has_sha256 and !std.ascii.eqlIgnoreCase(sha_txt[0..64], &dl.expected_sha256)) {
                        self.startDownloadCurrent();
                        continue;
                    }
                    @memcpy(&dl.expected_sha256, sha_txt[0..64]);
                    dl.has_sha256 = true;
                    fr.deinit();
                    self.task = .tc_cache_read_bin;
                    self.file_read = AsyncFileRead.create(self.alloc, self.cache_file_path) catch {
                        self.startDownloadCurrent();
                        continue;
                    };
                },
                .tc_cache_read_bin => {
                    const fr = self.file_read.?;
                    if (!fr.poll()) return false;
                    if (fr.phase == .failed) {
                        self.startDownloadCurrent();
                        continue;
                    }
                    const dl = self.downloads[self.dl_idx];
                    const actual_hex = sha256Hex(fr.buf.items);
                    if (dl.has_sha256 and !std.ascii.eqlIgnoreCase(&actual_hex, &dl.expected_sha256)) {
                        self.startDownloadCurrent();
                        continue;
                    }
                    mount_archive.unpackArchiveIntoMount(self.alloc, self.cur_mount.?, fr.buf.items, dl.strip_components) catch {
                        self.startDownloadCurrent();
                        continue;
                    };
                    self.dl_idx += 1;
                    self.startNextToolchainDownload();
                },
                .tc_download => {
                    const h = self.http.?;
                    if (!h.poll()) return false;
                    if (h.state == .failed or h.response == null or h.response.?.status != 200) {
                        self.fail("toolchain archive download failed");
                        return true;
                    }
                    const dl = &self.downloads[self.dl_idx];
                    const body = h.response.?.body;
                    const actual_hex = sha256Hex(body);
                    if (dl.has_sha256 and !std.ascii.eqlIgnoreCase(&actual_hex, &dl.expected_sha256)) {
                        self.fail("toolchain SHA-256 mismatch");
                        return true;
                    }
                    @memcpy(&dl.expected_sha256, &actual_hex);
                    dl.has_sha256 = true;

                    mount_archive.unpackArchiveIntoMount(self.alloc, self.cur_mount.?, body, dl.strip_components) catch {
                        self.fail("toolchain archive unpack failed");
                        return true;
                    };
                    self.dl_bytes = self.alloc.dupe(u8, body) catch {
                        self.dl_idx += 1;
                        self.startNextToolchainDownload();
                        continue;
                    };
                    h.deinit();
                    self.http = null;

                    self.mkdir_depth = 0;
                    if (self.submitNextMkdir()) {
                        self.task = .tc_cache_mkdir;
                    } else {
                        self.dl_idx += 1;
                        self.startNextToolchainDownload();
                    }
                },
                .tc_cache_mkdir => {
                    if ((@atomicLoad(u32, &self.mkdir_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
                    self.mkdir_depth += 1;
                    if (self.submitNextMkdir()) continue;

                    self.task = .tc_cache_write_tmp;
                    self.file_write = AsyncFileWrite.create(self.alloc, self.cache_tmp_path, self.dl_bytes) catch {
                        self.dl_idx += 1;
                        self.startNextToolchainDownload();
                        continue;
                    };
                },
                .tc_cache_write_tmp => {
                    const fw = self.file_write.?;
                    if (!fw.poll()) return false;
                    fw.deinit();
                    self.file_write = null;
                    self.task = .tc_cache_rename;
                    self.rename_ov = .{};
                    pal_bridge.abi().path_rename(&self.rename_ov, self.cache_tmp_path.ptr, self.cache_tmp_path.len, self.cache_file_path.ptr, self.cache_file_path.len);
                },
                .tc_cache_rename => {
                    if ((@atomicLoad(u32, &self.rename_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
                    self.task = .tc_cache_write_sha;
                    const dl = &self.downloads[self.dl_idx];
                    self.file_write = AsyncFileWrite.create(self.alloc, self.cache_sha_path, &dl.expected_sha256) catch {
                        self.dl_idx += 1;
                        self.startNextToolchainDownload();
                        continue;
                    };
                },
                .tc_cache_write_sha => {
                    const fw = self.file_write.?;
                    if (!fw.poll()) return false;
                    fw.deinit();
                    self.file_write = null;
                    self.dl_idx += 1;
                    self.startNextToolchainDownload();
                },
            }
        }
        return true;
    }

    fn startGitPackFetch(self: *MountBootstrap) void {
        if (self.http) |h| {
            h.deinit();
            self.http = null;
        }
        const req_body = mount_git.buildUploadPackRequest(self.alloc, &self.git_head.?.oid_hex) catch {
            self.fail("OOM git request");
            return;
        };
        defer self.alloc.free(req_body);
        const post_url = std.fmt.allocPrint(self.alloc, "{s}/git-upload-pack", .{self.git_base_url}) catch {
            self.fail("OOM git POST URL");
            return;
        };
        defer self.alloc.free(post_url);
        self.task = .url_git_pack;
        self.http = pal_http.HttpFetch.create(self.alloc, "POST", post_url, "Content-Type: application/x-git-upload-pack-request\r\n", req_body) catch {
            self.fail("OOM git HttpFetch");
            return;
        };
    }

    fn startUrlArchiveFetch(self: *MountBootstrap, url: []const u8) void {
        if (self.http) |h| {
            h.deinit();
            self.http = null;
        }
        self.task = .url_archive;
        self.http = pal_http.HttpFetch.create(self.alloc, "GET", url, "", "") catch {
            self.fail("OOM archive HttpFetch");
            return;
        };
    }
};

test "parseZigIndexJson, parseGoDlJson, and parseRustChannelToml" {
    const alloc = std.testing.allocator;

    const zig_json =
        \\{"master":{"aarch64-linux":{"tarball":"https://ziglang.org/builds/zig-master.tar.xz","shasum":"aaaa"}},"0.14.0":{"aarch64-linux":{"tarball":"https://ziglang.org/download/0.14.0/zig-aarch64-linux-0.14.0.tar.xz","shasum":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}
    ;
    var zd = try parseZigIndexJson(alloc, zig_json);
    defer zd.deinit(alloc);
    try std.testing.expectEqualStrings("https://ziglang.org/download/0.14.0/zig-aarch64-linux-0.14.0.tar.xz", zd.url);
    try std.testing.expect(zd.has_sha256);

    const go_json =
        \\[{"stable":true,"files":[{"filename":"go1.24.0.linux-arm64.tar.gz","os":"linux","arch":"arm64","kind":"archive","sha256":"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"}]}]
    ;
    var gd = try parseGoDlJson(alloc, go_json);
    defer gd.deinit(alloc);
    try std.testing.expectEqualStrings("https://go.dev/dl/go1.24.0.linux-arm64.tar.gz", gd.url);
    try std.testing.expect(gd.has_sha256);

    const rust_toml =
        \\[pkg.rustc.target.aarch64-unknown-linux-musl]
        \\xz_url = "https://static.rust-lang.org/dist/rustc.tar.xz"
        \\xz_hash = "0000000000000000000000000000000000000000000000000000000000000001"
        \\[pkg.rust-std.target.aarch64-unknown-linux-musl]
        \\xz_url = "https://static.rust-lang.org/dist/rust-std.tar.xz"
        \\[pkg.cargo.target.aarch64-unknown-linux-musl]
        \\xz_url = "https://static.rust-lang.org/dist/cargo.tar.xz"
    ;
    const rd = try parseRustChannelToml(alloc, rust_toml);
    defer {
        for (rd) |*d| @constCast(d).deinit(alloc);
        alloc.free(rd);
    }
    try std.testing.expectEqual(@as(usize, 3), rd.len);
    try std.testing.expectEqualStrings("https://static.rust-lang.org/dist/rustc.tar.xz", rd[0].url);
}
