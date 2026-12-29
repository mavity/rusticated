//! Freestanding, zero-relocation Node.js `crypto` primitives for Hourglass
//! (`sha256`, `sha384`, `sha512`, `sha1`, `md5`, `hmac`, `pbkdf2`, `aes-128/256-gcm`,
//! `timingSafeEqual`) backed by Zig's `std.crypto`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const value_mod = @import("../../core/value.zig");
const js_shape = @import("shape.zig");
const js_runtime = @import("runtime.zig");

const DynVal = value_mod.DynVal;
const JsBuffer = js_shape.JsBuffer;

fn extractBytes(rt: *js_runtime.JsRuntime, v: DynVal, tmp: *arena_mod.PalVec(u8)) []const u8 {
    if (v.asGcRef()) |r| {
        if (rt.bytesSliceOf(r)) |b| return b;
        if (js_shape.JsString.bytes(&rt.heap, r)) |s| return s;
    }
    tmp.clearRetainingCapacity();
    rt.formatValue(v, tmp);
    return tmp.items;
}

pub fn hashBytes(rt: *js_runtime.JsRuntime, alg: []const u8, data: []const u8) ?DynVal {
    if (std.mem.eql(u8, alg, "sha256") or std.mem.eql(u8, alg, "SHA-256")) {
        var out: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "sha384") or std.mem.eql(u8, alg, "SHA-384")) {
        var out: [48]u8 = undefined;
        std.crypto.hash.sha2.Sha384.hash(data, &out, .{});
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "sha512") or std.mem.eql(u8, alg, "SHA-512")) {
        var out: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(data, &out, .{});
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "sha1") or std.mem.eql(u8, alg, "SHA-1")) {
        var out: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(data, &out, .{});
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "md5") or std.mem.eql(u8, alg, "MD5")) {
        var out: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &out, .{});
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    return null;
}

pub fn hmacBytes(rt: *js_runtime.JsRuntime, alg: []const u8, key: []const u8, data: []const u8) ?DynVal {
    if (std.mem.eql(u8, alg, "sha256") or std.mem.eql(u8, alg, "SHA-256")) {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, data, key);
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "sha512") or std.mem.eql(u8, alg, "SHA-512")) {
        var out: [64]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha512.create(&out, data, key);
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    if (std.mem.eql(u8, alg, "sha1") or std.mem.eql(u8, alg, "SHA-1")) {
        var out: [20]u8 = undefined;
        std.crypto.auth.hmac.HmacSha1.create(&out, data, key);
        return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &out) orelse return null);
    }
    return null;
}

pub fn pbkdf2Bytes(rt: *js_runtime.JsRuntime, pass: []const u8, salt: []const u8, iters: u32, keylen: usize, alg: []const u8) ?DynVal {
    if (keylen == 0 or keylen > 4096 or iters == 0) return null;
    const nb = JsBuffer.alloc(&rt.heap, keylen) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    if (std.mem.eql(u8, alg, "sha512")) {
        std.crypto.pwhash.pbkdf2(dst, pass, salt, iters, std.crypto.auth.hmac.sha2.HmacSha512) catch return null;
    } else if (std.mem.eql(u8, alg, "sha1")) {
        std.crypto.pwhash.pbkdf2(dst, pass, salt, iters, std.crypto.auth.hmac.HmacSha1) catch return null;
    } else {
        std.crypto.pwhash.pbkdf2(dst, pass, salt, iters, std.crypto.auth.hmac.sha2.HmacSha256) catch return null;
    }
    return DynVal.fromGcRef(nb);
}

pub fn aesGcmEncrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, pt: []const u8, aad: []const u8) ?DynVal {
    if (iv.len != 12) return null;
    const nb = JsBuffer.alloc(&rt.heap, pt.len + 16) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    var tag: [16]u8 = undefined;
    if (key.len == 32) {
        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(dst[0..pt.len], &tag, pt, aad, iv[0..12].*, key[0..32].*);
    } else if (key.len == 16) {
        std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(dst[0..pt.len], &tag, pt, aad, iv[0..12].*, key[0..16].*);
    } else {
        return null;
    }
    @memcpy(dst[pt.len .. pt.len + 16], &tag);
    return DynVal.fromGcRef(nb);
}

pub fn aesGcmDecrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, ct_and_tag: []const u8, aad: []const u8) ?DynVal {
    if (iv.len != 12 or ct_and_tag.len < 16) return null;
    const ct_len = ct_and_tag.len - 16;
    const nb = JsBuffer.alloc(&rt.heap, ct_len) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    const tag = ct_and_tag[ct_len..][0..16].*;
    if (key.len == 32) {
        std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(dst, ct_and_tag[0..ct_len], tag, aad, iv[0..12].*, key[0..32].*) catch return null;
    } else if (key.len == 16) {
        std.crypto.aead.aes_gcm.Aes128Gcm.decrypt(dst, ct_and_tag[0..ct_len], tag, aad, iv[0..12].*, key[0..16].*) catch return null;
    } else {
        return null;
    }
    return DynVal.fromGcRef(nb);
}

pub fn timingSafeEqual(rt: *js_runtime.JsRuntime, a_val: DynVal, b_val: DynVal) bool {
    var ta: arena_mod.PalVec(u8) = .{};
    defer ta.deinit(rt.arena);
    var tb: arena_mod.PalVec(u8) = .{};
    defer tb.deinit(rt.arena);
    const a = extractBytes(rt, a_val, &ta);
    const b = extractBytes(rt, b_val, &tb);
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= (x ^ y);
    return diff == 0;
}

pub fn bytesOf(rt: *js_runtime.JsRuntime, v: DynVal, tmp: *arena_mod.PalVec(u8)) []const u8 {
    return extractBytes(rt, v, tmp);
}
