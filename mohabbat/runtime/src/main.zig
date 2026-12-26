const builtin = @import("builtin");
const std = @import("std");
const zwasm = @import("zwasm");
const pal_abi = @import("pal_abi");
const pal_bridge = @import("pal_bridge.zig");
const virtual_io = @import("virtual_io.zig");
const wasm_env = @import("wasm_env.zig");
const kwemu_spawn = @import("kwemu_spawn.zig");
const mount_args = @import("mount_args.zig");
const mount_fs = @import("mount_fs.zig");
const mount_loader = @import("mount_loader.zig");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 16384,
};

const EntryKind = wasm_env.EntryKind;

const EntrySelection = struct {
    has_run: bool = false,
    has_init: bool = false,
    has_start: bool = false,

    fn observe(self: *EntrySelection, name: []const u8, is_func: bool) void {
        if (!is_func) return;
        if (std.mem.eql(u8, name, "run")) self.has_run = true;
        if (std.mem.eql(u8, name, "_initialize")) self.has_init = true;
        if (std.mem.eql(u8, name, "_start")) self.has_start = true;
    }

    fn result(self: EntrySelection) EntryKind {
        if (self.has_run) return .run;
        if (self.has_init) return .initialize;
        if (self.has_start) return .start;
        return .none;
    }
};

const PendingWrapped = struct {
    wop: *virtual_io.WrappedHostOp,
    ctx: *wasm_env.GuestContext,
};

const LazyState = enum {
    unloaded,
    loading,
    loaded,
    failed,
};

const LazyToolchain = struct {
    kind: mount_args.SourceKind,
    spec: mount_args.MountSpec,
    shallow_mount: ?*mount_fs.MountEntry = null,
    state: LazyState = .unloaded,
};

const LazyLoadJob = struct {
    alloc: std.mem.Allocator,
    specs: []mount_args.MountSpec,
    tc_indices: []u16,
    bootstrap: *mount_loader.MountBootstrap,

    fn deinit(self: *LazyLoadJob) void {
        self.bootstrap.deinit();
        self.alloc.free(self.specs);
        self.alloc.free(self.tc_indices);
        self.alloc.destroy(self);
    }
};

const RuntimeGlobals = struct {
    initialized: bool = false,
    arena: pal_bridge.PalArenaState = .{},
    engine: zwasm.Engine = undefined,
    module: zwasm.Module = undefined,
    has_kwemu_module: bool = false,
    kwemu_module: zwasm.Module = undefined,
    kwemu_bytes: ?[*]const u8 = null,
    kwemu_bytes_len: usize = 0,
    has_node_module: bool = false,
    node_module: zwasm.Module = undefined,
    node_bytes: ?[*]const u8 = null,
    node_bytes_len: usize = 0,
    root_ctx: ?*wasm_env.GuestContext = null,
    contexts: std.ArrayListUnmanaged(*wasm_env.GuestContext) = undefined,
    wrapped_ops: std.ArrayListUnmanaged(PendingWrapped) = undefined,
    remap_ops: std.ArrayListUnmanaged(*wasm_env.PathRemapOp) = undefined,
    spawn_probes: std.ArrayListUnmanaged(*kwemu_spawn.SpawnProbe) = undefined,
    lazy_opens: std.ArrayListUnmanaged(*wasm_env.PendingLazyOpen) = undefined,
    lazy_toolchains: std.ArrayListUnmanaged(LazyToolchain) = undefined,
    lazy_jobs: std.ArrayListUnmanaged(*LazyLoadJob) = undefined,
    mounts: mount_fs.MountTable = undefined,
    mount_args_parsed: mount_args.ParsedMountArgs = undefined,
    env_specs: std.ArrayListUnmanaged(mount_args.MountSpec) = undefined,
    has_explicit_mounts: bool = false,
    mount_bootstrap: ?*mount_loader.MountBootstrap = null,
    root_started: bool = false,
    path_sep: u8 = 0,
    path_list_sep: u8 = 0,

    inline fn alloc(self: *RuntimeGlobals) std.mem.Allocator {
        return pal_bridge.makePalAllocator(&self.arena);
    }
};

var g_runtime: RuntimeGlobals = .{};

inline fn globals() *RuntimeGlobals {
    return &g_runtime;
}

fn panicMsg(msg: []const u8) noreturn {
    pal_bridge.abi().host_panic(msg.ptr, msg.len);
}

fn validateImports(module: *zwasm.Module, alloc: std.mem.Allocator) void {
    var imports = module.imports(alloc) catch panicMsg("zwasm: module.imports failed");
    defer imports.deinit();
    for (imports.items) |imp| {
        if (!std.mem.eql(u8, imp.module, "env")) {
            panicMsg("zwasm: non-env import rejected (WASI/foreign modules prohibited)");
        }
    }
}

fn findEntryKind(module: *zwasm.Module, alloc: std.mem.Allocator) EntryKind {
    var exports = module.exports(alloc) catch panicMsg("zwasm: module.exports failed");
    defer exports.deinit();
    var selection: EntrySelection = .{};
    for (exports.items) |exp| {
        selection.observe(exp.name, exp.kind == .func);
    }
    return selection.result();
}

fn invokeEntry(ctx: *wasm_env.GuestContext) void {
    if (ctx.exited) return;
    const name: []const u8 = switch (ctx.entry_kind) {
        .run => "run",
        .initialize => "_initialize",
        .start => "_start",
        .none => {
            if (!ctx.is_root) {
                ctx.exit_code = 0;
                ctx.exited = true;
            }
            return;
        },
    };
    if (ctx.entry_kind != .run and ctx.started) return;
    ctx.started = true;

    var results0: [0]zwasm.Value = .{};
    ctx.instance.invoke(name, &.{}, &results0) catch |err| {
        if (err == error.ResultArityMismatch) {
            var results1: [1]zwasm.Value = undefined;
            ctx.instance.invoke(name, &.{}, &results1) catch |err2| {
                handleInvokeTrap(ctx, err2);
                return;
            };
            if (results1[0] == .i32 and results1[0].i32 >= 0) {
                if (ctx.is_root) {
                    _ = pal_bridge.abi().process_exit(results1[0].i32, null);
                    while (true) {}
                } else {
                    ctx.exit_code = results1[0].i32;
                    ctx.exited = true;
                }
            }
            return;
        }
        handleInvokeTrap(ctx, err);
        return;
    };

    if (!ctx.is_root and ctx.entry_kind != .run) {
        ctx.exit_code = 0;
        ctx.exited = true;
    }
}

fn handleInvokeTrap(ctx: *wasm_env.GuestContext, err: anyerror) void {
    if (!ctx.is_root) {
        if (ctx.forced_exit_code) |code| {
            ctx.exit_code = code;
        } else if (err == error.Interrupted) {
            ctx.exit_code = 130;
        } else {
            ctx.exit_code = 1;
        }
        ctx.exited = true;
        return;
    }
    var msg: [96]u8 = undefined;
    const detail = std.fmt.bufPrint(&msg, "zwasm: guest entry trapped: {s}", .{@errorName(err)}) catch
        panicMsg("zwasm: guest entry trapped");
    panicMsg(detail);
}

fn closeHostHandle(token: u64) void {
    pal_bridge.abi().handle_close(token);
}

fn signalChildCtx(ptr: *anyopaque, signum: u32) void {
    const ctx: *wasm_env.GuestContext = @ptrCast(@alignCast(ptr));
    if (ctx.exited) return;
    switch (signum) {
        2, 9, 15 => {
            ctx.instance.interrupt();
            ctx.needs_step = true;
        },
        else => {},
    }
}

