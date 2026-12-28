//! Relocation-free, concrete `*PalArena` spawn-config parser and executable
//! format classifier (`\x7fELF` AArch64 vs `\x00asm` WASM vs native host)
//! for asynchronous child dispatch inside the Hourglass runtime.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const virtual_io = @import("virtual_io.zig");
const linux_abi = @import("linux_abi_adapter.zig");
const elf_loader = @import("../frontend/arm64/elf_loader.zig");
const jit_code_cache = @import("../jit/code_cache.zig");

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
    pty_term: []const u8 = &.{},
};

pub const ExecFormat = enum(u8) {
    native_host = 0,
    arm64_elf = 1,
    wasm_module = 2,
    bash_script = 3,
};

pub const SpawnConfig = struct {
    program: []const u8 = &.{},
    args: arena_mod.PalVec([]const u8) = .{},
    env_vars: arena_mod.PalVec([]const u8) = .{},
    cwd: []const u8 = &.{},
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
    if (hdr.len >= 2 and hdr[0] == '#' and hdr[1] == '!') {
        const nl = std.mem.indexOfScalar(u8, hdr, '\n') orelse hdr.len;
        const shebang = std.mem.trim(u8, hdr[2..nl], " \t\r");
        if (std.mem.endsWith(u8, shebang, "/sh") or
            std.mem.endsWith(u8, shebang, "/bash") or
            std.mem.endsWith(u8, shebang, " sh") or
            std.mem.endsWith(u8, shebang, " bash"))
        {
            return .bash_script;
        }
    }
    return .native_host;
}

fn parseStdioSpec(spec: []const u8) StdioSpec {
    if (std.mem.eql(u8, spec, "pipe")) return .{ .kind = .pipe };
    if (std.mem.eql(u8, spec, "null")) return .{ .kind = .null_stream };
    if (std.mem.eql(u8, spec, "pty") or std.mem.startsWith(u8, spec, "pty:")) {
        var s: StdioSpec = .{ .kind = .pty };
        if (std.mem.startsWith(u8, spec, "pty:")) {
            var it = std.mem.splitScalar(u8, spec[4..], ',');
            if (it.next()) |c_str| {
                const c = std.fmt.parseInt(u32, std.mem.trim(u8, c_str, " \t"), 10) catch 80;
                if (c > 0) s.pty_cols = c;
            }
            if (it.next()) |r_str| {
                const r = std.fmt.parseInt(u32, std.mem.trim(u8, r_str, " \t"), 10) catch 24;
                if (r > 0) s.pty_rows = r;
            }
            if (it.next()) |t_str| {
                if (t_str.len > 0) s.pty_term = t_str;
            }
        }
        return s;
    }
    if (std.mem.startsWith(u8, spec, "fd:")) {
        const h = std.fmt.parseInt(u64, std.mem.trim(u8, spec[3..], " \t"), 10) catch 0;
        return .{ .kind = .fd, .fd_handle = h };
    }
    return .{ .kind = .inherit };
}

/// Parses the NUL-delimited Rusticated `process_spawn` configuration buffer,
/// matching `pal/windows/proc_tty.zig`'s exact wire grammar.
pub fn parseSpawnConfig(arena: *arena_mod.PalArena, cfg: []const u8) ?SpawnConfig {
    var out: SpawnConfig = .{};
    var it = std.mem.splitScalar(u8, cfg, 0);
    const prog = it.next() orelse return null;
    if (prog.len == 0) return null;
    out.program = prog;

    // 1. args (NUL-terminated until empty string)
    while (it.next()) |arg| {
        if (arg.len == 0) break;
        if (!out.args.append(arena, arg)) {
            out.deinit(arena);
            return null;
        }
    }
    // 2. env (NUL-terminated until empty string)
    while (it.next()) |ev| {
        if (ev.len == 0) break;
        if (!out.env_vars.append(arena, ev)) {
            out.deinit(arena);
            return null;
        }
    }
    // 3. optional cwd (1 NUL-terminated string; may have 1 extra trailing NUL)
    if (it.next()) |c| {
        out.cwd = c;
        if (c.len > 0) {
            if (it.peek()) |nxt| {
                if (nxt.len == 0) _ = it.next();
            }
        }
    }
    // 4. optional stdio specs (up to 3)
    while (it.next()) |spec| {
        if (spec.len == 0) break;
        if (out.stdio_count < 3) {
            out.stdio[out.stdio_count] = parseStdioSpec(spec);
            out.stdio_count += 1;
        }
    }
    // When no stdio section is provided, default to pipes (matching PAL `processSpawn`).
    if (out.stdio_count == 0) {
        out.stdio = .{ .{ .kind = .pipe }, .{ .kind = .pipe }, .{ .kind = .pipe } };
    }
    return out;
}

