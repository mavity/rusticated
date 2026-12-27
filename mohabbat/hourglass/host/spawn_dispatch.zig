//! Relocation-free, concrete `*PalArena` spawn-config parser and executable
//! format classifier (`\x7fELF` AArch64 vs `\x00asm` WASM vs native host)
//! for asynchronous child dispatch inside the Hourglass runtime.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");

pub const StdioKind = enum(u8) {
    inherit = 0,
    pipe = 1,
    null_stream = 2,
    fd = 3,
    pty = 4,
};

pub const StdioSpec = struct {
    kind: StdioKind = .inherit,
    fd_handle: u64 = 0,
    pty_cols: u32 = 80,
    pty_rows: u32 = 24,
    pty_term: []const u8 = "",
};

pub const ExecFormat = enum(u8) {
    native_host = 0,
    arm64_elf = 1,
    wasm_module = 2,
};

pub const SpawnConfig = struct {
    program: []const u8 = "",
    args: arena_mod.PalVec([]const u8) = .{},
    env_vars: arena_mod.PalVec([]const u8) = .{},
    cwd: []const u8 = "",
    stdio_count: usize = 0,
    stdio: [3]StdioSpec = @splat(.{}),

    pub fn deinit(self: *SpawnConfig, arena: *arena_mod.PalArena) void {
        self.args.deinit(arena);
        self.env_vars.deinit(arena);
        self.* = .{};
    }
};

pub fn classifyHeader(hdr: []const u8) ExecFormat {
    if (hdr.len >= 8 and std.mem.eql(u8, hdr[0..8], "\x00asm\x01\x00\x00\x00")) {
        return .wasm_module;
    }
    if (hdr.len >= 20 and
        hdr[0] == 0x7F and hdr[1] == 'E' and hdr[2] == 'L' and hdr[3] == 'F' and
        hdr[4] == 2 and hdr[5] == 1 and
        std.mem.readInt(u16, hdr[18..20], .little) == 183)
    {
        return .arm64_elf;
    }
    return .native_host;
}

fn parseStdioSpec(spec: []const u8) StdioSpec {
    if (std.mem.eql(u8, spec, "pipe")) return .{ .kind = .pipe };
    if (std.mem.eql(u8, spec, "null")) return .{ .kind = .null_stream };
    if (std.mem.eql(u8, spec, "pty") or std.mem.startsWith(u8, spec, "pty:")) {
        return .{ .kind = .pty };
    }
    if (std.mem.startsWith(u8, spec, "fd:")) {
        const h = std.fmt.parseInt(u64, std.mem.trim(u8, spec[3..], " \t"), 10) catch 0;
        return .{ .kind = .fd, .fd_handle = h };
    }
    return .{ .kind = .inherit };
}

/// Parses the NUL-delimited Rusticated `process_spawn` configuration buffer.
pub fn parseSpawnConfig(arena: *arena_mod.PalArena, cfg: []const u8) ?SpawnConfig {
    var out: SpawnConfig = .{};
    var it = std.mem.splitScalar(u8, cfg, 0);
    const prog = it.next() orelse return null;
    if (prog.len == 0) return null;
    out.program = prog;

    var section: u8 = 0; // 0=args, 1=env, 2=cwd, 3=stdio
    while (it.next()) |part| {
        if (part.len == 0) {
            section += 1;
            if (section > 3) break;
            continue;
        }
        switch (section) {
            0 => if (!out.args.append(arena, part)) {
                out.deinit(arena);
                return null;
            },
            1 => if (!out.env_vars.append(arena, part)) {
                out.deinit(arena);
                return null;
            },
            2 => if (out.cwd.len == 0) {
                out.cwd = part;
            },
            3 => if (out.stdio_count < 3) {
                out.stdio[out.stdio_count] = parseStdioSpec(part);
                out.stdio_count += 1;
            },
            else => break,
        }
    }
    return out;
}

test "parseSpawnConfig and classifyHeader distinguish ARM64 ELF, WASM, and native binaries" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const cfg_bytes = "/usr/bin/tool\x00--flag\x00arg1\x00\x00K=V\x00\x00/work\x00\x00pipe\x00pipe\x00null\x00";
    var cfg = parseSpawnConfig(&arena, cfg_bytes).?;
    defer cfg.deinit(&arena);
    try std.testing.expectEqualStrings("/usr/bin/tool", cfg.program);
    try std.testing.expectEqual(@as(usize, 2), cfg.args.items.len);
    try std.testing.expectEqualStrings("--flag", cfg.args.items[0]);
    try std.testing.expectEqualStrings("/work", cfg.cwd);
    try std.testing.expectEqual(StdioKind.pipe, cfg.stdio[0].kind);
    try std.testing.expectEqual(StdioKind.null_stream, cfg.stdio[2].kind);

    var elf_hdr: [20]u8 = @splat(0);
    elf_hdr[0] = 0x7F;
    elf_hdr[1] = 'E';
    elf_hdr[2] = 'L';
    elf_hdr[3] = 'F';
    elf_hdr[4] = 2;
    elf_hdr[5] = 1;
    std.mem.writeInt(u16, elf_hdr[18..20], 183, .little);
    try std.testing.expectEqual(ExecFormat.arm64_elf, classifyHeader(&elf_hdr));
    try std.testing.expectEqual(ExecFormat.wasm_module, classifyHeader("\x00asm\x01\x00\x00\x00"));
    try std.testing.expectEqual(ExecFormat.native_host, classifyHeader("MZ\x90\x00\x03\x00\x00\x00"));
}
