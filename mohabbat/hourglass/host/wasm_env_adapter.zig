//! Relocation-free 46-import Rusticated `"env"` host adapter bridging WASM
//! `call_host` safepoints directly to `PalAbiTable` over `LinearSlab`.
//! Uses `PackedStringTable` so name resolution emits zero `.data.rel.ro` pointers.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const relptr = @import("../core/relptr.zig");
const linear_slab = @import("../mem/linear_slab.zig");
const despatch = @import("../interp/despatch.zig");
const wasm_decoder = @import("../frontend/wasm/decoder.zig");
const mount_user = @import("mount_user.zig");
const virtual_io = @import("virtual_io.zig");
const spawn_despatch = @import("spawn_despatch.zig");

pub const EnvImportId = enum(u8) {
    host_panic = 0,
    rusticated_debug = 1,
    process_exit = 2,
    get_time = 3,
    get_random = 4,
    get_args = 5,
    get_env = 6,
    get_cwd = 7,
    set_cwd = 8,
    get_platform_info = 9,
    timer_set = 10,
    cancel = 11,
    read = 12,
    write = 13,
    seek = 14,
    handle_truncate = 15,
    handle_close = 16,
    path_open = 17,
    dir_read = 18,
    path_stat = 19,
    path_link = 20,
    path_symlink = 21,
    path_readlink = 22,
    path_chmod = 23,
    path_set_times = 24,
    path_remove = 25,
    path_mkdir = 26,
    path_rename = 27,
    net_open = 28,
    net_accept = 29,
    net_lookup = 30,
    net_cert_verify = 31,
    process_spawn = 32,
    process_pipe = 33,
    process_wait = 34,
    process_signal = 35,
    signal_wait = 36,
    tty_set_mode = 37,
    tty_get_size = 38,
    tty_set_size = 39,
    fd_isatty = 40,
    system_info_wait = 41,
    watch_read = 42,
    mount_open = 43,
    mount_read = 44,
    mount_reply = 45,

    pub const count: usize = 46;
};

const EnvNames = relptr.PackedStringTable(&.{
    "host_panic",
    "rusticated_debug",
    "process_exit",
    "get_time",
    "get_random",
    "get_args",
    "get_env",
    "get_cwd",
    "set_cwd",
    "get_platform_info",
    "timer_set",
    "cancel",
    "read",
    "write",
    "seek",
    "handle_truncate",
    "handle_close",
    "path_open",
    "dir_read",
    "path_stat",
    "path_link",
    "path_symlink",
    "path_readlink",
    "path_chmod",
    "path_set_times",
    "path_remove",
    "path_mkdir",
    "path_rename",
    "net_open",
    "net_accept",
    "net_lookup",
    "net_cert_verify",
    "process_spawn",
    "process_pipe",
    "process_wait",
    "process_signal",
    "signal_wait",
    "tty_set_mode",
    "tty_get_size",
    "tty_set_size",
    "fd_isatty",
    "system_info_wait",
    "watch_read",
    "mount_open",
    "mount_read",
    "mount_reply",
});

/// Resolves a Rusticated `"env"` import name with zero pointer relocations.
pub fn resolveImportName(name: []const u8) ?EnvImportId {
    for (0..EnvNames.count) |i| {
        if (std.mem.eql(u8, EnvNames.get(i), name)) {
            return @enumFromInt(@as(u8, @intCast(i)));
        }
    }
    return null;
}

