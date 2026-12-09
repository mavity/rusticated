//! Pure POSIX path normalization and host<->guest ABI boundary translation for kwemu.
//!
//! Inside kwemu, all guest-visible paths are pure POSIX `/` paths (`\` is a literal
//! filename character and only leading `/` is absolute). Host translation happens
//! strictly at the `env.*` ABI boundary driven by `AbiPlatformInfo.path_separator`
//! and `AbiPlatformInfo.path_list_separator`.

const std = @import("std");

/// Strict POSIX path normalization.
/// Only `'/'` is treated as a separator; `'\\'` is an ordinary filename byte.
/// Always collapses `.`, `..`, and redundant `/`, even when `base` is empty.
pub fn normalizePath(base: []const u8, rel: []const u8, out: []u8) ?[]const u8 {
    var tmp: [2048]u8 = undefined;
    var tmp_len: usize = 0;

    if (rel.len > 0 and rel[0] == '/') {
        if (rel.len > tmp.len) return null;
        @memcpy(tmp[0..rel.len], rel);
        tmp_len = rel.len;
    } else if (base.len > 0) {
        if (rel.len == 0) {
            if (base.len > tmp.len) return null;
            @memcpy(tmp[0..base.len], base);
            tmp_len = base.len;
        } else {
            if (base.len + 1 + rel.len > tmp.len) return null;
            @memcpy(tmp[0..base.len], base);
            tmp[base.len] = '/';
            @memcpy(tmp[base.len + 1 .. base.len + 1 + rel.len], rel);
            tmp_len = base.len + 1 + rel.len;
        }
    } else {
        if (rel.len > tmp.len) return null;
        @memcpy(tmp[0..rel.len], rel);
        tmp_len = rel.len;
    }

    const is_abs = tmp_len > 0 and tmp[0] == '/';
    var seg_starts: [128]usize = undefined;
    var seg_lens: [128]usize = undefined;
    var depth: usize = 0;

    var i: usize = 0;
    while (i < tmp_len) {
        while (i < tmp_len and tmp[i] == '/') : (i += 1) {}
        if (i >= tmp_len) break;
        const start = i;
        while (i < tmp_len and tmp[i] != '/') : (i += 1) {}
        const seg = tmp[start..i];
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (depth > 0) {
                const prev = tmp[seg_starts[depth - 1] .. seg_starts[depth - 1] + seg_lens[depth - 1]];
                if (!std.mem.eql(u8, prev, "..")) {
                    depth -= 1;
                    continue;
                }
            }
            if (!is_abs) {
                if (depth >= seg_starts.len) return null;
                seg_starts[depth] = start;
                seg_lens[depth] = 2;
                depth += 1;
            }
            continue;
        }
        if (depth >= seg_starts.len) return null;
        seg_starts[depth] = start;
        seg_lens[depth] = seg.len;
        depth += 1;
    }

    var out_len: usize = 0;
    if (is_abs) {
        if (out.len < 1) return null;
        out[0] = '/';
        out_len = 1;
    }
    for (0..depth) |d| {
        if (d > 0) {
            if (out_len + 1 > out.len) return null;
            out[out_len] = '/';
            out_len += 1;
        }
        const slen = seg_lens[d];
        if (out_len + slen > out.len) return null;
        @memcpy(out[out_len .. out_len + slen], tmp[seg_starts[d] .. seg_starts[d] + slen]);
        out_len += slen;
    }
    if (out_len == 0) {
        if (out.len < 1) return null;
        out[0] = '.';
        out_len = 1;
    }
    return out[0..out_len];
}

/// Translate a host-formatted path into a canonical POSIX guest path on ingress.
/// When `host_sep == '/'`, simply runs POSIX `normalizePath`.
/// When `host_sep != '/'` (e.g. `'\\'`), maps drive-rooted paths (`C:\foo` -> `/c/foo`)
/// and converts `host_sep` to `'/'` before POSIX normalization.
pub fn fromHostPath(host_sep: u8, host_path: []const u8, out: []u8) ?[]const u8 {
    if (host_sep == '/') {
        return normalizePath("", host_path, out);
    }
    if (host_path.len == 0) {
        return normalizePath("", "", out);
    }

    var tmp: [2048]u8 = undefined;
    var tmp_len: usize = 0;

    // Drive-rooted Windows path: `C:`, `C:\...`, `C:/...`
    if (host_path.len >= 2 and std.ascii.isAlphabetic(host_path[0]) and host_path[1] == ':' and
        (host_path.len == 2 or host_path[2] == host_sep or host_path[2] == '/'))
    {
        if (host_path.len + 1 > tmp.len) return null;
        tmp[0] = '/';
        tmp[1] = std.ascii.toLower(host_path[0]);
        tmp_len = 2;
        if (host_path.len > 2) {
            for (host_path[2..]) |c| {
                tmp[tmp_len] = if (c == host_sep) '/' else c;
                tmp_len += 1;
            }
        }
        return normalizePath("", tmp[0..tmp_len], out);
    }

    // Already POSIX absolute (e.g. `/usr/bin/sh`)
    if (host_path[0] == '/') {
        return normalizePath("", host_path, out);
    }

    // Relative host path (e.g. `.\linux_probe` or `dir\file`)
    if (host_path.len > tmp.len) return null;
    for (host_path, 0..) |c, idx| {
        tmp[idx] = if (c == host_sep) '/' else c;
    }
    return normalizePath("", tmp[0..host_path.len], out);
}

