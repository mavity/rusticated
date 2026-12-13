const builtin = @import("builtin");
const std = @import("std");
const os = @import("os.zig");

const NapiEnv = ?*anyopaque;
const NapiValue = ?*anyopaque;
const NapiInfo = ?*anyopaque;
const NapiCallback = *const fn (NapiEnv, NapiInfo) callconv(.c) NapiValue;

const GetCallbackInfoFn = *const fn (NapiEnv, NapiInfo, *usize, [*]NapiValue, ?*NapiValue, ?*?*anyopaque) callconv(.c) i32;
const GetStringFn = *const fn (NapiEnv, NapiValue, [*]u8, usize, *usize) callconv(.c) i32;
const GetInt32Fn = *const fn (NapiEnv, NapiValue, *i32) callconv(.c) i32;
const CreateFunctionFn = *const fn (NapiEnv, [*:0]const u8, usize, NapiCallback, ?*anyopaque, *NapiValue) callconv(.c) i32;
const SetNamedPropertyFn = *const fn (NapiEnv, NapiValue, [*:0]const u8, NapiValue) callconv(.c) i32;
const CreateInt32Fn = *const fn (NapiEnv, i32, *NapiValue) callconv(.c) i32;
const CreateBigintUint64Fn = *const fn (NapiEnv, u64, *NapiValue) callconv(.c) i32;
const CreateStringFn = *const fn (NapiEnv, [*]const u8, usize, *NapiValue) callconv(.c) i32;

const napi_win = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetModuleHandleW(lpModuleName: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

    var p_get_cb_info: ?GetCallbackInfoFn = null;
    var p_get_string: ?GetStringFn = null;
    var p_get_int32: ?GetInt32Fn = null;
    var p_create_function: ?CreateFunctionFn = null;
    var p_set_named_property: ?SetNamedPropertyFn = null;
    var p_create_int32: ?CreateInt32Fn = null;
    var p_create_bigint_uint64: ?CreateBigintUint64Fn = null;
    var p_create_string: ?CreateStringFn = null;

    fn resolve(mod: ?*anyopaque, comptime T: type, name: [*:0]const u8) ?T {
        const ptr = GetProcAddress(mod, name) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    fn load() bool {
        const mod = GetModuleHandleW(null) orelse return false;
        p_get_cb_info = resolve(mod, GetCallbackInfoFn, "napi_get_cb_info");
        p_get_string = resolve(mod, GetStringFn, "napi_get_value_string_utf8");
        p_get_int32 = resolve(mod, GetInt32Fn, "napi_get_value_int32");
        p_create_function = resolve(mod, CreateFunctionFn, "napi_create_function");
        p_set_named_property = resolve(mod, SetNamedPropertyFn, "napi_set_named_property");
        p_create_int32 = resolve(mod, CreateInt32Fn, "napi_create_int32");
        p_create_bigint_uint64 = resolve(mod, CreateBigintUint64Fn, "napi_create_bigint_uint64");
        p_create_string = resolve(mod, CreateStringFn, "napi_create_string_utf8");
        return p_get_cb_info != null and
            p_get_string != null and
            p_get_int32 != null and
            p_create_function != null and
            p_set_named_property != null and
            p_create_int32 != null and
            p_create_bigint_uint64 != null and
            p_create_string != null;
    }
} else struct {
    extern fn napi_get_cb_info(NapiEnv, NapiInfo, *usize, [*]NapiValue, ?*NapiValue, ?*?*anyopaque) callconv(.c) i32;
    extern fn napi_get_value_string_utf8(NapiEnv, NapiValue, [*]u8, usize, *usize) callconv(.c) i32;
    extern fn napi_get_value_int32(NapiEnv, NapiValue, *i32) callconv(.c) i32;
    extern fn napi_create_function(NapiEnv, [*:0]const u8, usize, NapiCallback, ?*anyopaque, *NapiValue) callconv(.c) i32;
    extern fn napi_set_named_property(NapiEnv, NapiValue, [*:0]const u8, NapiValue) callconv(.c) i32;
    extern fn napi_create_int32(NapiEnv, i32, *NapiValue) callconv(.c) i32;
    extern fn napi_create_bigint_uint64(NapiEnv, u64, *NapiValue) callconv(.c) i32;
    extern fn napi_create_string_utf8(NapiEnv, [*]const u8, usize, *NapiValue) callconv(.c) i32;
};

fn getArgs(env: NapiEnv, info: NapiInfo, args: []NapiValue) usize {
    var count: usize = args.len;
    const status = if (builtin.os.tag == .windows)
        (napi_win.p_get_cb_info orelse return 0)(env, info, &count, args.ptr, null, null)
    else
        napi_win.napi_get_cb_info(env, info, &count, args.ptr, null, null);
    return if (status == 0) @min(count, args.len) else 0;
}

fn getString(env: NapiEnv, value: NapiValue, buf: []u8) ?usize {
    var length: usize = 0;
    const status = if (builtin.os.tag == .windows)
        (napi_win.p_get_string orelse return null)(env, value, buf.ptr, buf.len, &length)
    else
        napi_win.napi_get_value_string_utf8(env, value, buf.ptr, buf.len, &length);
    return if (status == 0 and length < buf.len) length else null;
}

fn getInt32(env: NapiEnv, value: NapiValue) ?i32 {
    var result: i32 = 0;
    const status = if (builtin.os.tag == .windows)
        (napi_win.p_get_int32 orelse return null)(env, value, &result)
    else
        napi_win.napi_get_value_int32(env, value, &result);
    return if (status == 0) result else null;
}

fn newInt32(env: NapiEnv, value: i32) NapiValue {
    var result: NapiValue = null;
    if (builtin.os.tag == .windows) {
        _ = (napi_win.p_create_int32 orelse return null)(env, value, &result);
    } else {
        _ = napi_win.napi_create_int32(env, value, &result);
    }
    return result;
}

fn newBigintUint64(env: NapiEnv, value: u64) NapiValue {
    var result: NapiValue = null;
    if (builtin.os.tag == .windows) {
        _ = (napi_win.p_create_bigint_uint64 orelse return null)(env, value, &result);
    } else {
        _ = napi_win.napi_create_bigint_uint64(env, value, &result);
    }
    return result;
}

fn newString(env: NapiEnv, value: []const u8) NapiValue {
    var result: NapiValue = null;
    if (builtin.os.tag == .windows) {
        _ = (napi_win.p_create_string orelse return null)(env, value.ptr, value.len, &result);
    } else {
        _ = napi_win.napi_create_string_utf8(env, value.ptr, value.len, &result);
    }
    return result;
}

fn spawnCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [3]NapiValue = .{ null, null, null };
    if (getArgs(env, info, &args) != 3) return newInt32(env, os.EINVAL);
    const cols = getInt32(env, args[1]) orelse return newInt32(env, os.EINVAL);
    const rows = getInt32(env, args[2]) orelse return newInt32(env, os.EINVAL);
    var config: [32768]u8 = undefined;
    const length = getString(env, args[0], &config) orelse return newInt32(env, os.EINVAL);
    config[length] = 0;
    switch (os.spawn(config[0 .. length + 1], cols, rows)) {
        .ok => |result| return newString(env, result.slice()),
        .err => |errno| return newInt32(env, errno),
    }
}