fn submitWrappedFn(ptr: *anyopaque, wop: *virtual_io.WrappedHostOp) void {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    const ctx: *wasm_env.GuestContext = @ptrCast(@alignCast(wop.owner.ptr));
    g.wrapped_ops.append(g.alloc(), .{ .wop = wop, .ctx = ctx }) catch {
        wop.abandoned = true;
    };
}

fn submitRemapFn(ptr: *anyopaque, remap: *wasm_env.PathRemapOp) void {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    g.remap_ops.append(g.alloc(), remap) catch {
        remap.abandoned = true;
    };
}

fn submitLazyOpenFn(ptr: *anyopaque, lop: *wasm_env.PendingLazyOpen) void {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    g.lazy_opens.append(g.alloc(), lop) catch {
        lop.abandoned = true;
    };
}

fn findLazyToolchainByKind(g: *const RuntimeGlobals, kind: mount_args.SourceKind) ?u16 {
    for (g.lazy_toolchains.items, 0..) |tc, idx| {
        if (tc.kind == kind) return @intCast(idx);
    }
    return null;
}

fn isLazyTcReadyFn(ptr: *anyopaque, tc_idx: u16) bool {
    const g: *const RuntimeGlobals = @ptrCast(@alignCast(ptr));
    if (tc_idx >= g.lazy_toolchains.items.len) return true;
    const tc = g.lazy_toolchains.items[tc_idx];
    if (tc.state != .loaded and tc.state != .failed) return false;
    if (tc.kind == .toolchain_rust or tc.kind == .toolchain_python) {
        if (findLazyToolchainByKind(g, .toolchain_c)) |c_idx| {
            const c_tc = g.lazy_toolchains.items[c_idx];
            if (c_tc.state != .loaded and c_tc.state != .failed) return false;
        }
    }
    return true;
}

fn completeLazyToolchains(g: *RuntimeGlobals, tc_indices: []const u16, ok: bool) void {
    const alloc = g.alloc();
    for (tc_indices) |tc_i| {
        if (tc_i >= g.lazy_toolchains.items.len) continue;
        const tc = &g.lazy_toolchains.items[tc_i];
        if (ok) {
            tc.state = .loaded;
            if (tc.shallow_mount) |sm| {
                g.mounts.removeMount(alloc, sm);
                tc.shallow_mount = null;
            }
        } else {
            tc.state = .failed;
            if (tc.shallow_mount) |sm| {
                sm.lazy_failed = true;
                sm.lazy_loaded = true;
            }
        }
    }
}

fn requestLazyLoadFn(ptr: *anyopaque, tc_idx: u16) bool {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    if (isLazyTcReadyFn(ptr, tc_idx)) return true;
    if (tc_idx >= g.lazy_toolchains.items.len) return true;
    const alloc = g.alloc();

    var specs_list: std.ArrayListUnmanaged(mount_args.MountSpec) = .empty;
    var idx_list: std.ArrayListUnmanaged(u16) = .empty;
    errdefer {
        specs_list.deinit(alloc);
        idx_list.deinit(alloc);
    }

    const target_tc = &g.lazy_toolchains.items[tc_idx];
    if (target_tc.kind == .toolchain_rust or target_tc.kind == .toolchain_python) {
        if (findLazyToolchainByKind(g, .toolchain_c)) |c_idx| {
            const c_tc = &g.lazy_toolchains.items[c_idx];
            if (c_tc.state == .unloaded) {
                c_tc.state = .loading;
                specs_list.append(alloc, c_tc.spec) catch return false;
                idx_list.append(alloc, c_idx) catch return false;
            }
        }
    }
    if (target_tc.state == .unloaded) {
        target_tc.state = .loading;
        specs_list.append(alloc, target_tc.spec) catch return false;
        idx_list.append(alloc, tc_idx) catch return false;
    }

    if (specs_list.items.len == 0) {
        specs_list.deinit(alloc);
        idx_list.deinit(alloc);
        return false; // Already loading in an existing job.
    }

    const specs_slice = specs_list.toOwnedSlice(alloc) catch return false;
    const idx_slice = idx_list.toOwnedSlice(alloc) catch {
        alloc.free(specs_slice);
        return false;
    };
    var pinfo: pal_abi.AbiPlatformInfo = .{};
    _ = pal_bridge.abi().get_platform_info(@ptrCast(&pinfo), @sizeOf(pal_abi.AbiPlatformInfo));
    const mb = mount_loader.MountBootstrap.create(alloc, &g.mounts, specs_slice, &pinfo) catch {
        completeLazyToolchains(g, idx_slice, false);
        alloc.free(specs_slice);
        alloc.free(idx_slice);
        return true;
    };
    if (mb.poll()) {
        const ok = mb.err_msg.len == 0;
        completeLazyToolchains(g, idx_slice, ok);
        mb.deinit();
        alloc.free(specs_slice);
        alloc.free(idx_slice);
        return isLazyTcReadyFn(ptr, tc_idx);
    }

    const job = alloc.create(LazyLoadJob) catch {
        mb.deinit();
        alloc.free(specs_slice);
        alloc.free(idx_slice);
        return true;
    };
    job.* = .{
        .alloc = alloc,
        .specs = specs_slice,
        .tc_indices = idx_slice,
        .bootstrap = mb,
    };
    g.lazy_jobs.append(alloc, job) catch {
        job.deinit();
        return true;
    };
    return false;
}

fn cancelRuntimeOpFn(ptr: *anyopaque, owner_ptr: *anyopaque, ov_off: i32) bool {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    for (g.wrapped_ops.items) |item| {
        if (item.wop.owner.ptr == owner_ptr and item.wop.guest_ov_off == ov_off and !item.wop.abandoned) {
            item.wop.abandoned = true;
            pal_bridge.abi().cancel(item.wop.headerPtr());
            if (item.wop.owner.overlappedAt(ov_off, pal_abi.Overlapped)) |ov| {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                item.wop.owner.wake();
            }
            return true;
        }
    }
    for (g.remap_ops.items) |remap| {
        if (remap.owner.ptr == owner_ptr and remap.guest_ov_off == ov_off and !remap.abandoned) {
            remap.abandoned = true;
            pal_bridge.abi().cancel(&remap.host_ov);
            if (remap.owner.overlappedAt(ov_off, pal_abi.Overlapped)) |ov| {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                remap.owner.wake();
            }
            return true;
        }
    }
    for (g.lazy_opens.items) |lop| {
        if (lop.owner.ptr == owner_ptr and lop.guest_ov_off == ov_off and !lop.abandoned) {
            lop.abandoned = true;
            if (lop.owner.overlappedAt(ov_off, pal_abi.Overlapped)) |ov| {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                lop.owner.wake();
            }
            return true;
        }
    }
    for (g.spawn_probes.items) |probe| {
        if (probe.owner.ptr == owner_ptr and probe.guest_ov_off == ov_off and !probe.abandoned) {
            probe.abandoned = true;
            pal_bridge.abi().cancel(&probe.ov);
            if (probe.owner.overlappedAt(ov_off, pal_abi.Overlapped)) |ov| {
                virtual_io.completeGuestOverlapped(ov, pal_abi.ERROR_CANCELED, 0, 0);
                probe.owner.wake();
            }
            return true;
        }
    }
    return false;
}

fn hasKwemuModuleFn(ptr: *anyopaque) bool {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    return g.has_kwemu_module or (g.kwemu_bytes != null and g.kwemu_bytes_len > 0);
}