const ProbeState = enum(u8) {
    opening = 0,
    reading_hdr = 1,
    reading_elf = 2,
    opening_interp = 3,
    reading_interp = 4,
    done = 5,
};

const AsyncSpawnProbe = struct {
    state: ProbeState = .opening,
    ov: pal_abi.Overlapped = .{},
    parent_ov: *pal_abi.ProcessSpawnOverlapped,
    cfg_copy: []u8 = &.{},
    prog_len: usize = 0,
    file_handle: u64 = 0,
    hdr: [20]u8 = @splat(0),
    chunk: [16384]u8 = undefined,
    elf_buf: arena_mod.PalVec(u8) = .{},
    interp_path: [256]u8 = @splat(0),
    interp_buf: arena_mod.PalVec(u8) = .{},

    fn deinit(self: *AsyncSpawnProbe, arena: *arena_mod.PalArena) void {
        self.interp_buf.deinit(arena);
        self.elf_buf.deinit(arena);
        arena.freeSlice(self.cfg_copy);
    }
};

const ChildLinuxProc = struct {
    guest: linux_abi.LinuxGuest,
    vio: *virtual_io.VirtualIoTable,
    arena: *arena_mod.PalArena,
    in_read_h: u64 = 0,
    out_write_h: u64 = 0,
    err_write_h: u64 = 0,
    inherited_pal_fds: [3]u64 = .{ 0, 0, 0 },
    deferred_close: [3]bool = .{ false, false, false },
    wait_ov: ?*pal_abi.Overlapped = null,
    finished_notified: bool = false,

    fn onGuestWrite(ctx: ?*anyopaque, fd: u32, data: []const u8) isize {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        const h = if (fd == 2) self.err_write_h else self.out_write_h;
        if (h == 0) return @intCast(data.len);
        var tmp_ov: pal_abi.Overlapped = .{};
        _ = self.vio.write(self.arena, &tmp_ov, h, data);
        return @intCast(data.len);
    }

    fn onGuestRead(ctx: ?*anyopaque, fd: u32, out: []u8) isize {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        if (fd != 0 or self.in_read_h == 0) return 0;
        return self.vio.tryRead(self.in_read_h, out);
    }

    fn onGuestReadAsync(ctx: ?*anyopaque, ov: *pal_abi.Overlapped, out: []u8) bool {
        const self: *ChildLinuxProc = @ptrCast(@alignCast(ctx.?));
        if (self.in_read_h == 0) return false;
        return self.vio.read(self.arena, ov, self.in_read_h, out);
    }
};

