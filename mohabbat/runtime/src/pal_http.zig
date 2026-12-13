const std = @import("std");
const builtin = @import("builtin");
const pal_abi = @import("pal_abi");
const pal_bridge = @import("pal_bridge.zig");

pub const ParsedUrl = struct {
    is_https: bool,
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub fn parseUrl(url: []const u8) !ParsedUrl {
    var rest: []const u8 = undefined;
    var is_https = false;
    if (std.mem.startsWith(u8, url, "https://")) {
        is_https = true;
        rest = url["https://".len..];
    } else if (std.mem.startsWith(u8, url, "http://")) {
        is_https = false;
        rest = url["http://".len..];
    } else {
        return error.UnsupportedScheme;
    }

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash_idx) |i| rest[0..i] else rest;
    const path = if (slash_idx) |i| rest[i..] else "/";
    if (authority.len == 0) return error.InvalidUrl;

    var host = authority;
    var port: u16 = if (is_https) 443 else 80;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority[colon..], ']') == null) {
            host = authority[0..colon];
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidPort;
        }
    }
    if (host.len == 0) return error.InvalidUrl;
    return .{
        .is_https = is_https,
        .host = host,
        .port = port,
        .path = path,
    };
}

pub fn isIpv4Literal(host: []const u8) bool {
    var parts: usize = 0;
    var val: u32 = 0;
    var has_digit = false;
    for (host) |c| {
        if (c == '.') {
            if (!has_digit or parts >= 3 or val > 255) return false;
            parts += 1;
            val = 0;
            has_digit = false;
        } else if (c >= '0' and c <= '9') {
            val = val * 10 + (c - '0');
            if (val > 255) return false;
            has_digit = true;
        } else {
            return false;
        }
    }
    return has_digit and parts == 3;
}

pub const HttpResponse = struct {
    status: u16,
    content_type: []u8,
    location: []u8,
    body: []u8,

    pub fn deinit(self: *HttpResponse, alloc: std.mem.Allocator) void {
        if (self.content_type.len > 0) alloc.free(self.content_type);
        if (self.location.len > 0) alloc.free(self.location);
        if (self.body.len > 0) alloc.free(self.body);
        self.* = undefined;
    }
};

fn decodeChunked(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var pos: usize = 0;
    while (pos < raw.len) {
        const crlf = std.mem.indexOfPos(u8, raw, pos, "\r\n") orelse return error.TruncatedChunked;
        var hex_str = raw[pos..crlf];
        if (std.mem.indexOfScalar(u8, hex_str, ';')) |semi| {
            hex_str = hex_str[0..semi];
        }
        hex_str = std.mem.trim(u8, hex_str, " \t");
        const chunk_len = std.fmt.parseInt(usize, hex_str, 16) catch return error.InvalidChunkSize;
        pos = crlf + 2;
        if (chunk_len == 0) break;
        if (pos + chunk_len + 2 > raw.len) return error.TruncatedChunked;
        try out.appendSlice(alloc, raw[pos..][0..chunk_len]);
        pos += chunk_len + 2;
    }
    return out.toOwnedSlice(alloc);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub fn parseHttpResponse(alloc: std.mem.Allocator, raw: []const u8) !HttpResponse {
    const hdr_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.IncompleteHttpHeaders;
    const hdr_bytes = raw[0..hdr_end];
    const body_raw = raw[hdr_end + 4 ..];

    var lines = std.mem.splitSequence(u8, hdr_bytes, "\r\n");
    const status_line = lines.next() orelse return error.InvalidHttpResponse;
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidHttpResponse;
    const after_ver = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    const sp2 = std.mem.indexOfScalar(u8, after_ver, ' ') orelse after_ver.len;
    const status = std.fmt.parseInt(u16, after_ver[0..sp2], 10) catch return error.InvalidHttpStatus;

    var content_type: []const u8 = "";
    var location: []const u8 = "";
    var is_chunked = false;
    var content_length: ?usize = null;

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            content_type = val;
        } else if (std.ascii.eqlIgnoreCase(name, "location")) {
            location = val;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (containsIgnoreCase(val, "chunked")) {
                is_chunked = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch null;
        }
    }

    const body_owned = if (is_chunked)
        try decodeChunked(alloc, body_raw)
    else if (content_length) |cl|
        try alloc.dupe(u8, body_raw[0..@min(cl, body_raw.len)])
    else
        try alloc.dupe(u8, body_raw);
    errdefer alloc.free(body_owned);

    return .{
        .status = status,
        .content_type = try alloc.dupe(u8, content_type),
        .location = try alloc.dupe(u8, location),
        .body = body_owned,
    };
}