fn ensureKwemuCompiled(g: *RuntimeGlobals) bool {
    if (g.has_kwemu_module) return true;
    const kw_ptr = g.kwemu_bytes orelse return false;
    if (g.kwemu_bytes_len == 0) return false;
    const bytes = kw_ptr[0..g.kwemu_bytes_len];
    const alloc = g.alloc();
    var mod = g.engine.compile(bytes) catch return false;
    errdefer mod.deinit();
    var imports = mod.imports(alloc) catch return false;
    defer imports.deinit();
    for (imports.items) |imp| {
        if (!std.mem.eql(u8, imp.module, "env")) return false;
    }
    g.kwemu_module = mod;
    g.has_kwemu_module = true;
    return true;
}

fn ensureNodeCompiled(g: *RuntimeGlobals) bool {
    if (g.has_node_module) return true;
    const node_ptr = g.node_bytes orelse return false;
    if (g.node_bytes_len == 0) return false;
    const bytes = node_ptr[0..g.node_bytes_len];
    const alloc = g.alloc();
    var mod = g.engine.compile(bytes) catch return false;
    errdefer mod.deinit();
    var imports = mod.imports(alloc) catch return false;
    defer imports.deinit();
    for (imports.items) |imp| {
        if (!std.mem.eql(u8, imp.module, "env")) return false;
    }
    g.node_module = mod;
    g.has_node_module = true;
    return true;
}

fn mountBuiltinNode(g: *RuntimeGlobals, alloc: std.mem.Allocator) void {
    const node_ptr = g.node_bytes orelse return;
    if (g.node_bytes_len == 0) return;
    const bytes = node_ptr[0..g.node_bytes_len];
    const m = g.mounts.addMount(alloc, "/") catch return;
    const paths = [_][]const u8{
        ".mohabbat/bin/node",
        "usr/bin/node",
        "bin/node",
        ".mohabbat/bin/npm",
        "usr/bin/npm",
        "bin/npm",
        ".mohabbat/bin/npx",
        "usr/bin/npx",
        "bin/npx",
    };
    for (paths) |p| {
        mount_fs.MountTable.insertStaticFile(alloc, m, p, bytes, 0o755, 0) catch {};
    }
}

fn packNulList(alloc: std.mem.Allocator, items: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (items) |item| total += item.len + 1;
    const buf = try alloc.alloc(u8, total);
    var off: usize = 0;
    for (items) |item| {
        @memcpy(buf[off..][0..item.len], item);
        buf[off + item.len] = 0;
        off += item.len + 1;
    }
    return buf;
}

fn spawnKwemuFn(
    ptr: *anyopaque,
    parent_ctx_ptr: *anyopaque,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    resolved_prog: []const u8,
    resolved_args: []const []const u8,
    env_vars: []const []const u8,
    cwd: []const u8,
    stdio_specs: []const kwemu_spawn.StdioSpec,
    sysroot: []const u8,
) bool {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    if (!ensureKwemuCompiled(g)) return false;
    return spawnChildModule(
        g,
        &g.kwemu_module,
        null,
        parent_ctx_ptr,
        owner,
        guest_ov_off,
        resolved_prog,
        resolved_args,
        env_vars,
        cwd,
        stdio_specs,
        sysroot,
    );
}

fn spawnWasmFn(
    ptr: *anyopaque,
    parent_ctx_ptr: *anyopaque,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    wasm_bytes: []const u8,
    resolved_prog: []const u8,
    resolved_args: []const []const u8,
    env_vars: []const []const u8,
    cwd: []const u8,
    stdio_specs: []const kwemu_spawn.StdioSpec,
    sysroot: []const u8,
) bool {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    if (g.node_bytes) |np| {
        if (wasm_bytes.ptr == np and wasm_bytes.len == g.node_bytes_len) {
            if (!ensureNodeCompiled(g)) return false;
            return spawnChildModule(
                g,
                &g.node_module,
                null,
                parent_ctx_ptr,
                owner,
                guest_ov_off,
                resolved_prog,
                resolved_args,
                env_vars,
                cwd,
                stdio_specs,
                sysroot,
            );
        }
    }
    const alloc = g.alloc();
    var mod = g.engine.compile(wasm_bytes) catch return false;
    var imports = mod.imports(alloc) catch {
        mod.deinit();
        return false;
    };
    defer imports.deinit();
    for (imports.items) |imp| {
        if (!std.mem.eql(u8, imp.module, "env")) {
            mod.deinit();
            return false;
        }
    }
    return spawnChildModule(
        g,
        null,
        mod,
        parent_ctx_ptr,
        owner,
        guest_ov_off,
        resolved_prog,
        resolved_args,
        env_vars,
        cwd,
        stdio_specs,
        sysroot,
    );
}

