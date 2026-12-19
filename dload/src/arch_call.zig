pub fn callCFunc(sym: usize, args: []const u64) u64 {
    return switch (args.len) {
        0 => blk: {
            const f: *const fn () callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f());
        },
        1 => blk: {
            const f: *const fn (usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0])));
        },
        2 => blk: {
            const f: *const fn (usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1])));
        },
        3 => blk: {
            const f: *const fn (usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2])));
        },
        4 => blk: {
            const f: *const fn (usize, usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2]), @truncate(args[3])));
        },
        5 => blk: {
            const f: *const fn (usize, usize, usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2]), @truncate(args[3]), @truncate(args[4])));
        },
        6 => blk: {
            const f: *const fn (usize, usize, usize, usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2]), @truncate(args[3]), @truncate(args[4]), @truncate(args[5])));
        },
        7 => blk: {
            const f: *const fn (usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2]), @truncate(args[3]), @truncate(args[4]), @truncate(args[5]), @truncate(args[6])));
        },
        else => blk: {
            const f: *const fn (usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize = @ptrFromInt(sym);
            break :blk @intCast(f(@truncate(args[0]), @truncate(args[1]), @truncate(args[2]), @truncate(args[3]), @truncate(args[4]), @truncate(args[5]), @truncate(args[6]), @truncate(args[7])));
        },
    };
}