pub const ChildProcManager = struct {
    vio: virtual_io.VirtualIoTable = .{},
    probes: arena_mod.PalVec(*AsyncSpawnProbe) = .{},
    children: arena_mod.PalVec(?*ChildLinuxProc) = .{},
    jit_cache: ?*jit_code_cache.JitCodeCache = null,
    did_progress: bool = false,

    pub fn deinit(self: *ChildProcManager, arena: *arena_mod.PalArena) void {
        for (self.probes.items) |p| {
            p.deinit(arena);
            arena.destroy(p);
        }
        self.probes.deinit(arena);
        for (self.children.items) |slot| {
            if (slot) |c| {
                c.guest.deinit();
                arena.destroy(c);
            }
        }
        self.children.deinit(arena);
        self.vio.deinit(arena);
    }

    /// Starts an asynchronous header probe for `cfg`; falls back to `abi.process_spawn`
    /// if the program cannot be opened directly (e.g. PATH-resolved host tools).
    pub fn submitSpawn(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        parent_ov: *pal_abi.ProcessSpawnOverlapped,
        cfg: []const u8,
    ) void {
        // Fast path: only probe paths containing '/' or '\' (bare names go straight to OS PATH).
        const nul = std.mem.indexOfScalar(u8, cfg, 0) orelse cfg.len;
        const prog = cfg[0..nul];
        const has_sep = (std.mem.indexOfScalar(u8, prog, '/') != null) or (std.mem.indexOfScalar(u8, prog, '\\') != null);
        if (!has_sep or prog.len == 0) {
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        }
        const probe = arena.create(AsyncSpawnProbe) orelse {
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        };
        const cfg_copy = arena.allocSlice(u8, cfg.len) orelse {
            arena.destroy(probe);
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        };
        @memcpy(cfg_copy, cfg);
        probe.* = .{
            .state = .opening,
            .parent_ov = parent_ov,
            .cfg_copy = cfg_copy,
            .prog_len = prog.len,
        };
        if (!self.probes.append(arena, probe)) {
            probe.deinit(arena);
            arena.destroy(probe);
            abi.process_spawn(&parent_ov.header, cfg.ptr, cfg.len);
            return;
        }
        abi.path_open(&probe.ov, cfg_copy.ptr, prog.len, 0);
        self.poll(arena, abi);
    }

    pub fn submitWait(self: *ChildProcManager, ov: *pal_abi.Overlapped, child_handle: u64) bool {
        if ((child_handle & virtual_io.HANDLE_TAG_MASK) != virtual_io.CHILD_PROC_TAG) return false;
        const idx: usize = @intCast(child_handle & virtual_io.HANDLE_INDEX_MASK);
        if (idx >= self.children.items.len) {
            virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        }
        const c = self.children.items[idx] orelse {
            virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
            return true;
        };
        if (c.guest.exited) {
            virtual_io.completeOverlapped(ov, 0, 0, @as(u64, @as(u32, @bitCast(c.guest.exit_code))));
        } else {
            c.wait_ov = ov;
        }
        return true;
    }

    /// If `h` is a host PAL handle inherited by a running in-process child via
    /// `fd:<tok>`, defers closing `h` until the child exits (preventing premature
    /// EBADF when the parent closes its end of a pipe right after `process_spawn`).
    pub fn deferCloseIfChildFd(self: *ChildProcManager, h: u64) bool {
        if (h < 3) return false;
        for (self.children.items) |slot| {
            const c = slot orelse continue;
            if (c.guest.exited) continue;
            for (0..3) |s_i| {
                if (c.inherited_pal_fds[s_i] == h) {
                    c.deferred_close[s_i] = true;
                    return true;
                }
            }
        }
        return false;
    }

    pub fn closeHandle(self: *ChildProcManager, arena: *arena_mod.PalArena, h: u64) bool {
        if (!virtual_io.isVirtualHandle(h)) return false;
        if ((h & virtual_io.HANDLE_TAG_MASK) == virtual_io.CHILD_PROC_TAG) {
            const idx: usize = @intCast(h & virtual_io.HANDLE_INDEX_MASK);
            if (idx < self.children.items.len) {
                if (self.children.items[idx]) |c| {
                    if (c.guest.exited) {
                        c.guest.deinit();
                        arena.destroy(c);
                        self.children.items[idx] = null;
                    }
                }
            }
            return true;
        }
        return self.vio.close(arena, h);
    }

    fn launchElfChild(
        self: *ChildProcManager,
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        probe: *AsyncSpawnProbe,
    ) void {
        const child = arena.create(ChildLinuxProc) orelse {
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        const guest = linux_abi.LinuxGuest.init(arena, arena.backing, 16 * 1024 * 1024) orelse {
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        child.* = .{
            .guest = guest,
            .vio = &self.vio,
            .arena = arena,
        };
        child.guest.abi = abi;
        child.guest.jit_cache = self.jit_cache;
        child.guest.write_ctx = child;
        child.guest.write_fn = ChildLinuxProc.onGuestWrite;
        child.guest.read_ctx = child;
        child.guest.read_fn = ChildLinuxProc.onGuestRead;
        child.guest.read_async_fn = ChildLinuxProc.onGuestReadAsync;

        var parsed = parseSpawnConfig(arena, probe.cfg_copy) orelse {
            child.guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_INVALID, 0, 0);
            return;
        };
        defer parsed.deinit(arena);

        var argv_buf: [64][]const u8 = undefined;
        var prog_posix_buf: [512]u8 = undefined;
        if (parsed.program.len > 0 and parsed.program[0] == '\\' and parsed.program.len <= prog_posix_buf.len) {
            for (parsed.program, 0..) |ch, pi| {
                prog_posix_buf[pi] = if (ch == '\\') '/' else ch;
            }
            argv_buf[0] = prog_posix_buf[0..parsed.program.len];
        } else {
            argv_buf[0] = parsed.program;
        }
        const extra = @min(parsed.args.items.len, argv_buf.len - 1);
        for (0..extra) |i| argv_buf[i + 1] = parsed.args.items[i];

        const interp_slice: ?[]const u8 = if (probe.interp_buf.items.len > 0) probe.interp_buf.items else null;
        if (child.guest.loadElfWithInterp(probe.elf_buf.items, interp_slice, argv_buf[0 .. 1 + extra], parsed.env_vars.items) != .none) {
            child.guest.deinit();
            arena.destroy(child);
            abi.process_spawn(&probe.parent_ov.header, probe.cfg_copy.ptr, probe.cfg_copy.len);
            return;
        }

        const child_h = virtual_io.CHILD_PROC_TAG | @as(u64, @intCast(self.children.items.len));
        var in_h_parent: u64 = 0;
        var out_h_parent: u64 = 0;
        var err_h_parent: u64 = 0;
        var pty_h_parent: u64 = 0;

        // `pty.Start` emits a single `pty:cols,rows,term` spec in `stdio[0]` covering all 3 FDs.
        if (parsed.stdio_count == 1 and parsed.stdio[0].kind == .pty) {
            const spec = parsed.stdio[0];
            child.guest.tty.is_tty = true;
            child.guest.tty.cols = @truncate(spec.pty_cols);
            child.guest.tty.rows = @truncate(spec.pty_rows);
            for (0..3) |s_i| {
                child.guest.fds[s_i] = .{ .kind = .stdio, .host_fd = s_i };
            }
            const in_pair = self.vio.createPipe(arena) orelse {
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const out_pair = self.vio.createPipe(arena) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            const pty_master = self.vio.createPtyMaster(arena, out_pair.read_h, in_pair.write_h) orelse {
                _ = self.vio.close(arena, in_pair.read_h);
                _ = self.vio.close(arena, in_pair.write_h);
                _ = self.vio.close(arena, out_pair.read_h);
                _ = self.vio.close(arena, out_pair.write_h);
                child.guest.deinit();
                arena.destroy(child);
                virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                return;
            };
            child.in_read_h = in_pair.read_h;
            child.out_write_h = out_pair.write_h;
            child.err_write_h = out_pair.write_h;
            pty_h_parent = pty_master;
            out_h_parent = pty_master;
        } else {
            // Wire child stdio FDs 0/1/2 according to SpawnConfig.stdio specs.
            for (0..3) |s_i| {
                const spec = parsed.stdio[s_i];
                switch (spec.kind) {
                    .pipe => {
                        const pair = self.vio.createPipe(arena) orelse {
                            if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
                            if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
                            if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
                            if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
                            child.guest.deinit();
                            arena.destroy(child);
                            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
                            return;
                        };
                        if (s_i == 0) {
                            child.in_read_h = pair.read_h;
                            in_h_parent = pair.write_h;
                        } else if (s_i == 1) {
                            child.out_write_h = pair.write_h;
                            out_h_parent = pair.read_h;
                        } else {
                            child.err_write_h = pair.write_h;
                            err_h_parent = pair.read_h;
                        }
                    },
                    .fd => {
                        child.guest.fds[s_i] = .{ .kind = .pal_file, .host_fd = spec.fd_handle };
                        child.inherited_pal_fds[s_i] = spec.fd_handle;
                    },
                    .inherit => {
                        child.guest.fds[s_i] = .{ .kind = .pal_file, .host_fd = s_i };
                    },
                    .pty => {
                        child.guest.tty.is_tty = true;
                        child.guest.tty.cols = @truncate(spec.pty_cols);
                        child.guest.tty.rows = @truncate(spec.pty_rows);
                        child.guest.fds[s_i] = .{ .kind = .stdio, .host_fd = s_i };
                    },
                    .null_stream => {
                        child.guest.fds[s_i] = .{ .kind = .dev_null };
                    },
                }
            }
        }

        if (!self.children.append(arena, child)) {
            if (child.in_read_h != 0) _ = self.vio.close(arena, child.in_read_h);
            if (in_h_parent != 0) _ = self.vio.close(arena, in_h_parent);
            if (child.out_write_h != 0) _ = self.vio.close(arena, child.out_write_h);
            if (out_h_parent != 0) _ = self.vio.close(arena, out_h_parent);
            if (child.err_write_h != 0) _ = self.vio.close(arena, child.err_write_h);
            if (err_h_parent != 0) _ = self.vio.close(arena, err_h_parent);
            child.guest.deinit();
            arena.destroy(child);
            virtual_io.completeOverlapped(&probe.parent_ov.header, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        }

        probe.parent_ov.child_handle = child_h;
        probe.parent_ov.in_handle = in_h_parent;
        probe.parent_ov.out_handle = out_h_parent;
        probe.parent_ov.err_handle = err_h_parent;
        probe.parent_ov.pty_handle = pty_h_parent;
        virtual_io.completeOverlapped(&probe.parent_ov.header, 0, 0, child_h);
        self.did_progress = true;
    }

    /// Polls all in-flight async `SpawnProbe`s and steps runnable in-process `LinuxGuest` children.
    pub fn hasRunnableChildren(self: *const ChildProcManager) bool {
        for (self.children.items) |slot| {
            if (slot) |c| {
                if (c.guest.exited and !c.finished_notified) return true;
                if (!c.guest.exited and c.guest.thread_state == .runnable) return true;
            }
        }
        return false;
    }

    pub fn poll(self: *ChildProcManager, arena: *arena_mod.PalArena, abi: *const pal_abi.PalAbiTable) void {
        var i: usize = 0;
        while (i < self.probes.items.len) {
            const p = self.probes.items[i];
            const flags = @atomicLoad(u32, &p.ov.flags, .acquire);
            if ((flags & pal_abi.FLAG_COMPLETED) == 0) {
                i += 1;
                continue;
            }
            self.did_progress = true;
            switch (p.state) {
                .opening => {
                    if (p.ov.@"error" != 0) {
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        p.file_handle = p.ov.result_ext;
                        p.ov = .{};
                        p.state = .reading_hdr;
                        abi.read(&p.ov, p.file_handle, &p.hdr, p.hdr.len);
                    }
                },
                .reading_hdr => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.hdr.len));
                    if (p.ov.@"error" != 0 or classifyHeader(p.hdr[0..n]) != .arm64_elf) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        _ = p.elf_buf.appendSlice(arena, p.hdr[0..n]);
                        p.ov = .{};
                        p.state = .reading_elf;
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    }
                },
                .reading_elf => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.chunk.len));
                    if (p.ov.@"error" != 0) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else if (n > 0) {
                        _ = p.elf_buf.appendSlice(arena, p.chunk[0..n]);
                        p.ov = .{};
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    } else {
                        abi.handle_close(p.file_handle);
                        if (elf_loader.extractInterpPath(p.elf_buf.items)) |ipath| {
                            const cp = @min(ipath.len, p.interp_path.len);
                            @memcpy(p.interp_path[0..cp], ipath[0..cp]);
                            p.ov = .{};
                            p.state = .opening_interp;
                            abi.path_open(&p.ov, &p.interp_path, cp, 0);
                        } else {
                            self.launchElfChild(arena, abi, p);
                            p.state = .done;
                        }
                    }
                },
                .opening_interp => {
                    if (p.ov.@"error" != 0) {
                        // Missing dynamic linker: fall back to host process_spawn.
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else {
                        p.file_handle = p.ov.result_ext;
                        p.ov = .{};
                        p.state = .reading_interp;
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    }
                },
                .reading_interp => {
                    const n: usize = @intCast(@min(p.ov.result_ext, p.chunk.len));
                    if (p.ov.@"error" != 0) {
                        abi.handle_close(p.file_handle);
                        abi.process_spawn(&p.parent_ov.header, p.cfg_copy.ptr, p.cfg_copy.len);
                        p.state = .done;
                    } else if (n > 0) {
                        _ = p.interp_buf.appendSlice(arena, p.chunk[0..n]);
                        p.ov = .{};
                        abi.read(&p.ov, p.file_handle, &p.chunk, p.chunk.len);
                    } else {
                        abi.handle_close(p.file_handle);
                        self.launchElfChild(arena, abi, p);
                        p.state = .done;
                    }
                },
                .done => {},
            }
            if (p.state == .done) {
                p.deinit(arena);
                arena.destroy(p);
                const last = self.probes.items.len - 1;
                self.probes.items[i] = self.probes.items[last];
                self.probes.items.len = last;
            } else {
                i += 1;
            }
        }

        // Step active in-process LinuxGuest children.
        for (self.children.items) |slot| {
            const c = slot orelse continue;
            if (!c.guest.exited) {
                var slices: u32 = 0;
                while (!c.guest.exited and slices < 16) : (slices += 1) {
                    const st = c.guest.step(4096);
                    if (st == .exited or st == .yielded or st == .trapped) {
                        self.did_progress = true;
                    }
                    if (st == .trapped) {
                        c.guest.exited = true;
                        c.guest.exit_code = 139; // SIGSEGV
                        break;
                    }
                    if (st != .yielded) break;
                }
            }
            if (c.guest.exited and !c.finished_notified) {
                c.finished_notified = true;
                if (c.in_read_h != 0) {
                    _ = self.vio.close(arena, c.in_read_h);
                    c.in_read_h = 0;
                }
                const closed_out = c.out_write_h;
                if (c.out_write_h != 0) {
                    _ = self.vio.close(arena, c.out_write_h);
                    c.out_write_h = 0;
                }
                if (c.err_write_h != 0) {
                    if (c.err_write_h != closed_out) {
                        _ = self.vio.close(arena, c.err_write_h);
                    }
                    c.err_write_h = 0;
                }
                for (0..3) |s_i| {
                    if (c.deferred_close[s_i] and c.inherited_pal_fds[s_i] >= 3) {
                        abi.handle_close(c.inherited_pal_fds[s_i]);
                        c.deferred_close[s_i] = false;
                        c.inherited_pal_fds[s_i] = 0;
                    }
                }
                if (c.wait_ov) |wov| {
                    c.wait_ov = null;
                    virtual_io.completeOverlapped(wov, 0, 0, @as(u64, @as(u32, @bitCast(c.guest.exit_code))));
                }
                self.did_progress = true;
            }
        }
    }
};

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