fn spawnChildModule(
    g: *RuntimeGlobals,
    shared_mod: ?*zwasm.Module,
    owned_mod: ?zwasm.Module,
    parent_ctx_ptr: *anyopaque,
    owner: virtual_io.GuestOwner,
    guest_ov_off: i32,
    resolved_prog: []const u8,
    resolved_args: []const []const u8,
    env_vars: []const []const u8,
    cwd: []const u8,
    stdio_specs: []const kwemu_spawn.StdioSpec,
    sysroot: []const u8,
) bool {
    var owned_mod_local = owned_mod;
    errdefer if (owned_mod_local) |*m| m.deinit();
    const parent_ctx: *wasm_env.GuestContext = @ptrCast(@alignCast(parent_ctx_ptr));
    const alloc = g.alloc();

    const child_ctx = alloc.create(wasm_env.GuestContext) catch return false;
    var child_owns_ctx = true;
    errdefer if (child_owns_ctx) alloc.destroy(child_ctx);

    child_ctx.* = .{
        .alloc = alloc,
        .is_root = false,
        .path_sep = g.path_sep,
    };
    child_ctx.handles = virtual_io.HandleTable.initEmptyStdio(alloc) catch return false;
    var cleanup_child_handles = true;
    errdefer if (cleanup_child_handles) child_ctx.handles.deinit(alloc, child_ctx, closeHostHandle);

    // Build args: [resolved_prog, resolved_args...]
    var arg_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer arg_list.deinit(alloc);
    arg_list.append(alloc, resolved_prog) catch return false;
    for (resolved_args) |a| arg_list.append(alloc, a) catch return false;
    child_ctx.args_packed = packNulList(alloc, arg_list.items) catch return false;
    child_ctx.args_count = @intCast(arg_list.items.len);
    errdefer {
        alloc.free(child_ctx.args_packed);
        child_ctx.args_packed = &.{};
    }

    // Build env (plus TERM if PTY specified one)
    var pty_spec_opt: ?kwemu_spawn.StdioSpec = null;
    for (stdio_specs) |s| {
        if (s.kind == .pty) {
            pty_spec_opt = s;
            break;
        }
    }
    var env_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer env_list.deinit(alloc);
    for (env_vars) |kv| env_list.append(alloc, kv) catch return false;
    var term_kv: []u8 = &.{};
    defer if (term_kv.len > 0) alloc.free(term_kv);
    if (pty_spec_opt) |ps| {
        if (ps.pty_term.len > 0) {
            term_kv = std.fmt.allocPrint(alloc, "TERM={s}", .{ps.pty_term}) catch return false;
            env_list.append(alloc, term_kv) catch return false;
        }
    }
    child_ctx.env_packed = packNulList(alloc, env_list.items) catch return false;
    child_ctx.env_count = @intCast(env_list.items.len);
    child_ctx.has_env_override = true;
    errdefer {
        alloc.free(child_ctx.env_packed);
        child_ctx.env_packed = &.{};
    }

    if (cwd.len > 0) {
        child_ctx.cwd_buf = alloc.dupe(u8, cwd) catch return false;
    }
    errdefer if (child_ctx.cwd_buf.len > 0) {
        alloc.free(child_ctx.cwd_buf);
        child_ctx.cwd_buf = &.{};
    };
    if (sysroot.len > 0) {
        child_ctx.sysroot = alloc.dupe(u8, sysroot) catch return false;
    }
    errdefer if (child_ctx.sysroot.len > 0) {
        alloc.free(child_ctx.sysroot);
        child_ctx.sysroot = &.{};
    };

    // Wire stdio / PTY handles.
    var g_pty: u64 = 0;
    var g_in: u64 = 0;
    var g_out: u64 = 0;
    var g_err: u64 = 0;
    var pty_ptr: ?*virtual_io.VirtualPty = null;
    errdefer {
        if (g_pty != 0) parent_ctx.handles.close(g_pty, parent_ctx, closeHostHandle);
        if (g_in != 0) parent_ctx.handles.close(g_in, parent_ctx, closeHostHandle);
        if (g_out != 0) parent_ctx.handles.close(g_out, parent_ctx, closeHostHandle);
        if (g_err != 0) parent_ctx.handles.close(g_err, parent_ctx, closeHostHandle);
    }

    if (pty_spec_opt) |ps| {
        const pty = virtual_io.VirtualPty.create(alloc, ps.pty_cols, ps.pty_rows) catch return false;
        pty_ptr = pty;
        g_pty = parent_ctx.handles.allocEntry(alloc, .{ .pty = pty }) catch {
            pty.releaseRef();
            return false;
        };
        g_out = g_pty;
        pty.addRef();
        pty.parent_to_child.addReadRef();
        child_ctx.handles.setFixed(0, .{ .pty_child_read = pty }, child_ctx, closeHostHandle);

        pty.addRef();
        pty.child_to_parent.addWriteRef();
        child_ctx.handles.setFixed(1, .{ .pty_child_write = pty }, child_ctx, closeHostHandle);

        pty.addRef();
        pty.child_to_parent.addWriteRef();
        child_ctx.handles.setFixed(2, .{ .pty_child_write = pty }, child_ctx, closeHostHandle);
    } else {
        for (0..3) |i| {
            const spec: kwemu_spawn.StdioSpec = if (i < stdio_specs.len) stdio_specs[i] else .{ .kind = .inherit };
            switch (spec.kind) {
                .inherit => {
                    if (parent_ctx.handles.get(i)) |pe| {
                        child_ctx.handles.setFixed(i, virtual_io.HandleTable.cloneForChild(pe), child_ctx, closeHostHandle);
                    }
                },
                .null_stream => {},
                .fd => {
                    if (parent_ctx.handles.get(spec.fd_handle)) |pe| {
                        child_ctx.handles.setFixed(i, virtual_io.HandleTable.cloneForChild(pe), child_ctx, closeHostHandle);
                    }
                },
                .pipe => {
                    const pipe = virtual_io.VirtualPipe.create(alloc) catch return false;
                    pipe.addReadRef();
                    pipe.addWriteRef();
                    if (i == 0) {
                        const pw = parent_ctx.handles.allocEntry(alloc, .{ .pipe_write = pipe }) catch {
                            pipe.releaseReadRef();
                            pipe.releaseWriteRef();
                            return false;
                        };
                        g_in = pw;
                        child_ctx.handles.setFixed(0, .{ .pipe_read = pipe }, child_ctx, closeHostHandle);
                    } else {
                        const pr = parent_ctx.handles.allocEntry(alloc, .{ .pipe_read = pipe }) catch {
                            pipe.releaseReadRef();
                            pipe.releaseWriteRef();
                            return false;
                        };
                        if (i == 1) g_out = pr else g_err = pr;
                        child_ctx.handles.setFixed(i, .{ .pipe_write = pipe }, child_ctx, closeHostHandle);
                    }
                },
                .pty => unreachable,
            }
        }
    }

    // Instantiate child WASM module.
    if (owned_mod_local) |m| {
        child_ctx.owned_module = m;
        owned_mod_local = null;
    }
    errdefer if (child_ctx.owned_module) |*m| {
        m.deinit();
        child_ctx.owned_module = null;
    };
    const mod_ptr: *zwasm.Module = if (child_ctx.owned_module != null)
        &child_ctx.owned_module.?
    else
        (shared_mod orelse return false);
    child_ctx.entry_kind = findEntryKind(mod_ptr, alloc);
    child_ctx.linker = zwasm.Linker.init(&g.engine);
    var linker_init = true;
    errdefer if (linker_init) child_ctx.linker.deinit();

    wasm_env.registerForContext(&child_ctx.linker, child_ctx) catch return false;
    child_ctx.instance = child_ctx.linker.instantiate(mod_ptr, .{ .fuel = .unmetered, .max_memory_pages = .unmetered, .engine = .jit }) catch return false;
    var inst_init = true;
    errdefer if (inst_init) child_ctx.instance.deinit();

    child_ctx.kw_jit.bind(alloc, &child_ctx.instance);
    errdefer child_ctx.kw_jit.deinit();

    const cp = virtual_io.ChildProc.create(alloc, child_ctx, signalChildCtx, pty_ptr) catch return false;
    const g_child = parent_ctx.handles.allocEntry(alloc, .{ .child_proc = cp }) catch {
        cp.releaseRef();
        return false;
    };
    cp.addRef();
    child_ctx.child_proc = cp;

    g.contexts.append(alloc, child_ctx) catch {
        parent_ctx.handles.close(g_child, parent_ctx, closeHostHandle);
        child_ctx.child_proc = null;
        cp.releaseRef();
        return false;
    };

    // Ownership transferred to g.contexts.
    child_owns_ctx = false;
    cleanup_child_handles = false;
    linker_init = false;
    inst_init = false;

    if (owner.overlappedAt(guest_ov_off, pal_abi.ProcessSpawnOverlapped)) |gov| {
        gov.child_handle = g_child;
        gov.pty_handle = g_pty;
        gov.in_handle = g_in;
        gov.out_handle = g_out;
        gov.err_handle = g_err;
        virtual_io.completeGuestOverlapped(&gov.header, 0, 0, g_child);
        owner.wake();
    }
    return true;
}

fn forwardHostSpawnFn(
    _: *anyopaque,
    parent_ctx_ptr: *anyopaque,
    _: virtual_io.GuestOwner,
    guest_ov_off: i32,
    cfg: []const u8,
) void {
    const parent_ctx: *wasm_env.GuestContext = @ptrCast(@alignCast(parent_ctx_ptr));
    wasm_env.forwardHostSpawn(parent_ctx, guest_ov_off, cfg);
}

