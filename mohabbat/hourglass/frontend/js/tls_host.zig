//! Freestanding, zero-relocation, stackless TLS 1.3 client & server (RFC 8446)
//! supporting X25519 ECDHE, `TLS_AES_128_GCM_SHA256` (`0x1301`),
//! `TLS_AES_256_GCM_SHA384` (`0x1302`), `TLS_CHACHA20_POLY1305_SHA256` (`0x1303`),
//! SNI, ALPN (`http/1.1`), Ed25519 server `CertificateVerify`, and host certificate
//! chain verification via `PalAbiTable.net_cert_verify`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const HmacSha384 = std.crypto.auth.hmac.sha2.HmacSha384;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const HkdfSha384 = std.crypto.kdf.hkdf.Hkdf(HmacSha384);
const X25519 = std.crypto.dh.X25519;
const Ed25519 = std.crypto.sign.Ed25519;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const CipherSuite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    aes_256_gcm_sha384 = 0x1302,
    chacha20_poly1305_sha256 = 0x1303,

    pub fn hashLen(self: CipherSuite) usize {
        return if (self == .aes_256_gcm_sha384) 48 else 32;
    }

    pub fn keyLen(self: CipherSuite) usize {
        return if (self == .aes_128_gcm_sha256) 16 else 32;
    }
};

pub const HandshakeState = enum(u8) {
    init = 0,
    wait_server_hello = 1,
    wait_server_finished = 2,
    need_cert_verify = 3,
    established = 4,
    closed = 5,
    failed = 6,
    wait_client_hello = 7,
    wait_client_finished = 8,
};

pub const TrafficKeys = struct {
    suite: CipherSuite = .aes_128_gcm_sha256,
    key: [32]u8 = @splat(0),
    iv: [12]u8 = @splat(0),
    seq: u64 = 0,
    active: bool = false,

    pub fn fromSecret(suite: CipherSuite, secret: []const u8) TrafficKeys {
        var tk: TrafficKeys = .{ .suite = suite, .active = true };
        const klen = suite.keyLen();
        hkdfExpandLabel(suite, secret, "key", "", tk.key[0..klen]);
        hkdfExpandLabel(suite, secret, "iv", "", &tk.iv);
        return tk;
    }

    fn makeNonce(self: *const TrafficKeys) [12]u8 {
        var n = self.iv;
        var seq_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq_be, self.seq, .big);
        for (0..8) |i| n[4 + i] ^= seq_be[i];
        return n;
    }
};

pub fn hkdfExpandLabel(suite: CipherSuite, secret: []const u8, label: []const u8, context: []const u8, out: []u8) void {
    var info: [160]u8 = undefined;
    var p: usize = 0;
    std.mem.writeInt(u16, info[p..][0..2], @intCast(out.len), .big);
    p += 2;
    const full_len = 6 + label.len;
    info[p] = @intCast(full_len);
    p += 1;
    @memcpy(info[p .. p + 6], "tls13 ");
    p += 6;
    @memcpy(info[p .. p + label.len], label);
    p += label.len;
    info[p] = @intCast(context.len);
    p += 1;
    if (context.len > 0) {
        @memcpy(info[p .. p + context.len], context);
        p += context.len;
    }
    if (suite == .aes_256_gcm_sha384) {
        HkdfSha384.expand(out, info[0..p], secret[0..48].*);
    } else {
        HkdfSha256.expand(out, info[0..p], secret[0..32].*);
    }
}

fn hkdfExtract(suite: CipherSuite, salt: []const u8, ikm: []const u8, out: *[48]u8) void {
    if (suite == .aes_256_gcm_sha384) {
        const r = HkdfSha384.extract(salt, ikm);
        @memcpy(out[0..48], &r);
    } else {
        const r = HkdfSha256.extract(salt, ikm);
        @memcpy(out[0..32], &r);
    }
}

fn deriveSecret(suite: CipherSuite, secret: []const u8, label: []const u8, th: []const u8, out: *[48]u8) void {
    const hlen = suite.hashLen();
    hkdfExpandLabel(suite, secret[0..hlen], label, th[0..hlen], out[0..hlen]);
}

fn emptyHash(suite: CipherSuite, out: *[48]u8) void {
    if (suite == .aes_256_gcm_sha384) {
        var h: [48]u8 = undefined;
        Sha384.hash("", &h, .{});
        @memcpy(out[0..48], &h);
    } else {
        var h: [32]u8 = undefined;
        Sha256.hash("", &h, .{});
        @memcpy(out[0..32], &h);
    }
}

fn hmacCreate(suite: CipherSuite, out: *[48]u8, msg: []const u8, key: []const u8) void {
    if (suite == .aes_256_gcm_sha384) {
        var m: [48]u8 = undefined;
        HmacSha384.create(&m, msg, key[0..48]);
        @memcpy(out[0..48], &m);
    } else {
        var m: [32]u8 = undefined;
        HmacSha256.create(&m, msg, key[0..32]);
        @memcpy(out[0..32], &m);
    }
}

fn timingSafeEqSlice(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= (x ^ y);
    return diff == 0;
}

