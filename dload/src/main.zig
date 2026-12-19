const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const protocol = @import("protocol.zig");
const arch_call = @import("arch_call.zig");
const callbacks = @import("callbacks.zig");
const os = if (builtin.os.tag == .windows) @import("os_win.zig") else @import("os_unix.zig");

var reader_busy = std.atomic.Value(bool).init(false);

pub fn tryAcquireReaderLock() bool {
    return reader_busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null;
}

pub fn releaseReaderLock() void {
    reader_busy.store(false, .release);
}

fn sendHandleResp(opcode: u8, id: u64, ok: bool, handle: u64, err_bytes: []const u8) void {
    const alloc = os.allocator();
    var resp: std.ArrayListUnmanaged(u8) = .empty;
    defer resp.deinit(alloc);
    resp.append(alloc, if (ok) 0 else 1) catch return;
    var tmp8: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp8, handle, .little);
    resp.appendSlice(alloc, &tmp8) catch return;
    var tmp4: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp4, @intCast(err_bytes.len), .little);
    resp.appendSlice(alloc, &tmp4) catch return;
    if (err_bytes.len > 0) {
        resp.appendSlice(alloc, err_bytes) catch return;
    }
    protocol.sendFrame(opcode, id, resp.items) catch {};
}

fn sendStatusResp(opcode: u8, id: u64, ok: bool, err_bytes: []const u8) void {
    const alloc = os.allocator();
    var resp: std.ArrayListUnmanaged(u8) = .empty;
    defer resp.deinit(alloc);
    resp.append(alloc, if (ok) 0 else 1) catch return;
    var tmp4: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp4, @intCast(err_bytes.len), .little);
    resp.appendSlice(alloc, &tmp4) catch return;
    if (err_bytes.len > 0) {
        resp.appendSlice(alloc, err_bytes) catch return;
    }
    protocol.sendFrame(opcode, id, resp.items) catch {};
}

