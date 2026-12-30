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

pub fn hkdfBytes(rt: *js_runtime.JsRuntime, alg: []const u8, ikm: []const u8, salt: []const u8, info: []const u8, keylen: usize) ?DynVal {
    if (keylen == 0 or keylen > 4096) return null;
    const nb = JsBuffer.alloc(&rt.heap, keylen) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    if (std.mem.eql(u8, alg, "sha512") or std.mem.eql(u8, alg, "SHA-512")) {
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha512;
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(dst, info, prk);
    } else {
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(dst, info, prk);
    }
    return DynVal.fromGcRef(nb);
}

pub fn aesCtrCrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, data: []const u8) ?DynVal {
    if (iv.len != 16) return null;
    const nb = JsBuffer.alloc(&rt.heap, data.len) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    var ctr: [16]u8 = iv[0..16].*;
    var ks: [16]u8 = undefined;
    var off: usize = 0;
    if (key.len == 32) {
        const enc = std.crypto.core.aes.Aes256.initEnc(key[0..32].*);
        while (off < data.len) {
            enc.encrypt(&ks, &ctr);
            const n = @min(16, data.len - off);
            for (0..n) |i| dst[off + i] = data[off + i] ^ ks[i];
            off += n;
            var j: usize = 16;
            while (j > 0) {
                j -= 1;
                ctr[j] +%= 1;
                if (ctr[j] != 0) break;
            }
        }
        return DynVal.fromGcRef(nb);
    } else if (key.len == 16) {
        const enc = std.crypto.core.aes.Aes128.initEnc(key[0..16].*);
        while (off < data.len) {
            enc.encrypt(&ks, &ctr);
            const n = @min(16, data.len - off);
            for (0..n) |i| dst[off + i] = data[off + i] ^ ks[i];
            off += n;
            var j: usize = 16;
            while (j > 0) {
                j -= 1;
                ctr[j] +%= 1;
                if (ctr[j] != 0) break;
            }
        }
        return DynVal.fromGcRef(nb);
    }
    return null;
}

pub fn aesCbcEncrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, pt: []const u8) ?DynVal {
    if (iv.len != 16) return null;
    const pad_len: usize = 16 - (pt.len % 16);
    const total = pt.len + pad_len;
    const nb = JsBuffer.alloc(&rt.heap, total) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    var prev: [16]u8 = iv[0..16].*;
    var blk: [16]u8 = undefined;
    var off: usize = 0;
    if (key.len == 32) {
        const enc = std.crypto.core.aes.Aes256.initEnc(key[0..32].*);
        while (off < total) : (off += 16) {
            for (0..16) |i| {
                const b: u8 = if (off + i < pt.len) pt[off + i] else @intCast(pad_len);
                blk[i] = b ^ prev[i];
            }
            enc.encrypt(dst[off..][0..16], &blk);
            prev = dst[off..][0..16].*;
        }
        return DynVal.fromGcRef(nb);
    } else if (key.len == 16) {
        const enc = std.crypto.core.aes.Aes128.initEnc(key[0..16].*);
        while (off < total) : (off += 16) {
            for (0..16) |i| {
                const b: u8 = if (off + i < pt.len) pt[off + i] else @intCast(pad_len);
                blk[i] = b ^ prev[i];
            }
            enc.encrypt(dst[off..][0..16], &blk);
            prev = dst[off..][0..16].*;
        }
        return DynVal.fromGcRef(nb);
    }
    return null;
}