fn resizeCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [3]NapiValue = .{ null, null, null };
    if (getArgs(env, info, &args) != 3) return newInt32(env, os.EINVAL);
    const id = getInt32(env, args[0]) orelse return newInt32(env, os.EINVAL);
    const cols = getInt32(env, args[1]) orelse return newInt32(env, os.EINVAL);
    const rows = getInt32(env, args[2]) orelse return newInt32(env, os.EINVAL);
    return newInt32(env, os.resize(id, cols, rows));
}

fn pollCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [1]NapiValue = .{null};
    if (getArgs(env, info, &args) != 1) return newBigintUint64(env, @bitCast(@as(i64, -os.EINVAL)));
    const id = getInt32(env, args[0]) orelse return newBigintUint64(env, @bitCast(@as(i64, -os.EINVAL)));
    return newBigintUint64(env, @bitCast(os.poll(id)));
}

fn signalCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [2]NapiValue = .{ null, null };
    if (getArgs(env, info, &args) != 2) return newInt32(env, os.EINVAL);
    const id = getInt32(env, args[0]) orelse return newInt32(env, os.EINVAL);
    const sig = getInt32(env, args[1]) orelse return newInt32(env, os.EINVAL);
    return newInt32(env, os.signal(id, sig));
}

fn closePtyCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [1]NapiValue = .{null};
    if (getArgs(env, info, &args) != 1) return newInt32(env, os.EINVAL);
    const id = getInt32(env, args[0]) orelse return newInt32(env, os.EINVAL);
    return newInt32(env, os.closePty(id));
}

fn closeChildCb(env: NapiEnv, info: NapiInfo) callconv(.c) NapiValue {
    var args: [1]NapiValue = .{null};
    if (getArgs(env, info, &args) != 1) return newInt32(env, os.EINVAL);
    const id = getInt32(env, args[0]) orelse return newInt32(env, os.EINVAL);
    return newInt32(env, os.closeChild(id));
}

fn addFunction(env: NapiEnv, exports: NapiValue, name: [*:0]const u8, callback: NapiCallback) bool {
    var value: NapiValue = null;
    const n_auto = std.math.maxInt(usize);
    const create_status = if (builtin.os.tag == .windows)
        (napi_win.p_create_function orelse return false)(env, name, n_auto, callback, null, &value)
    else
        napi_win.napi_create_function(env, name, n_auto, callback, null, &value);
    if (create_status != 0) return false;

    const set_status = if (builtin.os.tag == .windows)
        (napi_win.p_set_named_property orelse return false)(env, exports, name, value)
    else
        napi_win.napi_set_named_property(env, exports, name, value);
    return set_status == 0;
}

export fn napi_register_module_v1(env: NapiEnv, exports: NapiValue) callconv(.c) NapiValue {
    if (builtin.os.tag == .windows) {
        if (!napi_win.load()) return null;
    }
    const ok = addFunction(env, exports, "spawn", spawnCb) and
        addFunction(env, exports, "resize", resizeCb) and
        addFunction(env, exports, "poll", pollCb) and
        addFunction(env, exports, "signal", signalCb) and
        addFunction(env, exports, "closePty", closePtyCb) and
        addFunction(env, exports, "closeChild", closeChildCb);
    return if (ok) exports else null;
}

comptime {
    _ = os;
}