pub fn dispatchFrame(hdr: protocol.Header, body: []const u8) void {
    const alloc = os.allocator();
    switch (hdr.opcode) {
        protocol.OP_OPEN_REQ => {
            if (body.len < 8) {
                sendHandleResp(protocol.OP_OPEN_RESP, hdr.id, false, 0, "");
                return;
            }
            const flags = std.mem.readInt(i32, body[0..4], .little);
            const path_len = std.mem.readInt(u32, body[4..8], .little);
            if (body.len < 8 + path_len) {
                sendHandleResp(protocol.OP_OPEN_RESP, hdr.id, false, 0, "truncated OpenReq");
                return;
            }
            const path = body[8 .. 8 + path_len];
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);
            if (os.open(alloc, path, flags, &err_buf)) |h| {
                sendHandleResp(protocol.OP_OPEN_RESP, hdr.id, true, h, "");
            } else {
                sendHandleResp(protocol.OP_OPEN_RESP, hdr.id, false, 0, err_buf);
            }
        },
        protocol.OP_SYM_REQ => {
            if (body.len < 12) return;
            const handle = std.mem.readInt(u64, body[0..8], .little);
            const name_len = std.mem.readInt(u32, body[8..12], .little);
            if (body.len < 12 + name_len) return;
            const name = body[12 .. 12 + name_len];
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);
            if (os.sym(alloc, handle, name, &err_buf)) |s| {
                sendHandleResp(protocol.OP_SYM_RESP, hdr.id, true, s, "");
            } else {
                sendHandleResp(protocol.OP_SYM_RESP, hdr.id, false, 0, err_buf);
            }
        },
        protocol.OP_CLOSE_REQ => {
            if (body.len < 8) return;
            const handle = std.mem.readInt(u64, body[0..8], .little);
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);
            if (os.close(alloc, handle, &err_buf)) {
                sendStatusResp(protocol.OP_CLOSE_RESP, hdr.id, true, "");
            } else {
                sendStatusResp(protocol.OP_CLOSE_RESP, hdr.id, false, err_buf);
            }
        },
        protocol.OP_CALL_REQ => {
            if (body.len < 24) return;
            const sym_addr = std.mem.readInt(u64, body[0..8], .little);
            const parent_inv_id = std.mem.readInt(u64, body[8..16], .little);
            const sig_len = std.mem.readInt(u32, body[16..20], .little);
            const off: usize = 20 + sig_len;
            if (body.len < off + 4) return;
            const argc = std.mem.readInt(u32, body[off..][0..4], .little);

            var args_buf: [8]u64 = @splat(0);
            const max_parse = @min(@as(usize, argc), 8);
            var arg_off: usize = off + 4;
            var parsed: usize = 0;
            while (parsed < max_parse and body.len >= arg_off + 8) : (parsed += 1) {
                args_buf[parsed] = std.mem.readInt(u64, body[arg_off..][0..8], .little);
                arg_off += 8;
            }
            const args = args_buf[0..parsed];

            if (callbacks.tryDelegateCall(parent_inv_id, hdr.id, @truncate(sym_addr), args)) {
                return;
            }

            const is_outer_on_reader = parent_inv_id == 0 and os.currentThreadId() == callbacks.readerThreadId();
            if (is_outer_on_reader) {
                callbacks.setOuterCallDepth(1);
                releaseReaderLock();
            }

            const ret_val = arch_call.callCFunc(@truncate(sym_addr), args);

            if (is_outer_on_reader) {
                callbacks.setOuterCallDepth(0);
                while (!tryAcquireReaderLock()) {
                    std.atomic.spinLoopHint();
                }
            }

            var resp: [17]u8 = undefined;
            resp[0] = 0;
            std.mem.writeInt(u32, resp[1..5], 1, .little);
            std.mem.writeInt(u64, resp[5..13], ret_val, .little);
            std.mem.writeInt(u32, resp[13..17], 0, .little);
            protocol.sendFrame(protocol.OP_CALL_RESP, hdr.id, &resp) catch {};
        },
        protocol.OP_ALLOC_REQ => {
            if (body.len < 12) return;
            const size = std.mem.readInt(u64, body[0..8], .little);
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);
            if (os.remoteAlloc(alloc, size, &err_buf)) |ptr| {
                sendHandleResp(protocol.OP_ALLOC_RESP, hdr.id, true, ptr, "");
            } else {
                sendHandleResp(protocol.OP_ALLOC_RESP, hdr.id, false, 0, err_buf);
            }
        },
        protocol.OP_FREE_REQ => {
            if (body.len < 8) return;
            const ptr = std.mem.readInt(u64, body[0..8], .little);
            _ = os.remoteFree(ptr);
            sendStatusResp(protocol.OP_FREE_RESP, hdr.id, true, "");
        },
        protocol.OP_READ_MEM_REQ => {
            if (body.len < 12) return;
            const ptr = std.mem.readInt(u64, body[0..8], .little);
            const len = std.mem.readInt(u32, body[8..12], .little);
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);

            var resp: std.ArrayListUnmanaged(u8) = .empty;
            defer resp.deinit(alloc);
            var tmp4: [4]u8 = undefined;
            if (os.readMem(alloc, ptr, len, &err_buf)) |data| {
                defer alloc.free(data);
                resp.append(alloc, 0) catch return;
                std.mem.writeInt(u32, &tmp4, @intCast(data.len), .little);
                resp.appendSlice(alloc, &tmp4) catch return;
                resp.appendSlice(alloc, data) catch return;
                std.mem.writeInt(u32, &tmp4, 0, .little);
                resp.appendSlice(alloc, &tmp4) catch return;
            } else {
                resp.append(alloc, 1) catch return;
                std.mem.writeInt(u32, &tmp4, 0, .little);
                resp.appendSlice(alloc, &tmp4) catch return;
                std.mem.writeInt(u32, &tmp4, @intCast(err_buf.len), .little);
                resp.appendSlice(alloc, &tmp4) catch return;
                if (err_buf.len > 0) resp.appendSlice(alloc, err_buf) catch return;
            }
            protocol.sendFrame(protocol.OP_READ_MEM_RESP, hdr.id, resp.items) catch {};
        },
        protocol.OP_WRITE_MEM_REQ => {
            if (body.len < 12) return;
            const ptr = std.mem.readInt(u64, body[0..8], .little);
            const len = std.mem.readInt(u32, body[8..12], .little);
            if (body.len < 12 + len) return;
            const data = body[12 .. 12 + len];
            var err_buf: []u8 = &.{};
            defer if (err_buf.len > 0) alloc.free(err_buf);
            if (os.writeMem(alloc, ptr, data, &err_buf)) {
                sendStatusResp(protocol.OP_WRITE_MEM_RESP, hdr.id, true, "");
            } else {
                sendStatusResp(protocol.OP_WRITE_MEM_RESP, hdr.id, false, err_buf);
            }
        },
        protocol.OP_CB_REG_REQ => {
            if (body.len < 8) return;
            const cb_id = std.mem.readInt(u64, body[0..8], .little);
            if (callbacks.registerTrampoline(cb_id)) |trampoline_ptr| {
                sendHandleResp(protocol.OP_CB_REG_RESP, hdr.id, true, trampoline_ptr, "");
            } else {
                sendHandleResp(protocol.OP_CB_REG_RESP, hdr.id, false, 0, "no callback trampoline slots available");
            }
        },
        protocol.OP_CB_UNREG_REQ => {
            if (body.len >= 8) {
                const cb_id = std.mem.readInt(u64, body[0..8], .little);
                callbacks.unregisterTrampoline(cb_id);
            }
            const ok_byte = [_]u8{0};
            protocol.sendFrame(protocol.OP_CB_UNREG_RESP, hdr.id, &ok_byte) catch {};
        },
        protocol.OP_CB_RETURN => {
            var ret_val: u64 = 0;
            if (body.len >= 13) {
                const res_count = std.mem.readInt(u32, body[1..5], .little);
                if (res_count > 0) {
                    ret_val = std.mem.readInt(u64, body[5..13], .little);
                }
            }
            callbacks.onCbReturn(hdr.id, ret_val);
        },
        else => {},
    }
}

