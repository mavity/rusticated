const std = @import("std");
const pal_abi = @import("pal_abi");
const pal_bridge = @import("pal_bridge.zig");
const virtual_io = @import("virtual_io.zig");
const mount_fs = @import("mount_fs.zig");
const mount_user = @import("mount_user.zig");

pub const StdioKind = enum {
    inherit,
    pipe,
    null_stream,
    fd,
    pty,
};

pub const StdioSpec = struct {
    kind: StdioKind = .inherit,
    fd_handle: u64 = 0,
    pty_cols: u32 = 80,
    pty_rows: u32 = 24,
    pty_term: []const u8 = "",
};

pub const SpawnConfig = struct {
    program: []const u8 = "",
    args: std.ArrayListUnmanaged([]const u8) = .empty,
    env_vars: std.ArrayListUnmanaged([]const u8) = .empty,
    cwd: []const u8 = "",
    stdio_count: usize = 0,
    stdio: [3]StdioSpec = @splat(.{}),

    pub fn deinit(self: *SpawnConfig, alloc: std.mem.Allocator) void {
        self.args.deinit(alloc);
        self.env_vars.deinit(alloc);
        self.* = .{};
    }

    pub fn hasPty(self: *const SpawnConfig) ?StdioSpec {
        for (self.stdio[0..self.stdio_count]) |s| {
            if (s.kind == .pty) return s;
        }
        return null;
    }
};

pub fn parsePtySpec(spec: []const u8) StdioSpec {
    var out: StdioSpec = .{ .kind = .pty };
    if (!std.mem.startsWith(u8, spec, "pty:")) return out;
    const rest = spec[4..];
    var it = std.mem.splitScalar(u8, rest, ',');
    if (it.next()) |cols_s| {
        if (it.next()) |rows_s| {
            const c = std.fmt.parseInt(u32, std.mem.trim(u8, cols_s, " \t"), 10) catch 80;
            const r = std.fmt.parseInt(u32, std.mem.trim(u8, rows_s, " \t"), 10) catch 24;
            if (c > 0 and r > 0) {
                out.pty_cols = c;
                out.pty_rows = r;
            }
            if (it.next()) |term_s| {
                const trimmed = std.mem.trim(u8, term_s, " \t");
                if (trimmed.len > 0) out.pty_term = trimmed;
            }
        }
    }
    return out;
}

pub fn parseStdioSpec(spec: []const u8) StdioSpec {
    if (std.mem.eql(u8, spec, "inherit")) return .{ .kind = .inherit };
    if (std.mem.eql(u8, spec, "pipe")) return .{ .kind = .pipe };
    if (std.mem.eql(u8, spec, "null")) return .{ .kind = .null_stream };
    if (std.mem.eql(u8, spec, "pty") or std.mem.startsWith(u8, spec, "pty:")) {
        return parsePtySpec(spec);
    }
    if (std.mem.startsWith(u8, spec, "fd:")) {
        const h = std.fmt.parseInt(u64, std.mem.trim(u8, spec[3..], " \t"), 10) catch 0;
        return .{ .kind = .fd, .fd_handle = h };
    }
    return .{ .kind = .inherit };
}

pub fn parseSpawnConfig(alloc: std.mem.Allocator, cfg: []const u8) !SpawnConfig {
    var out: SpawnConfig = .{};
    errdefer out.deinit(alloc);

    var it = std.mem.splitScalar(u8, cfg, 0);
    const prog = it.next() orelse return error.InvalidConfig;
    if (prog.len == 0) return error.InvalidConfig;
    out.program = prog;

    var section: u8 = 0; // 0=args, 1=env, 2=cwd, 3=stdio
    while (it.next()) |part| {
        if (part.len == 0) {
            section += 1;
            if (section > 3) break;
            continue;
        }
        switch (section) {
            0 => try out.args.append(alloc, part),
            1 => try out.env_vars.append(alloc, part),
            2 => {
                if (out.cwd.len == 0) out.cwd = part;
            },
            3 => {
                if (out.stdio_count < 3) {
                    out.stdio[out.stdio_count] = parseStdioSpec(part);
                    out.stdio_count += 1;
                }
            },
            else => break,
        }
    }
    return out;
}