pub const WasmEnvAdapter = struct {
    arena: ?*arena_mod.PalArena = null,
    abi: ?*const pal_abi.PalAbiTable = null,
    child_abi: ?*const pal_abi.PalAbiTable = null,
    linear_mem: ?*linear_slab.LinearSlab = null,
    user_mounts: mount_user.UserMountTable = .{},
    child_mgr: spawn_despatch.ChildProcManager = .{},
    /// Maps WASM imported func index -> `EnvImportId`.
    import_map: []EnvImportId = &.{},
    /// When true, guest pointers/lengths in `"env"` calls use full 64-bit linear offsets.
    is_64bit_guest: bool = false,
    exited: bool = false,
    exit_code: i32 = 0,
    last_debug_code: i32 = 0,

    pub fn bindModule(
        arena: *arena_mod.PalArena,
        mod: *const wasm_decoder.WasmModule,
        abi_ptr: ?*const pal_abi.PalAbiTable,
        slab: ?*linear_slab.LinearSlab,
    ) errors.Result(WasmEnvAdapter) {
        const n = mod.imported_func_count;
        const map: []EnvImportId = if (n > 0)
            arena.allocSlice(EnvImportId, n) orelse return .{ .err = .out_of_memory }
        else
            &.{};

        var idx: usize = 0;
        for (mod.imports.items) |imp| {
            if (imp.kind != 0) continue;
            if (!std.mem.eql(u8, imp.module_name, "env")) {
                arena.freeSlice(map);
                return .{ .err = .host_import_rejected };
            }
            map[idx] = resolveImportName(imp.field_name) orelse {
                arena.freeSlice(map);
                return .{ .err = .host_import_rejected };
            };
            idx += 1;
        }

        return .{
            .ok = .{
                .arena = arena,
                .abi = abi_ptr,
                .linear_mem = slab,
                .import_map = map,
            },
        };
    }

    /// Binds canonical 1:1 `EnvImportId` table for native `SRKA` guests whose
    /// `CallHost` target IDs directly encode `EnvImportId`.
    pub fn bindSrkImports(
        arena: *arena_mod.PalArena,
        abi_ptr: ?*const pal_abi.PalAbiTable,
        slab: ?*linear_slab.LinearSlab,
    ) errors.Result(WasmEnvAdapter) {
        const map = arena.allocSlice(EnvImportId, EnvImportId.count) orelse return .{ .err = .out_of_memory };
        for (0..EnvImportId.count) |i| {
            map[i] = @enumFromInt(@as(u8, @intCast(i)));
        }
        return .{
            .ok = .{
                .arena = arena,
                .abi = abi_ptr,
                .linear_mem = slab,
                .import_map = map,
                .is_64bit_guest = true,
            },
        };
    }

    pub fn deinit(self: *WasmEnvAdapter, arena: *arena_mod.PalArena) void {
        self.child_mgr.deinit(arena);
        self.user_mounts.deinit(arena);
        arena.freeSlice(self.import_map);
        self.import_map = &.{};
    }

    pub fn hostBridge(self: *WasmEnvAdapter) despatch.HostBridge {
        return .{
            .ctx = self,
            .call_fn = despatchCallback,
        };
    }

    fn guestSlice(self: *const WasmEnvAdapter, ptr_u64: u64, len_u64: u64) ?[]u8 {
        const slab = self.linear_mem orelse return null;
        if (self.is_64bit_guest) {
            return slab.slice(ptr_u64, len_u64);
        }
        const ptr_i32: i32 = @bitCast(@as(u32, @truncate(ptr_u64)));
        const len_i32: i32 = @bitCast(@as(u32, @truncate(len_u64)));
        if (ptr_i32 < 0 or len_i32 < 0) return null;
        return slab.slice(@intCast(ptr_i32), @intCast(len_i32));
    }

    fn guestOverlapped(self: *const WasmEnvAdapter, ov_u64: u64) ?*pal_abi.Overlapped {
        const bytes = self.guestSlice(ov_u64, @sizeOf(pal_abi.Overlapped)) orelse return null;
        if ((@intFromPtr(bytes.ptr) & (@alignOf(pal_abi.Overlapped) - 1)) != 0) return null;
        return @ptrCast(@alignCast(bytes.ptr));
    }

    fn isPathKey(key: []const u8, is_windows: bool) bool {
        if (key.len != 4) return false;
        if (!is_windows) return std.mem.eql(u8, key, "PATH");
        return (key[0] == 'P' or key[0] == 'p') and
            (key[1] == 'A' or key[1] == 'a') and
            (key[2] == 'T' or key[2] == 't') and
            (key[3] == 'H' or key[3] == 'h');
    }

    fn hasMohabbatBinInPath(val: []const u8) bool {
        return std.mem.indexOf(u8, val, "/.mohabbat/bin") != null or
            std.mem.indexOf(u8, val, "\\.mohabbat\\bin") != null;
    }

    fn getEnvWithMohabbatBin(self: *WasmEnvAdapter, a: *const pal_abi.PalAbiTable, dst: []u8) u64 {
        const ar = self.arena orelse return a.get_env(dst.ptr, dst.len);
        var dummy: [1]u8 = .{0};
        const meta = a.get_env(&dummy, 0);
        const raw_len: usize = @truncate(meta & 0xFFFF_FFFF);
        if (raw_len == 0) {
            const fallback = "PATH=/.mohabbat/bin\x00";
            if (dst.len >= fallback.len) {
                @memcpy(dst[0..fallback.len], fallback);
            }
            return (@as(u64, 1) << 32) | @as(u64, fallback.len);
        }
        const raw = ar.allocSlice(u8, raw_len) orelse return a.get_env(dst.ptr, dst.len);
        defer ar.freeSlice(raw);
        const got = a.get_env(raw.ptr, raw.len);
        const actual_len: usize = @min(@as(usize, @truncate(got & 0xFFFF_FFFF)), raw.len);

        var pinfo: pal_abi.AbiPlatformInfo = std.mem.zeroes(pal_abi.AbiPlatformInfo);
        _ = a.get_platform_info(@ptrCast(&pinfo), @sizeOf(pal_abi.AbiPlatformInfo));
        const is_windows = (pinfo.os_kind == pal_abi.OS_KIND_WINDOWS);
        const sep: u8 = if (pinfo.path_list_separator != 0) pinfo.path_list_separator else if (is_windows) ';' else ':';
        const prefix = "/.mohabbat/bin";

        // Pass 1: measure total output length and entry count.
        var count: u64 = 0;
        var needed: usize = 0;
        var saw_path = false;
        var pos: usize = 0;
        while (pos < actual_len) {
            const nul = std.mem.indexOfScalarPos(u8, raw[0..actual_len], pos, 0) orelse actual_len;
            const entry = raw[pos..nul];
            pos = if (nul < actual_len) nul + 1 else actual_len;
            if (entry.len == 0) continue;
            count += 1;
            if (!saw_path) {
                if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
                    if (isPathKey(entry[0..eq], is_windows)) {
                        saw_path = true;
                        const val = entry[eq + 1 ..];
                        if (!hasMohabbatBinInPath(val)) {
                            needed += eq + 1 + prefix.len + (if (val.len > 0) @as(usize, 1) + val.len else 0) + 1;
                            continue;
                        }
                    }
                }
            }
            needed += entry.len + 1;
        }
        const extra_path_entry = "PATH=/.mohabbat/bin";
        if (!saw_path) {
            count += 1;
            needed += extra_path_entry.len + 1;
        }

        if (needed > dst.len) {
            return (count << 32) | @as(u64, @intCast(needed));
        }

        // Pass 2: write entries into dst.
        var out_off: usize = 0;
        var wrote_path = false;
        pos = 0;
        while (pos < actual_len) {
            const nul = std.mem.indexOfScalarPos(u8, raw[0..actual_len], pos, 0) orelse actual_len;
            const entry = raw[pos..nul];
            pos = if (nul < actual_len) nul + 1 else actual_len;
            if (entry.len == 0) continue;
            if (!wrote_path) {
                if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
                    if (isPathKey(entry[0..eq], is_windows)) {
                        wrote_path = true;
                        const val = entry[eq + 1 ..];
                        if (!hasMohabbatBinInPath(val)) {
                            @memcpy(dst[out_off..][0 .. eq + 1], entry[0 .. eq + 1]);
                            out_off += eq + 1;
                            @memcpy(dst[out_off..][0..prefix.len], prefix);
                            out_off += prefix.len;
                            if (val.len > 0) {
                                dst[out_off] = sep;
                                out_off += 1;
                                @memcpy(dst[out_off..][0..val.len], val);
                                out_off += val.len;
                            }
                            dst[out_off] = 0;
                            out_off += 1;
                            continue;
                        }
                    }
                }
            }
            @memcpy(dst[out_off..][0..entry.len], entry);
            out_off += entry.len;
            dst[out_off] = 0;
            out_off += 1;
        }
        if (!wrote_path) {
            @memcpy(dst[out_off..][0..extra_path_entry.len], extra_path_entry);
            out_off += extra_path_entry.len;
            dst[out_off] = 0;
            out_off += 1;
        }
        return (count << 32) | @as(u64, @intCast(out_off));
    }

    fn despatchCallback(
        ctx_ptr: ?*anyopaque,
        host_id: u16,
        args: []const u64,
        out_val: *u64,
    ) despatch.HostCallOutcome {
        const self: *WasmEnvAdapter = @ptrCast(@alignCast(ctx_ptr orelse return .trap));
        if (host_id >= self.import_map.len) return .trap;
        const imp = self.import_map[host_id];

        switch (imp) {
            .rusticated_debug => {
                if (args.len < 1) return .trap;
                const code: i32 = @bitCast(@as(u32, @truncate(args[0])));
                self.last_debug_code = code;
                if (self.abi) |a| a.rusticated_debug(code);
                return .completed;
            },
            .process_exit => {
                if (args.len < 1) return .trap;
                const code: i32 = @bitCast(@as(u32, @truncate(args[0])));
                self.exited = true;
                self.exit_code = code;
                out_val.* = if (self.abi) |a| a.process_exit(code, null) else 0;
                return .completed;
            },
            .host_panic => {
                if (args.len < 2) return .trap;
                const msg = self.guestSlice(args[0], args[1]) orelse return .trap;
                if (self.abi) |a| a.host_panic(msg.ptr, msg.len);
                return .trap;
            },
            .get_time => {
                out_val.* = if (self.abi) |a| a.get_time() else 0;
                return .completed;
            },
            .get_random => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                if (self.abi) |a| a.get_random(buf.ptr, buf.len);
                return .completed;
            },
            .get_args => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                out_val.* = if (self.abi) |a| a.get_args(buf.ptr, buf.len) else 0;
                return .completed;
            },
            .get_env => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                if (self.abi) |a| {
                    out_val.* = self.getEnvWithMohabbatBin(a, buf);
                } else {
                    out_val.* = 0;
                }
                return .completed;
            },
            .get_cwd => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                out_val.* = if (self.abi) |a| a.get_cwd(buf.ptr, buf.len) else 0;
                return .completed;
            },
            .set_cwd => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                out_val.* = if (self.abi) |a| a.set_cwd(buf.ptr, buf.len) else 0;
                return .completed;
            },
            .get_platform_info => {
                if (args.len < 2) return .trap;
                const buf = self.guestSlice(args[0], args[1]) orelse return .trap;
                out_val.* = if (self.abi) |a| a.get_platform_info(buf.ptr, buf.len) else 0;
                return .completed;
            },
            .timer_set => {
                if (args.len < 2) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const ms: u32 = @truncate(args[1]);
                if (self.abi) |a| a.timer_set(ov, ms);
                return .completed;
            },
            .cancel => {
                if (args.len < 1) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.child_mgr.vio.cancel(ov)) return .completed;
                if (self.linear_mem) |slab| {
                    if (self.user_mounts.cancelOp(slab, @truncate(args[0]))) return .completed;
                }
                if (self.abi) |a| a.cancel(ov);
                return .completed;
            },
            .read => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const is_pos = (ov.flags & pal_abi.READ_FLAG_POSITIONAL) != 0;
                if (is_pos) {
                    _ = self.guestSlice(args[0], @sizeOf(pal_abi.Overlapped) + 8) orelse return .trap;
                }
                const buf = self.guestSlice(args[2], args[3]) orelse return .trap;
                if (virtual_io.isVirtualHandle(args[1])) {
                    if (self.arena) |ar| {
                        if (self.child_mgr.vio.read(ar, ov, args[1], buf)) return .completed;
                    }
                }
                if (self.linear_mem) |slab| {
                    var pos_off: u64 = 0;
                    if (is_pos) {
                        const pos_sl = slab.slice(args[0] + @sizeOf(pal_abi.Overlapped), 8) orelse return .trap;
                        pos_off = std.mem.readInt(u64, pos_sl[0..8], .little);
                    }
                    if (self.user_mounts.readBuiltinFile(ov, args[1], is_pos, pos_off, buf)) return .completed;
                }
                if (self.arena) |ar| {
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.findOpenHandle(args[1])) |oh| {
                            if (self.user_mounts.findByHandle(oh.mount_handle)) |m| {
                                var off = oh.offset;
                                if (is_pos) {
                                    const pos_sl = slab.slice(args[0] + @sizeOf(pal_abi.Overlapped), 8) orelse return .trap;
                                    off = std.mem.readInt(u64, pos_sl[0..8], .little);
                                }
                                self.user_mounts.sendRequestForHandle(ar, slab, m, pal_abi.MOUNT_OP_READ, oh.fid, oh.handle, is_pos, off, 0, @truncate(args[3]), &.{}, @truncate(args[0]), @truncate(args[2]), @truncate(args[3]));
                                return .completed;
                            }
                        }
                    }
                }
                if (self.abi) |a| a.read(ov, args[1], buf.ptr, buf.len);
                return .completed;
            },
            .write => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if ((ov.flags & pal_abi.WRITE_FLAG_POSITIONAL) != 0) {
                    _ = self.guestSlice(args[0], @sizeOf(pal_abi.Overlapped) + 8) orelse return .trap;
                }
                const buf = self.guestSlice(args[2], args[3]) orelse return .trap;
                if (virtual_io.isVirtualHandle(args[1])) {
                    if (self.arena) |ar| {
                        if (self.child_mgr.vio.write(ar, ov, args[1], buf)) return .completed;
                    }
                }
                if (self.abi) |a| a.write(ov, args[1], buf.ptr, buf.len);
                return .completed;
            },
            .seek => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.seek(ov, args[1], @bitCast(args[2]), @truncate(args[3]));
                return .completed;
            },
            .handle_truncate => {
                if (args.len < 3) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.handle_truncate(ov, args[1], @bitCast(args[2]));
                return .completed;
            },
            .handle_close => {
                if (args.len < 1) return .trap;
                if (virtual_io.isVirtualHandle(args[0])) {
                    if (self.arena) |ar| {
                        if (self.child_mgr.closeHandle(ar, args[0])) return .completed;
                    }
                }
                if (self.child_mgr.deferCloseIfChildFd(args[0])) return .completed;
                if (self.arena) |ar| {
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.closeHandle(ar, slab, args[0])) return .completed;
                    }
                }
                if (self.abi) |a| a.handle_close(args[0]);
                return .completed;
            },
            .path_open => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.arena) |ar| {
                    if (self.user_mounts.openBuiltinMohabbat(ar, ov, path)) return .completed;
                    if (self.user_mounts.isSyntheticAncestor(path)) {
                        self.user_mounts.openSyntheticAncestor(ar, ov, path);
                        return .completed;
                    }
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.findForPath(path)) |hit| {
                            self.user_mounts.sendRequest(ar, slab, hit.mount, pal_abi.MOUNT_OP_OPEN, 0, 0, @truncate(args[3]), 0, hit.rel, @truncate(args[0]), 0, 0);
                            return .completed;
                        }
                    }
                }
                if (self.abi) |a| a.path_open(ov, path.ptr, path.len, @truncate(args[3]));
                return .completed;
            },
            .dir_read => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const buf = self.guestSlice(args[2], args[3]) orelse return .trap;
                if (self.user_mounts.readSyntheticDir(ov, args[1], buf)) return .completed;
                if (self.arena) |ar| {
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.findOpenHandle(args[1])) |oh| {
                            if (self.user_mounts.findByHandle(oh.mount_handle)) |m| {
                                self.user_mounts.sendRequestForHandle(ar, slab, m, pal_abi.MOUNT_OP_READDIR, oh.fid, oh.handle, false, oh.offset, 0, @truncate(args[3]), &.{}, @truncate(args[0]), @truncate(args[2]), @truncate(args[3]));
                                return .completed;
                            }
                        }
                    }
                }
                if (self.abi) |a| a.dir_read(ov, args[1], buf.ptr, buf.len);
                return .completed;
            },
            .path_stat => {
                if (args.len < 6) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                const buf = self.guestSlice(args[4], args[5]) orelse return .trap;
                if (mount_user.UserMountTable.statBuiltinMohabbat(ov, path, buf)) return .completed;
                if (self.user_mounts.isSyntheticAncestor(path)) {
                    mount_user.UserMountTable.statSyntheticAncestor(ov, buf);
                    return .completed;
                }
                if (self.arena) |ar| {
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.findForPath(path)) |hit| {
                            self.user_mounts.sendRequest(ar, slab, hit.mount, pal_abi.MOUNT_OP_STAT, 0, 0, @truncate(args[3]), @truncate(args[5]), hit.rel, @truncate(args[0]), @truncate(args[4]), @truncate(args[5]));
                            return .completed;
                        }
                    }
                }
                if (self.abi) |a| a.path_stat(ov, path.ptr, path.len, @truncate(args[3]), buf.ptr, buf.len);
                return .completed;
            },
            .path_link => {
                if (args.len < 6) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const src = self.guestSlice(args[1], args[2]) orelse return .trap;
                const dst = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.abi) |a| a.path_link(ov, src.ptr, src.len, dst.ptr, dst.len, @truncate(args[5]));
                return .completed;
            },
            .path_symlink => {
                if (args.len < 6) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const src = self.guestSlice(args[1], args[2]) orelse return .trap;
                const dst = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.abi) |a| a.path_symlink(ov, src.ptr, src.len, dst.ptr, dst.len, @truncate(args[5]));
                return .completed;
            },
            .path_readlink => {
                if (args.len < 5) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                const buf = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.arena) |ar| {
                    if (self.linear_mem) |slab| {
                        if (self.user_mounts.findForPath(path)) |hit| {
                            self.user_mounts.sendRequest(ar, slab, hit.mount, pal_abi.MOUNT_OP_READLINK, 0, 0, 0, @truncate(args[4]), hit.rel, @truncate(args[0]), @truncate(args[3]), @truncate(args[4]));
                            return .completed;
                        }
                    }
                }
                if (self.abi) |a| a.path_readlink(ov, path.ptr, path.len, buf.ptr, buf.len);
                return .completed;
            },
            .path_chmod => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| a.path_chmod(ov, path.ptr, path.len, @truncate(args[3]));
                return .completed;
            },
            .path_set_times => {
                if (args.len < 8) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| a.path_set_times(ov, path.ptr, path.len, @bitCast(args[3]), @truncate(args[4]), @bitCast(args[5]), @truncate(args[6]), @truncate(args[7]));
                return .completed;
            },
            .path_remove => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| a.path_remove(ov, path.ptr, path.len, @truncate(args[3]));
                return .completed;
            },
            .path_mkdir => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| a.path_mkdir(ov, path.ptr, path.len, @truncate(args[3]));
                return .completed;
            },
            .path_rename => {
                if (args.len < 5) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const old_p = self.guestSlice(args[1], args[2]) orelse return .trap;
                const new_p = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.abi) |a| a.path_rename(ov, old_p.ptr, old_p.len, new_p.ptr, new_p.len);
                return .completed;
            },
            .net_open => {
                if (args.len < 5) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const host = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| a.net_open(ov, host.ptr, host.len, @truncate(args[3]), @truncate(args[4]));
                return .completed;
            },
            .net_accept => {
                if (args.len < 2) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.net_accept(ov, args[1]);
                return .completed;
            },
            .net_lookup => {
                if (args.len < 5) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const host = self.guestSlice(args[1], args[2]) orelse return .trap;
                const buf = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.abi) |a| a.net_lookup(ov, host.ptr, host.len, buf.ptr, buf.len);
                return .completed;
            },
            .net_cert_verify => {
                if (args.len < 5) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const host = self.guestSlice(args[1], args[2]) orelse return .trap;
                const der = self.guestSlice(args[3], args[4]) orelse return .trap;
                if (self.abi) |a| a.net_cert_verify(ov, host.ptr, host.len, der.ptr, der.len);
                return .completed;
            },
            .process_spawn => {
                if (args.len < 3) return .trap;
                const ov_bytes = self.guestSlice(args[0], @sizeOf(pal_abi.ProcessSpawnOverlapped)) orelse return .trap;
                if ((@intFromPtr(ov_bytes.ptr) & (@alignOf(pal_abi.Overlapped) - 1)) != 0) return .trap;
                const spawn_ov: *pal_abi.ProcessSpawnOverlapped = @ptrCast(@alignCast(ov_bytes.ptr));
                const cfg = self.guestSlice(args[1], args[2]) orelse return .trap;
                if (self.abi) |a| {
                    if (self.arena) |ar| {
                        self.child_mgr.submitSpawn(ar, self.child_abi orelse a, spawn_ov, cfg);
                    } else {
                        a.process_spawn(&spawn_ov.header, cfg.ptr, cfg.len);
                    }
                }
                return .completed;
            },
            .process_pipe => {
                if (args.len < 1) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.process_pipe(ov);
                return .completed;
            },
            .process_wait => {
                if (args.len < 2) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (virtual_io.isVirtualHandle(args[1])) {
                    if (self.child_mgr.submitWait(ov, args[1])) return .completed;
                }
                if (self.abi) |a| a.process_wait(ov, args[1]);
                return .completed;
            },
            .process_signal => {
                if (args.len < 2) return .trap;
                if (self.abi) |a| a.process_signal(args[0], @truncate(args[1]));
                return .completed;
            },
            .signal_wait => {
                if (args.len < 2) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.signal_wait(ov, @truncate(args[1]));
                return .completed;
            },
            .tty_set_mode => {
                if (args.len < 2) return .trap;
                if (virtual_io.isVirtualHandle(args[0])) return .completed;
                if (self.abi) |a| a.tty_set_mode(args[0], @truncate(args[1]));
                return .completed;
            },
            .tty_get_size => {
                if (args.len < 1) return .trap;
                if (virtual_io.isVirtualHandle(args[0])) {
                    out_val.* = (80 << 16) | 24;
                    return .completed;
                }
                out_val.* = if (self.abi) |a| a.tty_get_size(args[0]) else 0;
                return .completed;
            },
            .tty_set_size => {
                if (args.len < 3) return .trap;
                if (virtual_io.isVirtualHandle(args[0])) {
                    out_val.* = 0;
                    return .completed;
                }
                out_val.* = if (self.abi) |a| a.tty_set_size(args[0], @truncate(args[1]), @truncate(args[2])) else 0;
                return .completed;
            },
            .fd_isatty => {
                if (args.len < 1) return .trap;
                out_val.* = if (self.abi) |a| a.fd_isatty(@truncate(args[0])) else 0;
                return .completed;
            },
            .system_info_wait => {
                if (args.len < 1) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                if (self.abi) |a| a.system_info_wait(ov);
                return .completed;
            },
            .watch_read => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const buf = self.guestSlice(args[2], args[3]) orelse return .trap;
                if (self.abi) |a| a.watch_read(ov, args[1], buf.ptr, buf.len);
                return .completed;
            },
            .mount_open => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const path = self.guestSlice(args[1], args[2]) orelse return .trap;
                const ar = self.arena orelse {
                    mount_user.completeOv(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
                    return .completed;
                };
                self.user_mounts.mountOpen(ar, ov, path, @truncate(args[3]));
                return .completed;
            },
            .mount_read => {
                if (args.len < 4) return .trap;
                const ar = self.arena orelse return .completed;
                const slab = self.linear_mem orelse return .trap;
                self.user_mounts.mountRead(ar, slab, @truncate(args[0]), args[1], @truncate(args[2]), @truncate(args[3]));
                return .completed;
            },
            .mount_reply => {
                if (args.len < 4) return .trap;
                const ov = self.guestOverlapped(args[0]) orelse return .trap;
                const buf = self.guestSlice(args[2], args[3]) orelse return .trap;
                const ar = self.arena orelse {
                    mount_user.completeOv(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
                    return .completed;
                };
                const slab = self.linear_mem orelse return .trap;
                self.user_mounts.mountReply(ar, slab, ov, args[1], buf);
                return .completed;
            },
        }
    }
};

test "WasmEnvAdapter resolves all 46 Rusticated env imports and rejects unknown ones" {
    try std.testing.expectEqual(@as(usize, 46), EnvImportId.count);
    try std.testing.expectEqual(EnvImportId.host_panic, resolveImportName("host_panic").?);
    try std.testing.expectEqual(EnvImportId.read, resolveImportName("read").?);
    try std.testing.expectEqual(EnvImportId.net_cert_verify, resolveImportName("net_cert_verify").?);
    try std.testing.expectEqual(EnvImportId.mount_reply, resolveImportName("mount_reply").?);
    try std.testing.expect(resolveImportName("fd_write") == null); // WASI rejected!
}