/// Translate a canonical POSIX guest path into a host path on egress right before `env.path_*`.
/// When `host_sep == '/'`, returns `guest_path` unchanged.
/// When `host_sep != '/'`, maps `/<drive>` and `/<drive>/...` back to `<DRIVE>:\...`,
/// while leaving all other `/...` paths (`/lib/...`, `/usr/...`, `/tmp/...`) untouched
/// so host sysroot remapping continues to intercept them.
pub fn toHostPath(host_sep: u8, guest_path: []const u8, out: []u8) ?[]const u8 {
    if (host_sep == '/') return guest_path;

    if (guest_path.len >= 2 and guest_path[0] == '/' and std.ascii.isAlphabetic(guest_path[1]) and
        (guest_path.len == 2 or guest_path[2] == '/'))
    {
        const rest = if (guest_path.len > 3) guest_path[3..] else "";
        const needed = 3 + rest.len;
        if (needed > out.len) return null;
        out[0] = std.ascii.toUpper(guest_path[1]);
        out[1] = ':';
        out[2] = host_sep;
        for (rest, 0..) |c, idx| {
            out[3 + idx] = if (c == '/') host_sep else c;
        }
        return out[0..needed];
    }

    return guest_path;
}

const SINGLE_PATH_ENV_KEYS = [_][]const u8{
    "HOME",
    "USERPROFILE",
    "TMPDIR",
    "TEMP",
    "TMP",
    "PWD",
    "OLDPWD",
    "GOPATH",
    "GOCACHE",
    "GOMODCACHE",
    "CARGO_HOME",
    "RUSTUP_HOME",
    "ZIG_GLOBAL_CACHE_DIR",
    "ZIG_LOCAL_CACHE_DIR",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
};

pub fn isPathEnvKey(key: []const u8) bool {
    for (SINGLE_PATH_ENV_KEYS) |k| {
        if (std.ascii.eqlIgnoreCase(key, k)) return true;
    }
    return false;
}

fn containsPathEntry(list: []const u8, target: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |elem| {
        if (std.mem.eql(u8, elem, target)) return true;
    }
    return false;
}

/// Convert a host `PATH` value (split on `host_list_sep`) into a `:`-separated POSIX `PATH`,
/// ensuring standard Linux bin directories are present.
pub fn normalizePathList(host_sep: u8, host_list_sep: u8, val: []const u8, out: []u8) ?[]const u8 {
    if (host_sep == '/' and host_list_sep == ':') {
        if (val.len > out.len) return null;
        @memcpy(out[0..val.len], val);
        return out[0..val.len];
    }

    var out_len: usize = 0;
    var seg_buf: [1024]u8 = undefined;
    var it = std.mem.splitScalar(u8, val, host_list_sep);
    while (it.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\"");
        if (entry.len == 0) continue;
        const norm = fromHostPath(host_sep, entry, &seg_buf) orelse continue;
        if (containsPathEntry(out[0..out_len], norm)) continue;
        if (out_len > 0) {
            if (out_len + 1 > out.len) break;
            out[out_len] = ':';
            out_len += 1;
        }
        if (out_len + norm.len > out.len) break;
        @memcpy(out[out_len .. out_len + norm.len], norm);
        out_len += norm.len;
    }

    const defaults = [_][]const u8{ "/usr/local/bin", "/usr/bin", "/bin" };
    for (defaults) |d| {
        if (containsPathEntry(out[0..out_len], d)) continue;
        if (out_len > 0) {
            if (out_len + 1 > out.len) break;
            out[out_len] = ':';
            out_len += 1;
        }
        if (out_len + d.len > out.len) break;
        @memcpy(out[out_len .. out_len + d.len], d);
        out_len += d.len;
    }
    return out[0..out_len];
}