test "ChildProcManager spawns AArch64 ELF64 asynchronously, captures stdout pipe, and completes wait" {
    const MockPal = struct {
        var elf_data: [512]u8 = @splat(0);
        var elf_len: usize = 0;
        var read_off: usize = 0;

        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(.c) void {
            read_off = 0;
            virtual_io.completeOverlapped(ov, 0, 0, 77);
        }
        fn read(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(.c) void {
            if (h != 77) {
                virtual_io.completeOverlapped(ov, pal_abi.ERROR_BADF, 0, 0);
                return;
            }
            const rem = elf_len - read_off;
            const n = @min(rem, len);
            if (n > 0) {
                @memcpy(buf[0..n], elf_data[read_off .. read_off + n]);
                read_off += n;
            }
            virtual_io.completeOverlapped(ov, 0, 0, n);
        }
        fn handleClose(_: u64) callconv(.c) void {}
    };

    // Build a minimal AArch64 ELF64 binary that writes "hi" to fd 1 and exits 42:
    //   0x400080: mov x0, #1          (0xD2800020)
    //   0x400084: adr x1, +0x1C       (0x100000E1) -> 0x4000A0 ("hi")
    //   0x400088: mov x2, #2          (0xD2800042)
    //   0x40008C: mov x8, #64         (0xD2800808) ; SYS_write
    //   0x400090: svc #0              (0xD4000001)
    //   0x400094: mov x0, #42         (0xD2800540)
    //   0x400098: mov x8, #94         (0xD2800BC8) ; SYS_exit_group
    //   0x40009C: svc #0              (0xD4000001)
    //   0x4000A0: "hi"
    var elf: [512]u8 = @splat(0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2; // ELFCLASS64
    elf[5] = 1; // ELFDATA2LSB
    elf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, elf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, elf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x400080, .little); // e_entry
    std.mem.writeInt(u64, elf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, elf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, elf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, elf[56..58], 1, .little); // e_phnum

    // Program header at offset 64: PT_LOAD vaddr 0x400000, offset 0, filesz 256, memsz 256, PF_R|PF_X
    std.mem.writeInt(u32, elf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, elf[68..72], 5, .little); // PF_R | PF_X
    std.mem.writeInt(u64, elf[72..80], 0, .little); // p_offset
    std.mem.writeInt(u64, elf[80..88], 0x400000, .little); // p_vaddr
    std.mem.writeInt(u64, elf[88..96], 0x400000, .little); // p_paddr
    std.mem.writeInt(u64, elf[96..104], 256, .little); // p_filesz
    std.mem.writeInt(u64, elf[104..112], 256, .little); // p_memsz
    std.mem.writeInt(u64, elf[112..120], 4096, .little); // p_align

    const code = [_]u32{
        0xD2800020, // mov x0, #1
        0x100000E1, // adr x1, #0x1c -> 0x4000A0
        0xD2800042, // mov x2, #2
        0xD2800808, // mov x8, #64 (SYS_write)
        0xD4000001, // svc #0
        0xD2800540, // mov x0, #42
        0xD2800BC8, // mov x8, #94 (SYS_exit_group)
        0xD4000001, // svc #0
    };
    for (code, 0..) |insn, idx| {
        const off = 0x80 + idx * 4;
        std.mem.writeInt(u32, elf[off..][0..4], insn, .little);
    }
    elf[0xA0] = 'h';
    elf[0xA1] = 'i';
    MockPal.elf_data = elf;
    MockPal.elf_len = 256;

    var abi: pal_abi.PalAbiTable = undefined;
    abi.path_open = MockPal.pathOpen;
    abi.read = MockPal.read;
    abi.handle_close = MockPal.handleClose;

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mgr: ChildProcManager = .{};
    defer mgr.deinit(&arena);

    var spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
    const cfg = "/bin/hello\x00\x00\x00\x00pipe\x00pipe\x00pipe\x00";
    mgr.submitSpawn(&arena, &abi, &spawn_ov, cfg);

    // Poll until spawn completes and child executes to exit.
    var ticks: u32 = 0;
    while (ticks < 16) : (ticks += 1) {
        mgr.poll(&arena, &abi);
    }
    try std.testing.expect((spawn_ov.header.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u32, 0), spawn_ov.header.@"error");
    try std.testing.expect(virtual_io.isVirtualHandle(spawn_ov.child_handle));
    try std.testing.expect(virtual_io.isVirtualHandle(spawn_ov.out_handle));

    // Read captured stdout from the virtual pipe.
    var out_buf: [16]u8 = @splat(0);
    var read_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.vio.read(&arena, &read_ov, spawn_ov.out_handle, &out_buf));
    try std.testing.expect((read_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 2), read_ov.result_ext);
    try std.testing.expectEqualStrings("hi", out_buf[0..2]);

    // Wait on child handle and verify exit code 42.
    var wait_ov: pal_abi.Overlapped = .{};
    try std.testing.expect(mgr.submitWait(&wait_ov, spawn_ov.child_handle));
    try std.testing.expect((wait_ov.flags & pal_abi.FLAG_COMPLETED) != 0);
    try std.testing.expectEqual(@as(u64, 42), wait_ov.result_ext);

    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.in_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.out_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.err_handle));
    try std.testing.expect(mgr.closeHandle(&arena, spawn_ov.child_handle));
}
