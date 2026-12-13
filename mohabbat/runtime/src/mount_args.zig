const std = @import("std");

pub const SourceKind = enum {
    toolchain_go,
    toolchain_rust,
    toolchain_c,
    toolchain_zig,
    toolchain_python,
    toolchain_node,
    url,
    local_file,

    pub fn isToolchain(self: SourceKind) bool {
        return switch (self) {
            .toolchain_go, .toolchain_rust, .toolchain_c, .toolchain_zig, .toolchain_python, .toolchain_node => true,
            .url, .local_file => false,
        };
    }
};

pub const MountSpec = struct {
    mount_path: []u8,
    source: []u8,
    kind: SourceKind,

    pub fn deinit(self: *MountSpec, alloc: std.mem.Allocator) void {
        alloc.free(self.mount_path);
        alloc.free(self.source);
        self.* = undefined;
    }
};

pub const ParsedMountArgs = struct {
    specs: std.ArrayListUnmanaged(MountSpec) = .empty,
    filtered_packed: ?[]u8 = null,
    filtered_count: u32 = 0,

    pub fn deinit(self: *ParsedMountArgs, alloc: std.mem.Allocator) void {
        for (self.specs.items) |*s| s.deinit(alloc);
        self.specs.deinit(alloc);
        if (self.filtered_packed) |fp| alloc.free(fp);
        self.* = .{};
    }
};

pub fn isWindowsDrivePath(s: []const u8) bool {
    return s.len >= 3 and std.ascii.isAlphabetic(s[0]) and s[1] == ':' and (s[2] == '\\' or s[2] == '/');
}

pub fn hasUrlScheme(s: []const u8) bool {
    const idx = std.mem.indexOf(u8, s, "://") orelse return false;
    if (idx == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..idx]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') {
            return false;
        }
    }
    return true;
}

pub fn classifySource(source: []const u8) SourceKind {
    if (std.mem.eql(u8, source, "go") or std.mem.eql(u8, source, "golang")) return .toolchain_go;
    if (std.mem.eql(u8, source, "rust")) return .toolchain_rust;
    if (std.mem.eql(u8, source, "c") or std.mem.eql(u8, source, "crt-musl")) return .toolchain_c;
    if (std.mem.eql(u8, source, "zig")) return .toolchain_zig;
    if (std.mem.eql(u8, source, "python")) return .toolchain_python;
    if (std.mem.eql(u8, source, "node")) return .toolchain_node;
    if (hasUrlScheme(source)) return .url;
    return .local_file;
}

pub fn normalizePosixMountPath(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len == 0) return error.InvalidMountPath;
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(alloc);

    var it = std.mem.splitAny(u8, raw, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len == 0) return error.InvalidMountPath;
            _ = parts.pop();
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

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

pub fn stripCompressionExtensions(name: []const u8) []const u8 {
    const exts = [_][]const u8{
        ".tar.gz",
        ".tar.xz",
        ".tar.zst",
        ".tar.bz2",
        ".tgz",
        ".txz",
        ".tzst",
        ".tbz2",
        ".zip",
        ".apk",
        ".tar",
        ".gz",
        ".xz",
        ".zst",
        ".bz2",
        ".git",
    };
    for (exts) |ext| {
        if (endsWithIgnoreCase(name, ext) and name.len > ext.len) {
            return name[0 .. name.len - ext.len];
        }
    }
    return name;
}

pub fn defaultMountPath(alloc: std.mem.Allocator, source: []const u8, kind: SourceKind) ![]u8 {
    switch (kind) {
        .toolchain_go => return alloc.dupe(u8, "/opt/go"),
        .toolchain_rust => return alloc.dupe(u8, "/opt/rust"),
        .toolchain_zig => return alloc.dupe(u8, "/opt/zig"),
        .toolchain_c, .toolchain_python, .toolchain_node => return alloc.dupe(u8, "/"),
        .url, .local_file => {
            var s = source;
            if (kind == .url) {
                if (std.mem.indexOfScalar(u8, s, '?')) |q| s = s[0..q];
                if (std.mem.indexOfScalar(u8, s, '#')) |h| s = s[0..h];
            }
            s = std.mem.trimEnd(u8, s, "/\\");
            var base = s;
            if (std.mem.lastIndexOfAny(u8, s, "/\\")) |idx| {
                base = s[idx + 1 ..];
            }
            const stripped = stripCompressionExtensions(base);
            const final_name = if (stripped.len > 0) stripped else "mount";
            return std.fmt.allocPrint(alloc, "/opt/{s}", .{final_name});
        },
    }
}