/// Normalize a single `KEY=VALUE` environment string at boot.
/// Returns `kv` verbatim when the host is already POSIX or when `KEY` is not in the explicit path allowlist.
pub fn normalizeEnvEntry(host_sep: u8, host_list_sep: u8, kv: []const u8, out: []u8) ?[]const u8 {
    if (host_sep == '/' and host_list_sep == ':') return kv;
    const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return kv;
    const key = kv[0..eq];
    const val = kv[eq + 1 ..];

    if (std.ascii.eqlIgnoreCase(key, "PATH")) {
        if (out.len < 5) return null;
        @memcpy(out[0..5], "PATH=");
        const norm = normalizePathList(host_sep, host_list_sep, val, out[5..]) orelse return null;
        return out[0 .. 5 + norm.len];
    }

    if (isPathEnvKey(key)) {
        if (val.len == 0) return kv;
        if (key.len + 1 > out.len) return null;
        @memcpy(out[0..key.len], key);
        out[key.len] = '=';
        const norm = fromHostPath(host_sep, val, out[key.len + 1 ..]) orelse return kv;
        return out[0 .. key.len + 1 + norm.len];
    }

    return kv;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "normalizePath: strict POSIX semantics and literal backslash" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/", normalizePath("", "/", &buf).?);
    try std.testing.expectEqualStrings("/", normalizePath("", "///", &buf).?);
    try std.testing.expectEqualStrings("/", normalizePath("", "/a/..", &buf).?);
    try std.testing.expectEqualStrings("/", normalizePath("", "/../../..", &buf).?);
    try std.testing.expectEqualStrings(".", normalizePath("", "", &buf).?);
    try std.testing.expectEqualStrings(".", normalizePath("", "././.", &buf).?);
    try std.testing.expectEqualStrings("a/c", normalizePath("", "./a//b/../c/", &buf).?);
    try std.testing.expectEqualStrings("..", normalizePath("a", "../..", &buf).?);
    try std.testing.expectEqualStrings("../../x", normalizePath("..", "../x", &buf).?);
    try std.testing.expectEqualStrings("/a/c", normalizePath("/a/b", "../c", &buf).?);
    // Backslash is a literal filename character in POSIX, NOT a separator
    try std.testing.expectEqualStrings("/dir/a\\b", normalizePath("/dir", "a\\b", &buf).?);
    try std.testing.expectEqualStrings("/dir/\\leading", normalizePath("/dir", "\\leading", &buf).?);
}

test "fromHostPath and toHostPath: Windows drive round-trip and sysroot passthrough" {
    var buf1: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;

    // Drive-rooted ingress -> POSIX -> egress
    const g1 = fromHostPath('\\', "C:\\Users\\mihai\\rustica", &buf1).?;
    try std.testing.expectEqualStrings("/c/Users/mihai/rustica", g1);
    const h1 = toHostPath('\\', g1, &buf2).?;
    try std.testing.expectEqualStrings("C:\\Users\\mihai\\rustica", h1);

    // Drive root
    const g_root = fromHostPath('\\', "D:\\", &buf1).?;
    try std.testing.expectEqualStrings("/d", g_root);
    try std.testing.expectEqualStrings("D:\\", toHostPath('\\', g_root, &buf2).?);

    // Mixed slashes and dot segments on ingress
    try std.testing.expectEqualStrings("/c/foo/baz", fromHostPath('\\', "c:\\foo\\bar\\..\\baz", &buf1).?);

    // Relative Windows path on ingress
    try std.testing.expectEqualStrings("linux_probe", fromHostPath('\\', ".\\linux_probe", &buf1).?);

    // Sysroot / non-drive POSIX paths pass through unchanged on egress
    try std.testing.expectEqualStrings("/lib/ld-linux-aarch64.so.1", toHostPath('\\', "/lib/ld-linux-aarch64.so.1", &buf2).?);
    try std.testing.expectEqualStrings("/usr/bin/env", toHostPath('\\', "/usr/bin/env", &buf2).?);
    try std.testing.expectEqualStrings("/tmp/file", toHostPath('\\', "/tmp/file", &buf2).?);

    // Unix host is a no-op
    try std.testing.expectEqualStrings("/home/user/app", fromHostPath('/', "/home/user/./app", &buf1).?);
    try std.testing.expectEqualStrings("/c/not_a_drive", toHostPath('/', "/c/not_a_drive", &buf2).?);
}

test "normalizeEnvEntry: PATH, allowlisted dirs, and untouched non-path vars" {
    var buf: [512]u8 = undefined;

    // PATH conversion
    const p = normalizeEnvEntry('\\', ';', "Path=C:\\Windows\\System32;D:\\tools\\bin;C:\\Windows\\System32", &buf).?;
    try std.testing.expectEqualStrings("PATH=/c/Windows/System32:/d/tools/bin:/usr/local/bin:/usr/bin:/bin", p);

    // Allowlisted single-path var
    const h = normalizeEnvEntry('\\', ';', "CARGO_HOME=C:\\Users\\mihai\\.cargo", &buf).?;
    try std.testing.expectEqualStrings("CARGO_HOME=/c/Users/mihai/.cargo", h);

    // Non-path var is never rewritten even if it has backslashes or colons
    const u = normalizeEnvEntry('\\', ';', "HTTPS_PROXY=http://10.0.0.2:8080", &buf).?;
    try std.testing.expectEqualStrings("HTTPS_PROXY=http://10.0.0.2:8080", u);
    const f = normalizeEnvEntry('\\', ';', "RUSTFLAGS=-C link-arg=foo\\bar", &buf).?;
    try std.testing.expectEqualStrings("RUSTFLAGS=-C link-arg=foo\\bar", f);

    // Unix host passes everything through untouched
    try std.testing.expectEqualStrings("PATH=/usr/bin:/bin", normalizeEnvEntry('/', ':', "PATH=/usr/bin:/bin", &buf).?);
}