pub const TlsClientConn = struct {
    state: HandshakeState = .init,
    suite: CipherSuite = .aes_128_gcm_sha256,
    is_server: bool = false,
    sock_h: u64 = 0,
    reject_unauthorized: bool = true,
    sni: arena_mod.PalVec(u8) = .{},

    // Ephemeral X25519 keypair + dual transcript hash (SHA-256 & SHA-384)
    local_sk: [32]u8 = @splat(0),
    local_pk: [32]u8 = @splat(0),
    server_rand: [32]u8 = @splat(0),
    server_cert_der: arena_mod.PalVec(u8) = .{},
    server_ed25519_seed: [32]u8 = @splat(0),
    transcript256: Sha256 = Sha256.init(.{}),
    transcript384: Sha384 = Sha384.init(.{}),

    // Key schedule secrets (up to 48 bytes for SHA-384)
    handshake_secret: [48]u8 = @splat(0),
    client_hs_secret: [48]u8 = @splat(0),
    server_hs_secret: [48]u8 = @splat(0),
    client_hs_keys: TrafficKeys = .{},
    server_hs_keys: TrafficKeys = .{},
    client_app_keys: TrafficKeys = .{},
    server_app_keys: TrafficKeys = .{},

    // Buffers
    rx_raw: arena_mod.PalVec(u8) = .{},
    rx_hs: arena_mod.PalVec(u8) = .{},
    rx_plain: arena_mod.PalVec(u8) = .{},
    tx_out: arena_mod.PalVec(u8) = .{},
    cert_chain_encoded: arena_mod.PalVec(u8) = .{},
    got_server_finished: bool = false,

    pub fn deinit(self: *TlsClientConn, arena: *arena_mod.PalArena) void {
        self.sni.deinit(arena);
        self.server_cert_der.deinit(arena);
        self.rx_raw.deinit(arena);
        self.rx_hs.deinit(arena);
        self.rx_plain.deinit(arena);
        self.tx_out.deinit(arena);
        self.cert_chain_encoded.deinit(arena);
    }

    fn updateTranscript(self: *TlsClientConn, data: []const u8) void {
        self.transcript256.update(data);
        self.transcript384.update(data);
    }

    fn snapshotTranscript(self: *const TlsClientConn, out: *[48]u8) void {
        if (self.suite == .aes_256_gcm_sha384) {
            var tc = self.transcript384;
            var h: [48]u8 = undefined;
            tc.final(&h);
            @memcpy(out[0..48], &h);
        } else {
            var tc = self.transcript256;
            var h: [32]u8 = undefined;
            tc.final(&h);
            @memcpy(out[0..32], &h);
        }
    }

    /// Initializes server-side TLS 1.3 handshake state waiting for ClientHello.
    pub fn startServer(self: *TlsClientConn, arena: *arena_mod.PalArena, cert_der: []const u8, ed25519_seed: [32]u8, rand64: [64]u8) bool {
        self.is_server = true;
        self.local_sk = rand64[0..32].*;
        self.local_pk = X25519.recoverPublicKey(self.local_sk);
        self.server_rand = rand64[32..64].*;
        self.server_ed25519_seed = ed25519_seed;
        self.server_cert_der.clearRetainingCapacity();
        if (cert_der.len > 0) {
            if (!self.server_cert_der.appendSlice(arena, cert_der)) return false;
        }
        self.transcript256 = Sha256.init(.{});
        self.transcript384 = Sha384.init(.{});
        self.state = .wait_client_hello;
        return true;
    }

    /// Generates ephemeral X25519 keypair and appends TLS 1.3 ClientHello record to `tx_out`.
    pub fn startHandshake(self: *TlsClientConn, arena: *arena_mod.PalArena, sni: []const u8, rand64: [64]u8) bool {
        self.is_server = false;
        self.sni.clearRetainingCapacity();
        if (!self.sni.appendSlice(arena, sni)) return false;
        self.local_sk = rand64[0..32].*;
        self.local_pk = X25519.recoverPublicKey(self.local_sk);
        const client_random = rand64[32..64];

        var body: arena_mod.PalVec(u8) = .{};
        defer body.deinit(arena);

        // legacy_version = 0x0303 (TLS 1.2)
        if (!body.appendSlice(arena, &.{ 0x03, 0x03 })) return false;
        // random (32 bytes)
        if (!body.appendSlice(arena, client_random)) return false;
        // legacy_session_id (0 bytes)
        if (!body.append(arena, 0)) return false;
        // cipher_suites: TLS_AES_128_GCM_SHA256 (0x1301), TLS_AES_256_GCM_SHA384 (0x1302), TLS_CHACHA20_POLY1305_SHA256 (0x1303)
        if (!body.appendSlice(arena, &.{ 0x00, 0x06, 0x13, 0x01, 0x13, 0x02, 0x13, 0x03 })) return false;
        // legacy_compression_methods: [0]
        if (!body.appendSlice(arena, &.{ 0x01, 0x00 })) return false;

        // Extensions
        var exts: arena_mod.PalVec(u8) = .{};
        defer exts.deinit(arena);

        // 1. SNI (0x0000)
        if (sni.len > 0) {
            const sni_entry_len: u16 = @intCast(3 + sni.len);
            const sni_ext_len: u16 = sni_entry_len + 2;
            var hdr: [9]u8 = undefined;
            std.mem.writeInt(u16, hdr[0..2], 0x0000, .big);
            std.mem.writeInt(u16, hdr[2..4], sni_ext_len, .big);
            std.mem.writeInt(u16, hdr[4..6], sni_entry_len, .big);
            hdr[6] = 0x00; // host_name
            std.mem.writeInt(u16, hdr[7..9], @intCast(sni.len), .big);
            if (!exts.appendSlice(arena, &hdr)) return false;
            if (!exts.appendSlice(arena, sni)) return false;
        }

        // 2. supported_versions (0x002b): TLS 1.3 (0x0304)
        if (!exts.appendSlice(arena, &.{ 0x00, 0x2b, 0x00, 0x03, 0x02, 0x03, 0x04 })) return false;

        // 3. supported_groups (0x000a): x25519 (0x001d)
        if (!exts.appendSlice(arena, &.{ 0x00, 0x0a, 0x00, 0x04, 0x00, 0x02, 0x00, 0x1d })) return false;

        // 4. signature_algorithms (0x000d): ecdsa_secp256r1_sha256, rsa_pss_rsae_sha256, ed25519, rsa_pkcs1_sha256
        if (!exts.appendSlice(arena, &.{ 0x00, 0x0d, 0x00, 0x0a, 0x00, 0x08, 0x04, 0x03, 0x08, 0x04, 0x08, 0x07, 0x04, 0x01 })) return false;

        // 5. key_share (0x0033): x25519 (0x001d) + 32B public key
        if (!exts.appendSlice(arena, &.{ 0x00, 0x33, 0x00, 0x26, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20 })) return false;
        if (!exts.appendSlice(arena, &self.local_pk)) return false;

        // 6. ALPN (0x0010): "http/1.1"
        if (!exts.appendSlice(arena, &.{ 0x00, 0x10, 0x00, 0x0b, 0x00, 0x09, 0x08, 'h', 't', 't', 'p', '/', '1', '.', '1' })) return false;

        var elen_be: [2]u8 = undefined;
        std.mem.writeInt(u16, &elen_be, @intCast(exts.items.len), .big);
        if (!body.appendSlice(arena, &elen_be)) return false;
        if (!body.appendSlice(arena, exts.items)) return false;

        // Handshake message header: type=1 (ClientHello), 24-bit length
        var hs_msg: arena_mod.PalVec(u8) = .{};
        defer hs_msg.deinit(arena);
        const blen: u32 = @intCast(body.items.len);
        if (!hs_msg.appendSlice(arena, &.{ 0x01, @truncate(blen >> 16), @truncate(blen >> 8), @truncate(blen) })) return false;
        if (!hs_msg.appendSlice(arena, body.items)) return false;

        self.transcript256 = Sha256.init(.{});
        self.transcript384 = Sha384.init(.{});
        self.updateTranscript(hs_msg.items);

        // TLS record header: Handshake (0x16), legacy 0x0301, 16-bit length
        const rhdr: [5]u8 = .{ 0x16, 0x03, 0x01, @truncate(hs_msg.items.len >> 8), @truncate(hs_msg.items.len) };
        if (!self.tx_out.appendSlice(arena, &rhdr)) return false;
        if (!self.tx_out.appendSlice(arena, hs_msg.items)) return false;

        self.state = .wait_server_hello;
        return true;
    }

    /// Encrypts a TLS 1.3 inner record (`content_type` + `payload`) and appends to `out`.
    pub fn encryptRecord(arena: *arena_mod.PalArena, keys: *TrafficKeys, content_type: u8, payload: []const u8, out: *arena_mod.PalVec(u8)) bool {
        var off: usize = 0;
        while (off < payload.len or (payload.len == 0 and off == 0)) {
            const chunk_len = @min(payload.len - off, 16000);
            const inner_len = chunk_len + 1;
            const ct_len = inner_len + 16;
            const aad: [5]u8 = .{ 0x17, 0x03, 0x03, @truncate(ct_len >> 8), @truncate(ct_len) };

            var plain: arena_mod.PalVec(u8) = .{};
            defer plain.deinit(arena);
            if (chunk_len > 0) {
                if (!plain.appendSlice(arena, payload[off .. off + chunk_len])) return false;
            }
            if (!plain.append(arena, content_type)) return false;

            const ct_buf = arena.allocSlice(u8, inner_len) orelse return false;
            defer arena.freeSlice(ct_buf);
            var tag: [16]u8 = undefined;
            const nonce = keys.makeNonce();
            keys.seq += 1;

            switch (keys.suite) {
                .aes_128_gcm_sha256 => {
                    Aes128Gcm.encrypt(ct_buf, &tag, plain.items, &aad, nonce, keys.key[0..16].*);
                },
                .aes_256_gcm_sha384 => {
                    Aes256Gcm.encrypt(ct_buf, &tag, plain.items, &aad, nonce, keys.key);
                },
                .chacha20_poly1305_sha256 => {
                    ChaCha20Poly1305.encrypt(ct_buf, &tag, plain.items, &aad, nonce, keys.key);
                },
            }

            if (!out.appendSlice(arena, &aad)) return false;
            if (!out.appendSlice(arena, ct_buf)) return false;
            if (!out.appendSlice(arena, &tag)) return false;

            off += chunk_len;
            if (payload.len == 0) break;
        }
        return true;
    }

    pub fn encryptAppData(self: *TlsClientConn, arena: *arena_mod.PalArena, data: []const u8, out: *arena_mod.PalVec(u8)) bool {
        const keys = if (self.is_server) &self.server_app_keys else &self.client_app_keys;
        if (!keys.active) return false;
        return encryptRecord(arena, keys, 0x17, data, out);
    }

    /// Feeds raw ciphertext bytes received from TCP into the TLS 1.3 state machine.
    pub fn feedCiphertext(self: *TlsClientConn, arena: *arena_mod.PalArena, data: []const u8) bool {
        if (data.len > 0) {
            if (!self.rx_raw.appendSlice(arena, data)) return false;
        }
        var consumed: usize = 0;
        while (consumed + 5 <= self.rx_raw.items.len) {
            const rec_type = self.rx_raw.items[consumed];
            const rec_len: usize = std.mem.readInt(u16, self.rx_raw.items[consumed + 3 ..][0..2], .big);
            if (consumed + 5 + rec_len > self.rx_raw.items.len) break;
            const aad = self.rx_raw.items[consumed .. consumed + 5];
            const body = self.rx_raw.items[consumed + 5 .. consumed + 5 + rec_len];
            consumed += 5 + rec_len;

            if (rec_type == 0x14) continue; // ChangeCipherSpec
            if (rec_type == 0x15) {
                self.state = .failed;
                return false;
            }
            if (rec_type == 0x16 and self.state == .wait_server_hello) {
                if (!self.processServerHello(body)) {
                    self.state = .failed;
                    return false;
                }
                continue;
            }
            if (rec_type == 0x16 and self.state == .wait_client_hello) {
                if (!self.processClientHello(arena, body)) {
                    self.state = .failed;
                    return false;
                }
                continue;
            }
            if (rec_type == 0x17) {
                if (body.len < 17) {
                    self.state = .failed;
                    return false;
                }
                const keys: *TrafficKeys = if (self.is_server)
                    (if (self.client_app_keys.active and self.state == .established) &self.client_app_keys else if (self.client_hs_keys.active) &self.client_hs_keys else {
                        self.state = .failed;
                        return false;
                    })
                else
                    (if (self.server_app_keys.active) &self.server_app_keys else if (self.server_hs_keys.active) &self.server_hs_keys else {
                        self.state = .failed;
                        return false;
                    });
                const ct = body[0 .. body.len - 16];
                const tag = body[body.len - 16 ..][0..16].*;
                const plain = arena.allocSlice(u8, ct.len) orelse return false;
                defer arena.freeSlice(plain);
                const nonce = keys.makeNonce();
                keys.seq += 1;
                const dec_ok = switch (keys.suite) {
                    .aes_128_gcm_sha256 => blk_a: {
                        Aes128Gcm.decrypt(plain, ct, tag, aad, nonce, keys.key[0..16].*) catch break :blk_a false;
                        break :blk_a true;
                    },
                    .aes_256_gcm_sha384 => blk_b: {
                        Aes256Gcm.decrypt(plain, ct, tag, aad, nonce, keys.key) catch break :blk_b false;
                        break :blk_b true;
                    },
                    .chacha20_poly1305_sha256 => blk_c: {
                        ChaCha20Poly1305.decrypt(plain, ct, tag, aad, nonce, keys.key) catch break :blk_c false;
                        break :blk_c true;
                    },
                };
                if (!dec_ok) {
                    self.state = .failed;
                    return false;
                }
                var end = plain.len;
                while (end > 0 and plain[end - 1] == 0) end -= 1;
                if (end == 0) continue;
                const inner_type = plain[end - 1];
                const inner_data = plain[0 .. end - 1];

                if (inner_type == 0x16) {
                    if (!self.rx_hs.appendSlice(arena, inner_data)) return false;
                    const ok = if (self.is_server) self.processServerSideClientFinished() else self.processHandshakeMessages(arena);
                    if (!ok) {
                        self.state = .failed;
                        return false;
                    }
                } else if (inner_type == 0x17) {
                    if (!self.rx_plain.appendSlice(arena, inner_data)) return false;
                } else if (inner_type == 0x15) {
                    if (inner_data.len >= 2 and inner_data[1] == 0) {
                        self.state = .closed;
                    } else {
                        self.state = .failed;
                        return false;
                    }
                }
            }
        }
        if (consumed > 0) {
            const rem = self.rx_raw.items.len - consumed;
            if (rem > 0) std.mem.copyForwards(u8, self.rx_raw.items[0..rem], self.rx_raw.items[consumed..]);
            self.rx_raw.items.len = rem;
        }
        return true;
    }

    fn processClientHello(self: *TlsClientConn, arena: *arena_mod.PalArena, msg: []const u8) bool {
        if (msg.len < 4 + 38 or msg[0] != 0x01) return false;
        const mlen: usize = (@as(usize, msg[1]) << 16) | (@as(usize, msg[2]) << 8) | msg[3];
        if (4 + mlen > msg.len) return false;
        const full_msg = msg[0 .. 4 + mlen];
        const body = msg[4 .. 4 + mlen];

        var p: usize = 2 + 32; // legacy_version + random
        if (p >= body.len) return false;
        const sid_len = body[p];
        p += 1;
        if (p + sid_len > body.len) return false;
        const sid = body[p .. p + sid_len];
        p += sid_len;
        if (p + 2 > body.len) return false;
        const cs_len = std.mem.readInt(u16, body[p..][0..2], .big);
        p += 2;
        if (p + cs_len > body.len) return false;
        var chosen: ?CipherSuite = null;
        var ci: usize = 0;
        while (ci + 2 <= cs_len) : (ci += 2) {
            const cs = std.mem.readInt(u16, body[p + ci ..][0..2], .big);
            if (chosen == null) {
                if (cs == 0x1301) chosen = .aes_128_gcm_sha256 else if (cs == 0x1302) chosen = .aes_256_gcm_sha384 else if (cs == 0x1303) chosen = .chacha20_poly1305_sha256;
            }
        }
        self.suite = chosen orelse return false;
        p += cs_len;
        if (p >= body.len) return false;
        const comp_len = body[p];
        p += 1 + comp_len;
        if (p + 2 > body.len) return false;
        const ext_total = std.mem.readInt(u16, body[p..][0..2], .big);
        p += 2;
        const ext_end = @min(p + ext_total, body.len);

        var client_pk: ?[32]u8 = null;
        while (p + 4 <= ext_end) {
            const etype = std.mem.readInt(u16, body[p..][0..2], .big);
            const elen = std.mem.readInt(u16, body[p + 2 ..][0..2], .big);
            p += 4;
            if (p + elen > ext_end) break;
            if (etype == 0x0033 and elen >= 2) {
                const list_len = std.mem.readInt(u16, body[p..][0..2], .big);
                var kp: usize = p + 2;
                const kend = @min(kp + list_len, p + elen);
                while (kp + 4 <= kend) {
                    const grp = std.mem.readInt(u16, body[kp..][0..2], .big);
                    const kl = std.mem.readInt(u16, body[kp + 2 ..][0..2], .big);
                    kp += 4;
                    if (kp + kl > kend) break;
                    if (grp == 0x001d and kl == 32) client_pk = body[kp..][0..32].*;
                    kp += kl;
                }
            }
            p += elen;
        }
        const cpk = client_pk orelse return false;
        const shared = X25519.scalarmult(self.local_sk, cpk) catch return false;

        self.updateTranscript(full_msg);

        // Build ServerHello
        var sh_body: arena_mod.PalVec(u8) = .{};
        defer sh_body.deinit(arena);
        if (!sh_body.appendSlice(arena, &.{ 0x03, 0x03 })) return false;
        if (!sh_body.appendSlice(arena, &self.server_rand)) return false;
        if (!sh_body.append(arena, @intCast(sid.len))) return false;
        if (sid.len > 0) {
            if (!sh_body.appendSlice(arena, sid)) return false;
        }
        var cs_be: [2]u8 = undefined;
        std.mem.writeInt(u16, &cs_be, @intFromEnum(self.suite), .big);
        if (!sh_body.appendSlice(arena, &cs_be)) return false;
        if (!sh_body.append(arena, 0x00)) return false; // compression

        // Extensions: supported_versions (0x002b -> 0x0304) + key_share (0x0033 -> x25519 + 32B pk)
        var sh_exts: [6 + 40]u8 = undefined;
        const sh_ext_v = [_]u8{ 0x00, 0x2b, 0x00, 0x02, 0x03, 0x04 };
        const sh_ext_k = [_]u8{ 0x00, 0x33, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20 };
        @memcpy(sh_exts[0..6], &sh_ext_v);
        @memcpy(sh_exts[6..14], &sh_ext_k);
        @memcpy(sh_exts[14..46], &self.local_pk);
        var sh_elen: [2]u8 = undefined;
        std.mem.writeInt(u16, &sh_elen, @intCast(sh_exts.len), .big);
        if (!sh_body.appendSlice(arena, &sh_elen)) return false;
        if (!sh_body.appendSlice(arena, &sh_exts)) return false;

        var sh_msg: arena_mod.PalVec(u8) = .{};
        defer sh_msg.deinit(arena);
        const sbl: u32 = @intCast(sh_body.items.len);
        if (!sh_msg.appendSlice(arena, &.{ 0x02, @truncate(sbl >> 16), @truncate(sbl >> 8), @truncate(sbl) })) return false;
        if (!sh_msg.appendSlice(arena, sh_body.items)) return false;

        self.updateTranscript(sh_msg.items);
        const sh_rhdr: [5]u8 = .{ 0x16, 0x03, 0x03, @truncate(sh_msg.items.len >> 8), @truncate(sh_msg.items.len) };
        if (!self.tx_out.appendSlice(arena, &sh_rhdr)) return false;
        if (!self.tx_out.appendSlice(arena, sh_msg.items)) return false;

        // Derive handshake traffic keys
        const hlen = self.suite.hashLen();
        var th_sh: [48]u8 = @splat(0);
        self.snapshotTranscript(&th_sh);
        var zeros: [48]u8 = @splat(0);
        var eh: [48]u8 = @splat(0);
        emptyHash(self.suite, &eh);
        var early_secret: [48]u8 = @splat(0);
        hkdfExtract(self.suite, zeros[0..hlen], zeros[0..hlen], &early_secret);
        var derived_early: [48]u8 = @splat(0);
        deriveSecret(self.suite, early_secret[0..hlen], "derived", eh[0..hlen], &derived_early);
        hkdfExtract(self.suite, derived_early[0..hlen], &shared, &self.handshake_secret);
        deriveSecret(self.suite, self.handshake_secret[0..hlen], "c hs traffic", th_sh[0..hlen], &self.client_hs_secret);
        deriveSecret(self.suite, self.handshake_secret[0..hlen], "s hs traffic", th_sh[0..hlen], &self.server_hs_secret);
        self.client_hs_keys = TrafficKeys.fromSecret(self.suite, self.client_hs_secret[0..hlen]);
        self.server_hs_keys = TrafficKeys.fromSecret(self.suite, self.server_hs_secret[0..hlen]);

        // Encrypted flight: EncryptedExtensions + Certificate + CertificateVerify + Finished
        var flight: arena_mod.PalVec(u8) = .{};
        defer flight.deinit(arena);

        // 1. EncryptedExtensions (empty extensions list)
        const ee_msg = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
        self.updateTranscript(&ee_msg);
        if (!flight.appendSlice(arena, &ee_msg)) return false;

        // 2. Certificate
        if (self.server_cert_der.items.len > 0) {
            const clen: u32 = @intCast(self.server_cert_der.items.len);
            const entry_len: u32 = 3 + clen + 2;
            const body_len: u32 = 1 + 3 + entry_len;
            var cert_msg: arena_mod.PalVec(u8) = .{};
            defer cert_msg.deinit(arena);
            if (!cert_msg.appendSlice(arena, &.{
                0x0B,
                @truncate(body_len >> 16), @truncate(body_len >> 8), @truncate(body_len),
                0x00, // context len
                @truncate(entry_len >> 16), @truncate(entry_len >> 8), @truncate(entry_len),
                @truncate(clen >> 16), @truncate(clen >> 8), @truncate(clen),
            })) return false;
            if (!cert_msg.appendSlice(arena, self.server_cert_der.items)) return false;
            if (!cert_msg.appendSlice(arena, &.{ 0x00, 0x00 })) return false; // cert extensions
            self.updateTranscript(cert_msg.items);
            if (!flight.appendSlice(arena, cert_msg.items)) return false;

            // 3. CertificateVerify (Ed25519 = 0x0807)
            var th_cv: [48]u8 = @splat(0);
            self.snapshotTranscript(&th_cv);
            var cv_input: [64 + 33 + 1 + 48]u8 = undefined;
            @memset(cv_input[0..64], 0x20);
            @memcpy(cv_input[64..97], "TLS 1.3, server CertificateVerify");
            cv_input[97] = 0x00;
            @memcpy(cv_input[98 .. 98 + hlen], th_cv[0..hlen]);
            const kp = Ed25519.KeyPair.generateDeterministic(self.server_ed25519_seed) catch return false;
            const sig = kp.sign(cv_input[0 .. 98 + hlen], null) catch return false;
            const sig_bytes = sig.toBytes();
            var cv_msg: [4 + 4 + 64]u8 = undefined;
            cv_msg[0] = 0x0F;
            cv_msg[1] = 0;
            cv_msg[2] = 0;
            cv_msg[3] = 68;
            cv_msg[4] = 0x08;
            cv_msg[5] = 0x07; // ed25519
            cv_msg[6] = 0x00;
            cv_msg[7] = 64;
            @memcpy(cv_msg[8..72], &sig_bytes);
            self.updateTranscript(&cv_msg);
            if (!flight.appendSlice(arena, &cv_msg)) return false;
        }

        // 4. Server Finished
        var th_fin: [48]u8 = @splat(0);
        self.snapshotTranscript(&th_fin);
        var sfin_key: [48]u8 = @splat(0);
        hkdfExpandLabel(self.suite, self.server_hs_secret[0..hlen], "finished", "", sfin_key[0..hlen]);
        var sfin_mac: [48]u8 = @splat(0);
        hmacCreate(self.suite, &sfin_mac, th_fin[0..hlen], sfin_key[0..hlen]);
        var sfin_msg: [4 + 48]u8 = undefined;
        sfin_msg[0] = 0x14;
        sfin_msg[1] = 0;
        sfin_msg[2] = 0;
        sfin_msg[3] = @intCast(hlen);
        @memcpy(sfin_msg[4 .. 4 + hlen], sfin_mac[0..hlen]);
        self.updateTranscript(sfin_msg[0 .. 4 + hlen]);
        if (!flight.appendSlice(arena, sfin_msg[0 .. 4 + hlen])) return false;

        if (!encryptRecord(arena, &self.server_hs_keys, 0x16, flight.items, &self.tx_out)) return false;

        // Pre-derive application traffic keys from transcript through Server Finished
        var th_sf: [48]u8 = @splat(0);
        self.snapshotTranscript(&th_sf);
        var derived_hs: [48]u8 = @splat(0);
        deriveSecret(self.suite, self.handshake_secret[0..hlen], "derived", eh[0..hlen], &derived_hs);
        var master_secret: [48]u8 = @splat(0);
        hkdfExtract(self.suite, derived_hs[0..hlen], zeros[0..hlen], &master_secret);
        var c_ap: [48]u8 = @splat(0);
        var s_ap: [48]u8 = @splat(0);
        deriveSecret(self.suite, master_secret[0..hlen], "c ap traffic", th_sf[0..hlen], &c_ap);
        deriveSecret(self.suite, master_secret[0..hlen], "s ap traffic", th_sf[0..hlen], &s_ap);
        self.client_app_keys = TrafficKeys.fromSecret(self.suite, c_ap[0..hlen]);
        self.server_app_keys = TrafficKeys.fromSecret(self.suite, s_ap[0..hlen]);

        self.state = .wait_client_finished;
        return true;
    }

    fn processServerSideClientFinished(self: *TlsClientConn) bool {
        if (self.rx_hs.items.len < 4) return true;
        const htype = self.rx_hs.items[0];
        const hlen_msg: usize = (@as(usize, self.rx_hs.items[1]) << 16) | (@as(usize, self.rx_hs.items[2]) << 8) | self.rx_hs.items[3];
        if (4 + hlen_msg > self.rx_hs.items.len) return true;
        const hlen = self.suite.hashLen();
        if (htype != 0x14 or hlen_msg != hlen) return false;
        const body = self.rx_hs.items[4 .. 4 + hlen];

        var th_sf: [48]u8 = @splat(0);
        self.snapshotTranscript(&th_sf);
        var cfin_key: [48]u8 = @splat(0);
        hkdfExpandLabel(self.suite, self.client_hs_secret[0..hlen], "finished", "", cfin_key[0..hlen]);
        var want_mac: [48]u8 = @splat(0);
        hmacCreate(self.suite, &want_mac, th_sf[0..hlen], cfin_key[0..hlen]);
        if (!timingSafeEqSlice(body, want_mac[0..hlen])) return false;

        self.rx_hs.clearRetainingCapacity();
        self.state = .established;
        return true;
    }

    fn processServerHello(self: *TlsClientConn, msg: []const u8) bool {
        if (msg.len < 4 + 38 or msg[0] != 0x02) return false;
        const mlen: usize = (@as(usize, msg[1]) << 16) | (@as(usize, msg[2]) << 8) | msg[3];
        if (4 + mlen > msg.len) return false;
        const full_msg = msg[0 .. 4 + mlen];
        const body = msg[4 .. 4 + mlen];

        var p: usize = 2 + 32; // skip legacy_version + random
        if (p >= body.len) return false;
        const sid_len = body[p];
        p += 1 + sid_len;
        if (p + 3 > body.len) return false;
        const cs = std.mem.readInt(u16, body[p..][0..2], .big);
        self.suite = switch (cs) {
            0x1301 => .aes_128_gcm_sha256,
            0x1302 => .aes_256_gcm_sha384,
            0x1303 => .chacha20_poly1305_sha256,
            else => return false,
        };
        p += 3; // cipher_suite + compression_method
        if (p + 2 > body.len) return false;
        const ext_total = std.mem.readInt(u16, body[p..][0..2], .big);
        p += 2;
        const ext_end = @min(p + ext_total, body.len);

        var server_pk: ?[32]u8 = null;
        while (p + 4 <= ext_end) {
            const etype = std.mem.readInt(u16, body[p..][0..2], .big);
            const elen = std.mem.readInt(u16, body[p + 2 ..][0..2], .big);
            p += 4;
            if (p + elen > ext_end) break;
            if (etype == 0x0033 and elen >= 36) {
                const group = std.mem.readInt(u16, body[p..][0..2], .big);
                const klen = std.mem.readInt(u16, body[p + 2 ..][0..2], .big);
                if (group == 0x001d and klen == 32) {
                    server_pk = body[p + 4 ..][0..32].*;
                }
            }
            p += elen;
        }
        const spk = server_pk orelse return false;
        const shared = X25519.scalarmult(self.local_sk, spk) catch return false;

        self.updateTranscript(full_msg);
        const hlen = self.suite.hashLen();
        var th_sh: [48]u8 = @splat(0);
        self.snapshotTranscript(&th_sh);

        var zeros: [48]u8 = @splat(0);
        var eh: [48]u8 = @splat(0);
        emptyHash(self.suite, &eh);
        var early_secret: [48]u8 = @splat(0);
        hkdfExtract(self.suite, zeros[0..hlen], zeros[0..hlen], &early_secret);
        var derived_early: [48]u8 = @splat(0);
        deriveSecret(self.suite, early_secret[0..hlen], "derived", eh[0..hlen], &derived_early);
        hkdfExtract(self.suite, derived_early[0..hlen], &shared, &self.handshake_secret);

        deriveSecret(self.suite, self.handshake_secret[0..hlen], "c hs traffic", th_sh[0..hlen], &self.client_hs_secret);
        deriveSecret(self.suite, self.handshake_secret[0..hlen], "s hs traffic", th_sh[0..hlen], &self.server_hs_secret);
        self.client_hs_keys = TrafficKeys.fromSecret(self.suite, self.client_hs_secret[0..hlen]);
        self.server_hs_keys = TrafficKeys.fromSecret(self.suite, self.server_hs_secret[0..hlen]);
        self.state = .wait_server_finished;
        return true;
    }

    fn processHandshakeMessages(self: *TlsClientConn, arena: *arena_mod.PalArena) bool {
        const hlen = self.suite.hashLen();
        var pos: usize = 0;
        while (pos + 4 <= self.rx_hs.items.len) {
            const htype = self.rx_hs.items[pos];
            const mlen: usize = (@as(usize, self.rx_hs.items[pos + 1]) << 16) | (@as(usize, self.rx_hs.items[pos + 2]) << 8) | self.rx_hs.items[pos + 3];
            if (pos + 4 + mlen > self.rx_hs.items.len) break;
            const full_msg = self.rx_hs.items[pos .. pos + 4 + mlen];
            const body = self.rx_hs.items[pos + 4 .. pos + 4 + mlen];
            pos += 4 + mlen;

            if (htype == 0x0B) {
                self.cert_chain_encoded.clearRetainingCapacity();
                if (body.len >= 4) {
                    const ctx_len = body[0];
                    var cp: usize = 1 + ctx_len;
                    if (cp + 3 <= body.len) {
                        const list_len: usize = (@as(usize, body[cp]) << 16) | (@as(usize, body[cp + 1]) << 8) | body[cp + 2];
                        cp += 3;
                        const list_end = @min(cp + list_len, body.len);
                        while (cp + 3 <= list_end) {
                            const clen: usize = (@as(usize, body[cp]) << 16) | (@as(usize, body[cp + 1]) << 8) | body[cp + 2];
                            cp += 3;
                            if (cp + clen > list_end) break;
                            var lb: [4]u8 = undefined;
                            std.mem.writeInt(u32, &lb, @intCast(clen), .little);
                            _ = self.cert_chain_encoded.appendSlice(arena, &lb);
                            _ = self.cert_chain_encoded.appendSlice(arena, body[cp .. cp + clen]);
                            cp += clen;
                            if (cp + 2 > list_end) break;
                            const ext_len = std.mem.readInt(u16, body[cp..][0..2], .big);
                            cp += 2 + ext_len;
                        }
                    }
                }
            }

            if (htype == 0x14) {
                var th_before: [48]u8 = @splat(0);
                self.snapshotTranscript(&th_before);
                var fin_key: [48]u8 = @splat(0);
                hkdfExpandLabel(self.suite, self.server_hs_secret[0..hlen], "finished", "", fin_key[0..hlen]);
                var want_mac: [48]u8 = @splat(0);
                hmacCreate(self.suite, &want_mac, th_before[0..hlen], fin_key[0..hlen]);
                if (body.len != hlen or !timingSafeEqSlice(body, want_mac[0..hlen])) {
                    return false;
                }
                self.updateTranscript(full_msg);

                var th_sf: [48]u8 = @splat(0);
                self.snapshotTranscript(&th_sf);
                var zeros: [48]u8 = @splat(0);
                var eh: [48]u8 = @splat(0);
                emptyHash(self.suite, &eh);
                var derived_hs: [48]u8 = @splat(0);
                deriveSecret(self.suite, self.handshake_secret[0..hlen], "derived", eh[0..hlen], &derived_hs);
                var master_secret: [48]u8 = @splat(0);
                hkdfExtract(self.suite, derived_hs[0..hlen], zeros[0..hlen], &master_secret);
                var c_ap: [48]u8 = @splat(0);
                var s_ap: [48]u8 = @splat(0);
                deriveSecret(self.suite, master_secret[0..hlen], "c ap traffic", th_sf[0..hlen], &c_ap);
                deriveSecret(self.suite, master_secret[0..hlen], "s ap traffic", th_sf[0..hlen], &s_ap);
                self.client_app_keys = TrafficKeys.fromSecret(self.suite, c_ap[0..hlen]);
                self.server_app_keys = TrafficKeys.fromSecret(self.suite, s_ap[0..hlen]);

                var cfin_key: [48]u8 = @splat(0);
                hkdfExpandLabel(self.suite, self.client_hs_secret[0..hlen], "finished", "", cfin_key[0..hlen]);
                var cfin_mac: [48]u8 = @splat(0);
                hmacCreate(self.suite, &cfin_mac, th_sf[0..hlen], cfin_key[0..hlen]);
                var cfin_msg: [4 + 48]u8 = undefined;
                cfin_msg[0] = 0x14;
                cfin_msg[1] = 0;
                cfin_msg[2] = 0;
                cfin_msg[3] = @intCast(hlen);
                @memcpy(cfin_msg[4 .. 4 + hlen], cfin_mac[0..hlen]);
                if (!encryptRecord(arena, &self.client_hs_keys, 0x16, cfin_msg[0 .. 4 + hlen], &self.tx_out)) return false;

                self.got_server_finished = true;
                self.state = if (self.reject_unauthorized and self.cert_chain_encoded.items.len > 0) .need_cert_verify else .established;
                continue;
            }

            if (htype != 0x04) {
                self.updateTranscript(full_msg);
            }
        }
        if (pos > 0) {
            const rem = self.rx_hs.items.len - pos;
            if (rem > 0) std.mem.copyForwards(u8, self.rx_hs.items[0..rem], self.rx_hs.items[pos..]);
            self.rx_hs.items.len = rem;
        }
        return true;
    }
};