pub fn aesCbcDecrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, ct: []const u8) ?DynVal {
    if (iv.len != 16 or ct.len == 0 or (ct.len % 16) != 0) return null;
    const tmp = rt.arena.allocSlice(u8, ct.len) orelse return null;
    defer rt.arena.freeSlice(tmp);
    var prev: [16]u8 = iv[0..16].*;
    var out_blk: [16]u8 = undefined;
    var off: usize = 0;
    if (key.len == 32) {
        const dec = std.crypto.core.aes.Aes256.initDec(key[0..32].*);
        while (off < ct.len) : (off += 16) {
            dec.decrypt(&out_blk, ct[off..][0..16]);
            for (0..16) |i| tmp[off + i] = out_blk[i] ^ prev[i];
            prev = ct[off..][0..16].*;
        }
    } else if (key.len == 16) {
        const dec = std.crypto.core.aes.Aes128.initDec(key[0..16].*);
        while (off < ct.len) : (off += 16) {
            dec.decrypt(&out_blk, ct[off..][0..16]);
            for (0..16) |i| tmp[off + i] = out_blk[i] ^ prev[i];
            prev = ct[off..][0..16].*;
        }
    } else {
        return null;
    }
    const pad_len = tmp[ct.len - 1];
    if (pad_len == 0 or pad_len > 16 or pad_len > ct.len) return null;
    for (ct.len - pad_len .. ct.len) |i| {
        if (tmp[i] != pad_len) return null;
    }
    return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, tmp[0 .. ct.len - pad_len]) orelse return null);
}

pub fn chacha20Poly1305Encrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, pt: []const u8, aad: []const u8) ?DynVal {
    if (key.len != 32 or iv.len != 12) return null;
    const nb = JsBuffer.alloc(&rt.heap, pt.len + 16) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    var tag: [16]u8 = undefined;
    std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(dst[0..pt.len], &tag, pt, aad, iv[0..12].*, key[0..32].*);
    @memcpy(dst[pt.len .. pt.len + 16], &tag);
    return DynVal.fromGcRef(nb);
}

pub fn chacha20Poly1305Decrypt(rt: *js_runtime.JsRuntime, key: []const u8, iv: []const u8, ct_and_tag: []const u8, aad: []const u8) ?DynVal {
    if (key.len != 32 or iv.len != 12 or ct_and_tag.len < 16) return null;
    const ct_len = ct_and_tag.len - 16;
    const nb = JsBuffer.alloc(&rt.heap, ct_len) orelse return null;
    const dst = JsBuffer.sliceMut(&rt.heap, nb) orelse return null;
    const tag = ct_and_tag[ct_len..][0..16].*;
    std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(dst, ct_and_tag[0..ct_len], tag, aad, iv[0..12].*, key[0..32].*) catch return null;
    return DynVal.fromGcRef(nb);
}

pub fn ed25519KeypairFromSeed(rt: *js_runtime.JsRuntime, seed: [32]u8) ?DynVal {
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch return null;
    const obj = js_shape.JsObject.alloc(&rt.heap, 4) orelse return null;
    const pub_b = JsBuffer.fromBytes(&rt.heap, &kp.public_key.bytes) orelse return null;
    const priv_b = JsBuffer.fromBytes(&rt.heap, &seed) orelse return null;
    _ = rt.setPropStr(obj, "publicKey", DynVal.fromGcRef(pub_b));
    _ = rt.setPropStr(obj, "privateKey", DynVal.fromGcRef(priv_b));
    return DynVal.fromGcRef(obj);
}

pub fn ed25519Sign(rt: *js_runtime.JsRuntime, seed_bytes: []const u8, msg: []const u8) ?DynVal {
    if (seed_bytes.len != 32) return null;
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed_bytes[0..32].*) catch return null;
    const sig = kp.sign(msg, null) catch return null;
    const sig_bytes = sig.toBytes();
    return DynVal.fromGcRef(JsBuffer.fromBytes(&rt.heap, &sig_bytes) orelse return null);
}

pub fn ed25519Verify(pub_bytes: []const u8, msg: []const u8, sig_bytes: []const u8) bool {
    if (pub_bytes.len != 32 or sig_bytes.len != 64) return false;
    const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_bytes[0..32].*) catch return false;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
    sig.verify(msg, pk) catch return false;
    return true;
}
