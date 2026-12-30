//! Freestanding JavaScript / TypeScript execution runtime (`JsRuntime`) over
//! the Hourglass Managed Heap (`GcHeap`), `AtomTable`, `ShapeTable`, and
//! SSA Runtime Kernel (`SrkFunc`). Zero relocations.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const value_mod = @import("../../core/value.zig");
const func_mod = @import("../../srk/func.zig");
const wire_mod = @import("../../srk/wire.zig");
const gc_heap_mod = @import("../../mem/gc_heap.zig");
const frame_mod = @import("../../interp/frame.zig");
const despatch = @import("../../interp/despatch.zig");
const atom_mod = @import("atom.zig");
const lex_mod = @import("lexer.zig");
const shape_mod = @import("shape.zig");
const parser_mod = @import("parser.zig");
const host_ops = @import("host_ops.zig");
const regex_mod = @import("regex.zig");

const DynVal = value_mod.DynVal;
const GcRef = value_mod.GcRef;
const JsObject = shape_mod.JsObject;
const JsString = shape_mod.JsString;
const JsArray = shape_mod.JsArray;
const JsBuffer = shape_mod.JsBuffer;
const JsClosure = shape_mod.JsClosure;
const JsNativeFn = shape_mod.JsNativeFn;
const JsPromise = shape_mod.JsPromise;
const JsMap = shape_mod.JsMap;
const JsSet = shape_mod.JsSet;
const JsRegExp = shape_mod.JsRegExp;
const JsSymbol = shape_mod.JsSymbol;
const JsBigInt = shape_mod.JsBigInt;
const JsTypedView = shape_mod.JsTypedView;
const JsAccessor = shape_mod.JsAccessor;
const JsProxy = shape_mod.JsProxy;
const JsHostOp = host_ops.JsHostOp;

pub const TryHandler = struct {
    fiber: ?*frame_mod.Fiber = null,
    frame_depth: u32,
    catch_blk_idx: u32,
    saved_env: GcRef,
};

pub const Microtask = struct {
    cb: DynVal,
    arg: DynVal,
};

pub const NativeCallFn = *const fn (
    ctx: ?*anyopaque,
    rt: *JsRuntime,
    native_id: u32,
    this_val: DynVal,
    args: []const DynVal,
    out_val: *DynVal,
) despatch.HostCallOutcome;

pub const OutputWriteFn = *const fn (ctx: ?*anyopaque, is_stderr: bool, data: []const u8) void;

fn freestandingTrunc(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    if (x >= 4503599627370496.0 or x <= -4503599627370496.0) return x;
    const iv: i64 = @intFromFloat(x);
    return @floatFromInt(iv);
}

pub fn freestandingFloor(x: f64) f64 {
    const t = freestandingTrunc(x);
    return if (x < t) t - 1.0 else t;
}

fn freestandingCeil(x: f64) f64 {
    const t = freestandingTrunc(x);
    return if (x > t) t + 1.0 else t;
}

fn freestandingRound(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    return freestandingFloor(x + 0.5);
}

fn freestandingFmod(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b) or b == 0.0 or std.math.isInf(a)) return std.math.nan(f64);
    if (std.math.isInf(b)) return a;
    return a - freestandingTrunc(a / b) * b;
}

fn freestandingExp(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    if (x > 709.782712893384) return std.math.inf(f64);
    if (x < -745.1332191019412) return 0.0;
    return std.math.expm1(x) + 1.0;
}

fn freestandingLn(x: f64) f64 {
    if (std.math.isNan(x) or x < 0.0) return std.math.nan(f64);
    if (x == 0.0) return -std.math.inf(f64);
    if (std.math.isInf(x)) return std.math.inf(f64);
    const fr = std.math.frexp(x);
    return std.math.log1p(fr.significand - 1.0) + @as(f64, @floatFromInt(fr.exponent)) * std.math.ln2;
}

fn freestandingSinCos(x_in: f64) struct { s: f64, c: f64 } {
    if (std.math.isNan(x_in) or std.math.isInf(x_in)) return .{ .s = std.math.nan(f64), .c = std.math.nan(f64) };
    const half_pi = std.math.pi * 0.5;
    const q_f = freestandingRound(x_in / half_pi);
    const r = x_in - q_f * half_pi;
    const r2 = r * r;
    // Minimax / Taylor polynomials on [-pi/4, pi/4]
    const s_r = r * (1.0 + r2 * (-1.0 / 6.0 + r2 * (1.0 / 120.0 + r2 * (-1.0 / 5040.0 + r2 * (1.0 / 362880.0 + r2 * (-1.0 / 39916800.0))))));
    const c_r = 1.0 + r2 * (-0.5 + r2 * (1.0 / 24.0 + r2 * (-1.0 / 720.0 + r2 * (1.0 / 40320.0 + r2 * (-1.0 / 3628800.0)))));
    const q: i64 = @intFromFloat(freestandingFmod(q_f, 4.0));
    const qm: u2 = @intCast(@mod(q, 4));
    return switch (qm) {
        0 => .{ .s = s_r, .c = c_r },
        1 => .{ .s = c_r, .c = -s_r },
        2 => .{ .s = -s_r, .c = -c_r },
        3 => .{ .s = -c_r, .c = s_r },
    };
}

fn freestandingPow(base: f64, exp: f64) f64 {
    if (exp == 0.0) return 1.0;
    if (std.math.isNan(base) or std.math.isNan(exp)) return std.math.nan(f64);
    if (base == 1.0 and !std.math.isInf(exp)) return 1.0;
    if (base == -1.0 and std.math.isInf(exp)) return std.math.nan(f64);
    const tr = freestandingTrunc(exp);
    const exp_is_int = (tr == exp);
    if (std.math.isInf(exp)) {
        const ab = @abs(base);
        if (ab == 1.0) return std.math.nan(f64);
        if (exp > 0.0) return if (ab > 1.0) std.math.inf(f64) else 0.0;
        return if (ab > 1.0) 0.0 else std.math.inf(f64);
    }
    if (exp_is_int and tr >= -1024.0 and tr <= 1024.0) {
        var e: i64 = @intFromFloat(tr);
        var b = base;
        if (e < 0) {
            b = 1.0 / b;
            e = -e;
        }
        var acc: f64 = 1.0;
        var ue: u64 = @intCast(e);
        while (ue > 0) : (ue >>= 1) {
            if ((ue & 1) != 0) acc *= b;
            b *= b;
        }
        return acc;
    }
    if (base == 0.0) return if (exp > 0.0) 0.0 else std.math.inf(f64);
    if (base < 0.0) {
        if (!exp_is_int) return std.math.nan(f64);
        const odd = (freestandingFmod(@abs(tr), 2.0) == 1.0);
        const mag = freestandingExp(exp * freestandingLn(-base));
        return if (odd) -mag else mag;
    }
    return freestandingExp(exp * freestandingLn(base));
}

fn daysFromCivil(y_in: i64, m_in: i64, d_in: i64) i64 {
    const y = y_in - @as(i64, if (m_in <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const mp: i64 = if (m_in > 2) m_in - 3 else m_in + 9; // [0, 11]
    const doy = @divFloor(153 * mp + 2, 5) + d_in - 1; // [0, 365]
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; // [0, 146096]
    return era * 146097 + doe - 719468;
}

const CivilDate = struct {
    year: i64,
    month: i64, // 1..12
    day: i64,   // 1..31
    weekday: i64, // 0=Sun..6=Sat
};

fn civilFromDays(z_in: i64) CivilDate {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const year = y + @as(i64, if (m <= 2) 1 else 0);
    const wd = @mod(z_in + 4, 7);
    return .{ .year = year, .month = m, .day = d, .weekday = wd };
}

const DateParts = struct {
    year: i64,
    month: i64,
    day: i64,
    weekday: i64,
    hour: i64,
    minute: i64,
    second: i64,
    ms: i64,
};

fn decomposeMsUtc(ms_f: f64) ?DateParts {
    if (std.math.isNan(ms_f) or std.math.isInf(ms_f)) return null;
    if (@abs(ms_f) > 8.64e15) return null;
    const total_ms: i64 = @intFromFloat(freestandingTrunc(ms_f));
    const days = @divFloor(total_ms, 86_400_000);
    const rem_ms = total_ms - days * 86_400_000;
    const cd = civilFromDays(days);
    const hour = @divFloor(rem_ms, 3_600_000);
    const rem1 = rem_ms - hour * 3_600_000;
    const minute = @divFloor(rem1, 60_000);
    const rem2 = rem1 - minute * 60_000;
    const second = @divFloor(rem2, 1_000);
    const ms = rem2 - second * 1_000;
    return .{
        .year = cd.year,
        .month = cd.month,
        .day = cd.day,
        .weekday = cd.weekday,
        .hour = hour,
        .minute = minute,
        .second = second,
        .ms = ms,
    };
}

fn writePadDec(buf: []u8, pos: *usize, val: i64, width: usize) void {
    var v: u64 = if (val < 0) @intCast(-val) else @intCast(val);
    var tmp: [20]u8 = undefined;
    var n: usize = 0;
    while (n < width or v > 0) : (v /= 10) {
        tmp[n] = @as(u8, @intCast(v % 10)) + '0';
        n += 1;
        if (n >= tmp.len) break;
    }
    while (n > 0 and pos.* < buf.len) {
        n -= 1;
        buf[pos.*] = tmp[n];
        pos.* += 1;
    }
}

fn formatIsoDate(ms_f: f64, buf: []u8) ?[]const u8 {
    const p = decomposeMsUtc(ms_f) orelse return null;
    var pos: usize = 0;
    if (p.year < 0 or p.year > 9999) {
        buf[pos] = if (p.year < 0) '-' else '+';
        pos += 1;
        writePadDec(buf, &pos, p.year, 6);
    } else {
        writePadDec(buf, &pos, p.year, 4);
    }
    buf[pos] = '-'; pos += 1;
    writePadDec(buf, &pos, p.month, 2);
    buf[pos] = '-'; pos += 1;
    writePadDec(buf, &pos, p.day, 2);
    buf[pos] = 'T'; pos += 1;
    writePadDec(buf, &pos, p.hour, 2);
    buf[pos] = ':'; pos += 1;
    writePadDec(buf, &pos, p.minute, 2);
    buf[pos] = ':'; pos += 1;
    writePadDec(buf, &pos, p.second, 2);
    buf[pos] = '.'; pos += 1;
    writePadDec(buf, &pos, p.ms, 3);
    buf[pos] = 'Z'; pos += 1;
    return buf[0..pos];
}

fn parseDecPrefix(s: []const u8, pos: *usize, max_digits: usize) ?i64 {
    var val: i64 = 0;
    var count: usize = 0;
    while (pos.* < s.len and count < max_digits and s[pos.*] >= '0' and s[pos.*] <= '9') {
        val = val * 10 + (s[pos.*] - '0');
        pos.* += 1;
        count += 1;
    }
    if (count == 0) return null;
    return val;
}

fn parseIsoDate(raw: []const u8) f64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return std.math.nan(f64);
    var pos: usize = 0;
    var neg_year = false;
    if (s[pos] == '-' or s[pos] == '+') {
        neg_year = (s[pos] == '-');
        pos += 1;
    }
    const year_mag = parseDecPrefix(s, &pos, 6) orelse return std.math.nan(f64);
    const year = if (neg_year) -year_mag else year_mag;
    var month: i64 = 1;
    var day: i64 = 1;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var ms: i64 = 0;
    var tz_offset_min: i64 = 0;
    if (pos < s.len and s[pos] == '-') {
        pos += 1;
        month = parseDecPrefix(s, &pos, 2) orelse return std.math.nan(f64);
        if (pos < s.len and s[pos] == '-') {
            pos += 1;
            day = parseDecPrefix(s, &pos, 2) orelse return std.math.nan(f64);
        }
    }
    if (pos < s.len and (s[pos] == 'T' or s[pos] == 't' or s[pos] == ' ')) {
        pos += 1;
        hour = parseDecPrefix(s, &pos, 2) orelse return std.math.nan(f64);
        if (pos < s.len and s[pos] == ':') {
            pos += 1;
            minute = parseDecPrefix(s, &pos, 2) orelse return std.math.nan(f64);
            if (pos < s.len and s[pos] == ':') {
                pos += 1;
                second = parseDecPrefix(s, &pos, 2) orelse return std.math.nan(f64);
                if (pos < s.len and s[pos] == '.') {
                    pos += 1;
                    var scale: i64 = 100;
                    while (pos < s.len and s[pos] >= '0' and s[pos] <= '9') {
                        if (scale > 0) {
                            ms += (s[pos] - '0') * scale;
                            scale = @divTrunc(scale, 10);
                        }
                        pos += 1;
                    }
                }
            }
        }
    }
    if (pos < s.len) {
        if (s[pos] == 'Z' or s[pos] == 'z') {
            pos += 1;
        } else if (s[pos] == '+' or s[pos] == '-') {
            const sign: i64 = if (s[pos] == '-') -1 else 1;
            pos += 1;
            const tzh = parseDecPrefix(s, &pos, 2) orelse 0;
            var tzm: i64 = 0;
            if (pos < s.len and s[pos] == ':') {
                pos += 1;
                tzm = parseDecPrefix(s, &pos, 2) orelse 0;
            }
            tz_offset_min = sign * (tzh * 60 + tzm);
        }
    }
    if (month < 1 or month > 12 or day < 1 or day > 31) return std.math.nan(f64);
    const total_days = daysFromCivil(year, month, day);
    const total_ms = total_days * 86_400_000 + hour * 3_600_000 + minute * 60_000 + second * 1_000 + ms - tz_offset_min * 60_000;
    return @floatFromInt(total_ms);
}

fn parseIntPrefix(raw: []const u8, radix_in: i32) f64 {
    var s = std.mem.trimStart(u8, raw, " \t\r\n");
    if (s.len == 0) return std.math.nan(f64);
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        s = s[1..];
    } else if (s[0] == '+') {
        s = s[1..];
    }
    var radix: i32 = radix_in;
    var strip_hex = true;
    if (radix != 0) {
        if (radix < 2 or radix > 36) return std.math.nan(f64);
        if (radix != 16) strip_hex = false;
    } else {
        radix = 10;
    }
    if (strip_hex and s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        s = s[2..];
        radix = 16;
    }
    const base_u: u8 = @intCast(radix);
    var acc: f64 = 0.0;
    var digits: usize = 0;
    for (s) |ch| {
        const d: u8 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (ch >= 'a' and ch <= 'z')
            ch - 'a' + 10
        else if (ch >= 'A' and ch <= 'Z')
            ch - 'A' + 10
        else
            break;
        if (d >= base_u) break;
        acc = acc * @as(f64, @floatFromInt(base_u)) + @as(f64, @floatFromInt(d));
        digits += 1;
    }
    if (digits == 0) return std.math.nan(f64);
    return if (neg) -acc else acc;
}

fn parseFloatPrefix(raw: []const u8) f64 {
    const s = std.mem.trimStart(u8, raw, " \t\r\n");
    if (s.len == 0) return std.math.nan(f64);
    if (std.mem.startsWith(u8, s, "Infinity") or std.mem.startsWith(u8, s, "+Infinity")) return std.math.inf(f64);
    if (std.mem.startsWith(u8, s, "-Infinity")) return -std.math.inf(f64);
    var end: usize = 0;
    if (s[end] == '-' or s[end] == '+') end += 1;
    var saw_digit = false;
    while (end < s.len and s[end] >= '0' and s[end] <= '9') : (end += 1) saw_digit = true;
    if (end < s.len and s[end] == '.') {
        end += 1;
        while (end < s.len and s[end] >= '0' and s[end] <= '9') : (end += 1) saw_digit = true;
    }
    if (!saw_digit) return std.math.nan(f64);
    if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
        const exp_start = end;
        end += 1;
        if (end < s.len and (s[end] == '+' or s[end] == '-')) end += 1;
        var saw_exp = false;
        while (end < s.len and s[end] >= '0' and s[end] <= '9') : (end += 1) saw_exp = true;
        if (!saw_exp) end = exp_start;
    }
    return lex_mod.parseFloatFreestanding(s[0..end]) orelse std.math.nan(f64);
}

fn formatI64Freestanding(v: i64, buf: []u8) []const u8 {
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    const neg = v < 0;
    var u: u64 = if (neg) @as(u64, @intCast(-(v + 1))) + 1 else @intCast(v);
    if (u == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    while (u > 0) : (u /= 10) {
        tmp[n] = @as(u8, @intCast(u % 10)) + '0';
        n += 1;
    }
    var o: usize = 0;
    if (neg) {
        buf[o] = '-';
        o += 1;
    }
    while (n > 0) {
        n -= 1;
        buf[o] = tmp[n];
        o += 1;
    }
    return buf[0..o];
}

fn formatF64Freestanding(fv: f64, buf: []u8) []const u8 {
    if (fv == 0.0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var x = fv;
    var o: usize = 0;
    if (x < 0.0) {
        buf[o] = '-';
        o += 1;
        x = -x;
    }
    // Use scientific notation for very large (>= 1e21) or very small (< 1e-6) magnitudes.
    if (x >= 1e21 or x < 1e-6) {
        var exp10: i32 = 0;
        while (x >= 10.0) : (exp10 += 1) x /= 10.0;
        while (x < 1.0) : (exp10 -= 1) x *= 10.0;
        const lead: u8 = @intFromFloat(@min(9.0, freestandingFloor(x + 1e-15)));
        buf[o] = lead + '0';
        o += 1;
        var frac = x - @as(f64, @floatFromInt(lead));
        if (frac > 1e-14) {
            buf[o] = '.';
            o += 1;
            var d: usize = 0;
            var last_nz = o;
            while (d < 15 and o + 8 < buf.len) : (d += 1) {
                frac *= 10.0;
                const digit: u8 = @intFromFloat(@min(9.0, @max(0.0, freestandingFloor(frac + 1e-15))));
                frac -= @floatFromInt(digit);
                buf[o] = digit + '0';
                o += 1;
                if (digit != 0) last_nz = o;
            }
            o = last_nz;
        }
        buf[o] = 'e';
        o += 1;
        if (exp10 >= 0) {
            buf[o] = '+';
            o += 1;
        }
        const es = formatI64Freestanding(exp10, buf[o..]);
        o += es.len;
        return buf[0..o];
    }
    const int_part_f = freestandingTrunc(x);
    if (int_part_f <= 9007199254740991.0) {
        const ip: i64 = @intFromFloat(int_part_f);
        const s = formatI64Freestanding(ip, buf[o..]);
        o += s.len;
        var frac = x - int_part_f;
        if (frac > 1e-12) {
            buf[o] = '.';
            o += 1;
            var d: usize = 0;
            var last_nz = o;
            while (d < 12 and o < buf.len) : (d += 1) {
                frac *= 10.0;
                const digit: u8 = @intFromFloat(@min(9.0, @max(0.0, freestandingFloor(frac + 1e-15))));
                frac -= @floatFromInt(digit);
                buf[o] = digit + '0';
                o += 1;
                if (digit != 0) last_nz = o;
            }
            o = last_nz;
        }
        return buf[0..o];
    }
    // Exact integer digits for 2^53 <= int_part_f < 1e21.
    var tmp: [32]u8 = undefined;
    var n: usize = 0;
    var q = int_part_f;
    while (q >= 1.0 and n < tmp.len) {
        const rem_f = freestandingFmod(q, 10.0);
        const dig: u8 = @intFromFloat(@min(9.0, @max(0.0, freestandingRound(rem_f))));
        tmp[n] = dig + '0';
        n += 1;
        q = freestandingFloor(q / 10.0);
    }
    while (n > 0 and o < buf.len) {
        n -= 1;
        buf[o] = tmp[n];
        o += 1;
    }
    return buf[0..o];
}

pub const JsRuntime = struct {
    arena: *arena_mod.PalArena,
    heap: gc_heap_mod.GcHeap,
    atoms: atom_mod.AtomTable,
    shapes: shape_mod.ShapeTable,
    global_obj: GcRef = GcRef.null_ref,
    cur_env: GcRef = GcRef.null_ref,
    funcs: arena_mod.PalVec(*func_mod.SrkFunc) = .{},
    try_stack: arena_mod.PalVec(TryHandler) = .{},
    microtasks: arena_mod.PalVec(Microtask) = .{},
    active_fiber: ?*frame_mod.Fiber = null,
    active_env: ?*despatch.InterpEnv = null,
    native_ctx: ?*anyopaque = null,
    native_fn: ?NativeCallFn = null,
    output_ctx: ?*anyopaque = null,
    output_fn: ?OutputWriteFn = null,
    last_exception: DynVal = DynVal.undefined_val,
    has_exception: bool = false,
    array_proto: GcRef = GcRef.null_ref,
    map_proto: GcRef = GcRef.null_ref,
    set_proto: GcRef = GcRef.null_ref,
    uint8_proto: GcRef = GcRef.null_ref,
    error_proto: GcRef = GcRef.null_ref,
    object_proto: GcRef = GcRef.null_ref,
    promise_proto: GcRef = GcRef.null_ref,
    date_proto: GcRef = GcRef.null_ref,
    cur_call_args: []const DynVal = &.{},
    cur_callee: DynVal = DynVal.undefined_val,
    last_derived_this: DynVal = DynVal.undefined_val,
    next_sym_id: i32 = 10,
    sym_iterator: GcRef = GcRef.null_ref,
    sym_async_iterator: GcRef = GcRef.null_ref,
    sym_to_primitive: GcRef = GcRef.null_ref,
    sym_to_string_tag: GcRef = GcRef.null_ref,
    sym_registry: arena_mod.PalVec(GcRef) = .{},
    awaiting_promise: GcRef = GcRef.null_ref,
    gen_states: arena_mod.PalVec(*GenState) = .{},
    active_gen: ?*GenState = null,
    async_states: arena_mod.PalVec(*AsyncState) = .{},
    suspended_async_ids: arena_mod.PalVec(i32) = .{},
    allow_stackless_push: bool = false,
    rng_state: u64 = 0x9E37_79B9_7F4A_7C15,
    now_ms_ctx: ?*anyopaque = null,
    now_ms_fn: ?*const fn (?*anyopaque) f64 = null,

    fn currentTimeMs(self: *const JsRuntime) f64 {
        if (self.now_ms_fn) |f| return f(self.now_ms_ctx);
        return 0.0;
    }

    pub const PromiseReactInfo = struct {
        next_p: GcRef,
        cb: DynVal,
        is_fulfill: bool,
        is_finally: bool,
    };

    pub fn unpackPromiseReact(self: *const JsRuntime, fn_val: DynVal) ?PromiseReactInfo {
        const ref = fn_val.asGcRef() orelse return null;
        const nid = JsNativeFn.nativeId(&self.heap, ref) orelse return null;
        if (nid != NATIVE_PROMISE_REACT) return null;
        const slots = JsObject.slotSlice(&self.heap, ref) orelse return null;
        const info = slots[1].asGcRef() orelse return null;
        const next_p = JsArray.getElem(&self.heap, info, 0).asGcRef() orelse return null;
        return .{
            .next_p = next_p,
            .cb = JsArray.getElem(&self.heap, info, 1),
            .is_fulfill = self.isTruthy(JsArray.getElem(&self.heap, info, 2)),
            .is_finally = self.isTruthy(JsArray.getElem(&self.heap, info, 3)),
        };
    }

    pub fn finishPromiseReaction(
        self: *JsRuntime,
        next_p: GcRef,
        is_fulfill: bool,
        is_finally: bool,
        orig_val: DynVal,
        threw: bool,
        res_val: DynVal,
    ) void {
        if (threw) {
            self.settlePromiseAndQueue(next_p, false, res_val);
        } else if (is_finally) {
            self.settlePromiseAndQueue(next_p, is_fulfill, orig_val);
        } else if (res_val.asGcRef()) |cr| {
            if (JsPromise.isPromise(&self.heap, cr)) {
                const cst = JsPromise.state(&self.heap, cr);
                if (cst == JsPromise.STATE_FULFILLED) {
                    self.settlePromiseAndQueue(next_p, true, JsPromise.value(&self.heap, cr));
                } else if (cst == JsPromise.STATE_REJECTED) {
                    self.settlePromiseAndQueue(next_p, false, JsPromise.value(&self.heap, cr));
                } else {
                    const f_i = JsArray.alloc(&self.heap, 4) orelse return;
                    _ = JsArray.push(&self.heap, self.arena, f_i, DynVal.fromGcRef(next_p));
                    _ = JsArray.push(&self.heap, self.arena, f_i, DynVal.undefined_val);
                    _ = JsArray.push(&self.heap, self.arena, f_i, DynVal.true_val);
                    _ = JsArray.push(&self.heap, self.arena, f_i, DynVal.false_val);
                    const r_i = JsArray.alloc(&self.heap, 4) orelse return;
                    _ = JsArray.push(&self.heap, self.arena, r_i, DynVal.fromGcRef(next_p));
                    _ = JsArray.push(&self.heap, self.arena, r_i, DynVal.undefined_val);
                    _ = JsArray.push(&self.heap, self.arena, r_i, DynVal.false_val);
                    _ = JsArray.push(&self.heap, self.arena, r_i, DynVal.false_val);
                    if (JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_REACT, DynVal.fromGcRef(f_i))) |fr| {
                        if (JsObject.slotSlice(&self.heap, cr)) |sl| {
                            if (sl[2].asGcRef()) |fa| _ = JsArray.push(&self.heap, self.arena, fa, DynVal.fromGcRef(fr));
                        }
                    }
                    if (JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_REACT, DynVal.fromGcRef(r_i))) |rr| {
                        if (JsObject.slotSlice(&self.heap, cr)) |sl| {
                            if (sl[3].asGcRef()) |ra| _ = JsArray.push(&self.heap, self.arena, ra, DynVal.fromGcRef(rr));
                        }
                    }
                }
            } else {
                self.settlePromiseAndQueue(next_p, true, res_val);
            }
        } else {
            self.settlePromiseAndQueue(next_p, true, res_val);
        }
    }

    pub fn hasSuspendedAsync(self: *const JsRuntime) bool {
        return self.suspended_async_ids.items.len > 0;
    }

    const JsCallScope = struct {
        prev_env: GcRef,
        prev_callee: DynVal,
        prev_args: []const DynVal,
        args_copy: []DynVal = &.{},
        new_instance: DynVal = DynVal.undefined_val,
        prev_derived_this: DynVal = DynVal.undefined_val,
        is_new: bool = false,
        override_ret: ?DynVal = null,
    };

    pub fn onFramePop(ctx: ?*anyopaque, ud: usize, ret_val: *u64) void {
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const scope: *JsCallScope = @ptrFromInt(ud);
        if (scope.override_ret) |ov| {
            ret_val.* = ov.bits;
        } else if (scope.is_new) {
            const rv: DynVal = .{ .bits = ret_val.* };
            if (!rv.isNonNullGcRef()) {
                ret_val.* = if (self.last_derived_this.isNonNullGcRef())
                    self.last_derived_this.bits
                else
                    scope.new_instance.bits;
            }
            self.last_derived_this = scope.prev_derived_this;
        }
        self.cur_env = scope.prev_env;
        self.cur_callee = scope.prev_callee;
        self.cur_call_args = scope.prev_args;
        if (scope.args_copy.len > 0) self.arena.freeSlice(scope.args_copy);
        self.arena.destroy(scope);
    }

    const AsyncState = struct {
        fiber: frame_mod.Fiber = .{},
        env_ref: GcRef = GcRef.null_ref,
        callee_val: DynVal = DynVal.undefined_val,
        result_promise: GcRef = GcRef.null_ref,
        done: bool = false,
        init_args: [32]DynVal = @splat(DynVal.undefined_val),
        init_argc: usize = 0,
    };

    const GenState = struct {
        fiber: frame_mod.Fiber = .{},
        env_ref: GcRef = GcRef.null_ref,
        callee_val: DynVal = DynVal.undefined_val,
        is_async: bool = false,
        started: bool = false,
        done: bool = false,
        yielded_val: DynVal = DynVal.undefined_val,
        did_yield: bool = false,
        func_id: u32 = 0,
        this_val: DynVal = DynVal.undefined_val,
        init_args: [32]DynVal = @splat(DynVal.undefined_val),
        init_argc: usize = 0,
    };

    // Reserved builtin native IDs (0..99); external Node host uses >= 100.
    const NATIVE_CONSOLE_LOG: u32 = 1;
    const NATIVE_CONSOLE_ERROR: u32 = 2;
    const NATIVE_OBJECT_KEYS: u32 = 3;
    const NATIVE_OBJECT_ASSIGN: u32 = 4;
    const NATIVE_OBJECT_CREATE: u32 = 5;
    const NATIVE_ARRAY_IS_ARRAY: u32 = 6;
    const NATIVE_JSON_STRINGIFY: u32 = 7;
    const NATIVE_JSON_PARSE: u32 = 8;
    const NATIVE_MATH_FLOOR: u32 = 9;
    const NATIVE_MATH_CEIL: u32 = 10;
    const NATIVE_MATH_ROUND: u32 = 11;
    const NATIVE_MATH_ABS: u32 = 12;
    const NATIVE_MATH_MIN: u32 = 13;
    const NATIVE_MATH_MAX: u32 = 14;
    const NATIVE_MATH_SQRT: u32 = 15;
    const NATIVE_PARSE_INT: u32 = 16;
    const NATIVE_STRING_CTOR: u32 = 17;
    const NATIVE_NUMBER_CTOR: u32 = 18;
    const NATIVE_BOOLEAN_CTOR: u32 = 19;
    const NATIVE_ERROR_CTOR: u32 = 20;
    const NATIVE_BUFFER_FROM: u32 = 21;
    const NATIVE_BUFFER_ALLOC: u32 = 22;
    const NATIVE_BUFFER_IS_BUFFER: u32 = 23;
    const NATIVE_BUFFER_CONCAT: u32 = 24;
    const NATIVE_EVAL: u32 = 25;
    const NATIVE_PROMISE_CTOR: u32 = 26;
    const NATIVE_PROMISE_RESOLVE: u32 = 27;
    const NATIVE_PROMISE_REJECT: u32 = 28;
    const NATIVE_PROMISE_SETTLE_FULFILL: u32 = 29;
    const NATIVE_PROMISE_SETTLE_REJECT: u32 = 30;
    const NATIVE_MAP_CTOR: u32 = 31;
    const NATIVE_SET_CTOR: u32 = 32;
    const NATIVE_OBJECT_VALUES: u32 = 33;
    const NATIVE_OBJECT_ENTRIES: u32 = 34;
    const NATIVE_OBJECT_IS: u32 = 35;
    const NATIVE_IS_NAN: u32 = 36;
    const NATIVE_PARSE_FLOAT: u32 = 37;
    const NATIVE_BUFFER_BYTE_LENGTH: u32 = 38;
    const NATIVE_UINT8ARRAY_CTOR: u32 = 39;
    const NATIVE_SYMBOL_CTOR: u32 = 40;
    const NATIVE_SYMBOL_FOR: u32 = 41;
    const NATIVE_OBJECT_CTOR: u32 = 42;
    const NATIVE_OBJECT_DEFINE_PROP: u32 = 43;
    const NATIVE_OBJECT_GET_OWN_DESC: u32 = 44;
    const NATIVE_OBJECT_GET_OWN_NAMES: u32 = 45;
    const NATIVE_OBJECT_GET_OWN_SYMS: u32 = 46;
    const NATIVE_OBJECT_GET_PROTO: u32 = 47;
    const NATIVE_OBJECT_SET_PROTO: u32 = 48;
    const NATIVE_OBJECT_HAS_OWN: u32 = 49;
    const NATIVE_OBJECT_FREEZE: u32 = 50;
    const NATIVE_OBJECT_FROM_ENTRIES: u32 = 51;
    const NATIVE_REFLECT_OWN_KEYS: u32 = 52;
    const NATIVE_ARRAY_CTOR: u32 = 53;
    const NATIVE_ARRAY_FROM: u32 = 54;
    const NATIVE_ARRAY_OF: u32 = 55;
    const NATIVE_STRING_FROM_CHAR_CODE: u32 = 56;
    const NATIVE_STRING_FROM_CODE_POINT: u32 = 57;
    const NATIVE_NUMBER_IS_FINITE: u32 = 58;
    const NATIVE_NUMBER_IS_INTEGER: u32 = 59;
    const NATIVE_BIGINT_CTOR: u32 = 60;
    const NATIVE_REGEXP_CTOR: u32 = 61;
    const NATIVE_ARRAYBUFFER_CTOR: u32 = 62;
    const NATIVE_ARRAYBUFFER_IS_VIEW: u32 = 63;
    const NATIVE_DATAVIEW_CTOR: u32 = 64;
    const NATIVE_FUNCTION_CTOR: u32 = 65;
    const NATIVE_DATE_CTOR: u32 = 66;
    const NATIVE_DATE_NOW: u32 = 67;
    const NATIVE_PROMISE_ALL: u32 = 68;
    const NATIVE_ENCODE_URI_COMP: u32 = 69;
    const NATIVE_DECODE_URI_COMP: u32 = 70;
    const NATIVE_QUEUE_MICROTASK: u32 = 71;
    const NATIVE_MATH_POW: u32 = 72;
    const NATIVE_MATH_TRUNC: u32 = 73;
    const NATIVE_MATH_RANDOM: u32 = 74;
    const NATIVE_MATH_SIGN: u32 = 75;
    const NATIVE_OBJ_PROTO_HAS_OWN: u32 = 76;
    const NATIVE_OBJ_PROTO_TO_STRING: u32 = 77;
    const NATIVE_BOUND_FN: u32 = 78;
    const NATIVE_TYPE_ERROR_CTOR: u32 = 79;
    const NATIVE_RANGE_ERROR_CTOR: u32 = 80;
    const NATIVE_SYNTAX_ERROR_CTOR: u32 = 81;
    const NATIVE_REF_ERROR_CTOR: u32 = 82;
    const NATIVE_IS_FINITE: u32 = 83;
    const NATIVE_GEN_NEXT: u32 = 84;
    const NATIVE_ITER_SELF: u32 = 85;
    const NATIVE_GEN_RETURN: u32 = 86;
    const NATIVE_GEN_THROW: u32 = 87;
    const NATIVE_ASYNC_RESUME_OK: u32 = 88;
    const NATIVE_ASYNC_RESUME_ERR: u32 = 89;
    const NATIVE_PROMISE_REACT: u32 = 90;
    const NATIVE_URI_ERROR_CTOR: u32 = 91;
    const NATIVE_EVAL_ERROR_CTOR: u32 = 92;
    const NATIVE_AGGREGATE_ERROR_CTOR: u32 = 93;
    const NATIVE_DATE_PARSE: u32 = 94;
    const NATIVE_DATE_UTC: u32 = 95;
    const NATIVE_ENCODE_URI: u32 = 96;
    const NATIVE_DECODE_URI: u32 = 97;
    const NATIVE_MATH_EXT: u32 = 98;
    const NATIVE_PROXY_CTOR: u32 = 99;

    pub fn init(arena: *arena_mod.PalArena, heap_backing: arena_mod.BackingVtable, heap_bytes: usize) ?JsRuntime {
        var heap = gc_heap_mod.GcHeap.init(heap_backing, heap_bytes) orelse return null;
        const shapes = shape_mod.ShapeTable.init(arena) orelse {
            heap.deinit(arena);
            return null;
        };
        const gobj = JsObject.alloc(&heap, 32) orelse {
            var s_mut = shapes;
            s_mut.deinit();
            heap.deinit(arena);
            return null;
        };
        var rt: JsRuntime = .{
            .arena = arena,
            .heap = heap,
            .atoms = atom_mod.AtomTable.init(arena),
            .shapes = shapes,
            .global_obj = gobj,
            .cur_env = gobj,
        };
        rt.installBuiltins();
        return rt;
    }

    pub fn deinit(self: *JsRuntime) void {
        for (self.async_states.items) |as| {
            as.fiber.deinit(self.arena);
            self.arena.destroy(as);
        }
        self.async_states.deinit(self.arena);
        self.suspended_async_ids.deinit(self.arena);
        for (self.gen_states.items) |gs| {
            gs.fiber.deinit(self.arena);
            self.arena.destroy(gs);
        }
        self.gen_states.deinit(self.arena);
        self.sym_registry.deinit(self.arena);
        self.microtasks.deinit(self.arena);
        self.try_stack.deinit(self.arena);
        for (self.funcs.items) |f| {
            f.deinit(self.arena);
            self.arena.destroy(f);
        }
        self.funcs.deinit(self.arena);
        self.shapes.deinit();
        self.atoms.deinit();
        self.heap.deinit(self.arena);
    }

    pub fn setPropStr(self: *JsRuntime, obj: GcRef, name: []const u8, val: DynVal) bool {
        const a = self.atoms.intern(name) orelse return false;
        return JsObject.setProp(&self.heap, self.arena, &self.shapes, obj, a, val);
    }

    pub fn getPropStr(self: *JsRuntime, obj: GcRef, name: []const u8) DynVal {
        const a = self.atoms.intern(name) orelse return DynVal.undefined_val;
        return JsObject.getProp(&self.heap, &self.shapes, obj, a);
    }

    pub fn setGlobal(self: *JsRuntime, name: []const u8, val: DynVal) bool {
        return self.setPropStr(self.global_obj, name, val);
    }

    pub fn getGlobal(self: *JsRuntime, name: []const u8) DynVal {
        return self.getPropStr(self.global_obj, name);
    }

    pub fn makeString(self: *JsRuntime, bytes: []const u8) DynVal {
        const ref = JsString.alloc(&self.heap, bytes) orelse return DynVal.undefined_val;
        return DynVal.fromGcRef(ref);
    }

    pub fn makeNativeFn(self: *JsRuntime, native_id: u32) DynVal {
        const ref = JsNativeFn.alloc(&self.heap, native_id, DynVal.undefined_val) orelse return DynVal.undefined_val;
        return DynVal.fromGcRef(ref);
    }

    const UnpackedArgs = struct {
        inline_buf: [64]DynVal = undefined,
        heap_buf: []DynVal = &.{},
        len: usize = 0,

        fn slice(self: *const @This()) []const DynVal {
            return if (self.heap_buf.len > 0) self.heap_buf[0..self.len] else self.inline_buf[0..self.len];
        }

        fn deinit(self: *@This(), arena: *arena_mod.PalArena) void {
            if (self.heap_buf.len > 0) {
                arena.freeSlice(self.heap_buf);
                self.heap_buf = &.{};
            }
        }
    };

    fn readTypedElem(self: *JsRuntime, kind: i32, b: []const u8, idx: usize) DynVal {
        const esz: usize = JsTypedView.elemSize(kind);
        const off = idx * esz;
        if (off + esz > b.len) return DynVal.undefined_val;
        return switch (kind) {
            JsTypedView.KIND_UINT8, JsTypedView.KIND_UINT8_CLAMPED => DynVal.fromInt32(b[off]),
            JsTypedView.KIND_INT8 => DynVal.fromInt32(@as(i8, @bitCast(b[off]))),
            JsTypedView.KIND_UINT16 => DynVal.fromInt32(std.mem.readInt(u16, b[off..][0..2], .little)),
            JsTypedView.KIND_INT16 => DynVal.fromInt32(std.mem.readInt(i16, b[off..][0..2], .little)),
            JsTypedView.KIND_UINT32 => fromNumber(@floatFromInt(std.mem.readInt(u32, b[off..][0..4], .little))),
            JsTypedView.KIND_INT32 => DynVal.fromInt32(std.mem.readInt(i32, b[off..][0..4], .little)),
            JsTypedView.KIND_FLOAT32 => fromNumber(@floatCast(@as(f32, @bitCast(std.mem.readInt(u32, b[off..][0..4], .little))))),
            JsTypedView.KIND_FLOAT64 => fromNumber(@as(f64, @bitCast(std.mem.readInt(u64, b[off..][0..8], .little)))),
            JsTypedView.KIND_BIGINT64 => DynVal.fromGcRef(JsBigInt.alloc(&self.heap, std.mem.readInt(i64, b[off..][0..8], .little)) orelse GcRef.null_ref),
            JsTypedView.KIND_BIGUINT64 => DynVal.fromGcRef(JsBigInt.alloc(&self.heap, @bitCast(std.mem.readInt(u64, b[off..][0..8], .little))) orelse GcRef.null_ref),
            else => DynVal.fromInt32(b[off]),
        };
    }

    fn writeTypedElem(self: *JsRuntime, kind: i32, b: []u8, idx: usize, val: DynVal) void {
        const esz: usize = JsTypedView.elemSize(kind);
        const off = idx * esz;
        if (off + esz > b.len) return;
        switch (kind) {
            JsTypedView.KIND_UINT8 => {
                const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(val)));
                b[off] = @truncate(@as(u64, @bitCast(iv)));
            },
            JsTypedView.KIND_UINT8_CLAMPED => {
                const fv = self.toNumber(val);
                const c: u8 = if (std.math.isNan(fv) or fv <= 0.0) 0 else if (fv >= 255.0) 255 else @intFromFloat(freestandingFloor(fv + 0.5));
                b[off] = c;
            },
            JsTypedView.KIND_INT8 => {
                const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(val)));
                b[off] = @truncate(@as(u64, @bitCast(iv)));
            },
            JsTypedView.KIND_UINT16, JsTypedView.KIND_INT16 => {
                const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(val)));
                std.mem.writeInt(u16, b[off..][0..2], @truncate(@as(u64, @bitCast(iv))), .little);
            },
            JsTypedView.KIND_UINT32, JsTypedView.KIND_INT32 => {
                const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(val)));
                std.mem.writeInt(u32, b[off..][0..4], @truncate(@as(u64, @bitCast(iv))), .little);
            },
            JsTypedView.KIND_FLOAT32 => {
                const f32v: f32 = @floatCast(self.toNumber(val));
                std.mem.writeInt(u32, b[off..][0..4], @bitCast(f32v), .little);
            },
            JsTypedView.KIND_FLOAT64 => {
                const f64v: f64 = self.toNumber(val);
                std.mem.writeInt(u64, b[off..][0..8], @bitCast(f64v), .little);
            },
            JsTypedView.KIND_BIGINT64, JsTypedView.KIND_BIGUINT64 => {
                const bv: i64 = if (val.asGcRef()) |r| (JsBigInt.value(&self.heap, r) orelse @intFromFloat(freestandingTrunc(self.toNumber(val)))) else @intFromFloat(freestandingTrunc(self.toNumber(val)));
                std.mem.writeInt(i64, b[off..][0..8], bv, .little);
            },
            else => {
                const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(val)));
                b[off] = @truncate(@as(u64, @bitCast(iv)));
            },
        }
    }

    fn unpackArrayArgs(self: *JsRuntime, arr_val: DynVal) UnpackedArgs {
        var out: UnpackedArgs = .{};
        const ar = arr_val.asGcRef() orelse return out;
        if (!JsArray.isArray(&self.heap, ar)) return out;
        const n: usize = JsArray.length(&self.heap, ar);
        if (n == 0) return out;
        if (n <= out.inline_buf.len) {
            for (0..n) |i| out.inline_buf[i] = JsArray.getElem(&self.heap, ar, @intCast(i));
            out.len = n;
        } else {
            const dst = self.arena.allocSlice(DynVal, n) orelse {
                const cap = out.inline_buf.len;
                for (0..cap) |i| out.inline_buf[i] = JsArray.getElem(&self.heap, ar, @intCast(i));
                out.len = cap;
                return out;
            };
            for (0..n) |i| dst[i] = JsArray.getElem(&self.heap, ar, @intCast(i));
            out.heap_buf = dst;
            out.len = n;
        }
        return out;
    }

    const CtorFnRes = struct { fn_ref: GcRef, props: GcRef };

    fn makeCtorFnWithBound(self: *JsRuntime, native_id: u32, bound: DynVal, proto_opt: ?GcRef) ?CtorFnRes {
        const fn_ref = JsNativeFn.alloc(&self.heap, native_id, bound) orelse return null;
        const props = JsObject.alloc(&self.heap, 16) orelse return null;
        if (JsObject.slotSlice(&self.heap, fn_ref)) |slots| {
            slots[2] = DynVal.fromGcRef(props);
        }
        if (proto_opt) |pr| {
            _ = self.setPropStr(props, "prototype", DynVal.fromGcRef(pr));
        }
        return .{ .fn_ref = fn_ref, .props = props };
    }

    fn makeCtorFn(self: *JsRuntime, native_id: u32, proto_opt: ?GcRef) ?CtorFnRes {
        return self.makeCtorFnWithBound(native_id, DynVal.undefined_val, proto_opt);
    }

    fn installBuiltins(self: *JsRuntime) void {
        _ = self.setGlobal("globalThis", DynVal.fromGcRef(self.global_obj));
        _ = self.setGlobal("global", DynVal.fromGcRef(self.global_obj));
        _ = self.setGlobal("NaN", DynVal.fromFloat(std.math.nan(f64)));
        _ = self.setGlobal("Infinity", DynVal.fromFloat(std.math.inf(f64)));
        _ = self.setGlobal("parseInt", self.makeNativeFn(NATIVE_PARSE_INT));
        _ = self.setGlobal("parseFloat", self.makeNativeFn(NATIVE_PARSE_FLOAT));
        _ = self.setGlobal("isNaN", self.makeNativeFn(NATIVE_IS_NAN));
        _ = self.setGlobal("isFinite", self.makeNativeFn(NATIVE_IS_FINITE));
        _ = self.setGlobal("Boolean", self.makeNativeFn(NATIVE_BOOLEAN_CTOR));
        _ = self.setGlobal("BigInt", self.makeNativeFn(NATIVE_BIGINT_CTOR));
        _ = self.setGlobal("Proxy", self.makeNativeFn(NATIVE_PROXY_CTOR));
        _ = self.setGlobal("eval", self.makeNativeFn(NATIVE_EVAL));
        _ = self.setGlobal("encodeURIComponent", self.makeNativeFn(NATIVE_ENCODE_URI_COMP));
        _ = self.setGlobal("decodeURIComponent", self.makeNativeFn(NATIVE_DECODE_URI_COMP));
        _ = self.setGlobal("encodeURI", self.makeNativeFn(NATIVE_ENCODE_URI));
        _ = self.setGlobal("decodeURI", self.makeNativeFn(NATIVE_DECODE_URI));
        _ = self.setGlobal("queueMicrotask", self.makeNativeFn(NATIVE_QUEUE_MICROTASK));

        // Shared prototypes
        self.object_proto = JsObject.alloc(&self.heap, 8) orelse GcRef.null_ref;
        if (!self.object_proto.isNull()) {
            _ = self.setPropStr(self.object_proto, "hasOwnProperty", self.makeNativeFn(NATIVE_OBJ_PROTO_HAS_OWN));
            _ = self.setPropStr(self.object_proto, "propertyIsEnumerable", self.makeNativeFn(NATIVE_OBJ_PROTO_HAS_OWN));
            _ = self.setPropStr(self.object_proto, "toString", self.makeNativeFn(NATIVE_OBJ_PROTO_TO_STRING));
        }
        self.array_proto = JsObject.allocWithProto(&self.heap, 16, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        self.map_proto = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        self.set_proto = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        self.uint8_proto = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        self.error_proto = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;

        // Symbol + well-known symbols
        self.sym_iterator = JsSymbol.alloc(&self.heap, 1, self.makeString("Symbol.iterator")) orelse GcRef.null_ref;
        self.sym_async_iterator = JsSymbol.alloc(&self.heap, 2, self.makeString("Symbol.asyncIterator")) orelse GcRef.null_ref;
        self.sym_to_primitive = JsSymbol.alloc(&self.heap, 3, self.makeString("Symbol.toPrimitive")) orelse GcRef.null_ref;
        self.sym_to_string_tag = JsSymbol.alloc(&self.heap, 4, self.makeString("Symbol.toStringTag")) orelse GcRef.null_ref;
        _ = self.sym_registry.append(self.arena, self.sym_iterator);
        _ = self.sym_registry.append(self.arena, self.sym_async_iterator);
        _ = self.sym_registry.append(self.arena, self.sym_to_primitive);
        _ = self.sym_registry.append(self.arena, self.sym_to_string_tag);
        if (self.makeCtorFn(NATIVE_SYMBOL_CTOR, null)) |s| {
            _ = self.setPropStr(s.props, "for", self.makeNativeFn(NATIVE_SYMBOL_FOR));
            _ = self.setPropStr(s.props, "iterator", DynVal.fromGcRef(self.sym_iterator));
            _ = self.setPropStr(s.props, "asyncIterator", DynVal.fromGcRef(self.sym_async_iterator));
            _ = self.setPropStr(s.props, "toPrimitive", DynVal.fromGcRef(self.sym_to_primitive));
            _ = self.setPropStr(s.props, "toStringTag", DynVal.fromGcRef(self.sym_to_string_tag));
            _ = self.setGlobal("Symbol", DynVal.fromGcRef(s.fn_ref));
        }

        // Object
        if (self.makeCtorFn(NATIVE_OBJECT_CTOR, self.object_proto)) |o| {
            _ = self.setPropStr(o.props, "keys", self.makeNativeFn(NATIVE_OBJECT_KEYS));
            _ = self.setPropStr(o.props, "values", self.makeNativeFn(NATIVE_OBJECT_VALUES));
            _ = self.setPropStr(o.props, "entries", self.makeNativeFn(NATIVE_OBJECT_ENTRIES));
            _ = self.setPropStr(o.props, "assign", self.makeNativeFn(NATIVE_OBJECT_ASSIGN));
            _ = self.setPropStr(o.props, "create", self.makeNativeFn(NATIVE_OBJECT_CREATE));
            _ = self.setPropStr(o.props, "is", self.makeNativeFn(NATIVE_OBJECT_IS));
            _ = self.setPropStr(o.props, "defineProperty", self.makeNativeFn(NATIVE_OBJECT_DEFINE_PROP));
            _ = self.setPropStr(o.props, "getOwnPropertyDescriptor", self.makeNativeFn(NATIVE_OBJECT_GET_OWN_DESC));
            _ = self.setPropStr(o.props, "getOwnPropertyNames", self.makeNativeFn(NATIVE_OBJECT_GET_OWN_NAMES));
            _ = self.setPropStr(o.props, "getOwnPropertySymbols", self.makeNativeFn(NATIVE_OBJECT_GET_OWN_SYMS));
            _ = self.setPropStr(o.props, "getPrototypeOf", self.makeNativeFn(NATIVE_OBJECT_GET_PROTO));
            _ = self.setPropStr(o.props, "setPrototypeOf", self.makeNativeFn(NATIVE_OBJECT_SET_PROTO));
            _ = self.setPropStr(o.props, "hasOwn", self.makeNativeFn(NATIVE_OBJECT_HAS_OWN));
            _ = self.setPropStr(o.props, "freeze", self.makeNativeFn(NATIVE_OBJECT_FREEZE));
            _ = self.setPropStr(o.props, "fromEntries", self.makeNativeFn(NATIVE_OBJECT_FROM_ENTRIES));
            _ = self.setGlobal("Object", DynVal.fromGcRef(o.fn_ref));
        }

        if (JsObject.alloc(&self.heap, 4)) |refl| {
            _ = self.setPropStr(refl, "ownKeys", self.makeNativeFn(NATIVE_REFLECT_OWN_KEYS));
            _ = self.setGlobal("Reflect", DynVal.fromGcRef(refl));
        }

        // Function
        if (self.makeCtorFn(NATIVE_FUNCTION_CTOR, JsObject.alloc(&self.heap, 4))) |f| {
            _ = self.setGlobal("Function", DynVal.fromGcRef(f.fn_ref));
        }

        // Array
        if (self.makeCtorFn(NATIVE_ARRAY_CTOR, self.array_proto)) |a| {
            _ = self.setPropStr(a.props, "isArray", self.makeNativeFn(NATIVE_ARRAY_IS_ARRAY));
            _ = self.setPropStr(a.props, "from", self.makeNativeFn(NATIVE_ARRAY_FROM));
            _ = self.setPropStr(a.props, "of", self.makeNativeFn(NATIVE_ARRAY_OF));
            _ = self.setGlobal("Array", DynVal.fromGcRef(a.fn_ref));
        }

        // String
        if (self.makeCtorFn(NATIVE_STRING_CTOR, JsObject.alloc(&self.heap, 4))) |st| {
            _ = self.setPropStr(st.props, "fromCharCode", self.makeNativeFn(NATIVE_STRING_FROM_CHAR_CODE));
            _ = self.setPropStr(st.props, "fromCodePoint", self.makeNativeFn(NATIVE_STRING_FROM_CODE_POINT));
            _ = self.setGlobal("String", DynVal.fromGcRef(st.fn_ref));
        }

        // Number
        if (self.makeCtorFn(NATIVE_NUMBER_CTOR, JsObject.alloc(&self.heap, 4))) |nb| {
            if (JsNativeFn.alloc(&self.heap, NATIVE_NUMBER_IS_INTEGER, DynVal.fromInt32(2))) |is_nan_fn| {
                _ = self.setPropStr(nb.props, "isNaN", DynVal.fromGcRef(is_nan_fn));
            }
            _ = self.setPropStr(nb.props, "isFinite", self.makeNativeFn(NATIVE_NUMBER_IS_FINITE));
            if (JsNativeFn.alloc(&self.heap, NATIVE_NUMBER_IS_INTEGER, DynVal.fromInt32(0))) |is_int_fn| {
                _ = self.setPropStr(nb.props, "isInteger", DynVal.fromGcRef(is_int_fn));
            }
            if (JsNativeFn.alloc(&self.heap, NATIVE_NUMBER_IS_INTEGER, DynVal.fromInt32(1))) |is_safe_fn| {
                _ = self.setPropStr(nb.props, "isSafeInteger", DynVal.fromGcRef(is_safe_fn));
            }
            _ = self.setPropStr(nb.props, "parseInt", self.makeNativeFn(NATIVE_PARSE_INT));
            _ = self.setPropStr(nb.props, "parseFloat", self.makeNativeFn(NATIVE_PARSE_FLOAT));
            _ = self.setPropStr(nb.props, "MAX_SAFE_INTEGER", DynVal.fromFloat(9007199254740991.0));
            _ = self.setPropStr(nb.props, "MIN_SAFE_INTEGER", DynVal.fromFloat(-9007199254740991.0));
            _ = self.setGlobal("Number", DynVal.fromGcRef(nb.fn_ref));
        }

        // Error constructors
        if (self.makeCtorFn(NATIVE_ERROR_CTOR, self.error_proto)) |e| {
            _ = self.setGlobal("Error", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_TYPE_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("TypeError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_RANGE_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("RangeError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_SYNTAX_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("SyntaxError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_REF_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("ReferenceError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_URI_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("URIError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_EVAL_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("EvalError", DynVal.fromGcRef(e.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_AGGREGATE_ERROR_CTOR, JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)))) |e| {
            _ = self.setGlobal("AggregateError", DynVal.fromGcRef(e.fn_ref));
        }

        // Map, Set, RegExp, Date
        if (self.makeCtorFn(NATIVE_MAP_CTOR, self.map_proto)) |m| {
            _ = self.setGlobal("Map", DynVal.fromGcRef(m.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_SET_CTOR, self.set_proto)) |s| {
            _ = self.setGlobal("Set", DynVal.fromGcRef(s.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_REGEXP_CTOR, JsObject.alloc(&self.heap, 4))) |r| {
            _ = self.setGlobal("RegExp", DynVal.fromGcRef(r.fn_ref));
        }
        self.date_proto = JsObject.allocWithProto(&self.heap, 16, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        if (self.makeCtorFn(NATIVE_DATE_CTOR, self.date_proto)) |d| {
            _ = self.setPropStr(d.props, "now", self.makeNativeFn(NATIVE_DATE_NOW));
            _ = self.setPropStr(d.props, "parse", self.makeNativeFn(NATIVE_DATE_PARSE));
            _ = self.setPropStr(d.props, "UTC", self.makeNativeFn(NATIVE_DATE_UTC));
            _ = self.setGlobal("Date", DynVal.fromGcRef(d.fn_ref));
        }

        // ArrayBuffer, DataView, Uint8Array (and TypedArray aliases)
        if (self.makeCtorFn(NATIVE_ARRAYBUFFER_CTOR, JsObject.alloc(&self.heap, 4))) |ab| {
            _ = self.setPropStr(ab.props, "isView", self.makeNativeFn(NATIVE_ARRAYBUFFER_IS_VIEW));
            _ = self.setGlobal("ArrayBuffer", DynVal.fromGcRef(ab.fn_ref));
        }
        if (self.makeCtorFn(NATIVE_DATAVIEW_CTOR, JsObject.alloc(&self.heap, 4))) |dv| {
            _ = self.setGlobal("DataView", DynVal.fromGcRef(dv.fn_ref));
        }
        // TypedArrays (all 11 distinct view kinds)
        const ta_specs = [_]struct { name: []const u8, kind: i32 }{
            .{ .name = "Uint8Array", .kind = JsTypedView.KIND_UINT8 },
            .{ .name = "Int8Array", .kind = JsTypedView.KIND_INT8 },
            .{ .name = "Uint8ClampedArray", .kind = JsTypedView.KIND_UINT8_CLAMPED },
            .{ .name = "Uint16Array", .kind = JsTypedView.KIND_UINT16 },
            .{ .name = "Int16Array", .kind = JsTypedView.KIND_INT16 },
            .{ .name = "Uint32Array", .kind = JsTypedView.KIND_UINT32 },
            .{ .name = "Int32Array", .kind = JsTypedView.KIND_INT32 },
            .{ .name = "Float32Array", .kind = JsTypedView.KIND_FLOAT32 },
            .{ .name = "Float64Array", .kind = JsTypedView.KIND_FLOAT64 },
            .{ .name = "BigInt64Array", .kind = JsTypedView.KIND_BIGINT64 },
            .{ .name = "BigUint64Array", .kind = JsTypedView.KIND_BIGUINT64 },
        };
        inline for (ta_specs) |spec| {
            if (self.makeCtorFnWithBound(NATIVE_UINT8ARRAY_CTOR, DynVal.fromInt32(spec.kind), self.uint8_proto)) |tc| {
                _ = self.setPropStr(tc.props, "BYTES_PER_ELEMENT", DynVal.fromInt32(@intCast(JsTypedView.elemSize(spec.kind))));
                _ = self.setGlobal(spec.name, DynVal.fromGcRef(tc.fn_ref));
            }
        }

        // Promise
        self.promise_proto = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse GcRef.null_ref;
        if (self.makeCtorFn(NATIVE_PROMISE_CTOR, self.promise_proto)) |p| {
            _ = self.setPropStr(p.props, "resolve", self.makeNativeFn(NATIVE_PROMISE_RESOLVE));
            _ = self.setPropStr(p.props, "reject", self.makeNativeFn(NATIVE_PROMISE_REJECT));
            _ = self.setPropStr(p.props, "all", self.makeNativeFn(NATIVE_PROMISE_ALL));
            _ = self.setGlobal("Promise", DynVal.fromGcRef(p.fn_ref));
        }

        if (JsObject.alloc(&self.heap, 8)) |con| {
            _ = self.setPropStr(con, "log", self.makeNativeFn(NATIVE_CONSOLE_LOG));
            _ = self.setPropStr(con, "info", self.makeNativeFn(NATIVE_CONSOLE_LOG));
            _ = self.setPropStr(con, "debug", self.makeNativeFn(NATIVE_CONSOLE_LOG));
            _ = self.setPropStr(con, "warn", self.makeNativeFn(NATIVE_CONSOLE_ERROR));
            _ = self.setPropStr(con, "error", self.makeNativeFn(NATIVE_CONSOLE_ERROR));
            _ = self.setGlobal("console", DynVal.fromGcRef(con));
        }

        if (JsObject.alloc(&self.heap, 4)) |json_ns| {
            _ = self.setPropStr(json_ns, "stringify", self.makeNativeFn(NATIVE_JSON_STRINGIFY));
            _ = self.setPropStr(json_ns, "parse", self.makeNativeFn(NATIVE_JSON_PARSE));
            _ = self.setGlobal("JSON", DynVal.fromGcRef(json_ns));
        }

        if (JsObject.alloc(&self.heap, 28)) |math_ns| {
            _ = self.setPropStr(math_ns, "PI", DynVal.fromFloat(std.math.pi));
            _ = self.setPropStr(math_ns, "E", DynVal.fromFloat(std.math.e));
            _ = self.setPropStr(math_ns, "LN2", DynVal.fromFloat(std.math.ln2));
            _ = self.setPropStr(math_ns, "LN10", DynVal.fromFloat(std.math.ln10));
            _ = self.setPropStr(math_ns, "LOG2E", DynVal.fromFloat(std.math.log2e));
            _ = self.setPropStr(math_ns, "LOG10E", DynVal.fromFloat(std.math.log10e));
            _ = self.setPropStr(math_ns, "SQRT1_2", DynVal.fromFloat(std.math.sqrt1_2));
            _ = self.setPropStr(math_ns, "SQRT2", DynVal.fromFloat(std.math.sqrt2));
            _ = self.setPropStr(math_ns, "floor", self.makeNativeFn(NATIVE_MATH_FLOOR));
            _ = self.setPropStr(math_ns, "ceil", self.makeNativeFn(NATIVE_MATH_CEIL));
            _ = self.setPropStr(math_ns, "round", self.makeNativeFn(NATIVE_MATH_ROUND));
            _ = self.setPropStr(math_ns, "abs", self.makeNativeFn(NATIVE_MATH_ABS));
            _ = self.setPropStr(math_ns, "min", self.makeNativeFn(NATIVE_MATH_MIN));
            _ = self.setPropStr(math_ns, "max", self.makeNativeFn(NATIVE_MATH_MAX));
            _ = self.setPropStr(math_ns, "sqrt", self.makeNativeFn(NATIVE_MATH_SQRT));
            _ = self.setPropStr(math_ns, "pow", self.makeNativeFn(NATIVE_MATH_POW));
            _ = self.setPropStr(math_ns, "trunc", self.makeNativeFn(NATIVE_MATH_TRUNC));
            _ = self.setPropStr(math_ns, "random", self.makeNativeFn(NATIVE_MATH_RANDOM));
            _ = self.setPropStr(math_ns, "sign", self.makeNativeFn(NATIVE_MATH_SIGN));
            const ext_names = [_]struct { name: []const u8, id: i32 }{
                .{ .name = "sin", .id = 1 },
                .{ .name = "cos", .id = 2 },
                .{ .name = "tan", .id = 3 },
                .{ .name = "asin", .id = 4 },
                .{ .name = "acos", .id = 5 },
                .{ .name = "atan", .id = 6 },
                .{ .name = "atan2", .id = 7 },
                .{ .name = "exp", .id = 8 },
                .{ .name = "expm1", .id = 9 },
                .{ .name = "log", .id = 10 },
                .{ .name = "log1p", .id = 11 },
                .{ .name = "log2", .id = 12 },
                .{ .name = "log10", .id = 13 },
                .{ .name = "cbrt", .id = 14 },
                .{ .name = "hypot", .id = 15 },
                .{ .name = "imul", .id = 16 },
                .{ .name = "clz32", .id = 17 },
                .{ .name = "fround", .id = 18 },
            };
            inline for (ext_names) |en| {
                if (JsNativeFn.alloc(&self.heap, NATIVE_MATH_EXT, DynVal.fromInt32(en.id))) |fnr| {
                    _ = self.setPropStr(math_ns, en.name, DynVal.fromGcRef(fnr));
                }
            }
            _ = self.setGlobal("Math", DynVal.fromGcRef(math_ns));
        }

        if (JsObject.alloc(&self.heap, 8)) |buf_ns| {
            _ = self.setPropStr(buf_ns, "from", self.makeNativeFn(NATIVE_BUFFER_FROM));
            _ = self.setPropStr(buf_ns, "alloc", self.makeNativeFn(NATIVE_BUFFER_ALLOC));
            _ = self.setPropStr(buf_ns, "allocUnsafe", self.makeNativeFn(NATIVE_BUFFER_ALLOC));
            _ = self.setPropStr(buf_ns, "isBuffer", self.makeNativeFn(NATIVE_BUFFER_IS_BUFFER));
            _ = self.setPropStr(buf_ns, "concat", self.makeNativeFn(NATIVE_BUFFER_CONCAT));
            _ = self.setPropStr(buf_ns, "byteLength", self.makeNativeFn(NATIVE_BUFFER_BYTE_LENGTH));
            _ = self.setGlobal("Buffer", DynVal.fromGcRef(buf_ns));
        }
    }

    pub fn isTruthy(self: *const JsRuntime, v: DynVal) bool {
        if (v.bits == DynVal.false_val.bits or v.bits == DynVal.null_val.bits or v.bits == DynVal.undefined_val.bits) return false;
        if (v.bits == DynVal.true_val.bits) return true;
        if (v.asInt32()) |iv| return iv != 0;
        if (v.asFloat()) |fv| return fv != 0.0 and !std.math.isNan(fv);
        if (v.asGcRef()) |ref| {
            if (JsString.bytes(&self.heap, ref)) |s| return s.len > 0;
            return !ref.isNull();
        }
        return false;
    }

    pub fn toNumber(self: *const JsRuntime, v: DynVal) f64 {
        if (v.asInt32()) |iv| return @floatFromInt(iv);
        if (v.asFloat()) |fv| return fv;
        if (v.bits == DynVal.true_val.bits) return 1.0;
        if (v.bits == DynVal.false_val.bits or v.bits == DynVal.null_val.bits) return 0.0;
        if (v.asGcRef()) |ref| {
            if (JsString.bytes(&self.heap, ref)) |s| {
                const tr = std.mem.trim(u8, s, " \t\r\n");
                if (tr.len == 0) return 0.0;
                return lex_mod.parseFloatFreestanding(tr) orelse std.math.nan(f64);
            }
        }
        return std.math.nan(f64);
    }

    pub fn fromNumber(fv: f64) DynVal {
        if (!std.math.isNan(fv) and !std.math.isInf(fv) and fv >= -2147483648.0 and fv <= 2147483647.0) {
            const iv: i32 = @intFromFloat(fv);
            if (@as(f64, @floatFromInt(iv)) == fv) {
                // Preserve -0.0 as float if needed.
                const raw: u64 = @bitCast(fv);
                if (raw != 0x8000_0000_0000_0000) return DynVal.fromInt32(iv);
            }
        }
        return DynVal.fromFloat(fv);
    }

    pub fn formatValue(self: *const JsRuntime, v: DynVal, out: *arena_mod.PalVec(u8)) void {
        if (v.bits == DynVal.undefined_val.bits) {
            _ = out.appendSlice(self.arena, "undefined");
            return;
        }
        if (v.bits == DynVal.null_val.bits) {
            _ = out.appendSlice(self.arena, "null");
            return;
        }
        if (v.bits == DynVal.true_val.bits) {
            _ = out.appendSlice(self.arena, "true");
            return;
        }
        if (v.bits == DynVal.false_val.bits) {
            _ = out.appendSlice(self.arena, "false");
            return;
        }
        if (v.asInt32()) |iv| {
            var buf: [32]u8 = undefined;
            const s = formatI64Freestanding(iv, &buf);
            _ = out.appendSlice(self.arena, s);
            return;
        }
        if (v.asFloat()) |fv| {
            if (std.math.isNan(fv)) {
                _ = out.appendSlice(self.arena, "NaN");
                return;
            }
            if (std.math.isPositiveInf(fv)) {
                _ = out.appendSlice(self.arena, "Infinity");
                return;
            }
            if (std.math.isNegativeInf(fv)) {
                _ = out.appendSlice(self.arena, "-Infinity");
                return;
            }
            var buf: [64]u8 = undefined;
            const s = formatF64Freestanding(fv, &buf);
            _ = out.appendSlice(self.arena, s);
            return;
        }
        if (v.asGcRef()) |ref| {
            if (JsString.bytes(&self.heap, ref)) |s| {
                _ = out.appendSlice(self.arena, s);
                return;
            }
            if (JsBuffer.sliceMut(&self.heap, ref)) |b| {
                _ = out.appendSlice(self.arena, b);
                return;
            }
            if (JsTypedView.sliceMut(&self.heap, ref)) |b| {
                _ = out.appendSlice(self.arena, b);
                return;
            }
            if (JsBigInt.isBigInt(&self.heap, ref)) {
                JsBigInt.formatRadix(&self.heap, self.arena, ref, 10, out);
                return;
            }
            if (JsSymbol.symId(&self.heap, ref)) |sid| {
                var buf: [32]u8 = undefined;
                _ = out.appendSlice(self.arena, "@@sym:");
                _ = out.appendSlice(self.arena, formatI64Freestanding(sid, &buf));
                return;
            }
            if (JsArray.isArray(&self.heap, ref)) {
                const len = JsArray.length(&self.heap, ref);
                for (0..len) |i| {
                    if (i > 0) _ = out.append(self.arena, ',');
                    self.formatValue(JsArray.getElem(&self.heap, ref, @intCast(i)), out);
                }
                return;
            }
            if (JsClosure.isClosure(&self.heap, ref) or JsNativeFn.isNativeFn(&self.heap, ref)) {
                _ = out.appendSlice(self.arena, "[Function]");
                return;
            }
            if (JsObject.isObject(&self.heap, ref)) {
                if (self.atoms.lookup("message")) |ma| {
                    const mv = JsObject.getProp(&self.heap, &self.shapes, ref, ma);
                    if (mv.asGcRef()) |mr| {
                        if (JsString.bytes(&self.heap, mr)) |ms| {
                            if (self.atoms.lookup("name")) |na| {
                                const nv = JsObject.getProp(&self.heap, &self.shapes, ref, na);
                                if (nv.asGcRef()) |nr| {
                                    if (JsString.bytes(&self.heap, nr)) |ns| {
                                        _ = out.appendSlice(self.arena, ns);
                                        _ = out.appendSlice(self.arena, ": ");
                                    }
                                }
                            }
                            _ = out.appendSlice(self.arena, ms);
                            return;
                        }
                    }
                }
            }
            _ = out.appendSlice(self.arena, "[object Object]");
        }
    }

    fn writeJsonEscaped(self: *const JsRuntime, s: []const u8, out: *arena_mod.PalVec(u8)) void {
        const hex = "0123456789abcdef";
        _ = out.append(self.arena, '"');
        for (s) |ch| {
            switch (ch) {
                '"' => _ = out.appendSlice(self.arena, "\\\""),
                '\\' => _ = out.appendSlice(self.arena, "\\\\"),
                '\n' => _ = out.appendSlice(self.arena, "\\n"),
                '\r' => _ = out.appendSlice(self.arena, "\\r"),
                '\t' => _ = out.appendSlice(self.arena, "\\t"),
                0x08 => _ = out.appendSlice(self.arena, "\\b"),
                0x0c => _ = out.appendSlice(self.arena, "\\f"),
                else => {
                    if (ch < 0x20) {
                        _ = out.appendSlice(self.arena, "\\u00");
                        _ = out.append(self.arena, hex[ch >> 4]);
                        _ = out.append(self.arena, hex[ch & 0xF]);
                    } else {
                        _ = out.append(self.arena, ch);
                    }
                },
            }
        }
        _ = out.append(self.arena, '"');
    }

    pub fn stringifyJson(self: *const JsRuntime, v: DynVal, out: *arena_mod.PalVec(u8), depth: u32) void {
        if (depth > 32) {
            _ = out.appendSlice(self.arena, "null");
            return;
        }
        if (v.bits == DynVal.null_val.bits or v.bits == DynVal.undefined_val.bits) {
            _ = out.appendSlice(self.arena, "null");
            return;
        }
        if (v.bits == DynVal.true_val.bits) {
            _ = out.appendSlice(self.arena, "true");
            return;
        }
        if (v.bits == DynVal.false_val.bits) {
            _ = out.appendSlice(self.arena, "false");
            return;
        }
        if (v.asInt32() != null or v.asFloat() != null) {
            const fv = self.toNumber(v);
            if (std.math.isNan(fv) or std.math.isInf(fv)) {
                _ = out.appendSlice(self.arena, "null");
            } else {
                self.formatValue(v, out);
            }
            return;
        }
        if (v.asGcRef()) |ref| {
            if (JsString.bytes(&self.heap, ref)) |s| {
                self.writeJsonEscaped(s, out);
                return;
            }
            if (JsArray.isArray(&self.heap, ref)) {
                _ = out.append(self.arena, '[');
                const len = JsArray.length(&self.heap, ref);
                for (0..len) |i| {
                    if (i > 0) _ = out.append(self.arena, ',');
                    self.stringifyJson(JsArray.getElem(&self.heap, ref, @intCast(i)), out, depth + 1);
                }
                _ = out.append(self.arena, ']');
                return;
            }
            if (JsObject.isObject(&self.heap, ref)) {
                // Handle Date instances via `_ms` -> ISO string automatically.
                if (self.atoms.lookup("_ms")) |msa| {
                    if (JsObject.getOwnProp(&self.heap, &self.shapes, ref, msa)) |mv| {
                        var ibuf: [64]u8 = undefined;
                        if (formatIsoDate(self.toNumber(mv), &ibuf)) |iso| {
                            self.writeJsonEscaped(iso, out);
                        } else {
                            _ = out.appendSlice(self.arena, "null");
                        }
                        return;
                    }
                }
                const hdr = self.heap.headerPtr(ref) orelse return;
                var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                defer keys.deinit(self.arena);
                _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                _ = out.append(self.arena, '{');
                var first = true;
                for (keys.items) |k| {
                    const pv = JsObject.getOwnProp(&self.heap, &self.shapes, ref, k) orelse continue;
                    if (pv.bits == DynVal.undefined_val.bits) continue;
                    if (pv.asGcRef()) |pvr| {
                        if (JsClosure.isClosure(&self.heap, pvr) or JsNativeFn.isNativeFn(&self.heap, pvr) or JsSymbol.isSymbol(&self.heap, pvr)) continue;
                    }
                    const ks = self.atoms.slice(k) orelse continue;
                    if (std.mem.startsWith(u8, ks, "@@sym:")) continue;
                    if (!first) _ = out.append(self.arena, ',');
                    first = false;
                    self.writeJsonEscaped(ks, out);
                    _ = out.append(self.arena, ':');
                    self.stringifyJson(pv, out, depth + 1);
                }
                _ = out.append(self.arena, '}');
                return;
            }
        }
        _ = out.appendSlice(self.arena, "null");
    }

    pub fn sameValueZero(self: *const JsRuntime, a: DynVal, b: DynVal) bool {
        if (a.asFloat()) |fa| {
            if (b.asFloat()) |fb| {
                if (std.math.isNan(fa) and std.math.isNan(fb)) return true;
            }
        }
        return self.strictEquals(a, b);
    }

    pub fn strictEquals(self: *const JsRuntime, a: DynVal, b: DynVal) bool {
        if (a.bits == b.bits) {
            if (a.asFloat()) |fv| return !std.math.isNan(fv);
            return true;
        }
        if ((a.asInt32() != null or a.asFloat() != null) and (b.asInt32() != null or b.asFloat() != null)) {
            return self.toNumber(a) == self.toNumber(b);
        }
        if (a.asGcRef()) |ra| {
            if (b.asGcRef()) |rb| {
                if (JsString.bytes(&self.heap, ra)) |sa| {
                    if (JsString.bytes(&self.heap, rb)) |sb| {
                        return std.mem.eql(u8, sa, sb);
                    }
                }
                if (JsBigInt.isBigInt(&self.heap, ra) and JsBigInt.isBigInt(&self.heap, rb)) {
                    return JsBigInt.equals(&self.heap, ra, rb);
                }
            }
        }
        return false;
    }

    pub fn bytesSliceOf(self: *const JsRuntime, ref: GcRef) ?[]u8 {
        if (JsBuffer.sliceMut(&self.heap, ref)) |b| return b;
        if (JsTypedView.sliceMut(&self.heap, ref)) |b| return b;
        return null;
    }

    fn formatIntRadix(val: i64, radix: u8, buf: []u8) []const u8 {
        const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
        const r: u64 = if (radix >= 2 and radix <= 36) radix else 10;
        var tmp: [72]u8 = undefined;
        var n: usize = 0;
        const neg = val < 0;
        var u: u64 = if (neg) @as(u64, @intCast(-(val + 1))) + 1 else @intCast(val);
        if (u == 0) {
            buf[0] = '0';
            return buf[0..1];
        }
        while (u > 0) : (u /= r) {
            tmp[n] = digits[@intCast(u % r)];
            n += 1;
        }
        var o: usize = 0;
        if (neg) {
            buf[o] = '-';
            o += 1;
        }
        while (n > 0) {
            n -= 1;
            buf[o] = tmp[n];
            o += 1;
        }
        return buf[0..o];
    }

    fn callBuiltinMethod(self: *JsRuntime, recv: DynVal, prop_name: []const u8, args: []const DynVal, out_val: *DynVal) bool {
        const prev_push = self.allow_stackless_push;
        self.allow_stackless_push = false;
        defer self.allow_stackless_push = prev_push;
        // Primitive Number methods (`toString(radix)`, `toFixed(d)`)
        if (recv.asInt32() != null or recv.asFloat() != null) {
            if (std.mem.eql(u8, prop_name, "toString")) {
                const radix: u8 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) @intCast(@max(2, @min(36, @as(i32, @intFromFloat(self.toNumber(args[0])))))) else 10;
                if (radix != 10) {
                    var rbuf: [80]u8 = undefined;
                    const iv: i64 = @intFromFloat(freestandingTrunc(self.toNumber(recv)));
                    out_val.* = self.makeString(formatIntRadix(iv, radix, &rbuf));
                    return true;
                }
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                self.formatValue(recv, &sb);
                out_val.* = self.makeString(sb.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "toFixed")) {
                const digits_i: i32 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[0])) else 0;
                const digits: usize = @intCast(@max(0, @min(20, digits_i)));
                const v = self.toNumber(recv);
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                if (std.math.isNan(v) or std.math.isInf(v) or @abs(v) >= 1e21) {
                    self.formatValue(recv, &sb);
                } else {
                    var x = v;
                    if (x < 0.0) {
                        _ = sb.append(self.arena, '-');
                        x = -x;
                    }
                    const ip_f = freestandingFloor(x);
                    const frac = x - ip_f;
                    const scale = freestandingPow(10.0, @floatFromInt(digits));
                    const rounded_frac = freestandingFloor(frac * scale + 0.5);
                    var ip_val = ip_f;
                    var rf_val = rounded_frac;
                    if (rf_val >= scale) {
                        ip_val += 1.0;
                        rf_val -= scale;
                    }
                    var ibuf: [32]u8 = undefined;
                    _ = sb.appendSlice(self.arena, formatF64Freestanding(ip_val, &ibuf));
                    if (digits > 0) {
                        _ = sb.append(self.arena, '.');
                        var fbuf: [32]u8 = undefined;
                        var rem_i: u64 = @intFromFloat(rf_val);
                        var k: usize = digits;
                        while (k > 0) : (k -= 1) {
                            fbuf[k - 1] = @as(u8, @intCast(rem_i % 10)) + '0';
                            rem_i /= 10;
                        }
                        _ = sb.appendSlice(self.arena, fbuf[0..digits]);
                    }
                }
                out_val.* = self.makeString(sb.items);
                return true;
            }
            return false;
        }

        const ref = recv.asGcRef() orelse return false;

        // BigInt methods: `.toString(radix?)`, `.valueOf()`
        if (JsBigInt.isBigInt(&self.heap, ref)) {
            if (std.mem.eql(u8, prop_name, "toString")) {
                const rad: u32 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits)
                    @intCast(@max(2, @min(36, @as(i32, @intFromFloat(self.toNumber(args[0]))))))
                else
                    10;
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                JsBigInt.formatRadix(&self.heap, self.arena, ref, rad, &sb);
                out_val.* = self.makeString(sb.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "valueOf")) {
                out_val.* = recv;
                return true;
            }
        }

        // Function methods: `.call(thisArg, ...args)`, `.apply(thisArg, arr)`, `.bind(thisArg, ...args)`
        if (JsClosure.isClosure(&self.heap, ref) or JsNativeFn.isNativeFn(&self.heap, ref)) {
            if (std.mem.eql(u8, prop_name, "call")) {
                const this_a = if (args.len >= 1) args[0] else DynVal.undefined_val;
                const call_a = if (args.len >= 2) args[1..] else &[_]DynVal{};
                return self.invokeCallable(recv, this_a, call_a, out_val) == .completed;
            }
            if (std.mem.eql(u8, prop_name, "apply")) {
                const this_a = if (args.len >= 1) args[0] else DynVal.undefined_val;
                var unpacked = if (args.len >= 2) self.unpackArrayArgs(args[1]) else UnpackedArgs{};
                defer unpacked.deinit(self.arena);
                return self.invokeCallable(recv, this_a, unpacked.slice(), out_val) == .completed;
            }
            if (std.mem.eql(u8, prop_name, "bind")) {
                const bound_this = if (args.len >= 1) args[0] else DynVal.undefined_val;
                const info = JsArray.alloc(&self.heap, @intCast(2 + args.len)) orelse return false;
                _ = JsArray.push(&self.heap, self.arena, info, recv);
                _ = JsArray.push(&self.heap, self.arena, info, bound_this);
                if (args.len > 1) {
                    for (args[1..]) |ba| _ = JsArray.push(&self.heap, self.arena, info, ba);
                }
                const bf = JsNativeFn.alloc(&self.heap, NATIVE_BOUND_FN, DynVal.fromGcRef(info)) orelse return false;
                out_val.* = DynVal.fromGcRef(bf);
                return true;
            }
        }

        // BigInt `.toString()`
        if (JsBigInt.isBigInt(&self.heap, ref)) {
            if (std.mem.eql(u8, prop_name, "toString")) {
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                self.formatValue(recv, &sb);
                out_val.* = self.makeString(sb.items);
                return true;
            }
        }

        // RegExp methods: `.test(s)`, `.exec(s)`
        if (JsRegExp.isRegExp(&self.heap, ref)) {
            const pat = JsRegExp.patternBytes(&self.heap, ref) orelse "";
            const flg = JsRegExp.flagsBytes(&self.heap, ref) orelse "";
            const is_g = std.mem.indexOfScalar(u8, flg, 'g') != null;
            var sbuf: arena_mod.PalVec(u8) = .{};
            defer sbuf.deinit(self.arena);
            if (args.len >= 1) self.formatValue(args[0], &sbuf);
            const slots = JsObject.slotSlice(&self.heap, ref) orelse return false;
            var start_at: usize = 0;
            if (is_g) {
                const li = slots[2].asInt32() orelse 0;
                if (li > 0) start_at = @intCast(li);
            }
            if (std.mem.eql(u8, prop_name, "test")) {
                if (start_at <= sbuf.items.len) {
                    if (regex_mod.exec(pat, flg, sbuf.items, start_at)) |m| {
                        if (is_g) slots[2] = DynVal.fromInt32(@intCast(m.end));
                        out_val.* = DynVal.true_val;
                        return true;
                    }
                }
                if (is_g) slots[2] = DynVal.fromInt32(0);
                out_val.* = DynVal.false_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "exec")) {
                if (start_at <= sbuf.items.len) {
                    if (regex_mod.exec(pat, flg, sbuf.items, start_at)) |m| {
                        if (is_g) slots[2] = DynVal.fromInt32(@intCast(if (m.end == m.start) m.end + 1 else m.end));
                        const arr = JsArray.alloc(&self.heap, @intCast(@max(m.cap_count, 2))) orelse return false;
                        for (0..m.cap_count) |ci| {
                            if (m.cap_valid[ci]) {
                                _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(sbuf.items[m.cap_start[ci]..m.cap_end[ci]]));
                            } else {
                                _ = JsArray.push(&self.heap, self.arena, arr, DynVal.undefined_val);
                            }
                        }
                        // Attach `.index` and `.input` onto array extra_props (`slot[2]`).
                        if (JsObject.alloc(&self.heap, 4)) |ep| {
                            _ = self.setPropStr(ep, "index", DynVal.fromInt32(@intCast(m.start)));
                            _ = self.setPropStr(ep, "input", self.makeString(sbuf.items));
                            if (JsObject.slotSlice(&self.heap, arr)) |aslots| aslots[2] = DynVal.fromGcRef(ep);
                        }
                        out_val.* = DynVal.fromGcRef(arr);
                        return true;
                    }
                }
                if (is_g) slots[2] = DynVal.fromInt32(0);
                out_val.* = DynVal.null_val;
                return true;
            }
        }

        // String methods
        if (JsString.bytes(&self.heap, ref)) |s| {
            if (std.mem.eql(u8, prop_name, "slice")) {
                const len_i: i32 = @intCast(s.len);
                var st: i32 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[0])) else 0;
                var en: i32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[1])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: usize = @intCast(@min(@max(st, 0), len_i));
                const eu: usize = @intCast(@min(@max(en, 0), len_i));
                out_val.* = if (su >= eu) self.makeString("") else self.makeString(s[su..eu]);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "substring")) {
                const len_i: i32 = @intCast(s.len);
                const st_f = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) self.toNumber(args[0]) else 0.0;
                const en_f = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) self.toNumber(args[1]) else @as(f64, @floatFromInt(len_i));
                var st: i32 = if (std.math.isNan(st_f)) 0 else @intFromFloat(@max(0.0, @min(@as(f64, @floatFromInt(len_i)), freestandingTrunc(st_f))));
                var en: i32 = if (std.math.isNan(en_f)) 0 else @intFromFloat(@max(0.0, @min(@as(f64, @floatFromInt(len_i)), freestandingTrunc(en_f))));
                if (st > en) {
                    const tmp = st;
                    st = en;
                    en = tmp;
                }
                out_val.* = self.makeString(s[@intCast(st)..@intCast(en)]);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "indexOf")) {
                var needle_buf: arena_mod.PalVec(u8) = .{};
                defer needle_buf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &needle_buf);
                const start_pos: usize = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) blk_p: {
                    const pf = self.toNumber(args[1]);
                    if (std.math.isNan(pf) or pf <= 0.0) break :blk_p 0;
                    if (pf >= @as(f64, @floatFromInt(s.len))) break :blk_p s.len;
                    break :blk_p @intFromFloat(freestandingTrunc(pf));
                } else 0;
                const pos = std.mem.indexOfPos(u8, s, start_pos, needle_buf.items);
                out_val.* = DynVal.fromInt32(if (pos) |p| @intCast(p) else -1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "includes")) {
                var needle_buf: arena_mod.PalVec(u8) = .{};
                defer needle_buf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &needle_buf);
                const start_pos: usize = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) blk_p: {
                    const pf = self.toNumber(args[1]);
                    if (std.math.isNan(pf) or pf <= 0.0) break :blk_p 0;
                    if (pf >= @as(f64, @floatFromInt(s.len))) break :blk_p s.len;
                    break :blk_p @intFromFloat(freestandingTrunc(pf));
                } else 0;
                out_val.* = DynVal.fromBool(std.mem.indexOfPos(u8, s, start_pos, needle_buf.items) != null);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "startsWith")) {
                var needle_buf: arena_mod.PalVec(u8) = .{};
                defer needle_buf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &needle_buf);
                const start_pos: usize = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) blk_p: {
                    const pf = self.toNumber(args[1]);
                    if (std.math.isNan(pf) or pf <= 0.0) break :blk_p 0;
                    if (pf >= @as(f64, @floatFromInt(s.len))) break :blk_p s.len;
                    break :blk_p @intFromFloat(freestandingTrunc(pf));
                } else 0;
                out_val.* = DynVal.fromBool(std.mem.startsWith(u8, s[start_pos..], needle_buf.items));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "endsWith")) {
                var needle_buf: arena_mod.PalVec(u8) = .{};
                defer needle_buf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &needle_buf);
                const end_pos: usize = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) blk_p: {
                    const pf = self.toNumber(args[1]);
                    if (std.math.isNan(pf) or pf <= 0.0) break :blk_p 0;
                    if (pf >= @as(f64, @floatFromInt(s.len))) break :blk_p s.len;
                    break :blk_p @intFromFloat(freestandingTrunc(pf));
                } else s.len;
                out_val.* = DynVal.fromBool(std.mem.endsWith(u8, s[0..end_pos], needle_buf.items));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "trim")) {
                out_val.* = self.makeString(std.mem.trim(u8, s, " \t\r\n"));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "charCodeAt")) {
                const idx_i: i32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                if (idx_i < 0 or @as(usize, @intCast(idx_i)) >= s.len) {
                    out_val.* = DynVal.fromFloat(std.math.nan(f64));
                } else {
                    out_val.* = DynVal.fromInt32(@intCast(s[@intCast(idx_i)]));
                }
                return true;
            }
            if (std.mem.eql(u8, prop_name, "split")) {
                const arr = JsArray.alloc(&self.heap, 4) orelse return false;
                if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) {
                    if (args[0].asGcRef()) |sr| {
                        if (JsRegExp.isRegExp(&self.heap, sr)) {
                            const pat = JsRegExp.patternBytes(&self.heap, sr) orelse "";
                            const flg = JsRegExp.flagsBytes(&self.heap, sr) orelse "";
                            var pos: usize = 0;
                            while (pos <= s.len) {
                                if (regex_mod.exec(pat, flg, s, pos)) |m| {
                                    _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(s[pos..m.start]));
                                    pos = if (m.end > pos) m.end else pos + 1;
                                    if (pos > s.len) break;
                                } else {
                                    _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(s[pos..]));
                                    break;
                                }
                            }
                            out_val.* = DynVal.fromGcRef(arr);
                            return true;
                        }
                    }
                    var sep_buf: arena_mod.PalVec(u8) = .{};
                    defer sep_buf.deinit(self.arena);
                    self.formatValue(args[0], &sep_buf);
                    if (sep_buf.items.len == 0) {
                        for (s) |ch| {
                            const one = [_]u8{ch};
                            _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(&one));
                        }
                    } else {
                        var it = std.mem.splitSequence(u8, s, sep_buf.items);
                        while (it.next()) |part| {
                            _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(part));
                        }
                    }
                } else {
                    _ = JsArray.push(&self.heap, self.arena, arr, recv);
                }
                out_val.* = DynVal.fromGcRef(arr);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "replace") or std.mem.eql(u8, prop_name, "replaceAll")) {
                const is_all = std.mem.eql(u8, prop_name, "replaceAll");
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                if (args.len < 2) {
                    out_val.* = recv;
                    return true;
                }
                const rep_is_fn = if (args[1].asGcRef()) |rr| (JsClosure.isClosure(&self.heap, rr) or JsNativeFn.isNativeFn(&self.heap, rr)) else false;
                var rep_buf: arena_mod.PalVec(u8) = .{};
                defer rep_buf.deinit(self.arena);
                if (!rep_is_fn) self.formatValue(args[1], &rep_buf);

                if (args[0].asGcRef()) |sr| {
                    if (JsRegExp.isRegExp(&self.heap, sr)) {
                        const pat = JsRegExp.patternBytes(&self.heap, sr) orelse "";
                        const flg = JsRegExp.flagsBytes(&self.heap, sr) orelse "";
                        const global = is_all or (std.mem.indexOfScalar(u8, flg, 'g') != null);
                        var pos: usize = 0;
                        while (pos <= s.len) {
                            if (regex_mod.exec(pat, flg, s, pos)) |m| {
                                _ = out_s.appendSlice(self.arena, s[pos..m.start]);
                                if (rep_is_fn) {
                                    var cargs: [18]DynVal = undefined;
                                    const nc = @min(m.cap_count, 16);
                                    for (0..nc) |ci| {
                                        cargs[ci] = if (m.cap_valid[ci]) self.makeString(s[m.cap_start[ci]..m.cap_end[ci]]) else DynVal.undefined_val;
                                    }
                                    cargs[nc] = DynVal.fromInt32(@intCast(m.start));
                                    cargs[nc + 1] = recv;
                                    var rres: DynVal = DynVal.undefined_val;
                                    _ = self.invokeCallable(args[1], DynVal.undefined_val, cargs[0 .. nc + 2], &rres);
                                    self.formatValue(rres, &out_s);
                                } else {
                                    // Expand $&, $$, $`, $', $1..$9 in replacement string
                                    const rep = rep_buf.items;
                                    var ri: usize = 0;
                                    while (ri < rep.len) {
                                        if (rep[ri] == '$' and ri + 1 < rep.len) {
                                            const nc2 = rep[ri + 1];
                                            if (nc2 == '$') {
                                                _ = out_s.append(self.arena, '$');
                                                ri += 2;
                                                continue;
                                            } else if (nc2 == '&') {
                                                _ = out_s.appendSlice(self.arena, s[m.start..m.end]);
                                                ri += 2;
                                                continue;
                                            } else if (nc2 == '`') {
                                                _ = out_s.appendSlice(self.arena, s[0..m.start]);
                                                ri += 2;
                                                continue;
                                            } else if (nc2 == '\'') {
                                                _ = out_s.appendSlice(self.arena, s[m.end..]);
                                                ri += 2;
                                                continue;
                                            } else if (nc2 >= '1' and nc2 <= '9') {
                                                const gi: usize = nc2 - '0';
                                                if (gi < m.cap_count and m.cap_valid[gi]) {
                                                    _ = out_s.appendSlice(self.arena, s[m.cap_start[gi]..m.cap_end[gi]]);
                                                }
                                                ri += 2;
                                                continue;
                                            }
                                        }
                                        _ = out_s.append(self.arena, rep[ri]);
                                        ri += 1;
                                    }
                                }
                                pos = m.end;
                                if (!global) {
                                    _ = out_s.appendSlice(self.arena, s[pos..]);
                                    break;
                                }
                                if (m.end == m.start) {
                                    if (pos < s.len) {
                                        _ = out_s.append(self.arena, s[pos]);
                                        pos += 1;
                                    } else break;
                                }
                            } else {
                                _ = out_s.appendSlice(self.arena, s[pos..]);
                                break;
                            }
                        }
                        out_val.* = self.makeString(out_s.items);
                        return true;
                    }
                }
                var needle: arena_mod.PalVec(u8) = .{};
                defer needle.deinit(self.arena);
                self.formatValue(args[0], &needle);
                if (needle.items.len == 0) {
                    _ = out_s.appendSlice(self.arena, rep_buf.items);
                    _ = out_s.appendSlice(self.arena, s);
                } else {
                    var pos: usize = 0;
                    while (pos <= s.len) {
                        if (std.mem.indexOfPos(u8, s, pos, needle.items)) |found| {
                            _ = out_s.appendSlice(self.arena, s[pos..found]);
                            if (rep_is_fn) {
                                var rres: DynVal = DynVal.undefined_val;
                                const cargs = [_]DynVal{ self.makeString(needle.items), DynVal.fromInt32(@intCast(found)), recv };
                                _ = self.invokeCallable(args[1], DynVal.undefined_val, &cargs, &rres);
                                self.formatValue(rres, &out_s);
                            } else {
                                _ = out_s.appendSlice(self.arena, rep_buf.items);
                            }
                            pos = found + needle.items.len;
                            if (!is_all) {
                                _ = out_s.appendSlice(self.arena, s[pos..]);
                                break;
                            }
                        } else {
                            _ = out_s.appendSlice(self.arena, s[pos..]);
                            break;
                        }
                    }
                }
                out_val.* = self.makeString(out_s.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "match")) {
                if (args.len >= 1) {
                    var pat_buf: arena_mod.PalVec(u8) = .{};
                    defer pat_buf.deinit(self.arena);
                    var pat: []const u8 = "";
                    var flg: []const u8 = "";
                    if (args[0].asGcRef()) |sr| {
                        if (JsRegExp.isRegExp(&self.heap, sr)) {
                            pat = JsRegExp.patternBytes(&self.heap, sr) orelse "";
                            flg = JsRegExp.flagsBytes(&self.heap, sr) orelse "";
                        } else {
                            self.formatValue(args[0], &pat_buf);
                            pat = pat_buf.items;
                        }
                    } else if (args[0].bits != DynVal.undefined_val.bits) {
                        self.formatValue(args[0], &pat_buf);
                        pat = pat_buf.items;
                    }
                    if (std.mem.indexOfScalar(u8, flg, 'g') != null) {
                        const arr = JsArray.alloc(&self.heap, 4) orelse return false;
                        var pos: usize = 0;
                        var any = false;
                        while (pos <= s.len) {
                            if (regex_mod.exec(pat, flg, s, pos)) |m| {
                                any = true;
                                _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(s[m.start..m.end]));
                                pos = if (m.end > pos) m.end else pos + 1;
                            } else break;
                        }
                        out_val.* = if (any) DynVal.fromGcRef(arr) else DynVal.null_val;
                        return true;
                    }
                    if (regex_mod.exec(pat, flg, s, 0)) |m| {
                        const arr = JsArray.alloc(&self.heap, @intCast(@max(m.cap_count, 2))) orelse return false;
                        for (0..m.cap_count) |ci| {
                            if (m.cap_valid[ci]) {
                                _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(s[m.cap_start[ci]..m.cap_end[ci]]));
                            } else {
                                _ = JsArray.push(&self.heap, self.arena, arr, DynVal.undefined_val);
                            }
                        }
                        out_val.* = DynVal.fromGcRef(arr);
                        return true;
                    }
                    out_val.* = DynVal.null_val;
                    return true;
                }
                out_val.* = DynVal.null_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "search")) {
                if (args.len >= 1) {
                    var pat_buf: arena_mod.PalVec(u8) = .{};
                    defer pat_buf.deinit(self.arena);
                    var pat: []const u8 = "";
                    var flg: []const u8 = "";
                    if (args[0].asGcRef()) |sr| {
                        if (JsRegExp.isRegExp(&self.heap, sr)) {
                            pat = JsRegExp.patternBytes(&self.heap, sr) orelse "";
                            flg = JsRegExp.flagsBytes(&self.heap, sr) orelse "";
                        } else {
                            self.formatValue(args[0], &pat_buf);
                            pat = pat_buf.items;
                        }
                    } else if (args[0].bits != DynVal.undefined_val.bits) {
                        self.formatValue(args[0], &pat_buf);
                        pat = pat_buf.items;
                    }
                    if (regex_mod.exec(pat, flg, s, 0)) |m| {
                        out_val.* = DynVal.fromInt32(@intCast(m.start));
                        return true;
                    }
                    out_val.* = DynVal.fromInt32(-1);
                    return true;
                }
                out_val.* = DynVal.fromInt32(-1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "lastIndexOf")) {
                var needle_buf: arena_mod.PalVec(u8) = .{};
                defer needle_buf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &needle_buf);
                const max_pos: usize = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) blk_p: {
                    const pf = self.toNumber(args[1]);
                    if (std.math.isNan(pf)) break :blk_p s.len;
                    const pi: i32 = @intFromFloat(@max(0.0, @min(@as(f64, @floatFromInt(s.len)), freestandingTrunc(pf))));
                    break :blk_p @min(s.len, @as(usize, @intCast(pi)) + needle_buf.items.len);
                } else s.len;
                const pos = std.mem.lastIndexOf(u8, s[0..max_pos], needle_buf.items);
                out_val.* = DynVal.fromInt32(if (pos) |p| @intCast(p) else -1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "charAt")) {
                const idx_i: i32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                if (idx_i < 0 or @as(usize, @intCast(idx_i)) >= s.len) {
                    out_val.* = self.makeString("");
                } else {
                    const one = [_]u8{s[@intCast(idx_i)]};
                    out_val.* = self.makeString(&one);
                }
                return true;
            }
            if (std.mem.eql(u8, prop_name, "trimStart") or std.mem.eql(u8, prop_name, "trimLeft")) {
                out_val.* = self.makeString(std.mem.trimStart(u8, s, " \t\r\n"));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "trimEnd") or std.mem.eql(u8, prop_name, "trimRight")) {
                out_val.* = self.makeString(std.mem.trimEnd(u8, s, " \t\r\n"));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "repeat")) {
                const cnt: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                var tmp: arena_mod.PalVec(u8) = .{};
                defer tmp.deinit(self.arena);
                for (0..@min(cnt, 65536)) |_| _ = tmp.appendSlice(self.arena, s);
                out_val.* = self.makeString(tmp.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "padStart") or std.mem.eql(u8, prop_name, "padEnd")) {
                const is_start = std.mem.eql(u8, prop_name, "padStart");
                const target_len: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                if (target_len <= s.len) {
                    out_val.* = recv;
                    return true;
                }
                var pad_buf: arena_mod.PalVec(u8) = .{};
                defer pad_buf.deinit(self.arena);
                if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) {
                    self.formatValue(args[1], &pad_buf);
                } else {
                    _ = pad_buf.append(self.arena, ' ');
                }
                if (pad_buf.items.len == 0) {
                    out_val.* = recv;
                    return true;
                }
                const need = target_len - s.len;
                var tmp: arena_mod.PalVec(u8) = .{};
                defer tmp.deinit(self.arena);
                if (!is_start) _ = tmp.appendSlice(self.arena, s);
                var k: usize = 0;
                while (k < need) : (k += 1) {
                    _ = tmp.append(self.arena, pad_buf.items[k % pad_buf.items.len]);
                }
                if (is_start) _ = tmp.appendSlice(self.arena, s);
                out_val.* = self.makeString(tmp.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "toUpperCase") or std.mem.eql(u8, prop_name, "toLowerCase")) {
                const upper = std.mem.eql(u8, prop_name, "toUpperCase");
                var tmp: arena_mod.PalVec(u8) = .{};
                defer tmp.deinit(self.arena);
                for (s) |ch| {
                    const out_ch = if (upper) std.ascii.toUpper(ch) else std.ascii.toLower(ch);
                    _ = tmp.append(self.arena, out_ch);
                }
                out_val.* = self.makeString(tmp.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "toString")) {
                out_val.* = recv;
                return true;
            }
        }

        if (JsSymbol.symId(&self.heap, ref) != null) {
            if (std.mem.eql(u8, prop_name, "toString")) {
                var dbuf: arena_mod.PalVec(u8) = .{};
                defer dbuf.deinit(self.arena);
                _ = dbuf.appendSlice(self.arena, "Symbol(");
                const dv = JsSymbol.description(&self.heap, ref);
                if (dv.bits != DynVal.undefined_val.bits) self.formatValue(dv, &dbuf);
                _ = dbuf.append(self.arena, ')');
                out_val.* = self.makeString(dbuf.items);
                return true;
            }
            return false;
        }

        // TypedView (DataView / Uint8Array / Buffer subarray) methods
        if (JsTypedView.isTypedView(&self.heap, ref)) {
            const b = JsTypedView.sliceMut(&self.heap, ref) orelse return false;
            const vslots = JsObject.slotSlice(&self.heap, ref) orelse return false;
            const vkind = vslots[3].asInt32() orelse 1;
            if (vkind == JsTypedView.KIND_DATAVIEW) {
                const off: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                const le = if (args.len >= 2 and std.mem.startsWith(u8, prop_name, "get")) self.isTruthy(args[1]) else if (args.len >= 3 and std.mem.startsWith(u8, prop_name, "set")) self.isTruthy(args[2]) else false;
                if (std.mem.eql(u8, prop_name, "getUint8")) {
                    out_val.* = DynVal.fromInt32(if (off < b.len) b[off] else 0);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setUint8")) {
                    if (off < b.len and args.len >= 2) b[off] = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(args[1]))))));
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getInt8")) {
                    out_val.* = DynVal.fromInt32(if (off < b.len) @as(i8, @bitCast(b[off])) else 0);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setInt8")) {
                    if (off < b.len and args.len >= 2) b[off] = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(args[1]))))));
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getUint16")) {
                    const v: u16 = if (off + 2 <= b.len) (if (le) std.mem.readInt(u16, b[off..][0..2], .little) else std.mem.readInt(u16, b[off..][0..2], .big)) else 0;
                    out_val.* = DynVal.fromInt32(v);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setUint16")) {
                    const v: u16 = if (args.len >= 2) @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(args[1])))))) else 0;
                    if (off + 2 <= b.len) {
                        if (le) std.mem.writeInt(u16, b[off..][0..2], v, .little) else std.mem.writeInt(u16, b[off..][0..2], v, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getInt16")) {
                    const v: i16 = if (off + 2 <= b.len) (if (le) std.mem.readInt(i16, b[off..][0..2], .little) else std.mem.readInt(i16, b[off..][0..2], .big)) else 0;
                    out_val.* = DynVal.fromInt32(v);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setInt16")) {
                    const v: i16 = if (args.len >= 2) @truncate(@as(i32, @intFromFloat(self.toNumber(args[1])))) else 0;
                    if (off + 2 <= b.len) {
                        if (le) std.mem.writeInt(i16, b[off..][0..2], v, .little) else std.mem.writeInt(i16, b[off..][0..2], v, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getUint32")) {
                    const v: u32 = if (off + 4 <= b.len) (if (le) std.mem.readInt(u32, b[off..][0..4], .little) else std.mem.readInt(u32, b[off..][0..4], .big)) else 0;
                    out_val.* = fromNumber(@floatFromInt(v));
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setUint32")) {
                    const v: u32 = if (args.len >= 2) @intFromFloat(@max(0.0, self.toNumber(args[1]))) else 0;
                    if (off + 4 <= b.len) {
                        if (le) std.mem.writeInt(u32, b[off..][0..4], v, .little) else std.mem.writeInt(u32, b[off..][0..4], v, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getInt32")) {
                    const v: i32 = if (off + 4 <= b.len) (if (le) std.mem.readInt(i32, b[off..][0..4], .little) else std.mem.readInt(i32, b[off..][0..4], .big)) else 0;
                    out_val.* = DynVal.fromInt32(v);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setInt32")) {
                    const v: i32 = if (args.len >= 2) @intFromFloat(self.toNumber(args[1])) else 0;
                    if (off + 4 <= b.len) {
                        if (le) std.mem.writeInt(i32, b[off..][0..4], v, .little) else std.mem.writeInt(i32, b[off..][0..4], v, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getFloat32")) {
                    const bits: u32 = if (off + 4 <= b.len) (if (le) std.mem.readInt(u32, b[off..][0..4], .little) else std.mem.readInt(u32, b[off..][0..4], .big)) else 0;
                    const f32v: f32 = @bitCast(bits);
                    out_val.* = DynVal.fromFloat(@floatCast(f32v));
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setFloat32")) {
                    const f32v: f32 = if (args.len >= 2) @floatCast(self.toNumber(args[1])) else 0.0;
                    const bits: u32 = @bitCast(f32v);
                    if (off + 4 <= b.len) {
                        if (le) std.mem.writeInt(u32, b[off..][0..4], bits, .little) else std.mem.writeInt(u32, b[off..][0..4], bits, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getFloat64")) {
                    const bits: u64 = if (off + 8 <= b.len) (if (le) std.mem.readInt(u64, b[off..][0..8], .little) else std.mem.readInt(u64, b[off..][0..8], .big)) else 0;
                    out_val.* = DynVal.fromFloat(@bitCast(bits));
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setFloat64")) {
                    const fv: f64 = if (args.len >= 2) self.toNumber(args[1]) else 0.0;
                    const bits: u64 = @bitCast(fv);
                    if (off + 8 <= b.len) {
                        if (le) std.mem.writeInt(u64, b[off..][0..8], bits, .little) else std.mem.writeInt(u64, b[off..][0..8], bits, .big);
                    }
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getBigInt64")) {
                    if (off + 8 > b.len) {
                        return self.throwError("RangeError", "Offset is outside the bounds of the DataView") == .completed;
                    }
                    const v: i64 = if (le) std.mem.readInt(i64, b[off..][0..8], .little) else std.mem.readInt(i64, b[off..][0..8], .big);
                    out_val.* = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, v) orelse return false);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getBigUint64")) {
                    if (off + 8 > b.len) {
                        return self.throwError("RangeError", "Offset is outside the bounds of the DataView") == .completed;
                    }
                    const v: u64 = if (le) std.mem.readInt(u64, b[off..][0..8], .little) else std.mem.readInt(u64, b[off..][0..8], .big);
                    out_val.* = DynVal.fromGcRef(JsBigInt.allocU64(&self.heap, v) orelse return false);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setBigInt64") or std.mem.eql(u8, prop_name, "setBigUint64")) {
                    if (off + 8 > b.len) {
                        return self.throwError("RangeError", "Offset is outside the bounds of the DataView") == .completed;
                    }
                    var v: u64 = 0;
                    if (args.len >= 2) {
                        if (args[1].asGcRef()) |br| {
                            if (JsBigInt.valueU64(&self.heap, br)) |bv| v = bv;
                        } else {
                            const iv: i64 = @intFromFloat(self.toNumber(args[1]));
                            v = @bitCast(iv);
                        }
                    }
                    if (le) std.mem.writeInt(u64, b[off..][0..8], v, .little) else std.mem.writeInt(u64, b[off..][0..8], v, .big);
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
            }
            // Uint8Array / TypedView `.set(src, offset?)`, `.subarray(s, e)`, `.slice(s, e)`, `.fill(v, s?, e?)`
            if (std.mem.eql(u8, prop_name, "set")) {
                const dst_off: usize = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |sr| {
                        if (self.bytesSliceOf(sr)) |sb| {
                            const cp = @min(sb.len, if (dst_off < b.len) b.len - dst_off else 0);
                            if (cp > 0) @memcpy(b[dst_off .. dst_off + cp], sb[0..cp]);
                        } else if (JsArray.isArray(&self.heap, sr)) {
                            const alen = JsArray.length(&self.heap, sr);
                            for (0..alen) |ai| {
                                if (dst_off + ai >= b.len) break;
                                b[dst_off + ai] = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(JsArray.getElem(&self.heap, sr, @intCast(ai))))))));
                            }
                        }
                    }
                }
                out_val.* = DynVal.undefined_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "subarray")) {
                const len_i: i32 = @intCast(b.len);
                var st: i32 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[0])) else 0;
                var en: i32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[1])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: u32 = @intCast(@min(@max(st, 0), len_i));
                const eu: u32 = @intCast(@min(@max(en, 0), len_i));
                const base_off: u32 = @intCast(@max(0, vslots[1].asInt32() orelse 0));
                const back_r = vslots[0].asGcRef() orelse return false;
                const nv = JsTypedView.alloc(&self.heap, back_r, base_off + su, if (eu > su) eu - su else 0, vkind) orelse return false;
                if (vslots.len > 4) {
                    if (JsObject.slotSlice(&self.heap, nv)) |nsl| {
                        if (nsl.len > 4) nsl[4] = vslots[4];
                    }
                }
                out_val.* = DynVal.fromGcRef(nv);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "slice")) {
                const len_i: i32 = @intCast(b.len);
                var st: i32 = if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[0])) else 0;
                var en: i32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[1])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: usize = @intCast(@min(@max(st, 0), len_i));
                const eu: usize = @intCast(@min(@max(en, 0), len_i));
                const nb = JsBuffer.fromBytes(&self.heap, if (eu > su) b[su..eu] else b[0..0]) orelse return false;
                const nv = JsTypedView.alloc(&self.heap, nb, 0, if (eu > su) @intCast(eu - su) else 0, vkind) orelse return false;
                if (vslots.len > 4) {
                    if (JsObject.slotSlice(&self.heap, nv)) |nsl| {
                        if (nsl.len > 4) nsl[4] = vslots[4];
                    }
                }
                out_val.* = DynVal.fromGcRef(nv);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "fill")) {
                const byte: u8 = if (args.len >= 1) @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(args[0])))))) else 0;
                const len_i: i32 = @intCast(b.len);
                var st: i32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[1])) else 0;
                var en: i32 = if (args.len >= 3 and args[2].bits != DynVal.undefined_val.bits) @intFromFloat(self.toNumber(args[2])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: usize = @intCast(@min(@max(st, 0), len_i));
                const eu: usize = @intCast(@min(@max(en, 0), len_i));
                if (eu > su) @memset(b[su..eu], byte);
                out_val.* = recv;
                return true;
            }
            // Check derived class prototype (e.g. `Buffer.prototype`) first!
            if (JsTypedView.customProto(&self.heap, ref).asGcRef()) |cp| {
                const fn_v = self.getPropStr(cp, prop_name);
                if (fn_v.isNonNullGcRef()) {
                    return self.invokeCallable(fn_v, recv, args, out_val) == .completed;
                }
            }
            // Fallback to Uint8Array.prototype
            if (!self.uint8_proto.isNull()) {
                const fn_v = self.getPropStr(self.uint8_proto, prop_name);
                if (fn_v.isNonNullGcRef()) {
                    return self.invokeCallable(fn_v, recv, args, out_val) == .completed;
                }
            }
        }

        // Buffer methods
        if (JsBuffer.sliceMut(&self.heap, ref)) |b| {
            if (std.mem.eql(u8, prop_name, "set")) {
                const dst_off: usize = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |sr| {
                        if (self.bytesSliceOf(sr)) |sb| {
                            const cp = @min(sb.len, if (dst_off < b.len) b.len - dst_off else 0);
                            if (cp > 0) @memcpy(b[dst_off .. dst_off + cp], sb[0..cp]);
                        }
                    }
                }
                out_val.* = DynVal.undefined_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "toString")) {
                var enc_buf: arena_mod.PalVec(u8) = .{};
                defer enc_buf.deinit(self.arena);
                if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) self.formatValue(args[0], &enc_buf);
                if (std.mem.eql(u8, enc_buf.items, "hex")) {
                    const hex = "0123456789abcdef";
                    var out_h: arena_mod.PalVec(u8) = .{};
                    defer out_h.deinit(self.arena);
                    for (b) |byte| {
                        _ = out_h.append(self.arena, hex[byte >> 4]);
                        _ = out_h.append(self.arena, hex[byte & 0xF]);
                    }
                    out_val.* = self.makeString(out_h.items);
                } else {
                    out_val.* = self.makeString(b);
                }
                return true;
            }
            if (std.mem.eql(u8, prop_name, "slice") or std.mem.eql(u8, prop_name, "subarray")) {
                const len_i: i32 = @intCast(b.len);
                var st: i32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                var en: i32 = if (args.len >= 2) @intFromFloat(self.toNumber(args[1])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: usize = @intCast(@min(@max(st, 0), len_i));
                const eu: usize = @intCast(@min(@max(en, 0), len_i));
                const sub = if (su >= eu) b[0..0] else b[su..eu];
                const nb = JsBuffer.fromBytes(&self.heap, sub) orelse return false;
                out_val.* = DynVal.fromGcRef(nb);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "writeUInt32LE") or std.mem.eql(u8, prop_name, "writeUint32LE")) {
                const v: u32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                const off: usize = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                if (off + 4 <= b.len) std.mem.writeInt(u32, b[off..][0..4], v, .little);
                out_val.* = DynVal.fromInt32(@intCast(off + 4));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "readUInt32LE") or std.mem.eql(u8, prop_name, "readUint32LE")) {
                const off: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                const v: u32 = if (off + 4 <= b.len) std.mem.readInt(u32, b[off..][0..4], .little) else 0;
                out_val.* = fromNumber(@floatFromInt(v));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "writeInt16BE")) {
                const v: i16 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                const off: usize = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                if (off + 2 <= b.len) std.mem.writeInt(i16, b[off..][0..2], v, .big);
                out_val.* = DynVal.fromInt32(@intCast(off + 2));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "readInt16BE")) {
                const off: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                const v: i16 = if (off + 2 <= b.len) std.mem.readInt(i16, b[off..][0..2], .big) else 0;
                out_val.* = DynVal.fromInt32(v);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "writeDoubleBE")) {
                const v: f64 = if (args.len >= 1) self.toNumber(args[0]) else 0.0;
                const off: usize = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                if (off + 8 <= b.len) std.mem.writeInt(u64, b[off..][0..8], @bitCast(v), .big);
                out_val.* = DynVal.fromInt32(@intCast(off + 8));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "readDoubleBE")) {
                const off: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                const bits: u64 = if (off + 8 <= b.len) std.mem.readInt(u64, b[off..][0..8], .big) else 0;
                out_val.* = DynVal.fromFloat(@bitCast(bits));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "indexOf") or std.mem.eql(u8, prop_name, "includes")) {
                const is_inc = std.mem.eql(u8, prop_name, "includes");
                var needle: arena_mod.PalVec(u8) = .{};
                defer needle.deinit(self.arena);
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |nr| {
                        if (JsBuffer.sliceMut(&self.heap, nr)) |nb| {
                            _ = needle.appendSlice(self.arena, nb);
                        } else self.formatValue(args[0], &needle);
                    } else if (args[0].asInt32()) |bi| {
                        _ = needle.append(self.arena, @truncate(@as(u32, @bitCast(bi))));
                    } else self.formatValue(args[0], &needle);
                }
                const pos = std.mem.indexOf(u8, b, needle.items);
                out_val.* = if (is_inc) DynVal.fromBool(pos != null) else DynVal.fromInt32(if (pos) |p| @intCast(p) else -1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "equals")) {
                var eq = false;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |or_ref| {
                        if (JsBuffer.sliceMut(&self.heap, or_ref)) |ob| {
                            eq = std.mem.eql(u8, b, ob);
                        }
                    }
                }
                out_val.* = DynVal.fromBool(eq);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "fill")) {
                const byte: u8 = if (args.len >= 1) @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(args[0])))))) else 0;
                @memset(b, byte);
                out_val.* = recv;
                return true;
            }
        }

        // Date methods (instances carry `_ms` on `date_proto`)
        if (JsObject.isObject(&self.heap, ref)) {
            const ms_v = JsObject.getOwnProp(&self.heap, &self.shapes, ref, self.atoms.lookup("_ms") orelse .none);
            if (ms_v) |mv| {
                const ms = self.toNumber(mv);
                if (std.mem.eql(u8, prop_name, "getTime") or std.mem.eql(u8, prop_name, "valueOf")) {
                    out_val.* = fromNumber(ms);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "setTime")) {
                    const nv = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                    _ = self.setPropStr(ref, "_ms", fromNumber(nv));
                    out_val.* = fromNumber(nv);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "getTimezoneOffset")) {
                    out_val.* = DynVal.fromInt32(0);
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "toISOString") or std.mem.eql(u8, prop_name, "toJSON")) {
                    var ibuf: [64]u8 = undefined;
                    if (formatIsoDate(ms, &ibuf)) |iso| {
                        out_val.* = self.makeString(iso);
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "toJSON")) {
                        out_val.* = DynVal.null_val;
                        return true;
                    }
                    out_val.* = self.makeString("Invalid Date");
                    return true;
                }
                if (std.mem.eql(u8, prop_name, "toUTCString") or std.mem.eql(u8, prop_name, "toString")) {
                    var ibuf: [64]u8 = undefined;
                    if (formatIsoDate(ms, &ibuf)) |iso| {
                        out_val.* = self.makeString(iso);
                    } else {
                        out_val.* = self.makeString("Invalid Date");
                    }
                    return true;
                }
                if (decomposeMsUtc(ms)) |dp| {
                    if (std.mem.eql(u8, prop_name, "getUTCFullYear") or std.mem.eql(u8, prop_name, "getFullYear")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.year));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCMonth") or std.mem.eql(u8, prop_name, "getMonth")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.month - 1));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCDate") or std.mem.eql(u8, prop_name, "getDate")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.day));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCDay") or std.mem.eql(u8, prop_name, "getDay")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.weekday));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCHours") or std.mem.eql(u8, prop_name, "getHours")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.hour));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCMinutes") or std.mem.eql(u8, prop_name, "getMinutes")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.minute));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCSeconds") or std.mem.eql(u8, prop_name, "getSeconds")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.second));
                        return true;
                    }
                    if (std.mem.eql(u8, prop_name, "getUTCMilliseconds") or std.mem.eql(u8, prop_name, "getMilliseconds")) {
                        out_val.* = DynVal.fromInt32(@intCast(dp.ms));
                        return true;
                    }
                }
            }
        }

        // Promise methods
        if (JsPromise.isPromise(&self.heap, ref)) {
            if (std.mem.eql(u8, prop_name, "then") or std.mem.eql(u8, prop_name, "catch") or std.mem.eql(u8, prop_name, "finally")) {
                const is_catch = std.mem.eql(u8, prop_name, "catch");
                const is_finally = std.mem.eql(u8, prop_name, "finally");
                const on_f = if (is_catch) DynVal.undefined_val else if (args.len >= 1) args[0] else DynVal.undefined_val;
                const on_r = if (is_catch or is_finally) (if (args.len >= 1) args[0] else DynVal.undefined_val) else if (args.len >= 2) args[1] else DynVal.undefined_val;
                const next_p = JsPromise.alloc(&self.heap) orelse return false;
                const f_info = JsArray.alloc(&self.heap, 4) orelse return false;
                _ = JsArray.push(&self.heap, self.arena, f_info, DynVal.fromGcRef(next_p));
                _ = JsArray.push(&self.heap, self.arena, f_info, on_f);
                _ = JsArray.push(&self.heap, self.arena, f_info, DynVal.true_val);
                _ = JsArray.push(&self.heap, self.arena, f_info, DynVal.fromBool(is_finally));
                const f_react = JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_REACT, DynVal.fromGcRef(f_info)) orelse return false;
                const r_info = JsArray.alloc(&self.heap, 4) orelse return false;
                _ = JsArray.push(&self.heap, self.arena, r_info, DynVal.fromGcRef(next_p));
                _ = JsArray.push(&self.heap, self.arena, r_info, on_r);
                _ = JsArray.push(&self.heap, self.arena, r_info, DynVal.false_val);
                _ = JsArray.push(&self.heap, self.arena, r_info, DynVal.fromBool(is_finally));
                const r_react = JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_REACT, DynVal.fromGcRef(r_info)) orelse return false;

                const st = JsPromise.state(&self.heap, ref);
                const val = JsPromise.value(&self.heap, ref);
                if (st == JsPromise.STATE_FULFILLED) {
                    _ = self.microtasks.append(self.arena, .{ .cb = DynVal.fromGcRef(f_react), .arg = val });
                } else if (st == JsPromise.STATE_REJECTED) {
                    _ = self.microtasks.append(self.arena, .{ .cb = DynVal.fromGcRef(r_react), .arg = val });
                } else {
                    if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                        if (slots[2].asGcRef()) |fa| _ = JsArray.push(&self.heap, self.arena, fa, DynVal.fromGcRef(f_react));
                        if (slots[3].asGcRef()) |ra| _ = JsArray.push(&self.heap, self.arena, ra, DynVal.fromGcRef(r_react));
                    }
                }
                out_val.* = DynVal.fromGcRef(next_p);
                return true;
            }
        }

        // Map methods
        if (JsMap.isMap(&self.heap, ref)) {
            const ka = JsMap.keysArr(&self.heap, ref) orelse return false;
            const va = JsMap.valsArr(&self.heap, ref) orelse return false;
            const k = if (args.len >= 1) args[0] else DynVal.undefined_val;
            if (std.mem.eql(u8, prop_name, "set")) {
                const v = if (args.len >= 2) args[1] else DynVal.undefined_val;
                const len = JsArray.length(&self.heap, ka);
                for (0..len) |i| {
                    if (self.sameValueZero(JsArray.getElem(&self.heap, ka, @intCast(i)), k)) {
                        _ = JsArray.setElem(&self.heap, self.arena, va, @intCast(i), v);
                        out_val.* = recv;
                        return true;
                    }
                }
                _ = JsArray.push(&self.heap, self.arena, ka, k);
                _ = JsArray.push(&self.heap, self.arena, va, v);
                out_val.* = recv;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "get") or std.mem.eql(u8, prop_name, "has")) {
                const is_has = std.mem.eql(u8, prop_name, "has");
                const len = JsArray.length(&self.heap, ka);
                for (0..len) |i| {
                    if (self.sameValueZero(JsArray.getElem(&self.heap, ka, @intCast(i)), k)) {
                        out_val.* = if (is_has) DynVal.true_val else JsArray.getElem(&self.heap, va, @intCast(i));
                        return true;
                    }
                }
                out_val.* = if (is_has) DynVal.false_val else DynVal.undefined_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "keys")) {
                out_val.* = DynVal.fromGcRef(ka);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "values")) {
                out_val.* = DynVal.fromGcRef(va);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "entries")) {
                const len = JsArray.length(&self.heap, ka);
                const out_arr = JsArray.alloc(&self.heap, @intCast(@max(len, 4))) orelse return false;
                for (0..len) |i| {
                    const pair = JsArray.alloc(&self.heap, 2) orelse return false;
                    _ = JsArray.push(&self.heap, self.arena, pair, JsArray.getElem(&self.heap, ka, @intCast(i)));
                    _ = JsArray.push(&self.heap, self.arena, pair, JsArray.getElem(&self.heap, va, @intCast(i)));
                    _ = JsArray.push(&self.heap, self.arena, out_arr, DynVal.fromGcRef(pair));
                }
                out_val.* = DynVal.fromGcRef(out_arr);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "delete")) {
                const len = JsArray.length(&self.heap, ka);
                for (0..len) |i| {
                    if (self.strictEquals(JsArray.getElem(&self.heap, ka, @intCast(i)), k)) {
                        var j = i;
                        while (j + 1 < len) : (j += 1) {
                            _ = JsArray.setElem(&self.heap, self.arena, ka, @intCast(j), JsArray.getElem(&self.heap, ka, @intCast(j + 1)));
                            _ = JsArray.setElem(&self.heap, self.arena, va, @intCast(j), JsArray.getElem(&self.heap, va, @intCast(j + 1)));
                        }
                        JsArray.setLength(&self.heap, ka, len - 1);
                        JsArray.setLength(&self.heap, va, len - 1);
                        out_val.* = DynVal.true_val;
                        return true;
                    }
                }
                out_val.* = DynVal.false_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "clear")) {
                JsArray.setLength(&self.heap, ka, 0);
                JsArray.setLength(&self.heap, va, 0);
                out_val.* = DynVal.undefined_val;
                return true;
            }
            if (!self.map_proto.isNull()) {
                const fn_v = self.getPropStr(self.map_proto, prop_name);
                if (fn_v.isNonNullGcRef()) return self.invokeCallable(fn_v, recv, args, out_val) == .completed;
            }
        }

        // Set methods
        if (JsSet.isSet(&self.heap, ref)) {
            const va = JsSet.valsArr(&self.heap, ref) orelse return false;
            const k = if (args.len >= 1) args[0] else DynVal.undefined_val;
            if (std.mem.eql(u8, prop_name, "add")) {
                const len = JsArray.length(&self.heap, va);
                for (0..len) |i| {
                    if (self.sameValueZero(JsArray.getElem(&self.heap, va, @intCast(i)), k)) {
                        out_val.* = recv;
                        return true;
                    }
                }
                _ = JsArray.push(&self.heap, self.arena, va, k);
                out_val.* = recv;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "has")) {
                const len = JsArray.length(&self.heap, va);
                for (0..len) |i| {
                    if (self.sameValueZero(JsArray.getElem(&self.heap, va, @intCast(i)), k)) {
                        out_val.* = DynVal.true_val;
                        return true;
                    }
                }
                out_val.* = DynVal.false_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "delete")) {
                const len = JsArray.length(&self.heap, va);
                for (0..len) |i| {
                    if (self.sameValueZero(JsArray.getElem(&self.heap, va, @intCast(i)), k)) {
                        var j = i;
                        while (j + 1 < len) : (j += 1) {
                            _ = JsArray.setElem(&self.heap, self.arena, va, @intCast(j), JsArray.getElem(&self.heap, va, @intCast(j + 1)));
                        }
                        JsArray.setLength(&self.heap, va, len - 1);
                        out_val.* = DynVal.true_val;
                        return true;
                    }
                }
                out_val.* = DynVal.false_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "clear")) {
                JsArray.setLength(&self.heap, va, 0);
                out_val.* = DynVal.undefined_val;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "values") or std.mem.eql(u8, prop_name, "keys")) {
                out_val.* = DynVal.fromGcRef(va);
                return true;
            }
            if (!self.set_proto.isNull()) {
                const fn_v = self.getPropStr(self.set_proto, prop_name);
                if (fn_v.isNonNullGcRef()) return self.invokeCallableSync(fn_v, recv, args, out_val) == .completed;
            }
        }

        // Array methods (check Array.prototype first for self-hosted HOFs, then built-ins)
        if (JsArray.isArray(&self.heap, ref)) {
            if (!self.array_proto.isNull()) {
                const proto_fn = self.getPropStr(self.array_proto, prop_name);
                if (proto_fn.isNonNullGcRef()) {
                    return self.invokeCallableSync(proto_fn, recv, args, out_val) == .completed;
                }
            }
            if (std.mem.eql(u8, prop_name, "shift")) {
                const len = JsArray.length(&self.heap, ref);
                if (len == 0) {
                    out_val.* = DynVal.undefined_val;
                    return true;
                }
                const first = JsArray.getElem(&self.heap, ref, 0);
                var i: u32 = 0;
                while (i + 1 < len) : (i += 1) {
                    _ = JsArray.setElem(&self.heap, self.arena, ref, i, JsArray.getElem(&self.heap, ref, i + 1));
                }
                JsArray.setLength(&self.heap, ref, len - 1);
                out_val.* = first;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "unshift")) {
                const old_len = JsArray.length(&self.heap, ref);
                const add_n: u32 = @intCast(args.len);
                if (add_n > 0) {
                    var i: u32 = old_len;
                    while (i > 0) {
                        i -= 1;
                        _ = JsArray.setElem(&self.heap, self.arena, ref, i + add_n, JsArray.getElem(&self.heap, ref, i));
                    }
                    for (args, 0..) |a, ai| {
                        _ = JsArray.setElem(&self.heap, self.arena, ref, @intCast(ai), a);
                    }
                }
                out_val.* = DynVal.fromInt32(@intCast(old_len + add_n));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "splice")) {
                const len_i: i32 = @intCast(JsArray.length(&self.heap, ref));
                var st: i32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                if (st < 0) st = @max(0, len_i + st);
                const su: u32 = @intCast(@min(@max(st, 0), len_i));
                const del_raw: i32 = if (args.len >= 2) @intFromFloat(self.toNumber(args[1])) else (len_i - @as(i32, @intCast(su)));
                const del_n: u32 = @intCast(@min(@max(del_raw, 0), len_i - @as(i32, @intCast(su))));
                const ins_args = if (args.len > 2) args[2..] else &[_]DynVal{};
                const removed = JsArray.alloc(&self.heap, @intCast(@max(del_n, 2))) orelse return false;
                for (0..del_n) |k| {
                    _ = JsArray.push(&self.heap, self.arena, removed, JsArray.getElem(&self.heap, ref, su + @as(u32, @intCast(k))));
                }
                // Build tail copy
                const tail_start = su + del_n;
                const tail_len = @as(u32, @intCast(len_i)) - tail_start;
                var tail: arena_mod.PalVec(DynVal) = .{};
                defer tail.deinit(self.arena);
                for (0..tail_len) |k| _ = tail.append(self.arena, JsArray.getElem(&self.heap, ref, tail_start + @as(u32, @intCast(k))));
                var w = su;
                for (ins_args) |iv| {
                    _ = JsArray.setElem(&self.heap, self.arena, ref, w, iv);
                    w += 1;
                }
                for (tail.items) |tv| {
                    _ = JsArray.setElem(&self.heap, self.arena, ref, w, tv);
                    w += 1;
                }
                JsArray.setLength(&self.heap, ref, w);
                out_val.* = DynVal.fromGcRef(removed);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "concat")) {
                const out_arr = JsArray.alloc(&self.heap, @intCast(@max(JsArray.length(&self.heap, ref), 4))) orelse return false;
                for (0..JsArray.length(&self.heap, ref)) |i| {
                    _ = JsArray.push(&self.heap, self.arena, out_arr, JsArray.getElem(&self.heap, ref, @intCast(i)));
                }
                for (args) |a| {
                    if (a.asGcRef()) |ar| {
                        if (JsArray.isArray(&self.heap, ar)) {
                            for (0..JsArray.length(&self.heap, ar)) |j| {
                                _ = JsArray.push(&self.heap, self.arena, out_arr, JsArray.getElem(&self.heap, ar, @intCast(j)));
                            }
                            continue;
                        }
                    }
                    _ = JsArray.push(&self.heap, self.arena, out_arr, a);
                }
                out_val.* = DynVal.fromGcRef(out_arr);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "reverse")) {
                const len = JsArray.length(&self.heap, ref);
                var i: u32 = 0;
                while (i < len / 2) : (i += 1) {
                    const a = JsArray.getElem(&self.heap, ref, i);
                    const b_v = JsArray.getElem(&self.heap, ref, len - 1 - i);
                    _ = JsArray.setElem(&self.heap, self.arena, ref, i, b_v);
                    _ = JsArray.setElem(&self.heap, self.arena, ref, len - 1 - i, a);
                }
                out_val.* = recv;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "sort")) {
                const len = JsArray.length(&self.heap, ref);
                const cmp_fn: ?DynVal = if (args.len >= 1 and args[0].isNonNullGcRef()) args[0] else null;
                var i: u32 = 1;
                while (i < len) : (i += 1) {
                    const key = JsArray.getElem(&self.heap, ref, i);
                    var j: i32 = @as(i32, @intCast(i)) - 1;
                    while (j >= 0) : (j -= 1) {
                        const cur = JsArray.getElem(&self.heap, ref, @intCast(j));
                        var gt = false;
                        if (cmp_fn) |cf| {
                            var cres: DynVal = DynVal.undefined_val;
                            const cargs = [_]DynVal{ cur, key };
                            _ = self.invokeCallable(cf, DynVal.undefined_val, &cargs, &cres);
                            gt = self.toNumber(cres) > 0.0;
                        } else {
                            var sb1: arena_mod.PalVec(u8) = .{};
                            defer sb1.deinit(self.arena);
                            var sb2: arena_mod.PalVec(u8) = .{};
                            defer sb2.deinit(self.arena);
                            self.formatValue(cur, &sb1);
                            self.formatValue(key, &sb2);
                            gt = std.mem.order(u8, sb1.items, sb2.items) == .gt;
                        }
                        if (!gt) break;
                        _ = JsArray.setElem(&self.heap, self.arena, ref, @intCast(j + 1), cur);
                    }
                    _ = JsArray.setElem(&self.heap, self.arena, ref, @intCast(j + 1), key);
                }
                out_val.* = recv;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "lastIndexOf")) {
                const target = if (args.len >= 1) args[0] else DynVal.undefined_val;
                var i: i32 = @as(i32, @intCast(JsArray.length(&self.heap, ref))) - 1;
                while (i >= 0) : (i -= 1) {
                    if (self.strictEquals(JsArray.getElem(&self.heap, ref, @intCast(i)), target)) {
                        out_val.* = DynVal.fromInt32(i);
                        return true;
                    }
                }
                out_val.* = DynVal.fromInt32(-1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "values")) {
                out_val.* = recv;
                return true;
            }
            if (std.mem.eql(u8, prop_name, "push")) {
                for (args) |a| _ = JsArray.push(&self.heap, self.arena, ref, a);
                out_val.* = DynVal.fromInt32(@intCast(JsArray.length(&self.heap, ref)));
                return true;
            }
            if (std.mem.eql(u8, prop_name, "pop")) {
                out_val.* = JsArray.pop(&self.heap, ref);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "join")) {
                var sep_buf: arena_mod.PalVec(u8) = .{};
                defer sep_buf.deinit(self.arena);
                if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) {
                    self.formatValue(args[0], &sep_buf);
                } else {
                    _ = sep_buf.append(self.arena, ',');
                }
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                const len = JsArray.length(&self.heap, ref);
                for (0..len) |i| {
                    if (i > 0) _ = out_s.appendSlice(self.arena, sep_buf.items);
                    const el = JsArray.getElem(&self.heap, ref, @intCast(i));
                    if (el.bits != DynVal.null_val.bits and el.bits != DynVal.undefined_val.bits) {
                        self.formatValue(el, &out_s);
                    }
                }
                out_val.* = self.makeString(out_s.items);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "slice")) {
                const len_i: i32 = @intCast(JsArray.length(&self.heap, ref));
                var st: i32 = if (args.len >= 1) @intFromFloat(self.toNumber(args[0])) else 0;
                var en: i32 = if (args.len >= 2) @intFromFloat(self.toNumber(args[1])) else len_i;
                if (st < 0) st = @max(0, len_i + st);
                if (en < 0) en = @max(0, len_i + en);
                const su: u32 = @intCast(@min(@max(st, 0), len_i));
                const eu: u32 = @intCast(@min(@max(en, 0), len_i));
                const out_arr = JsArray.alloc(&self.heap, if (eu > su) @intCast(eu - su) else 4) orelse return false;
                var idx = su;
                while (idx < eu) : (idx += 1) {
                    _ = JsArray.push(&self.heap, self.arena, out_arr, JsArray.getElem(&self.heap, ref, idx));
                }
                out_val.* = DynVal.fromGcRef(out_arr);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "indexOf") or std.mem.eql(u8, prop_name, "includes")) {
                const target = if (args.len >= 1) args[0] else DynVal.undefined_val;
                const is_inc = std.mem.eql(u8, prop_name, "includes");
                const len = JsArray.length(&self.heap, ref);
                for (0..len) |i| {
                    if (self.strictEquals(JsArray.getElem(&self.heap, ref, @intCast(i)), target)) {
                        out_val.* = if (is_inc) DynVal.true_val else DynVal.fromInt32(@intCast(i));
                        return true;
                    }
                }
                out_val.* = if (is_inc) DynVal.false_val else DynVal.fromInt32(-1);
                return true;
            }
            if (std.mem.eql(u8, prop_name, "map") or std.mem.eql(u8, prop_name, "filter") or std.mem.eql(u8, prop_name, "forEach")) {
                if (args.len < 1) return false;
                const cb = args[0];
                const is_map = std.mem.eql(u8, prop_name, "map");
                const is_filter = std.mem.eql(u8, prop_name, "filter");
                const len = JsArray.length(&self.heap, ref);
                const out_arr = if (is_map or is_filter) (JsArray.alloc(&self.heap, @intCast(@max(len, 4))) orelse return false) else GcRef.null_ref;
                for (0..len) |i| {
                    const el = JsArray.getElem(&self.heap, ref, @intCast(i));
                    var cb_res: DynVal = DynVal.undefined_val;
                    const cargs = [_]DynVal{ el, DynVal.fromInt32(@intCast(i)), recv };
                    const st = self.invokeCallable(cb, DynVal.undefined_val, &cargs, &cb_res);
                    if (st != .completed) return false;
                    if (is_map) {
                        _ = JsArray.push(&self.heap, self.arena, out_arr, cb_res);
                    } else if (is_filter and self.isTruthy(cb_res)) {
                        _ = JsArray.push(&self.heap, self.arena, out_arr, el);
                    }
                }
                out_val.* = if (is_map or is_filter) DynVal.fromGcRef(out_arr) else DynVal.undefined_val;
                return true;
            }
        }
        return false;
    }

    pub fn invokeCallable(
        self: *JsRuntime,
        callee: DynVal,
        this_val: DynVal,
        args: []const DynVal,
        out_val: *DynVal,
    ) despatch.HostCallOutcome {
        const ref = callee.asGcRef() orelse return .trap;
        if (JsProxy.isProxy(&self.heap, ref)) {
            const target_v = JsProxy.target(&self.heap, ref);
            const handler_v = JsProxy.handler(&self.heap, ref);
            if (handler_v.asGcRef()) |hr| {
                const trap_fn = self.getPropStr(hr, "apply");
                if (trap_fn.isNonNullGcRef()) {
                    const a_arr = JsArray.alloc(&self.heap, @intCast(@max(args.len, 2))) orelse return .trap;
                    for (args) |av| _ = JsArray.push(&self.heap, self.arena, a_arr, av);
                    const targs = [_]DynVal{ target_v, this_val, DynVal.fromGcRef(a_arr) };
                    return self.invokeCallable(trap_fn, handler_v, &targs, out_val);
                }
            }
            return self.invokeCallable(target_v, this_val, args, out_val);
        }
        if (JsNativeFn.nativeId(&self.heap, ref)) |nid| {
            // Check bound `this_val` stored in slot[1] for Promise setters & bound fns.
            const eff_this = if (JsObject.slotSlice(&self.heap, ref)) |sl|
                (if (sl[1].bits != DynVal.undefined_val.bits) sl[1] else this_val)
            else
                this_val;
            return self.callNative(nid, eff_this, args, out_val);
        }
        if (JsClosure.funcId(&self.heap, ref)) |fid| {
            if (fid == 0x7FFF_FFFF) {
                const sup = JsClosure.superCtor(&self.heap, ref);
                if (sup.isNonNullGcRef()) {
                    return self.invokeCallable(sup, this_val, args, out_val);
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            }
            if (fid >= self.funcs.items.len) return .trap;
            // Generator / async generator function: allocate lazy resumable GenState (ES6 spec: body does not run until first `.next()`)
            const gen_flags: i32 = if (JsObject.slotSlice(&self.heap, ref)) |sl| (sl[3].asInt32() orelse 0) else 0;
            if ((gen_flags & 2) != 0) {
                const is_async_gen = (gen_flags & 1) != 0;
                const parent_env = JsClosure.envRef(&self.heap, ref);
                const call_env = JsObject.allocWithProto(&self.heap, 8, if (parent_env.isNonNullGcRef()) parent_env else DynVal.fromGcRef(self.global_obj)) orelse return .trap;
                const gs = self.arena.create(GenState) orelse return .trap;
                gs.* = .{
                    .env_ref = call_env,
                    .callee_val = callee,
                    .is_async = is_async_gen,
                    .func_id = fid,
                    .this_val = this_val,
                    .init_argc = @min(args.len, 32),
                };
                for (0..gs.init_argc) |i| gs.init_args[i] = args[i];
                const gid: i32 = @intCast(self.gen_states.items.len);
                if (!self.gen_states.append(self.arena, gs)) {
                    self.arena.destroy(gs);
                    return .trap;
                }
                const it_obj = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse return .trap;
                _ = self.setPropStr(it_obj, "_gen_id", DynVal.fromInt32(gid));
                _ = self.setPropStr(it_obj, "_async", DynVal.fromBool(is_async_gen));
                _ = self.setPropStr(it_obj, "next", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_GEN_NEXT, DynVal.fromGcRef(it_obj)) orelse return .trap));
                _ = self.setPropStr(it_obj, "return", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_GEN_RETURN, DynVal.fromGcRef(it_obj)) orelse return .trap));
                _ = self.setPropStr(it_obj, "throw", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_GEN_THROW, DynVal.fromGcRef(it_obj)) orelse return .trap));
                _ = self.setPropStr(it_obj, "@@sym:1", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_ITER_SELF, DynVal.fromGcRef(it_obj)) orelse return .trap));
                _ = self.setPropStr(it_obj, "@@sym:2", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_ITER_SELF, DynVal.fromGcRef(it_obj)) orelse return .trap));
                out_val.* = DynVal.fromGcRef(it_obj);
                return .completed;
            }
            const f = self.funcs.items[fid];
            const env = self.active_env orelse return .trap;
            const fiber = self.active_fiber orelse return .trap;
            const is_arrow = (gen_flags & 4) != 0;
            const is_async_fn = (gen_flags & 1) != 0;

            const saved_depth = fiber.call_depth;
            const parent_env = JsClosure.envRef(&self.heap, ref);
            const eff_this = if (is_arrow)
                (if (parent_env.asGcRef()) |per| self.getPropStr(per, "__this") else DynVal.undefined_val)
            else
                this_val;
            const call_env = JsObject.allocWithProto(&self.heap, 8, if (parent_env.isNonNullGcRef()) parent_env else DynVal.fromGcRef(self.global_obj)) orelse return .trap;
            if (!is_arrow) {
                _ = self.setPropStr(call_env, "__this", this_val);
            }

            var raw_args: [33]u64 = @splat(DynVal.undefined_val.bits);
            raw_args[0] = eff_this.bits;
            const n_copy = @min(args.len, 32);
            for (0..n_copy) |i| raw_args[i + 1] = args[i].bits;
            const pass_n = @max(@as(usize, f.param_count), 1);

            // Async function: run on its own dedicated Fiber so concurrent `await`s never collide!
            if (is_async_fn) {
                const res_p = JsPromise.alloc(&self.heap) orelse return .trap;
                const as = self.arena.create(AsyncState) orelse return .trap;
                as.* = .{
                    .env_ref = call_env,
                    .callee_val = callee,
                    .result_promise = res_p,
                    .init_argc = n_copy,
                };
                for (0..n_copy) |i| as.init_args[i] = args[i];
                const aid: i32 = @intCast(self.async_states.items.len);
                if (!self.async_states.append(self.arena, as)) {
                    self.arena.destroy(as);
                    return .trap;
                }
                if (as.fiber.pushFrame(self.arena, f, raw_args[0..@min(pass_n, raw_args.len)], 0, false) != .none) return .trap;
                self.stepAsyncState(as, aid);
                out_val.* = DynVal.fromGcRef(res_p);
                return .completed;
            }
            // Stackless call: push callee frame directly onto `fiber` and return
            // `.pushed_frame` to `despatch.runFiber` with zero Zig stack recursion!
            if (self.allow_stackless_push) {
                if (fiber.top_frame) |caller_f| {
                    const ret_slot: u32 = if (caller_f.pc > 0) caller_f.pc - 1 else 0;
                    const scope = self.arena.create(JsCallScope) orelse return .trap;
                    var args_copy: []DynVal = &.{};
                    if (args.len > 0) {
                        args_copy = self.arena.allocSlice(DynVal, args.len) orelse {
                            self.arena.destroy(scope);
                            return .trap;
                        };
                        @memcpy(args_copy, args);
                    }
                    scope.* = .{
                        .prev_env = self.cur_env,
                        .prev_callee = self.cur_callee,
                        .prev_args = self.cur_call_args,
                        .args_copy = args_copy,
                    };
                    if (fiber.pushFrame(self.arena, f, raw_args[0..@min(pass_n, raw_args.len)], ret_slot, true) != .none) {
                        if (args_copy.len > 0) self.arena.freeSlice(args_copy);
                        self.arena.destroy(scope);
                        return .trap;
                    }
                    fiber.top_frame.?.user_data = @intFromPtr(scope);
                    self.cur_env = call_env;
                    self.cur_call_args = args_copy;
                    self.cur_callee = callee;
                    return .pushed_frame;
                }
            }

            const prev_env = self.cur_env;
            const prev_args = self.cur_call_args;
            const prev_callee = self.cur_callee;
            self.cur_env = call_env;
            self.cur_call_args = args;
            self.cur_callee = callee;
            defer {
                self.cur_env = prev_env;
                self.cur_call_args = prev_args;
                self.cur_callee = prev_callee;
            }

            if (fiber.pushFrame(self.arena, f, raw_args[0..@min(pass_n, raw_args.len)], 0, false) != .none) return .trap;
            const st = despatch.runFiberUntil(env, fiber, saved_depth);
            switch (st) {
                .completed => {
                    fiber.state = .ready;
                    out_val.* = .{ .bits = fiber.return_value };
                    return .completed;
                },
                .suspended => return .suspend_fiber,
                .trapped => return .trap,
                else => return .completed,
            }
        }
        return .trap;
    }

    /// Pushes a JS closure onto an idle `fiber` (for event-loop callbacks such
    /// as `setTimeout`, `setImmediate`, `process.nextTick`, and microtasks) so
    /// the host can step it stacklessly and suspend/resume across async PAL I/O.
    /// Returns `.pushed_frame` if a closure frame was pushed onto `fiber`,
    /// `.completed` / `.suspend_fiber` / `.trap` for native or async callables.
    pub fn pushCallableOnFiber(
        self: *JsRuntime,
        fiber: *frame_mod.Fiber,
        callee: DynVal,
        this_val: DynVal,
        args: []const DynVal,
        out_val: *DynVal,
    ) despatch.HostCallOutcome {
        const ref = callee.asGcRef() orelse return .trap;
        if (JsClosure.funcId(&self.heap, ref)) |fid| {
            const gen_flags: i32 = if (JsObject.slotSlice(&self.heap, ref)) |sl| (sl[3].asInt32() orelse 0) else 0;
            const is_gen = (gen_flags & 2) != 0;
            const is_async_fn = (gen_flags & 1) != 0;
            if (!is_gen and !is_async_fn and fid < self.funcs.items.len) {
                const f = self.funcs.items[fid];
                const is_arrow = (gen_flags & 4) != 0;
                const parent_env = JsClosure.envRef(&self.heap, ref);
                const eff_this = if (is_arrow)
                    (if (parent_env.asGcRef()) |per| self.getPropStr(per, "__this") else DynVal.undefined_val)
                else
                    this_val;
                const call_env = JsObject.allocWithProto(&self.heap, 8, if (parent_env.isNonNullGcRef()) parent_env else DynVal.fromGcRef(self.global_obj)) orelse return .trap;
                if (!is_arrow) _ = self.setPropStr(call_env, "__this", this_val);

                var raw_args: [33]u64 = @splat(DynVal.undefined_val.bits);
                raw_args[0] = eff_this.bits;
                const n_copy = @min(args.len, 32);
                for (0..n_copy) |i| raw_args[i + 1] = args[i].bits;
                const pass_n = @max(@as(usize, f.param_count), 1);

                const scope = self.arena.create(JsCallScope) orelse return .trap;
                var args_copy: []DynVal = &.{};
                if (args.len > 0) {
                    args_copy = self.arena.allocSlice(DynVal, args.len) orelse {
                        self.arena.destroy(scope);
                        return .trap;
                    };
                    @memcpy(args_copy, args);
                }
                scope.* = .{
                    .prev_env = self.cur_env,
                    .prev_callee = self.cur_callee,
                    .prev_args = self.cur_call_args,
                    .args_copy = args_copy,
                };
                if (fiber.pushFrame(self.arena, f, raw_args[0..@min(pass_n, raw_args.len)], 0, false) != .none) {
                    if (args_copy.len > 0) self.arena.freeSlice(args_copy);
                    self.arena.destroy(scope);
                    return .trap;
                }
                fiber.top_frame.?.user_data = @intFromPtr(scope);
                self.cur_env = call_env;
                self.cur_call_args = args_copy;
                self.cur_callee = callee;
                return .pushed_frame;
            }
        }
        return self.invokeCallable(callee, this_val, args, out_val);
    }

    pub fn invokeCallableSync(
        self: *JsRuntime,
        callee: DynVal,
        this_val: DynVal,
        args: []const DynVal,
        out_val: *DynVal,
    ) despatch.HostCallOutcome {
        const prev = self.allow_stackless_push;
        self.allow_stackless_push = false;
        defer self.allow_stackless_push = prev;
        return self.invokeCallable(callee, this_val, args, out_val);
    }

    pub fn drainMicrotasks(self: *JsRuntime) void {
        var guard: u32 = 0;
        while (self.microtasks.items.len > 0 and guard < 65536) : (guard += 1) {
            const mt = self.microtasks.items[0];
            // Shift queue left (FIFO microtask order)
            const rem = self.microtasks.items.len - 1;
            if (rem > 0) std.mem.copyForwards(Microtask, self.microtasks.items[0..rem], self.microtasks.items[1..]);
            self.microtasks.items.len = rem;
            var out_v: DynVal = DynVal.undefined_val;
            const args = [_]DynVal{mt.arg};
            _ = self.invokeCallableSync(mt.cb, DynVal.undefined_val, &args, &out_v);
        }
    }

    pub fn throwError(self: *JsRuntime, name: []const u8, msg: []const u8) despatch.HostCallOutcome {
        const obj = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)) orelse return .trap;
        _ = self.setPropStr(obj, "name", self.makeString(name));
        _ = self.setPropStr(obj, "message", self.makeString(msg));
        return self.throwException(DynVal.fromGcRef(obj));
    }

    pub fn throwException(self: *JsRuntime, err_val: DynVal) despatch.HostCallOutcome {
        self.last_exception = err_val;
        self.has_exception = true;
        if (self.active_fiber) |fiber| {
            var idx: usize = self.try_stack.items.len;
            while (idx > 0) {
                idx -= 1;
                const h = self.try_stack.items[idx];
                if (h.fiber != fiber) continue;
                // Remove entry `idx` from try_stack preserving order
                const rem = self.try_stack.items.len - 1;
                if (idx < rem) std.mem.copyForwards(TryHandler, self.try_stack.items[idx..rem], self.try_stack.items[idx + 1 ..]);
                self.try_stack.items.len = rem;
                while (fiber.call_depth > h.frame_depth) {
                    if (fiber.top_frame) |tf| {
                        if (tf.user_data != 0) {
                            var dummy: u64 = 0;
                            onFramePop(self, tf.user_data, &dummy);
                            tf.user_data = 0;
                        }
                    }
                    _ = fiber.popFrame(self.arena);
                }
                if (fiber.top_frame) |tf| {
                    if (h.catch_blk_idx < tf.func.blocks.items.len) {
                        const cblk = tf.func.blocks.items[h.catch_blk_idx];
                        self.cur_env = h.saved_env;
                        tf.pc = cblk.first_inst;
                        return .completed;
                    }
                }
                break;
            }
        }
        return .trap;
    }

    pub fn settlePromiseAndQueue(self: *JsRuntime, p_ref: GcRef, fulfilled: bool, val: DynVal) void {
        const st = if (fulfilled) JsPromise.STATE_FULFILLED else JsPromise.STATE_REJECTED;
        if (JsPromise.settle(&self.heap, self.arena, p_ref, st, val)) {
            if (JsObject.slotSlice(&self.heap, p_ref)) |slots| {
                const arr_slot = if (fulfilled) slots[2] else slots[3];
                if (arr_slot.asGcRef()) |arr_ref| {
                    const len = JsArray.length(&self.heap, arr_ref);
                    for (0..len) |i| {
                        _ = self.microtasks.append(self.arena, .{ .cb = JsArray.getElem(&self.heap, arr_ref, @intCast(i)), .arg = val });
                    }
                }
            }
        }
    }

    fn stepAsyncState(self: *JsRuntime, as: *AsyncState, aid: i32) void {
        const env = self.active_env orelse return;
        const prev_fiber = self.active_fiber;
        const prev_env = self.cur_env;
        const prev_args = self.cur_call_args;
        const prev_callee = self.cur_callee;
        const prev_await = self.awaiting_promise;
        self.active_fiber = &as.fiber;
        self.cur_env = as.env_ref;
        self.cur_call_args = as.init_args[0..as.init_argc];
        self.cur_callee = as.callee_val;
        self.awaiting_promise = GcRef.null_ref;
        defer {
            self.active_fiber = prev_fiber;
            self.cur_env = prev_env;
            self.cur_call_args = prev_args;
            self.cur_callee = prev_callee;
            self.awaiting_promise = prev_await;
        }
        var st = despatch.runFiber(env, &as.fiber);
        while (st == .suspended and self.awaiting_promise.isNull() and as.fiber.suspend_reason == 0xFFFF) {
            as.fiber.state = .ready;
            as.fiber.budget_remaining = 65536;
            st = despatch.runFiber(env, &as.fiber);
        }
        if (st == .completed) {
            as.done = true;
            var rv: DynVal = .{ .bits = as.fiber.return_value };
            if (rv.asGcRef()) |pr| {
                if (JsPromise.isPromise(&self.heap, pr)) {
                    const pst = JsPromise.state(&self.heap, pr);
                    if (pst == JsPromise.STATE_FULFILLED) {
                        rv = JsPromise.value(&self.heap, pr);
                    } else if (pst == JsPromise.STATE_REJECTED) {
                        as.fiber.deinit(self.arena);
                        self.settlePromiseAndQueue(as.result_promise, false, JsPromise.value(&self.heap, pr));
                        return;
                    }
                }
            }
            as.fiber.deinit(self.arena);
            self.settlePromiseAndQueue(as.result_promise, true, rv);
        } else if (st == .suspended and !self.awaiting_promise.isNull()) {
            const awaited = self.awaiting_promise;
            self.awaiting_promise = GcRef.null_ref;
            if (JsObject.slotSlice(&self.heap, awaited)) |slots| {
                const ok_cb = JsNativeFn.alloc(&self.heap, NATIVE_ASYNC_RESUME_OK, DynVal.fromInt32(aid)) orelse return;
                const err_cb = JsNativeFn.alloc(&self.heap, NATIVE_ASYNC_RESUME_ERR, DynVal.fromInt32(aid)) orelse return;
                if (slots[2].asGcRef()) |fa| _ = JsArray.push(&self.heap, self.arena, fa, DynVal.fromGcRef(ok_cb));
                if (slots[3].asGcRef()) |ra| _ = JsArray.push(&self.heap, self.arena, ra, DynVal.fromGcRef(err_cb));
            }
        } else if (st == .suspended) {
            // Suspended on an async host PAL I/O op (`pending_io`): enqueue this
            // async fiber so `NodeGuest.step()` resumes all parked async fibers in FIFO order.
            var already = false;
            for (self.suspended_async_ids.items) |existing| {
                if (existing == aid) {
                    already = true;
                    break;
                }
            }
            if (!already) _ = self.suspended_async_ids.append(self.arena, aid);
        } else {
            as.done = true;
            const err_v = if (self.has_exception) self.last_exception else DynVal.undefined_val;
            self.has_exception = false;
            as.fiber.deinit(self.arena);
            self.settlePromiseAndQueue(as.result_promise, false, err_v);
        }
    }

    pub fn activeAsyncId(self: *const JsRuntime) ?i32 {
        const af = self.active_fiber orelse return null;
        for (self.async_states.items, 0..) |as, idx| {
            if (&as.fiber == af) return @intCast(idx);
        }
        return null;
    }

    pub fn resumeAsyncById(self: *JsRuntime, aid: i32, ok: bool, val: DynVal) void {
        // Remove `aid` from `suspended_async_ids` if present.
        var wi: usize = 0;
        while (wi < self.suspended_async_ids.items.len) {
            if (self.suspended_async_ids.items[wi] == aid) {
                const rem = self.suspended_async_ids.items.len - 1;
                if (wi < rem) std.mem.copyForwards(i32, self.suspended_async_ids.items[wi..rem], self.suspended_async_ids.items[wi + 1 ..]);
                self.suspended_async_ids.items.len = rem;
            } else {
                wi += 1;
            }
        }
        if (aid < 0 or @as(usize, @intCast(aid)) >= self.async_states.items.len) return;
        const as = self.async_states.items[@intCast(aid)];
        if (as.done) return;
        if (ok) {
            _ = as.fiber.resumeWithHostResult(val.bits);
            self.stepAsyncState(as, aid);
        } else {
            const prev_fiber = self.active_fiber;
            const prev_env = self.cur_env;
            const prev_callee = self.cur_callee;
            self.active_fiber = &as.fiber;
            self.cur_env = as.env_ref;
            self.cur_callee = as.callee_val;
            const th = self.throwException(val);
            self.active_fiber = prev_fiber;
            self.cur_env = prev_env;
            self.cur_callee = prev_callee;
            if (th == .completed) {
                as.fiber.state = .ready;
                self.stepAsyncState(as, aid);
            } else {
                as.done = true;
                as.fiber.deinit(self.arena);
                self.settlePromiseAndQueue(as.result_promise, false, val);
            }
        }
    }

    pub fn resumeSuspendedAsync(self: *JsRuntime, ok: bool, val: DynVal) void {
        if (self.suspended_async_ids.items.len == 0) return;
        const aid = self.suspended_async_ids.items[0];
        self.resumeAsyncById(aid, ok, val);
    }

    fn callNative(
        self: *JsRuntime,
        nid: u32,
        this_val: DynVal,
        args: []const DynVal,
        out_val: *DynVal,
    ) despatch.HostCallOutcome {
        @setEvalBranchQuota(10_000);
        if (nid >= 100) {
            if (self.native_fn) |nf| {
                return nf(self.native_ctx, self, nid, this_val, args, out_val);
            }
            out_val.* = DynVal.undefined_val;
            return .completed;
        }
        @setEvalBranchQuota(20000);
        switch (nid) {
            NATIVE_CONSOLE_LOG, NATIVE_CONSOLE_ERROR => {
                var line: arena_mod.PalVec(u8) = .{};
                defer line.deinit(self.arena);
                for (args, 0..) |a, idx| {
                    if (idx > 0) _ = line.append(self.arena, ' ');
                    self.formatValue(a, &line);
                }
                _ = line.append(self.arena, '\n');
                if (self.output_fn) |ofn| {
                    ofn(self.output_ctx, nid == NATIVE_CONSOLE_ERROR, line.items);
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_OBJECT_KEYS => {
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ref| {
                        if (JsObject.isObject(&self.heap, ref)) {
                            if (self.heap.headerPtr(ref)) |hdr| {
                                var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                                defer keys.deinit(self.arena);
                                _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                                for (keys.items) |k| {
                                    if (!JsObject.hasOwnProp(&self.heap, &self.shapes, ref, k)) continue;
                                    if (self.atoms.slice(k)) |ks| {
                                        if (std.mem.startsWith(u8, ks, "@@sym:")) continue;
                                        _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(ks));
                                    }
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_OBJECT_ASSIGN => {
                if (args.len == 0) {
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                const dst = args[0].asGcRef() orelse {
                    out_val.* = args[0];
                    return .completed;
                };
                for (args[1..]) |src_v| {
                    const src = src_v.asGcRef() orelse continue;
                    if (!JsObject.isObject(&self.heap, src)) continue;
                    const hdr = self.heap.headerPtr(src) orelse continue;
                    var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                    defer keys.deinit(self.arena);
                    _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                    for (keys.items) |k| {
                        if (JsObject.getOwnProp(&self.heap, &self.shapes, src, k)) |pv| {
                            _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, dst, k, pv);
                        }
                    }
                }
                out_val.* = args[0];
                return .completed;
            },
            NATIVE_OBJECT_CREATE => {
                const proto = if (args.len >= 1) args[0] else DynVal.null_val;
                const obj = JsObject.allocWithProto(&self.heap, 8, proto) orelse return .trap;
                out_val.* = DynVal.fromGcRef(obj);
                return .completed;
            },
            NATIVE_ARRAY_IS_ARRAY => {
                const is_a = if (args.len >= 1) blk: {
                    const r = args[0].asGcRef() orelse break :blk false;
                    break :blk JsArray.isArray(&self.heap, r);
                } else false;
                out_val.* = DynVal.fromBool(is_a);
                return .completed;
            },
            NATIVE_JSON_STRINGIFY => {
                var buf: arena_mod.PalVec(u8) = .{};
                defer buf.deinit(self.arena);
                const v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                self.stringifyJson(v, &buf, 0);
                out_val.* = self.makeString(buf.items);
                return .completed;
            },
            NATIVE_JSON_PARSE => {
                if (args.len < 1) {
                    const err_o = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)) orelse return .trap;
                    _ = self.setPropStr(err_o, "name", self.makeString("SyntaxError"));
                    _ = self.setPropStr(err_o, "message", self.makeString("Unexpected end of JSON input"));
                    return self.throwException(DynVal.fromGcRef(err_o));
                }
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                self.formatValue(args[0], &sbuf);
                const StrictJsonParser = struct {
                    rt: *JsRuntime,
                    src: []const u8,
                    pos: usize = 0,

                    fn skipWs(p: *@This()) void {
                        while (p.pos < p.src.len) {
                            switch (p.src[p.pos]) {
                                ' ', '\t', '\r', '\n' => p.pos += 1,
                                else => break,
                            }
                        }
                    }

                    fn parseString(p: *@This()) ?[]u8 {
                        if (p.pos >= p.src.len or p.src[p.pos] != '"') return null;
                        p.pos += 1;
                        var out: arena_mod.PalVec(u8) = .{};
                        while (p.pos < p.src.len) {
                            const c = p.src[p.pos];
                            p.pos += 1;
                            if (c == '"') return out.items;
                            if (c < 0x20) {
                                out.deinit(p.rt.arena);
                                return null;
                            }
                            if (c == '\\') {
                                if (p.pos >= p.src.len) {
                                    out.deinit(p.rt.arena);
                                    return null;
                                }
                                const e = p.src[p.pos];
                                p.pos += 1;
                                switch (e) {
                                    '"', '\\', '/' => _ = out.append(p.rt.arena, e),
                                    'b' => _ = out.append(p.rt.arena, 0x08),
                                    'f' => _ = out.append(p.rt.arena, 0x0c),
                                    'n' => _ = out.append(p.rt.arena, '\n'),
                                    'r' => _ = out.append(p.rt.arena, '\r'),
                                    't' => _ = out.append(p.rt.arena, '\t'),
                                    'u' => {
                                        if (p.pos + 4 > p.src.len) {
                                            out.deinit(p.rt.arena);
                                            return null;
                                        }
                                        const cp = std.fmt.parseInt(u21, p.src[p.pos .. p.pos + 4], 16) catch {
                                            out.deinit(p.rt.arena);
                                            return null;
                                        };
                                        p.pos += 4;
                                        var ubuf: [4]u8 = undefined;
                                        const ul = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                                        if (ul > 0) _ = out.appendSlice(p.rt.arena, ubuf[0..ul]);
                                    },
                                    else => {
                                        out.deinit(p.rt.arena);
                                        return null;
                                    },
                                }
                            } else {
                                _ = out.append(p.rt.arena, c);
                            }
                        }
                        out.deinit(p.rt.arena);
                        return null;
                    }

                    fn parseValue(p: *@This(), depth: u32) ?DynVal {
                        if (depth > 128) return null;
                        p.skipWs();
                        if (p.pos >= p.src.len) return null;
                        const ch = p.src[p.pos];
                        if (ch == '{') {
                            p.pos += 1;
                            const obj = JsObject.allocWithProto(&p.rt.heap, 8, DynVal.fromGcRef(p.rt.object_proto)) orelse return null;
                            p.skipWs();
                            if (p.pos < p.src.len and p.src[p.pos] == '}') {
                                p.pos += 1;
                                return DynVal.fromGcRef(obj);
                            }
                            while (true) {
                                p.skipWs();
                                const key = p.parseString() orelse return null;
                                defer p.rt.arena.freeSlice(key);
                                p.skipWs();
                                if (p.pos >= p.src.len or p.src[p.pos] != ':') return null;
                                p.pos += 1;
                                const val = p.parseValue(depth + 1) orelse return null;
                                _ = p.rt.setPropStr(obj, key, val);
                                p.skipWs();
                                if (p.pos >= p.src.len) return null;
                                if (p.src[p.pos] == '}') {
                                    p.pos += 1;
                                    return DynVal.fromGcRef(obj);
                                }
                                if (p.src[p.pos] != ',') return null;
                                p.pos += 1;
                            }
                        }
                        if (ch == '[') {
                            p.pos += 1;
                            const arr = JsArray.alloc(&p.rt.heap, 4) orelse return null;
                            p.skipWs();
                            if (p.pos < p.src.len and p.src[p.pos] == ']') {
                                p.pos += 1;
                                return DynVal.fromGcRef(arr);
                            }
                            while (true) {
                                const val = p.parseValue(depth + 1) orelse return null;
                                _ = JsArray.push(&p.rt.heap, p.rt.arena, arr, val);
                                p.skipWs();
                                if (p.pos >= p.src.len) return null;
                                if (p.src[p.pos] == ']') {
                                    p.pos += 1;
                                    return DynVal.fromGcRef(arr);
                                }
                                if (p.src[p.pos] != ',') return null;
                                p.pos += 1;
                            }
                        }
                        if (ch == '"') {
                            const s = p.parseString() orelse return null;
                            defer p.rt.arena.freeSlice(s);
                            return p.rt.makeString(s);
                        }
                        if (std.mem.startsWith(u8, p.src[p.pos..], "true")) {
                            p.pos += 4;
                            return DynVal.true_val;
                        }
                        if (std.mem.startsWith(u8, p.src[p.pos..], "false")) {
                            p.pos += 5;
                            return DynVal.false_val;
                        }
                        if (std.mem.startsWith(u8, p.src[p.pos..], "null")) {
                            p.pos += 4;
                            return DynVal.null_val;
                        }
                        if (ch == '-' or (ch >= '0' and ch <= '9')) {
                            const start = p.pos;
                            if (p.src[p.pos] == '-') p.pos += 1;
                            if (p.pos >= p.src.len or p.src[p.pos] < '0' or p.src[p.pos] > '9') return null;
                            if (p.src[p.pos] == '0') {
                                p.pos += 1;
                            } else {
                                while (p.pos < p.src.len and p.src[p.pos] >= '0' and p.src[p.pos] <= '9') : (p.pos += 1) {}
                            }
                            if (p.pos < p.src.len and p.src[p.pos] == '.') {
                                p.pos += 1;
                                if (p.pos >= p.src.len or p.src[p.pos] < '0' or p.src[p.pos] > '9') return null;
                                while (p.pos < p.src.len and p.src[p.pos] >= '0' and p.src[p.pos] <= '9') : (p.pos += 1) {}
                            }
                            if (p.pos < p.src.len and (p.src[p.pos] == 'e' or p.src[p.pos] == 'E')) {
                                p.pos += 1;
                                if (p.pos < p.src.len and (p.src[p.pos] == '+' or p.src[p.pos] == '-')) p.pos += 1;
                                if (p.pos >= p.src.len or p.src[p.pos] < '0' or p.src[p.pos] > '9') return null;
                                while (p.pos < p.src.len and p.src[p.pos] >= '0' and p.src[p.pos] <= '9') : (p.pos += 1) {}
                            }
                            const n = lex_mod.parseFloatFreestanding(p.src[start..p.pos]) orelse return null;
                            return fromNumber(n);
                        }
                        return null;
                    }
                };
                var jp: StrictJsonParser = .{ .rt = self, .src = sbuf.items };
                const parsed_opt = jp.parseValue(0);
                jp.skipWs();
                if (parsed_opt == null or jp.pos != jp.src.len) {
                    const err_o = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.error_proto)) orelse return .trap;
                    _ = self.setPropStr(err_o, "name", self.makeString("SyntaxError"));
                    _ = self.setPropStr(err_o, "message", self.makeString("Unexpected token in JSON"));
                    return self.throwException(DynVal.fromGcRef(err_o));
                }
                out_val.* = parsed_opt.?;
                return .completed;
            },
            NATIVE_MATH_FLOOR => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(freestandingFloor(x));
                return .completed;
            },
            NATIVE_MATH_CEIL => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(freestandingCeil(x));
                return .completed;
            },
            NATIVE_MATH_ROUND => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(freestandingRound(x));
                return .completed;
            },
            NATIVE_MATH_ABS => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(@abs(x));
                return .completed;
            },
            NATIVE_MATH_SQRT => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(@sqrt(x));
                return .completed;
            },
            NATIVE_MATH_MIN, NATIVE_MATH_MAX => {
                const is_min = (nid == NATIVE_MATH_MIN);
                if (args.len == 0) {
                    out_val.* = DynVal.fromFloat(if (is_min) std.math.inf(f64) else -std.math.inf(f64));
                    return .completed;
                }
                var acc = self.toNumber(args[0]);
                for (args[1..]) |a| {
                    const v = self.toNumber(a);
                    acc = if (is_min) @min(acc, v) else @max(acc, v);
                }
                out_val.* = fromNumber(acc);
                return .completed;
            },
            NATIVE_PARSE_INT => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                const radix_i: i32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits)
                    @intFromFloat(freestandingTrunc(self.toNumber(args[1])))
                else
                    0;
                out_val.* = fromNumber(parseIntPrefix(sbuf.items, radix_i));
                return .completed;
            },
            NATIVE_STRING_CTOR => {
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |sr| {
                        if (JsSymbol.symId(&self.heap, sr) != null) {
                            var dbuf: arena_mod.PalVec(u8) = .{};
                            defer dbuf.deinit(self.arena);
                            _ = dbuf.appendSlice(self.arena, "Symbol(");
                            const dv = JsSymbol.description(&self.heap, sr);
                            if (dv.bits != DynVal.undefined_val.bits) self.formatValue(dv, &dbuf);
                            _ = dbuf.append(self.arena, ')');
                            out_val.* = self.makeString(dbuf.items);
                            return .completed;
                        }
                    }
                }
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                out_val.* = self.makeString(sbuf.items);
                return .completed;
            },
            NATIVE_NUMBER_CTOR => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else 0.0;
                out_val.* = fromNumber(x);
                return .completed;
            },
            NATIVE_BOOLEAN_CTOR => {
                const b = if (args.len >= 1) self.isTruthy(args[0]) else false;
                out_val.* = DynVal.fromBool(b);
                return .completed;
            },
            NATIVE_ERROR_CTOR, NATIVE_TYPE_ERROR_CTOR, NATIVE_RANGE_ERROR_CTOR, NATIVE_SYNTAX_ERROR_CTOR, NATIVE_REF_ERROR_CTOR, NATIVE_URI_ERROR_CTOR, NATIVE_EVAL_ERROR_CTOR, NATIVE_AGGREGATE_ERROR_CTOR => {
                const ename: []const u8 = switch (nid) {
                    NATIVE_TYPE_ERROR_CTOR => "TypeError",
                    NATIVE_RANGE_ERROR_CTOR => "RangeError",
                    NATIVE_SYNTAX_ERROR_CTOR => "SyntaxError",
                    NATIVE_REF_ERROR_CTOR => "ReferenceError",
                    NATIVE_URI_ERROR_CTOR => "URIError",
                    NATIVE_EVAL_ERROR_CTOR => "EvalError",
                    NATIVE_AGGREGATE_ERROR_CTOR => "AggregateError",
                    else => "Error",
                };
                const is_agg = (nid == NATIVE_AGGREGATE_ERROR_CTOR);
                const msg_arg_idx: usize = if (is_agg) 1 else 0;
                const obj = JsObject.allocWithProto(&self.heap, 6, DynVal.fromGcRef(self.error_proto)) orelse return .trap;
                _ = self.setPropStr(obj, "name", self.makeString(ename));
                if (is_agg) {
                    const errs_arr = if (args.len >= 1 and args[0].isNonNullGcRef()) args[0] else DynVal.fromGcRef(JsArray.alloc(&self.heap, 2) orelse return .trap);
                    _ = self.setPropStr(obj, "errors", errs_arr);
                }
                var mbuf: arena_mod.PalVec(u8) = .{};
                defer mbuf.deinit(self.arena);
                if (args.len > msg_arg_idx and args[msg_arg_idx].bits != DynVal.undefined_val.bits) {
                    self.formatValue(args[msg_arg_idx], &mbuf);
                }
                _ = self.setPropStr(obj, "message", self.makeString(mbuf.items));
                var stbuf: arena_mod.PalVec(u8) = .{};
                defer stbuf.deinit(self.arena);
                _ = stbuf.appendSlice(self.arena, ename);
                if (mbuf.items.len > 0) {
                    _ = stbuf.appendSlice(self.arena, ": ");
                    _ = stbuf.appendSlice(self.arena, mbuf.items);
                }
                if (self.active_fiber) |fiber| {
                    var cur = fiber.top_frame;
                    var depth: u32 = 0;
                    while (cur != null and depth < 16) : (depth += 1) {
                        const fr = cur.?;
                        _ = stbuf.appendSlice(self.arena, "\n    at fn#");
                        var nbuf: [24]u8 = undefined;
                        _ = stbuf.appendSlice(self.arena, formatI64Freestanding(fr.func.id, &nbuf));
                        _ = stbuf.appendSlice(self.arena, " (pc=");
                        _ = stbuf.appendSlice(self.arena, formatI64Freestanding(fr.pc, &nbuf));
                        _ = stbuf.append(self.arena, ')');
                        cur = fr.prev;
                    }
                }
                _ = self.setPropStr(obj, "stack", self.makeString(stbuf.items));
                out_val.* = DynVal.fromGcRef(obj);
                return .completed;
            },
            NATIVE_BUFFER_FROM => {
                if (args.len < 1) {
                    out_val.* = DynVal.fromGcRef(JsBuffer.alloc(&self.heap, 0) orelse return .trap);
                    return .completed;
                }
                if (args[0].asGcRef()) |r| {
                    if (JsBuffer.sliceMut(&self.heap, r)) |b| {
                        out_val.* = DynVal.fromGcRef(JsBuffer.fromBytes(&self.heap, b) orelse return .trap);
                        return .completed;
                    }
                    if (JsArray.isArray(&self.heap, r)) {
                        const len = JsArray.length(&self.heap, r);
                        const nb = JsBuffer.alloc(&self.heap, len) orelse return .trap;
                        const dst = JsBuffer.sliceMut(&self.heap, nb) orelse return .trap;
                        for (0..len) |i| {
                            const v = JsArray.getElem(&self.heap, r, @intCast(i));
                            dst[i] = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(v))))));
                        }
                        out_val.* = DynVal.fromGcRef(nb);
                        return .completed;
                    }
                }
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                self.formatValue(args[0], &sbuf);
                out_val.* = DynVal.fromGcRef(JsBuffer.fromBytes(&self.heap, sbuf.items) orelse return .trap);
                return .completed;
            },
            NATIVE_BUFFER_ALLOC => {
                const n: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                out_val.* = DynVal.fromGcRef(JsBuffer.alloc(&self.heap, n) orelse return .trap);
                return .completed;
            },
            NATIVE_BUFFER_IS_BUFFER => {
                const is_b = if (args.len >= 1) blk: {
                    const r = args[0].asGcRef() orelse break :blk false;
                    break :blk JsBuffer.isBuffer(&self.heap, r);
                } else false;
                out_val.* = DynVal.fromBool(is_b);
                return .completed;
            },
            NATIVE_BUFFER_CONCAT => {
                var total: usize = 0;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |arr_r| {
                        if (JsArray.isArray(&self.heap, arr_r)) {
                            const len = JsArray.length(&self.heap, arr_r);
                            for (0..len) |i| {
                                if (JsArray.getElem(&self.heap, arr_r, @intCast(i)).asGcRef()) |br| {
                                    if (JsBuffer.sliceMut(&self.heap, br)) |bs| total += bs.len;
                                }
                            }
                            const nb = JsBuffer.alloc(&self.heap, total) orelse return .trap;
                            const dst = JsBuffer.sliceMut(&self.heap, nb) orelse return .trap;
                            var off: usize = 0;
                            for (0..len) |i| {
                                if (JsArray.getElem(&self.heap, arr_r, @intCast(i)).asGcRef()) |br| {
                                    if (JsBuffer.sliceMut(&self.heap, br)) |bs| {
                                        @memcpy(dst[off .. off + bs.len], bs);
                                        off += bs.len;
                                    }
                                }
                            }
                            out_val.* = DynVal.fromGcRef(nb);
                            return .completed;
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(JsBuffer.alloc(&self.heap, 0) orelse return .trap);
                return .completed;
            },
            NATIVE_EVAL => {
                if (args.len < 1) {
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                self.formatValue(args[0], &sbuf);
                if (self.allow_stackless_push) {
                    if (self.active_fiber) |fiber| {
                        if (fiber.top_frame) |caller_f| {
                            const base_id: u32 = @intCast(self.funcs.items.len);
                            var prog: parser_mod.JsProgram = .{};
                            var comp = parser_mod.ProgramCompiler.init(self.arena, &self.atoms, sbuf.items, &prog, base_id);
                            defer comp.deinit();
                            if (comp.compileProgram() != .none) {
                                prog.deinit(self.arena);
                                return .trap;
                            }
                            for (prog.funcs.items) |f| {
                                if (!self.funcs.append(self.arena, f)) return .trap;
                            }
                            prog.funcs.deinit(self.arena);
                            const entry_f = self.funcs.items[prog.entry_func];
                            const ret_slot: u32 = if (caller_f.pc > 0) caller_f.pc - 1 else 0;
                            const scope = self.arena.create(JsCallScope) orelse return .trap;
                            scope.* = .{
                                .prev_env = self.cur_env,
                                .prev_callee = self.cur_callee,
                                .prev_args = self.cur_call_args,
                            };
                            const this_arg = [_]u64{DynVal.fromGcRef(self.global_obj).bits};
                            if (fiber.pushFrame(self.arena, entry_f, &this_arg, ret_slot, true) != .none) {
                                self.arena.destroy(scope);
                                return .trap;
                            }
                            fiber.top_frame.?.user_data = @intFromPtr(scope);
                            return .pushed_frame;
                        }
                    }
                }
                const r = self.evalScript(sbuf.items);
                if (r.isErr()) return .trap;
                out_val.* = .{ .bits = r.ok };
                return .completed;
            },
            NATIVE_PROMISE_CTOR => {
                const p_ref = JsPromise.alloc(&self.heap) orelse return .trap;
                const p_dv = DynVal.fromGcRef(p_ref);
                if (args.len >= 1) {
                    const res_fn = JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_SETTLE_FULFILL, p_dv) orelse return .trap;
                    const rej_fn = JsNativeFn.alloc(&self.heap, NATIVE_PROMISE_SETTLE_REJECT, p_dv) orelse return .trap;
                    var dummy: DynVal = DynVal.undefined_val;
                    const cargs = [_]DynVal{ DynVal.fromGcRef(res_fn), DynVal.fromGcRef(rej_fn) };
                    const st = self.invokeCallable(args[0], DynVal.undefined_val, &cargs, &dummy);
                    if (st == .pushed_frame) {
                        if (self.active_fiber) |fiber| {
                            if (fiber.top_frame) |tf| {
                                if (tf.user_data != 0) {
                                    const scope: *JsCallScope = @ptrFromInt(tf.user_data);
                                    scope.override_ret = p_dv;
                                }
                            }
                        }
                        return .pushed_frame;
                    }
                    if (st == .suspend_fiber or st == .trap) return st;
                }
                out_val.* = p_dv;
                return .completed;
            },
            NATIVE_PROMISE_RESOLVE, NATIVE_PROMISE_REJECT => {
                const v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                if (nid == NATIVE_PROMISE_RESOLVE) {
                    if (v.asGcRef()) |vr| {
                        if (JsPromise.isPromise(&self.heap, vr)) {
                            out_val.* = v;
                            return .completed;
                        }
                    }
                }
                const p_ref = JsPromise.alloc(&self.heap) orelse return .trap;
                const st = if (nid == NATIVE_PROMISE_RESOLVE) JsPromise.STATE_FULFILLED else JsPromise.STATE_REJECTED;
                _ = JsPromise.settle(&self.heap, self.arena, p_ref, st, v);
                out_val.* = DynVal.fromGcRef(p_ref);
                return .completed;
            },
            NATIVE_PROMISE_REACT => {
                const info = this_val.asGcRef() orelse return .completed;
                const next_p = JsArray.getElem(&self.heap, info, 0).asGcRef() orelse return .completed;
                const cb = JsArray.getElem(&self.heap, info, 1);
                const is_fulfill = self.isTruthy(JsArray.getElem(&self.heap, info, 2));
                const is_finally = self.isTruthy(JsArray.getElem(&self.heap, info, 3));
                const val = if (args.len >= 1) args[0] else DynVal.undefined_val;
                if (!cb.isNonNullGcRef()) {
                    self.settlePromiseAndQueue(next_p, is_fulfill, val);
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                const prev_exc = self.has_exception;
                const prev_exc_val = self.last_exception;
                self.has_exception = false;
                var cb_out: DynVal = DynVal.undefined_val;
                const call_args = if (is_finally) &[_]DynVal{} else &[_]DynVal{val};
                const st = self.invokeCallableSync(cb, DynVal.undefined_val, call_args, &cb_out);
                const threw = (st == .trap or self.has_exception);
                const thrown_val = self.last_exception;
                self.has_exception = prev_exc;
                self.last_exception = prev_exc_val;
                self.finishPromiseReaction(next_p, is_fulfill, is_finally, val, threw, if (threw) thrown_val else cb_out);
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_PROMISE_SETTLE_FULFILL, NATIVE_PROMISE_SETTLE_REJECT => {
                if (this_val.asGcRef()) |p_ref| {
                    const v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                    const st = if (nid == NATIVE_PROMISE_SETTLE_FULFILL) JsPromise.STATE_FULFILLED else JsPromise.STATE_REJECTED;
                    if (JsPromise.settle(&self.heap, self.arena, p_ref, st, v)) {
                        if (JsObject.slotSlice(&self.heap, p_ref)) |slots| {
                            const arr_slot = if (st == JsPromise.STATE_FULFILLED) slots[2] else slots[3];
                            if (arr_slot.asGcRef()) |arr_ref| {
                                const len = JsArray.length(&self.heap, arr_ref);
                                for (0..len) |i| {
                                    _ = self.microtasks.append(self.arena, .{ .cb = JsArray.getElem(&self.heap, arr_ref, @intCast(i)), .arg = v });
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_MAP_CTOR => {
                const m = JsMap.alloc(&self.heap) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ar| {
                        if (JsArray.isArray(&self.heap, ar)) {
                            if (JsMap.keysArr(&self.heap, m)) |ka| {
                                if (JsMap.valsArr(&self.heap, m)) |va| {
                                    const len = JsArray.length(&self.heap, ar);
                                    for (0..len) |i| {
                                        if (JsArray.getElem(&self.heap, ar, @intCast(i)).asGcRef()) |pr| {
                                            if (JsArray.isArray(&self.heap, pr)) {
                                                const k = JsArray.getElem(&self.heap, pr, 0);
                                                const v = JsArray.getElem(&self.heap, pr, 1);
                                                var updated = false;
                                                const cl = JsArray.length(&self.heap, ka);
                                                for (0..cl) |j| {
                                                    if (self.sameValueZero(JsArray.getElem(&self.heap, ka, @intCast(j)), k)) {
                                                        _ = JsArray.setElem(&self.heap, self.arena, va, @intCast(j), v);
                                                        updated = true;
                                                        break;
                                                    }
                                                }
                                                if (!updated) {
                                                    _ = JsArray.push(&self.heap, self.arena, ka, k);
                                                    _ = JsArray.push(&self.heap, self.arena, va, v);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(m);
                return .completed;
            },
            NATIVE_SET_CTOR => {
                const s = JsSet.alloc(&self.heap) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ar| {
                        if (JsArray.isArray(&self.heap, ar)) {
                            if (JsSet.valsArr(&self.heap, s)) |va| {
                                const len = JsArray.length(&self.heap, ar);
                                for (0..len) |i| {
                                    const el = JsArray.getElem(&self.heap, ar, @intCast(i));
                                    var dup = false;
                                    const cur_len = JsArray.length(&self.heap, va);
                                    for (0..cur_len) |j| {
                                        if (self.sameValueZero(JsArray.getElem(&self.heap, va, @intCast(j)), el)) {
                                            dup = true;
                                            break;
                                        }
                                    }
                                    if (!dup) _ = JsArray.push(&self.heap, self.arena, va, el);
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(s);
                return .completed;
            },
            NATIVE_UINT8ARRAY_CTOR => {
                const kind: i32 = this_val.asInt32() orelse JsTypedView.KIND_UINT8;
                const esz: u32 = JsTypedView.elemSize(kind);
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |r| {
                        if (JsBuffer.sliceMut(&self.heap, r)) |b| {
                            // `new TypedArray(arrayBuffer, byteOffset?, length?)` shares backing buffer!
                            const off: u32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                            const max_bytes: u32 = if (off < b.len) @intCast(b.len - off) else 0;
                            const vbytes: u32 = if (args.len >= 3 and args[2].bits != DynVal.undefined_val.bits)
                                @min(@as(u32, @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[2])))))) * esz, max_bytes)
                            else
                                (max_bytes / esz) * esz;
                            if (args.len >= 2 or kind != JsTypedView.KIND_UINT8) {
                                const tv = JsTypedView.alloc(&self.heap, r, off, vbytes, kind) orelse return .trap;
                                out_val.* = DynVal.fromGcRef(tv);
                                return .completed;
                            }
                            const nb = JsBuffer.fromBytes(&self.heap, b) orelse return .trap;
                            const tv = JsTypedView.alloc(&self.heap, nb, 0, @intCast(b.len), kind) orelse return .trap;
                            out_val.* = DynVal.fromGcRef(tv);
                            return .completed;
                        }
                        if (JsTypedView.sliceMut(&self.heap, r)) |b| {
                            const src_kind = JsTypedView.viewKind(&self.heap, r);
                            const src_esz: usize = JsTypedView.elemSize(src_kind);
                            const count: u32 = @intCast(b.len / src_esz);
                            const nb = JsBuffer.alloc(&self.heap, count * esz) orelse return .trap;
                            const dst = JsBuffer.sliceMut(&self.heap, nb) orelse return .trap;
                            if (src_kind == kind) {
                                @memcpy(dst[0..b.len], b);
                            } else {
                                for (0..count) |i| {
                                    const ev = self.readTypedElem(src_kind, b, i);
                                    self.writeTypedElem(kind, dst, i, ev);
                                }
                            }
                            const tv = JsTypedView.alloc(&self.heap, nb, 0, count * esz, kind) orelse return .trap;
                            out_val.* = DynVal.fromGcRef(tv);
                            return .completed;
                        }
                        if (JsArray.isArray(&self.heap, r)) {
                            const len = JsArray.length(&self.heap, r);
                            const nb = JsBuffer.alloc(&self.heap, len * esz) orelse return .trap;
                            const dst = JsBuffer.sliceMut(&self.heap, nb) orelse return .trap;
                            for (0..len) |i| {
                                self.writeTypedElem(kind, dst, i, JsArray.getElem(&self.heap, r, @intCast(i)));
                            }
                            const tv = JsTypedView.alloc(&self.heap, nb, 0, len * esz, kind) orelse return .trap;
                            out_val.* = DynVal.fromGcRef(tv);
                            return .completed;
                        }
                    }
                    const n: u32 = @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0])))));
                    const nb = JsBuffer.alloc(&self.heap, n * esz) orelse return .trap;
                    const tv = JsTypedView.alloc(&self.heap, nb, 0, n * esz, kind) orelse return .trap;
                    out_val.* = DynVal.fromGcRef(tv);
                    return .completed;
                }
                const nb = JsBuffer.alloc(&self.heap, 0) orelse return .trap;
                const tv = JsTypedView.alloc(&self.heap, nb, 0, 0, kind) orelse return .trap;
                out_val.* = DynVal.fromGcRef(tv);
                return .completed;
            },
            NATIVE_OBJECT_VALUES, NATIVE_OBJECT_ENTRIES => {
                const is_entries = (nid == NATIVE_OBJECT_ENTRIES);
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ref| {
                        if (JsObject.isObject(&self.heap, ref)) {
                            if (self.heap.headerPtr(ref)) |hdr| {
                                var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                                defer keys.deinit(self.arena);
                                _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                                for (keys.items) |k| {
                                    const ks = self.atoms.slice(k) orelse continue;
                                    if (std.mem.startsWith(u8, ks, "@@sym:")) continue;
                                    const pv = JsObject.getOwnProp(&self.heap, &self.shapes, ref, k) orelse continue;
                                    if (is_entries) {
                                        const pair = JsArray.alloc(&self.heap, 2) orelse return .trap;
                                        _ = JsArray.push(&self.heap, self.arena, pair, self.makeString(ks));
                                        _ = JsArray.push(&self.heap, self.arena, pair, pv);
                                        _ = JsArray.push(&self.heap, self.arena, arr, DynVal.fromGcRef(pair));
                                    } else {
                                        _ = JsArray.push(&self.heap, self.arena, arr, pv);
                                    }
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_OBJECT_IS => {
                const a = if (args.len >= 1) args[0] else DynVal.undefined_val;
                const b = if (args.len >= 2) args[1] else DynVal.undefined_val;
                const same = if (a.bits == b.bits) true else if (a.asFloat() != null and b.asFloat() != null and std.math.isNan(a.asFloat().?) and std.math.isNan(b.asFloat().?)) true else self.strictEquals(a, b);
                out_val.* = DynVal.fromBool(same);
                return .completed;
            },
            NATIVE_IS_NAN => {
                if (args.len < 1) {
                    out_val.* = DynVal.true_val;
                    return .completed;
                }
                const x = self.toNumber(args[0]);
                out_val.* = DynVal.fromBool(std.math.isNan(x));
                return .completed;
            },
            NATIVE_PARSE_FLOAT => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                out_val.* = fromNumber(parseFloatPrefix(sbuf.items));
                return .completed;
            },
            NATIVE_BUFFER_BYTE_LENGTH => {
                var len: usize = 0;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |r| {
                        if (self.bytesSliceOf(r)) |b| len = b.len else if (JsString.bytes(&self.heap, r)) |s| len = s.len;
                    }
                }
                out_val.* = DynVal.fromInt32(@intCast(len));
                return .completed;
            },
            NATIVE_SYMBOL_CTOR => {
                const desc = if (args.len >= 1) args[0] else DynVal.undefined_val;
                const sid = self.next_sym_id;
                self.next_sym_id += 1;
                const sr = JsSymbol.alloc(&self.heap, sid, desc) orelse return .trap;
                _ = self.sym_registry.append(self.arena, sr);
                out_val.* = DynVal.fromGcRef(sr);
                return .completed;
            },
            NATIVE_SYMBOL_FOR => {
                var kbuf: arena_mod.PalVec(u8) = .{};
                defer kbuf.deinit(self.arena);
                _ = kbuf.appendSlice(self.arena, "__sym_for_");
                if (args.len >= 1) self.formatValue(args[0], &kbuf);
                const existing = self.getGlobal(kbuf.items);
                if (existing.isNonNullGcRef()) {
                    out_val.* = existing;
                    return .completed;
                }
                const sid = self.next_sym_id;
                self.next_sym_id += 1;
                const sr = JsSymbol.alloc(&self.heap, sid, if (args.len >= 1) args[0] else DynVal.undefined_val) orelse return .trap;
                _ = self.sym_registry.append(self.arena, sr);
                const dv = DynVal.fromGcRef(sr);
                _ = self.setGlobal(kbuf.items, dv);
                out_val.* = dv;
                return .completed;
            },
            NATIVE_OBJECT_CTOR => {
                if (args.len >= 1 and args[0].isNonNullGcRef()) {
                    out_val.* = args[0];
                } else {
                    out_val.* = DynVal.fromGcRef(JsObject.alloc(&self.heap, 8) orelse return .trap);
                }
                return .completed;
            },
            NATIVE_OBJECT_DEFINE_PROP => {
                if (args.len >= 3) {
                    if (args[0].asGcRef()) |target_r| {
                        var kbuf: arena_mod.PalVec(u8) = .{};
                        defer kbuf.deinit(self.arena);
                        self.formatValue(args[1], &kbuf);
                        const ka = self.atoms.intern(kbuf.items) orelse return .trap;
                        if (args[2].asGcRef()) |desc_r| {
                            const g_v = self.getPropStr(desc_r, "get");
                            const s_v = self.getPropStr(desc_r, "set");
                            const store_val: DynVal = if (g_v.isNonNullGcRef() or s_v.isNonNullGcRef())
                                DynVal.fromGcRef(JsAccessor.alloc(&self.heap, g_v, s_v) orelse return .trap)
                            else
                                self.getPropStr(desc_r, "value");
                            _ = self.setPropOnAny(target_r, ka, store_val);
                        }
                    }
                    out_val.* = args[0];
                }
                return .completed;
            },
            NATIVE_OBJECT_GET_OWN_DESC => {
                if (args.len >= 2) {
                    if (args[0].asGcRef()) |ref| {
                        var kbuf: arena_mod.PalVec(u8) = .{};
                        defer kbuf.deinit(self.arena);
                        self.formatValue(args[1], &kbuf);
                        if (self.atoms.lookup(kbuf.items)) |ka| {
                            if (JsObject.getOwnProp(&self.heap, &self.shapes, ref, ka)) |v| {
                                const d = JsObject.alloc(&self.heap, 6) orelse return .trap;
                                if (v.asGcRef()) |vr| {
                                    if (JsAccessor.isAccessor(&self.heap, vr)) {
                                        if (JsObject.slotSlice(&self.heap, vr)) |asl| {
                                            _ = self.setPropStr(d, "get", asl[0]);
                                            _ = self.setPropStr(d, "set", asl[1]);
                                            _ = self.setPropStr(d, "enumerable", DynVal.true_val);
                                            _ = self.setPropStr(d, "configurable", DynVal.true_val);
                                            out_val.* = DynVal.fromGcRef(d);
                                            return .completed;
                                        }
                                    }
                                }
                                _ = self.setPropStr(d, "value", v);
                                _ = self.setPropStr(d, "writable", DynVal.true_val);
                                _ = self.setPropStr(d, "enumerable", DynVal.true_val);
                                _ = self.setPropStr(d, "configurable", DynVal.true_val);
                                out_val.* = DynVal.fromGcRef(d);
                                return .completed;
                            }
                        }
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_OBJECT_GET_OWN_NAMES, NATIVE_OBJECT_GET_OWN_SYMS, NATIVE_REFLECT_OWN_KEYS => {
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ref| {
                        if (JsObject.isObject(&self.heap, ref)) {
                            if (self.heap.headerPtr(ref)) |hdr| {
                                var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                                defer keys.deinit(self.arena);
                                _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                                for (keys.items) |k| {
                                    if (!JsObject.hasOwnProp(&self.heap, &self.shapes, ref, k)) continue;
                                    const ks = self.atoms.slice(k) orelse continue;
                                    const is_sym = std.mem.startsWith(u8, ks, "@@sym:");
                                    if (nid == NATIVE_OBJECT_GET_OWN_NAMES and is_sym) continue;
                                    if (nid == NATIVE_OBJECT_GET_OWN_SYMS and !is_sym) continue;
                                    if (is_sym) {
                                        const sid = std.fmt.parseInt(i32, ks[6..], 10) catch -1;
                                        var pushed = false;
                                        for (self.sym_registry.items) |sr| {
                                            if (JsSymbol.symId(&self.heap, sr)) |id| {
                                                if (id == sid) {
                                                    _ = JsArray.push(&self.heap, self.arena, arr, DynVal.fromGcRef(sr));
                                                    pushed = true;
                                                    break;
                                                }
                                            }
                                        }
                                        if (!pushed) _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(ks));
                                    } else {
                                        _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(ks));
                                    }
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_OBJECT_GET_PROTO => {
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ref| {
                        if (JsObject.isObject(&self.heap, ref)) {
                            out_val.* = JsObject.getProto(&self.heap, ref);
                            return .completed;
                        }
                        if (JsArray.isArray(&self.heap, ref)) {
                            out_val.* = DynVal.fromGcRef(self.array_proto);
                            return .completed;
                        }
                    }
                }
                out_val.* = DynVal.null_val;
                return .completed;
            },
            NATIVE_OBJECT_SET_PROTO => {
                if (args.len >= 2) {
                    if (args[0].asGcRef()) |ref| {
                        if (JsObject.isObject(&self.heap, ref)) {
                            JsObject.setProto(&self.heap, self.arena, ref, args[1]);
                        }
                    }
                    out_val.* = args[0];
                }
                return .completed;
            },
            NATIVE_OBJECT_HAS_OWN, NATIVE_OBJ_PROTO_HAS_OWN => {
                const obj_v = if (nid == NATIVE_OBJ_PROTO_HAS_OWN) this_val else if (args.len >= 1) args[0] else DynVal.undefined_val;
                const key_v = if (nid == NATIVE_OBJ_PROTO_HAS_OWN) (if (args.len >= 1) args[0] else DynVal.undefined_val) else if (args.len >= 2) args[1] else DynVal.undefined_val;
                var found = false;
                if (obj_v.asGcRef()) |ref| {
                    var kbuf: arena_mod.PalVec(u8) = .{};
                    defer kbuf.deinit(self.arena);
                    self.formatValue(key_v, &kbuf);
                    if (self.atoms.lookup(kbuf.items)) |ka| {
                        found = JsObject.hasOwnProp(&self.heap, &self.shapes, ref, ka);
                    }
                }
                out_val.* = DynVal.fromBool(found);
                return .completed;
            },
            NATIVE_OBJ_PROTO_TO_STRING => {
                const tag: []const u8 = if (this_val.bits == DynVal.undefined_val.bits)
                    "[object Undefined]"
                else if (this_val.bits == DynVal.null_val.bits)
                    "[object Null]"
                else if (this_val.asBool() != null)
                    "[object Boolean]"
                else if (this_val.asInt32() != null or this_val.asFloat() != null)
                    "[object Number]"
                else if (this_val.asGcRef()) |r|
                    if (JsString.isString(&self.heap, r))
                        "[object String]"
                    else if (JsArray.isArray(&self.heap, r))
                        "[object Array]"
                    else if (JsPromise.isPromise(&self.heap, r))
                        "[object Promise]"
                    else if (JsRegExp.isRegExp(&self.heap, r))
                        "[object RegExp]"
                    else if (JsMap.isMap(&self.heap, r))
                        "[object Map]"
                    else if (JsSet.isSet(&self.heap, r))
                        "[object Set]"
                    else if (JsTypedView.isTypedView(&self.heap, r) or JsBuffer.isBuffer(&self.heap, r))
                        "[object Uint8Array]"
                    else if (JsClosure.isClosure(&self.heap, r) or JsNativeFn.isNativeFn(&self.heap, r))
                        "[object Function]"
                    else
                        "[object Object]"
                else
                    "[object Object]";
                out_val.* = self.makeString(tag);
                return .completed;
            },
            NATIVE_OBJECT_FREEZE => {
                out_val.* = if (args.len >= 1) args[0] else DynVal.undefined_val;
                return .completed;
            },
            NATIVE_OBJECT_FROM_ENTRIES => {
                const obj = JsObject.alloc(&self.heap, 8) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ar| {
                        if (JsArray.isArray(&self.heap, ar)) {
                            const len = JsArray.length(&self.heap, ar);
                            for (0..len) |i| {
                                if (JsArray.getElem(&self.heap, ar, @intCast(i)).asGcRef()) |pr| {
                                    if (JsArray.isArray(&self.heap, pr)) {
                                        var kbuf: arena_mod.PalVec(u8) = .{};
                                        defer kbuf.deinit(self.arena);
                                        self.formatValue(JsArray.getElem(&self.heap, pr, 0), &kbuf);
                                        _ = self.setPropStr(obj, kbuf.items, JsArray.getElem(&self.heap, pr, 1));
                                    }
                                }
                            }
                        }
                    }
                }
                out_val.* = DynVal.fromGcRef(obj);
                return .completed;
            },
            NATIVE_ARRAY_CTOR => {
                if (args.len == 1 and (args[0].asInt32() != null or args[0].asFloat() != null)) {
                    const n: u32 = @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0])))));
                    const arr = JsArray.alloc(&self.heap, @intCast(@min(@max(n, 4), 1024))) orelse return .trap;
                    JsArray.setLength(&self.heap, arr, n);
                    out_val.* = DynVal.fromGcRef(arr);
                    return .completed;
                }
                const arr = JsArray.alloc(&self.heap, @intCast(@max(args.len, 4))) orelse return .trap;
                for (args) |a| _ = JsArray.push(&self.heap, self.arena, arr, a);
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_ARRAY_FROM => {
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |sr| {
                        if (JsArray.isArray(&self.heap, sr)) {
                            const len = JsArray.length(&self.heap, sr);
                            for (0..len) |i| _ = JsArray.push(&self.heap, self.arena, arr, JsArray.getElem(&self.heap, sr, @intCast(i)));
                        } else if (JsSet.valsArr(&self.heap, sr)) |va| {
                            const len = JsArray.length(&self.heap, va);
                            for (0..len) |i| _ = JsArray.push(&self.heap, self.arena, arr, JsArray.getElem(&self.heap, va, @intCast(i)));
                        } else if (self.bytesSliceOf(sr)) |b| {
                            for (b) |byte| _ = JsArray.push(&self.heap, self.arena, arr, DynVal.fromInt32(byte));
                        } else if (JsString.bytes(&self.heap, sr)) |s| {
                            for (s) |ch| {
                                const one = [_]u8{ch};
                                _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(&one));
                            }
                        } else if (JsMap.keysArr(&self.heap, sr)) |ka| {
                            if (JsMap.valsArr(&self.heap, sr)) |va| {
                                const len = JsArray.length(&self.heap, ka);
                                for (0..len) |i| {
                                    const pair = JsArray.alloc(&self.heap, 2) orelse return .trap;
                                    _ = JsArray.push(&self.heap, self.arena, pair, JsArray.getElem(&self.heap, ka, @intCast(i)));
                                    _ = JsArray.push(&self.heap, self.arena, pair, JsArray.getElem(&self.heap, va, @intCast(i)));
                                    _ = JsArray.push(&self.heap, self.arena, arr, DynVal.fromGcRef(pair));
                                }
                            }
                        } else if (JsObject.isObject(&self.heap, sr)) {
                            const lv = self.getPropStr(sr, "length");
                            const len_i: i32 = if (lv.bits != DynVal.undefined_val.bits) @intFromFloat(@max(0.0, freestandingTrunc(self.toNumber(lv)))) else 0;
                            const len: u32 = @intCast(@min(len_i, 1_000_000));
                            for (0..len) |i| {
                                var ibuf: [16]u8 = undefined;
                                _ = JsArray.push(&self.heap, self.arena, arr, self.getPropStr(sr, formatI64Freestanding(@intCast(i), &ibuf)));
                            }
                        }
                    }
                }
                if (args.len >= 2 and args[1].isNonNullGcRef()) {
                    const len = JsArray.length(&self.heap, arr);
                    for (0..len) |i| {
                        var mr: DynVal = DynVal.undefined_val;
                        const cargs = [_]DynVal{ JsArray.getElem(&self.heap, arr, @intCast(i)), DynVal.fromInt32(@intCast(i)) };
                        _ = self.invokeCallableSync(args[1], DynVal.undefined_val, &cargs, &mr);
                        _ = JsArray.setElem(&self.heap, self.arena, arr, @intCast(i), mr);
                    }
                }
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_ARRAY_OF => {
                const arr = JsArray.alloc(&self.heap, @intCast(@max(args.len, 4))) orelse return .trap;
                for (args) |a| _ = JsArray.push(&self.heap, self.arena, arr, a);
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NATIVE_STRING_FROM_CHAR_CODE, NATIVE_STRING_FROM_CODE_POINT => {
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                for (args) |a| {
                    const cp_i: i32 = @intFromFloat(self.toNumber(a));
                    if (cp_i >= 0 and cp_i <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        const ulen = std.unicode.utf8Encode(@intCast(cp_i), &ubuf) catch 0;
                        if (ulen > 0) _ = sb.appendSlice(self.arena, ubuf[0..ulen]);
                    }
                }
                out_val.* = self.makeString(sb.items);
                return .completed;
            },
            NATIVE_NUMBER_IS_FINITE, NATIVE_IS_FINITE => {
                if (args.len < 1) {
                    out_val.* = DynVal.false_val;
                    return .completed;
                }
                if (nid == NATIVE_NUMBER_IS_FINITE and args[0].asInt32() == null and args[0].asFloat() == null) {
                    out_val.* = DynVal.false_val;
                    return .completed;
                }
                const x = self.toNumber(args[0]);
                out_val.* = DynVal.fromBool(!std.math.isNan(x) and !std.math.isInf(x));
                return .completed;
            },
            NATIVE_NUMBER_IS_INTEGER => {
                const mode = this_val.asInt32() orelse 0; // 0=isInteger, 1=isSafeInteger, 2=isNaN
                if (args.len < 1 or (args[0].asInt32() == null and args[0].asFloat() == null)) {
                    out_val.* = DynVal.false_val;
                    return .completed;
                }
                const x = self.toNumber(args[0]);
                if (mode == 2) {
                    out_val.* = DynVal.fromBool(std.math.isNan(x));
                } else if (mode == 1) {
                    out_val.* = DynVal.fromBool(!std.math.isNan(x) and !std.math.isInf(x) and freestandingTrunc(x) == x and @abs(x) <= 9007199254740991.0);
                } else {
                    out_val.* = DynVal.fromBool(!std.math.isNan(x) and !std.math.isInf(x) and freestandingTrunc(x) == x);
                }
                return .completed;
            },
            NATIVE_BIGINT_CTOR => {
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |r| {
                        if (JsBigInt.isBigInt(&self.heap, r)) {
                            out_val.* = args[0];
                            return .completed;
                        }
                        if (JsString.bytes(&self.heap, r)) |s| {
                            const bi = JsBigInt.parseStr(&self.heap, self.arena, s) orelse return self.throwError("SyntaxError", "Cannot convert string to a BigInt");
                            out_val.* = DynVal.fromGcRef(bi);
                            return .completed;
                        }
                    }
                    if (args[0].asInt32()) |iv| {
                        out_val.* = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, iv) orelse return .trap);
                        return .completed;
                    }
                    if (args[0].asFloat()) |fv| {
                        out_val.* = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, @intFromFloat(freestandingTrunc(fv))) orelse return .trap);
                        return .completed;
                    }
                }
                out_val.* = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, 0) orelse return .trap);
                return .completed;
            },
            NATIVE_PROXY_CTOR => {
                if (args.len < 2 or !args[0].isNonNullGcRef() or !args[1].isNonNullGcRef()) {
                    return self.throwError("TypeError", "Cannot create proxy with a non-object as target or handler");
                }
                const pr = JsProxy.alloc(&self.heap, args[0], args[1]) orelse return .trap;
                out_val.* = DynVal.fromGcRef(pr);
                return .completed;
            },
            NATIVE_REGEXP_CTOR => {
                var pbuf: arena_mod.PalVec(u8) = .{};
                defer pbuf.deinit(self.arena);
                var fbuf: arena_mod.PalVec(u8) = .{};
                defer fbuf.deinit(self.arena);
                if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits) {
                    if (args[0].asGcRef()) |rr| {
                        if (JsRegExp.patternBytes(&self.heap, rr)) |pb| {
                            _ = pbuf.appendSlice(self.arena, pb);
                            if (JsRegExp.flagsBytes(&self.heap, rr)) |fb| _ = fbuf.appendSlice(self.arena, fb);
                        } else self.formatValue(args[0], &pbuf);
                    } else self.formatValue(args[0], &pbuf);
                }
                if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) {
                    fbuf.clearRetainingCapacity();
                    self.formatValue(args[1], &fbuf);
                }
                out_val.* = DynVal.fromGcRef(JsRegExp.alloc(&self.heap, pbuf.items, fbuf.items) orelse return .trap);
                return .completed;
            },
            NATIVE_ARRAYBUFFER_CTOR => {
                const n: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[0]))))) else 0;
                out_val.* = DynVal.fromGcRef(JsBuffer.alloc(&self.heap, n) orelse return .trap);
                return .completed;
            },
            NATIVE_ARRAYBUFFER_IS_VIEW => {
                const is_v = if (args.len >= 1) blk: {
                    const r = args[0].asGcRef() orelse break :blk false;
                    break :blk JsTypedView.isTypedView(&self.heap, r) or JsBuffer.isBuffer(&self.heap, r);
                } else false;
                out_val.* = DynVal.fromBool(is_v);
                return .completed;
            },
            NATIVE_DATAVIEW_CTOR => {
                if (args.len < 1) return .trap;
                const buf_r = args[0].asGcRef() orelse return .trap;
                const backing = if (JsTypedView.isTypedView(&self.heap, buf_r)) blk_b: {
                    const sl = JsObject.slotSlice(&self.heap, buf_r) orelse return .trap;
                    break :blk_b sl[0].asGcRef() orelse return .trap;
                } else buf_r;
                const full = JsBuffer.sliceMut(&self.heap, backing) orelse return .trap;
                const off: u32 = if (args.len >= 2 and args[1].bits != DynVal.undefined_val.bits) @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[1]))))) else 0;
                const max_len: u32 = if (off < full.len) @intCast(full.len - off) else 0;
                const vlen: u32 = if (args.len >= 3 and args[2].bits != DynVal.undefined_val.bits) @min(@as(u32, @intCast(@max(0, @as(i32, @intFromFloat(self.toNumber(args[2])))))), max_len) else max_len;
                const dv = JsTypedView.alloc(&self.heap, backing, off, vlen, JsTypedView.KIND_DATAVIEW) orelse return .trap;
                out_val.* = DynVal.fromGcRef(dv);
                return .completed;
            },
            NATIVE_FUNCTION_CTOR => {
                // `new Function(p1, p2, ..., body)`
                var src: arena_mod.PalVec(u8) = .{};
                defer src.deinit(self.arena);
                _ = src.appendSlice(self.arena, "(function(");
                if (args.len > 1) {
                    for (args[0 .. args.len - 1], 0..) |pa, pi| {
                        if (pi > 0) _ = src.append(self.arena, ',');
                        self.formatValue(pa, &src);
                    }
                }
                _ = src.appendSlice(self.arena, "){\n");
                if (args.len >= 1) self.formatValue(args[args.len - 1], &src);
                _ = src.appendSlice(self.arena, "\n})");
                const ev = self.evalScript(src.items);
                if (ev.isErr()) return .trap;
                out_val.* = .{ .bits = ev.ok };
                return .completed;
            },
            NATIVE_DATE_CTOR => {
                const obj = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.date_proto)) orelse return .trap;
                var ms: f64 = undefined;
                if (args.len == 0) {
                    ms = self.currentTimeMs();
                } else if (args.len == 1) {
                    if (args[0].asGcRef()) |sr| {
                        if (JsString.bytes(&self.heap, sr)) |s| {
                            ms = parseIsoDate(s);
                        } else {
                            ms = self.toNumber(args[0]);
                        }
                    } else {
                        ms = self.toNumber(args[0]);
                    }
                } else {
                    const y_raw: i64 = @intFromFloat(freestandingTrunc(self.toNumber(args[0])));
                    const y: i64 = if (y_raw >= 0 and y_raw <= 99) 1900 + y_raw else y_raw;
                    const mo: i64 = @intFromFloat(freestandingTrunc(self.toNumber(args[1])));
                    const d: i64 = if (args.len >= 3) @intFromFloat(freestandingTrunc(self.toNumber(args[2]))) else 1;
                    const h: i64 = if (args.len >= 4) @intFromFloat(freestandingTrunc(self.toNumber(args[3]))) else 0;
                    const mi: i64 = if (args.len >= 5) @intFromFloat(freestandingTrunc(self.toNumber(args[4]))) else 0;
                    const sc: i64 = if (args.len >= 6) @intFromFloat(freestandingTrunc(self.toNumber(args[5]))) else 0;
                    const ml: i64 = if (args.len >= 7) @intFromFloat(freestandingTrunc(self.toNumber(args[6]))) else 0;
                    ms = @floatFromInt(daysFromCivil(y, mo + 1, d) * 86_400_000 + h * 3_600_000 + mi * 60_000 + sc * 1_000 + ml);
                }
                _ = self.setPropStr(obj, "_ms", fromNumber(ms));
                out_val.* = DynVal.fromGcRef(obj);
                return .completed;
            },
            NATIVE_DATE_NOW => {
                out_val.* = fromNumber(self.currentTimeMs());
                return .completed;
            },
            NATIVE_DATE_PARSE => {
                if (args.len < 1) {
                    out_val.* = DynVal.fromFloat(std.math.nan(f64));
                    return .completed;
                }
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                self.formatValue(args[0], &sbuf);
                out_val.* = fromNumber(parseIsoDate(sbuf.items));
                return .completed;
            },
            NATIVE_DATE_UTC => {
                if (args.len == 0) {
                    out_val.* = DynVal.fromFloat(std.math.nan(f64));
                    return .completed;
                }
                const y_raw: i64 = @intFromFloat(freestandingTrunc(self.toNumber(args[0])));
                const y: i64 = if (y_raw >= 0 and y_raw <= 99) 1900 + y_raw else y_raw;
                const mo: i64 = if (args.len >= 2) @intFromFloat(freestandingTrunc(self.toNumber(args[1]))) else 0;
                const d: i64 = if (args.len >= 3) @intFromFloat(freestandingTrunc(self.toNumber(args[2]))) else 1;
                const h: i64 = if (args.len >= 4) @intFromFloat(freestandingTrunc(self.toNumber(args[3]))) else 0;
                const mi: i64 = if (args.len >= 5) @intFromFloat(freestandingTrunc(self.toNumber(args[4]))) else 0;
                const sc: i64 = if (args.len >= 6) @intFromFloat(freestandingTrunc(self.toNumber(args[5]))) else 0;
                const ml: i64 = if (args.len >= 7) @intFromFloat(freestandingTrunc(self.toNumber(args[6]))) else 0;
                const ms: f64 = @floatFromInt(daysFromCivil(y, mo + 1, d) * 86_400_000 + h * 3_600_000 + mi * 60_000 + sc * 1_000 + ml);
                out_val.* = fromNumber(ms);
                return .completed;
            },
            NATIVE_ENCODE_URI => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                const hex = "0123456789ABCDEF";
                for (sbuf.items) |ch| {
                    const safe = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or
                        std.mem.indexOfScalar(u8, "-_.!~*'();,/?:@&=+$#", ch) != null;
                    if (safe) {
                        _ = out_s.append(self.arena, ch);
                    } else {
                        _ = out_s.append(self.arena, '%');
                        _ = out_s.append(self.arena, hex[ch >> 4]);
                        _ = out_s.append(self.arena, hex[ch & 0xF]);
                    }
                }
                out_val.* = self.makeString(out_s.items);
                return .completed;
            },
            NATIVE_DECODE_URI => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                var i: usize = 0;
                while (i < sbuf.items.len) {
                    if (sbuf.items[i] == '%' and i + 2 < sbuf.items.len) {
                        const h1 = std.fmt.charToDigit(sbuf.items[i + 1], 16) catch 255;
                        const h2 = std.fmt.charToDigit(sbuf.items[i + 2], 16) catch 255;
                        if (h1 < 16 and h2 < 16) {
                            const b: u8 = (h1 << 4) | h2;
                            if (std.mem.indexOfScalar(u8, ";,/?:@&=+$#", b) != null) {
                                _ = out_s.appendSlice(self.arena, sbuf.items[i .. i + 3]);
                            } else {
                                _ = out_s.append(self.arena, b);
                            }
                            i += 3;
                            continue;
                        }
                    }
                    _ = out_s.append(self.arena, sbuf.items[i]);
                    i += 1;
                }
                out_val.* = self.makeString(out_s.items);
                return .completed;
            },
            NATIVE_MATH_EXT => {
                const id = this_val.asInt32() orelse 0;
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                const y = if (args.len >= 2) self.toNumber(args[1]) else std.math.nan(f64);
                const res: f64 = switch (id) {
                    1 => freestandingSinCos(x).s,
                    2 => freestandingSinCos(x).c,
                    3 => blk_t: {
                        const sc = freestandingSinCos(x);
                        break :blk_t sc.s / sc.c;
                    },
                    4 => std.math.asin(x),
                    5 => std.math.acos(x),
                    6 => std.math.atan(x),
                    7 => std.math.atan2(x, y),
                    8 => freestandingExp(x),
                    9 => std.math.expm1(x),
                    10 => freestandingLn(x),
                    11 => std.math.log1p(x),
                    12 => freestandingLn(x) * std.math.log2e,
                    13 => freestandingLn(x) * std.math.log10e,
                    14 => std.math.cbrt(x),
                    15 => blk_h: {
                        var sum: f64 = 0.0;
                        for (args) |ha| {
                            const hv = self.toNumber(ha);
                            sum += hv * hv;
                        }
                        break :blk_h @sqrt(sum);
                    },
                    16 => blk_i: {
                        const a: i32 = @intFromFloat(freestandingTrunc(x));
                        const b: i32 = @intFromFloat(freestandingTrunc(y));
                        break :blk_i @floatFromInt(a *% b);
                    },
                    17 => blk_c: {
                        const u: u32 = @bitCast(@as(i32, @intFromFloat(freestandingTrunc(x))));
                        break :blk_c @floatFromInt(@clz(u));
                    },
                    18 => @as(f64, @floatCast(@as(f32, @floatCast(x)))),
                    else => std.math.nan(f64),
                };
                out_val.* = fromNumber(res);
                return .completed;
            },
            NATIVE_PROMISE_ALL => {
                const res_arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |ar| {
                        if (JsArray.isArray(&self.heap, ar)) {
                            const len = JsArray.length(&self.heap, ar);
                            for (0..len) |i| {
                                const item = JsArray.getElem(&self.heap, ar, @intCast(i));
                                if (item.asGcRef()) |pr| {
                                    if (JsPromise.isPromise(&self.heap, pr)) {
                                        _ = JsArray.push(&self.heap, self.arena, res_arr, JsPromise.value(&self.heap, pr));
                                        continue;
                                    }
                                }
                                _ = JsArray.push(&self.heap, self.arena, res_arr, item);
                            }
                        }
                    }
                }
                const p = JsPromise.alloc(&self.heap) orelse return .trap;
                _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_FULFILLED, DynVal.fromGcRef(res_arr));
                out_val.* = DynVal.fromGcRef(p);
                return .completed;
            },
            NATIVE_ENCODE_URI_COMP => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                const hex = "0123456789ABCDEF";
                for (sbuf.items) |ch| {
                    const safe = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.' or ch == '!' or ch == '~' or ch == '*' or ch == '\'' or ch == '(' or ch == ')';
                    if (safe) {
                        _ = out_s.append(self.arena, ch);
                    } else {
                        _ = out_s.append(self.arena, '%');
                        _ = out_s.append(self.arena, hex[ch >> 4]);
                        _ = out_s.append(self.arena, hex[ch & 0xF]);
                    }
                }
                out_val.* = self.makeString(out_s.items);
                return .completed;
            },
            NATIVE_DECODE_URI_COMP => {
                var sbuf: arena_mod.PalVec(u8) = .{};
                defer sbuf.deinit(self.arena);
                if (args.len >= 1) self.formatValue(args[0], &sbuf);
                var out_s: arena_mod.PalVec(u8) = .{};
                defer out_s.deinit(self.arena);
                var i: usize = 0;
                while (i < sbuf.items.len) {
                    if (sbuf.items[i] == '%' and i + 2 < sbuf.items.len) {
                        const h1 = std.fmt.charToDigit(sbuf.items[i + 1], 16) catch 255;
                        const h2 = std.fmt.charToDigit(sbuf.items[i + 2], 16) catch 255;
                        if (h1 < 16 and h2 < 16) {
                            _ = out_s.append(self.arena, (h1 << 4) | h2);
                            i += 3;
                            continue;
                        }
                    }
                    _ = out_s.append(self.arena, sbuf.items[i]);
                    i += 1;
                }
                out_val.* = self.makeString(out_s.items);
                return .completed;
            },
            NATIVE_QUEUE_MICROTASK => {
                if (args.len >= 1) _ = self.microtasks.append(self.arena, .{ .cb = args[0], .arg = DynVal.undefined_val });
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_MATH_POW => {
                const a = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                const b = if (args.len >= 2) self.toNumber(args[1]) else std.math.nan(f64);
                out_val.* = fromNumber(freestandingPow(a, b));
                return .completed;
            },
            NATIVE_MATH_TRUNC => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = fromNumber(freestandingTrunc(x));
                return .completed;
            },
            NATIVE_MATH_SIGN => {
                const x = if (args.len >= 1) self.toNumber(args[0]) else std.math.nan(f64);
                out_val.* = if (std.math.isNan(x)) DynVal.fromFloat(x) else if (x > 0.0) DynVal.fromInt32(1) else if (x < 0.0) DynVal.fromInt32(-1) else DynVal.fromInt32(0);
                return .completed;
            },
            NATIVE_MATH_RANDOM => {
                // SplitMix64 freestanding PRNG
                self.rng_state +%= 0x9E3779B97F4A7C15;
                var z = self.rng_state;
                z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
                z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
                z = z ^ (z >> 31);
                const frac: f64 = @as(f64, @floatFromInt(z >> 11)) * (1.0 / 9007199254740992.0);
                out_val.* = DynVal.fromFloat(frac);
                return .completed;
            },
            NATIVE_GEN_NEXT => {
                const it_r = this_val.asGcRef() orelse return .trap;
                const is_async = self.isTruthy(self.getPropStr(it_r, "_async"));
                const step_obj = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.object_proto)) orelse return .trap;
                if (self.getPropStr(it_r, "_gen_id").asInt32()) |gid| {
                    if (gid >= 0 and @as(usize, @intCast(gid)) < self.gen_states.items.len) {
                        const gs = self.gen_states.items[@intCast(gid)];
                        if (gs.done) {
                            _ = self.setPropStr(step_obj, "value", DynVal.undefined_val);
                            _ = self.setPropStr(step_obj, "done", DynVal.true_val);
                        } else {
                            const env = self.active_env orelse return .trap;
                            const prev_fiber = self.active_fiber;
                            const prev_env = self.cur_env;
                            const prev_args = self.cur_call_args;
                            const prev_callee = self.cur_callee;
                            const prev_gen = self.active_gen;
                            self.active_fiber = &gs.fiber;
                            self.cur_env = gs.env_ref;
                            self.cur_call_args = gs.init_args[0..gs.init_argc];
                            self.cur_callee = gs.callee_val;
                            self.active_gen = gs;
                            gs.did_yield = false;
                            defer {
                                self.active_fiber = prev_fiber;
                                self.cur_env = prev_env;
                                self.cur_call_args = prev_args;
                                self.cur_callee = prev_callee;
                                self.active_gen = prev_gen;
                            }
                            if (!gs.started) {
                                gs.started = true;
                                const f = self.funcs.items[gs.func_id];
                                var raw_args: [33]u64 = @splat(DynVal.undefined_val.bits);
                                raw_args[0] = gs.this_val.bits;
                                for (0..gs.init_argc) |i| raw_args[i + 1] = gs.init_args[i].bits;
                                const pass_n = @max(@as(usize, f.param_count), 1);
                                if (gs.fiber.pushFrame(self.arena, f, raw_args[0..@min(pass_n, raw_args.len)], 0, false) != .none) return .trap;
                            } else {
                                const sent_v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                                if (gs.fiber.top_frame) |tf| {
                                    if (tf.pc > 0 and tf.pc - 1 < tf.slots.len) {
                                        tf.slots[tf.pc - 1] = sent_v.bits;
                                    }
                                }
                                gs.fiber.state = .ready;
                            }
                            var st = despatch.runFiber(env, &gs.fiber);
                            while (st == .suspended and !gs.did_yield and gs.fiber.suspend_reason == 0xFFFF) {
                                gs.fiber.state = .ready;
                                gs.fiber.budget_remaining = 65536;
                                st = despatch.runFiber(env, &gs.fiber);
                            }
                            if (gs.did_yield) {
                                _ = self.setPropStr(step_obj, "value", gs.yielded_val);
                                _ = self.setPropStr(step_obj, "done", DynVal.false_val);
                            } else if (st == .completed) {
                                gs.done = true;
                                var ret_v: DynVal = .{ .bits = gs.fiber.return_value };
                                if (gs.is_async) {
                                    if (ret_v.asGcRef()) |pr| {
                                        if (JsPromise.isPromise(&self.heap, pr)) {
                                            ret_v = JsPromise.value(&self.heap, pr);
                                        }
                                    }
                                }
                                gs.fiber.deinit(self.arena);
                                _ = self.setPropStr(step_obj, "value", ret_v);
                                _ = self.setPropStr(step_obj, "done", DynVal.true_val);
                            } else if (st == .suspended) {
                                return .suspend_fiber;
                            } else {
                                gs.done = true;
                                gs.fiber.deinit(self.arena);
                                return .trap;
                            }
                        }
                        if (is_async) {
                            const p = JsPromise.alloc(&self.heap) orelse return .trap;
                            _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_FULFILLED, DynVal.fromGcRef(step_obj));
                            out_val.* = DynVal.fromGcRef(p);
                        } else {
                            out_val.* = DynVal.fromGcRef(step_obj);
                        }
                        return .completed;
                    }
                }
                const arr_r = self.getPropStr(it_r, "_arr").asGcRef();
                const idx = self.getPropStr(it_r, "_idx").asInt32() orelse 0;
                if (arr_r) |ar| {
                    const len: i32 = @intCast(JsArray.length(&self.heap, ar));
                    if (idx < len) {
                        _ = self.setPropStr(it_r, "_idx", DynVal.fromInt32(idx + 1));
                        _ = self.setPropStr(step_obj, "value", JsArray.getElem(&self.heap, ar, @intCast(idx)));
                        _ = self.setPropStr(step_obj, "done", DynVal.false_val);
                    } else {
                        _ = self.setPropStr(step_obj, "value", DynVal.undefined_val);
                        _ = self.setPropStr(step_obj, "done", DynVal.true_val);
                    }
                } else {
                    _ = self.setPropStr(step_obj, "value", DynVal.undefined_val);
                    _ = self.setPropStr(step_obj, "done", DynVal.true_val);
                }
                if (is_async) {
                    const p = JsPromise.alloc(&self.heap) orelse return .trap;
                    _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_FULFILLED, DynVal.fromGcRef(step_obj));
                    out_val.* = DynVal.fromGcRef(p);
                } else {
                    out_val.* = DynVal.fromGcRef(step_obj);
                }
                return .completed;
            },
            NATIVE_GEN_RETURN => {
                const it_r = this_val.asGcRef() orelse return .trap;
                const is_async = self.isTruthy(self.getPropStr(it_r, "_async"));
                if (self.getPropStr(it_r, "_gen_id").asInt32()) |gid| {
                    if (gid >= 0 and @as(usize, @intCast(gid)) < self.gen_states.items.len) {
                        const gs = self.gen_states.items[@intCast(gid)];
                        if (!gs.done) {
                            gs.done = true;
                            gs.fiber.deinit(self.arena);
                        }
                    }
                }
                const step_obj = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.object_proto)) orelse return .trap;
                _ = self.setPropStr(step_obj, "value", if (args.len >= 1) args[0] else DynVal.undefined_val);
                _ = self.setPropStr(step_obj, "done", DynVal.true_val);
                if (is_async) {
                    const p = JsPromise.alloc(&self.heap) orelse return .trap;
                    _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_FULFILLED, DynVal.fromGcRef(step_obj));
                    out_val.* = DynVal.fromGcRef(p);
                } else {
                    out_val.* = DynVal.fromGcRef(step_obj);
                }
                return .completed;
            },
            NATIVE_GEN_THROW => {
                const it_r = this_val.asGcRef() orelse return .trap;
                const is_async = self.isTruthy(self.getPropStr(it_r, "_async"));
                if (self.getPropStr(it_r, "_gen_id").asInt32()) |gid| {
                    if (gid >= 0 and @as(usize, @intCast(gid)) < self.gen_states.items.len) {
                        const gs = self.gen_states.items[@intCast(gid)];
                        if (!gs.done) {
                            gs.done = true;
                            gs.fiber.deinit(self.arena);
                        }
                    }
                }
                const err_v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                if (is_async) {
                    const p = JsPromise.alloc(&self.heap) orelse return .trap;
                    _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_REJECTED, err_v);
                    out_val.* = DynVal.fromGcRef(p);
                    return .completed;
                }
                return self.throwException(err_v);
            },
            NATIVE_ASYNC_RESUME_OK, NATIVE_ASYNC_RESUME_ERR => {
                const aid = this_val.asInt32() orelse return .completed;
                if (aid >= 0 and @as(usize, @intCast(aid)) < self.async_states.items.len) {
                    const as = self.async_states.items[@intCast(aid)];
                    if (!as.done) {
                        const v = if (args.len >= 1) args[0] else DynVal.undefined_val;
                        if (nid == NATIVE_ASYNC_RESUME_OK) {
                            if (as.fiber.top_frame) |tf| {
                                if (tf.pc > 0 and tf.pc - 1 < tf.slots.len) {
                                    tf.slots[tf.pc - 1] = v.bits;
                                }
                            }
                            as.fiber.state = .ready;
                            self.stepAsyncState(as, aid);
                        } else {
                            // Throw rejection into async fiber (or reject result_promise if uncaught)
                            const prev_fiber = self.active_fiber;
                            const prev_env = self.cur_env;
                            const prev_callee = self.cur_callee;
                            self.active_fiber = &as.fiber;
                            self.cur_env = as.env_ref;
                            self.cur_callee = as.callee_val;
                            const th = self.throwException(v);
                            self.active_fiber = prev_fiber;
                            self.cur_env = prev_env;
                            self.cur_callee = prev_callee;
                            if (th == .completed) {
                                as.fiber.state = .ready;
                                self.stepAsyncState(as, aid);
                            } else {
                                as.done = true;
                                as.fiber.deinit(self.arena);
                                self.settlePromiseAndQueue(as.result_promise, false, v);
                            }
                        }
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NATIVE_ITER_SELF => {
                out_val.* = this_val;
                return .completed;
            },
            NATIVE_BOUND_FN => {
                if (this_val.asGcRef()) |info_r| {
                    const target_fn = JsArray.getElem(&self.heap, info_r, 0);
                    const bound_this = JsArray.getElem(&self.heap, info_r, 1);
                    const ilen = JsArray.length(&self.heap, info_r);
                    var merged: [64]DynVal = undefined;
                    var mc: usize = 0;
                    var bi: u32 = 2;
                    while (bi < ilen and mc < merged.len) : (bi += 1) {
                        merged[mc] = JsArray.getElem(&self.heap, info_r, bi);
                        mc += 1;
                    }
                    for (args) |a| {
                        if (mc < merged.len) {
                            merged[mc] = a;
                            mc += 1;
                        }
                    }
                    return self.invokeCallable(target_fn, bound_this, merged[0..mc], out_val);
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            else => {
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
        }
    }

    fn setPropOnAny(self: *JsRuntime, ref: GcRef, a: atom_mod.Atom, val: DynVal) bool {
        if (JsObject.isObject(&self.heap, ref)) {
            return JsObject.setProp(&self.heap, self.arena, &self.shapes, ref, a, val);
        }
        if (JsClosure.isClosure(&self.heap, ref)) {
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                const pname = self.atoms.slice(a) orelse "";
                if (std.mem.eql(u8, pname, "prototype")) {
                    slots[2] = val;
                    return true;
                }
                var ep = slots[4].asGcRef();
                if (ep == null) {
                    ep = JsObject.alloc(&self.heap, 8) orelse return false;
                    slots[4] = DynVal.fromGcRef(ep.?);
                }
                return JsObject.setProp(&self.heap, self.arena, &self.shapes, ep.?, a, val);
            }
        }
        if (JsNativeFn.isNativeFn(&self.heap, ref)) {
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                var ep = slots[2].asGcRef();
                if (ep == null) {
                    ep = JsObject.alloc(&self.heap, 8) orelse return false;
                    slots[2] = DynVal.fromGcRef(ep.?);
                }
                return JsObject.setProp(&self.heap, self.arena, &self.shapes, ep.?, a, val);
            }
        }
        if (JsArray.isArray(&self.heap, ref)) {
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                var ep = slots[2].asGcRef();
                if (ep == null) {
                    ep = JsObject.alloc(&self.heap, 4) orelse return false;
                    slots[2] = DynVal.fromGcRef(ep.?);
                }
                return JsObject.setProp(&self.heap, self.arena, &self.shapes, ep.?, a, val);
            }
        }
        return false;
    }

    fn getPropOnAny(self: *JsRuntime, ref: GcRef, a: atom_mod.Atom) DynVal {
        const pname = self.atoms.slice(a) orelse "";
        if (JsClosure.isClosure(&self.heap, ref)) {
            if (std.mem.eql(u8, pname, "prototype")) return JsClosure.protoObj(&self.heap, ref);
            if (JsClosure.extraProps(&self.heap, ref).asGcRef()) |ep| {
                const v = JsObject.getProp(&self.heap, &self.shapes, ep, a);
                if (v.bits != DynVal.undefined_val.bits) return v;
            }
            return DynVal.undefined_val;
        }
        if (JsNativeFn.isNativeFn(&self.heap, ref)) {
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                if (slots[2].asGcRef()) |ep| {
                    return JsObject.getProp(&self.heap, &self.shapes, ep, a);
                }
            }
            return DynVal.undefined_val;
        }
        if (JsArray.isArray(&self.heap, ref)) {
            if (std.mem.eql(u8, pname, "length")) return DynVal.fromInt32(@intCast(JsArray.length(&self.heap, ref)));
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                if (slots[2].asGcRef()) |ep| {
                    const v = JsObject.getProp(&self.heap, &self.shapes, ep, a);
                    if (v.bits != DynVal.undefined_val.bits) return v;
                }
            }
            if (!self.array_proto.isNull()) return JsObject.getProp(&self.heap, &self.shapes, self.array_proto, a);
            return DynVal.undefined_val;
        }
        if (JsTypedView.isTypedView(&self.heap, ref)) {
            if (JsObject.slotSlice(&self.heap, ref)) |slots| {
                const kind = slots[3].asInt32() orelse JsTypedView.KIND_UINT8;
                const esz: i32 = @intCast(JsTypedView.elemSize(kind));
                if (std.mem.eql(u8, pname, "buffer")) return slots[0];
                if (std.mem.eql(u8, pname, "byteOffset")) return slots[1];
                if (std.mem.eql(u8, pname, "byteLength")) return slots[2];
                if (std.mem.eql(u8, pname, "length")) {
                    const blen = slots[2].asInt32() orelse 0;
                    return DynVal.fromInt32(@divTrunc(blen, esz));
                }
                if (std.mem.eql(u8, pname, "BYTES_PER_ELEMENT")) return DynVal.fromInt32(esz);
            }
            if (JsTypedView.customProto(&self.heap, ref).asGcRef()) |cp| {
                const v = JsObject.getProp(&self.heap, &self.shapes, cp, a);
                if (v.bits != DynVal.undefined_val.bits) return v;
            }
            if (!self.uint8_proto.isNull()) return JsObject.getProp(&self.heap, &self.shapes, self.uint8_proto, a);
            return DynVal.undefined_val;
        }
        if (JsBuffer.sliceMut(&self.heap, ref)) |b| {
            if (std.mem.eql(u8, pname, "length") or std.mem.eql(u8, pname, "byteLength")) return DynVal.fromInt32(@intCast(b.len));
            if (std.mem.eql(u8, pname, "byteOffset")) return DynVal.fromInt32(0);
            if (std.mem.eql(u8, pname, "buffer")) return DynVal.fromGcRef(ref);
            if (!self.uint8_proto.isNull()) return JsObject.getProp(&self.heap, &self.shapes, self.uint8_proto, a);
            return DynVal.undefined_val;
        }
        if (JsString.bytes(&self.heap, ref)) |s| {
            if (std.mem.eql(u8, pname, "length")) return DynVal.fromInt32(@intCast(s.len));
            return DynVal.undefined_val;
        }
        if (JsMap.keysArr(&self.heap, ref)) |ka| {
            if (std.mem.eql(u8, pname, "size")) return DynVal.fromInt32(@intCast(JsArray.length(&self.heap, ka)));
            if (!self.map_proto.isNull()) return JsObject.getProp(&self.heap, &self.shapes, self.map_proto, a);
            return DynVal.undefined_val;
        }
        if (JsSet.valsArr(&self.heap, ref)) |va| {
            if (std.mem.eql(u8, pname, "size")) return DynVal.fromInt32(@intCast(JsArray.length(&self.heap, va)));
            if (!self.set_proto.isNull()) return JsObject.getProp(&self.heap, &self.shapes, self.set_proto, a);
            return DynVal.undefined_val;
        }
        if (JsSymbol.symId(&self.heap, ref) != null) {
            if (std.mem.eql(u8, pname, "description")) return JsSymbol.description(&self.heap, ref);
            return DynVal.undefined_val;
        }
        if (JsRegExp.isRegExp(&self.heap, ref)) {
            if (std.mem.eql(u8, pname, "source")) return self.makeString(JsRegExp.patternBytes(&self.heap, ref) orelse "");
            if (std.mem.eql(u8, pname, "flags")) return self.makeString(JsRegExp.flagsBytes(&self.heap, ref) orelse "");
            if (std.mem.eql(u8, pname, "lastIndex")) {
                if (JsObject.slotSlice(&self.heap, ref)) |sl| return sl[2];
            }
            return DynVal.undefined_val;
        }
        const v = JsObject.getProp(&self.heap, &self.shapes, ref, a);
        if (v.bits != DynVal.undefined_val.bits) return v;
        if (!self.object_proto.isNull() and !JsObject.hasOwnProp(&self.heap, &self.shapes, ref, a)) {
            return JsObject.getProp(&self.heap, &self.shapes, self.object_proto, a);
        }
        return v;
    }

    pub fn handleHostCall(ctx: ?*anyopaque, op_raw: u16, raw_args: []const u64, out_raw: *u64) despatch.HostCallOutcome {
        @setEvalBranchQuota(20000);
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const op: JsHostOp = @enumFromInt(op_raw);
        var out_val: DynVal = DynVal.undefined_val;
        defer out_raw.* = out_val.bits;

        var dargs: [16]DynVal = undefined;
        const argc = @min(raw_args.len, dargs.len);
        for (0..argc) |i| dargs[i] = .{ .bits = raw_args[i] };

        switch (op) {
            .get_global => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                out_val = JsObject.getProp(&self.heap, &self.shapes, self.global_obj, a);
            },
            .set_global => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, self.global_obj, a, dargs[1]);
                out_val = dargs[1];
            },
            .new_object => {
                const obj = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.object_proto)) orelse return .trap;
                out_val = DynVal.fromGcRef(obj);
            },
            .new_array => {
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                out_val = DynVal.fromGcRef(arr);
            },
            .array_push => {
                if (dargs[0].asGcRef()) |r| _ = JsArray.push(&self.heap, self.arena, r, dargs[1]);
                out_val = dargs[0];
            },
            .new_string => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                const s = self.atoms.slice(a) orelse "";
                out_val = self.makeString(s);
            },
            .new_closure => {
                const fid: u32 = @intCast(dargs[0].asInt32() orelse 0);
                const proto = JsObject.allocWithProto(&self.heap, 4, DynVal.fromGcRef(self.object_proto)) orelse return .trap;
                const cls = JsClosure.alloc(&self.heap, fid, DynVal.fromGcRef(self.cur_env), DynVal.fromGcRef(proto)) orelse return .trap;
                _ = self.setPropStr(proto, "constructor", DynVal.fromGcRef(cls));
                if (argc >= 2) {
                    if (JsObject.slotSlice(&self.heap, cls)) |sl| sl[3] = dargs[1];
                }
                out_val = DynVal.fromGcRef(cls);
            },
            .define_class => {
                // args: [ctor_closure, proto_obj, super_val, statics_obj?, name_str?]
                if (dargs[0].asGcRef()) |cls_ref| {
                    if (JsObject.slotSlice(&self.heap, cls_ref)) |slots| {
                        slots[2] = dargs[1];
                        if (argc >= 4) slots[4] = dargs[3];
                        if (argc >= 3) slots[5] = dargs[2];
                    }
                    if (dargs[1].asGcRef()) |proto_ref| {
                        _ = self.setPropStr(proto_ref, "constructor", dargs[0]);
                        if (dargs[2].asGcRef()) |sup_ref| {
                            const sup_proto = if (JsClosure.isClosure(&self.heap, sup_ref))
                                JsClosure.protoObj(&self.heap, sup_ref)
                            else
                                self.getPropOnAny(sup_ref, self.atoms.intern("prototype") orelse .none);
                            JsObject.setProto(&self.heap, self.arena, proto_ref, sup_proto);
                        }
                    }
                    if (argc >= 5) {
                        if (self.atoms.intern("name")) |na| _ = self.setPropOnAny(cls_ref, na, dargs[4]);
                    }
                }
                out_val = dargs[0];
            },
            .get_prop => {
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                var ref = dargs[0].asGcRef() orelse return .completed;
                if (JsProxy.isProxy(&self.heap, ref)) {
                    const target_v = JsProxy.target(&self.heap, ref);
                    const handler_v = JsProxy.handler(&self.heap, ref);
                    if (handler_v.asGcRef()) |hr| {
                        const trap_fn = self.getPropStr(hr, "get");
                        if (trap_fn.isNonNullGcRef()) {
                            const kstr = self.makeString(self.atoms.slice(a) orelse "");
                            const targs = [_]DynVal{ target_v, kstr, dargs[0] };
                            return self.invokeCallable(trap_fn, handler_v, &targs, &out_val);
                        }
                    }
                    ref = target_v.asGcRef() orelse return .completed;
                }
                const raw_v = self.getPropOnAny(ref, a);
                if (raw_v.asGcRef()) |vr| {
                    if (JsAccessor.isAccessor(&self.heap, vr)) {
                        if (JsObject.slotSlice(&self.heap, vr)) |asl| {
                            if (asl[0].isNonNullGcRef()) {
                                return self.invokeCallable(asl[0], dargs[0], &.{}, &out_val);
                            }
                        }
                        out_val = DynVal.undefined_val;
                        return .completed;
                    }
                }
                out_val = raw_v;
            },
            .set_prop => {
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                if (dargs[0].asGcRef()) |ref_in| {
                    var ref = ref_in;
                    if (JsProxy.isProxy(&self.heap, ref)) {
                        const target_v = JsProxy.target(&self.heap, ref);
                        const handler_v = JsProxy.handler(&self.heap, ref);
                        if (handler_v.asGcRef()) |hr| {
                            const trap_fn = self.getPropStr(hr, "set");
                            if (trap_fn.isNonNullGcRef()) {
                                const kstr = self.makeString(self.atoms.slice(a) orelse "");
                                const targs = [_]DynVal{ target_v, kstr, dargs[2], dargs[0] };
                                var dummy: DynVal = DynVal.undefined_val;
                                _ = self.invokeCallableSync(trap_fn, handler_v, &targs, &dummy);
                                out_val = dargs[2];
                                return .completed;
                            }
                        }
                        ref = target_v.asGcRef() orelse return .completed;
                    }
                    if (JsRegExp.isRegExp(&self.heap, ref)) {
                        const pname = self.atoms.slice(a) orelse "";
                        if (std.mem.eql(u8, pname, "lastIndex")) {
                            if (JsObject.slotSlice(&self.heap, ref)) |sl| sl[2] = dargs[2];
                            out_val = dargs[2];
                            return .completed;
                        }
                    }
                    const existing = self.getPropOnAny(ref, a);
                    if (existing.asGcRef()) |er| {
                        if (JsAccessor.isAccessor(&self.heap, er)) {
                            if (JsObject.slotSlice(&self.heap, er)) |asl| {
                                if (asl[1].isNonNullGcRef()) {
                                    var dummy: DynVal = DynVal.undefined_val;
                                    const sargs = [_]DynVal{dargs[2]};
                                    const st = self.invokeCallable(asl[1], dargs[0], &sargs, &dummy);
                                    if (st == .pushed_frame) {
                                        if (self.active_fiber) |fiber| {
                                            if (fiber.top_frame) |tf| {
                                                if (tf.user_data != 0) {
                                                    const scope: *JsCallScope = @ptrFromInt(tf.user_data);
                                                    scope.override_ret = dargs[2];
                                                }
                                            }
                                        }
                                        return .pushed_frame;
                                    }
                                    if (st == .suspend_fiber or st == .trap) return st;
                                    out_val = dargs[2];
                                    return .completed;
                                }
                            }
                        }
                    }
                    _ = self.setPropOnAny(ref, a, dargs[2]);
                }
                out_val = dargs[2];
            },
            .get_elem => {
                var ref = dargs[0].asGcRef() orelse return .completed;
                if (JsProxy.isProxy(&self.heap, ref)) {
                    const target_v = JsProxy.target(&self.heap, ref);
                    const handler_v = JsProxy.handler(&self.heap, ref);
                    if (handler_v.asGcRef()) |hr| {
                        const trap_fn = self.getPropStr(hr, "get");
                        if (trap_fn.isNonNullGcRef()) {
                            var kbuf_p: arena_mod.PalVec(u8) = .{};
                            defer kbuf_p.deinit(self.arena);
                            self.formatValue(dargs[1], &kbuf_p);
                            const targs = [_]DynVal{ target_v, self.makeString(kbuf_p.items), dargs[0] };
                            return self.invokeCallable(trap_fn, handler_v, &targs, &out_val);
                        }
                    }
                    ref = target_v.asGcRef() orelse return .completed;
                }
                if (JsArray.isArray(&self.heap, ref)) {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0) out_val = JsArray.getElem(&self.heap, ref, @intCast(idx));
                        return .completed;
                    }
                }
                if (JsTypedView.isTypedView(&self.heap, ref)) {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0) {
                            if (JsTypedView.sliceMut(&self.heap, ref)) |b| {
                                out_val = self.readTypedElem(JsTypedView.viewKind(&self.heap, ref), b, @intCast(idx));
                            }
                        }
                        return .completed;
                    }
                }
                if (self.bytesSliceOf(ref)) |b| {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0 and @as(usize, @intCast(idx)) < b.len) out_val = DynVal.fromInt32(b[@intCast(idx)]);
                        return .completed;
                    }
                }
                if (JsString.bytes(&self.heap, ref)) |s| {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0 and @as(usize, @intCast(idx)) < s.len) {
                            const one = [_]u8{s[@intCast(idx)]};
                            out_val = self.makeString(&one);
                        }
                        return .completed;
                    }
                }
                var kbuf: arena_mod.PalVec(u8) = .{};
                defer kbuf.deinit(self.arena);
                self.formatValue(dargs[1], &kbuf);
                if (self.atoms.intern(kbuf.items)) |ka| {
                    const raw_v = self.getPropOnAny(ref, ka);
                    if (raw_v.asGcRef()) |vr| {
                        if (JsAccessor.isAccessor(&self.heap, vr)) {
                            if (JsObject.slotSlice(&self.heap, vr)) |asl| {
                                if (asl[0].isNonNullGcRef()) {
                                    return self.invokeCallable(asl[0], dargs[0], &.{}, &out_val);
                                }
                            }
                            return .completed;
                        }
                    }
                    out_val = raw_v;
                }
            },
            .set_elem => {
                var ref = dargs[0].asGcRef() orelse return .completed;
                if (JsProxy.isProxy(&self.heap, ref)) {
                    const target_v = JsProxy.target(&self.heap, ref);
                    const handler_v = JsProxy.handler(&self.heap, ref);
                    if (handler_v.asGcRef()) |hr| {
                        const trap_fn = self.getPropStr(hr, "set");
                        if (trap_fn.isNonNullGcRef()) {
                            var kbuf_p: arena_mod.PalVec(u8) = .{};
                            defer kbuf_p.deinit(self.arena);
                            self.formatValue(dargs[1], &kbuf_p);
                            const targs = [_]DynVal{ target_v, self.makeString(kbuf_p.items), dargs[2], dargs[0] };
                            var dummy: DynVal = DynVal.undefined_val;
                            _ = self.invokeCallableSync(trap_fn, handler_v, &targs, &dummy);
                            out_val = dargs[2];
                            return .completed;
                        }
                    }
                    ref = target_v.asGcRef() orelse return .completed;
                }
                if (JsArray.isArray(&self.heap, ref)) {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0) _ = JsArray.setElem(&self.heap, self.arena, ref, @intCast(idx), dargs[2]);
                        out_val = dargs[2];
                        return .completed;
                    }
                }
                if (JsTypedView.isTypedView(&self.heap, ref)) {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0) {
                            if (JsTypedView.sliceMut(&self.heap, ref)) |b| {
                                self.writeTypedElem(JsTypedView.viewKind(&self.heap, ref), b, @intCast(idx), dargs[2]);
                            }
                        }
                        out_val = dargs[2];
                        return .completed;
                    }
                }
                if (self.bytesSliceOf(ref)) |b| {
                    if (dargs[1].asInt32()) |idx| {
                        if (idx >= 0 and @as(usize, @intCast(idx)) < b.len) {
                            b[@intCast(idx)] = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(dargs[2]))))));
                        }
                        out_val = dargs[2];
                        return .completed;
                    }
                }
                var kbuf: arena_mod.PalVec(u8) = .{};
                defer kbuf.deinit(self.arena);
                self.formatValue(dargs[1], &kbuf);
                if (self.atoms.intern(kbuf.items)) |ka| {
                    _ = self.setPropOnAny(ref, ka, dargs[2]);
                }
                out_val = dargs[2];
            },
            .call_val => {
                return self.invokeCallable(dargs[0], dargs[1], dargs[2..argc], &out_val);
            },
            .call_method => {
                const recv = dargs[0];
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                const pname = self.atoms.slice(a) orelse "";
                if (recv.asGcRef()) |rref| {
                    if (JsClosure.isClosure(&self.heap, rref) or JsNativeFn.isNativeFn(&self.heap, rref)) {
                        if (std.mem.eql(u8, pname, "call")) {
                            const margs = dargs[2..argc];
                            const this_a = if (margs.len >= 1) margs[0] else DynVal.undefined_val;
                            const call_a = if (margs.len >= 2) margs[1..] else &[_]DynVal{};
                            return self.invokeCallable(recv, this_a, call_a, &out_val);
                        }
                        if (std.mem.eql(u8, pname, "apply")) {
                            const margs = dargs[2..argc];
                            const this_a = if (margs.len >= 1) margs[0] else DynVal.undefined_val;
                            var unpacked = if (margs.len >= 2) self.unpackArrayArgs(margs[1]) else UnpackedArgs{};
                            defer unpacked.deinit(self.arena);
                            return self.invokeCallable(recv, this_a, unpacked.slice(), &out_val);
                        }
                    }
                    if (JsArray.isArray(&self.heap, rref) and !self.array_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.array_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, dargs[2..argc], &out_val);
                        }
                    } else if (JsMap.isMap(&self.heap, rref) and !self.map_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.map_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, dargs[2..argc], &out_val);
                        }
                    } else if (JsSet.isSet(&self.heap, rref) and !self.set_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.set_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, dargs[2..argc], &out_val);
                        }
                    } else if (JsString.isString(&self.heap, rref) and (std.mem.eql(u8, pname, "replace") or std.mem.eql(u8, pname, "replaceAll"))) {
                        const margs = dargs[2..argc];
                        if (margs.len >= 2) {
                            if (margs[1].asGcRef()) |fnr| {
                                if (JsClosure.isClosure(&self.heap, fnr)) {
                                    const helper = self.getGlobal("__mohabbatStringReplaceFn");
                                    if (helper.isNonNullGcRef()) {
                                        const hargs = [_]DynVal{ recv, margs[0], margs[1], DynVal.fromBool(std.mem.eql(u8, pname, "replaceAll")) };
                                        return self.invokeCallable(helper, DynVal.undefined_val, &hargs, &out_val);
                                    }
                                }
                            }
                        }
                    }
                }
                if (self.callBuiltinMethod(recv, pname, dargs[2..argc], &out_val)) {
                    return .completed;
                }
                const ref = recv.asGcRef() orelse return .trap;
                const callee = self.getPropOnAny(ref, a);
                return self.invokeCallable(callee, recv, dargs[2..argc], &out_val);
            },
            .new_val => {
                const ctor = dargs[0];
                if (ctor.asGcRef()) |cref| {
                    if (JsNativeFn.isNativeFn(&self.heap, cref)) {
                        return self.invokeCallable(ctor, DynVal.undefined_val, dargs[1..argc], &out_val);
                    }
                    if (JsObject.isObject(&self.heap, cref)) {
                        const cprop = self.getPropStr(cref, "_ctor");
                        if (cprop.isNonNullGcRef()) {
                            return self.invokeCallable(cprop, DynVal.undefined_val, dargs[1..argc], &out_val);
                        }
                    }
                    const proto = JsClosure.protoObj(&self.heap, cref);
                    // Default derived class constructor (`constructor(...args) { super(...args); }`)
                    if (JsClosure.funcId(&self.heap, cref)) |fid| {
                        if (fid == 0x7FFF_FFFF) {
                            const sup = JsClosure.superCtor(&self.heap, cref);
                            if (sup.isNonNullGcRef()) {
                                var sres: DynVal = DynVal.undefined_val;
                                const instance = JsObject.allocWithProto(&self.heap, 8, proto) orelse return .trap;
                                const st = self.invokeCallableSync(sup, DynVal.fromGcRef(instance), dargs[1..argc], &sres);
                                if (st != .completed) return st;
                                if (sres.asGcRef()) |sr| {
                                    if (JsTypedView.isTypedView(&self.heap, sr)) {
                                        if (JsObject.slotSlice(&self.heap, sr)) |vsl| {
                                            if (vsl.len > 4) vsl[4] = proto;
                                        }
                                        out_val = sres;
                                        return .completed;
                                    }
                                    out_val = sres;
                                    return .completed;
                                }
                                out_val = DynVal.fromGcRef(instance);
                                return .completed;
                            }
                        }
                    }
                    const instance = JsObject.allocWithProto(&self.heap, 8, proto) orelse return .trap;
                    const prev_derived = self.last_derived_this;
                    self.last_derived_this = DynVal.undefined_val;
                    var ret_v: DynVal = DynVal.undefined_val;
                    const st = self.invokeCallable(ctor, DynVal.fromGcRef(instance), dargs[1..argc], &ret_v);
                    if (st == .pushed_frame) {
                        if (self.active_fiber) |fiber| {
                            if (fiber.top_frame) |tf| {
                                if (tf.user_data != 0) {
                                    const scope: *JsCallScope = @ptrFromInt(tf.user_data);
                                    scope.is_new = true;
                                    scope.new_instance = DynVal.fromGcRef(instance);
                                    scope.prev_derived_this = prev_derived;
                                }
                            }
                        }
                        return .pushed_frame;
                    }
                    defer self.last_derived_this = prev_derived;
                    if (st != .completed) return st;
                    out_val = if (ret_v.isNonNullGcRef()) ret_v else if (self.last_derived_this.isNonNullGcRef()) self.last_derived_this else DynVal.fromGcRef(instance);
                    return .completed;
                }
                return .trap;
            },
            .bin_add => {
                // Fast i32 + i32 path
                if (dargs[0].asInt32()) |a| {
                    if (dargs[1].asInt32()) |b| {
                        const sum: i64 = @as(i64, a) + @as(i64, b);
                        out_val = if (sum >= std.math.minInt(i32) and sum <= std.math.maxInt(i32))
                            DynVal.fromInt32(@intCast(sum))
                        else
                            DynVal.fromFloat(@floatFromInt(sum));
                        return .completed;
                    }
                }
                // String concatenation if either operand is a string
                const a_str = if (dargs[0].asGcRef()) |r| JsString.isString(&self.heap, r) else false;
                const b_str = if (dargs[1].asGcRef()) |r| JsString.isString(&self.heap, r) else false;
                if (a_str or b_str) {
                    var sb: arena_mod.PalVec(u8) = .{};
                    defer sb.deinit(self.arena);
                    self.formatValue(dargs[0], &sb);
                    self.formatValue(dargs[1], &sb);
                    out_val = self.makeString(sb.items);
                    return .completed;
                }
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const rb = dargs[1].asGcRef() orelse return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        if (!JsBigInt.isBigInt(&self.heap, rb)) return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        out_val = DynVal.fromGcRef(JsBigInt.add(&self.heap, self.arena, ra, rb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(self.toNumber(dargs[0]) + self.toNumber(dargs[1]));
            },
            .bin_sub => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const rb = dargs[1].asGcRef() orelse return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        if (!JsBigInt.isBigInt(&self.heap, rb)) return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        out_val = DynVal.fromGcRef(JsBigInt.sub(&self.heap, self.arena, ra, rb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(self.toNumber(dargs[0]) - self.toNumber(dargs[1]));
            },
            .bin_mul => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const rb = dargs[1].asGcRef() orelse return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        if (!JsBigInt.isBigInt(&self.heap, rb)) return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        out_val = DynVal.fromGcRef(JsBigInt.mul(&self.heap, self.arena, ra, rb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(self.toNumber(dargs[0]) * self.toNumber(dargs[1]));
            },
            .bin_div => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 1) else 1;
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, if (bb != 0) @divTrunc(ba, bb) else 0) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(self.toNumber(dargs[0]) / self.toNumber(dargs[1]));
            },
            .bin_mod => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 1) else 1;
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, if (bb != 0) @rem(ba, bb) else 0) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(freestandingFmod(self.toNumber(dargs[0]), self.toNumber(dargs[1])));
            },
            .bin_pow => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const rb = dargs[1].asGcRef() orelse return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        if (!JsBigInt.isBigInt(&self.heap, rb)) return self.throwError("TypeError", "Cannot mix BigInt and other types");
                        if (JsBigInt.isNeg(&self.heap, rb)) return self.throwError("RangeError", "Exponent must be positive");
                        const exp_u = JsBigInt.valueU64(&self.heap, rb) orelse 0;
                        out_val = DynVal.fromGcRef(JsBigInt.pow(&self.heap, self.arena, ra, exp_u) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(freestandingPow(self.toNumber(dargs[0]), self.toNumber(dargs[1])));
            },
            .bin_bit_and => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 0) else 0;
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, ba & bb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = DynVal.fromInt32(@as(i32, @intFromFloat(self.toNumber(dargs[0]))) & @as(i32, @intFromFloat(self.toNumber(dargs[1]))));
            },
            .bin_bit_or => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 0) else 0;
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, ba | bb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = DynVal.fromInt32(@as(i32, @intFromFloat(self.toNumber(dargs[0]))) | @as(i32, @intFromFloat(self.toNumber(dargs[1]))));
            },
            .bin_bit_xor => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 0) else 0;
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, ba ^ bb) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = DynVal.fromInt32(@as(i32, @intFromFloat(self.toNumber(dargs[0]))) ^ @as(i32, @intFromFloat(self.toNumber(dargs[1]))));
            },
            .bin_shl => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 0) else 0;
                        const res_r = if (bb >= 0)
                            JsBigInt.shl(&self.heap, self.arena, ra, @intCast(@min(bb, 65536)))
                        else
                            JsBigInt.shr(&self.heap, self.arena, ra, @intCast(@min(-bb, 65536)));
                        out_val = DynVal.fromGcRef(res_r orelse return .trap);
                        return .completed;
                    }
                }
                const sh: u5 = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(dargs[1]))))));
                out_val = DynVal.fromInt32(@as(i32, @intFromFloat(self.toNumber(dargs[0]))) << sh);
            },
            .bin_shr => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        const bb: i64 = if (dargs[1].asGcRef()) |rb| (JsBigInt.value(&self.heap, rb) orelse 0) else 0;
                        const res_r = if (bb >= 0)
                            JsBigInt.shr(&self.heap, self.arena, ra, @intCast(@min(bb, 65536)))
                        else
                            JsBigInt.shl(&self.heap, self.arena, ra, @intCast(@min(-bb, 65536)));
                        out_val = DynVal.fromGcRef(res_r orelse return .trap);
                        return .completed;
                    }
                }
                const sh: u5 = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(dargs[1]))))));
                out_val = DynVal.fromInt32(@as(i32, @intFromFloat(self.toNumber(dargs[0]))) >> sh);
            },
            .bin_ushr => {
                const sh: u5 = @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(dargs[1]))))));
                const u: u32 = @as(u32, @bitCast(@as(i32, @intFromFloat(self.toNumber(dargs[0]))))) >> sh;
                out_val = fromNumber(@floatFromInt(u));
            },
            .cmp_strict_eq => out_val = DynVal.fromBool(self.strictEquals(dargs[0], dargs[1])),
            .cmp_strict_ne => out_val = DynVal.fromBool(!self.strictEquals(dargs[0], dargs[1])),
            .cmp_eq, .cmp_ne => {
                const eq = blk_eq: {
                    const a = dargs[0];
                    const b = dargs[1];
                    if (self.strictEquals(a, b)) break :blk_eq true;
                    const a_nullish = (a.bits == DynVal.null_val.bits or a.bits == DynVal.undefined_val.bits);
                    const b_nullish = (b.bits == DynVal.null_val.bits or b.bits == DynVal.undefined_val.bits);
                    if (a_nullish and b_nullish) break :blk_eq true;
                    if (a_nullish or b_nullish) break :blk_eq false;
                    const a_num = (a.asInt32() != null or a.asFloat() != null);
                    const b_num = (b.asInt32() != null or b.asFloat() != null);
                    const a_bool = (a.asBool() != null);
                    const b_bool = (b.asBool() != null);
                    const a_str = if (a.asGcRef()) |r| JsString.isString(&self.heap, r) else false;
                    const b_str = if (b.asGcRef()) |r| JsString.isString(&self.heap, r) else false;
                    if (a_bool or b_bool) break :blk_eq (self.toNumber(a) == self.toNumber(b));
                    if ((a_num and b_str) or (a_str and b_num)) break :blk_eq (self.toNumber(a) == self.toNumber(b));
                    break :blk_eq false;
                };
                out_val = DynVal.fromBool(if (op == .cmp_eq) eq else !eq);
            },
            .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                @setEvalBranchQuota(10000);
                const res = blk_cmp: {
                    const as = if (dargs[0].asGcRef()) |r| JsString.bytes(&self.heap, r) else null;
                    const bs = if (dargs[1].asGcRef()) |r| JsString.bytes(&self.heap, r) else null;
                    if (as != null and bs != null) {
                        const ord = std.mem.order(u8, as.?, bs.?);
                        break :blk_cmp switch (op) {
                            .cmp_lt => ord == .lt,
                            .cmp_le => ord != .gt,
                            .cmp_gt => ord == .gt,
                            .cmp_ge => ord != .lt,
                            else => false,
                        };
                    }
                    const a_bi = if (dargs[0].asGcRef()) |r| (if (JsBigInt.isBigInt(&self.heap, r)) r else null) else null;
                    const b_bi = if (dargs[1].asGcRef()) |r| (if (JsBigInt.isBigInt(&self.heap, r)) r else null) else null;
                    if (a_bi != null and b_bi != null) {
                        const ord = JsBigInt.cmp(&self.heap, a_bi.?, b_bi.?);
                        break :blk_cmp switch (op) {
                            .cmp_lt => ord == .lt,
                            .cmp_le => ord != .gt,
                            .cmp_gt => ord == .gt,
                            .cmp_ge => ord != .lt,
                            else => false,
                        };
                    }
                    const an = if (a_bi) |r| @as(f64, @floatFromInt(JsBigInt.value(&self.heap, r) orelse 0)) else self.toNumber(dargs[0]);
                    const bn = if (b_bi) |r| @as(f64, @floatFromInt(JsBigInt.value(&self.heap, r) orelse 0)) else self.toNumber(dargs[1]);
                    break :blk_cmp switch (op) {
                        .cmp_lt => an < bn,
                        .cmp_le => an <= bn,
                        .cmp_gt => an > bn,
                        .cmp_ge => an >= bn,
                        else => false,
                    };
                };
                out_val = DynVal.fromBool(res);
            },
            .op_in => {
                if (dargs[1].asGcRef()) |pr| {
                    if (JsProxy.isProxy(&self.heap, pr)) {
                        const target_v = JsProxy.target(&self.heap, pr);
                        const handler_v = JsProxy.handler(&self.heap, pr);
                        if (handler_v.asGcRef()) |hr| {
                            const trap_fn = self.getPropStr(hr, "has");
                            if (trap_fn.isNonNullGcRef()) {
                                var kbuf_p: arena_mod.PalVec(u8) = .{};
                                defer kbuf_p.deinit(self.arena);
                                self.formatValue(dargs[0], &kbuf_p);
                                const targs = [_]DynVal{ target_v, self.makeString(kbuf_p.items) };
                                var tres: DynVal = DynVal.false_val;
                                _ = self.invokeCallableSync(trap_fn, handler_v, &targs, &tres);
                                out_val = DynVal.fromBool(self.isTruthy(tres));
                                return .completed;
                            }
                        }
                        dargs[1] = target_v;
                    }
                }
                const found = if (dargs[1].asGcRef()) |ref| blk: {
                    if (JsArray.isArray(&self.heap, ref)) {
                        if (dargs[0].asInt32()) |idx| {
                            break :blk idx >= 0 and @as(u32, @intCast(idx)) < JsArray.length(&self.heap, ref);
                        }
                    }
                    if (self.bytesSliceOf(ref)) |b| {
                        if (dargs[0].asInt32()) |idx| {
                            break :blk idx >= 0 and @as(usize, @intCast(idx)) < b.len;
                        }
                    }
                    var kbuf: arena_mod.PalVec(u8) = .{};
                    defer kbuf.deinit(self.arena);
                    self.formatValue(dargs[0], &kbuf);
                    if (JsArray.isArray(&self.heap, ref)) {
                        if (std.fmt.parseInt(u32, kbuf.items, 10)) |idx| {
                            break :blk idx < JsArray.length(&self.heap, ref);
                        } else |_| {}
                    }
                    const ka = self.atoms.lookup(kbuf.items) orelse break :blk false;
                    if (JsObject.isObject(&self.heap, ref)) {
                        var cur = ref;
                        var d: u32 = 0;
                        while (d < 32) : (d += 1) {
                            if (JsObject.hasOwnProp(&self.heap, &self.shapes, cur, ka)) break :blk true;
                            cur = JsObject.getProto(&self.heap, cur).asGcRef() orelse break;
                        }
                        break :blk false;
                    }
                    break :blk self.getPropOnAny(ref, ka).bits != DynVal.undefined_val.bits;
                } else false;
                out_val = DynVal.fromBool(found);
            },
            .op_instanceof => {
                var match = false;
                if (dargs[0].asGcRef()) |obj_ref| {
                    if (dargs[1].asGcRef()) |ctor_ref| {
                        const want_proto = if (JsClosure.isClosure(&self.heap, ctor_ref))
                            JsClosure.protoObj(&self.heap, ctor_ref)
                        else if (self.atoms.lookup("prototype")) |pa|
                            self.getPropOnAny(ctor_ref, pa)
                        else
                            DynVal.null_val;
                        // Fast checks for native builtin constructors (ArrayBuffer, Uint8Array, RegExp, Map, Set, Promise, Array)
                        if (JsNativeFn.nativeId(&self.heap, ctor_ref)) |nid| {
                            if (nid == NATIVE_ARRAYBUFFER_CTOR and JsBuffer.isBuffer(&self.heap, obj_ref)) match = true;
                            if (nid == NATIVE_UINT8ARRAY_CTOR and (JsTypedView.isTypedView(&self.heap, obj_ref) or JsBuffer.isBuffer(&self.heap, obj_ref))) match = true;
                            if (nid == NATIVE_REGEXP_CTOR and JsRegExp.isRegExp(&self.heap, obj_ref)) match = true;
                            if (nid == NATIVE_MAP_CTOR and JsMap.isMap(&self.heap, obj_ref)) match = true;
                            if (nid == NATIVE_SET_CTOR and JsSet.isSet(&self.heap, obj_ref)) match = true;
                            if (nid == NATIVE_PROMISE_CTOR and JsPromise.isPromise(&self.heap, obj_ref)) match = true;
                            if (nid == NATIVE_ARRAY_CTOR and JsArray.isArray(&self.heap, obj_ref)) match = true;
                        }
                        if (!match and want_proto.isNonNullGcRef()) {
                            var cur: DynVal = if (JsTypedView.isTypedView(&self.heap, obj_ref)) blk_tv: {
                                const cp = JsTypedView.customProto(&self.heap, obj_ref);
                                break :blk_tv if (cp.isNonNullGcRef()) cp else DynVal.fromGcRef(self.uint8_proto);
                            } else if (JsBuffer.isBuffer(&self.heap, obj_ref))
                                DynVal.fromGcRef(self.uint8_proto)
                            else if (JsArray.isArray(&self.heap, obj_ref))
                                DynVal.fromGcRef(self.array_proto)
                            else if (JsObject.isObject(&self.heap, obj_ref))
                                JsObject.getProto(&self.heap, obj_ref)
                            else
                                DynVal.null_val;
                            var d: u32 = 0;
                            while (d < 32 and cur.isNonNullGcRef()) : (d += 1) {
                                if (cur.bits == want_proto.bits) {
                                    match = true;
                                    break;
                                }
                                cur = JsObject.getProto(&self.heap, cur.asGcRef().?);
                            }
                        }
                    }
                }
                out_val = DynVal.fromBool(match);
            },
            .un_neg => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.isBigInt(&self.heap, ra)) {
                        out_val = DynVal.fromGcRef(JsBigInt.negate(&self.heap, self.arena, ra) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = fromNumber(-self.toNumber(dargs[0]));
            },
            .un_pos => out_val = fromNumber(self.toNumber(dargs[0])),
            .un_not => out_val = DynVal.fromBool(!self.isTruthy(dargs[0])),
            .un_bitnot => {
                if (dargs[0].asGcRef()) |ra| {
                    if (JsBigInt.value(&self.heap, ra)) |ba| {
                        out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, ~ba) orelse return .trap);
                        return .completed;
                    }
                }
                out_val = DynVal.fromInt32(~@as(i32, @intFromFloat(self.toNumber(dargs[0]))));
            },
            .un_typeof => {
                const ty_s: []const u8 = if (dargs[0].bits == DynVal.undefined_val.bits)
                    "undefined"
                else if (dargs[0].bits == DynVal.null_val.bits)
                    "object"
                else if (dargs[0].asBool() != null)
                    "boolean"
                else if (dargs[0].asInt32() != null or dargs[0].asFloat() != null)
                    "number"
                else if (dargs[0].asGcRef()) |r|
                    if (JsString.isString(&self.heap, r))
                        "string"
                    else if (JsSymbol.isSymbol(&self.heap, r))
                        "symbol"
                    else if (JsBigInt.isBigInt(&self.heap, r))
                        "bigint"
                    else if (JsClosure.isClosure(&self.heap, r) or JsNativeFn.isNativeFn(&self.heap, r))
                        "function"
                    else
                        "object"
                else
                    "undefined";
                out_val = self.makeString(ty_s);
            },
            .to_bool => {
                out_val = DynVal.fromInt32(if (self.isTruthy(dargs[0])) 1 else 0);
            },
            .throw_val => {
                return self.throwException(dargs[0]);
            },
            .delete_prop => {
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                if (dargs[0].asGcRef()) |ref_in| {
                    var ref = ref_in;
                    if (JsProxy.isProxy(&self.heap, ref)) {
                        const target_v = JsProxy.target(&self.heap, ref);
                        const handler_v = JsProxy.handler(&self.heap, ref);
                        if (handler_v.asGcRef()) |hr| {
                            const trap_fn = self.getPropStr(hr, "deleteProperty");
                            if (trap_fn.isNonNullGcRef()) {
                                const targs = [_]DynVal{ target_v, self.makeString(self.atoms.slice(a) orelse "") };
                                var tres: DynVal = DynVal.true_val;
                                _ = self.invokeCallableSync(trap_fn, handler_v, &targs, &tres);
                                out_val = DynVal.fromBool(self.isTruthy(tres));
                                return .completed;
                            }
                        }
                        ref = target_v.asGcRef() orelse {
                            out_val = DynVal.true_val;
                            return .completed;
                        };
                    }
                    _ = JsObject.deleteOwnProp(&self.heap, &self.shapes, ref, a);
                }
                out_val = DynVal.true_val;
            },
            .delete_elem => {
                if (dargs[0].asGcRef()) |ref| {
                    var kbuf: arena_mod.PalVec(u8) = .{};
                    defer kbuf.deinit(self.arena);
                    self.formatValue(dargs[1], &kbuf);
                    if (self.atoms.lookup(kbuf.items)) |ka| {
                        _ = JsObject.deleteOwnProp(&self.heap, &self.shapes, ref, ka);
                    }
                }
                out_val = DynVal.true_val;
            },
            .push_env => {
                const ne = JsObject.allocWithProto(&self.heap, 8, DynVal.fromGcRef(self.cur_env)) orelse return .trap;
                self.cur_env = ne;
            },
            .pop_env => {
                const p = JsObject.getProto(&self.heap, self.cur_env);
                if (p.asGcRef()) |pr| self.cur_env = pr;
            },
            .env_def => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, self.cur_env, a, dargs[1]);
                out_val = dargs[1];
            },
            .env_get => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                if (self.atoms.slice(a)) |nm| {
                    if (std.mem.eql(u8, nm, "arguments")) {
                        const arr = JsArray.alloc(&self.heap, @intCast(@max(self.cur_call_args.len, 2))) orelse return .trap;
                        for (self.cur_call_args) |ca_v| _ = JsArray.push(&self.heap, self.arena, arr, ca_v);
                        out_val = DynVal.fromGcRef(arr);
                        return .completed;
                    }
                }
                out_val = JsObject.getProp(&self.heap, &self.shapes, self.cur_env, a);
            },
            .env_set => {
                const a: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                // Walk lexical chain to update existing binding, else set on global_obj.
                var cur = self.cur_env;
                var found = false;
                var d: u32 = 0;
                while (d < 32) : (d += 1) {
                    if (JsObject.hasOwnProp(&self.heap, &self.shapes, cur, a)) {
                        _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, cur, a, dargs[1]);
                        found = true;
                        break;
                    }
                    const pr = JsObject.getProto(&self.heap, cur).asGcRef() orelse break;
                    cur = pr;
                }
                if (!found) _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, self.global_obj, a, dargs[1]);
                out_val = dargs[1];
            },
            .try_push => {
                const cblk: u32 = @intCast(dargs[0].asInt32() orelse 0);
                const depth: u32 = if (self.active_fiber) |f| f.call_depth else 0;
                _ = self.try_stack.append(self.arena, .{
                    .fiber = self.active_fiber,
                    .frame_depth = depth,
                    .catch_blk_idx = cblk,
                    .saved_env = self.cur_env,
                });
            },
            .try_pop => {
                var idx: usize = self.try_stack.items.len;
                while (idx > 0) {
                    idx -= 1;
                    if (self.try_stack.items[idx].fiber == self.active_fiber) {
                        const rem = self.try_stack.items.len - 1;
                        if (idx < rem) std.mem.copyForwards(TryHandler, self.try_stack.items[idx..rem], self.try_stack.items[idx + 1 ..]);
                        self.try_stack.items.len = rem;
                        break;
                    }
                }
            },
            .catch_take => {
                out_val = self.last_exception;
                self.has_exception = false;
                self.last_exception = DynVal.undefined_val;
            },
            .iter_keys => {
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (dargs[0].asGcRef()) |ref| {
                    if (JsObject.isObject(&self.heap, ref)) {
                        if (self.heap.headerPtr(ref)) |hdr| {
                            var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                            defer keys.deinit(self.arena);
                            _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                            for (keys.items) |k| {
                                _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(self.atoms.slice(k) orelse ""));
                            }
                        }
                    } else if (JsArray.isArray(&self.heap, ref)) {
                        const len = JsArray.length(&self.heap, ref);
                        for (0..len) |i| {
                            var ib: [16]u8 = undefined;
                            _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(formatI64Freestanding(@intCast(i), &ib)));
                        }
                    }
                }
                out_val = DynVal.fromGcRef(arr);
            },
            .iter_values => {
                if (dargs[0].asGcRef()) |ref| {
                    if (JsArray.isArray(&self.heap, ref)) {
                        out_val = dargs[0];
                        return .completed;
                    }
                    if (JsSet.valsArr(&self.heap, ref)) |va| {
                        out_val = DynVal.fromGcRef(va);
                        return .completed;
                    }
                    if (JsString.bytes(&self.heap, ref)) |s| {
                        const arr = JsArray.alloc(&self.heap, @intCast(@max(s.len, 4))) orelse return .trap;
                        for (s) |ch| {
                            const one = [_]u8{ch};
                            _ = JsArray.push(&self.heap, self.arena, arr, self.makeString(&one));
                        }
                        out_val = DynVal.fromGcRef(arr);
                        return .completed;
                    }
                    if (JsObject.isObject(&self.heap, ref)) {
                        const gen_arr = self.getPropStr(ref, "_arr");
                        if (gen_arr.asGcRef()) |gar| {
                            if (JsArray.isArray(&self.heap, gar)) {
                                out_val = gen_arr;
                                return .completed;
                            }
                        }
                        const a_it = self.atoms.intern("@@sym:1") orelse return .trap;
                        const it_fn = self.getPropOnAny(ref, a_it);
                        if (it_fn.isNonNullGcRef()) {
                            var it_obj: DynVal = DynVal.undefined_val;
                            if (self.invokeCallableSync(it_fn, dargs[0], &.{}, &it_obj) == .completed) {
                                if (it_obj.asGcRef()) |ir| {
                                    const next_fn = self.getPropStr(ir, "next");
                                    if (next_fn.isNonNullGcRef()) {
                                        const arr = JsArray.alloc(&self.heap, 8) orelse return .trap;
                                        var guard: u32 = 0;
                                        while (guard < 65536) : (guard += 1) {
                                            var step_v: DynVal = DynVal.undefined_val;
                                            if (self.invokeCallableSync(next_fn, it_obj, &.{}, &step_v) != .completed) break;
                                            const sr = step_v.asGcRef() orelse break;
                                            if (self.isTruthy(self.getPropStr(sr, "done"))) break;
                                            _ = JsArray.push(&self.heap, self.arena, arr, self.getPropStr(sr, "value"));
                                        }
                                        out_val = DynVal.fromGcRef(arr);
                                        return .completed;
                                    }
                                }
                            }
                        }
                    }
                }
                out_val = DynVal.fromGcRef(JsArray.alloc(&self.heap, 1) orelse return .trap);
            },
            .array_spread => {
                if (dargs[0].asGcRef()) |dst| {
                    if (dargs[1].asGcRef()) |src| {
                        if (JsArray.isArray(&self.heap, src)) {
                            const len = JsArray.length(&self.heap, src);
                            for (0..len) |i| _ = JsArray.push(&self.heap, self.arena, dst, JsArray.getElem(&self.heap, src, @intCast(i)));
                        } else if (JsSet.valsArr(&self.heap, src)) |va| {
                            const len = JsArray.length(&self.heap, va);
                            for (0..len) |i| _ = JsArray.push(&self.heap, self.arena, dst, JsArray.getElem(&self.heap, va, @intCast(i)));
                        } else if (self.bytesSliceOf(src)) |b| {
                            for (b) |byte| _ = JsArray.push(&self.heap, self.arena, dst, DynVal.fromInt32(byte));
                        }
                    }
                }
                out_val = dargs[0];
            },
            .obj_spread => {
                if (dargs[0].asGcRef()) |dst| {
                    if (dargs[1].asGcRef()) |src| {
                        if (JsObject.isObject(&self.heap, src)) {
                            if (self.heap.headerPtr(src)) |hdr| {
                                var keys: arena_mod.PalVec(atom_mod.Atom) = .{};
                                defer keys.deinit(self.arena);
                                _ = self.shapes.collectAtoms(hdr.shape_or_type, &keys);
                                for (keys.items) |k| {
                                    if (JsObject.getOwnProp(&self.heap, &self.shapes, src, k)) |pv| {
                                        _ = JsObject.setProp(&self.heap, self.arena, &self.shapes, dst, k, pv);
                                    }
                                }
                            }
                        }
                    }
                }
                out_val = dargs[0];
            },
            .new_regexp => {
                const pa: atom_mod.Atom = @enumFromInt(dargs[0].asSymbol() orelse 0);
                const fa: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                const pat = self.atoms.slice(pa) orelse "";
                const flg = self.atoms.slice(fa) orelse "";
                out_val = DynVal.fromGcRef(JsRegExp.alloc(&self.heap, pat, flg) orelse return .trap);
            },
            .get_args_array => {
                const start_i: usize = @intCast(@max(0, dargs[0].asInt32() orelse 0));
                const arr = JsArray.alloc(&self.heap, 4) orelse return .trap;
                if (start_i < self.cur_call_args.len) {
                    for (self.cur_call_args[start_i..]) |av| _ = JsArray.push(&self.heap, self.arena, arr, av);
                }
                out_val = DynVal.fromGcRef(arr);
            },
            .call_val_spread => {
                // args: [callee, this_val, args_array]
                var unpacked = self.unpackArrayArgs(dargs[2]);
                defer unpacked.deinit(self.arena);
                return self.invokeCallable(dargs[0], dargs[1], unpacked.slice(), &out_val);
            },
            .call_method_spread => {
                // args: [recv, prop_atom_sym, args_array]
                const recv = dargs[0];
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                const pname = self.atoms.slice(a) orelse "";
                var unpacked = self.unpackArrayArgs(dargs[2]);
                defer unpacked.deinit(self.arena);
                if (recv.asGcRef()) |rref| {
                    if (JsArray.isArray(&self.heap, rref) and !self.array_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.array_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, unpacked.slice(), &out_val);
                        }
                    } else if (JsMap.isMap(&self.heap, rref) and !self.map_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.map_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, unpacked.slice(), &out_val);
                        }
                    } else if (JsSet.isSet(&self.heap, rref) and !self.set_proto.isNull()) {
                        const proto_fn = self.getPropStr(self.set_proto, pname);
                        if (proto_fn.isNonNullGcRef()) {
                            return self.invokeCallable(proto_fn, recv, unpacked.slice(), &out_val);
                        }
                    }
                }
                if (self.callBuiltinMethod(recv, pname, unpacked.slice(), &out_val)) {
                    return .completed;
                }
                const ref = recv.asGcRef() orelse return .trap;
                const callee = self.getPropOnAny(ref, a);
                return self.invokeCallable(callee, recv, unpacked.slice(), &out_val);
            },
            .new_val_spread => {
                // args: [ctor, args_array]
                var unpacked = self.unpackArrayArgs(dargs[1]);
                defer unpacked.deinit(self.arena);
                const ctor = dargs[0];
                if (ctor.asGcRef()) |cref| {
                    if (JsNativeFn.isNativeFn(&self.heap, cref)) {
                        return self.invokeCallable(ctor, DynVal.undefined_val, unpacked.slice(), &out_val);
                    }
                    const proto = JsClosure.protoObj(&self.heap, cref);
                    if (JsClosure.funcId(&self.heap, cref)) |fid| {
                        if (fid == 0x7FFF_FFFF) {
                            const sup = JsClosure.superCtor(&self.heap, cref);
                            if (sup.isNonNullGcRef()) {
                                var sres: DynVal = DynVal.undefined_val;
                                const instance = JsObject.allocWithProto(&self.heap, 8, proto) orelse return .trap;
                                const st = self.invokeCallableSync(sup, DynVal.fromGcRef(instance), unpacked.slice(), &sres);
                                if (st != .completed) return st;
                                if (sres.asGcRef()) |sr| {
                                    if (JsTypedView.isTypedView(&self.heap, sr)) {
                                        if (JsObject.slotSlice(&self.heap, sr)) |vsl| {
                                            if (vsl.len > 4) vsl[4] = proto;
                                        }
                                    }
                                    out_val = sres;
                                    return .completed;
                                }
                                out_val = DynVal.fromGcRef(instance);
                                return .completed;
                            }
                        }
                    }
                    const instance = JsObject.allocWithProto(&self.heap, 8, proto) orelse return .trap;
                    var ret_v: DynVal = DynVal.undefined_val;
                    const st = self.invokeCallable(ctor, DynVal.fromGcRef(instance), unpacked.slice(), &ret_v);
                    if (st == .pushed_frame) {
                        if (self.active_fiber) |fiber| {
                            if (fiber.top_frame) |tf| {
                                if (tf.user_data != 0) {
                                    const scope: *JsCallScope = @ptrFromInt(tf.user_data);
                                    scope.is_new = true;
                                    scope.new_instance = DynVal.fromGcRef(instance);
                                    scope.prev_derived_this = self.last_derived_this;
                                }
                            }
                        }
                        return .pushed_frame;
                    }
                    if (st != .completed) return st;
                    out_val = if (ret_v.isNonNullGcRef()) ret_v else DynVal.fromGcRef(instance);
                    return .completed;
                }
                return .trap;
            },
            .new_bigint => {
                const lo: u32 = @bitCast(dargs[0].asInt32() orelse 0);
                const hi: u32 = @bitCast(dargs[1].asInt32() orelse 0);
                const v: i64 = @bitCast((@as(u64, hi) << 32) | @as(u64, lo));
                out_val = DynVal.fromGcRef(JsBigInt.alloc(&self.heap, v) orelse return .trap);
            },
            .define_accessor => {
                // args: [target_obj, key_or_sym, kind(1=get,2=set), fn_val]
                if (dargs[0].asGcRef()) |target_r| {
                    const ka: atom_mod.Atom = if (dargs[1].asSymbol()) |s|
                        @enumFromInt(s)
                    else blk_k: {
                        var kbuf: arena_mod.PalVec(u8) = .{};
                        defer kbuf.deinit(self.arena);
                        self.formatValue(dargs[1], &kbuf);
                        break :blk_k self.atoms.intern(kbuf.items) orelse return .trap;
                    };
                    const kind = dargs[2].asInt32() orelse 1;
                    const existing = JsObject.getOwnProp(&self.heap, &self.shapes, target_r, ka);
                    var g_v = DynVal.undefined_val;
                    var s_v = DynVal.undefined_val;
                    if (existing) |ev| {
                        if (ev.asGcRef()) |er| {
                            if (JsAccessor.isAccessor(&self.heap, er)) {
                                if (JsObject.slotSlice(&self.heap, er)) |asl| {
                                    g_v = asl[0];
                                    s_v = asl[1];
                                }
                            }
                        }
                    }
                    if (kind == 1) g_v = dargs[3] else s_v = dargs[3];
                    const acc = JsAccessor.alloc(&self.heap, g_v, s_v) orelse return .trap;
                    _ = self.setPropOnAny(target_r, ka, DynVal.fromGcRef(acc));
                }
                out_val = dargs[0];
            },
            .set_class_static => {
                if (argc >= 3) {
                    if (dargs[0].asGcRef()) |ctor_r| {
                        const ka: atom_mod.Atom = if (dargs[1].asSymbol()) |s|
                            @enumFromInt(s)
                        else blk_sk: {
                            var kbuf: arena_mod.PalVec(u8) = .{};
                            defer kbuf.deinit(self.arena);
                            self.formatValue(dargs[1], &kbuf);
                            break :blk_sk self.atoms.intern(kbuf.items) orelse return .trap;
                        };
                        _ = self.setPropOnAny(ctor_r, ka, dargs[2]);
                    }
                }
                out_val = dargs[0];
            },
            .super_call => {
                // Invoke super constructor of `cur_callee` with `this = dargs[0]`.
                // If super returns a new object (e.g. `Uint8Array` for `class Buffer extends Uint8Array`),
                // bind its custom prototype to `cur_callee.prototype` and rebind `this` (local slot 0)!
                const this_v = dargs[0];
                if (self.cur_callee.asGcRef()) |cref| {
                    const sup = JsClosure.superCtor(&self.heap, cref);
                    if (sup.isNonNullGcRef()) {
                        var sres: DynVal = DynVal.undefined_val;
                        const st = self.invokeCallable(sup, this_v, dargs[1..argc], &sres);
                        if (st != .completed) return st;
                        if (sres.asGcRef()) |sr| {
                            if (sres.bits != this_v.bits) {
                                const my_proto = JsClosure.protoObj(&self.heap, cref);
                                if (JsTypedView.isTypedView(&self.heap, sr)) {
                                    if (JsObject.slotSlice(&self.heap, sr)) |vsl| {
                                        if (vsl.len > 4) vsl[4] = my_proto;
                                    }
                                } else if (JsObject.isObject(&self.heap, sr) and my_proto.isNonNullGcRef()) {
                                    JsObject.setProto(&self.heap, self.arena, sr, my_proto);
                                }
                                self.last_derived_this = sres;
                                if (self.active_fiber) |fib| {
                                    if (fib.top_frame) |tf| {
                                        if (tf.locals.len > 0) tf.locals[0] = sres.bits;
                                    }
                                }
                                out_val = sres;
                                return .completed;
                            }
                        }
                        out_val = if (sres.isNonNullGcRef()) sres else this_v;
                        return .completed;
                    }
                }
                out_val = this_v;
            },
            .super_method => {
                const this_v = dargs[0];
                const a: atom_mod.Atom = @enumFromInt(dargs[1].asSymbol() orelse 0);
                const pname = self.atoms.slice(a) orelse "";
                if (self.callBuiltinMethod(this_v, pname, dargs[2..argc], &out_val)) {
                    return .completed;
                }
                if (this_v.asGcRef()) |tr| {
                    var start_proto = GcRef.null_ref;
                    var cur = JsObject.getProto(&self.heap, tr);
                    var guard: u32 = 0;
                    while (guard < 16) : (guard += 1) {
                        const cr = cur.asGcRef() orelse break;
                        if (self.cur_callee.isNonNullGcRef()) {
                            if (JsObject.getOwnProp(&self.heap, &self.shapes, cr, a)) |ov| {
                                if (ov.bits == self.cur_callee.bits) {
                                    start_proto = JsObject.getProto(&self.heap, cr).asGcRef() orelse GcRef.null_ref;
                                    break;
                                }
                            }
                        }
                        cur = JsObject.getProto(&self.heap, cr);
                    }
                    if (start_proto.isNull()) {
                        if (JsObject.getProto(&self.heap, tr).asGcRef()) |p1r| {
                            start_proto = JsObject.getProto(&self.heap, p1r).asGcRef() orelse GcRef.null_ref;
                        }
                    }
                    if (!start_proto.isNull()) {
                        const callee = self.getPropOnAny(start_proto, a);
                        if (callee.isNonNullGcRef()) return self.invokeCallable(callee, this_v, dargs[2..argc], &out_val);
                    }
                }
                out_val = DynVal.undefined_val;
            },
            .await_val => {
                if (dargs[0].asGcRef()) |pr| {
                    if (JsPromise.isPromise(&self.heap, pr)) {
                        self.drainMicrotasks();
                        const st = JsPromise.state(&self.heap, pr);
                        if (st == JsPromise.STATE_FULFILLED) {
                            out_val = JsPromise.value(&self.heap, pr);
                            return .completed;
                        }
                        if (st == JsPromise.STATE_REJECTED) {
                            return self.throwException(JsPromise.value(&self.heap, pr));
                        }
                        // Pending Promise (backed by async PAL I/O): suspend fiber until settled!
                        self.awaiting_promise = pr;
                        return .suspend_fiber;
                    }
                }
                out_val = dargs[0];
            },
            .wrap_async_ret => {
                if (dargs[0].asGcRef()) |pr| {
                    if (JsPromise.isPromise(&self.heap, pr)) {
                        out_val = dargs[0];
                        return .completed;
                    }
                }
                const p = JsPromise.alloc(&self.heap) orelse return .trap;
                _ = JsPromise.settle(&self.heap, self.arena, p, JsPromise.STATE_FULFILLED, dargs[0]);
                out_val = DynVal.fromGcRef(p);
            },
            .yield_val => {
                if (self.active_gen) |gs| {
                    gs.yielded_val = dargs[0];
                    gs.did_yield = true;
                    return .suspend_fiber;
                }
                out_val = dargs[0];
            },
            .get_async_iter => {
                if (dargs[0].asGcRef()) |ref| {
                    // 1. Check `[Symbol.asyncIterator]` (`@@sym:2`)
                    const a_ai = self.atoms.intern("@@sym:2") orelse return .trap;
                    const ai_fn = self.getPropOnAny(ref, a_ai);
                    if (ai_fn.isNonNullGcRef()) {
                        return self.invokeCallable(ai_fn, dargs[0], &.{}, &out_val);
                    }
                    // 2. Check `[Symbol.iterator]` (`@@sym:1`)
                    const a_si = self.atoms.intern("@@sym:1") orelse return .trap;
                    const si_fn = self.getPropOnAny(ref, a_si);
                    if (si_fn.isNonNullGcRef()) {
                        return self.invokeCallable(si_fn, dargs[0], &.{}, &out_val);
                    }
                    // 3. Fallback: wrap JsArray as an async iterator
                    if (JsArray.isArray(&self.heap, ref)) {
                        const it_obj = JsObject.alloc(&self.heap, 6) orelse return .trap;
                        _ = self.setPropStr(it_obj, "_arr", dargs[0]);
                        _ = self.setPropStr(it_obj, "_idx", DynVal.fromInt32(0));
                        _ = self.setPropStr(it_obj, "_async", DynVal.true_val);
                        _ = self.setPropStr(it_obj, "next", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_GEN_NEXT, DynVal.fromGcRef(it_obj)) orelse return .trap));
                        out_val = DynVal.fromGcRef(it_obj);
                        return .completed;
                    }
                }
                const empty_it = JsObject.alloc(&self.heap, 4) orelse return .trap;
                _ = self.setPropStr(empty_it, "_async", DynVal.true_val);
                _ = self.setPropStr(empty_it, "next", DynVal.fromGcRef(JsNativeFn.alloc(&self.heap, NATIVE_GEN_NEXT, DynVal.fromGcRef(empty_it)) orelse return .trap));
                out_val = DynVal.fromGcRef(empty_it);
            },
        }
        return .completed;
    }

    fn icGetProp(ctx: ?*anyopaque, obj_bits: u64, atom_raw: u32) u64 {
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const dv: DynVal = .{ .bits = obj_bits };
        const ref = dv.asGcRef() orelse return DynVal.undefined_val.bits;
        return JsObject.getProp(&self.heap, &self.shapes, ref, @enumFromInt(atom_raw)).bits;
    }

    fn icSetProp(ctx: ?*anyopaque, obj_bits: u64, atom_raw: u32, val_bits: u64) bool {
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const dv: DynVal = .{ .bits = obj_bits };
        const ref = dv.asGcRef() orelse return false;
        return JsObject.setProp(&self.heap, self.arena, &self.shapes, ref, @enumFromInt(atom_raw), .{ .bits = val_bits });
    }

    /// Compiles a JS/TS function source string into an unboxed `i32` SRK `SrkFunc`
    /// and invokes it with `args` over the Managed Heap and inline caches.
    pub fn evalFunction(self: *JsRuntime, src: []const u8, args: []const u64) errors.Result(u64) {
        var f: func_mod.SrkFunc = .{};
        defer f.deinit(self.arena);

        var p = parser_mod.Parser.init(self.arena, &self.atoms, src, &f);
        defer p.deinit();
        const perr = p.compileFunction();
        if (perr != .none) return .{ .err = perr };

        var env: despatch.InterpEnv = .{
            .arena = self.arena,
            .gc_heap = &self.heap,
            .ic_ctx = self,
            .ic_get_prop_fn = icGetProp,
            .ic_set_prop_fn = icSetProp,
        };
        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(self.arena);
        const push_err = fiber.pushFrame(self.arena, &f, args, 0, false);
        if (push_err != .none) return .{ .err = push_err };

        const st = despatch.runFiber(&env, &fiber);
        if (st == .trapped) return .{ .err = fiber.last_error };
        self.drainMicrotasks();
        return .{ .ok = fiber.return_value };
    }

    /// Compiles and executes a full JS/TS script/module on SRK, retaining compiled
    /// functions in `self.funcs` so closures and global functions remain callable.
    pub fn evalScript(self: *JsRuntime, src: []const u8) errors.Result(u64) {
        const base_id: u32 = @intCast(self.funcs.items.len);
        var prog: parser_mod.JsProgram = .{};
        var comp = parser_mod.ProgramCompiler.init(self.arena, &self.atoms, src, &prog, base_id);
        defer comp.deinit();
        const perr = comp.compileProgram();
        if (perr != .none) {
            prog.deinit(self.arena);
            return .{ .err = perr };
        }
        for (prog.funcs.items) |f| {
            if (!self.funcs.append(self.arena, f)) return .{ .err = .out_of_memory };
        }
        prog.funcs.deinit(self.arena);

        const entry_f = self.funcs.items[prog.entry_func];
        var env: despatch.InterpEnv = .{
            .arena = self.arena,
            .gc_heap = &self.heap,
            .ic_ctx = self,
            .ic_get_prop_fn = icGetProp,
            .ic_set_prop_fn = icSetProp,
            .host = .{
                .ctx = self,
                .call_fn = handleHostCall,
            },
            .on_frame_pop_ctx = self,
            .on_frame_pop_fn = onFramePop,
        };
        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(self.arena);
        const prev_fiber = self.active_fiber;
        const prev_env = self.active_env;
        self.active_fiber = &fiber;
        self.active_env = &env;
        defer {
            self.active_fiber = prev_fiber;
            self.active_env = prev_env;
        }

        const this_arg = [_]u64{DynVal.fromGcRef(self.global_obj).bits};
        const push_err = fiber.pushFrame(self.arena, entry_f, &this_arg, 0, false);
        if (push_err != .none) return .{ .err = push_err };

        const st = despatch.runFiber(&env, &fiber);
        if (st == .trapped) return .{ .err = fiber.last_error };
        self.drainMicrotasks();
        return .{ .ok = fiber.return_value };
    }

    const JS_FREEZE_MAGIC = [4]u8{ 'J', 'S', 'F', 'Z' };
    const JS_FREEZE_VERSION: u16 = 1;

    fn encodeJsCallScope(_: ?*anyopaque, ud: usize, w: *frame_mod.SnapWriter) bool {
        const sc: *const JsCallScope = @ptrFromInt(ud);
        if (!w.writeU64(@bitCast(sc.prev_env))) return false;
        if (!w.writeU64(sc.prev_callee.bits)) return false;
        if (!w.writeU32(@intCast(sc.args_copy.len))) return false;
        for (sc.args_copy) |a| if (!w.writeU64(a.bits)) return false;
        if (!w.writeU64(sc.new_instance.bits)) return false;
        if (!w.writeU64(sc.prev_derived_this.bits)) return false;
        if (!w.writeU8(if (sc.is_new) 1 else 0)) return false;
        if (!w.writeU8(if (sc.override_ret != null) 1 else 0)) return false;
        if (sc.override_ret) |ov| if (!w.writeU64(ov.bits)) return false;
        return true;
    }

    fn decodeJsCallScope(ctx: ?*anyopaque, r: *frame_mod.SnapReader) ?usize {
        const arena: *arena_mod.PalArena = @ptrCast(@alignCast(ctx.?));
        const prev_env: GcRef = @bitCast(r.readU64() orelse return null);
        const prev_callee: DynVal = .{ .bits = r.readU64() orelse return null };
        const argc = r.readU32() orelse return null;
        var args_copy: []DynVal = &.{};
        if (argc > 0) {
            args_copy = arena.allocSlice(DynVal, argc) orelse return null;
            for (0..argc) |i| args_copy[i] = .{ .bits = r.readU64() orelse return null };
        }
        const new_inst: DynVal = .{ .bits = r.readU64() orelse return null };
        const prev_der: DynVal = .{ .bits = r.readU64() orelse return null };
        const is_new = (r.readU8() orelse return null) != 0;
        const has_ov = (r.readU8() orelse return null) != 0;
        const ov: ?DynVal = if (has_ov) .{ .bits = r.readU64() orelse return null } else null;
        const sc = arena.create(JsCallScope) orelse return null;
        sc.* = .{
            .prev_env = prev_env,
            .prev_callee = prev_callee,
            .prev_args = &.{},
            .args_copy = args_copy,
            .new_instance = new_inst,
            .prev_derived_this = prev_der,
            .is_new = is_new,
            .override_ret = ov,
        };
        return @intFromPtr(sc);
    }

    /// Freezes the entire `JsRuntime` (GcHeap, AtomTable, ShapeTable, compiled
    /// SRK functions, lexical state, microtasks, try_stack, and an optional
    /// suspended `Fiber`) into a portable binary snapshot with zero raw pointers.
    pub fn freeze(self: *const JsRuntime, fiber: ?*const frame_mod.Fiber, out: *arena_mod.PalVec(u8)) bool {
        var w: frame_mod.SnapWriter = .{ .arena = self.arena, .buf = out };
        if (!out.appendSlice(self.arena, &JS_FREEZE_MAGIC)) return false;
        if (!w.writeU16(JS_FREEZE_VERSION)) return false;

        // 1. GcHeap (high-water relocatable pool + ATB)
        var hw_block: usize = 1;
        var b: usize = self.heap.total_blocks;
        while (b > 1) {
            b -= 1;
            const shift: u3 = @intCast((b & 3) * 2);
            if (((self.heap.atb[b >> 2] >> shift) & 3) != 0) {
                hw_block = b + 1;
                break;
            }
        }
        const hw_bytes = hw_block * gc_heap_mod.BLOCK_SIZE;
        const hw_atb = (hw_block + 3) / 4;
        if (!w.writeU64(self.heap.live_blocks)) return false;
        if (!w.writeU32(self.heap.collections)) return false;
        if (!w.writeBytes(self.heap.pool_base[0..hw_bytes])) return false;
        if (!w.writeBytes(self.heap.atb[0..hw_atb])) return false;

        // 2. AtomTable
        if (!w.writeBytes(self.atoms.bytes.items)) return false;
        if (!w.writeU32(@intCast(self.atoms.entries.items.len))) return false;
        for (self.atoms.entries.items) |e| {
            if (!w.writeU32(e.off)) return false;
            if (!w.writeU32(e.len)) return false;
            if (!w.writeU32(e.hash)) return false;
        }

        // 3. ShapeTable
        if (!w.writeU32(@intCast(self.shapes.shapes.items.len))) return false;
        for (self.shapes.shapes.items) |sn| {
            if (!w.writeU32(sn.parent)) return false;
            if (!w.writeU32(sn.atom.raw())) return false;
            if (!w.writeU16(sn.slot)) return false;
            if (!w.writeU16(sn.prop_count)) return false;
            if (!w.writeU8(@bitCast(sn.flags))) return false;
        }
        if (!w.writeU32(@intCast(self.shapes.transitions.items.len))) return false;
        for (self.shapes.transitions.items) |tr| {
            if (!w.writeU32(tr.from)) return false;
            if (!w.writeU32(tr.atom.raw())) return false;
            if (!w.writeU32(tr.to)) return false;
        }

        // 4. Compiled SRK functions via `srk/wire.zig`
        var mod: wire_mod.SrkModule = .{};
        defer mod.funcs.deinit(self.arena);
        for (self.funcs.items) |f| {
            if (!mod.funcs.append(self.arena, f.*)) return false;
        }
        var wire_bytes: arena_mod.PalVec(u8) = .{};
        defer wire_bytes.deinit(self.arena);
        if (wire_mod.encode(&mod, self.arena, &wire_bytes) != .none) return false;
        if (!w.writeBytes(wire_bytes.items)) return false;

        // 5. Runtime roots & scalar state
        const refs = [_]GcRef{
            self.global_obj,
            self.cur_env,
            self.array_proto,
            self.map_proto,
            self.set_proto,
            self.uint8_proto,
            self.error_proto,
            self.object_proto,
            self.promise_proto,
            self.date_proto,
            self.sym_iterator,
            self.sym_async_iterator,
            self.sym_to_primitive,
            self.sym_to_string_tag,
            self.awaiting_promise,
        };
        for (refs) |r| if (!w.writeU64(@bitCast(r))) return false;
        if (!w.writeU64(self.cur_callee.bits)) return false;
        if (!w.writeU64(self.last_derived_this.bits)) return false;
        if (!w.writeU64(self.last_exception.bits)) return false;
        if (!w.writeU8(if (self.has_exception) 1 else 0)) return false;
        if (!w.writeI32(self.next_sym_id)) return false;
        if (!w.writeU64(self.rng_state)) return false;

        if (!w.writeU32(@intCast(self.sym_registry.items.len))) return false;
        for (self.sym_registry.items) |sr| if (!w.writeU64(@bitCast(sr))) return false;

        if (!w.writeU32(@intCast(self.try_stack.items.len))) return false;
        for (self.try_stack.items) |th| {
            if (!w.writeU32(th.frame_depth)) return false;
            if (!w.writeU32(th.catch_blk_idx)) return false;
            if (!w.writeU64(@bitCast(th.saved_env))) return false;
        }

        if (!w.writeU32(@intCast(self.microtasks.items.len))) return false;
        for (self.microtasks.items) |mt| {
            if (!w.writeU64(mt.cb.bits)) return false;
            if (!w.writeU64(mt.arg.bits)) return false;
        }

        // 6. Active Fiber
        if (!w.writeU8(if (fiber != null) 1 else 0)) return false;
        if (fiber) |fb| {
            if (!frame_mod.freezeFiber(fb, &w, null, encodeJsCallScope)) return false;
        }

        // 7. AsyncState & GenState side-fibers + suspended_async_ids
        if (!w.writeU32(@intCast(self.async_states.items.len))) return false;
        for (self.async_states.items) |as| {
            if (!w.writeU64(@bitCast(as.env_ref))) return false;
            if (!w.writeU64(as.callee_val.bits)) return false;
            if (!w.writeU64(@bitCast(as.result_promise))) return false;
            if (!w.writeU8(if (as.done) 1 else 0)) return false;
            if (!w.writeU32(@intCast(as.init_argc))) return false;
            for (0..as.init_argc) |ai| if (!w.writeU64(as.init_args[ai].bits)) return false;
            if (!as.done) {
                if (!frame_mod.freezeFiber(&as.fiber, &w, null, encodeJsCallScope)) return false;
            }
        }
        if (!w.writeU32(@intCast(self.suspended_async_ids.items.len))) return false;
        for (self.suspended_async_ids.items) |aid| if (!w.writeI32(aid)) return false;

        if (!w.writeU32(@intCast(self.gen_states.items.len))) return false;
        for (self.gen_states.items) |gs| {
            if (!w.writeU64(@bitCast(gs.env_ref))) return false;
            if (!w.writeU64(gs.callee_val.bits)) return false;
            if (!w.writeU8(if (gs.is_async) 1 else 0)) return false;
            if (!w.writeU8(if (gs.started) 1 else 0)) return false;
            if (!w.writeU8(if (gs.done) 1 else 0)) return false;
            if (!w.writeU64(gs.yielded_val.bits)) return false;
            if (!w.writeU8(if (gs.did_yield) 1 else 0)) return false;
            if (!w.writeU32(gs.func_id)) return false;
            if (!gs.done and gs.started) {
                if (!frame_mod.freezeFiber(&gs.fiber, &w, null, encodeJsCallScope)) return false;
            }
        }
        return true;
    }

    /// Restores a frozen `JsRuntime` and its suspended `Fiber` into a brand-new
    /// `PalArena` and `GcHeap`, ready to resume execution from the exact safepoint.
    pub fn thaw(
        arena: *arena_mod.PalArena,
        heap_backing: arena_mod.BackingVtable,
        heap_bytes: usize,
        data: []const u8,
        out_fiber: *frame_mod.Fiber,
    ) ?JsRuntime {
        if (data.len < 6 or !std.mem.eql(u8, data[0..4], &JS_FREEZE_MAGIC)) return null;
        var r: frame_mod.SnapReader = .{ .data = data, .pos = 4 };
        const ver = r.readU16() orelse return null;
        if (ver != JS_FREEZE_VERSION) return null;

        // 1. GcHeap
        const live_blocks = r.readU64() orelse return null;
        const collections = r.readU32() orelse return null;
        const pool_slice = r.readBytes() orelse return null;
        const atb_slice = r.readBytes() orelse return null;
        const need_pool = @max(heap_bytes, pool_slice.len);
        var heap = gc_heap_mod.GcHeap.init(heap_backing, need_pool) orelse return null;
        errdefer heap.deinit(arena);
        if (pool_slice.len > heap.pool_bytes or atb_slice.len > heap.atb.len) return null;
        @memcpy(heap.pool_base[0..pool_slice.len], pool_slice);
        @memcpy(heap.atb[0..atb_slice.len], atb_slice);
        heap.live_blocks = @intCast(live_blocks);
        heap.collections = collections;

        // 2. AtomTable
        var atoms = atom_mod.AtomTable.init(arena);
        errdefer atoms.deinit();
        const abytes = r.readBytes() orelse return null;
        if (!atoms.bytes.appendSlice(arena, abytes)) return null;
        const acnt = r.readU32() orelse return null;
        for (0..acnt) |_| {
            const off = r.readU32() orelse return null;
            const len = r.readU32() orelse return null;
            const hash = r.readU32() orelse return null;
            if (!atoms.entries.append(arena, .{ .off = off, .len = len, .hash = hash })) return null;
        }
        if (!atoms.ensureBuckets()) return null;

        // 3. ShapeTable
        var shapes: shape_mod.ShapeTable = .{ .arena = arena };
        errdefer shapes.deinit();
        const scnt = r.readU32() orelse return null;
        for (0..scnt) |_| {
            const parent = r.readU32() orelse return null;
            const atom_raw = r.readU32() orelse return null;
            const slot = r.readU16() orelse return null;
            const pcnt = r.readU16() orelse return null;
            const fl: shape_mod.PropFlags = @bitCast(r.readU8() orelse return null);
            if (!shapes.shapes.append(arena, .{
                .parent = parent,
                .atom = @enumFromInt(atom_raw),
                .slot = slot,
                .prop_count = pcnt,
                .flags = fl,
            })) return null;
        }
        const tcnt = r.readU32() orelse return null;
        for (0..tcnt) |_| {
            const from = r.readU32() orelse return null;
            const atom_raw = r.readU32() orelse return null;
            const to = r.readU32() orelse return null;
            if (!shapes.transitions.append(arena, .{ .from = from, .atom = @enumFromInt(atom_raw), .to = to })) return null;
        }

        // 4. Compiled SRK functions
        const wire_bytes = r.readBytes() orelse return null;
        var mod: wire_mod.SrkModule = .{};
        if (wire_mod.decode(wire_bytes, arena, &mod) != .none) {
            mod.deinit(arena);
            return null;
        }
        var funcs: arena_mod.PalVec(*func_mod.SrkFunc) = .{};
        for (mod.funcs.items) |fv| {
            const fp = arena.create(func_mod.SrkFunc) orelse {
                funcs.deinit(arena);
                mod.deinit(arena);
                return null;
            };
            fp.* = fv;
            if (!funcs.append(arena, fp)) {
                arena.destroy(fp);
                funcs.deinit(arena);
                mod.deinit(arena);
                return null;
            }
        }
        mod.funcs.items.len = 0;
        mod.deinit(arena);

        // 5. Runtime roots & scalar state
        var rt: JsRuntime = .{
            .arena = arena,
            .heap = heap,
            .atoms = atoms,
            .shapes = shapes,
            .funcs = funcs,
        };
        rt.global_obj = @bitCast(r.readU64() orelse return null);
        rt.cur_env = @bitCast(r.readU64() orelse return null);
        rt.array_proto = @bitCast(r.readU64() orelse return null);
        rt.map_proto = @bitCast(r.readU64() orelse return null);
        rt.set_proto = @bitCast(r.readU64() orelse return null);
        rt.uint8_proto = @bitCast(r.readU64() orelse return null);
        rt.error_proto = @bitCast(r.readU64() orelse return null);
        rt.object_proto = @bitCast(r.readU64() orelse return null);
        rt.promise_proto = @bitCast(r.readU64() orelse return null);
        rt.date_proto = @bitCast(r.readU64() orelse return null);
        rt.sym_iterator = @bitCast(r.readU64() orelse return null);
        rt.sym_async_iterator = @bitCast(r.readU64() orelse return null);
        rt.sym_to_primitive = @bitCast(r.readU64() orelse return null);
        rt.sym_to_string_tag = @bitCast(r.readU64() orelse return null);
        rt.awaiting_promise = @bitCast(r.readU64() orelse return null);
        rt.cur_callee = .{ .bits = r.readU64() orelse return null };
        rt.last_derived_this = .{ .bits = r.readU64() orelse return null };
        rt.last_exception = .{ .bits = r.readU64() orelse return null };
        rt.has_exception = (r.readU8() orelse return null) != 0;
        rt.next_sym_id = r.readI32() orelse return null;
        rt.rng_state = r.readU64() orelse return null;

        const sym_n = r.readU32() orelse return null;
        for (0..sym_n) |_| {
            if (!rt.sym_registry.append(arena, @bitCast(r.readU64() orelse return null))) return null;
        }
        const try_n = r.readU32() orelse return null;
        for (0..try_n) |_| {
            const fd = r.readU32() orelse return null;
            const cb = r.readU32() orelse return null;
            const se: GcRef = @bitCast(r.readU64() orelse return null);
            if (!rt.try_stack.append(arena, .{ .frame_depth = fd, .catch_blk_idx = cb, .saved_env = se })) return null;
        }
        const mt_n = r.readU32() orelse return null;
        for (0..mt_n) |_| {
            const cb: DynVal = .{ .bits = r.readU64() orelse return null };
            const arg: DynVal = .{ .bits = r.readU64() orelse return null };
            if (!rt.microtasks.append(arena, .{ .cb = cb, .arg = arg })) return null;
        }

        // 6. Active Fiber
        const has_fiber = (r.readU8() orelse return null) != 0;
        out_fiber.* = .{};
        const const_funcs = arena.allocSlice(*const func_mod.SrkFunc, rt.funcs.items.len) orelse return null;
        defer arena.freeSlice(const_funcs);
        for (rt.funcs.items, 0..) |f, i| const_funcs[i] = f;
        if (has_fiber) {
            out_fiber.* = frame_mod.thawFiber(arena, &r, const_funcs, arena, decodeJsCallScope) orelse return null;
        }

        // 7. AsyncState & GenState side-fibers + suspended_async_ids
        const as_n = r.readU32() orelse return null;
        for (0..as_n) |_| {
            const as = arena.create(AsyncState) orelse return null;
            as.* = .{};
            as.env_ref = @bitCast(r.readU64() orelse return null);
            as.callee_val = .{ .bits = r.readU64() orelse return null };
            as.result_promise = @bitCast(r.readU64() orelse return null);
            as.done = (r.readU8() orelse return null) != 0;
            as.init_argc = @min(r.readU32() orelse return null, as.init_args.len);
            for (0..as.init_argc) |ai| as.init_args[ai] = .{ .bits = r.readU64() orelse return null };
            if (!as.done) {
                as.fiber = frame_mod.thawFiber(arena, &r, const_funcs, arena, decodeJsCallScope) orelse return null;
            }
            if (!rt.async_states.append(arena, as)) return null;
        }
        const sa_n = r.readU32() orelse return null;
        for (0..sa_n) |_| {
            if (!rt.suspended_async_ids.append(arena, r.readI32() orelse return null)) return null;
        }
        const gs_n = r.readU32() orelse return null;
        for (0..gs_n) |_| {
            const gs = arena.create(GenState) orelse return null;
            gs.* = .{};
            gs.env_ref = @bitCast(r.readU64() orelse return null);
            gs.callee_val = .{ .bits = r.readU64() orelse return null };
            gs.is_async = (r.readU8() orelse return null) != 0;
            gs.started = (r.readU8() orelse return null) != 0;
            gs.done = (r.readU8() orelse return null) != 0;
            gs.yielded_val = .{ .bits = r.readU64() orelse return null };
            gs.did_yield = (r.readU8() orelse return null) != 0;
            gs.func_id = r.readU32() orelse return null;
            if (!gs.done and gs.started) {
                gs.fiber = frame_mod.thawFiber(arena, &r, const_funcs, arena, decodeJsCallScope) orelse return null;
            }
            if (!rt.gen_states.append(arena, gs)) return null;
        }
        return rt;
    }
};

test "JsRuntime executes TypeScript function with Managed Heap objects, hidden classes, for-loop, and ternary" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = JsRuntime.init(&arena, arena_mod.TestBacking.vtable(), 128 * 1024).?;
    defer rt.deinit();

    const ts_src =
        \\interface Point { x: number; y: number; }
        \\export function walk(n: number): number {
        \\  let pt: Point = { x: n, y: n * 2 };
        \\  for (let i: number = 0; i < 3; i = i + 1) {
        \\    pt.x = pt.x + pt.y;
        \\  }
        \\  return pt.x > 50 ? pt.x : 0;
        \\}
    ;

    const r1 = rt.evalFunction(ts_src, &.{10});
    try std.testing.expect(!r1.isErr());
    try std.testing.expectEqual(@as(u64, 70), r1.ok);

    const r2 = rt.evalFunction(ts_src, &.{5});
    try std.testing.expect(!r2.isErr());
    try std.testing.expectEqual(@as(u64, 0), r2.ok);
}

test "JsRuntime executes full dynamic JS/TS scripts with functions, classes, arrays, strings, and JSON" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = JsRuntime.init(&arena, arena_mod.TestBacking.vtable(), 512 * 1024).?;
    defer rt.deinit();

    const script =
        \\class Counter {
        \\  constructor(start) { this.val = start; }
        \\  add(n) { this.val += n; return this.val; }
        \\}
        \\const c = new Counter(10);
        \\const arr = [1, 2, 3, 4];
        \\const doubled = arr.map(x => x * 2);
        \\for (let i = 0; i < doubled.length; i++) {
        \\  c.add(doubled[i]);
        \\}
        \\JSON.stringify({ total: c.val, label: "ok:" + doubled.join("-") });
    ;
    const res = rt.evalScript(script);
    try std.testing.expect(!res.isErr());
    const dv: DynVal = .{ .bits = res.ok };
    const s = JsString.bytes(&rt.heap, dv.asGcRef().?).?;
    try std.testing.expectEqualStrings("{\"total\":30,\"label\":\"ok:2-4-6-8\"}", s);
}

test "JsRuntime supports lexical closures, try/catch/finally, switch, for..of, destructuring, templates, Map/Set, Promise, and Buffer" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = JsRuntime.init(&arena, arena_mod.TestBacking.vtable(), 1024 * 1024).?;
    defer rt.deinit();

    const script =
        \\function makeAdder(base) {
        \\  let acc = base;
        \\  return x => { acc += x; return acc; };
        \\}
        \\const add = makeAdder(10);
        \\const a1 = add(5);
        \\const a2 = add(7);
        \\let caught = '';
        \\let fin = 0;
        \\try {
        \\  throw new Error('boom');
        \\} catch (e) {
        \\  caught = e.message;
        \\} finally {
        \\  fin = 1;
        \\}
        \\const { k, v } = { k: 'x', v: 42 };
        \\const [p0, p1] = [10, 20];
        \\let sum = 0;
        \\for (const n of [1, 2, 3, 4]) { sum += n; }
        \\let sw = '';
        \\switch (v) {
        \\  case 41: sw = 'no'; break;
        \\  case 42: sw = 'yes'; break;
        \\  default: sw = 'def';
        \\}
        \\const m = new Map();
        \\m.set('a', 99);
        \\const buf = Buffer.alloc(14);
        \\buf.writeUInt32LE(0x12345678, 0);
        \\buf.writeInt16BE(-1234, 4);
        \\buf.writeDoubleBE(3.5, 6);
        \\`${a1},${a2},${caught},${fin},${k}:${v},${p0 + p1},${sum},${sw},${m.get('a')},${buf.readUInt32LE(0)},${buf.readInt16BE(4)},${buf.readDoubleBE(6)}`;
    ;
    const res = rt.evalScript(script);
    try std.testing.expect(!res.isErr());
    const dv: DynVal = .{ .bits = res.ok };
    const s = JsString.bytes(&rt.heap, dv.asGcRef().?).?;
    try std.testing.expectEqualStrings("15,22,boom,1,x:42,30,10,yes,99,305419896,-1234,3.5", s);
}

test "JsRuntime supports sync/async generators and for-await-of" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = JsRuntime.init(&arena, arena_mod.TestBacking.vtable(), 1024 * 1024).?;
    defer rt.deinit();

    const script =
        \\function* nums() {
        \\  yield 10;
        \\  yield 20;
        \\  yield 30;
        \\}
        \\let syncSum = 0;
        \\for (const x of nums()) { syncSum += x; }
        \\async function* asyncNums() {
        \\  yield 1;
        \\  yield 2;
        \\  yield 3;
        \\}
        \\let asyncSum = 0;
        \\async function run() {
        \\  for await (const v of asyncNums()) {
        \\    asyncSum += v;
        \\  }
        \\  return syncSum + ':' + asyncSum;
        \\}
        \\let out = '';
        \\run().then(r => { out = r; });
        \\out;
    ;
    const res = rt.evalScript(script);
    try std.testing.expect(!res.isErr());
    const out_v = rt.getGlobal("out");
    const s = JsString.bytes(&rt.heap, out_v.asGcRef().?).?;
    try std.testing.expectEqualStrings("60:6", s);

    // Infinite generator + two-way .next(val) + .return() + async infinite generator with break
    const lazy_script =
        \\function* naturals() {
        \\  let n = 1;
        \\  while (true) {
        \\    yield n;
        \\    n = n + 1;
        \\  }
        \\}
        \\const nat = naturals();
        \\const n1 = nat.next().value;
        \\const n2 = nat.next().value;
        \\const n3 = nat.next().value;
        \\const ret = nat.return(99);
        \\const after = nat.next().done;
        \\function* echo() {
        \\  const x = yield 10;
        \\  return x * 3;
        \\}
        \\const ec = echo();
        \\const e1 = ec.next().value;
        \\const e2 = ec.next(7);
        \\async function* asyncInf() {
        \\  let k = 100;
        \\  while (true) {
        \\    yield k;
        \\    k = k + 1;
        \\  }
        \\}
        \\let asyncPicked = 0;
        \\async function pickTwo() {
        \\  for await (const v of asyncInf()) {
        \\    asyncPicked += v;
        \\    if (v >= 101) break;
        \\  }
        \\  return `${n1},${n2},${n3},${ret.value},${ret.done},${after},${e1},${e2.value},${e2.done},${asyncPicked}`;
        \\}
        \\let lazyOut = '';
        \\pickTwo().then(r => { lazyOut = r; });
        \\lazyOut;
    ;
    const res2 = rt.evalScript(lazy_script);
    try std.testing.expect(!res2.isErr());
    const lo = rt.getGlobal("lazyOut");
    const ls = JsString.bytes(&rt.heap, lo.asGcRef().?).?;
    try std.testing.expectEqualStrings("1,2,3,99,true,true,10,21,true,201", ls);
}

test "JsRuntime freeze() and thaw() resumes suspended nested JS call in a brand-new arena" {
    var snap_copy: [128 * 1024]u8 = undefined;
    var snap_len: usize = 0;

    // 1. Run until a nested JS call suspends on native host op 200, then freeze() & destroy!
    {
        var arena1 = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
        defer arena1.deinit();

        var rt1 = JsRuntime.init(&arena1, arena_mod.TestBacking.vtable(), 64 * 1024).?;
        defer rt1.deinit();

        const SuspendHost = struct {
            fn onNative(_: ?*anyopaque, _: *JsRuntime, nid: u32, _: DynVal, _: []const DynVal, _: *DynVal) despatch.HostCallOutcome {
                if (nid == 200) return .suspend_fiber;
                return .completed;
            }
        };
        rt1.native_fn = SuspendHost.onNative;
        _ = rt1.setGlobal("__pause", rt1.makeNativeFn(200));

        const src =
            \\const state = { total: 10 };
            \\function inner(a) {
            \\  const bonus = __pause();
            \\  state.total = state.total + a + bonus;
            \\  return state.total;
            \\}
            \\function outer(x) { return inner(x * 2) + 1; }
            \\outer(5);
        ;
        const base_id: u32 = @intCast(rt1.funcs.items.len);
        var prog: parser_mod.JsProgram = .{};
        var comp = parser_mod.ProgramCompiler.init(&arena1, &rt1.atoms, src, &prog, base_id);
        defer comp.deinit();
        try std.testing.expectEqual(errors.VmError.none, comp.compileProgram());
        for (prog.funcs.items) |f| try std.testing.expect(rt1.funcs.append(&arena1, f));
        prog.funcs.deinit(&arena1);

        var env1: despatch.InterpEnv = .{
            .arena = &arena1,
            .gc_heap = &rt1.heap,
            .ic_ctx = &rt1,
            .ic_get_prop_fn = JsRuntime.icGetProp,
            .ic_set_prop_fn = JsRuntime.icSetProp,
            .host = .{ .ctx = &rt1, .call_fn = JsRuntime.handleHostCall },
            .on_frame_pop_ctx = &rt1,
            .on_frame_pop_fn = JsRuntime.onFramePop,
        };
        var fiber1: frame_mod.Fiber = .{};
        defer fiber1.deinit(&arena1);
        rt1.active_fiber = &fiber1;
        rt1.active_env = &env1;
        rt1.allow_stackless_push = true;
        const this_arg = [_]u64{DynVal.fromGcRef(rt1.global_obj).bits};
        try std.testing.expectEqual(errors.VmError.none, fiber1.pushFrame(&arena1, rt1.funcs.items[prog.entry_func], &this_arg, 0, false));

        // Must suspend inside `inner` at call depth 3 (entry -> outer -> inner).
        try std.testing.expectEqual(frame_mod.FiberState.suspended, despatch.runFiber(&env1, &fiber1));
        try std.testing.expectEqual(@as(u32, 3), fiber1.call_depth);

        var snap: arena_mod.PalVec(u8) = .{};
        defer snap.deinit(&arena1);
        try std.testing.expect(rt1.freeze(&fiber1, &snap));
        try std.testing.expect(snap.items.len <= snap_copy.len);
        @memcpy(snap_copy[0..snap.items.len], snap.items);
        snap_len = snap.items.len;
    }

    // 2. Thaw into a brand-new PalArena + GcHeap, resume with bonus = 21 -> 10 + 10 + 21 + 1 = 42!
    {
        var arena2 = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
        defer arena2.deinit();

        var fiber2: frame_mod.Fiber = .{};
        defer fiber2.deinit(&arena2);
        var rt2 = JsRuntime.thaw(&arena2, arena_mod.TestBacking.vtable(), 64 * 1024, snap_copy[0..snap_len], &fiber2).?;
        defer rt2.deinit();

        var env2: despatch.InterpEnv = .{
            .arena = &arena2,
            .gc_heap = &rt2.heap,
            .ic_ctx = &rt2,
            .ic_get_prop_fn = JsRuntime.icGetProp,
            .ic_set_prop_fn = JsRuntime.icSetProp,
            .host = .{ .ctx = &rt2, .call_fn = JsRuntime.handleHostCall },
            .on_frame_pop_ctx = &rt2,
            .on_frame_pop_fn = JsRuntime.onFramePop,
        };
        rt2.active_fiber = &fiber2;
        rt2.active_env = &env2;
        rt2.allow_stackless_push = true;
        try std.testing.expectEqual(errors.VmError.none, fiber2.resumeWithHostResult(DynVal.fromInt32(21).bits));
        try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env2, &fiber2));
        const res: DynVal = .{ .bits = fiber2.return_value };
        try std.testing.expectEqual(@as(i32, 42), res.asInt32().?);
    }
}