test "tls_host completes full TLS 1.3 client-server handshake and bidirectional encrypted traffic" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var client: TlsClientConn = .{ .reject_unauthorized = false };
    defer client.deinit(&arena);
    var server: TlsClientConn = .{};
    defer server.deinit(&arena);

    var crand: [64]u8 = undefined;
    var srand: [64]u8 = undefined;
    var seed: [32]u8 = undefined;
    for (0..64) |i| {
        crand[i] = @truncate(i * 7 + 3);
        srand[i] = @truncate(i * 11 + 5);
    }
    for (0..32) |i| seed[i] = @truncate(i * 13 + 1);
    const dummy_cert = [_]u8{ 0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02 };

    try std.testing.expect(server.startServer(&arena, &dummy_cert, seed, srand));
    try std.testing.expect(client.startHandshake(&arena, "localhost", crand));

    // ClientHello -> Server
    try std.testing.expect(server.feedCiphertext(&arena, client.tx_out.items));
    client.tx_out.clearRetainingCapacity();
    try std.testing.expectEqual(HandshakeState.wait_client_finished, server.state);

    // ServerHello + EncryptedExtensions + Certificate + CertificateVerify + Finished -> Client
    try std.testing.expect(client.feedCiphertext(&arena, server.tx_out.items));
    server.tx_out.clearRetainingCapacity();
    try std.testing.expectEqual(HandshakeState.established, client.state);

    // Client Finished -> Server
    try std.testing.expect(server.feedCiphertext(&arena, client.tx_out.items));
    client.tx_out.clearRetainingCapacity();
    try std.testing.expectEqual(HandshakeState.established, server.state);

    // Bidirectional encrypted app data (Client -> Server -> Client)
    var c2s: arena_mod.PalVec(u8) = .{};
    defer c2s.deinit(&arena);
    try std.testing.expect(client.encryptAppData(&arena, "GET /tls13 HTTP/1.1\r\n\r\n", &c2s));
    try std.testing.expect(server.feedCiphertext(&arena, c2s.items));
    try std.testing.expectEqualStrings("GET /tls13 HTTP/1.1\r\n\r\n", server.rx_plain.items);

    var s2c: arena_mod.PalVec(u8) = .{};
    defer s2c.deinit(&arena);
    try std.testing.expect(server.encryptAppData(&arena, "HTTP/1.1 200 OK\r\n\r\nhello-tls13", &s2c));
    try std.testing.expect(client.feedCiphertext(&arena, s2c.items));
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n\r\nhello-tls13", client.rx_plain.items);
}