fn startSpawnFn(ptr: *anyopaque, parent_ctx: *wasm_env.GuestContext, guest_ov_off: i32, cfg: []const u8) void {
    const g: *RuntimeGlobals = @ptrCast(@alignCast(ptr));
    const alloc = g.alloc();

    // Fetch parent's effective env & cwd for PATH / relative path resolution.
    var parent_env_buf: []u8 = &.{};
    defer if (parent_env_buf.len > 0) alloc.free(parent_env_buf);
    var parent_env_slice: []const u8 = "";
    if (parent_ctx.has_env_override) {
        parent_env_slice = parent_ctx.env_packed;
    } else {
        var dummy: [1]u8 = undefined;
        const r = pal_bridge.abi().get_env(&dummy, 0);
        const needed: usize = @intCast(r & 0xffff_ffff);
        if (needed > 0) {
            if (alloc.alloc(u8, needed)) |eb| {
                parent_env_buf = eb;
                _ = pal_bridge.abi().get_env(eb.ptr, eb.len);
                parent_env_slice = eb;
            } else |_| {}
        }
    }

    var parent_cwd_buf: []u8 = &.{};
    defer if (parent_cwd_buf.len > 0) alloc.free(parent_cwd_buf);
    var parent_cwd_slice: []const u8 = parent_ctx.cwd_buf;
    if (parent_cwd_slice.len == 0) {
        var dummy: [1]u8 = undefined;
        const needed: usize = @intCast(pal_bridge.abi().get_cwd(&dummy, 0));
        if (needed > 0) {
            if (alloc.alloc(u8, needed)) |cb| {
                parent_cwd_buf = cb;
                const got: usize = @intCast(pal_bridge.abi().get_cwd(cb.ptr, cb.len));
                parent_cwd_slice = cb[0..@min(got, cb.len)];
            } else |_| {}
        }
    }

    const hooks: kwemu_spawn.SpawnHooks = .{
        .ptr = g,
        .mounts = &g.mounts,
        .has_kwemu_module_fn = hasKwemuModuleFn,
        .request_lazy_load_fn = requestLazyLoadFn,
        .is_lazy_tc_ready_fn = isLazyTcReadyFn,
        .spawn_kwemu_fn = spawnKwemuFn,
        .spawn_wasm_fn = spawnWasmFn,
        .forward_host_spawn_fn = forwardHostSpawnFn,
    };

    const probe = kwemu_spawn.SpawnProbe.create(
        alloc,
        hooks,
        parent_ctx,
        parent_ctx.owner(),
        guest_ov_off,
        cfg,
        parent_env_slice,
        parent_cwd_slice,
        parent_ctx.sysroot,
    ) catch {
        wasm_env.forwardHostSpawn(parent_ctx, guest_ov_off, cfg);
        return;
    };
    if (probe.poll()) {
        probe.deinit();
        return;
    }
    g.spawn_probes.append(alloc, probe) catch {
        probe.abandoned = true;
        probe.deinit();
        wasm_env.forwardHostSpawn(parent_ctx, guest_ov_off, cfg);
    };
}

fn abandonOpsForOwner(g: *RuntimeGlobals, owner_ptr: *anyopaque) void {
    for (g.wrapped_ops.items) |item| {
        if (item.wop.owner.ptr == owner_ptr and !item.wop.abandoned) {
            item.wop.abandoned = true;
            pal_bridge.abi().cancel(item.wop.headerPtr());
        }
    }
    for (g.remap_ops.items) |remap| {
        if (remap.owner.ptr == owner_ptr and !remap.abandoned) {
            remap.abandoned = true;
            pal_bridge.abi().cancel(&remap.host_ov);
        }
    }
    for (g.spawn_probes.items) |probe| {
        if (probe.owner.ptr == owner_ptr and !probe.abandoned) {
            probe.abandoned = true;
            pal_bridge.abi().cancel(&probe.ov);
        }
    }
    for (g.lazy_opens.items) |lop| {
        if (lop.owner.ptr == owner_ptr and !lop.abandoned) {
            lop.abandoned = true;
        }
    }
}

const runtime_code_end_ptr = @extern([*]const u8, .{ .name = "runtime_code_end", .visibility = .hidden });

fn applyRwPrefixRelocs() void {
    const base_addr = @intFromPtr(pal_bridge.sliceOrigin());
    const end_ptr: [*]const u8 = @ptrCast(runtime_code_end_ptr);
    const magic = std.mem.readInt(u32, end_ptr[0..4], .little);
    if (magic != 0x52454C4F) return;
    const rwinit_len = std.mem.readInt(u32, end_ptr[4..8], .little);
    const reloc_count = std.mem.readInt(u32, end_ptr[8..12], .little);
    const rw_dst: [*]u8 = @ptrFromInt(base_addr - 0x18000);
    if (rwinit_len > 0) {
        @memcpy(rw_dst[0..rwinit_len], end_ptr[12..][0..rwinit_len]);
    }
    const relocs_ptr = end_ptr + 12 + rwinit_len;
    for (0..reloc_count) |i| {
        const off = std.mem.readInt(i32, relocs_ptr[i * 4 ..][0..4], .little);
        const slot_addr: usize = @intCast(@as(isize, @intCast(base_addr)) + off);
        const slot: *usize = @ptrFromInt(slot_addr);
        slot.* +%= base_addr;
    }
}

const RuntimeHeader = extern struct {
    initialized: u8 = 0,
    guard_fault_ready: u8 = 0,
    _pad: [2]u8 = @splat(0),
    phase: u32 = 0, // 0=init, 1=compile, 2=instantiate, 3=first_tick, 4=interactive
    mem_base: ?[*]u8 = null,
    jit_code_base: u64 = 0,
    jit_code_len: u64 = 0,
    func_entities_ptr: u64 = 0,
    func_entities_count: u64 = 0,
    func_entity_stride: u32 = 0,
    func_idx_off: u32 = 0,
    funcptr_off: u32 = 0,
    _pad2: u32 = 0,
    classify_fault_fn: u64 = 0,
};

fn classifyGuardFault(fault_addr: usize, pc: usize) callconv(pal_abi.pal_cc) usize {
    return zwasm.classifyGuardFault(fault_addr, pc) orelse 0;
}

inline fn runtimeHeader() *RuntimeHeader {
    return @ptrCast(@alignCast(pal_bridge.sliceOrigin() - 0x0400));
}

fn publishRuntimeHeader(g: *RuntimeGlobals) void {
    const hdr = runtimeHeader();
    hdr.initialized = 1;
    const root = g.root_ctx orelse {
        hdr.mem_base = null;
        return;
    };
    if (root.instance.memory()) |m| {
        hdr.mem_base = m.slice().ptr;
    } else {
        hdr.mem_base = null;
    }
    if (root.instance.jitCodeInfo()) |ji| {
        hdr.jit_code_base = ji.code_base;
        hdr.jit_code_len = ji.code_len;
        hdr.func_entities_ptr = ji.func_entities_ptr;
        hdr.func_entities_count = ji.func_entities_count;
        hdr.func_entity_stride = @intCast(ji.func_entity_stride);
        hdr.func_idx_off = @intCast(ji.func_idx_off);
        hdr.funcptr_off = @intCast(ji.funcptr_off);
    }
}