pub fn isArm64ElfHeader(hdr: []const u8) bool {
    if (hdr.len < 20) return false;
    if (hdr[0] != 0x7f or hdr[1] != 'E' or hdr[2] != 'L' or hdr[3] != 'F') return false;
    if (hdr[4] != 2 or hdr[5] != 1) return false; // ELF64, little-endian
    const e_machine = std.mem.readInt(u16, hdr[18..20], .little);
    return e_machine == 183; // EM_AARCH64
}

pub fn isWasmHeader(hdr: []const u8) bool {
    return hdr.len >= 8 and std.mem.eql(u8, hdr[0..8], "\x00asm\x01\x00\x00\x00");
}

pub const ShebangParsed = struct {
    interp: []const u8,
    arg: []const u8,
};

pub fn parseShebang(buf: []const u8) ?ShebangParsed {
    if (buf.len < 2 or buf[0] != '#' or buf[1] != '!') return null;
    var line = buf[2..];
    if (std.mem.indexOfAny(u8, line, "\r\n")) |idx| {
        line = line[0..idx];
    }
    line = std.mem.trim(u8, line, " \t");
    if (line.len == 0) return null;

    var ws = std.mem.tokenizeAny(u8, line, " \t");
    const interp = ws.next() orelse return null;
    const rest = std.mem.trim(u8, ws.rest(), " \t");
    return .{
        .interp = interp,
        .arg = rest,
    };
}

pub fn isAbsPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/' or p[0] == '\\') return true;
    if (p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '/' or p[2] == '\\')) {
        return true;
    }
    return false;
}

pub fn hasPathSep(p: []const u8) bool {
    return std.mem.indexOfAny(u8, p, "/\\") != null;
}

pub fn joinPath(alloc: std.mem.Allocator, base: []const u8, sub: []const u8, sep: u8) ![]u8 {
    if (base.len == 0) return alloc.dupe(u8, sub);
    const trimmed_base = std.mem.trimEnd(u8, base, "/\\");
    const trimmed_sub = std.mem.trimStart(u8, sub, "/\\");
    if (trimmed_base.len == 0) {
        var buf = try alloc.alloc(u8, 1 + trimmed_sub.len);
        buf[0] = sep;
        @memcpy(buf[1..], trimmed_sub);
        return buf;
    }
    var buf = try alloc.alloc(u8, trimmed_base.len + 1 + trimmed_sub.len);
    @memcpy(buf[0..trimmed_base.len], trimmed_base);
    buf[trimmed_base.len] = sep;
    @memcpy(buf[trimmed_base.len + 1 ..], trimmed_sub);
    return buf;
}

pub fn findEnvValue(env_list: []const []const u8, key: []const u8) ?[]const u8 {
    for (env_list) |kv| {
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            if (std.ascii.eqlIgnoreCase(kv[0..eq], key)) {
                return kv[eq + 1 ..];
            }
        }
    }
    return null;
}

pub const PlatformPaths = struct {
    sep: u8 = '/',
    list_sep: u8 = ':',

    pub fn queryFromPal() PlatformPaths {
        var info: pal_abi.AbiPlatformInfo = .{};
        _ = pal_bridge.abi().get_platform_info(@ptrCast(&info), @sizeOf(pal_abi.AbiPlatformInfo));
        return .{
            .sep = if (info.path_separator != 0) info.path_separator else '/',
            .list_sep = if (info.path_list_separator != 0) info.path_list_separator else ':',
        };
    }
};

fn userProbeMemSlice(ptr: *anyopaque) ?[]u8 {
    const self: *SpawnProbe = @ptrCast(@alignCast(ptr));
    return &self.user_mem;
}

fn userProbeWake(_: *anyopaque) void {}

fn userProbeAllocHandle(caller_ptr: *anyopaque, _: *mount_user.UserMountServer, fid: u64, kind: u32) error{OutOfMemory}!u64 {
    const self: *SpawnProbe = @ptrCast(@alignCast(caller_ptr));
    if (kind == pal_abi.STAT_KIND_DIR) return error.OutOfMemory;
    self.user_fid = fid;
    return fid;
}

fn userProbeBridge(self: *SpawnProbe) mount_user.GuestBridge {
    return .{
        .ptr = self,
        .mem_slice_fn = userProbeMemSlice,
        .wake_fn = userProbeWake,
    };
}

fn userProbeOv(self: *SpawnProbe) *pal_abi.Overlapped {
    return @ptrCast(@alignCast(&self.user_mem[0]));
}