pub fn parseMountParam(alloc: std.mem.Allocator, param: []const u8) !MountSpec {
    if (param.len == 0) return error.InvalidMountSpec;

    var explicit_mount: ?[]const u8 = null;
    var source_raw: []const u8 = param;

    if (!isWindowsDrivePath(param) and !hasUrlScheme(param)) {
        if (std.mem.indexOfScalar(u8, param, ':')) |colon_idx| {
            const left = param[0..colon_idx];
            const right = param[colon_idx + 1 ..];
            if (left.len == 0 or right.len == 0) return error.InvalidMountSpec;
            explicit_mount = left;
            source_raw = right;
        }
    }

    const kind = classifySource(source_raw);
    const mount_path = if (explicit_mount) |mp|
        try normalizePosixMountPath(alloc, mp)
    else
        try defaultMountPath(alloc, source_raw, kind);
    errdefer alloc.free(mount_path);

    const source = try alloc.dupe(u8, source_raw);
    return .{
        .mount_path = mount_path,
        .source = source,
        .kind = kind,
    };
}

/// Parses NUL-delimited raw args (as returned by `pal_abi.get_args`) and strips
/// `--mount <val>` / `--mount=<val>` from `filtered_packed`.
pub fn parsePackedArgs(alloc: std.mem.Allocator, raw_packed: []const u8) !ParsedMountArgs {
    var out: ParsedMountArgs = .{};
    errdefer out.deinit(alloc);

    var filtered: std.ArrayListUnmanaged(u8) = .empty;
    defer filtered.deinit(alloc);

    var it = std.mem.splitScalar(u8, raw_packed, 0);
    var first = true;
    var passthrough = false;
    var expect_mount_val = false;

    while (it.next()) |arg| {
        if (arg.len == 0) continue;
        if (expect_mount_val) {
            const spec = try parseMountParam(alloc, arg);
            try out.specs.append(alloc, spec);
            expect_mount_val = false;
            continue;
        }
        if (first) {
            first = false;
            try filtered.appendSlice(alloc, arg);
            try filtered.append(alloc, 0);
            out.filtered_count += 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--")) {
            passthrough = true;
            try filtered.appendSlice(alloc, arg);
            try filtered.append(alloc, 0);
            out.filtered_count += 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--mount")) {
            expect_mount_val = true;
            continue;
        }
        if (!passthrough and std.mem.startsWith(u8, arg, "--mount=")) {
            const val = arg["--mount=".len..];
            const spec = try parseMountParam(alloc, val);
            try out.specs.append(alloc, spec);
            continue;
        }
        try filtered.appendSlice(alloc, arg);
        try filtered.append(alloc, 0);
        out.filtered_count += 1;
    }

    if (expect_mount_val) return error.MissingMountValue;
    out.filtered_packed = try filtered.toOwnedSlice(alloc);
    return out;
}

test "parseMountParam handles Windows drive, URL scheme, toolchains, and mount:source" {
    const alloc = std.testing.allocator;

    {
        var s = try parseMountParam(alloc, "C:\\Users\\mihai\\sdk.tar.gz");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/opt/sdk", s.mount_path);
        try std.testing.expectEqualStrings("C:\\Users\\mihai\\sdk.tar.gz", s.source);
        try std.testing.expectEqual(SourceKind.local_file, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "D:/work/archive.zip");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/opt/archive", s.mount_path);
        try std.testing.expectEqualStrings("D:/work/archive.zip", s.source);
        try std.testing.expectEqual(SourceKind.local_file, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "https://github.com/org/my-repo.git");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/opt/my-repo", s.mount_path);
        try std.testing.expectEqualStrings("https://github.com/org/my-repo.git", s.source);
        try std.testing.expectEqual(SourceKind.url, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "/src/app:https://github.com/org/my-repo");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/src/app", s.mount_path);
        try std.testing.expectEqualStrings("https://github.com/org/my-repo", s.source);
        try std.testing.expectEqual(SourceKind.url, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "/data:C:\\temp\\bundle.tgz");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/data", s.mount_path);
        try std.testing.expectEqualStrings("C:\\temp\\bundle.tgz", s.source);
        try std.testing.expectEqual(SourceKind.local_file, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "golang");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/opt/go", s.mount_path);
        try std.testing.expectEqual(SourceKind.toolchain_go, s.kind);
    }
    {
        var s = try parseMountParam(alloc, "/custom/c:c");
        defer s.deinit(alloc);
        try std.testing.expectEqualStrings("/custom/c", s.mount_path);
        try std.testing.expectEqual(SourceKind.toolchain_c, s.kind);
    }
    try std.testing.expectError(error.InvalidMountPath, parseMountParam(alloc, "/../../escape:go"));
}

test "parsePackedArgs extracts --mount flags and preserves other args" {
    const alloc = std.testing.allocator;
    const raw = "kabibi.exe\x00--mount\x00go\x00-c\x00--mount=/work:https://example.com/a.zip\x00ls /opt\x00";
    var parsed = try parsePackedArgs(alloc, raw);
    defer parsed.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), parsed.specs.items.len);
    try std.testing.expectEqualStrings("/opt/go", parsed.specs.items[0].mount_path);
    try std.testing.expectEqualStrings("/work", parsed.specs.items[1].mount_path);
    try std.testing.expectEqual(@as(u32, 3), parsed.filtered_count);
    try std.testing.expectEqualStrings("kabibi.exe\x00-c\x00ls /opt\x00", parsed.filtered_packed.?);
}