fn startRootGuest(g: *RuntimeGlobals) void {
    const hdr = runtimeHeader();
    const alloc = g.alloc();

    @atomicStore(u32, &hdr.phase, 2, .release);
    const root_ctx = alloc.create(wasm_env.GuestContext) catch panicMsg("zwasm: OOM root_ctx");
    root_ctx.* = .{
        .alloc = alloc,
        .is_root = true,
        .entry_kind = findEntryKind(&g.module, alloc),
        .path_sep = g.path_sep,
    };
    mountBuiltinNode(g, alloc);

    const has_builtin_node = g.node_bytes != null and g.node_bytes_len > 0;
    if (g.mount_args_parsed.filtered_packed != null or g.env_specs.items.len > 0 or has_builtin_node) {
        const fp = g.mount_args_parsed.filtered_packed orelse &.{};
        if (fp.len > 0) {
            root_ctx.args_packed = alloc.dupe(u8, fp) catch panicMsg("zwasm: OOM root args");
            root_ctx.args_count = g.mount_args_parsed.filtered_count;
            root_ctx.has_args_override = true;
        }

        if (g.env_specs.items.len > 0 or has_builtin_node) {
            var dummy: [1]u8 = undefined;
            const r = pal_bridge.abi().get_env(&dummy, 0);
            const needed: usize = @intCast(r & 0xffff_ffff);
            var base_env: []u8 = &.{};
            defer if (base_env.len > 0) alloc.free(base_env);
            if (needed > 0) {
                base_env = alloc.alloc(u8, needed) catch panicMsg("zwasm: OOM base_env");
                _ = pal_bridge.abi().get_env(base_env.ptr, base_env.len);
            }
            const extra_dir: ?[]const u8 = if (has_builtin_node) "/.mohabbat/bin" else null;
            const merged = mount_fs.buildMergedEnvWithPath(alloc, base_env, g.env_specs.items, g.path_list_sep, extra_dir) catch panicMsg("zwasm: OOM merged_env");
            root_ctx.env_packed = merged.packed_buf;
            root_ctx.env_count = merged.count;
            root_ctx.has_env_override = true;
        }
    }

    root_ctx.handles = virtual_io.HandleTable.initRoot(alloc) catch panicMsg("zwasm: OOM root handles");
    root_ctx.linker = zwasm.Linker.init(&g.engine);
    wasm_env.registerForContext(&root_ctx.linker, root_ctx) catch panicMsg("zwasm: Linker.registerForContext failed");
    root_ctx.instance = root_ctx.linker.instantiate(&g.module, .{ .fuel = .unmetered, .max_memory_pages = .unmetered, .engine = .jit }) catch panicMsg("zwasm: Linker.instantiate failed");
    root_ctx.kw_jit.bind(alloc, &root_ctx.instance);
    g.contexts.append(alloc, root_ctx) catch panicMsg("zwasm: OOM root contexts");
    g.root_ctx = root_ctx;
    g.root_started = true;

    wasm_env.setRuntimeCallbacks(.{
        .ptr = g,
        .submit_wrapped_fn = submitWrappedFn,
        .submit_remap_fn = submitRemapFn,
        .submit_lazy_open_fn = submitLazyOpenFn,
        .request_lazy_load_fn = requestLazyLoadFn,
        .is_lazy_tc_ready_fn = isLazyTcReadyFn,
        .cancel_runtime_op_fn = cancelRuntimeOpFn,
        .start_spawn_fn = startSpawnFn,
    });

    publishRuntimeHeader(g);
    @atomicStore(u32, &hdr.phase, 3, .release);
}

fn readUleb128(bytes: []const u8, pos: *usize) ?u32 {
    var result: u32 = 0;
    var shift: u5 = 0;
    while (pos.* < bytes.len) {
        const b = bytes[pos.*];
        pos.* += 1;
        result |= @as(u32, b & 0x7f) << shift;
        if ((b & 0x80) == 0) return result;
        if (shift >= 28) return null;
        shift += 7;
    }
    return null;
}

fn readWasmCustomSection(wasm: []const u8, target_name: []const u8) ?[]const u8 {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..4], "\x00asm")) return null;
    var pos: usize = 8;
    while (pos < wasm.len) {
        const sec_id = wasm[pos];
        pos += 1;
        const sec_len = readUleb128(wasm, &pos) orelse return null;
        if (pos + sec_len > wasm.len) return null;
        const sec_end = pos + sec_len;
        if (sec_id == 0) {
            var name_pos = pos;
            if (readUleb128(wasm, &name_pos)) |name_len| {
                if (name_pos + name_len <= sec_end) {
                    const sec_name = wasm[name_pos .. name_pos + name_len];
                    if (std.mem.eql(u8, sec_name, target_name)) {
                        return wasm[name_pos + name_len .. sec_end];
                    }
                }
            }
        }
        pos = sec_end;
    }
    return null;
}

fn jsonInt(v: std.json.Value) i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn wasmUsesUserlandMounts(alloc: std.mem.Allocator, wasm: []const u8) bool {
    const cfg_bytes = readWasmCustomSection(wasm, "mohabbat.config") orelse return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, cfg_bytes, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const val = parsed.value.object.get("userlandMounts") orelse return false;
    return val == .bool and val.bool;
}