pub const SpawnHooks = struct {
    ptr: *anyopaque,
    mounts: ?*const mount_fs.MountTable = null,
    has_kwemu_module_fn: *const fn (*anyopaque) bool,
    request_lazy_load_fn: ?*const fn (*anyopaque, u16) bool = null,
    is_lazy_tc_ready_fn: ?*const fn (*anyopaque, u16) bool = null,
    spawn_kwemu_fn: *const fn (
        *anyopaque,
        *anyopaque, // parent_ctx_ptr
        virtual_io.GuestOwner,
        i32, // guest_ov_off
        []const u8, // resolved_prog
        []const []const u8, // resolved_args
        []const []const u8, // env_vars
        []const u8, // cwd
        []const StdioSpec, // stdio_specs
        []const u8, // sysroot
    ) bool,
    spawn_wasm_fn: ?*const fn (
        *anyopaque,
        *anyopaque, // parent_ctx_ptr
        virtual_io.GuestOwner,
        i32, // guest_ov_off
        []const u8, // wasm_bytes
        []const u8, // resolved_prog
        []const []const u8, // resolved_args
        []const []const u8, // env_vars
        []const u8, // cwd
        []const StdioSpec, // stdio_specs
        []const u8, // sysroot
    ) bool = null,
    forward_host_spawn_fn: *const fn (
        *anyopaque,
        *anyopaque, // parent_ctx_ptr
        virtual_io.GuestOwner,
        i32, // guest_ov_off
        []const u8, // raw cfg
    ) void,
};

const ProbePhase = enum {
    cand_open,
    cand_read,
    cand_read_wasm,
    user_open,
    user_read,
    wait_lazy_mount,
    done,
};