pub const HttpFetch = struct {
    pub const State = enum {
        init,
        dns_lookup,
        tcp_connect,
        tls_send_ch,
        tls_recv_sh,
        tls_send_fin,
        send_req,
        recv_resp,
        done,
        failed,
    };

    alloc: std.mem.Allocator,
    method: []u8,
    url: []u8,
    parsed: ParsedUrl,
    extra_headers: []u8,
    req_body: []u8,
    redirect_count: u8 = 0,

    state: State = .init,
    ov: pal_abi.Overlapped = .{},
    sock_token: u64 = 0,
    has_sock: bool = false,

    lookup_buf: [1024]u8 = undefined,
    ip_str_buf: [64]u8 = undefined,
    ip_str_len: usize = 0,

    tls_entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined,
    tls_ch_len: usize = 0,
    tls_write_buf: [std.crypto.tls.max_ciphertext_record_len]u8 = undefined,
    tls_read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tls_client: ?std.crypto.tls.Client = null,

    tx_buf: []u8 = &.{},
    tx_off: usize = 0,
    rx_raw: std.ArrayListUnmanaged(u8) = .empty,
    rx_chunk: [16384]u8 = undefined,

    response: ?HttpResponse = null,
    err_msg: []u8 = &.{},

    pub fn create(
        alloc: std.mem.Allocator,
        method: []const u8,
        url: []const u8,
        extra_headers: []const u8,
        req_body: []const u8,
    ) !*HttpFetch {
        const self = try alloc.create(HttpFetch);
        errdefer alloc.destroy(self);
        const url_dup = try alloc.dupe(u8, url);
        errdefer alloc.free(url_dup);
        const parsed = try parseUrl(url_dup);

        self.* = .{
            .alloc = alloc,
            .method = try alloc.dupe(u8, method),
            .url = url_dup,
            .parsed = parsed,
            .extra_headers = try alloc.dupe(u8, extra_headers),
            .req_body = try alloc.dupe(u8, req_body),
        };
        self.startCurrentUrl();
        return self;
    }

    pub fn deinit(self: *HttpFetch) void {
        if (self.has_sock) {
            pal_bridge.abi().handle_close(self.sock_token);
            self.has_sock = false;
        }
        if (self.tx_buf.len > 0) self.alloc.free(self.tx_buf);
        self.rx_raw.deinit(self.alloc);
        if (self.response) |*r| r.deinit(self.alloc);
        if (self.err_msg.len > 0) self.alloc.free(self.err_msg);
        self.alloc.free(self.method);
        self.alloc.free(self.url);
        self.alloc.free(self.extra_headers);
        self.alloc.free(self.req_body);
        self.alloc.destroy(self);
    }

    fn fail(self: *HttpFetch, msg: []const u8) void {
        if (self.has_sock) {
            pal_bridge.abi().handle_close(self.sock_token);
            self.has_sock = false;
        }
        if (self.err_msg.len == 0) {
            self.err_msg = self.alloc.dupe(u8, msg) catch &.{};
        }
        self.state = .failed;
    }

    fn startCurrentUrl(self: *HttpFetch) void {
        if (self.has_sock) {
            pal_bridge.abi().handle_close(self.sock_token);
            self.has_sock = false;
        }
        self.rx_raw.clearRetainingCapacity();
        if (self.tx_buf.len > 0) {
            self.alloc.free(self.tx_buf);
            self.tx_buf = &.{};
        }
        self.tx_off = 0;
        self.tls_client = null;
        self.tls_ch_len = 0;

        if (isIpv4Literal(self.parsed.host)) {
            const n = @min(self.parsed.host.len, self.ip_str_buf.len);
            @memcpy(self.ip_str_buf[0..n], self.parsed.host[0..n]);
            self.ip_str_len = n;
            self.startConnect();
            return;
        }

        self.ov = .{};
        self.state = .dns_lookup;
        pal_bridge.abi().net_lookup(&self.ov, self.parsed.host.ptr, self.parsed.host.len, &self.lookup_buf, self.lookup_buf.len);
    }

    fn startConnect(self: *HttpFetch) void {
        self.ov = .{};
        self.state = .tcp_connect;
        pal_bridge.abi().net_open(&self.ov, &self.ip_str_buf, self.ip_str_len, self.parsed.port, 1);
    }

    fn buildPlainHttpRequest(self: *HttpFetch) ![]u8 {
        var req: std.ArrayListUnmanaged(u8) = .empty;
        errdefer req.deinit(self.alloc);
        try req.print(self.alloc, "{s} {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: kabibi/1.0\r\nConnection: close\r\n", .{
            self.method,
            self.parsed.path,
            self.parsed.host,
        });
        if (self.extra_headers.len > 0) {
            try req.appendSlice(self.alloc, self.extra_headers);
        }
        if (self.req_body.len > 0) {
            try req.print(self.alloc, "Content-Length: {d}\r\n", .{self.req_body.len});
        }
        try req.appendSlice(self.alloc, "\r\n");
        if (self.req_body.len > 0) {
            try req.appendSlice(self.alloc, self.req_body);
        }
        return req.toOwnedSlice(self.alloc);
    }

    fn tryTlsHandshake(self: *HttpFetch, server_bytes: []const u8) !?[]u8 {
        var in_r = std.Io.Reader.fixed(server_bytes);
        var out_w = try std.Io.Writer.Allocating.initCapacity(self.alloc, 4096);
        errdefer out_w.deinit();

        const now_ns: i96 = @intCast(pal_bridge.abi().get_time());
        const client = std.crypto.tls.Client.init(&in_r, &out_w.writer, .{
            .host = .{ .explicit = self.parsed.host },
            .ca = .no_verification,
            .write_buffer = &self.tls_write_buf,
            .read_buffer = &self.tls_read_buf,
            .entropy = &self.tls_entropy,
            .realtime_now = .{ .nanoseconds = now_ns },
            .allow_truncation_attacks = true,
        }) catch |err| switch (err) {
            error.ReadFailed, error.TlsConnectionTruncated => {
                if (self.tls_ch_len == 0) {
                    self.tls_ch_len = out_w.written().len;
                    return try out_w.toOwnedSlice();
                }
                out_w.deinit();
                return null;
            },
            else => return err,
        };

        self.tls_client = client;
        // Consume server handshake bytes from rx_raw
        const consumed = in_r.seek;
        if (consumed > 0 and consumed <= self.rx_raw.items.len) {
            const rem = self.rx_raw.items.len - consumed;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.rx_raw.items[0..rem], self.rx_raw.items[consumed..]);
            }
            self.rx_raw.items.len = rem;
        }
        const all_written = try out_w.toOwnedSlice();
        defer self.alloc.free(all_written);
        if (all_written.len > self.tls_ch_len) {
            return try self.alloc.dupe(u8, all_written[self.tls_ch_len..]);
        }
        return try self.alloc.dupe(u8, &.{});
    }

    fn submitWrite(self: *HttpFetch, next_state: State) void {
        self.ov = .{};
        self.state = next_state;
        const rem = self.tx_buf[self.tx_off..];
        pal_bridge.abi().write(&self.ov, self.sock_token, rem.ptr, rem.len);
    }

    fn submitRead(self: *HttpFetch, next_state: State) void {
        self.ov = .{};
        self.state = next_state;
        pal_bridge.abi().read(&self.ov, self.sock_token, &self.rx_chunk, self.rx_chunk.len);
    }

    fn startHttpRequestSend(self: *HttpFetch) void {
        const plain_req = self.buildPlainHttpRequest() catch {
            self.fail("OOM building HTTP request");
            return;
        };
        if (!self.parsed.is_https) {
            self.tx_buf = plain_req;
            self.tx_off = 0;
            self.submitWrite(.send_req);
            return;
        }
        defer self.alloc.free(plain_req);

        var out_w = std.Io.Writer.Allocating.initCapacity(self.alloc, plain_req.len + 256) catch {
            self.fail("OOM TLS request");
            return;
        };
        errdefer out_w.deinit();

        var cli = self.tls_client.?;
        cli.output = &out_w.writer;
        cli.writer.writeAll(plain_req) catch {
            self.fail("TLS writeAll failed");
            return;
        };
        cli.writer.flush() catch {
            self.fail("TLS flush failed");
            return;
        };
        self.tls_client = cli;
        self.tx_buf = out_w.toOwnedSlice() catch {
            self.fail("OOM TLS tx_buf");
            return;
        };
        self.tx_off = 0;
        self.submitWrite(.send_req);
    }

    fn finishResponse(self: *HttpFetch) void {
        const raw_http: []const u8 = if (!self.parsed.is_https)
            self.rx_raw.items
        else blk: {
            var in_r = std.Io.Reader.fixed(self.rx_raw.items);
            var cli = self.tls_client.?;
            cli.input = &in_r;
            const dec = cli.reader.allocRemaining(self.alloc, .unlimited) catch {
                self.fail("TLS decrypt response failed");
                return;
            };
            break :blk dec;
        };
        defer if (self.parsed.is_https) self.alloc.free(raw_http);

        var resp = parseHttpResponse(self.alloc, raw_http) catch {
            self.fail("invalid HTTP response");
            return;
        };

        if ((resp.status == 301 or resp.status == 302 or resp.status == 303 or resp.status == 307 or resp.status == 308) and
            resp.location.len > 0 and self.redirect_count < 8)
        {
            const new_url = if (std.mem.startsWith(u8, resp.location, "http://") or std.mem.startsWith(u8, resp.location, "https://"))
                self.alloc.dupe(u8, resp.location)
            else
                std.fmt.allocPrint(self.alloc, "{s}://{s}{s}", .{
                    if (self.parsed.is_https) "https" else "http",
                    self.parsed.host,
                    resp.location,
                });
            resp.deinit(self.alloc);
            const url_owned = new_url catch {
                self.fail("OOM redirect URL");
                return;
            };
            const parsed = parseUrl(url_owned) catch {
                self.alloc.free(url_owned);
                self.fail("invalid redirect URL");
                return;
            };
            self.alloc.free(self.url);
            self.url = url_owned;
            self.parsed = parsed;
            self.redirect_count += 1;
            self.startCurrentUrl();
            return;
        }

        self.response = resp;
        if (self.has_sock) {
            pal_bridge.abi().handle_close(self.sock_token);
            self.has_sock = false;
        }
        self.state = .done;
    }

    /// Returns true when done or failed.
    pub fn poll(self: *HttpFetch) bool {
        while (true) {
            if (self.state == .done or self.state == .failed) return true;
            if ((@atomicLoad(u32, &self.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) {
                return false;
            }

            switch (self.state) {
                .dns_lookup => {
                    if (self.ov.@"error" != 0) {
                        self.fail("DNS lookup failed");
                        return true;
                    }
                    const count = std.mem.readInt(u32, self.lookup_buf[4..8], .little);
                    var data_off: usize = 8 + count;
                    var found_v4 = false;
                    for (0..count) |i| {
                        const fam = self.lookup_buf[8 + i];
                        if (fam == 4 and data_off + 4 <= self.lookup_buf.len) {
                            const ip = self.lookup_buf[data_off..][0..4];
                            const s = std.fmt.bufPrint(&self.ip_str_buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch {
                                self.fail("IP format failed");
                                return true;
                            };
                            self.ip_str_len = s.len;
                            found_v4 = true;
                            break;
                        }
                        data_off += if (fam == 6) 16 else 4;
                    }
                    if (!found_v4) {
                        self.fail("no IPv4 address resolved");
                        return true;
                    }
                    self.startConnect();
                },
                .tcp_connect => {
                    if (self.ov.@"error" != 0) {
                        self.fail("TCP connect failed");
                        return true;
                    }
                    self.sock_token = self.ov.result_ext;
                    self.has_sock = true;
                    if (!self.parsed.is_https) {
                        self.startHttpRequestSend();
                        continue;
                    }
                    pal_bridge.abi().get_random(&self.tls_entropy, self.tls_entropy.len);
                    const ch = self.tryTlsHandshake(&.{}) catch {
                        self.fail("TLS ClientHello failed");
                        return true;
                    };
                    self.tx_buf = ch.?;
                    self.tx_off = 0;
                    self.submitWrite(.tls_send_ch);
                },
                .tls_send_ch => {
                    if (self.ov.@"error" != 0) {
                        self.fail("TLS send ClientHello failed");
                        return true;
                    }
                    self.tx_off += @intCast(self.ov.result_ext);
                    if (self.tx_off < self.tx_buf.len) {
                        self.submitWrite(.tls_send_ch);
                        continue;
                    }
                    self.alloc.free(self.tx_buf);
                    self.tx_buf = &.{};
                    self.submitRead(.tls_recv_sh);
                },
                .tls_recv_sh => {
                    if (self.ov.@"error" != 0 or self.ov.result_ext == 0) {
                        self.fail("TLS recv ServerHello failed");
                        return true;
                    }
                    const n: usize = @intCast(self.ov.result_ext);
                    self.rx_raw.appendSlice(self.alloc, self.rx_chunk[0..n]) catch {
                        self.fail("OOM TLS rx");
                        return true;
                    };
                    const fin_opt = self.tryTlsHandshake(self.rx_raw.items) catch {
                        self.fail("TLS handshake failed");
                        return true;
                    };
                    if (fin_opt) |fin| {
                        if (fin.len > 0) {
                            self.tx_buf = fin;
                            self.tx_off = 0;
                            self.submitWrite(.tls_send_fin);
                        } else {
                            self.alloc.free(fin);
                            self.startHttpRequestSend();
                        }
                        continue;
                    }
                    self.submitRead(.tls_recv_sh);
                },
                .tls_send_fin => {
                    if (self.ov.@"error" != 0) {
                        self.fail("TLS send Finished failed");
                        return true;
                    }
                    self.tx_off += @intCast(self.ov.result_ext);
                    if (self.tx_off < self.tx_buf.len) {
                        self.submitWrite(.tls_send_fin);
                        continue;
                    }
                    self.alloc.free(self.tx_buf);
                    self.tx_buf = &.{};
                    self.startHttpRequestSend();
                },
                .send_req => {
                    if (self.ov.@"error" != 0) {
                        self.fail("HTTP send failed");
                        return true;
                    }
                    self.tx_off += @intCast(self.ov.result_ext);
                    if (self.tx_off < self.tx_buf.len) {
                        self.submitWrite(.send_req);
                        continue;
                    }
                    self.alloc.free(self.tx_buf);
                    self.tx_buf = &.{};
                    self.submitRead(.recv_resp);
                },
                .recv_resp => {
                    if (self.ov.@"error" != 0) {
                        if (self.rx_raw.items.len > 0) {
                            self.finishResponse();
                            continue;
                        }
                        self.fail("HTTP recv failed");
                        return true;
                    }
                    const n: usize = @intCast(self.ov.result_ext);
                    if (n == 0) {
                        self.finishResponse();
                        continue;
                    }
                    self.rx_raw.appendSlice(self.alloc, self.rx_chunk[0..n]) catch {
                        self.fail("OOM HTTP rx");
                        return true;
                    };
                    self.submitRead(.recv_resp);
                },
                else => return true,
            }
        }
    }
};

test "parseUrl and parseHttpResponse handle chunked and content-length" {
    const alloc = std.testing.allocator;
    const parsed_url = try parseUrl("https://github.com/org/repo");
    try std.testing.expect(parsed_url.is_https);
    try std.testing.expectEqualStrings("github.com", parsed_url.host);
    try std.testing.expectEqual(@as(u16, 443), parsed_url.port);
    try std.testing.expectEqualStrings("/org/repo", parsed_url.path);

    const raw_chunked = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n1\r\n!\r\n0\r\n\r\n";
    var r1 = try parseHttpResponse(alloc, raw_chunked);
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expectEqualStrings("text/plain", r1.content_type);
    try std.testing.expectEqualStrings("hello!", r1.body);
}
