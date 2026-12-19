const std = @import("std");

pub const HeaderSize: usize = 13;

pub const OP_HANDSHAKE: u8 = 0x01;
pub const OP_OPEN_REQ: u8 = 0x10;
pub const OP_OPEN_RESP: u8 = 0x11;
pub const OP_SYM_REQ: u8 = 0x12;
pub const OP_SYM_RESP: u8 = 0x13;
pub const OP_CLOSE_REQ: u8 = 0x14;
pub const OP_CLOSE_RESP: u8 = 0x15;
pub const OP_CALL_REQ: u8 = 0x20;
pub const OP_CALL_RESP: u8 = 0x21;
pub const OP_ALLOC_REQ: u8 = 0x30;
pub const OP_ALLOC_RESP: u8 = 0x31;
pub const OP_FREE_REQ: u8 = 0x32;
pub const OP_FREE_RESP: u8 = 0x33;
pub const OP_READ_MEM_REQ: u8 = 0x34;
pub const OP_READ_MEM_RESP: u8 = 0x35;
pub const OP_WRITE_MEM_REQ: u8 = 0x36;
pub const OP_WRITE_MEM_RESP: u8 = 0x37;
pub const OP_CB_REG_REQ: u8 = 0x40;
pub const OP_CB_REG_RESP: u8 = 0x41;
pub const OP_CB_INVOKE: u8 = 0x42;
pub const OP_CB_RETURN: u8 = 0x43;
pub const OP_CB_UNREG_REQ: u8 = 0x44;
pub const OP_CB_UNREG_RESP: u8 = 0x45;

pub const Header = struct {
    payload_len: u32,
    opcode: u8,
    id: u64,

    pub fn encode(self: Header) [HeaderSize]u8 {
        var buf: [HeaderSize]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], self.payload_len, .little);
        buf[4] = self.opcode;
        std.mem.writeInt(u64, buf[5..13], self.id, .little);
        return buf;
    }

    pub fn decode(buf: []const u8) ?Header {
        if (buf.len < HeaderSize) return null;
        return .{
            .payload_len = std.mem.readInt(u32, buf[0..4], .little),
            .opcode = buf[4],
            .id = std.mem.readInt(u64, buf[5..13], .little),
        };
    }
};

pub const Frame = struct {
    header: Header,
    payload: []u8,
};

const builtin = @import("builtin");

const io_impl = if (builtin.os.tag == .windows) struct {
    const HANDLE = ?*anyopaque;
    const STD_INPUT_HANDLE: u32 = 0xFFFFFFF6; // -10
    const STD_OUTPUT_HANDLE: u32 = 0xFFFFFFF5; // -11

    extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(
        hFile: HANDLE,
        lpBuffer: [*]u8,
        nNumberOfBytesToRead: u32,
        lpNumberOfBytesRead: *u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) i32;
    extern "kernel32" fn WriteFile(
        hFile: HANDLE,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: u32,
        lpNumberOfBytesWritten: *u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) i32;

    fn isInvalid(h: HANDLE) bool {
        return h == null or @intFromPtr(h) == std.math.maxInt(usize);
    }

    pub fn readStdin(buf: []u8) !usize {
        const h = GetStdHandle(STD_INPUT_HANDLE);
        if (isInvalid(h)) return error.IoFailed;
        var n_read: u32 = 0;
        const ok = ReadFile(h, buf.ptr, @intCast(buf.len), &n_read, null);
        if (ok == 0) return error.IoFailed;
        return n_read;
    }

    pub fn writeStdout(buf: []const u8) !usize {
        const h = GetStdHandle(STD_OUTPUT_HANDLE);
        if (isInvalid(h)) return error.IoFailed;
        var n_written: u32 = 0;
        const ok = WriteFile(h, buf.ptr, @intCast(buf.len), &n_written, null);
        if (ok == 0) return error.IoFailed;
        return n_written;
    }
} else struct {
    extern fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern fn write(fd: i32, buf: [*]const u8, count: usize) isize;

    pub fn readStdin(buf: []u8) !usize {
        const ret = read(0, buf.ptr, buf.len);
        if (ret <= 0) return error.IoFailed;
        return @intCast(ret);
    }

    pub fn writeStdout(buf: []const u8) !usize {
        const ret = write(1, buf.ptr, buf.len);
        if (ret <= 0) return error.IoFailed;
        return @intCast(ret);
    }
};

pub fn readExact(buf: []u8) !void {
    var rem = buf;
    while (rem.len > 0) {
        const n = try io_impl.readStdin(rem);
        if (n == 0) return error.Eof;
        rem = rem[n..];
    }
}

pub fn writeAll(buf: []const u8) !void {
    var rem = buf;
    while (rem.len > 0) {
        const n = try io_impl.writeStdout(rem);
        if (n == 0) return error.WriteZero;
        rem = rem[n..];
    }
}

var write_lock = std.atomic.Value(bool).init(false);

fn lockWrite() void {
    while (write_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockWrite() void {
    write_lock.store(false, .release);
}

pub fn sendFrame(opcode: u8, id: u64, payload: []const u8) !void {
    const hdr = Header{
        .payload_len = @intCast(payload.len),
        .opcode = opcode,
        .id = id,
    };
    const encoded = hdr.encode();
    lockWrite();
    defer unlockWrite();
    try writeAll(&encoded);
    if (payload.len > 0) {
        try writeAll(payload);
    }
}

pub fn readFrame(alloc: std.mem.Allocator) !Frame {
    var header_buf: [HeaderSize]u8 = undefined;
    try readExact(&header_buf);
    const hdr = Header.decode(&header_buf) orelse return error.MalformedHeader;
    const payload = try alloc.alloc(u8, hdr.payload_len);
    errdefer alloc.free(payload);
    if (hdr.payload_len > 0) {
        try readExact(payload);
    }
    return .{
        .header = hdr,
        .payload = payload,
    };
}