pub fn run() void {
    callbacks.setReaderThreadId(os.currentThreadId());

    const os_kind: u8 = build_options.os_kind;
    const arch_kind: u8 = switch (builtin.cpu.arch) {
        .x86_64 => 1,
        .aarch64 => 2,
        .arm => 3,
        else => 0,
    };
    const handshake_payload = [4]u8{ os_kind, arch_kind, 1, 0 };
    protocol.sendFrame(protocol.OP_HANDSHAKE, 0, &handshake_payload) catch {};

    while (!tryAcquireReaderLock()) {
        std.atomic.spinLoopHint();
    }
    const alloc = os.allocator();
    while (true) {
        const frame = protocol.readFrame(alloc) catch break;
        dispatchFrame(frame.header, frame.payload);
        alloc.free(frame.payload);
    }
    releaseReaderLock();
}

pub fn main() u8 {
    run();
    return 0;
}

pub fn _start() callconv(.c) noreturn {
    run();
    os.exitProcess(0);
}

comptime {
    if (builtin.os.tag == .linux) {
        @export(&_start, .{ .name = "_start" });
        if (builtin.cpu.arch == .arm) {
            @export(&aeabiLlsr, .{ .name = "__aeabi_llsr" });
        }
    } else if (builtin.os.tag == .windows) {
        @export(&mainCRTStartup, .{ .name = "mainCRTStartup" });
        if (builtin.cpu.arch == .x86_64) {
            @export(&memcpyWin64, .{ .name = "memcpy" });
            @export(&memsetWin64, .{ .name = "memset" });
        }
    }
}

fn memcpyWin64() callconv(.naked) void {
    asm volatile (
        \\ mov %rcx, %rax
        \\ push %rdi
        \\ push %rsi
        \\ mov %rcx, %rdi
        \\ mov %rdx, %rsi
        \\ mov %r8, %rcx
        \\ cld
        \\ rep movsb
        \\ pop %rsi
        \\ pop %rdi
        \\ ret
    );
}

fn memsetWin64() callconv(.naked) void {
    asm volatile (
        \\ mov %rcx, %r9
        \\ push %rdi
        \\ mov %rcx, %rdi
        \\ mov %dl, %al
        \\ mov %r8, %rcx
        \\ cld
        \\ rep stosb
        \\ pop %rdi
        \\ mov %r9, %rax
        \\ ret
    );
}

fn aeabiLlsr(val: u64, shift: u32) callconv(.c) u64 {
    if (shift == 0) return val;
    if (shift >= 64) return 0;
    const lo: u32 = @truncate(val);
    const hi: u32 = @truncate(val >> 32);
    if (shift >= 32) {
        return @as(u64, hi >> @intCast(shift - 32));
    }
    const new_lo: u32 = (lo >> @intCast(shift)) | (hi << @intCast(32 - shift));
    const new_hi: u32 = hi >> @intCast(shift);
    return @as(u64, new_lo) | (@as(u64, new_hi) << 32);
}

fn mainCRTStartup() callconv(.winapi) noreturn {
    run();
    os.exitProcess(0);
}