pub const SpawnProbe = struct {
    alloc: std.mem.Allocator,
    hooks: SpawnHooks,
    paths: PlatformPaths,
    parent_ctx_ptr: *anyopaque,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    raw_cfg: []u8,
    parsed: SpawnConfig,
    merged_env: std.ArrayListUnmanaged([]u8) = .empty,
    effective_cwd: []u8,
    resolved_args: std.ArrayListUnmanaged([]u8) = .empty,
    cur_prog: []u8,
    hop: u8 = 0,
    sysroot: []u8,

    candidates: std.ArrayListUnmanaged([]u8) = .empty,
    cand_idx: usize = 0,
    cur_cand: []const u8 = "",
    file_handle: u64 = 0,
    has_file: bool = false,
    hdr_buf: [256]u8 = undefined,
    wasm_buf: std.ArrayListUnmanaged(u8) = .empty,
    wasm_chunk: []u8 = &.{},
    user_server: ?*mount_user.UserMountServer = null,
    user_fid: u64 = 0,
    user_mem: [24 + 256]u8 = @splat(0),

    ov: pal_abi.Overlapped = .{},
    phase: ProbePhase = .cand_open,
    waiting_tc_idx: u16 = 0,
    abandoned: bool = false,

    pub fn create(
        alloc: std.mem.Allocator,
        hooks: SpawnHooks,
        parent_ctx_ptr: *anyopaque,
        owner: virtual_io.GuestOwner,
        guest_ov_off: i32,
        cfg_bytes: []const u8,
        parent_env_packed: []const u8,
        parent_cwd: []const u8,
        inherited_sysroot: []const u8,
    ) !*SpawnProbe {
        const paths = PlatformPaths.queryFromPal();
        const raw_cfg = try alloc.dupe(u8, cfg_bytes);
        errdefer alloc.free(raw_cfg);

        var parsed = try parseSpawnConfig(alloc, raw_cfg);
        errdefer parsed.deinit(alloc);

        const p = try alloc.create(SpawnProbe);
        errdefer alloc.destroy(p);

        const eff_cwd = if (parsed.cwd.len > 0)
            try alloc.dupe(u8, parsed.cwd)
        else
            try alloc.dupe(u8, parent_cwd);
        errdefer alloc.free(eff_cwd);

        const cur_prog = try alloc.dupe(u8, parsed.program);
        errdefer alloc.free(cur_prog);

        const sysroot_dup = try alloc.dupe(u8, inherited_sysroot);
        errdefer alloc.free(sysroot_dup);

        p.* = .{
            .alloc = alloc,
            .hooks = hooks,
            .paths = paths,
            .parent_ctx_ptr = parent_ctx_ptr,
            .owner = owner,
            .guest_ov_off = guest_ov_off,
            .raw_cfg = raw_cfg,
            .parsed = parsed,
            .effective_cwd = eff_cwd,
            .cur_prog = cur_prog,
            .sysroot = sysroot_dup,
        };
        errdefer p.deinit();

        // Merge parent env + SpawnConfig env overrides.
        var env_it = std.mem.splitScalar(u8, parent_env_packed, 0);
        while (env_it.next()) |kv| {
            if (kv.len == 0) continue;
            try p.putMergedEnv(kv);
        }
        for (p.parsed.env_vars.items) |kv| {
            try p.putMergedEnv(kv);
        }
        for (p.parsed.args.items) |arg| {
            try p.resolved_args.append(alloc, try alloc.dupe(u8, arg));
        }

        try p.buildCandidatesForProgram(p.cur_prog);
        p.startNextCandidate();
        return p;
    }

    pub fn deinit(self: *SpawnProbe) void {
        if (self.has_file) {
            pal_bridge.abi().handle_close(self.file_handle);
            self.has_file = false;
        }
        for (self.candidates.items) |c| self.alloc.free(c);
        self.candidates.deinit(self.alloc);
        for (self.resolved_args.items) |a| self.alloc.free(a);
        self.resolved_args.deinit(self.alloc);
        for (self.merged_env.items) |kv| self.alloc.free(kv);
        self.merged_env.deinit(self.alloc);
        self.alloc.free(self.cur_prog);
        self.alloc.free(self.effective_cwd);
        self.alloc.free(self.sysroot);
        self.wasm_buf.deinit(self.alloc);
        if (self.wasm_chunk.len > 0) self.alloc.free(self.wasm_chunk);
        self.parsed.deinit(self.alloc);
        self.alloc.free(self.raw_cfg);
        self.alloc.destroy(self);
    }

    fn putMergedEnv(self: *SpawnProbe, kv: []const u8) !void {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return;
        const key = kv[0..eq];
        for (self.merged_env.items) |*slot| {
            if (std.mem.indexOfScalar(u8, slot.*, '=')) |seq| {
                if (std.mem.eql(u8, slot.*[0..seq], key)) {
                    const dup = try self.alloc.dupe(u8, kv);
                    self.alloc.free(slot.*);
                    slot.* = dup;
                    return;
                }
            }
        }
        try self.merged_env.append(self.alloc, try self.alloc.dupe(u8, kv));
    }

    fn clearCandidates(self: *SpawnProbe) void {
        for (self.candidates.items) |c| self.alloc.free(c);
        self.candidates.clearRetainingCapacity();
        self.cand_idx = 0;
    }

    fn buildCandidatesForProgram(self: *SpawnProbe, program: []const u8) !void {
        self.clearCandidates();
        if (program.len == 0) return;

        if (hasPathSep(program)) {
            if (isAbsPath(program)) {
                try self.candidates.append(self.alloc, try self.alloc.dupe(u8, program));
                if (self.sysroot.len > 0 and program[0] == '/') {
                    try self.candidates.append(self.alloc, try joinPath(self.alloc, self.sysroot, program[1..], self.paths.sep));
                }
            } else if (self.effective_cwd.len > 0) {
                try self.candidates.append(self.alloc, try joinPath(self.alloc, self.effective_cwd, program, self.paths.sep));
            } else {
                try self.candidates.append(self.alloc, try self.alloc.dupe(u8, program));
            }
            return;
        }

        if (findEnvValue(self.merged_env.items, "PATH")) |path_val| {
            var it = std.mem.splitScalar(u8, path_val, self.paths.list_sep);
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                if (self.paths.list_sep != ':' and dir[0] == '/' and std.mem.indexOfScalar(u8, dir, ':') != null) {
                    var pit = std.mem.splitScalar(u8, dir, ':');
                    while (pit.next()) |pdir| {
                        if (pdir.len == 0) continue;
                        try self.candidates.append(self.alloc, try joinPath(self.alloc, pdir, program, '/'));
                    }
                } else {
                    try self.candidates.append(self.alloc, try joinPath(self.alloc, dir, program, self.paths.sep));
                }
            }
        }
        if (self.sysroot.len > 0) {
            const subs = [_][]const u8{ "usr/local/bin", "usr/bin", "bin" };
            for (subs) |sub| {
                const dir = try joinPath(self.alloc, self.sysroot, sub, self.paths.sep);
                defer self.alloc.free(dir);
                try self.candidates.append(self.alloc, try joinPath(self.alloc, dir, program, self.paths.sep));
            }
        }
    }

    fn startNextCandidate(self: *SpawnProbe) void {
        while (true) {
            if (self.cand_idx >= self.candidates.items.len) {
                self.fallbackToHost();
                return;
            }
            self.cur_cand = self.candidates.items[self.cand_idx];
            self.cand_idx += 1;

            if (self.hooks.mounts) |mt| {
                if (!mt.isEmpty()) {
                    if (mt.findUserMountForPath(self.alloc, self.cur_cand, self.effective_cwd) catch null) |hit| {
                        defer self.alloc.free(hit.rel_path);
                        self.user_server = hit.server;
                        self.user_fid = 0;
                        hit.server.addRef();
                        userProbeOv(self).* = .{};
                        self.phase = .user_open;
                        _ = hit.server.submitRequest(
                            pal_abi.MOUNT_OP_OPEN,
                            0,
                            0,
                            0,
                            0,
                            hit.rel_path,
                            .{
                                .req_id = 0,
                                .kind = .open,
                                .owner = userProbeBridge(self),
                                .ov_off = 0,
                                .alloc_open_handle = userProbeAllocHandle,
                            },
                        ) catch {
                            hit.server.releaseRef();
                            self.user_server = null;
                            self.fallbackToHost();
                            return;
                        };
                        return;
                    }
                    if (mt.resolve(self.alloc, self.cur_cand, self.effective_cwd, true) catch null) |res| {
                        switch (res) {
                            .found => |f| {
                                if (f.node.kind == .file) {
                                    if (f.mount.lazy_failed) {
                                        continue;
                                    }
                                    if (!f.mount.lazy_loaded) {
                                        if (f.mount.lazy_tc_idx) |tc_idx| {
                                            if (self.hooks.request_lazy_load_fn) |req_fn| {
                                                if (!req_fn(self.hooks.ptr, tc_idx)) {
                                                    self.waiting_tc_idx = tc_idx;
                                                    self.phase = .wait_lazy_mount;
                                                    return;
                                                }
                                                self.cand_idx -= 1;
                                                continue;
                                            }
                                        }
                                    }
                                    const hdr_len = @min(f.node.data.len, 256);
                                    const hdr = f.node.data[0..hdr_len];
                                    if (isWasmHeader(hdr)) {
                                        if (self.hooks.spawn_wasm_fn != null) {
                                            self.dispatchWasm(f.node.data);
                                        } else {
                                            self.fallbackToHost();
                                        }
                                        return;
                                    }
                                    if (isArm64ElfHeader(hdr)) {
                                        if (self.hooks.has_kwemu_module_fn(self.hooks.ptr)) {
                                            self.dispatchKwemu();
                                        } else {
                                            self.fallbackToHost();
                                        }
                                        return;
                                    }
                                    if (self.hop < 4) {
                                        if (parseShebang(hdr)) |sb| {
                                            self.followShebang(sb) catch {
                                                self.fallbackToHost();
                                                return;
                                            };
                                            continue;
                                        }
                                    }
                                    self.fallbackToHost();
                                    return;
                                }
                            },
                            .not_found => {
                                if (mt.unloadedToolchainForPath(self.alloc, self.cur_cand, self.effective_cwd)) |tc_idx| {
                                    if (self.hooks.request_lazy_load_fn) |req_fn| {
                                        if (!req_fn(self.hooks.ptr, tc_idx)) {
                                            self.waiting_tc_idx = tc_idx;
                                            self.phase = .wait_lazy_mount;
                                            return;
                                        }
                                        self.cand_idx -= 1;
                                        continue;
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }
            }

            self.ov = .{};
            self.phase = .cand_open;
            pal_bridge.abi().path_open(&self.ov, self.cur_cand.ptr, self.cur_cand.len, 0);
            return;
        }
    }

    fn fallbackToHost(self: *SpawnProbe) void {
        self.phase = .done;
        if (!self.abandoned) {
            self.hooks.forward_host_spawn_fn(
                self.hooks.ptr,
                self.parent_ctx_ptr,
                self.owner,
                self.guest_ov_off,
                self.raw_cfg,
            );
        }
    }

    fn dispatchWasm(self: *SpawnProbe, wasm_bytes: []const u8) void {
        self.phase = .done;
        if (self.abandoned) return;
        if (self.hooks.spawn_wasm_fn) |spawn_fn| {
            const ok = spawn_fn(
                self.hooks.ptr,
                self.parent_ctx_ptr,
                self.owner,
                self.guest_ov_off,
                wasm_bytes,
                self.cur_cand,
                self.resolved_args.items,
                self.merged_env.items,
                self.effective_cwd,
                self.parsed.stdio[0..self.parsed.stdio_count],
                self.sysroot,
            );
            if (ok) return;
        }
        self.hooks.forward_host_spawn_fn(
            self.hooks.ptr,
            self.parent_ctx_ptr,
            self.owner,
            self.guest_ov_off,
            self.raw_cfg,
        );
    }

    fn dispatchKwemu(self: *SpawnProbe) void {
        self.phase = .done;
        if (self.abandoned) return;
        const ok = self.hooks.spawn_kwemu_fn(
            self.hooks.ptr,
            self.parent_ctx_ptr,
            self.owner,
            self.guest_ov_off,
            self.cur_cand,
            self.resolved_args.items,
            self.merged_env.items,
            self.effective_cwd,
            self.parsed.stdio[0..self.parsed.stdio_count],
            self.sysroot,
        );
        if (!ok) {
            self.hooks.forward_host_spawn_fn(
                self.hooks.ptr,
                self.parent_ctx_ptr,
                self.owner,
                self.guest_ov_off,
                self.raw_cfg,
            );
        }
    }

    /// Returns true when the probe reached `.done` and can be destroyed.
    pub fn poll(self: *SpawnProbe) bool {
        while (self.phase != .done) {
            if (self.abandoned) {
                self.phase = .done;
                return true;
            }
            if (self.phase == .wait_lazy_mount) {
                if (self.hooks.is_lazy_tc_ready_fn) |ready_fn| {
                    if (!ready_fn(self.hooks.ptr, self.waiting_tc_idx)) {
                        return false;
                    }
                }
                if (self.cand_idx > 0) self.cand_idx -= 1;
                self.startNextCandidate();
                continue;
            }
            if (self.phase == .user_open or self.phase == .user_read) {
                const uov = userProbeOv(self);
                if ((@atomicLoad(u32, &uov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) {
                    return false;
                }
                if (self.phase == .user_open) {
                    const err = uov.@"error";
                    if (err != 0) {
                        if (self.user_server) |srv| {
                            srv.releaseRef();
                            self.user_server = null;
                        }
                        self.startNextCandidate();
                        continue;
                    }
                    self.user_fid = uov.result_ext;
                    uov.* = .{};
                    self.phase = .user_read;
                    if (self.user_server) |srv| {
                        _ = srv.submitRequest(
                            pal_abi.MOUNT_OP_READ,
                            0,
                            self.user_fid,
                            0,
                            256,
                            &.{},
                            .{
                                .req_id = 0,
                                .kind = .read,
                                .owner = userProbeBridge(self),
                                .ov_off = 0,
                                .out_ptr = 24,
                                .out_len = 256,
                            },
                        ) catch {
                            srv.sendClose(self.user_fid);
                            srv.releaseRef();
                            self.user_server = null;
                            self.startNextCandidate();
                            continue;
                        };
                    }
                    continue;
                } else {
                    const err = uov.@"error";
                    const n: usize = @intCast(@min(uov.result_ext, 256));
                    if (self.user_server) |srv| {
                        srv.sendClose(self.user_fid);
                        srv.releaseRef();
                        self.user_server = null;
                    }
                    if (err != 0) {
                        self.startNextCandidate();
                        continue;
                    }
                    const hdr = self.user_mem[24..][0..n];
                    if (isArm64ElfHeader(hdr)) {
                        if (self.hooks.has_kwemu_module_fn(self.hooks.ptr)) {
                            self.dispatchKwemu();
                        } else {
                            self.fallbackToHost();
                        }
                        return true;
                    }
                    if (self.hop < 4) {
                        if (parseShebang(hdr)) |sb| {
                            self.followShebang(sb) catch {
                                self.fallbackToHost();
                                return true;
                            };
                            continue;
                        }
                    }
                    self.fallbackToHost();
                    return true;
                }
            }
            if ((@atomicLoad(u32, &self.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) {
                return false;
            }
            switch (self.phase) {
                .cand_open => {
                    if (self.ov.@"error" != 0) {
                        self.startNextCandidate();
                        continue;
                    }
                    self.file_handle = self.ov.result_ext;
                    self.has_file = true;
                    self.ov = .{};
                    self.phase = .cand_read;
                    pal_bridge.abi().read(&self.ov, self.file_handle, &self.hdr_buf, self.hdr_buf.len);
                },
                .cand_read => {
                    const err = self.ov.@"error";
                    const n: usize = @intCast(@min(self.ov.result_ext, self.hdr_buf.len));
                    if (err != 0) {
                        pal_bridge.abi().handle_close(self.file_handle);
                        self.has_file = false;
                        self.startNextCandidate();
                        continue;
                    }
                    const hdr = self.hdr_buf[0..n];
                    if (isWasmHeader(hdr) and self.hooks.spawn_wasm_fn != null) {
                        self.wasm_buf.clearRetainingCapacity();
                        self.wasm_buf.appendSlice(self.alloc, hdr) catch {
                            pal_bridge.abi().handle_close(self.file_handle);
                            self.has_file = false;
                            self.fallbackToHost();
                            return true;
                        };
                        if (self.wasm_chunk.len == 0) {
                            self.wasm_chunk = self.alloc.alloc(u8, 65536) catch {
                                pal_bridge.abi().handle_close(self.file_handle);
                                self.has_file = false;
                                self.fallbackToHost();
                                return true;
                            };
                        }
                        self.ov = .{};
                        self.phase = .cand_read_wasm;
                        pal_bridge.abi().read(&self.ov, self.file_handle, self.wasm_chunk.ptr, self.wasm_chunk.len);
                        continue;
                    }
                    pal_bridge.abi().handle_close(self.file_handle);
                    self.has_file = false;
                    if (isArm64ElfHeader(hdr)) {
                        if (self.hooks.has_kwemu_module_fn(self.hooks.ptr)) {
                            self.dispatchKwemu();
                        } else {
                            self.fallbackToHost();
                        }
                        return true;
                    }
                    if (self.hop < 4) {
                        if (parseShebang(hdr)) |sb| {
                            self.followShebang(sb) catch {
                                self.fallbackToHost();
                                return true;
                            };
                            continue;
                        }
                    }
                    // Not an ARM64 ELF, not a WASM executable, and not a valid shebang hop.
                    self.fallbackToHost();
                    return true;
                },
                .cand_read_wasm => {
                    const err = self.ov.@"error";
                    const n: usize = @intCast(@min(self.ov.result_ext, self.wasm_chunk.len));
                    if (err != 0) {
                        pal_bridge.abi().handle_close(self.file_handle);
                        self.has_file = false;
                        self.fallbackToHost();
                        return true;
                    }
                    if (n == 0) {
                        pal_bridge.abi().handle_close(self.file_handle);
                        self.has_file = false;
                        self.dispatchWasm(self.wasm_buf.items);
                        return true;
                    }
                    self.wasm_buf.appendSlice(self.alloc, self.wasm_chunk[0..n]) catch {
                        pal_bridge.abi().handle_close(self.file_handle);
                        self.has_file = false;
                        self.fallbackToHost();
                        return true;
                    };
                    self.ov = .{};
                    pal_bridge.abi().read(&self.ov, self.file_handle, self.wasm_chunk.ptr, self.wasm_chunk.len);
                },
                .wait_lazy_mount, .user_open, .user_read, .done => return true,
            }
        }
        return true;
    }

    fn followShebang(self: *SpawnProbe, sb: ShebangParsed) !void {
        self.hop += 1;
        const script_path = try self.alloc.dupe(u8, self.cur_cand);
        errdefer self.alloc.free(script_path);

        const is_env = std.mem.eql(u8, sb.interp, "/usr/bin/env") or std.mem.endsWith(u8, sb.interp, "/env");
        if (is_env and sb.arg.len > 0) {
            var ws = std.mem.tokenizeAny(u8, sb.arg, " \t");
            const target_prog = ws.next() orelse return error.InvalidShebang;
            var new_args: std.ArrayListUnmanaged([]u8) = .empty;
            errdefer {
                for (new_args.items) |a| self.alloc.free(a);
                new_args.deinit(self.alloc);
            }
            while (ws.next()) |extra| {
                try new_args.append(self.alloc, try self.alloc.dupe(u8, extra));
            }
            try new_args.append(self.alloc, script_path);
            for (self.resolved_args.items) |old| try new_args.append(self.alloc, old);
            self.resolved_args.deinit(self.alloc);
            self.resolved_args = new_args;

            const next_prog = try self.alloc.dupe(u8, target_prog);
            self.alloc.free(self.cur_prog);
            self.cur_prog = next_prog;
        } else {
            var new_args: std.ArrayListUnmanaged([]u8) = .empty;
            errdefer {
                for (new_args.items) |a| self.alloc.free(a);
                new_args.deinit(self.alloc);
            }
            if (sb.arg.len > 0) {
                try new_args.append(self.alloc, try self.alloc.dupe(u8, sb.arg));
            }
            try new_args.append(self.alloc, script_path);
            for (self.resolved_args.items) |old| try new_args.append(self.alloc, old);
            self.resolved_args.deinit(self.alloc);
            self.resolved_args = new_args;

            const next_prog = try self.alloc.dupe(u8, sb.interp);
            self.alloc.free(self.cur_prog);
            self.cur_prog = next_prog;
        }

        try self.buildCandidatesForProgram(self.cur_prog);
        self.startNextCandidate();
    }
};

// ─── Unit Tests ─────────────────────────────────────────────────────────────

test "parseSpawnConfig parses program, args, env, cwd, and stdio specs" {
    const alloc = std.testing.allocator;
    const raw = "myprog\x00-a\x00--flag\x00\x00FOO=bar\x00PATH=/bin\x00\x00/tmp/work\x00\x00pty:120,40,xterm-256color\x00null\x00fd:7\x00\x00";
    var cfg = try parseSpawnConfig(alloc, raw);
    defer cfg.deinit(alloc);

    try std.testing.expectEqualStrings("myprog", cfg.program);
    try std.testing.expectEqual(@as(usize, 2), cfg.args.items.len);
    try std.testing.expectEqualStrings("-a", cfg.args.items[0]);
    try std.testing.expectEqualStrings("--flag", cfg.args.items[1]);
    try std.testing.expectEqual(@as(usize, 2), cfg.env_vars.items.len);
    try std.testing.expectEqualStrings("FOO=bar", cfg.env_vars.items[0]);
    try std.testing.expectEqualStrings("PATH=/bin", cfg.env_vars.items[1]);
    try std.testing.expectEqualStrings("/tmp/work", cfg.cwd);
    try std.testing.expectEqual(@as(usize, 3), cfg.stdio_count);
    try std.testing.expectEqual(StdioKind.pty, cfg.stdio[0].kind);
    try std.testing.expectEqual(@as(u32, 120), cfg.stdio[0].pty_cols);
    try std.testing.expectEqual(@as(u32, 40), cfg.stdio[0].pty_rows);
    try std.testing.expectEqualStrings("xterm-256color", cfg.stdio[0].pty_term);
    try std.testing.expectEqual(StdioKind.null_stream, cfg.stdio[1].kind);
    try std.testing.expectEqual(StdioKind.fd, cfg.stdio[2].kind);
    try std.testing.expectEqual(@as(u64, 7), cfg.stdio[2].fd_handle);
}

test "isArm64ElfHeader validates ELF64 LE EM_AARCH64" {
    var hdr: [64]u8 = @splat(0);
    @memcpy(hdr[0..4], "\x7fELF");
    hdr[4] = 2; // ELFCLASS64
    hdr[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u16, hdr[18..20], 183, .little);
    try std.testing.expect(isArm64ElfHeader(&hdr));

    // x86_64 (62) is rejected
    std.mem.writeInt(u16, hdr[18..20], 62, .little);
    try std.testing.expect(!isArm64ElfHeader(&hdr));

    // Truncated header is rejected
    try std.testing.expect(!isArm64ElfHeader(hdr[0..19]));
}

test "parseShebang extracts interpreter and args" {
    const sb1 = parseShebang("#!/bin/sh -ex\necho hi\n").?;
    try std.testing.expectEqualStrings("/bin/sh", sb1.interp);
    try std.testing.expectEqualStrings("-ex", sb1.arg);

    const sb2 = parseShebang("#!  /usr/bin/env   python3 -u\r\nprint(1)\n").?;
    try std.testing.expectEqualStrings("/usr/bin/env", sb2.interp);
    try std.testing.expectEqualStrings("python3 -u", sb2.arg);

    try std.testing.expect(parseShebang("not a script") == null);
    try std.testing.expect(parseShebang("#!   \n") == null);
}