fn initDefaultShallowMountsFromWasm(g: *RuntimeGlobals, alloc: std.mem.Allocator, wasm: []const u8) void {
    const cfg_bytes = readWasmCustomSection(wasm, "mohabbat.config") orelse return;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, cfg_bytes, .{}) catch return;
    defer parsed.deinit();
    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => return,
    };

    if (root_obj.get("defaultMounts")) |dm_val| {
        if (dm_val == .array) {
            for (dm_val.array.items) |item| {
                const s = switch (item) {
                    .string => |str| str,
                    else => continue,
                };
                if (s.len == 0) continue;
                var spec = mount_args.parseMountParam(alloc, s) catch continue;
                var dup = false;
                for (g.env_specs.items) |existing| {
                    if (existing.kind == spec.kind and std.mem.eql(u8, existing.mount_path, spec.mount_path)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) {
                    spec.deinit(alloc);
                    continue;
                }
                g.env_specs.append(alloc, spec) catch {
                    spec.deinit(alloc);
                };
            }
        }
    }

    const sm_val = root_obj.get("shallowMounts") orelse return;
    if (sm_val != .array) return;

    for (sm_val.array.items) |sm_item| {
        const sm_obj = switch (sm_item) {
            .object => |o| o,
            else => continue,
        };
        const tc_name = switch (sm_obj.get("toolchain") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const mount_path = switch (sm_obj.get("mountPath") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const spec = mount_args.parseMountParam(alloc, tc_name) catch continue;

        // If an explicit --mount already loaded this toolchain at startup, skip lazy entry.
        var already_explicit = false;
        for (g.mount_args_parsed.specs.items) |exp_sp| {
            if (exp_sp.kind == spec.kind and std.mem.eql(u8, exp_sp.mount_path, spec.mount_path)) {
                already_explicit = true;
                break;
            }
        }
        if (already_explicit) {
            var tmp = spec;
            tmp.deinit(alloc);
            continue;
        }

        const tc_idx: u16 = @intCast(g.lazy_toolchains.items.len);
        const m_entry = g.mounts.addMount(alloc, mount_path) catch {
            var tmp = spec;
            tmp.deinit(alloc);
            continue;
        };
        m_entry.lazy_tc_idx = tc_idx;
        m_entry.lazy_loaded = false;
        m_entry.lazy_root_prefixes = switch (spec.kind) {
            .toolchain_c => &.{ "/usr/include", "/usr/lib/gcc", "/usr/libexec/gcc", "/lib/ld-musl-" },
            .toolchain_python => &.{ "/usr/lib/python", "/usr/include/python" },
            else => &.{},
        };

        if (sm_obj.get("entries")) |ents_val| {
            if (ents_val == .array) {
                for (ents_val.array.items) |ent_item| {
                    const eo = switch (ent_item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const full_p = switch (eo.get("p") orelse continue) {
                        .string => |s| s,
                        else => continue,
                    };
                    const rel = m_entry.relPath(full_p) orelse continue;
                    const kind_num = jsonInt(eo.get("k") orelse .{ .integer = 1 });
                    const kind: mount_fs.NodeKind = switch (kind_num) {
                        2 => .dir,
                        3 => .symlink,
                        else => .file,
                    };
                    const mode: u32 = @intCast(@max(0, jsonInt(eo.get("m") orelse .{ .integer = 0o644 })));
                    const size: u64 = @intCast(@max(0, jsonInt(eo.get("s") orelse .{ .integer = 0 })));
                    const mtime_sec = jsonInt(eo.get("t") orelse .{ .integer = 0 });
                    const link = if (eo.get("l")) |lv| (if (lv == .string) lv.string else "") else "";
                    mount_fs.MountTable.insertShallowNode(
                        alloc,
                        m_entry,
                        rel,
                        kind,
                        mode,
                        size,
                        mtime_sec * std.time.ns_per_s,
                        link,
                    ) catch {};
                }
            }
        }

        g.lazy_toolchains.append(alloc, .{
            .kind = spec.kind,
            .spec = spec,
            .shallow_mount = m_entry,
            .state = .unloaded,
        }) catch {};
    }
}

fn finishMountBootstrap(g: *RuntimeGlobals, err_msg: []const u8) void {
    if (err_msg.len > 0) {
        if (g.has_explicit_mounts) {
            panicMsg(err_msg);
        }
        g.mounts.deinit(g.alloc());
        g.mounts = .{};
    }
}

pub fn runtimeActivation() callconv(pal_abi.pal_cc) void {
    const g = globals();
    const hdr = runtimeHeader();
    if (!g.initialized) {
        applyRwPrefixRelocs();
        g.* = .{};
        g.contexts = .empty;
        g.wrapped_ops = .empty;
        g.remap_ops = .empty;
        g.spawn_probes = .empty;
        g.lazy_opens = .empty;
        g.lazy_toolchains = .empty;
        g.lazy_jobs = .empty;
        g.mounts = .{};
        g.mount_args_parsed = .{};
        g.env_specs = .empty;
        g.initialized = true;

        const wasm_ptr = pal_bridge.abi().wasm_bytes orelse panicMsg("zwasm: wasm_bytes is null");
        const wasm_len = pal_bridge.abi().wasm_len;
        if (wasm_len == 0) panicMsg("zwasm: wasm_len is 0");
        g.kwemu_bytes = pal_bridge.abi().kwemu_bytes;
        g.kwemu_bytes_len = pal_bridge.abi().kwemu_len;
        g.node_bytes = pal_bridge.abi().node_bytes;
        g.node_bytes_len = pal_bridge.abi().node_len;

        const alloc = g.alloc();
        if (hdr.guard_fault_ready != 0) {
            @atomicStore(u64, &hdr.classify_fault_fn, @intFromPtr(&classifyGuardFault), .release);
            zwasm.setBoundsChecks(.auto);
        } else {
            zwasm.setBoundsChecks(.explicit);
        }

        var pinfo: pal_abi.AbiPlatformInfo = .{};
        _ = pal_bridge.abi().get_platform_info(@ptrCast(&pinfo), @sizeOf(pal_abi.AbiPlatformInfo));
        g.path_sep = if (pinfo.path_separator != 0) pinfo.path_separator else '/';
        g.path_list_sep = if (pinfo.path_list_separator != 0) pinfo.path_list_separator else ':';

        const use_userland_mounts = wasmUsesUserlandMounts(alloc, wasm_ptr[0..wasm_len]);
        // Parse --mount flags before compiling/starting root guest (unless guest owns --mount).
        if (!use_userland_mounts) {
            var dummy_arg: [1]u8 = undefined;
            const arg_r = pal_bridge.abi().get_args(&dummy_arg, 0);
            const arg_needed: usize = @intCast(arg_r & 0xffff_ffff);
            if (arg_needed > 0) {
                const raw_args = alloc.alloc(u8, arg_needed) catch panicMsg("zwasm: OOM raw_args");
                defer alloc.free(raw_args);
                _ = pal_bridge.abi().get_args(raw_args.ptr, raw_args.len);
                g.mount_args_parsed = mount_args.parsePackedArgs(alloc, raw_args) catch |err| {
                    var msg: [64]u8 = undefined;
                    const d = std.fmt.bufPrint(&msg, "kabibi: invalid --mount ({s})", .{@errorName(err)}) catch "kabibi: invalid --mount";
                    panicMsg(d);
                };
            }
        }

        @atomicStore(u32, &hdr.phase, 1, .release);
        g.engine = zwasm.Engine.init(alloc, .{}) catch panicMsg("zwasm: Engine.init failed");
        g.module = g.engine.compile(wasm_ptr[0..wasm_len]) catch panicMsg("zwasm: Module.compile failed");
        validateImports(&g.module, alloc);

        g.has_explicit_mounts = g.mount_args_parsed.specs.items.len > 0;
        for (g.mount_args_parsed.specs.items) |sp| {
            g.env_specs.append(alloc, sp) catch panicMsg("zwasm: OOM env_specs");
        }
        if (!use_userland_mounts) {
            initDefaultShallowMountsFromWasm(g, alloc, wasm_ptr[0..wasm_len]);
        }

        if (g.mount_args_parsed.specs.items.len > 0) {
            // Ensure explicit rust, python, and node toolchains automatically include crt-musl at /.
            var needs_c = false;
            var has_c_root = false;
            for (g.mount_args_parsed.specs.items) |sp| {
                if (sp.kind == .toolchain_rust or sp.kind == .toolchain_python) needs_c = true;
                if (sp.kind == .toolchain_c and std.mem.eql(u8, sp.mount_path, "/")) has_c_root = true;
            }
            if (needs_c and !has_c_root) {
                const c_spec: mount_args.MountSpec = .{
                    .mount_path = alloc.dupe(u8, "/") catch panicMsg("zwasm: OOM"),
                    .source = alloc.dupe(u8, "c") catch panicMsg("zwasm: OOM"),
                    .kind = .toolchain_c,
                };
                g.mount_args_parsed.specs.insert(alloc, 0, c_spec) catch panicMsg("zwasm: OOM");
            }
            wasm_env.setMounts(&g.mounts);
            g.mount_bootstrap = mount_loader.MountBootstrap.create(
                alloc,
                &g.mounts,
                g.mount_args_parsed.specs.items,
                &pinfo,
            ) catch panicMsg("zwasm: OOM MountBootstrap");
            if (!g.mount_bootstrap.?.poll()) {
                return;
            }
            finishMountBootstrap(g, g.mount_bootstrap.?.err_msg);
            g.mount_bootstrap.?.deinit();
            g.mount_bootstrap = null;
        } else {
            wasm_env.setMounts(&g.mounts);
        }

        startRootGuest(g);
    } else if (g.mount_bootstrap) |mb| {
        if (!mb.poll()) return;
        finishMountBootstrap(g, mb.err_msg);
        mb.deinit();
        g.mount_bootstrap = null;
        startRootGuest(g);
    } else {
        @atomicStore(u32, &hdr.phase, 4, .release);
    }

    // Any PAL wakeup may have completed a direct Overlapped in any live context.
    for (g.contexts.items) |ctx| {
        if (!ctx.exited) ctx.needs_step = true;
    }

    const alloc = g.alloc();
    while (!wasm_env.isReloadRequested()) {
        var progress = false;

        // 1. Poll lazy toolchain jobs, lazy file opens, wrapped PAL ops, sysroot remaps, and spawn probes.
        var lji: usize = g.lazy_jobs.items.len;
        while (lji > 0) {
            lji -= 1;
            const job = g.lazy_jobs.items[lji];
            if (job.bootstrap.poll()) {
                const ok = job.bootstrap.err_msg.len == 0;
                completeLazyToolchains(g, job.tc_indices, ok);
                job.deinit();
                _ = g.lazy_jobs.swapRemove(lji);
                progress = true;
            }
        }
        var loi: usize = g.lazy_opens.items.len;
        while (loi > 0) {
            loi -= 1;
            const lop = g.lazy_opens.items[loi];
            if (lop.abandoned) {
                lop.destroy();
                _ = g.lazy_opens.swapRemove(loi);
                progress = true;
            } else if (isLazyTcReadyFn(g, lop.tc_idx)) {
                lop.completeAfterLoad();
                lop.destroy();
                _ = g.lazy_opens.swapRemove(loi);
                progress = true;
            }
        }
        var wi: usize = g.wrapped_ops.items.len;
        while (wi > 0) {
            wi -= 1;
            const item = g.wrapped_ops.items[wi];
            if (wasm_env.pollOneWrappedOp(item.wop, item.ctx)) {
                item.wop.destroy(alloc);
                _ = g.wrapped_ops.swapRemove(wi);
                progress = true;
            }
        }
        var ri: usize = g.remap_ops.items.len;
        while (ri > 0) {
            ri -= 1;
            const remap = g.remap_ops.items[ri];
            if (remap.poll()) {
                remap.destroy();
                _ = g.remap_ops.swapRemove(ri);
                progress = true;
            }
        }
        var si: usize = g.spawn_probes.items.len;
        while (si > 0) {
            si -= 1;
            const probe = g.spawn_probes.items[si];
            if (probe.poll()) {
                probe.deinit();
                _ = g.spawn_probes.swapRemove(si);
                progress = true;
            }
        }

        // 2. Step runnable contexts (snapshot count since spawning may append).
        const cur_len = g.contexts.items.len;
        for (0..cur_len) |ci| {
            if (wasm_env.isReloadRequested()) break;
            const ctx = g.contexts.items[ci];
            if (!ctx.exited and ctx.needs_step) {
                ctx.needs_step = false;
                invokeEntry(ctx);
                progress = true;
            }
        }
        if (wasm_env.isReloadRequested()) break;

        // 3. Reap exited child contexts (never reap index 0 / root).
        var di: usize = g.contexts.items.len;
        while (di > 0) {
            di -= 1;
            const ctx = g.contexts.items[di];
            if (!ctx.is_root and ctx.exited) {
                abandonOpsForOwner(g, ctx);
                ctx.deinitChildResources(closeHostHandle);
                alloc.destroy(ctx);
                _ = g.contexts.orderedRemove(di);
                progress = true;
            }
        }

        if (!progress) break;
    }

    publishRuntimeHeader(g);
}

comptime {
    if (!builtin.is_test) {
        pal_bridge.exportIntrinsics();
        pal_bridge.exportJitHooks();
        @export(&runtimeActivation, .{ .name = "runtime_activation" });
        switch (builtin.cpu.arch) {
            .x86_64 => asm (
                \\.section .text.entry,"ax"
                \\.globl runtime_code_start
                \\runtime_code_start:
                \\jmp runtime_activation
            ),
            .aarch64 => asm (
                \\.section .text.entry,"ax"
                \\.globl runtime_code_start
                \\runtime_code_start:
                \\b runtime_activation
            ),
            else => @compileError("Unsupported arch"),
        }
    }
}

test "zwasm runtime unit smoke" {
    _ = @import("pal_bridge.zig");
    try std.testing.expectEqual(@as(usize, 424), @sizeOf(pal_abi.PalAbiTable));
}

const TestExport = struct {
    name: []const u8,
    kind: u8 = 0,
};

fn appendTestByte(buf: *[512]u8, len: *usize, byte: u8) void {
    buf[len.*] = byte;
    len.* += 1;
}

fn appendTestLeb(buf: *[512]u8, len: *usize, value: usize) void {
    var remaining = value;
    while (remaining >= 0x80) {
        appendTestByte(buf, len, @as(u8, @truncate(remaining)) | 0x80);
        remaining >>= 7;
    }
    appendTestByte(buf, len, @truncate(remaining));
}

fn entryKindForTest(exports: []const TestExport, has_memory: bool) !EntryKind {
    var wasm: [512]u8 = undefined;
    var len: usize = 0;
    for ("\x00asm\x01\x00\x00\x00") |byte| appendTestByte(&wasm, &len, byte);

    appendTestByte(&wasm, &len, 1);
    appendTestByte(&wasm, &len, 4);
    for (&[_]u8{ 1, 0x60, 0, 0 }) |byte| appendTestByte(&wasm, &len, byte);

    appendTestByte(&wasm, &len, 3);
    appendTestByte(&wasm, &len, 2);
    for (&[_]u8{ 1, 0 }) |byte| appendTestByte(&wasm, &len, byte);

    if (has_memory) {
        appendTestByte(&wasm, &len, 5);
        appendTestByte(&wasm, &len, 3);
        for (&[_]u8{ 1, 0, 1 }) |byte| appendTestByte(&wasm, &len, byte);
    }

    var export_payload_len: usize = 1;
    for (exports) |entry_export| export_payload_len += 1 + entry_export.name.len + 2;
    appendTestByte(&wasm, &len, 7);
    appendTestLeb(&wasm, &len, export_payload_len);
    appendTestLeb(&wasm, &len, exports.len);
    for (exports) |entry_export| {
        appendTestLeb(&wasm, &len, entry_export.name.len);
        for (entry_export.name) |byte| appendTestByte(&wasm, &len, byte);
        appendTestByte(&wasm, &len, entry_export.kind);
        appendTestByte(&wasm, &len, 0);
    }

    appendTestByte(&wasm, &len, 10);
    appendTestByte(&wasm, &len, 4);
    for (&[_]u8{ 1, 2, 0, 0x0b }) |byte| appendTestByte(&wasm, &len, byte);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var engine = try zwasm.Engine.init(allocator, .{});
    var module = try engine.compile(wasm[0..len]);
    var module_exports = try module.exports(allocator);
    defer module_exports.deinit();
    var selection: EntrySelection = .{};
    for (module_exports.items) |exp| {
        selection.observe(exp.name, exp.kind == .func);
    }
    return selection.result();
}

test "runtime entry selection honors exported function precedence" {
    const run = [_]TestExport{.{ .name = "run" }};
    const initialize = [_]TestExport{.{ .name = "_initialize" }};
    const start = [_]TestExport{.{ .name = "_start" }};
    const none = [_]TestExport{};
    const run_and_initialize = [_]TestExport{ .{ .name = "_initialize" }, .{ .name = "run" } };
    const initialize_and_start = [_]TestExport{ .{ .name = "_start" }, .{ .name = "_initialize" } };
    const start_and_run = [_]TestExport{ .{ .name = "_start" }, .{ .name = "run" } };
    const memory_and_start = [_]TestExport{ .{ .name = "memory", .kind = 2 }, .{ .name = "_start" } };
    const run_and_memory = [_]TestExport{ .{ .name = "run" }, .{ .name = "memory", .kind = 2 } };
    const memory_only = [_]TestExport{.{ .name = "memory", .kind = 2 }};

    const Case = struct {
        name: []const u8,
        exports: []const TestExport,
        has_memory: bool = false,
        want: EntryKind,
    };
    const cases = [_]Case{
        .{ .name = "run only", .exports = &run, .want = .run },
        .{ .name = "initialize only", .exports = &initialize, .want = .initialize },
        .{ .name = "start only", .exports = &start, .want = .start },
        .{ .name = "no exports", .exports = &none, .want = .none },
        .{ .name = "run takes precedence over initialize", .exports = &run_and_initialize, .want = .run },
        .{ .name = "initialize takes precedence over start", .exports = &initialize_and_start, .want = .initialize },
        .{ .name = "run takes precedence regardless of export order", .exports = &start_and_run, .want = .run },
        .{ .name = "non-function export is ignored", .exports = &memory_and_start, .has_memory = true, .want = .start },
        .{ .name = "run is found before a non-function export", .exports = &run_and_memory, .has_memory = true, .want = .run },
        .{ .name = "non-function exports do not select an entry", .exports = &memory_only, .has_memory = true, .want = .none },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.want, try entryKindForTest(case.exports, case.has_memory));
    }
}
