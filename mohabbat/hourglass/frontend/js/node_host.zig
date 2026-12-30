//! Freestanding, strictly asynchronous Node.js guest runtime (`NodeGuest`)
//! built over the Hourglass SRK JS Frontend (`JsRuntime`) and `PalAbiTable`.
//!
//! Embeds and runs `mohabbat/node/src/{self_hosted.js,node_stdlib.js,npm_cli.js}`
//! verbatim inside both:
//! - `ddlj.wasm` (`wasm_entry.zig`, via `wasm_env_pal.zig` `"env"` imports), and
//! - native Hourglass (`pal_entry.zig` / `spawn_despatch.zig`, direct PAL).
//!
//! Zero blocking I/O, zero relocations, zero WASI, zero Asyncify/JSPI.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../../core/arena.zig");
const value_mod = @import("../../core/value.zig");
const frame_mod = @import("../../interp/frame.zig");
const despatch = @import("../../interp/despatch.zig");
const js_shape = @import("shape.zig");
const js_runtime = @import("runtime.zig");
const js_parser = @import("parser.zig");
const crypto_host = @import("crypto_host.zig");
const zlib_host = @import("zlib_host.zig");
const tls_host = @import("tls_host.zig");

const DynVal = value_mod.DynVal;
const GcRef = value_mod.GcRef;
const JsObject = js_shape.JsObject;
const JsString = js_shape.JsString;
const JsArray = js_shape.JsArray;
const JsBuffer = js_shape.JsBuffer;
const JsPromise = js_shape.JsPromise;
const JsBigInt = js_shape.JsBigInt;
const JsTypedView = js_shape.JsTypedView;

const SELF_HOSTED_JS = @embedFile("node_self_hosted_js");
const NODE_STDLIB_JS = @embedFile("node_stdlib_js");
const NPM_CLI_JS = @embedFile("npm_cli_js");

const VERSION_STR = "v22.0.0-mohabbat\n";
const HELP_STR =
    \\Usage: node [options] [ script.js | script.ts ] [arguments]
    \\Options:
    \\  -v, --version        print Node.js version
    \\  -h, --help           print command line options
    \\  -e, --eval=...       evaluate script
    \\  -p, --print [...]    evaluate script and print result
    \\  -r, --require=...    module to preload
    \\  -c, --check          syntax check script without executing
    \\
;

pub const StepStatus = enum(u8) {
    yielded = 0,
    suspended = 1,
    exited = 2,
    trapped = 3,
};

pub const OverlappedResultKind = enum(u8) {
    utf8_string = 0,
    bytes = 1,
    i32_val = 2,
    bool_val = 3,
    void_val = 4,
};

/// Generic Overlapped-backed builtin callback (e.g. backed by a Rust `async fn`
/// via `rusticated_rust::rt::wasm::spawn_overlapped*`). If the callee completes
/// immediately it stamps `FLAG_COMPLETED` on `ov`; otherwise `NodeGuest` parks
/// the calling fiber (or settles a `JsPromise`) automatically when `FLAG_COMPLETED`
/// is later set — with zero custom per-builtin state machines.
pub const OverlappedBuiltinFn = *const fn (
    ctx: ?*anyopaque,
    rt: *js_runtime.JsRuntime,
    op_id: u32,
    args: []const DynVal,
    ov: *pal_abi.Overlapped,
    out_buf: [*]u8,
    out_cap: usize,
    out_kind: *OverlappedResultKind,
) void;

const OverlappedBuiltinEntry = struct {
    op_id: u32,
    ctx: ?*anyopaque = null,
    call_fn: OverlappedBuiltinFn,
    is_async: bool = false,
};

const OverlappedWait = struct {
    next_free: ?*OverlappedWait = null,
    ov: pal_abi.Overlapped = .{},
    out_buf: [8192]u8 = undefined,
    result_kind: OverlappedResultKind = .utf8_string,
    promise_ref: GcRef = GcRef.null_ref,
    async_state_id: ?i32 = null,
};

const PendingTimer = struct {
    next_free: ?*PendingTimer = null,
    id: u32,
    callback: DynVal,
    args_arr: DynVal = DynVal.null_val,
    delay_ms: u32 = 0,
    repeating: bool = false,
    ov: pal_abi.Overlapped = .{},
    cancelled: bool = false,
    refed: bool = true,
    is_immediate: bool = false,
};

const NextTickEntry = struct {
    cb: DynVal,
    args_arr: DynVal = DynVal.null_val,
};

const PendingIoKind = enum(u8) {
    none = 0,
    read_file_open,
    read_file_read,
    write_file_open,
    write_file_write,
    exists_stat,
    mkdir_op,
    unlink_op,
    rmdir_op,
    rename_op,
    stat_op,
    readdir_open,
    readdir_read,
    open_fd_op,
    read_fd_op,
    write_fd_op,
    ftruncate_fd_op,
    readlink_op,
    symlink_op,
    chmod_op,
    link_op,
    utimes_op,
    fstat_fd_op,
    child_spawn_sync,
    child_sync_write_in,
    child_sync_read_out,
    child_sync_read_err,
    child_sync_wait,
};

const ChildSlot = struct {
    child_h: u64 = 0,
    in_h: u64 = 0,
    out_h: u64 = 0,
    err_h: u64 = 0,
    exited: bool = false,
};

const FdSlot = struct {
    handle: u64 = 0,
    path: ?[]u8 = null,
};

const SocketSlot = struct {
    handle: u64 = 0,
    bound_port: u32 = 0,
};

const PendingIo = struct {
    kind: PendingIoKind = .none,
    ov: pal_abi.Overlapped = .{},
    spawn_ov: pal_abi.ProcessSpawnOverlapped = .{},
    file_h: u64 = 0,
    child_in_h: u64 = 0,
    child_out_h: u64 = 0,
    child_err_h: u64 = 0,
    path_buf: arena_mod.PalVec(u8) = .{},
    path2_buf: arena_mod.PalVec(u8) = .{},
    data_buf: arena_mod.PalVec(u8) = .{},
    err_buf: arena_mod.PalVec(u8) = .{},
    in_buf: arena_mod.PalVec(u8) = .{},
    chunk: [8192]u8 = undefined,
    stat_out: pal_abi.AbiStat = .{},
    write_off: usize = 0,
    with_types: bool = false,
    result_val: DynVal = DynVal.undefined_val,
    last_errno: u32 = 0,
    completed: bool = false,
    failed: bool = false,
};

const AsyncOpKind = enum(u8) {
    fs_read_file_open,
    fs_read_file_read,
    fs_write_file_open,
    fs_write_file_write,
    fs_stat,
    fs_readdir_open,
    fs_readdir_read,
    fs_void,
    fs_readlink,
    fs_open,
    fs_read_fd,
    fs_write_fd,
    fs_watch_read,
    net_lookup,
    net_open,
    net_accept,
    net_read,
    net_write,
    stdin_read,
    signal_wait,
    child_spawn,
    child_wait,
    child_read,
    child_write,
    tls_tcp_connect,
    tls_hs_write,
    tls_hs_read,
    tls_cert_verify,
    tls_fin_write,
    tls_read,
    tls_write,
    tls_srv_read_ch,
    tls_srv_write_flight,
    tls_srv_read_fin,
};

const PendingAsyncOp = struct {
    next_free: ?*PendingAsyncOp = null,
    kind: AsyncOpKind,
    promise_ref: GcRef,
    ov: pal_abi.Overlapped = .{},
    spawn_ov: pal_abi.ProcessSpawnOverlapped = .{},
    file_h: u64 = 0,
    path_buf: arena_mod.PalVec(u8) = .{},
    path2_buf: arena_mod.PalVec(u8) = .{},
    data_buf: arena_mod.PalVec(u8) = .{},
    chunk: [16384]u8 = undefined,
    stat_out: pal_abi.AbiStat = .{},
    write_off: usize = 0,
    with_types: bool = false,
    is_mkdtemp: bool = false,
    sock_id: u32 = 0,
    cancelled: bool = false,
};

const GuestPhase = enum(u8) {
    uninit = 0,
    opening_script = 1,
    reading_script = 2,
    running = 3,
    draining_timers = 4,
    exited = 5,
    repl_reading = 6,
    reading_stdin_script = 7,
};

const ESM_BOOTSTRAP_JS =
    \\(function(){
    \\  globalThis.__importMeta = globalThis.__importMeta || { url: 'file:///' };
    \\  globalThis.__esmExports = globalThis.__esmExports || Object.create(null);
    \\  const fs = require('node:fs');
    \\  const path = require('node:path');
    \\  const mod = require('node:module');
    \\  const esmCache = Object.create(null);
    \\  function evalEsmFile(absPath) {
    \\    if (esmCache[absPath]) return esmCache[absPath];
    \\    const src = fs.readFileSync(absPath, 'utf8');
    \\    const ns = {};
    \\    esmCache[absPath] = ns;
    \\    const prevExp = globalThis.__esmExports;
    \\    const prevMeta = globalThis.__importMeta;
    \\    const prevDir = globalThis.__esmCurDir;
    \\    const dir = path.dirname(absPath);
    \\    globalThis.__esmExports = ns;
    \\    globalThis.__esmCurDir = dir;
    \\    globalThis.__importMeta = { url: 'file://' + absPath, filename: absPath, dirname: dir };
    \\    try { eval(src); } finally {
    \\      globalThis.__esmExports = prevExp;
    \\      globalThis.__importMeta = prevMeta;
    \\      globalThis.__esmCurDir = prevDir;
    \\    }
    \\    return ns;
    \\  }
    \\  globalThis.__mohabbatImportSync = function(spec) {
    \\    if (mod.isBuiltin(spec) || spec.startsWith('node:')) {
    \\      const m = require(spec);
    \\      return Object.assign({ default: m }, m);
    \\    }
    \\    const baseDir = globalThis.__esmCurDir || process.cwd();
    \\    const resolved = path.resolve(baseDir, spec);
    \\    if (resolved.endsWith('.mjs') || (globalThis.__mohabbatIsEsmFile && globalThis.__mohabbatIsEsmFile(resolved))) {
    \\      return evalEsmFile(resolved);
    \\    }
    \\    const req = globalThis.__mohabbatMakeRequire(baseDir);
    \\    const cjs = req(spec);
    \\    return (cjs && typeof cjs === 'object') ? Object.assign({ default: cjs }, cjs) : { default: cjs };
    \\  };
    \\  globalThis.__mohabbatDynamicImport = function(spec) {
    \\    try { return Promise.resolve(globalThis.__mohabbatImportSync(spec)); }
    \\    catch (e) { return Promise.reject(e); }
    \\  };
    \\  // Wire tls.createServer and https.createServer over __rusticated.tls.accept (TLS 1.3 server)
    \\  const tlsMod = require('node:tls');
    \\  const netMod = require('node:net');
    \\  const httpMod = require('node:http');
    \\  const httpsMod = require('node:https');
    \\  if (!tlsMod.createServer) {
    \\    tlsMod.createServer = function(opts, secureListener) {
    \\      if (typeof opts === 'function') { secureListener = opts; opts = {}; }
    \\      opts = opts || {};
    \\      const EventEmitter = require('node:events');
    \\      const certBuf = opts.cert ? (Buffer.isBuffer(opts.cert) ? opts.cert : Buffer.from(String(opts.cert))) : Buffer.alloc(0);
    \\      const keyBuf = opts.key ? (Buffer.isBuffer(opts.key) ? opts.key : Buffer.from(String(opts.key))) : Buffer.alloc(0);
    \\      const srv = new EventEmitter();
    \\      srv._sockId = 0;
    \\      srv._addr = null;
    \\      srv.listening = false;
    \\      srv.address = function() { return srv._addr; };
    \\      if (typeof secureListener === 'function') srv.on('secureConnection', secureListener);
    \\      srv.listen = function(port, host, cb) {
    \\        if (typeof port === 'object') { cb = host; host = port.host || '127.0.0.1'; port = port.port || 0; }
    \\        else if (typeof host === 'function') { cb = host; host = '127.0.0.1'; }
    \\        host = host || '127.0.0.1';
    \\        if (typeof cb === 'function') srv.once('listening', cb);
    \\        __rusticated.net.listen(String(host), Number(port)).then((lid) => {
    \\          srv._sockId = lid;
    \\          const boundPort = (__rusticated.net.port && __rusticated.net.port(lid)) || Number(port);
    \\          srv._addr = { address: host, family: host.includes(':') ? 'IPv6' : 'IPv4', port: boundPort };
    \\          srv.listening = true;
    \\          srv.emit('listening');
    \\          const acceptNext = () => {
    \\            if (!srv.listening || !srv._sockId) return;
    \\            __rusticated.net.accept(srv._sockId).then((cid) => {
    \\              if (!srv.listening) { __rusticated.net.close(cid); return; }
    \\              const tsock = new tlsMod.TLSSocket(0, {});
    \\              __rusticated.tls.accept(cid, certBuf, keyBuf).then((tid) => {
    \\                tsock._attach(tid);
    \\                srv.emit('secureConnection', tsock);
    \\              }, (e) => {
    \\                __rusticated.net.close(cid);
    \\                srv.emit('tlsClientError', e, tsock);
    \\              });
    \\              acceptNext();
    \\            }, (e) => {
    \\              if (srv.listening) srv.emit('error', e);
    \\            });
    \\          };
    \\          acceptNext();
    \\        }, (e) => srv.emit('error', e));
    \\        return srv;
    \\      };
    \\      srv.close = function(cb) {
    \\        srv.listening = false;
    \\        if (srv._sockId) { const id = srv._sockId; srv._sockId = 0; __rusticated.net.close(id); }
    \\        if (typeof cb === 'function') cb();
    \\        return srv;
    \\      };
    \\      return srv;
    \\    };
    \\  }
    \\  if (!httpsMod.createServer) {
    \\    httpsMod.createServer = function(opts, reqListener) {
    \\      if (typeof opts === 'function') { reqListener = opts; opts = {}; }
    \\      const srv = tlsMod.createServer(opts, (tsock) => {
    \\        if (httpMod && httpMod._attachServerSocket) {
    \\          httpMod._attachServerSocket(srv, tsock, reqListener);
    \\        } else {
    \\          srv.emit('connection', tsock);
    \\        }
    \\      });
    \\      return srv;
    \\    };
    \\  }
    \\  // Rich Node.js util.inspect-style pretty-printer with ANSI colors & TTY helpers
    \\  const __isIdent = (k) => /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(k);
    \\  const __escStr = (s) => {
    \\    let out = "'";
    \\    for (let i = 0; i < s.length; i++) {
    \\      const ch = s[i];
    \\      const code = s.charCodeAt(i);
    \\      if (ch === "'") out += "\\'";
    \\      else if (ch === "\\") out += "\\\\";
    \\      else if (ch === "\n") out += "\\n";
    \\      else if (ch === "\r") out += "\\r";
    \\      else if (ch === "\t") out += "\\t";
    \\      else if (code < 0x20 || code === 0x7f) out += "\\x" + (code < 16 ? "0" : "") + code.toString(16);
    \\      else out += ch;
    \\    }
    \\    return out + "'";
    \\  };
    \\  const __stripAnsi = (s) => String(s).replace(/\x1b\[[0-9;]*m/g, '');
    \\  const __inspect = function inspect(val, opts) {
    \\    opts = opts || {};
    \\    const colors = !!opts.colors;
    \\    const maxDepth = opts.depth === undefined ? 2 : opts.depth;
    \\    const breakLen = opts.breakLength || 60;
    \\    const stylize = (s, style) => {
    \\      if (!colors) return s;
    \\      if (style === 'special') return '\x1b[36m' + s + '\x1b[39m';
    \\      if (style === 'number' || style === 'boolean' || style === 'bigint') return '\x1b[33m' + s + '\x1b[39m';
    \\      if (style === 'undefined') return '\x1b[90m' + s + '\x1b[39m';
    \\      if (style === 'null') return '\x1b[1m' + s + '\x1b[22m';
    \\      if (style === 'string' || style === 'symbol') return '\x1b[32m' + s + '\x1b[39m';
    \\      if (style === 'date') return '\x1b[35m' + s + '\x1b[39m';
    \\      if (style === 'regexp') return '\x1b[31m' + s + '\x1b[39m';
    \\      return s;
    \\    };
    \\    const seen = [];
    \\    const fmt = (v, depth, indent) => {
    \\      if (v === undefined) return stylize('undefined', 'undefined');
    \\      if (v === null) return stylize('null', 'null');
    \\      const t = typeof v;
    \\      if (t === 'boolean') return stylize(v ? 'true' : 'false', 'boolean');
    \\      if (t === 'number') return stylize(Object.is(v, -0) ? '-0' : String(v), 'number');
    \\      if (t === 'bigint') return stylize(String(v) + 'n', 'bigint');
    \\      if (t === 'string') return stylize(__escStr(v), 'string');
    \\      if (t === 'symbol') return stylize(String(v), 'symbol');
    \\      if (t === 'function') {
    \\        const nm = v.name ? ': ' + v.name : ' (anonymous)';
    \\        return stylize('[Function' + nm + ']', 'special');
    \\      }
    \\      if (v instanceof Date) {
    \\        const iso = isNaN(v.getTime()) ? 'Invalid Date' : v.toISOString();
    \\        return stylize(iso, 'date');
    \\      }
    \\      if (v instanceof RegExp) return stylize(String(v), 'regexp');
    \\      if (v instanceof Error) {
    \\        return v.stack ? String(v.stack) : (v.name || 'Error') + ': ' + (v.message || '');
    \\      }
    \\      if (typeof Promise !== 'undefined' && v instanceof Promise) {
    \\        const ps = __rusticated.process.inspectPromiseState(v);
    \\        if (ps) {
    \\          if (ps.state === 'pending') return 'Promise { ' + stylize('<pending>', 'special') + ' }';
    \\          if (ps.state === 'rejected') return 'Promise { ' + stylize('<rejected>', 'special') + ' ' + fmt(ps.value, depth + 1, indent) + ' }';
    \\          return 'Promise { ' + fmt(ps.value, depth + 1, indent) + ' }';
    \\        }
    \\      }
    \\      if (typeof Buffer !== 'undefined' && Buffer.isBuffer && Buffer.isBuffer(v)) {
    \\        const maxB = Math.min(v.length, 50);
    \\        const hex = [];
    \\        for (let i = 0; i < maxB; i++) {
    \\          const b = v[i] & 0xff;
    \\          hex.push((b < 16 ? '0' : '') + b.toString(16));
    \\        }
    \\        const more = v.length > maxB ? ' ... ' + (v.length - maxB) + ' more bytes' : '';
    \\        return '<Buffer' + (hex.length ? ' ' + hex.join(' ') : '') + more + '>';
    \\      }
    \\      const seenIdx = seen.indexOf(v);
    \\      if (seenIdx >= 0) return stylize('[Circular *' + (seenIdx + 1) + ']', 'special');
    \\      if (depth > maxDepth) {
    \\        return stylize(Array.isArray(v) ? '[Array]' : '[Object]', 'special');
    \\      }
    \\      seen.push(v);
    \\      try {
    \\        const nextIndent = indent + '  ';
    \\        if (v instanceof Map) {
    \\          if (v.size === 0) return 'Map(0) {}';
    \\          const parts = [];
    \\          v.forEach((mv, mk) => parts.push(fmt(mk, depth + 1, nextIndent) + ' => ' + fmt(mv, depth + 1, nextIndent)));
    \\          const one = 'Map(' + v.size + ') { ' + parts.join(', ') + ' }';
    \\          if (__stripAnsi(one).length <= breakLen && one.indexOf('\n') < 0) return one;
    \\          return 'Map(' + v.size + ') {\n' + nextIndent + parts.join(',\n' + nextIndent) + '\n' + indent + '}';
    \\        }
    \\        if (v instanceof Set) {
    \\          if (v.size === 0) return 'Set(0) {}';
    \\          const parts = [];
    \\          v.forEach((sv) => parts.push(fmt(sv, depth + 1, nextIndent)));
    \\          const one = 'Set(' + v.size + ') { ' + parts.join(', ') + ' }';
    \\          if (__stripAnsi(one).length <= breakLen && one.indexOf('\n') < 0) return one;
    \\          return 'Set(' + v.size + ') {\n' + nextIndent + parts.join(',\n' + nextIndent) + '\n' + indent + '}';
    \\        }
    \\        if (Array.isArray(v)) {
    \\          if (v.length === 0) return '[]';
    \\          const lim = Math.min(v.length, 100);
    \\          const parts = [];
    \\          for (let i = 0; i < lim; i++) parts.push(fmt(v[i], depth + 1, nextIndent));
    \\          if (v.length > lim) parts.push('... ' + (v.length - lim) + ' more items');
    \\          const one = '[ ' + parts.join(', ') + ' ]';
    \\          if (__stripAnsi(one).length <= breakLen && one.indexOf('\n') < 0) return one;
    \\          return '[\n' + nextIndent + parts.join(',\n' + nextIndent) + '\n' + indent + ']';
    \\        }
    \\        const keys = Object.keys(v);
    \\        const ctor = (v.constructor && v.constructor.name && v.constructor.name !== 'Object') ? v.constructor.name + ' ' : '';
    \\        if (keys.length === 0) return ctor + '{}';
    \\        const parts = [];
    \\        for (let i = 0; i < keys.length; i++) {
    \\          const k = keys[i];
    \\          const kStr = __isIdent(k) ? k : stylize(__escStr(k), 'string');
    \\          parts.push(kStr + ': ' + fmt(v[k], depth + 1, nextIndent));
    \\        }
    \\        const one = ctor + '{ ' + parts.join(', ') + ' }';
    \\        if (__stripAnsi(one).length <= breakLen && one.indexOf('\n') < 0) return one;
    \\        return ctor + '{\n' + nextIndent + parts.join(',\n' + nextIndent) + '\n' + indent + '}';
    \\      } finally {
    \\        seen.pop();
    \\      }
    \\    };
    \\    return fmt(val, 0, '');
    \\  };
    \\  globalThis.__mohabbatInspect = __inspect;
    \\  globalThis.__mohabbatReplFormat = (val, colors) => __inspect(val, { colors: !!colors, depth: 2 });
    \\  globalThis.__mohabbatReplComplete = (line) => {
    \\    const m = String(line || '').match(/([A-Za-z_$][A-Za-z0-9_$.]*)$/);
    \\    if (!m) return '';
    \\    const expr = m[1];
    \\    const dot = expr.lastIndexOf('.');
    \\    let target = globalThis;
    \\    let head = '';
    \\    let pref = expr;
    \\    if (dot >= 0) {
    \\      const objExpr = expr.slice(0, dot);
    \\      head = objExpr + '.';
    \\      pref = expr.slice(dot + 1);
    \\      const parts = objExpr.split('.');
    \\      for (let i = 0; i < parts.length; i++) {
    \\        if (target == null) return '';
    \\        target = target[parts[i]];
    \\      }
    \\      if (target == null) return '';
    \\    }
    \\    const names = new Set();
    \\    let cur = target;
    \\    let hops = 0;
    \\    while (cur != null && hops < 4) {
    \\      try {
    \\        const ks = Object.getOwnPropertyNames(cur);
    \\        for (let i = 0; i < ks.length; i++) names.add(ks[i]);
    \\      } catch (_) {}
    \\      try { cur = Object.getPrototypeOf(cur); } catch (_) { break; }
    \\      hops++;
    \\    }
    \\    const hits = [];
    \\    names.forEach((n) => {
    \\      if (n.startsWith(pref) && !n.startsWith('__mohabbat')) hits.push(head + n);
    \\    });
    \\    hits.sort();
    \\    return expr + '\n' + hits.slice(0, 64).join('\n');
    \\  };
    \\  try {
    \\    const utilMod = require('node:util');
    \\    if (utilMod) {
    \\      const prevCustom = utilMod.inspect && utilMod.inspect.custom;
    \\      utilMod.inspect = __inspect;
    \\      if (prevCustom) utilMod.inspect.custom = prevCustom;
    \\    }
    \\  } catch (_) {}
    \\  // Wire rich TTY metadata on process.stdin/stdout/stderr and pretty console.log/dir
    \\  try {
    \\    const isTty0 = !!__rusticated.process.isTTY(0);
    \\    const isTty1 = !!__rusticated.process.isTTY(1);
    \\    const sz = __rusticated.process.ttySize(1) || [80, 24];
    \\    if (typeof process !== 'undefined') {
    \\      if (process.stdin) {
    \\        process.stdin.isTTY = isTty0;
    \\        if (!process.stdin.setRawMode) process.stdin.setRawMode = (m) => { __rusticated.process.ttySetRawMode(0, !!m); process.stdin.isRaw = !!m; return process.stdin; };
    \\      }
    \\      for (const st of [process.stdout, process.stderr]) {
    \\        if (!st) continue;
    \\        st.isTTY = isTty1;
    \\        st.columns = sz[0] || 80;
    \\        st.rows = sz[1] || 24;
    \\        st.getWindowSize = () => __rusticated.process.ttySize(1) || [80, 24];
    \\        st.getColorDepth = () => (st.isTTY ? 8 : 1);
    \\        st.hasColors = (count) => (st.isTTY ? (count === undefined || count <= 256) : false);
    \\      }
    \\    }
    \\    if (typeof console !== 'undefined') {
    \\      console.dir = (obj, opts) => {
    \\        const c = !!(typeof process !== 'undefined' && process.stdout && process.stdout.isTTY);
    \\        const o = Object.assign({ colors: c, depth: 2 }, opts || {});
    \\        __rusticated.process.stdoutWrite(__inspect(obj, o) + '\n');
    \\      };
    \\    }
    \\  } catch (_) {}
    \\})();
;

pub const NodeGuest = struct {
    arena: *arena_mod.PalArena,
    abi: *const pal_abi.PalAbiTable,
    rt: js_runtime.JsRuntime,
    phase: GuestPhase = .uninit,
    return_phase: GuestPhase = .draining_timers,
    pending_react: ?struct {
        next_p: GcRef,
        is_fulfill: bool,
        is_finally: bool,
        orig_val: DynVal,
    } = null,
    repl_eval_active: bool = false,
    exit_code: i32 = 0,
    exited: bool = false,
    print_result: bool = false,
    check_only: bool = false,
    repl_mode: bool = false,
    stdout_handle: u64 = 1,
    stderr_handle: u64 = 2,
    stdin_ctx: ?*anyopaque = null,
    stdin_read_fn: ?*const fn (?*anyopaque, *pal_abi.Overlapped, []u8) bool = null,
    stdin_is_tty: ?bool = null,
    tty_cols: u32 = 80,
    tty_rows: u32 = 24,
    repl_line: arena_mod.PalVec(u8) = .{},
    repl_cursor: usize = 0,
    repl_esc_state: u8 = 0, // 0=normal, 1=ESC, 2=CSI, 3=SS3
    repl_csi_param: u32 = 0,
    repl_history: arena_mod.PalVec([]u8) = .{},
    repl_hist_idx: usize = 0,
    repl_draft: arena_mod.PalVec(u8) = .{},

    // Generic Overlapped-backed builtins (per-fiber waits, zero custom state machines)
    ov_builtins: arena_mod.PalVec(OverlappedBuiltinEntry) = .{},
    ov_waits: arena_mod.PalVec(*OverlappedWait) = .{},
    free_ov_waits: ?*OverlappedWait = null,
    ov_wait_allocs: u32 = 0,
    free_async_ops: ?*PendingAsyncOp = null,
    free_timers: ?*PendingTimer = null,

    // Pending async script-file read
    script_ov: pal_abi.Overlapped = .{},
    script_fh: u64 = 0,
    script_path: arena_mod.PalVec(u8) = .{},
    script_src: arena_mod.PalVec(u8) = .{},
    script_chunk: [8192]u8 = undefined,

    // Active JS execution fiber & environment (persisted across async suspension)
    env: despatch.InterpEnv = undefined,
    fiber: frame_mod.Fiber = .{},
    fiber_active: bool = false,
    pending_io: PendingIo = .{},
    async_ops: arena_mod.PalVec(*PendingAsyncOp) = .{},
    next_ticks: arena_mod.PalVec(NextTickEntry) = .{},
    immediates: arena_mod.PalVec(*PendingTimer) = .{},
    timers: arena_mod.PalVec(*PendingTimer) = .{},
    next_timer_id: u32 = 1,
    fds: arena_mod.PalVec(FdSlot) = .{},
    sockets: arena_mod.PalVec(SocketSlot) = .{},
    tls_conns: arena_mod.PalVec(?*tls_host.TlsClientConn) = .{},
    children: arena_mod.PalVec(ChildSlot) = .{},
    start_time_ns: u64 = 0,

    // Native binding IDs (>= 100)
    const NID_FS_READ_FILE_SYNC: u32 = 100;
    const NID_FS_WRITE_FILE_SYNC: u32 = 101;
    const NID_FS_EXISTS_SYNC: u32 = 102;
    const NID_FS_MKDIR_SYNC: u32 = 103;
    const NID_FS_UNLINK_SYNC: u32 = 104;
    const NID_FS_STAT_SYNC: u32 = 105;
    const NID_FS_READDIR_SYNC: u32 = 106;
    const NID_FS_APPEND_FILE_SYNC: u32 = 107;
    const NID_FS_RMDIR_SYNC: u32 = 108;
    const NID_FS_RENAME_SYNC: u32 = 109;
    const NID_PROC_CWD: u32 = 110;
    const NID_PROC_CHDIR: u32 = 111;
    const NID_PROC_EXIT: u32 = 112;
    const NID_PROC_WRITE_STDOUT: u32 = 113;
    const NID_PROC_WRITE_STDERR: u32 = 114;
    const NID_PROC_IS_TTY: u32 = 115;
    const NID_PROC_TTY_SIZE: u32 = 116;
    const NID_PROC_INSPECT_PROMISE: u32 = 117;
    const NID_PROC_UPTIME: u32 = 118;
    const NID_PROC_HRTIME_NS: u32 = 119;
    const NID_PROC_HRTIME_BIGINT: u32 = 120;
    const NID_PROC_TTY_RAW: u32 = 121;
    const NID_PROC_STDIN_READ: u32 = 122;
    const NID_PROC_SIGNAL_WAIT: u32 = 123;
    const NID_PROC_CHILD_KILL: u32 = 124;
    const NID_PROC_CHILD_SPAWN_SYNC: u32 = 125;
    const NID_PROC_CHILD_SPAWN: u32 = 126;
    const NID_PROC_CHILD_WAIT: u32 = 127;
    const NID_PROC_CHILD_READ: u32 = 128;
    const NID_PROC_CHILD_WRITE: u32 = 129;
    const NID_PROC_CHILD_CLOSE_IN: u32 = 136;

    const NID_TIME_SCHEDULE_TIMER: u32 = 130;
    const NID_TIME_CLEAR_TIMER: u32 = 131;
    const NID_TIME_SCHEDULE_IMM: u32 = 132;
    const NID_TIME_NEXT_TICK: u32 = 133;
    const NID_TIME_SET_REF: u32 = 134;
    const NID_TIME_HAS_REF: u32 = 135;

    const NID_CRYPTO_RANDOM_BYTES: u32 = 140;
    const NID_CRYPTO_HASH: u32 = 143;
    const NID_CRYPTO_HMAC: u32 = 144;
    const NID_CRYPTO_PBKDF2: u32 = 145;
    const NID_CRYPTO_AES_GCM_ENC: u32 = 146;
    const NID_CRYPTO_AES_GCM_DEC: u32 = 147;
    const NID_CRYPTO_TIMING_SAFE_EQ: u32 = 148;
    const NID_CRYPTO_HKDF: u32 = 149;
    const NID_CRYPTO_AES_CTR: u32 = 230;
    const NID_CRYPTO_AES_CBC_ENC: u32 = 231;
    const NID_CRYPTO_AES_CBC_DEC: u32 = 232;
    const NID_CRYPTO_CHACHA_ENC: u32 = 233;
    const NID_CRYPTO_CHACHA_DEC: u32 = 234;
    const NID_CRYPTO_ED25519_KEYPAIR: u32 = 235;
    const NID_CRYPTO_ED25519_SIGN: u32 = 236;
    const NID_CRYPTO_ED25519_VERIFY: u32 = 237;

    const NID_FS_OPEN_SYNC: u32 = 150;
    const NID_FS_CLOSE_SYNC: u32 = 151;
    const NID_FS_READ_SYNC: u32 = 152;
    const NID_FS_WRITE_SYNC: u32 = 153;
    const NID_FS_FTRUNCATE_SYNC: u32 = 154;
    const NID_FS_MKDTEMP_SYNC: u32 = 155;
    const NID_FS_RM_SYNC: u32 = 156;
    const NID_FS_COPY_FILE_SYNC: u32 = 157;
    const NID_FS_READLINK_SYNC: u32 = 158;
    const NID_FS_SYMLINK_SYNC: u32 = 159;
    const NID_FS_CHMOD_SYNC: u32 = 160;
    const NID_FS_FSTAT_SYNC: u32 = 161;
    const NID_FS_TRUNCATE_SYNC: u32 = 162;
    const NID_FS_LINK_SYNC: u32 = 163;
    const NID_FS_UTIMES_SYNC: u32 = 164;

    // Async Promise fs methods (170..195)
    const NID_FS_READ_FILE: u32 = 170;
    const NID_FS_WRITE_FILE: u32 = 171;
    const NID_FS_APPEND_FILE: u32 = 172;
    const NID_FS_STAT: u32 = 173;
    const NID_FS_READDIR: u32 = 174;
    const NID_FS_MKDIR: u32 = 175;
    const NID_FS_UNLINK: u32 = 176;
    const NID_FS_RMDIR: u32 = 177;
    const NID_FS_RM: u32 = 178;
    const NID_FS_RENAME: u32 = 179;
    const NID_FS_COPY_FILE: u32 = 180;
    const NID_FS_READLINK: u32 = 181;
    const NID_FS_SYMLINK: u32 = 182;
    const NID_FS_CHMOD: u32 = 183;
    const NID_FS_OPEN: u32 = 184;
    const NID_FS_READ: u32 = 185;
    const NID_FS_WRITE: u32 = 186;
    const NID_FS_FSTAT: u32 = 187;
    const NID_FS_FTRUNCATE: u32 = 188;
    const NID_FS_TRUNCATE: u32 = 189;
    const NID_FS_LINK: u32 = 190;
    const NID_FS_UTIMES: u32 = 191;
    const NID_FS_MKDTEMP: u32 = 192;
    const NID_FS_WATCH_OPEN: u32 = 193;
    const NID_FS_WATCH_NEXT: u32 = 194;

    // Zlib (200..209)
    const NID_ZLIB_DEFLATE_RAW: u32 = 200;
    const NID_ZLIB_INFLATE_RAW: u32 = 201;
    const NID_ZLIB_DEFLATE: u32 = 202;
    const NID_ZLIB_INFLATE: u32 = 203;
    const NID_ZLIB_GZIP: u32 = 204;
    const NID_ZLIB_GUNZIP: u32 = 205;
    const NID_ZLIB_UTF8_DECODE: u32 = 206;

    // Net & TLS (210..229)
    const NID_NET_LOOKUP: u32 = 210;
    const NID_NET_CONNECT: u32 = 211;
    const NID_NET_LISTEN: u32 = 212;
    const NID_NET_ACCEPT: u32 = 213;
    const NID_NET_READ: u32 = 214;
    const NID_NET_WRITE: u32 = 215;
    const NID_NET_CLOSE: u32 = 216;
    const NID_NET_PORT: u32 = 217;
    const NID_TLS_CONNECT: u32 = 220;
    const NID_TLS_UPGRADE: u32 = 221;
    const NID_TLS_READ: u32 = 222;
    const NID_TLS_WRITE: u32 = 223;
    const NID_TLS_CLOSE: u32 = 224;
    const NID_TLS_ACCEPT: u32 = 225;
    const NID_OVERLAPPED_BASE: u32 = 300;

    /// Registers a generic Overlapped-backed builtin (e.g. a Rust `Future`) as a
    /// synchronous-looking JS global function that suspends/resumes transparently.
    pub fn registerOverlappedSync(
        self: *NodeGuest,
        global_name: []const u8,
        op_id: u32,
        ctx: ?*anyopaque,
        call_fn: OverlappedBuiltinFn,
    ) bool {
        const nid = NID_OVERLAPPED_BASE + @as(u32, @intCast(self.ov_builtins.items.len));
        if (!self.ov_builtins.append(self.arena, .{
            .op_id = op_id,
            .ctx = ctx,
            .call_fn = call_fn,
            .is_async = false,
        })) return false;
        return self.rt.setGlobal(global_name, self.rt.makeNativeFn(nid));
    }

    /// Registers a generic Overlapped-backed builtin as a Promise-returning JS global.
    pub fn registerOverlappedAsync(
        self: *NodeGuest,
        global_name: []const u8,
        op_id: u32,
        ctx: ?*anyopaque,
        call_fn: OverlappedBuiltinFn,
    ) bool {
        const nid = NID_OVERLAPPED_BASE + @as(u32, @intCast(self.ov_builtins.items.len));
        if (!self.ov_builtins.append(self.arena, .{
            .op_id = op_id,
            .ctx = ctx,
            .call_fn = call_fn,
            .is_async = true,
        })) return false;
        return self.rt.setGlobal(global_name, self.rt.makeNativeFn(nid));
    }

    fn decodeOverlappedResult(self: *NodeGuest, w: *const OverlappedWait) DynVal {
        return switch (w.result_kind) {
            .utf8_string => blk: {
                const n: usize = @intCast(@min(w.ov.result_ext, w.out_buf.len));
                break :blk self.rt.makeString(w.out_buf[0..n]);
            },
            .bytes => blk: {
                const n: usize = @intCast(@min(w.ov.result_ext, w.out_buf.len));
                break :blk self.makeUint8Array(w.out_buf[0..n]);
            },
            .i32_val => DynVal.fromInt32(@bitCast(@as(u32, @truncate(w.ov.result_ext)))),
            .bool_val => DynVal.fromBool(w.ov.result_ext != 0),
            .void_val => DynVal.undefined_val,
        };
    }

    fn hasMainFiberOvWait(self: *const NodeGuest) bool {
        for (self.ov_waits.items) |w| {
            if (w.promise_ref.isNull() and w.async_state_id == null) return true;
        }
        return false;
    }

    inline fn acquireOvWait(self: *NodeGuest) ?*OverlappedWait {
        const w = self.free_ov_waits orelse blk: {
            const created = self.arena.create(OverlappedWait) orelse return null;
            self.ov_wait_allocs +|= 1;
            break :blk created;
        };
        if (self.free_ov_waits != null) {
            self.free_ov_waits = w.next_free;
        }
        // Reset only the 24-byte Overlapped header + metadata — never zero the 8 KiB `out_buf`.
        w.next_free = null;
        w.ov = .{};
        w.result_kind = .utf8_string;
        w.promise_ref = GcRef.null_ref;
        w.async_state_id = null;
        return w;
    }

    inline fn releaseOvWait(self: *NodeGuest, w: *OverlappedWait) void {
        w.next_free = self.free_ov_waits;
        self.free_ov_waits = w;
    }

    inline fn acquireTimer(
        self: *NodeGuest,
        id: u32,
        callback: DynVal,
        args_arr: DynVal,
        delay_ms: u32,
        repeating: bool,
        is_immediate: bool,
    ) ?*PendingTimer {
        const t = self.free_timers orelse (self.arena.create(PendingTimer) orelse return null);
        if (self.free_timers != null) {
            self.free_timers = t.next_free;
        }
        t.* = .{
            .id = id,
            .callback = callback,
            .args_arr = args_arr,
            .delay_ms = delay_ms,
            .repeating = repeating,
            .is_immediate = is_immediate,
        };
        return t;
    }

    inline fn releaseTimer(self: *NodeGuest, t: *PendingTimer) void {
        t.next_free = self.free_timers;
        self.free_timers = t;
    }

    inline fn releaseAsyncOp(self: *NodeGuest, op: *PendingAsyncOp) void {
        op.path_buf.clearRetainingCapacity();
        op.path2_buf.clearRetainingCapacity();
        op.data_buf.clearRetainingCapacity();
        op.cancelled = false;
        op.next_free = self.free_async_ops;
        self.free_async_ops = op;
    }

    fn pollOverlappedWaits(self: *NodeGuest) bool {
        if (self.ov_waits.items.len == 0) return false;
        var any = false;
        var i: usize = 0;
        while (i < self.ov_waits.items.len) {
            const w = self.ov_waits.items[i];
            if ((@atomicLoad(u32, &w.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) {
                i += 1;
                continue;
            }
            any = true;
            // Remove `w` before resuming (resuming may append new `ov_waits`!).
            const last = self.ov_waits.items.len - 1;
            self.ov_waits.items[i] = self.ov_waits.items[last];
            self.ov_waits.items.len = last;

            const failed = (w.ov.@"error" != 0);
            const val = if (failed)
                self.makeSystemError(w.ov.@"error", "overlapped", "")
            else
                self.decodeOverlappedResult(w);
            const pref = w.promise_ref;
            const aid_opt = w.async_state_id;
            self.releaseOvWait(w);

            if (!pref.isNull()) {
                self.settlePromise(pref, !failed, val);
            } else if (aid_opt) |aid| {
                self.ensureEnvReady();
                self.rt.active_fiber = &self.fiber;
                self.rt.active_env = &self.env;
                self.rt.allow_stackless_push = true;
                self.rt.resumeAsyncById(aid, !failed, val);
                self.rt.allow_stackless_push = false;
            } else {
                self.rt.active_fiber = &self.fiber;
                self.rt.active_env = &self.env;
                if (failed) {
                    if (self.rt.throwException(val) == .trap) {
                        var ebuf: arena_mod.PalVec(u8) = .{};
                        defer ebuf.deinit(self.arena);
                        self.rt.formatValue(self.rt.last_exception, &ebuf);
                        _ = ebuf.append(self.arena, '\n');
                        self.writeStream(true, ebuf.items);
                        self.finishExit(1);
                        return true;
                    }
                    self.fiber.state = .ready;
                } else {
                    _ = self.fiber.resumeWithHostResult(val.bits);
                }
            }
        }
        return any;
    }

    fn handleNowMs(ctx: ?*anyopaque) f64 {
        const self: *NodeGuest = @ptrCast(@alignCast(ctx.?));
        return @floatFromInt(self.abi.get_time() / 1_000_000);
    }

    pub fn init(
        arena: *arena_mod.PalArena,
        abi: *const pal_abi.PalAbiTable,
        heap_backing: arena_mod.BackingVtable,
        heap_bytes: usize,
    ) ?*NodeGuest {
        const self = arena.create(NodeGuest) orelse return null;
        const rt = js_runtime.JsRuntime.init(arena, heap_backing, heap_bytes) orelse {
            arena.destroy(self);
            return null;
        };
        self.* = .{
            .arena = arena,
            .abi = abi,
            .rt = rt,
        };
        self.rt.native_ctx = self;
        self.rt.native_fn = handleNativeCall;
        self.rt.output_ctx = self;
        self.rt.output_fn = handleOutput;
        self.rt.now_ms_ctx = self;
        self.rt.now_ms_fn = handleNowMs;
        var seed_bytes: [8]u8 = @splat(0);
        abi.get_random(&seed_bytes, seed_bytes.len);
        const seed = std.mem.readInt(u64, &seed_bytes, .little);
        if (seed != 0) self.rt.rng_state = seed;
        return self;
    }

    pub fn deinit(self: *NodeGuest) void {
        for (self.timers.items) |t| {
            if (!t.cancelled) self.abi.cancel(&t.ov);
            self.arena.destroy(t);
        }
        self.timers.deinit(self.arena);
        for (self.immediates.items) |t| self.arena.destroy(t);
        self.immediates.deinit(self.arena);
        for (self.async_ops.items) |op| {
            if (!op.cancelled) self.abi.cancel(&op.ov);
            op.path_buf.deinit(self.arena);
            op.path2_buf.deinit(self.arena);
            op.data_buf.deinit(self.arena);
            self.arena.destroy(op);
        }
        self.async_ops.deinit(self.arena);
        for (self.ov_waits.items) |w| self.arena.destroy(w);
        self.ov_waits.deinit(self.arena);
        while (self.free_ov_waits) |w| {
            const nxt = w.next_free;
            self.arena.destroy(w);
            self.free_ov_waits = nxt;
        }
        while (self.free_async_ops) |op| {
            const nxt = op.next_free;
            op.path_buf.deinit(self.arena);
            op.path2_buf.deinit(self.arena);
            op.data_buf.deinit(self.arena);
            self.arena.destroy(op);
            self.free_async_ops = nxt;
        }
        while (self.free_timers) |t| {
            const nxt = t.next_free;
            self.arena.destroy(t);
            self.free_timers = nxt;
        }
        self.ov_builtins.deinit(self.arena);
        for (self.fds.items) |*slot| {
            if (slot.path) |p| {
                self.arena.freeSlice(p);
                slot.path = null;
            }
        }
        self.fds.deinit(self.arena);
        self.sockets.deinit(self.arena);
        for (self.tls_conns.items) |*slot| {
            if (slot.*) |tc| {
                tc.deinit(self.arena);
                self.arena.destroy(tc);
                slot.* = null;
            }
        }
        self.tls_conns.deinit(self.arena);
        self.children.deinit(self.arena);
        self.next_ticks.deinit(self.arena);
        self.pending_io.path_buf.deinit(self.arena);
        self.pending_io.path2_buf.deinit(self.arena);
        self.pending_io.data_buf.deinit(self.arena);
        self.pending_io.err_buf.deinit(self.arena);
        self.pending_io.in_buf.deinit(self.arena);
        self.script_path.deinit(self.arena);
        self.script_src.deinit(self.arena);
        self.repl_line.deinit(self.arena);
        self.repl_draft.deinit(self.arena);
        for (self.repl_history.items) |h| self.arena.freeSlice(h);
        self.repl_history.deinit(self.arena);
        self.fiber.deinit(self.arena);
        self.rt.deinit();
        self.arena.destroy(self);
    }

    fn allocFdSlot(self: *NodeGuest, host_h: u64, path: []const u8) ?usize {
        while (self.fds.items.len < 3) {
            if (!self.fds.append(self.arena, .{})) return null;
        }
        var fd_idx: usize = 3;
        while (fd_idx < self.fds.items.len and self.fds.items[fd_idx].handle != 0) : (fd_idx += 1) {}
        if (fd_idx >= self.fds.items.len) {
            if (!self.fds.append(self.arena, .{})) return null;
        }
        const slot = &self.fds.items[fd_idx];
        if (slot.path) |old| {
            self.arena.freeSlice(old);
            slot.path = null;
        }
        slot.handle = host_h;
        if (path.len > 0) {
            if (self.arena.allocSlice(u8, path.len)) |pcopy| {
                @memcpy(pcopy, path);
                slot.path = pcopy;
            }
        }
        return fd_idx;
    }

    inline fn getFdSlot(self: *NodeGuest, fd: usize) ?*FdSlot {
        if (fd < 3 or fd >= self.fds.items.len or self.fds.items[fd].handle == 0) return null;
        return &self.fds.items[fd];
    }

    fn allocSocketSlot(self: *NodeGuest, host_h: u64, bound_port: u32) ?usize {
        if (self.sockets.items.len == 0) {
            if (!self.sockets.append(self.arena, .{})) return null;
        }
        var sid: usize = 1;
        while (sid < self.sockets.items.len and self.sockets.items[sid].handle != 0) : (sid += 1) {}
        if (sid >= self.sockets.items.len) {
            if (!self.sockets.append(self.arena, .{})) return null;
        }
        self.sockets.items[sid] = .{ .handle = host_h, .bound_port = bound_port };
        return sid;
    }

    inline fn getSocketSlot(self: *NodeGuest, sid: usize) ?*SocketSlot {
        if (sid == 0 or sid >= self.sockets.items.len or self.sockets.items[sid].handle == 0) return null;
        return &self.sockets.items[sid];
    }

    fn allocTlsSlot(self: *NodeGuest, tc: *tls_host.TlsClientConn) ?usize {
        if (self.tls_conns.items.len == 0) {
            if (!self.tls_conns.append(self.arena, null)) return null;
        }
        var tid: usize = 1;
        while (tid < self.tls_conns.items.len and self.tls_conns.items[tid] != null) : (tid += 1) {}
        if (tid >= self.tls_conns.items.len) {
            if (!self.tls_conns.append(self.arena, null)) return null;
        }
        self.tls_conns.items[tid] = tc;
        return tid;
    }

    inline fn getTlsConn(self: *NodeGuest, tid: usize) ?*tls_host.TlsClientConn {
        if (tid == 0 or tid >= self.tls_conns.items.len) return null;
        return self.tls_conns.items[tid];
    }

    fn allocChildSlot(self: *NodeGuest, slot: ChildSlot) ?usize {
        if (self.children.items.len == 0) {
            if (!self.children.append(self.arena, .{})) return null;
        }
        var cid: usize = 1;
        while (cid < self.children.items.len and (self.children.items[cid].child_h != 0 or self.children.items[cid].out_h != 0 or self.children.items[cid].err_h != 0)) : (cid += 1) {}
        if (cid >= self.children.items.len) {
            if (!self.children.append(self.arena, .{})) return null;
        }
        self.children.items[cid] = slot;
        return cid;
    }

    inline fn getChildSlot(self: *NodeGuest, cid: usize) ?*ChildSlot {
        if (cid == 0 or cid >= self.children.items.len) return null;
        return &self.children.items[cid];
    }

    fn isStdinTty(self: *const NodeGuest) bool {
        if (self.stdin_is_tty) |v| return v;
        return self.abi.fd_isatty(0) != 0;
    }

    fn startStdinRead(self: *NodeGuest, ov: *pal_abi.Overlapped, buf: []u8) void {
        if (self.stdin_read_fn) |rf| {
            if (!rf(self.stdin_ctx, ov, buf)) {
                ov.@"error" = 0;
                ov.result_ext = 0;
                @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
            }
            return;
        }
        self.abi.read(ov, 0, buf.ptr, buf.len);
    }

    fn pushReplHistory(self: *NodeGuest, line: []const u8) void {
        if (line.len == 0) return;
        if (self.repl_history.items.len > 0) {
            const last = self.repl_history.items[self.repl_history.items.len - 1];
            if (std.mem.eql(u8, last, line)) {
                self.repl_hist_idx = self.repl_history.items.len;
                return;
            }
        }
        const copy = self.arena.allocSlice(u8, line.len) orelse return;
        @memcpy(copy, line);
        if (!self.repl_history.append(self.arena, copy)) {
            self.arena.freeSlice(copy);
            return;
        }
        self.repl_hist_idx = self.repl_history.items.len;
    }

    fn redrawReplLine(self: *NodeGuest) void {
        if (!self.isStdinTty()) return;
        self.writeStream(false, "\r> ");
        if (self.repl_line.items.len > 0) {
            self.writeStream(false, self.repl_line.items);
        }
        self.writeStream(false, "\x1b[K");
        if (self.repl_cursor < self.repl_line.items.len) {
            var back = self.repl_line.items.len - self.repl_cursor;
            var seq: [24]u8 = undefined;
            var digits: [20]u8 = undefined;
            var dn: usize = 0;
            while (back > 0 and dn < digits.len) : (back /= 10) {
                digits[dn] = '0' + @as(u8, @intCast(back % 10));
                dn += 1;
            }
            seq[0] = 0x1b;
            seq[1] = '[';
            var si: usize = 2;
            while (dn > 0) {
                dn -= 1;
                seq[si] = digits[dn];
                si += 1;
            }
            seq[si] = 'D';
            si += 1;
            self.writeStream(false, seq[0..si]);
        }
    }

    fn setReplLine(self: *NodeGuest, src: []const u8) void {
        self.repl_line.clearRetainingCapacity();
        _ = self.repl_line.appendSlice(self.arena, src);
        self.repl_cursor = self.repl_line.items.len;
        self.redrawReplLine();
    }

    fn handleReplUp(self: *NodeGuest) void {
        if (self.repl_history.items.len == 0 or self.repl_hist_idx == 0) return;
        if (self.repl_hist_idx == self.repl_history.items.len) {
            self.repl_draft.clearRetainingCapacity();
            _ = self.repl_draft.appendSlice(self.arena, self.repl_line.items);
        }
        self.repl_hist_idx -= 1;
        self.setReplLine(self.repl_history.items[self.repl_hist_idx]);
    }

    fn handleReplDown(self: *NodeGuest) void {
        if (self.repl_hist_idx >= self.repl_history.items.len) return;
        self.repl_hist_idx += 1;
        if (self.repl_hist_idx == self.repl_history.items.len) {
            self.setReplLine(self.repl_draft.items);
        } else {
            self.setReplLine(self.repl_history.items[self.repl_hist_idx]);
        }
    }

    fn handleReplTab(self: *NodeGuest) void {
        const prefix = self.repl_line.items[0..self.repl_cursor];
        if (prefix.len == 0) return;
        _ = self.rt.setGlobal("__mohabbatReplPrefix", self.rt.makeString(prefix));
        const r = self.rt.evalScript("__mohabbatReplComplete(__mohabbatReplPrefix)");
        if (r.isErr()) {
            self.rt.has_exception = false;
            return;
        }
        var out_buf: arena_mod.PalVec(u8) = .{};
        defer out_buf.deinit(self.arena);
        self.rt.formatValue(.{ .bits = r.ok }, &out_buf);
        const s = out_buf.items;
        const nl = std.mem.indexOfScalar(u8, s, '\n') orelse return;
        const token = s[0..nl];
        const rest = s[nl + 1 ..];
        if (rest.len == 0 or token.len > self.repl_cursor) return;

        // Collect candidates and compute longest common prefix.
        var first: []const u8 = &.{};
        var lcp: []const u8 = &.{};
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, rest, '\n');
        while (it.next()) |cand| {
            if (cand.len == 0) continue;
            if (count == 0) {
                first = cand;
                lcp = cand;
            } else {
                var k: usize = 0;
                const lim = @min(lcp.len, cand.len);
                while (k < lim and lcp[k] == cand[k]) : (k += 1) {}
                lcp = lcp[0..k];
            }
            count += 1;
        }
        if (count == 0) return;
        if (lcp.len > token.len) {
            const insert = lcp[token.len..];
            const tail_len = self.repl_line.items.len - self.repl_cursor;
            const old_len = self.repl_line.items.len;
            _ = self.repl_line.appendSlice(self.arena, insert);
            if (tail_len > 0) {
                // Shift tail right
                var j: usize = tail_len;
                while (j > 0) {
                    j -= 1;
                    self.repl_line.items[self.repl_cursor + insert.len + j] = self.repl_line.items[self.repl_cursor + j];
                }
            }
            @memcpy(self.repl_line.items[self.repl_cursor .. self.repl_cursor + insert.len], insert);
            _ = old_len;
            self.repl_cursor += insert.len;
            self.redrawReplLine();
        } else if (count > 1) {
            self.writeStream(false, "\r\n");
            var it2 = std.mem.splitScalar(u8, rest, '\n');
            var printed: usize = 0;
            while (it2.next()) |cand| {
                if (cand.len == 0) continue;
                if (printed > 0) self.writeStream(false, "  ");
                self.writeStream(false, cand);
                printed += 1;
                if (printed >= 16) break;
            }
            self.writeStream(false, "\r\n");
            self.redrawReplLine();
        }
    }

    fn evalReplLine(self: *NodeGuest, raw_line: []const u8) bool {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) return false;
        self.pushReplHistory(line);
        if (std.mem.eql(u8, line, ".exit")) {
            self.finishExit(0);
            return true;
        }
        if (std.mem.eql(u8, line, ".help")) {
            self.writeStream(false, ".clear    Clear the terminal screen\r\n.exit     Exit the REPL\r\n.help     Print this help message\r\n.history  Show command history\r\n");
            return false;
        }
        if (std.mem.eql(u8, line, ".clear")) {
            if (self.isStdinTty()) self.writeStream(false, "\x1b[2J\x1b[H");
            return false;
        }
        if (std.mem.eql(u8, line, ".history")) {
            for (self.repl_history.items) |h| {
                self.writeStream(false, h);
                self.writeStream(false, "\r\n");
            }
            return false;
        }
        // Compile and push onto `self.fiber` so REPL expressions can suspend
        // asynchronously on `fs.readFileSync`, `execFileSync`, or `await`!
        var wrapped: arena_mod.PalVec(u8) = .{};
        defer wrapped.deinit(self.arena);
        const eval_src: []const u8 = if (line.len >= 2 and line[0] == '{' and line[line.len - 1] == '}') blk: {
            _ = wrapped.append(self.arena, '(');
            _ = wrapped.appendSlice(self.arena, line);
            _ = wrapped.append(self.arena, ')');
            break :blk wrapped.items;
        } else line;

        const base_id: u32 = @intCast(self.rt.funcs.items.len);
        var prog: js_parser.JsProgram = .{};
        var comp = js_parser.ProgramCompiler.init(self.arena, &self.rt.atoms, eval_src, &prog, base_id);
        var perr = comp.compileProgram();
        comp.deinit();
        if (perr != .none and eval_src.ptr != line.ptr) {
            prog.deinit(self.arena);
            prog = .{};
            var comp2 = js_parser.ProgramCompiler.init(self.arena, &self.rt.atoms, line, &prog, base_id);
            perr = comp2.compileProgram();
            comp2.deinit();
        }
        if (perr != .none) {
            prog.deinit(self.arena);
            self.writeStream(true, "Uncaught SyntaxError\r\n");
            return false;
        }
        for (prog.funcs.items) |f| {
            if (!self.rt.funcs.append(self.arena, f)) {
                prog.funcs.deinit(self.arena);
                return false;
            }
        }
        prog.funcs.deinit(self.arena);

        const entry_f = self.rt.funcs.items[prog.entry_func];
        self.ensureEnvReady();
        self.fiber.deinit(self.arena);
        self.fiber = .{};
        const this_arg = [_]u64{DynVal.fromGcRef(self.rt.global_obj).bits};
        if (self.fiber.pushFrame(self.arena, entry_f, &this_arg, 0, false) != .none) {
            self.writeStream(true, "Uncaught Error\r\n");
            return false;
        }
        self.fiber_active = true;
        self.repl_eval_active = true;
        self.return_phase = .draining_timers;
        self.phase = .running;
        return false;
    }

    fn finishReplResult(self: *NodeGuest, ok: bool, val_bits: u64) void {
        self.repl_eval_active = false;
        if (!ok) {
            if (self.rt.has_exception) {
                var eb: arena_mod.PalVec(u8) = .{};
                defer eb.deinit(self.arena);
                self.rt.formatValue(self.rt.last_exception, &eb);
                _ = eb.appendSlice(self.arena, "\r\n");
                self.writeStream(true, eb.items);
                self.rt.has_exception = false;
            } else {
                self.writeStream(true, "Uncaught Error\r\n");
            }
            return;
        }
        const dv: DynVal = .{ .bits = val_bits };
        _ = self.rt.setGlobal("_", dv);
        const fr = self.rt.evalScript(if (self.isStdinTty()) "__mohabbatReplFormat(_, true)" else "__mohabbatReplFormat(_, false)");
        var ob: arena_mod.PalVec(u8) = .{};
        defer ob.deinit(self.arena);
        if (!fr.isErr()) {
            self.rt.formatValue(.{ .bits = fr.ok }, &ob);
        } else {
            self.rt.has_exception = false;
            self.rt.formatValue(dv, &ob);
        }
        if (self.isStdinTty()) {
            var crlf: arena_mod.PalVec(u8) = .{};
            defer crlf.deinit(self.arena);
            for (ob.items) |ch| {
                if (ch == '\n') _ = crlf.append(self.arena, '\r');
                _ = crlf.append(self.arena, ch);
            }
            _ = crlf.appendSlice(self.arena, "\r\n");
            self.writeStream(false, crlf.items);
        } else {
            _ = ob.append(self.arena, '\n');
            self.writeStream(false, ob.items);
        }
    }

    fn writeErrnoCode(err: u32, buf: *[16]u8) []const u8 {
        if (err == pal_abi.ERROR_NOENT) {
            @memcpy(buf[0..6], "ENOENT");
            return buf[0..6];
        }
        if (err == pal_abi.ERROR_EXIST) {
            @memcpy(buf[0..6], "EEXIST");
            return buf[0..6];
        }
        if (err == pal_abi.ERROR_ISDIR) {
            @memcpy(buf[0..6], "EISDIR");
            return buf[0..6];
        }
        if (err == pal_abi.ERROR_NOTDIR) {
            @memcpy(buf[0..7], "ENOTDIR");
            return buf[0..7];
        }
        if (err == pal_abi.ERROR_ACCES) {
            @memcpy(buf[0..6], "EACCES");
            return buf[0..6];
        }
        if (err == pal_abi.ERROR_PERM) {
            @memcpy(buf[0..5], "EPERM");
            return buf[0..5];
        }
        if (err == pal_abi.ERROR_BADF) {
            @memcpy(buf[0..5], "EBADF");
            return buf[0..5];
        }
        if (err == pal_abi.ERROR_INVALID) {
            @memcpy(buf[0..6], "EINVAL");
            return buf[0..6];
        }
        if (err == pal_abi.ERROR_PIPE) {
            @memcpy(buf[0..5], "EPIPE");
            return buf[0..5];
        }
        if (err == pal_abi.ERROR_ROFS) {
            @memcpy(buf[0..5], "EROFS");
            return buf[0..5];
        }
        if (err == pal_abi.ERROR_CONNREFUSED) {
            @memcpy(buf[0..12], "ECONNREFUSED");
            return buf[0..12];
        }
        if (err == pal_abi.ERROR_TIMEDOUT) {
            @memcpy(buf[0..9], "ETIMEDOUT");
            return buf[0..9];
        }
        @memcpy(buf[0..3], "EIO");
        return buf[0..3];
    }

    fn makeSystemError(self: *NodeGuest, err: u32, syscall: []const u8, path: []const u8) DynVal {
        const obj = JsObject.allocWithProto(&self.rt.heap, 8, DynVal.fromGcRef(self.rt.error_proto)) orelse return DynVal.undefined_val;
        var cbuf: [16]u8 = undefined;
        const code_s = writeErrnoCode(err, &cbuf);
        _ = self.rt.setPropStr(obj, "name", self.rt.makeString("Error"));
        _ = self.rt.setPropStr(obj, "code", self.rt.makeString(code_s));
        _ = self.rt.setPropStr(obj, "errno", DynVal.fromInt32(-@as(i32, @intCast(err))));
        _ = self.rt.setPropStr(obj, "syscall", self.rt.makeString(syscall));
        if (path.len > 0) _ = self.rt.setPropStr(obj, "path", self.rt.makeString(path));
        var msg: arena_mod.PalVec(u8) = .{};
        defer msg.deinit(self.arena);
        _ = msg.appendSlice(self.arena, code_s);
        _ = msg.appendSlice(self.arena, ": ");
        _ = msg.appendSlice(self.arena, syscall);
        if (path.len > 0) {
            _ = msg.appendSlice(self.arena, " '");
            _ = msg.appendSlice(self.arena, path);
            _ = msg.append(self.arena, '\'');
        }
        _ = self.rt.setPropStr(obj, "message", self.rt.makeString(msg.items));
        return DynVal.fromGcRef(obj);
    }

    fn makePlainError(self: *NodeGuest, msg: []const u8) DynVal {
        const obj = JsObject.allocWithProto(&self.rt.heap, 6, DynVal.fromGcRef(self.rt.error_proto)) orelse return DynVal.undefined_val;
        _ = self.rt.setPropStr(obj, "name", self.rt.makeString("Error"));
        _ = self.rt.setPropStr(obj, "message", self.rt.makeString(msg));
        return DynVal.fromGcRef(obj);
    }

    fn makeStatObj(self: *NodeGuest, st: *const pal_abi.AbiStat) DynVal {
        const obj = JsObject.alloc(&self.rt.heap, 20) orelse return DynVal.undefined_val;
        const kind: u32 = if (st.kind != 0) st.kind else if ((st.mode & 0o170000) == 0o040000) 2 else if ((st.mode & 0o170000) == 0o120000) 3 else 1;
        _ = self.rt.setPropStr(obj, "size", js_runtime.JsRuntime.fromNumber(@floatFromInt(st.size)));
        _ = self.rt.setPropStr(obj, "mode", DynVal.fromInt32(@intCast(st.mode)));
        _ = self.rt.setPropStr(obj, "uid", DynVal.fromInt32(@intCast(st.uid)));
        _ = self.rt.setPropStr(obj, "gid", DynVal.fromInt32(@intCast(st.gid)));
        _ = self.rt.setPropStr(obj, "nlink", js_runtime.JsRuntime.fromNumber(@floatFromInt(if (st.nlink > 0) st.nlink else 1)));
        _ = self.rt.setPropStr(obj, "ino", js_runtime.JsRuntime.fromNumber(@floatFromInt(st.ino)));
        _ = self.rt.setPropStr(obj, "dev", js_runtime.JsRuntime.fromNumber(@floatFromInt(st.dev)));
        _ = self.rt.setPropStr(obj, "rdev", js_runtime.JsRuntime.fromNumber(@floatFromInt(st.rdev)));
        _ = self.rt.setPropStr(obj, "blksize", js_runtime.JsRuntime.fromNumber(@floatFromInt(if (st.blksize > 0) st.blksize else 4096)));
        _ = self.rt.setPropStr(obj, "blocks", js_runtime.JsRuntime.fromNumber(@floatFromInt(st.blocks)));
        _ = self.rt.setPropStr(obj, "_kind", DynVal.fromInt32(@intCast(kind)));
        _ = self.rt.setPropStr(obj, "_isFile", DynVal.fromBool(kind == 1));
        _ = self.rt.setPropStr(obj, "_isDirectory", DynVal.fromBool(kind == 2));
        _ = self.rt.setPropStr(obj, "_isSymbolicLink", DynVal.fromBool(kind == 3));
        _ = self.rt.setPropStr(obj, "mtimeMs", js_runtime.JsRuntime.fromNumber(@as(f64, @floatFromInt(st.mtime_ns)) / 1_000_000.0));
        _ = self.rt.setPropStr(obj, "atimeMs", js_runtime.JsRuntime.fromNumber(@as(f64, @floatFromInt(st.atime_ns)) / 1_000_000.0));
        _ = self.rt.setPropStr(obj, "ctimeMs", js_runtime.JsRuntime.fromNumber(@as(f64, @floatFromInt(st.ctime_ns)) / 1_000_000.0));
        _ = self.rt.setPropStr(obj, "birthtimeMs", js_runtime.JsRuntime.fromNumber(@as(f64, @floatFromInt(st.btime_ns)) / 1_000_000.0));
        return DynVal.fromGcRef(obj);
    }

    fn makeUint8Array(self: *NodeGuest, bytes: []const u8) DynVal {
        const buf = JsBuffer.fromBytes(&self.rt.heap, bytes) orelse return DynVal.undefined_val;
        const tv = JsTypedView.alloc(&self.rt.heap, buf, 0, @intCast(bytes.len), JsTypedView.KIND_UINT8) orelse return DynVal.fromGcRef(buf);
        return DynVal.fromGcRef(tv);
    }

    fn settlePromise(self: *NodeGuest, p_ref: GcRef, fulfilled: bool, val: DynVal) void {
        const st = if (fulfilled) JsPromise.STATE_FULFILLED else JsPromise.STATE_REJECTED;
        if (JsPromise.settle(&self.rt.heap, self.arena, p_ref, st, val)) {
            if (JsObject.slotSlice(&self.rt.heap, p_ref)) |slots| {
                const arr_slot = if (fulfilled) slots[2] else slots[3];
                if (arr_slot.asGcRef()) |arr_ref| {
                    const len = JsArray.length(&self.rt.heap, arr_ref);
                    for (0..len) |i| {
                        _ = self.rt.microtasks.append(self.arena, .{ .cb = JsArray.getElem(&self.rt.heap, arr_ref, @intCast(i)), .arg = val });
                    }
                }
            }
        }
    }

    fn parseOpenFlags(rt: *js_runtime.JsRuntime, arg: DynVal) u32 {
        if (arg.asInt32()) |iv| return if (iv >= 0) @intCast(iv) else 0;
        var sbuf: arena_mod.PalVec(u8) = .{};
        defer sbuf.deinit(rt.arena);
        rt.formatValue(arg, &sbuf);
        const s = sbuf.items;
        if (std.mem.eql(u8, s, "w")) return 1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC;
        if (std.mem.eql(u8, s, "wx") or std.mem.eql(u8, s, "xw")) return 1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_EXCL | pal_abi.OPEN_FLAG_TRUNC;
        if (std.mem.eql(u8, s, "w+")) return 2 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC;
        if (std.mem.eql(u8, s, "wx+") or std.mem.eql(u8, s, "xw+")) return 2 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_EXCL | pal_abi.OPEN_FLAG_TRUNC;
        if (std.mem.eql(u8, s, "a")) return 1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_APPEND;
        if (std.mem.eql(u8, s, "ax") or std.mem.eql(u8, s, "xa")) return 1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_EXCL | pal_abi.OPEN_FLAG_APPEND;
        if (std.mem.eql(u8, s, "a+")) return 2 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_APPEND;
        if (std.mem.eql(u8, s, "ax+") or std.mem.eql(u8, s, "xa+")) return 2 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_EXCL | pal_abi.OPEN_FLAG_APPEND;
        if (std.mem.eql(u8, s, "r+") or std.mem.eql(u8, s, "rs+")) return 2;
        return 0;
    }

    fn decodePemOrDer(arena: *arena_mod.PalArena, raw: []const u8, out: *arena_mod.PalVec(u8)) []const u8 {
        const marker = "-----BEGIN ";
        const start_m = std.mem.indexOf(u8, raw, marker) orelse return raw;
        const first_nl = std.mem.indexOfScalarPos(u8, raw, start_m, '\n') orelse return raw;
        const end_m = std.mem.indexOfPos(u8, raw, first_nl + 1, "-----END ") orelse raw.len;
        const b64_slice = raw[first_nl + 1 .. end_m];
        var acc: u32 = 0;
        var bits: u5 = 0;
        for (b64_slice) |ch| {
            const v: u32 = if (ch >= 'A' and ch <= 'Z')
                ch - 'A'
            else if (ch >= 'a' and ch <= 'z')
                ch - 'a' + 26
            else if (ch >= '0' and ch <= '9')
                ch - '0' + 52
            else if (ch == '+')
                62
            else if (ch == '/')
                63
            else
                continue;
            acc = (acc << 6) | v;
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                _ = out.append(arena, @truncate(acc >> bits));
            }
        }
        return out.items;
    }

    fn cstrSlice(buf: []const u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        return buf[0..end];
    }

    fn writeStream(self: *NodeGuest, is_stderr: bool, data: []const u8) void {
        if (data.len == 0) return;
        if (self.rt.output_fn) |ofn| {
            if (ofn != handleOutput) {
                ofn(self.rt.output_ctx, is_stderr, data);
                return;
            }
        }
        const h = if (is_stderr) self.stderr_handle else self.stdout_handle;
        var ov: pal_abi.Overlapped = .{};
        self.abi.write(&ov, h, data.ptr, data.len);
    }

    fn handleOutput(ctx: ?*anyopaque, is_stderr: bool, data: []const u8) void {
        const self: *NodeGuest = @ptrCast(@alignCast(ctx.?));
        self.writeStream(is_stderr, data);
    }

    fn installRusticatedBindings(self: *NodeGuest, argv: []const []const u8, envp: []const []const u8) bool {
        const root = JsObject.alloc(&self.rt.heap, 12) orelse return false;

        // __rusticated.fs (25 sync + 25 async)
        const fs_obj = JsObject.alloc(&self.rt.heap, 56) orelse return false;
        _ = self.rt.setPropStr(fs_obj, "readFileSync", self.rt.makeNativeFn(NID_FS_READ_FILE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "writeFileSync", self.rt.makeNativeFn(NID_FS_WRITE_FILE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "appendFileSync", self.rt.makeNativeFn(NID_FS_APPEND_FILE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "existsSync", self.rt.makeNativeFn(NID_FS_EXISTS_SYNC));
        _ = self.rt.setPropStr(fs_obj, "mkdirSync", self.rt.makeNativeFn(NID_FS_MKDIR_SYNC));
        _ = self.rt.setPropStr(fs_obj, "unlinkSync", self.rt.makeNativeFn(NID_FS_UNLINK_SYNC));
        _ = self.rt.setPropStr(fs_obj, "rmdirSync", self.rt.makeNativeFn(NID_FS_RMDIR_SYNC));
        _ = self.rt.setPropStr(fs_obj, "rmSync", self.rt.makeNativeFn(NID_FS_RM_SYNC));
        _ = self.rt.setPropStr(fs_obj, "renameSync", self.rt.makeNativeFn(NID_FS_RENAME_SYNC));
        _ = self.rt.setPropStr(fs_obj, "copyFileSync", self.rt.makeNativeFn(NID_FS_COPY_FILE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "statSync", self.rt.makeNativeFn(NID_FS_STAT_SYNC));
        _ = self.rt.setPropStr(fs_obj, "readdirSync", self.rt.makeNativeFn(NID_FS_READDIR_SYNC));
        _ = self.rt.setPropStr(fs_obj, "readlinkSync", self.rt.makeNativeFn(NID_FS_READLINK_SYNC));
        _ = self.rt.setPropStr(fs_obj, "symlinkSync", self.rt.makeNativeFn(NID_FS_SYMLINK_SYNC));
        _ = self.rt.setPropStr(fs_obj, "chmodSync", self.rt.makeNativeFn(NID_FS_CHMOD_SYNC));
        _ = self.rt.setPropStr(fs_obj, "openSync", self.rt.makeNativeFn(NID_FS_OPEN_SYNC));
        _ = self.rt.setPropStr(fs_obj, "closeSync", self.rt.makeNativeFn(NID_FS_CLOSE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "readSync", self.rt.makeNativeFn(NID_FS_READ_SYNC));
        _ = self.rt.setPropStr(fs_obj, "writeSync", self.rt.makeNativeFn(NID_FS_WRITE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "fstatSync", self.rt.makeNativeFn(NID_FS_FSTAT_SYNC));
        _ = self.rt.setPropStr(fs_obj, "ftruncateSync", self.rt.makeNativeFn(NID_FS_FTRUNCATE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "truncateSync", self.rt.makeNativeFn(NID_FS_TRUNCATE_SYNC));
        _ = self.rt.setPropStr(fs_obj, "linkSync", self.rt.makeNativeFn(NID_FS_LINK_SYNC));
        _ = self.rt.setPropStr(fs_obj, "utimesSync", self.rt.makeNativeFn(NID_FS_UTIMES_SYNC));
        _ = self.rt.setPropStr(fs_obj, "mkdtempSync", self.rt.makeNativeFn(NID_FS_MKDTEMP_SYNC));
        // Async Promise variants
        _ = self.rt.setPropStr(fs_obj, "readFile", self.rt.makeNativeFn(NID_FS_READ_FILE));
        _ = self.rt.setPropStr(fs_obj, "writeFile", self.rt.makeNativeFn(NID_FS_WRITE_FILE));
        _ = self.rt.setPropStr(fs_obj, "appendFile", self.rt.makeNativeFn(NID_FS_APPEND_FILE));
        _ = self.rt.setPropStr(fs_obj, "stat", self.rt.makeNativeFn(NID_FS_STAT));
        _ = self.rt.setPropStr(fs_obj, "readdir", self.rt.makeNativeFn(NID_FS_READDIR));
        _ = self.rt.setPropStr(fs_obj, "mkdir", self.rt.makeNativeFn(NID_FS_MKDIR));
        _ = self.rt.setPropStr(fs_obj, "unlink", self.rt.makeNativeFn(NID_FS_UNLINK));
        _ = self.rt.setPropStr(fs_obj, "rmdir", self.rt.makeNativeFn(NID_FS_RMDIR));
        _ = self.rt.setPropStr(fs_obj, "rm", self.rt.makeNativeFn(NID_FS_RM));
        _ = self.rt.setPropStr(fs_obj, "rename", self.rt.makeNativeFn(NID_FS_RENAME));
        _ = self.rt.setPropStr(fs_obj, "copyFile", self.rt.makeNativeFn(NID_FS_COPY_FILE));
        _ = self.rt.setPropStr(fs_obj, "readlink", self.rt.makeNativeFn(NID_FS_READLINK));
        _ = self.rt.setPropStr(fs_obj, "symlink", self.rt.makeNativeFn(NID_FS_SYMLINK));
        _ = self.rt.setPropStr(fs_obj, "chmod", self.rt.makeNativeFn(NID_FS_CHMOD));
        _ = self.rt.setPropStr(fs_obj, "open", self.rt.makeNativeFn(NID_FS_OPEN));
        _ = self.rt.setPropStr(fs_obj, "read", self.rt.makeNativeFn(NID_FS_READ));
        _ = self.rt.setPropStr(fs_obj, "write", self.rt.makeNativeFn(NID_FS_WRITE));
        _ = self.rt.setPropStr(fs_obj, "fstat", self.rt.makeNativeFn(NID_FS_FSTAT));
        _ = self.rt.setPropStr(fs_obj, "ftruncate", self.rt.makeNativeFn(NID_FS_FTRUNCATE));
        _ = self.rt.setPropStr(fs_obj, "truncate", self.rt.makeNativeFn(NID_FS_TRUNCATE));
        _ = self.rt.setPropStr(fs_obj, "link", self.rt.makeNativeFn(NID_FS_LINK));
        _ = self.rt.setPropStr(fs_obj, "utimes", self.rt.makeNativeFn(NID_FS_UTIMES));
        _ = self.rt.setPropStr(fs_obj, "mkdtemp", self.rt.makeNativeFn(NID_FS_MKDTEMP));
        _ = self.rt.setPropStr(fs_obj, "watchOpen", self.rt.makeNativeFn(NID_FS_WATCH_OPEN));
        _ = self.rt.setPropStr(fs_obj, "watchNext", self.rt.makeNativeFn(NID_FS_WATCH_NEXT));
        _ = self.rt.setPropStr(root, "fs", DynVal.fromGcRef(fs_obj));

        // __rusticated.process
        const proc_obj = JsObject.alloc(&self.rt.heap, 32) orelse return false;
        const argv_arr = JsArray.alloc(&self.rt.heap, @intCast(@max(argv.len, 4))) orelse return false;
        for (argv) |a| {
            _ = JsArray.push(&self.rt.heap, self.arena, argv_arr, self.rt.makeString(a));
        }
        const exec_argv_arr = JsArray.alloc(&self.rt.heap, 2) orelse return false;
        const env_obj = JsObject.alloc(&self.rt.heap, 16) orelse return false;
        var homedir_s: []const u8 = "/home/user";
        var tmpdir_s: []const u8 = "/tmp";
        for (envp) |kv| {
            if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
                const k = kv[0..eq];
                const v = kv[eq + 1 ..];
                _ = self.rt.setPropStr(env_obj, k, self.rt.makeString(v));
                if (std.mem.eql(u8, k, "HOME") or std.mem.eql(u8, k, "USERPROFILE")) homedir_s = v;
                if (std.mem.eql(u8, k, "TMPDIR") or std.mem.eql(u8, k, "TEMP")) tmpdir_s = v;
            }
        }
        self.start_time_ns = self.abi.get_time();
        _ = self.rt.setPropStr(proc_obj, "argv", DynVal.fromGcRef(argv_arr));
        _ = self.rt.setPropStr(proc_obj, "execArgv", DynVal.fromGcRef(exec_argv_arr));
        _ = self.rt.setPropStr(proc_obj, "platform", self.rt.makeString("linux"));
        _ = self.rt.setPropStr(proc_obj, "arch", self.rt.makeString("wasm32"));
        _ = self.rt.setPropStr(proc_obj, "env", DynVal.fromGcRef(env_obj));
        _ = self.rt.setPropStr(proc_obj, "cwd", self.rt.makeNativeFn(NID_PROC_CWD));
        _ = self.rt.setPropStr(proc_obj, "chdir", self.rt.makeNativeFn(NID_PROC_CHDIR));
        _ = self.rt.setPropStr(proc_obj, "exit", self.rt.makeNativeFn(NID_PROC_EXIT));
        _ = self.rt.setPropStr(proc_obj, "stdoutWrite", self.rt.makeNativeFn(NID_PROC_WRITE_STDOUT));
        _ = self.rt.setPropStr(proc_obj, "stderrWrite", self.rt.makeNativeFn(NID_PROC_WRITE_STDERR));
        _ = self.rt.setPropStr(proc_obj, "hrtimeNs", self.rt.makeNativeFn(NID_PROC_HRTIME_NS));
        _ = self.rt.setPropStr(proc_obj, "hrtimeBigInt", self.rt.makeNativeFn(NID_PROC_HRTIME_BIGINT));
        _ = self.rt.setPropStr(proc_obj, "uptime", self.rt.makeNativeFn(NID_PROC_UPTIME));
        _ = self.rt.setPropStr(proc_obj, "isTTY", self.rt.makeNativeFn(NID_PROC_IS_TTY));
        _ = self.rt.setPropStr(proc_obj, "ttySize", self.rt.makeNativeFn(NID_PROC_TTY_SIZE));
        _ = self.rt.setPropStr(proc_obj, "ttySetRawMode", self.rt.makeNativeFn(NID_PROC_TTY_RAW));
        _ = self.rt.setPropStr(proc_obj, "stdinRead", self.rt.makeNativeFn(NID_PROC_STDIN_READ));
        _ = self.rt.setPropStr(proc_obj, "signalWait", self.rt.makeNativeFn(NID_PROC_SIGNAL_WAIT));
        _ = self.rt.setPropStr(proc_obj, "childKill", self.rt.makeNativeFn(NID_PROC_CHILD_KILL));
        _ = self.rt.setPropStr(proc_obj, "childSpawnSync", self.rt.makeNativeFn(NID_PROC_CHILD_SPAWN_SYNC));
        _ = self.rt.setPropStr(proc_obj, "childSpawn", self.rt.makeNativeFn(NID_PROC_CHILD_SPAWN));
        _ = self.rt.setPropStr(proc_obj, "childWait", self.rt.makeNativeFn(NID_PROC_CHILD_WAIT));
        _ = self.rt.setPropStr(proc_obj, "childReadStream", self.rt.makeNativeFn(NID_PROC_CHILD_READ));
        _ = self.rt.setPropStr(proc_obj, "childWriteStream", self.rt.makeNativeFn(NID_PROC_CHILD_WRITE));
        _ = self.rt.setPropStr(proc_obj, "childCloseStdin", self.rt.makeNativeFn(NID_PROC_CHILD_CLOSE_IN));
        _ = self.rt.setPropStr(proc_obj, "inspectPromiseState", self.rt.makeNativeFn(NID_PROC_INSPECT_PROMISE));
        _ = self.rt.setPropStr(root, "process", DynVal.fromGcRef(proc_obj));

        // __rusticated.timers
        const timers_obj = JsObject.alloc(&self.rt.heap, 10) orelse return false;
        _ = self.rt.setPropStr(timers_obj, "scheduleTimer", self.rt.makeNativeFn(NID_TIME_SCHEDULE_TIMER));
        _ = self.rt.setPropStr(timers_obj, "scheduleImmediate", self.rt.makeNativeFn(NID_TIME_SCHEDULE_IMM));
        _ = self.rt.setPropStr(timers_obj, "clearTimer", self.rt.makeNativeFn(NID_TIME_CLEAR_TIMER));
        _ = self.rt.setPropStr(timers_obj, "setRef", self.rt.makeNativeFn(NID_TIME_SET_REF));
        _ = self.rt.setPropStr(timers_obj, "hasRef", self.rt.makeNativeFn(NID_TIME_HAS_REF));
        _ = self.rt.setPropStr(timers_obj, "enqueueNextTick", self.rt.makeNativeFn(NID_TIME_NEXT_TICK));
        _ = self.rt.setPropStr(root, "timers", DynVal.fromGcRef(timers_obj));

        // __rusticated.sys (populated from PAL AbiPlatformInfo when available)
        var pinfo: pal_abi.AbiPlatformInfo = .{};
        const has_pinfo = self.abi.get_platform_info(@ptrCast(&pinfo), @sizeOf(pal_abi.AbiPlatformInfo)) == 0;
        var hostname_s: []const u8 = "mohabbat";
        var os_name_s: []const u8 = "Linux";
        var os_ver_s: []const u8 = "6.0.0";
        var machine_s: []const u8 = "wasm32";
        var total_mem: f64 = 512.0 * 1024.0 * 1024.0;
        var free_mem: f64 = 256.0 * 1024.0 * 1024.0;
        var ver_buf: [32]u8 = undefined;
        if (has_pinfo) {
            const hn = cstrSlice(&pinfo.hostname);
            if (hn.len > 0) hostname_s = hn;
            const hd = cstrSlice(&pinfo.user_home_dir);
            if (hd.len > 0 and std.mem.eql(u8, homedir_s, "/home/user")) homedir_s = hd;
            const td = cstrSlice(&pinfo.temp_dir);
            if (td.len > 0 and std.mem.eql(u8, tmpdir_s, "/tmp")) tmpdir_s = td;
            const on = cstrSlice(&pinfo.os_name);
            if (on.len > 0) os_name_s = on;
            if (pinfo.cpu_type == pal_abi.CPU_TYPE_X86_64) machine_s = "x86_64" else if (pinfo.cpu_type == pal_abi.CPU_TYPE_AARCH64) machine_s = "aarch64";
            var tot: u64 = 0;
            for (pinfo.memory_slots) |slot| {
                if (slot.bytes > 0) tot +|= slot.bytes;
            }
            if (tot > 0) {
                total_mem = @floatFromInt(tot);
                free_mem = total_mem * 0.5;
            }
            if (pinfo.os_version[0] != 0 or pinfo.os_version[1] != 0) {
                var vo: usize = 0;
                const nums = [_]u16{ pinfo.os_version[0], pinfo.os_version[1], pinfo.os_version[2] };
                for (nums, 0..) |nv, ni| {
                    if (ni > 0 and vo < ver_buf.len) {
                        ver_buf[vo] = '.';
                        vo += 1;
                    }
                    var dtmp: [6]u8 = undefined;
                    var dn: usize = 0;
                    var v = nv;
                    if (v == 0) {
                        dtmp[0] = '0';
                        dn = 1;
                    } else {
                        while (v > 0 and dn < dtmp.len) : (v /= 10) {
                            dtmp[dn] = @as(u8, @intCast(v % 10)) + '0';
                            dn += 1;
                        }
                    }
                    while (dn > 0 and vo < ver_buf.len) {
                        dn -= 1;
                        ver_buf[vo] = dtmp[dn];
                        vo += 1;
                    }
                }
                os_ver_s = ver_buf[0..vo];
            }
        }
        const sys_obj = JsObject.alloc(&self.rt.heap, 16) orelse return false;
        _ = self.rt.setPropStr(sys_obj, "platform", self.rt.makeString("linux"));
        _ = self.rt.setPropStr(sys_obj, "arch", self.rt.makeString("wasm32"));
        _ = self.rt.setPropStr(sys_obj, "homedir", self.rt.makeString(homedir_s));
        _ = self.rt.setPropStr(sys_obj, "tmpdir", self.rt.makeString(tmpdir_s));
        _ = self.rt.setPropStr(sys_obj, "hostname", self.rt.makeString(hostname_s));
        _ = self.rt.setPropStr(sys_obj, "osName", self.rt.makeString(os_name_s));
        _ = self.rt.setPropStr(sys_obj, "osVersion", self.rt.makeString(os_ver_s));
        _ = self.rt.setPropStr(sys_obj, "machine", self.rt.makeString(machine_s));
        _ = self.rt.setPropStr(sys_obj, "totalmem", js_runtime.JsRuntime.fromNumber(total_mem));
        _ = self.rt.setPropStr(sys_obj, "freemem", js_runtime.JsRuntime.fromNumber(free_mem));
        _ = self.rt.setPropStr(sys_obj, "eol", self.rt.makeString("\n"));
        _ = self.rt.setPropStr(root, "sys", DynVal.fromGcRef(sys_obj));

        // __rusticated.crypto
        const crypto_obj = JsObject.alloc(&self.rt.heap, 20) orelse return false;
        _ = self.rt.setPropStr(crypto_obj, "randomBytes", self.rt.makeNativeFn(NID_CRYPTO_RANDOM_BYTES));
        _ = self.rt.setPropStr(crypto_obj, "hash", self.rt.makeNativeFn(NID_CRYPTO_HASH));
        _ = self.rt.setPropStr(crypto_obj, "hmac", self.rt.makeNativeFn(NID_CRYPTO_HMAC));
        _ = self.rt.setPropStr(crypto_obj, "pbkdf2", self.rt.makeNativeFn(NID_CRYPTO_PBKDF2));
        _ = self.rt.setPropStr(crypto_obj, "hkdf", self.rt.makeNativeFn(NID_CRYPTO_HKDF));
        _ = self.rt.setPropStr(crypto_obj, "aesGcmEncrypt", self.rt.makeNativeFn(NID_CRYPTO_AES_GCM_ENC));
        _ = self.rt.setPropStr(crypto_obj, "aesGcmDecrypt", self.rt.makeNativeFn(NID_CRYPTO_AES_GCM_DEC));
        _ = self.rt.setPropStr(crypto_obj, "aesCtr", self.rt.makeNativeFn(NID_CRYPTO_AES_CTR));
        _ = self.rt.setPropStr(crypto_obj, "aesCbcEncrypt", self.rt.makeNativeFn(NID_CRYPTO_AES_CBC_ENC));
        _ = self.rt.setPropStr(crypto_obj, "aesCbcDecrypt", self.rt.makeNativeFn(NID_CRYPTO_AES_CBC_DEC));
        _ = self.rt.setPropStr(crypto_obj, "chachaEncrypt", self.rt.makeNativeFn(NID_CRYPTO_CHACHA_ENC));
        _ = self.rt.setPropStr(crypto_obj, "chachaDecrypt", self.rt.makeNativeFn(NID_CRYPTO_CHACHA_DEC));
        _ = self.rt.setPropStr(crypto_obj, "ed25519Keypair", self.rt.makeNativeFn(NID_CRYPTO_ED25519_KEYPAIR));
        _ = self.rt.setPropStr(crypto_obj, "ed25519Sign", self.rt.makeNativeFn(NID_CRYPTO_ED25519_SIGN));
        _ = self.rt.setPropStr(crypto_obj, "ed25519Verify", self.rt.makeNativeFn(NID_CRYPTO_ED25519_VERIFY));
        _ = self.rt.setPropStr(crypto_obj, "timingSafeEqual", self.rt.makeNativeFn(NID_CRYPTO_TIMING_SAFE_EQ));
        _ = self.rt.setPropStr(root, "crypto", DynVal.fromGcRef(crypto_obj));

        // __rusticated.zlib
        const zlib_obj = JsObject.alloc(&self.rt.heap, 10) orelse return false;
        _ = self.rt.setPropStr(zlib_obj, "deflateRaw", self.rt.makeNativeFn(NID_ZLIB_DEFLATE_RAW));
        _ = self.rt.setPropStr(zlib_obj, "inflateRaw", self.rt.makeNativeFn(NID_ZLIB_INFLATE_RAW));
        _ = self.rt.setPropStr(zlib_obj, "deflate", self.rt.makeNativeFn(NID_ZLIB_DEFLATE));
        _ = self.rt.setPropStr(zlib_obj, "inflate", self.rt.makeNativeFn(NID_ZLIB_INFLATE));
        _ = self.rt.setPropStr(zlib_obj, "gzip", self.rt.makeNativeFn(NID_ZLIB_GZIP));
        _ = self.rt.setPropStr(zlib_obj, "gunzip", self.rt.makeNativeFn(NID_ZLIB_GUNZIP));
        _ = self.rt.setPropStr(zlib_obj, "utf8Decode", self.rt.makeNativeFn(NID_ZLIB_UTF8_DECODE));
        _ = self.rt.setPropStr(root, "zlib", DynVal.fromGcRef(zlib_obj));

        // __rusticated.net
        const net_obj = JsObject.alloc(&self.rt.heap, 10) orelse return false;
        _ = self.rt.setPropStr(net_obj, "lookup", self.rt.makeNativeFn(NID_NET_LOOKUP));
        _ = self.rt.setPropStr(net_obj, "connect", self.rt.makeNativeFn(NID_NET_CONNECT));
        _ = self.rt.setPropStr(net_obj, "listen", self.rt.makeNativeFn(NID_NET_LISTEN));
        _ = self.rt.setPropStr(net_obj, "accept", self.rt.makeNativeFn(NID_NET_ACCEPT));
        _ = self.rt.setPropStr(net_obj, "read", self.rt.makeNativeFn(NID_NET_READ));
        _ = self.rt.setPropStr(net_obj, "write", self.rt.makeNativeFn(NID_NET_WRITE));
        _ = self.rt.setPropStr(net_obj, "close", self.rt.makeNativeFn(NID_NET_CLOSE));
        _ = self.rt.setPropStr(net_obj, "port", self.rt.makeNativeFn(NID_NET_PORT));
        _ = self.rt.setPropStr(root, "net", DynVal.fromGcRef(net_obj));

        // __rusticated.tls
        const tls_obj = JsObject.alloc(&self.rt.heap, 8) orelse return false;
        _ = self.rt.setPropStr(tls_obj, "connect", self.rt.makeNativeFn(NID_TLS_CONNECT));
        _ = self.rt.setPropStr(tls_obj, "upgrade", self.rt.makeNativeFn(NID_TLS_UPGRADE));
        _ = self.rt.setPropStr(tls_obj, "accept", self.rt.makeNativeFn(NID_TLS_ACCEPT));
        _ = self.rt.setPropStr(tls_obj, "read", self.rt.makeNativeFn(NID_TLS_READ));
        _ = self.rt.setPropStr(tls_obj, "write", self.rt.makeNativeFn(NID_TLS_WRITE));
        _ = self.rt.setPropStr(tls_obj, "close", self.rt.makeNativeFn(NID_TLS_CLOSE));
        _ = self.rt.setPropStr(root, "tls", DynVal.fromGcRef(tls_obj));

        return self.rt.setGlobal("__rusticated", DynVal.fromGcRef(root));
    }

    fn baseName(path: []const u8) []const u8 {
        var s = path;
        if (std.mem.lastIndexOfAny(u8, s, "/\\")) |idx| s = s[idx + 1 ..];
        if (std.mem.endsWith(u8, s, ".exe")) s = s[0 .. s.len - 4];
        return s;
    }

    /// Parses Node.js / npm / npx CLI arguments, boots `self_hosted.js` +
    /// `node_stdlib.js`, and starts script/eval/npm execution.
    pub fn start(self: *NodeGuest, argv: []const []const u8, envp: []const []const u8) void {
        if (!self.installRusticatedBindings(argv, envp)) {
            self.finishExit(1);
            return;
        }
        const sh_r = self.rt.evalScript(SELF_HOSTED_JS);
        if (sh_r.isErr()) {
            self.writeStream(true, "ddlj: failed to boot self_hosted.js\n");
            self.finishExit(1 + @as(i32, @intFromEnum(sh_r.err)));
            return;
        }
        const boot_r = self.rt.evalScript(NODE_STDLIB_JS);
        if (boot_r.isErr()) {
            self.writeStream(true, "ddlj: failed to boot node_stdlib.js\n");
            if (self.rt.has_exception) {
                var ebuf: arena_mod.PalVec(u8) = .{};
                defer ebuf.deinit(self.arena);
                self.rt.formatValue(self.rt.last_exception, &ebuf);
                _ = ebuf.append(self.arena, '\n');
                self.writeStream(true, ebuf.items);
            }
            self.finishExit(1 + @as(i32, @intFromEnum(boot_r.err)));
            return;
        }
        _ = self.rt.evalScript(ESM_BOOTSTRAP_JS);

        // Check builtin npm / npx invocation
        var npm_mode: ?[]const u8 = null;
        var npm_arg_start: usize = 1;
        if (argv.len > 0) {
            const stem = baseName(argv[0]);
            if (std.mem.eql(u8, stem, "npm")) npm_mode = "npm" else if (std.mem.eql(u8, stem, "npx")) npm_mode = "npx";
        }
        if (npm_mode == null and argv.len > 1) {
            if (std.mem.eql(u8, argv[1], "--mohabbat-npm")) {
                npm_mode = "npm";
                npm_arg_start = 2;
            } else if (std.mem.eql(u8, argv[1], "--mohabbat-npx")) {
                npm_mode = "npx";
                npm_arg_start = 2;
            }
        }
        if (npm_mode) |mode| {
            _ = self.rt.setGlobal("__mohabbatNpmMode", self.rt.makeString(mode));
            const nargv = JsArray.alloc(&self.rt.heap, @intCast(@max(argv.len, 4))) orelse {
                self.finishExit(1);
                return;
            };
            if (npm_arg_start < argv.len) {
                for (argv[npm_arg_start..]) |a| _ = JsArray.push(&self.rt.heap, self.arena, nargv, self.rt.makeString(a));
            }
            _ = self.rt.setGlobal("__mohabbatNpmArgv", DynVal.fromGcRef(nargv));
            self.beginEvalSource(NPM_CLI_JS);
            return;
        }

        // Parse CLI options (skipping argv[0])
        var idx: usize = 1;
        var eval_code: ?[]const u8 = null;
        var script_file: ?[]const u8 = null;

        while (idx < argv.len) : (idx += 1) {
            const arg = argv[idx];
            if (std.mem.eql(u8, arg, "--")) {
                idx += 1;
                if (idx < argv.len) script_file = argv[idx];
                break;
            }
            if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
                self.writeStream(false, VERSION_STR);
                self.finishExit(0);
                return;
            }
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                self.writeStream(false, HELP_STR);
                self.finishExit(0);
                return;
            }
            if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--eval")) {
                if (idx + 1 < argv.len) {
                    idx += 1;
                    eval_code = argv[idx];
                }
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--eval=")) {
                eval_code = arg["--eval=".len..];
                continue;
            }
            if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print")) {
                self.print_result = true;
                if (idx + 1 < argv.len) {
                    idx += 1;
                    eval_code = argv[idx];
                }
                continue;
            }
            if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--check")) {
                self.check_only = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--interactive")) {
                self.repl_mode = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--require")) {
                if (idx + 1 < argv.len) {
                    idx += 1;
                    var pre: arena_mod.PalVec(u8) = .{};
                    defer pre.deinit(self.arena);
                    _ = pre.appendSlice(self.arena, "require('");
                    _ = pre.appendSlice(self.arena, argv[idx]);
                    _ = pre.appendSlice(self.arena, "');");
                    _ = self.rt.evalScript(pre.items);
                }
                continue;
            }
            if (arg.len > 0 and arg[0] == '-') continue;
            script_file = arg;
            break;
        }

        if (eval_code) |code| {
            self.beginEvalSource(code);
            return;
        }
        if (script_file) |sf| {
            self.script_path.clearRetainingCapacity();
            _ = self.script_path.appendSlice(self.arena, sf);
            self.script_ov = .{};
            self.phase = .opening_script;
            self.abi.path_open(&self.script_ov, self.script_path.items.ptr, self.script_path.items.len, 0);
            return;
        }
        if (self.repl_mode or self.isStdinTty()) {
            self.repl_mode = true;
            self.writeStream(false, "Welcome to Node.js v22.0.0-mohabbat.\r\n> ");
            self.script_ov = .{};
            self.phase = .repl_reading;
            self.startStdinRead(&self.script_ov, &self.script_chunk);
            return;
        }
        // Non-TTY piped stdin (e.g. `echo 'console.log(1)' | node`): read script until EOF.
        self.script_src.clearRetainingCapacity();
        self.script_ov = .{};
        self.phase = .reading_stdin_script;
        self.startStdinRead(&self.script_ov, &self.script_chunk);
    }

    fn beginEvalSource(self: *NodeGuest, src: []const u8) void {
        const base_id: u32 = @intCast(self.rt.funcs.items.len);
        var prog: js_parser.JsProgram = .{};
        var comp = js_parser.ProgramCompiler.init(self.arena, &self.rt.atoms, src, &prog, base_id);
        defer comp.deinit();
        const perr = comp.compileProgram();
        if (perr != .none) {
            prog.deinit(self.arena);
            self.writeStream(true, "SyntaxError: failed to compile JavaScript/TypeScript source\n");
            self.finishExit(1);
            return;
        }
        if (self.check_only) {
            prog.deinit(self.arena);
            self.finishExit(0);
            return;
        }
        for (prog.funcs.items) |f| {
            if (!self.rt.funcs.append(self.arena, f)) {
                self.finishExit(1);
                return;
            }
        }
        prog.funcs.deinit(self.arena);

        const entry_f = self.rt.funcs.items[prog.entry_func];
        self.ensureEnvReady();
        self.fiber.deinit(self.arena);
        self.fiber = .{};
        const this_arg = [_]u64{DynVal.fromGcRef(self.rt.global_obj).bits};
        if (self.fiber.pushFrame(self.arena, entry_f, &this_arg, 0, false) != .none) {
            self.finishExit(1);
            return;
        }
        self.fiber_active = true;
        self.repl_eval_active = false;
        self.return_phase = .draining_timers;
        self.phase = .running;
    }

    fn ensureEnvReady(self: *NodeGuest) void {
        self.env = .{
            .arena = self.arena,
            .gc_heap = &self.rt.heap,
            .ic_ctx = &self.rt,
            .host = .{
                .ctx = &self.rt,
                .call_fn = jsHostCallBridge,
            },
            .on_frame_pop_ctx = &self.rt,
            .on_frame_pop_fn = js_runtime.JsRuntime.onFramePop,
        };
    }

    fn jsHostCallBridge(ctx: ?*anyopaque, op_raw: u16, raw_args: []const u64, out_raw: *u64) despatch.HostCallOutcome {
        return @field(js_runtime.JsRuntime, "handleHostCall")(ctx, op_raw, raw_args, out_raw);
    }

    fn finishExit(self: *NodeGuest, code: i32) void {
        self.exit_code = code;
        self.exited = true;
        self.phase = .exited;
    }

    fn encodeSpawnConfig(self: *NodeGuest, rt: *js_runtime.JsRuntime, args: []const DynVal, out_cfg: *arena_mod.PalVec(u8)) void {
        out_cfg.clearRetainingCapacity();
        // program\0
        if (args.len >= 1) rt.formatValue(args[0], out_cfg);
        _ = out_cfg.append(self.arena, 0);
        // args...\0\0
        if (args.len >= 2) {
            if (args[1].asGcRef()) |ar| {
                if (JsArray.isArray(&rt.heap, ar)) {
                    const n = JsArray.length(&rt.heap, ar);
                    for (0..n) |i| {
                        rt.formatValue(JsArray.getElem(&rt.heap, ar, @intCast(i)), out_cfg);
                        _ = out_cfg.append(self.arena, 0);
                    }
                }
            }
        }
        _ = out_cfg.append(self.arena, 0);
        // env K=V\0...\0\0
        if (args.len >= 3) {
            if (args[2].asGcRef()) |er| {
                if (JsObject.isObject(&rt.heap, er)) {
                    if (rt.heap.headerPtr(er)) |hdr| {
                        var keys: arena_mod.PalVec(@import("atom.zig").Atom) = .{};
                        defer keys.deinit(self.arena);
                        _ = rt.shapes.collectAtoms(hdr.shape_or_type, &keys);
                        for (keys.items) |k| {
                            if (JsObject.getOwnProp(&rt.heap, &rt.shapes, er, k)) |v| {
                                if (v.bits == DynVal.undefined_val.bits) continue;
                                if (rt.atoms.slice(k)) |ks| {
                                    _ = out_cfg.appendSlice(self.arena, ks);
                                    _ = out_cfg.append(self.arena, '=');
                                    rt.formatValue(v, out_cfg);
                                    _ = out_cfg.append(self.arena, 0);
                                }
                            }
                        }
                    }
                }
            }
        }
        _ = out_cfg.append(self.arena, 0);
        // [cwd\0]\0
        if (args.len >= 4 and args[3].bits != DynVal.null_val.bits and args[3].bits != DynVal.undefined_val.bits) {
            const before = out_cfg.items.len;
            rt.formatValue(args[3], out_cfg);
            if (out_cfg.items.len > before) _ = out_cfg.append(self.arena, 0);
        }
        _ = out_cfg.append(self.arena, 0);
        // stdio specs: honor optional 5th arg (`'inherit'`, `'pipe'`, `'ignore'`, or 3-element array);
        // default to `null, pipe, pipe`.
        var s0: []const u8 = "null";
        var s1: []const u8 = "pipe";
        var s2: []const u8 = "pipe";
        if (args.len >= 5 and args[4].bits != DynVal.null_val.bits and args[4].bits != DynVal.undefined_val.bits) {
            if (args[4].asGcRef()) |sr| {
                if (JsArray.isArray(&rt.heap, sr)) {
                    const n = JsArray.length(&rt.heap, sr);
                    var tmp: arena_mod.PalVec(u8) = .{};
                    defer tmp.deinit(self.arena);
                    const slots = [_]*[]const u8{ &s0, &s1, &s2 };
                    for (0..@min(n, 3)) |si| {
                        tmp.clearRetainingCapacity();
                        rt.formatValue(JsArray.getElem(&rt.heap, sr, @intCast(si)), &tmp);
                        if (std.mem.eql(u8, tmp.items, "inherit")) {
                            slots[si].* = "inherit";
                        } else if (std.mem.eql(u8, tmp.items, "pipe")) {
                            slots[si].* = "pipe";
                        } else if (std.mem.eql(u8, tmp.items, "ignore") or std.mem.eql(u8, tmp.items, "null")) {
                            slots[si].* = "null";
                        }
                    }
                } else {
                    var tmp: arena_mod.PalVec(u8) = .{};
                    defer tmp.deinit(self.arena);
                    rt.formatValue(args[4], &tmp);
                    if (std.mem.eql(u8, tmp.items, "inherit")) {
                        s0 = "inherit";
                        s1 = "inherit";
                        s2 = "inherit";
                    } else if (std.mem.eql(u8, tmp.items, "pipe")) {
                        s0 = "pipe";
                        s1 = "pipe";
                        s2 = "pipe";
                    } else if (std.mem.eql(u8, tmp.items, "ignore")) {
                        s0 = "null";
                        s1 = "null";
                        s2 = "null";
                    }
                }
            }
        }
        _ = out_cfg.appendSlice(self.arena, s0);
        _ = out_cfg.append(self.arena, 0);
        _ = out_cfg.appendSlice(self.arena, s1);
        _ = out_cfg.append(self.arena, 0);
        _ = out_cfg.appendSlice(self.arena, s2);
        _ = out_cfg.appendSlice(self.arena, "\x00\x00");
    }

    fn decodeDirEntries(self: *NodeGuest, raw: []const u8, with_types: bool, arr: GcRef) void {
        // PAL `dir_read` wire format across all hosts (Windows, Unix, WASM):
        // [1 byte kind][N bytes UTF-8 name][0 terminator]
        var off: usize = 0;
        while (off < raw.len) {
            const kind_b = raw[off];
            off += 1;
            const nul = std.mem.indexOfScalarPos(u8, raw, off, 0) orelse raw.len;
            const name = raw[off..nul];
            off = if (nul < raw.len) nul + 1 else raw.len;
            if (name.len > 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                if (with_types) {
                    if (JsObject.alloc(&self.rt.heap, 4)) |de| {
                        _ = self.rt.setPropStr(de, "name", self.rt.makeString(name));
                        _ = self.rt.setPropStr(de, "_kind", DynVal.fromInt32(kind_b));
                        _ = JsArray.push(&self.rt.heap, self.arena, arr, DynVal.fromGcRef(de));
                    }
                } else {
                    _ = JsArray.push(&self.rt.heap, self.arena, arr, self.rt.makeString(name));
                }
            }
        }
    }

    fn pollPendingIo(self: *NodeGuest) bool {
        if (self.pending_io.kind == .none or self.pending_io.completed) return true;
        const ov_ptr: *const pal_abi.Overlapped = if (self.pending_io.kind == .child_spawn_sync) &self.pending_io.spawn_ov.header else &self.pending_io.ov;
        const flags = @atomicLoad(u32, &ov_ptr.flags, .acquire);
        if ((flags & pal_abi.FLAG_COMPLETED) == 0) return false;

        switch (self.pending_io.kind) {
            .read_file_open => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.file_h = self.pending_io.ov.result_ext;
                self.pending_io.data_buf.clearRetainingCapacity();
                self.pending_io.ov = .{};
                self.pending_io.kind = .read_file_read;
                self.abi.read(&self.pending_io.ov, self.pending_io.file_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                return self.pollPendingIo();
            },
            .read_file_read => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.abi.handle_close(self.pending_io.file_h);
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                const n: usize = @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len));
                if (n > 0) {
                    _ = self.pending_io.data_buf.appendSlice(self.arena, self.pending_io.chunk[0..n]);
                    self.pending_io.ov = .{};
                    self.abi.read(&self.pending_io.ov, self.pending_io.file_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.abi.handle_close(self.pending_io.file_h);
                self.pending_io.result_val = self.makeUint8Array(self.pending_io.data_buf.items);
                self.pending_io.completed = true;
                return true;
            },
            .write_file_open => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.file_h = self.pending_io.ov.result_ext;
                self.pending_io.write_off = 0;
                if (self.pending_io.data_buf.items.len == 0) {
                    self.abi.handle_close(self.pending_io.file_h);
                    self.pending_io.result_val = DynVal.undefined_val;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .write_file_write;
                self.abi.write(&self.pending_io.ov, self.pending_io.file_h, self.pending_io.data_buf.items.ptr, self.pending_io.data_buf.items.len);
                return self.pollPendingIo();
            },
            .write_file_write => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.abi.handle_close(self.pending_io.file_h);
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                const n: usize = @intCast(self.pending_io.ov.result_ext);
                self.pending_io.write_off += n;
                if (n > 0 and self.pending_io.write_off < self.pending_io.data_buf.items.len) {
                    const rem = self.pending_io.data_buf.items[self.pending_io.write_off..];
                    self.pending_io.ov = .{};
                    self.abi.write(&self.pending_io.ov, self.pending_io.file_h, rem.ptr, rem.len);
                    return self.pollPendingIo();
                }
                self.abi.handle_close(self.pending_io.file_h);
                self.pending_io.result_val = DynVal.undefined_val;
                self.pending_io.completed = true;
                return true;
            },
            .exists_stat => {
                self.pending_io.result_val = DynVal.fromBool(self.pending_io.ov.@"error" == 0);
                self.pending_io.completed = true;
                return true;
            },
            .mkdir_op, .unlink_op, .rmdir_op, .rename_op, .ftruncate_fd_op, .symlink_op, .chmod_op, .link_op, .utimes_op => {
                self.pending_io.last_errno = self.pending_io.ov.@"error";
                self.pending_io.failed = (self.pending_io.ov.@"error" != 0);
                self.pending_io.result_val = DynVal.undefined_val;
                self.pending_io.completed = true;
                return true;
            },
            .readlink_op => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                const n: usize = @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len));
                self.pending_io.result_val = self.rt.makeString(self.pending_io.chunk[0..n]);
                self.pending_io.completed = true;
                return true;
            },
            .open_fd_op => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                const host_h = self.pending_io.ov.result_ext;
                const fd_idx = self.allocFdSlot(host_h, self.pending_io.path_buf.items) orelse {
                    self.abi.handle_close(host_h);
                    self.pending_io.last_errno = pal_abi.ERROR_NOMEM;
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                };
                self.pending_io.result_val = DynVal.fromInt32(@intCast(fd_idx));
                self.pending_io.completed = true;
                return true;
            },
            .read_fd_op => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                const n: usize = @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len));
                self.pending_io.result_val = self.makeUint8Array(self.pending_io.chunk[0..n]);
                self.pending_io.completed = true;
                return true;
            },
            .write_fd_op => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.result_val = DynVal.fromInt32(@intCast(self.pending_io.ov.result_ext));
                self.pending_io.completed = true;
                return true;
            },
            .stat_op, .fstat_fd_op => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.result_val = self.makeStatObj(&self.pending_io.stat_out);
                self.pending_io.completed = true;
                return true;
            },
            .readdir_open => {
                if (self.pending_io.ov.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.ov.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.file_h = self.pending_io.ov.result_ext;
                self.pending_io.data_buf.clearRetainingCapacity();
                self.pending_io.ov = .{};
                self.pending_io.kind = .readdir_read;
                self.abi.dir_read(&self.pending_io.ov, self.pending_io.file_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                return self.pollPendingIo();
            },
            .readdir_read => {
                if (self.pending_io.ov.@"error" == 0) {
                    const n: usize = @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len));
                    if (n > 0) {
                        _ = self.pending_io.data_buf.appendSlice(self.arena, self.pending_io.chunk[0..n]);
                        self.pending_io.ov = .{};
                        self.abi.dir_read(&self.pending_io.ov, self.pending_io.file_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                        return self.pollPendingIo();
                    }
                }
                const arr = JsArray.alloc(&self.rt.heap, 8) orelse {
                    self.abi.handle_close(self.pending_io.file_h);
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                };
                self.decodeDirEntries(self.pending_io.data_buf.items, self.pending_io.with_types, arr);
                self.abi.handle_close(self.pending_io.file_h);
                self.pending_io.result_val = DynVal.fromGcRef(arr);
                self.pending_io.completed = true;
                return true;
            },
            .child_spawn_sync => {
                if (self.pending_io.spawn_ov.header.@"error" != 0) {
                    self.pending_io.last_errno = self.pending_io.spawn_ov.header.@"error";
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                }
                self.pending_io.file_h = self.pending_io.spawn_ov.child_handle;
                self.pending_io.child_in_h = self.pending_io.spawn_ov.in_handle;
                self.pending_io.child_out_h = self.pending_io.spawn_ov.out_handle;
                self.pending_io.child_err_h = self.pending_io.spawn_ov.err_handle;
                self.pending_io.data_buf.clearRetainingCapacity();
                self.pending_io.err_buf.clearRetainingCapacity();
                if (self.pending_io.child_in_h != 0) {
                    if (self.pending_io.in_buf.items.len > 0) {
                        self.pending_io.write_off = 0;
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .child_sync_write_in;
                        self.abi.write(&self.pending_io.ov, self.pending_io.child_in_h, self.pending_io.in_buf.items.ptr, self.pending_io.in_buf.items.len);
                        return self.pollPendingIo();
                    }
                    self.abi.handle_close(self.pending_io.child_in_h);
                    self.pending_io.child_in_h = 0;
                }
                if (self.pending_io.child_out_h != 0) {
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .child_sync_read_out;
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_out_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                if (self.pending_io.child_err_h != 0) {
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .child_sync_read_err;
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_err_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .child_sync_wait;
                self.abi.process_wait(&self.pending_io.ov, self.pending_io.file_h);
                return self.pollPendingIo();
            },
            .child_sync_write_in => {
                if (self.pending_io.ov.@"error" == 0) {
                    const n: usize = @intCast(self.pending_io.ov.result_ext);
                    self.pending_io.write_off += n;
                    if (n > 0 and self.pending_io.write_off < self.pending_io.in_buf.items.len) {
                        const rem = self.pending_io.in_buf.items[self.pending_io.write_off..];
                        self.pending_io.ov = .{};
                        self.abi.write(&self.pending_io.ov, self.pending_io.child_in_h, rem.ptr, rem.len);
                        return self.pollPendingIo();
                    }
                }
                if (self.pending_io.child_in_h != 0) {
                    self.abi.handle_close(self.pending_io.child_in_h);
                    self.pending_io.child_in_h = 0;
                }
                self.pending_io.in_buf.clearRetainingCapacity();
                if (self.pending_io.child_out_h != 0) {
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .child_sync_read_out;
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_out_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                if (self.pending_io.child_err_h != 0) {
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .child_sync_read_err;
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_err_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .child_sync_wait;
                self.abi.process_wait(&self.pending_io.ov, self.pending_io.file_h);
                return self.pollPendingIo();
            },
            .child_sync_read_out => {
                const n: usize = if (self.pending_io.ov.@"error" == 0) @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len)) else 0;
                if (n > 0) {
                    _ = self.pending_io.data_buf.appendSlice(self.arena, self.pending_io.chunk[0..n]);
                    self.pending_io.ov = .{};
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_out_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.abi.handle_close(self.pending_io.child_out_h);
                self.pending_io.child_out_h = 0;
                if (self.pending_io.child_err_h != 0) {
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .child_sync_read_err;
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_err_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .child_sync_wait;
                self.abi.process_wait(&self.pending_io.ov, self.pending_io.file_h);
                return self.pollPendingIo();
            },
            .child_sync_read_err => {
                const n: usize = if (self.pending_io.ov.@"error" == 0) @intCast(@min(self.pending_io.ov.result_ext, self.pending_io.chunk.len)) else 0;
                if (n > 0) {
                    _ = self.pending_io.err_buf.appendSlice(self.arena, self.pending_io.chunk[0..n]);
                    self.pending_io.ov = .{};
                    self.abi.read(&self.pending_io.ov, self.pending_io.child_err_h, &self.pending_io.chunk, self.pending_io.chunk.len);
                    return self.pollPendingIo();
                }
                self.abi.handle_close(self.pending_io.child_err_h);
                self.pending_io.child_err_h = 0;
                self.pending_io.ov = .{};
                self.pending_io.kind = .child_sync_wait;
                self.abi.process_wait(&self.pending_io.ov, self.pending_io.file_h);
                return self.pollPendingIo();
            },
            .child_sync_wait => {
                const status: i32 = @bitCast(@as(u32, @truncate(self.pending_io.ov.result_ext)));
                self.abi.handle_close(self.pending_io.file_h);
                const obj = JsObject.alloc(&self.rt.heap, 4) orelse {
                    self.pending_io.failed = true;
                    self.pending_io.completed = true;
                    return true;
                };
                _ = self.rt.setPropStr(obj, "status", DynVal.fromInt32(status));
                _ = self.rt.setPropStr(obj, "stdout", self.makeUint8Array(self.pending_io.data_buf.items));
                _ = self.rt.setPropStr(obj, "stderr", self.makeUint8Array(self.pending_io.err_buf.items));
                self.pending_io.result_val = DynVal.fromGcRef(obj);
                self.pending_io.completed = true;
                return true;
            },
            .none => return true,
        }
    }

    fn pollAsyncOps(self: *NodeGuest) bool {
        if (self.async_ops.items.len == 0) return false;
        var any_progressed = false;
        var i: usize = 0;
        while (i < self.async_ops.items.len) {
            const op = self.async_ops.items[i];
            if (op.cancelled) {
                self.releaseAsyncOp(op);
                self.async_ops.items[i] = self.async_ops.items[self.async_ops.items.len - 1];
                self.async_ops.items.len -= 1;
                continue;
            }
            const ov_ptr: *const pal_abi.Overlapped = if (op.kind == .child_spawn) &op.spawn_ov.header else &op.ov;
            const flags = @atomicLoad(u32, &ov_ptr.flags, .acquire);
            if ((flags & pal_abi.FLAG_COMPLETED) == 0) {
                i += 1;
                continue;
            }
            any_progressed = true;
            var done = true;
            switch (op.kind) {
                .fs_read_file_open => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "open", op.path_buf.items));
                    } else {
                        op.file_h = op.ov.result_ext;
                        op.data_buf.clearRetainingCapacity();
                        op.ov = .{};
                        op.kind = .fs_read_file_read;
                        self.abi.read(&op.ov, op.file_h, &op.chunk, op.chunk.len);
                        done = false;
                    }
                },
                .fs_read_file_read => {
                    if (op.ov.@"error" != 0) {
                        self.abi.handle_close(op.file_h);
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "read", op.path_buf.items));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        if (n > 0) {
                            _ = op.data_buf.appendSlice(self.arena, op.chunk[0..n]);
                            op.ov = .{};
                            self.abi.read(&op.ov, op.file_h, &op.chunk, op.chunk.len);
                            done = false;
                        } else {
                            self.abi.handle_close(op.file_h);
                            self.settlePromise(op.promise_ref, true, self.makeUint8Array(op.data_buf.items));
                        }
                    }
                },
                .fs_write_file_open => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "open", op.path_buf.items));
                    } else {
                        op.file_h = op.ov.result_ext;
                        op.write_off = 0;
                        if (op.data_buf.items.len == 0) {
                            self.abi.handle_close(op.file_h);
                            self.settlePromise(op.promise_ref, true, DynVal.undefined_val);
                        } else {
                            op.ov = .{};
                            op.kind = .fs_write_file_write;
                            self.abi.write(&op.ov, op.file_h, op.data_buf.items.ptr, op.data_buf.items.len);
                            done = false;
                        }
                    }
                },
                .fs_write_file_write => {
                    if (op.ov.@"error" != 0) {
                        self.abi.handle_close(op.file_h);
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "write", op.path_buf.items));
                    } else {
                        const n: usize = @intCast(op.ov.result_ext);
                        op.write_off += n;
                        if (n > 0 and op.write_off < op.data_buf.items.len) {
                            const rem = op.data_buf.items[op.write_off..];
                            op.ov = .{};
                            self.abi.write(&op.ov, op.file_h, rem.ptr, rem.len);
                            done = false;
                        } else {
                            self.abi.handle_close(op.file_h);
                            self.settlePromise(op.promise_ref, true, DynVal.undefined_val);
                        }
                    }
                },
                .fs_stat => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "stat", op.path_buf.items));
                    } else {
                        self.settlePromise(op.promise_ref, true, self.makeStatObj(&op.stat_out));
                    }
                },
                .fs_readdir_open => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "scandir", op.path_buf.items));
                    } else {
                        op.file_h = op.ov.result_ext;
                        op.data_buf.clearRetainingCapacity();
                        op.ov = .{};
                        op.kind = .fs_readdir_read;
                        self.abi.dir_read(&op.ov, op.file_h, &op.chunk, op.chunk.len);
                        done = false;
                    }
                },
                .fs_readdir_read => {
                    if (op.ov.@"error" == 0) {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        if (n > 0) {
                            _ = op.data_buf.appendSlice(self.arena, op.chunk[0..n]);
                            op.ov = .{};
                            self.abi.dir_read(&op.ov, op.file_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                    if (done) {
                        const arr = JsArray.alloc(&self.rt.heap, 8) orelse GcRef.null_ref;
                        if (!arr.isNull()) {
                            self.decodeDirEntries(op.data_buf.items, op.with_types, arr);
                        }
                        self.abi.handle_close(op.file_h);
                        self.settlePromise(op.promise_ref, true, DynVal.fromGcRef(arr));
                    }
                },
                .fs_void => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "fs", op.path_buf.items));
                    } else if (op.is_mkdtemp) {
                        self.settlePromise(op.promise_ref, true, self.rt.makeString(op.path_buf.items));
                    } else {
                        self.settlePromise(op.promise_ref, true, DynVal.undefined_val);
                    }
                },
                .fs_readlink => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "readlink", op.path_buf.items));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        self.settlePromise(op.promise_ref, true, self.rt.makeString(op.chunk[0..n]));
                    }
                },
                .fs_open => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "open", op.path_buf.items));
                    } else {
                        const host_h = op.ov.result_ext;
                        if (self.allocFdSlot(host_h, op.path_buf.items)) |fd_idx| {
                            self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(fd_idx)));
                        } else {
                            self.abi.handle_close(host_h);
                            self.settlePromise(op.promise_ref, false, self.makeSystemError(pal_abi.ERROR_NOMEM, "open", op.path_buf.items));
                        }
                    }
                },
                .fs_read_fd, .net_read, .stdin_read => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "read", ""));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        self.settlePromise(op.promise_ref, true, self.makeUint8Array(op.chunk[0..n]));
                    }
                },
                .fs_write_fd, .net_write => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "write", ""));
                    } else {
                        self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(op.ov.result_ext)));
                    }
                },
                .fs_watch_read => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "watch", ""));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        const arr = JsArray.alloc(&self.rt.heap, 4) orelse GcRef.null_ref;
                        if (!arr.isNull()) {
                            var off: usize = 0;
                            while (off + 16 <= n) {
                                const ev_mask = std.mem.readInt(u32, op.chunk[off..][0..4], .little);
                                const plen = std.mem.readInt(u32, op.chunk[off + 8 ..][0..4], .little);
                                if (off + 16 + plen > n) break;
                                const fname = op.chunk[off + 16 .. off + 16 + plen];
                                off += (16 + plen + 3) & ~@as(usize, 3);
                                const is_rename = (ev_mask & (pal_abi.WATCH_EVENT_CREATE | pal_abi.WATCH_EVENT_REMOVE | pal_abi.WATCH_EVENT_RENAME_FROM | pal_abi.WATCH_EVENT_RENAME_TO)) != 0;
                                if (JsObject.alloc(&self.rt.heap, 4)) |eo| {
                                    _ = self.rt.setPropStr(eo, "eventType", self.rt.makeString(if (is_rename) "rename" else "change"));
                                    _ = self.rt.setPropStr(eo, "filename", self.rt.makeString(fname));
                                    _ = JsArray.push(&self.rt.heap, self.arena, arr, DynVal.fromGcRef(eo));
                                }
                            }
                        }
                        self.settlePromise(op.promise_ref, true, DynVal.fromGcRef(arr));
                    }
                },
                .net_lookup => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ENOTFOUND: lookup failed"));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        const arr = JsArray.alloc(&self.rt.heap, 4) orelse GcRef.null_ref;
                        var it = std.mem.splitScalar(u8, op.chunk[0..n], '\n');
                        while (it.next()) |line| {
                            const tr = std.mem.trim(u8, line, " \r\t");
                            if (tr.len > 0) _ = JsArray.push(&self.rt.heap, self.arena, arr, self.rt.makeString(tr));
                        }
                        self.settlePromise(op.promise_ref, true, DynVal.fromGcRef(arr));
                    }
                },
                .net_open, .net_accept => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "net", op.path_buf.items));
                    } else {
                        const host_h = op.ov.result_ext;
                        const bound_port: u32 = if (op.kind == .net_open) @truncate(op.ov.continued) else 0;
                        if (self.allocSocketSlot(host_h, bound_port)) |sid| {
                            self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(sid)));
                        } else {
                            self.abi.handle_close(host_h);
                            self.settlePromise(op.promise_ref, false, self.makePlainError("EMFILE: too many open sockets"));
                        }
                    }
                },
                .signal_wait => {
                    self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(op.ov.result_ext)));
                },
                .child_spawn => {
                    if (op.spawn_ov.header.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.spawn_ov.header.@"error", "spawn", ""));
                    } else {
                        if (self.allocChildSlot(.{
                            .child_h = op.spawn_ov.child_handle,
                            .in_h = op.spawn_ov.in_handle,
                            .out_h = op.spawn_ov.out_handle,
                            .err_h = op.spawn_ov.err_handle,
                            .exited = false,
                        })) |cid| {
                            const info = JsObject.alloc(&self.rt.heap, 4) orelse GcRef.null_ref;
                            _ = self.rt.setPropStr(info, "id", DynVal.fromInt32(@intCast(cid)));
                            _ = self.rt.setPropStr(info, "hasIn", DynVal.fromBool(op.spawn_ov.in_handle != 0));
                            _ = self.rt.setPropStr(info, "hasOut", DynVal.fromBool(op.spawn_ov.out_handle != 0));
                            _ = self.rt.setPropStr(info, "hasErr", DynVal.fromBool(op.spawn_ov.err_handle != 0));
                            self.settlePromise(op.promise_ref, true, DynVal.fromGcRef(info));
                        } else {
                            self.abi.handle_close(op.spawn_ov.child_handle);
                            self.settlePromise(op.promise_ref, false, self.makePlainError("too many child processes"));
                        }
                    }
                },
                .child_wait => {
                    const status: i32 = @bitCast(@as(u32, @truncate(op.ov.result_ext)));
                    if (self.getChildSlot(op.sock_id)) |c| {
                        if (c.child_h != 0) {
                            self.abi.handle_close(c.child_h);
                            c.child_h = 0;
                        }
                        if (c.in_h != 0) {
                            self.abi.handle_close(c.in_h);
                            c.in_h = 0;
                        }
                        c.exited = true;
                        if (c.out_h == 0 and c.err_h == 0) c.* = .{};
                    }
                    self.settlePromise(op.promise_ref, true, DynVal.fromInt32(status));
                },
                .child_read => {
                    const n: usize = if (op.ov.@"error" == 0) @intCast(@min(op.ov.result_ext, op.chunk.len)) else 0;
                    if (n == 0) {
                        if (self.getChildSlot(op.sock_id)) |c| {
                            if (op.with_types) {
                                if (c.err_h != 0) {
                                    self.abi.handle_close(c.err_h);
                                    c.err_h = 0;
                                }
                            } else {
                                if (c.out_h != 0) {
                                    self.abi.handle_close(c.out_h);
                                    c.out_h = 0;
                                }
                            }
                            if (c.exited and c.out_h == 0 and c.err_h == 0) c.* = .{};
                        }
                    }
                    self.settlePromise(op.promise_ref, true, self.makeUint8Array(op.chunk[0..n]));
                },
                .child_write => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(op.ov.@"error", "write", ""));
                    } else {
                        const n: usize = @intCast(op.ov.result_ext);
                        op.write_off += n;
                        const in_h: u64 = if (self.getChildSlot(op.sock_id)) |c| c.in_h else 0;
                        if (n > 0 and op.write_off < op.data_buf.items.len and in_h != 0) {
                            const rem = op.data_buf.items[op.write_off..];
                            op.ov = .{};
                            self.abi.write(&op.ov, in_h, rem.ptr, rem.len);
                            done = false;
                        } else {
                            self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(op.write_off)));
                        }
                    }
                },
                .tls_tcp_connect => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makeSystemError(if (op.ov.@"error" != 0) op.ov.@"error" else pal_abi.ERROR_CONNREFUSED, "connect", op.path_buf.items));
                    } else {
                        tc.?.sock_h = op.ov.result_ext;
                        var rand64: [64]u8 = undefined;
                        self.abi.get_random(&rand64, rand64.len);
                        if (!tc.?.startHandshake(self.arena, tc.?.sni.items, rand64)) {
                            self.settlePromise(op.promise_ref, false, self.makePlainError("TLS ClientHello failed"));
                        } else {
                            op.data_buf.clearRetainingCapacity();
                            _ = op.data_buf.appendSlice(self.arena, tc.?.tx_out.items);
                            tc.?.tx_out.clearRetainingCapacity();
                            op.write_off = 0;
                            op.ov = .{};
                            op.kind = .tls_hs_write;
                            self.abi.write(&op.ov, tc.?.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                            done = false;
                        }
                    }
                },
                .tls_hs_write => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS write failed"));
                    } else {
                        op.write_off += @intCast(op.ov.result_ext);
                        if (op.write_off < op.data_buf.items.len and op.ov.result_ext > 0) {
                            const rem = op.data_buf.items[op.write_off..];
                            op.ov = .{};
                            self.abi.write(&op.ov, tc.?.sock_h, rem.ptr, rem.len);
                            done = false;
                        } else {
                            op.ov = .{};
                            op.kind = .tls_hs_read;
                            self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                },
                .tls_hs_read => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or op.ov.result_ext == 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS handshake EOF"));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        if (!tc.?.feedCiphertext(self.arena, op.chunk[0..n])) {
                            self.settlePromise(op.promise_ref, false, self.makePlainError("TLS handshake error"));
                        } else if (tc.?.state == .need_cert_verify) {
                            op.ov = .{};
                            op.kind = .tls_cert_verify;
                            self.abi.net_cert_verify(&op.ov, tc.?.sni.items.ptr, tc.?.sni.items.len, tc.?.cert_chain_encoded.items.ptr, tc.?.cert_chain_encoded.items.len);
                            done = false;
                        } else if (tc.?.state == .established) {
                            op.data_buf.clearRetainingCapacity();
                            _ = op.data_buf.appendSlice(self.arena, tc.?.tx_out.items);
                            tc.?.tx_out.clearRetainingCapacity();
                            op.write_off = 0;
                            op.ov = .{};
                            op.kind = .tls_fin_write;
                            self.abi.write(&op.ov, tc.?.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                            done = false;
                        } else {
                            op.ov = .{};
                            self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                },
                .tls_cert_verify => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("UNABLE_TO_VERIFY_LEAF_SIGNATURE"));
                    } else {
                        tc.?.state = .established;
                        op.data_buf.clearRetainingCapacity();
                        _ = op.data_buf.appendSlice(self.arena, tc.?.tx_out.items);
                        tc.?.tx_out.clearRetainingCapacity();
                        op.write_off = 0;
                        op.ov = .{};
                        op.kind = .tls_fin_write;
                        self.abi.write(&op.ov, tc.?.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                        done = false;
                    }
                },
                .tls_fin_write => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS finished write failed"));
                    } else {
                        self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(op.sock_id)));
                    }
                },
                .tls_read => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("EBADF: tls closed"));
                    } else if (op.ov.@"error" != 0 or op.ov.result_ext == 0) {
                        self.settlePromise(op.promise_ref, true, self.makeUint8Array(""));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        _ = tc.?.feedCiphertext(self.arena, op.chunk[0..n]);
                        if (tc.?.rx_plain.items.len > 0 or tc.?.state == .closed or tc.?.state == .failed) {
                            const out_v = self.makeUint8Array(tc.?.rx_plain.items);
                            tc.?.rx_plain.clearRetainingCapacity();
                            self.settlePromise(op.promise_ref, true, out_v);
                        } else {
                            op.ov = .{};
                            self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                },
                .tls_write => {
                    if (op.ov.@"error" != 0) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("EPIPE: TLS write failed"));
                    } else {
                        self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(op.write_off)));
                    }
                },
                .tls_srv_read_ch => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or op.ov.result_ext == 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS server ClientHello EOF"));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        if (!tc.?.feedCiphertext(self.arena, op.chunk[0..n])) {
                            self.settlePromise(op.promise_ref, false, self.makePlainError("TLS server handshake error"));
                        } else if (tc.?.state == .wait_client_finished) {
                            op.data_buf.clearRetainingCapacity();
                            _ = op.data_buf.appendSlice(self.arena, tc.?.tx_out.items);
                            tc.?.tx_out.clearRetainingCapacity();
                            op.ov = .{};
                            op.kind = .tls_srv_write_flight;
                            self.abi.write(&op.ov, tc.?.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                            done = false;
                        } else {
                            op.ov = .{};
                            self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                },
                .tls_srv_write_flight => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS server flight write failed"));
                    } else {
                        op.ov = .{};
                        op.kind = .tls_srv_read_fin;
                        self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                        done = false;
                    }
                },
                .tls_srv_read_fin => {
                    const tid = op.sock_id;
                    const tc = self.getTlsConn(tid);
                    if (op.ov.@"error" != 0 or op.ov.result_ext == 0 or tc == null) {
                        self.settlePromise(op.promise_ref, false, self.makePlainError("ECONNRESET: TLS server Finished EOF"));
                    } else {
                        const n: usize = @intCast(@min(op.ov.result_ext, op.chunk.len));
                        if (!tc.?.feedCiphertext(self.arena, op.chunk[0..n])) {
                            self.settlePromise(op.promise_ref, false, self.makePlainError("TLS server Finished verify failed"));
                        } else if (tc.?.state == .established) {
                            self.settlePromise(op.promise_ref, true, DynVal.fromInt32(@intCast(tid)));
                        } else {
                            op.ov = .{};
                            self.abi.read(&op.ov, tc.?.sock_h, &op.chunk, op.chunk.len);
                            done = false;
                        }
                    }
                },
            }
            if (done) {
                self.releaseAsyncOp(op);
                self.async_ops.items[i] = self.async_ops.items[self.async_ops.items.len - 1];
                self.async_ops.items.len -= 1;
            } else {
                i += 1;
            }
        }
        return any_progressed;
    }

    fn allocAsyncOp(self: *NodeGuest, kind: AsyncOpKind) ?*PendingAsyncOp {
        const p_ref = JsPromise.alloc(&self.rt.heap) orelse return null;
        const op = if (self.free_async_ops) |f| blk: {
            self.free_async_ops = f.next_free;
            break :blk f;
        } else blk: {
            const created = self.arena.create(PendingAsyncOp) orelse return null;
            created.path_buf = .{};
            created.path2_buf = .{};
            created.data_buf = .{};
            break :blk created;
        };
        // Reset only headers and metadata — never zero the 16 KiB `chunk` or free `PalVec` capacity.
        op.next_free = null;
        op.kind = kind;
        op.promise_ref = p_ref;
        op.ov = .{};
        op.spawn_ov = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        op.file_h = 0;
        op.path_buf.clearRetainingCapacity();
        op.path2_buf.clearRetainingCapacity();
        op.data_buf.clearRetainingCapacity();
        op.stat_out = .{};
        op.write_off = 0;
        op.with_types = false;
        op.is_mkdtemp = false;
        op.sock_id = 0;
        op.cancelled = false;
        if (!self.async_ops.append(self.arena, op)) {
            self.releaseAsyncOp(op);
            return null;
        }
        return op;
    }

    fn beginInvokeOnFiber(self: *NodeGuest, cb: DynVal, args: []const DynVal, return_phase: GuestPhase, out_sync: ?*DynVal) bool {
        self.ensureEnvReady();
        self.fiber.deinit(self.arena);
        self.fiber = .{};
        self.rt.active_fiber = &self.fiber;
        self.rt.active_env = &self.env;
        self.rt.allow_stackless_push = true;
        defer self.rt.allow_stackless_push = false;
        var out_v: DynVal = DynVal.undefined_val;
        const st = self.rt.pushCallableOnFiber(&self.fiber, cb, DynVal.undefined_val, args, &out_v);
        if (st == .pushed_frame or st == .suspend_fiber) {
            self.fiber_active = true;
            self.repl_eval_active = false;
            self.return_phase = return_phase;
            self.phase = .running;
            return true;
        }
        if (out_sync) |p| p.* = out_v;
        return false;
    }

    fn invokeWithArgsArr(self: *NodeGuest, cb: DynVal, args_arr: DynVal) void {
        var unpacked: [16]DynVal = undefined;
        var ulen: usize = 0;
        if (args_arr.asGcRef()) |ar| {
            if (JsArray.isArray(&self.rt.heap, ar)) {
                const n = @min(JsArray.length(&self.rt.heap, ar), unpacked.len);
                for (0..n) |i| unpacked[i] = JsArray.getElem(&self.rt.heap, ar, @intCast(i));
                ulen = n;
            }
        }
        _ = self.beginInvokeOnFiber(cb, unpacked[0..ulen], .draining_timers, null);
    }

    fn handleNativeCall(
        ctx: ?*anyopaque,
        rt: *js_runtime.JsRuntime,
        nid: u32,
        _: DynVal,
        args: []const DynVal,
        out_val: *DynVal,
    ) despatch.HostCallOutcome {
        const self: *NodeGuest = @ptrCast(@alignCast(ctx.?));

        // If resuming from a suspended sync-over-async PAL I/O op, harvest its result!
        if (self.pending_io.kind != .none and self.pending_io.completed) {
            const failed = self.pending_io.failed;
            const err_code = self.pending_io.last_errno;
            const res = self.pending_io.result_val;
            self.pending_io.kind = .none;
            self.pending_io.completed = false;
            self.pending_io.failed = false;
            if (failed) {
                return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "io", self.pending_io.path_buf.items));
            }
            out_val.* = res;
            return .completed;
        }

        // Generic Overlapped-backed builtins (`nid >= NID_OVERLAPPED_BASE`):
        // zero per-builtin state machines — suspend & resume automatically on `FLAG_COMPLETED`!
        if (nid >= NID_OVERLAPPED_BASE) {
            const idx = nid - NID_OVERLAPPED_BASE;
            if (idx >= self.ov_builtins.items.len) return .trap;
            const entry = self.ov_builtins.items[idx];
            const w = self.acquireOvWait() orelse return .trap;
            entry.call_fn(entry.ctx, rt, entry.op_id, args, &w.ov, &w.out_buf, w.out_buf.len, &w.result_kind);

            if (entry.is_async) {
                const pref = JsPromise.alloc(&rt.heap) orelse {
                    self.releaseOvWait(w);
                    return .trap;
                };
                if ((@atomicLoad(u32, &w.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                    const failed = (w.ov.@"error" != 0);
                    const val = if (failed) self.makeSystemError(w.ov.@"error", "overlapped", "") else self.decodeOverlappedResult(w);
                    self.releaseOvWait(w);
                    self.settlePromise(pref, !failed, val);
                } else {
                    w.promise_ref = pref;
                    if (!self.ov_waits.append(self.arena, w)) {
                        self.releaseOvWait(w);
                        return .trap;
                    }
                }
                out_val.* = DynVal.fromGcRef(pref);
                return .completed;
            }

            if ((@atomicLoad(u32, &w.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
                const failed = (w.ov.@"error" != 0);
                const val = if (failed) self.makeSystemError(w.ov.@"error", "overlapped", "") else self.decodeOverlappedResult(w);
                self.releaseOvWait(w);
                if (failed) return rt.throwException(val);
                out_val.* = val;
                return .completed;
            }

            w.async_state_id = rt.activeAsyncId();
            if (!self.ov_waits.append(self.arena, w)) {
                self.releaseOvWait(w);
                return .trap;
            }
            return .suspend_fiber;
        }

        // If another fiber (e.g. an `async` function) already owns the in-flight
        // `pending_io` slot, rewind `pc` by 1 and park this fiber until `pending_io`
        // completes and frees the slot!
        if (self.pending_io.kind != .none and !self.pending_io.completed) {
            const is_sync_io_nid = (nid >= 100 and nid <= 111) or nid == NID_PROC_CHILD_SPAWN_SYNC or (nid >= 150 and nid <= 164);
            if (is_sync_io_nid) {
                if (rt.active_fiber) |af| {
                    if (af.top_frame) |tf| {
                        if (tf.pc > 0) tf.pc -= 1;
                    }
                }
                return .suspend_fiber;
            }
        }

        switch (nid) {
            // === SYNC FS ===
            NID_FS_READ_FILE_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = .read_file_open;
                self.abi.path_open(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, 0);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_NOENT, "open", self.pending_io.path_buf.items));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_WRITE_FILE_SYNC, NID_FS_APPEND_FILE_SYNC => {
                if (args.len < 2) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.data_buf.clearRetainingCapacity();
                const b = crypto_host.bytesOf(rt, args[1], &self.pending_io.data_buf);
                if (self.pending_io.data_buf.items.len == 0 and b.len > 0) _ = self.pending_io.data_buf.appendSlice(self.arena, b);
                self.pending_io.ov = .{};
                self.pending_io.kind = .write_file_open;
                const flags: u32 = if (nid == NID_FS_APPEND_FILE_SYNC)
                    (1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_APPEND)
                else
                    (1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC);
                self.abi.path_open(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, flags);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "open", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_EXISTS_SYNC => {
                if (args.len < 1) {
                    out_val.* = DynVal.false_val;
                    return .completed;
                }
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = .exists_stat;
                self.abi.path_stat(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, 0, @ptrCast(&self.pending_io.stat_out), @sizeOf(pal_abi.AbiStat));
                if (self.pollPendingIo()) {
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_MKDIR_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const mode: u32 = if (args.len >= 3 and args[2].bits != DynVal.undefined_val.bits) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[2]))))) else 0o777;
                self.pending_io.ov = .{};
                self.pending_io.kind = .mkdir_op;
                self.abi.path_mkdir(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, mode);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "mkdir", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_UNLINK_SYNC, NID_FS_RMDIR_SYNC, NID_FS_RM_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const fl: u32 = if (nid == NID_FS_RMDIR_SYNC) pal_abi.PATH_REMOVE_FLAG_DIR else if (nid == NID_FS_RM_SYNC and args.len >= 2 and rt.isTruthy(args[1])) pal_abi.PATH_REMOVE_FLAG_DIR else 0;
                const force = (nid == NID_FS_RM_SYNC and args.len >= 3 and rt.isTruthy(args[2]));
                self.pending_io.ov = .{};
                self.pending_io.kind = if (nid == NID_FS_RMDIR_SYNC) .rmdir_op else .unlink_op;
                self.abi.path_remove(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, fl);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed and !(force and err_code == pal_abi.ERROR_NOENT)) {
                        return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, if (nid == NID_FS_RMDIR_SYNC) "rmdir" else "unlink", self.pending_io.path_buf.items));
                    }
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_RENAME_SYNC => {
                if (args.len < 2) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.path2_buf.clearRetainingCapacity();
                rt.formatValue(args[1], &self.pending_io.path2_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = .rename_op;
                self.abi.path_rename(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, self.pending_io.path2_buf.items.ptr, self.pending_io.path2_buf.items.len);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "rename", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_STAT_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const nofollow: u32 = if (args.len >= 2 and rt.isTruthy(args[1])) 1 else 0;
                self.pending_io.ov = .{};
                self.pending_io.kind = .stat_op;
                self.abi.path_stat(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, nofollow, @ptrCast(&self.pending_io.stat_out), @sizeOf(pal_abi.AbiStat));
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_NOENT, "stat", self.pending_io.path_buf.items));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_READDIR_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.with_types = (args.len >= 2 and rt.isTruthy(args[1]));
                self.pending_io.ov = .{};
                self.pending_io.kind = .readdir_open;
                self.abi.path_open(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, pal_abi.OPEN_FLAG_DIRECTORY);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_NOENT, "scandir", self.pending_io.path_buf.items));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_OPEN_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const fl = if (args.len >= 2) parseOpenFlags(rt, args[1]) else 0;
                self.pending_io.ov = .{};
                self.pending_io.kind = .open_fd_op;
                self.abi.path_open(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, fl);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(self.pending_io.last_errno, "open", self.pending_io.path_buf.items));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_CLOSE_SYNC => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (self.getFdSlot(fd)) |slot| {
                    self.abi.handle_close(slot.handle);
                    slot.handle = 0;
                    if (slot.path) |p| {
                        self.arena.freeSlice(p);
                        slot.path = null;
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_FS_READ_SYNC => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getFdSlot(fd) orelse return rt.throwException(self.makeSystemError(pal_abi.ERROR_BADF, "read", ""));
                const want: usize = if (args.len >= 2) @min(@as(usize, @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1])))))), self.pending_io.chunk.len) else self.pending_io.chunk.len;
                self.pending_io.ov = .{};
                if (args.len >= 3 and args[2].bits != DynVal.null_val.bits and args[2].bits != DynVal.undefined_val.bits) {
                    self.pending_io.ov.flags = pal_abi.READ_FLAG_POSITIONAL;
                    self.pending_io.ov.result_ext = @intCast(@max(0, @as(i64, @intFromFloat(rt.toNumber(args[2])))));
                }
                self.pending_io.kind = .read_fd_op;
                self.abi.read(&self.pending_io.ov, slot.handle, &self.pending_io.chunk, want);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(self.pending_io.last_errno, "read", ""));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_WRITE_SYNC => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getFdSlot(fd) orelse return rt.throwException(self.makeSystemError(pal_abi.ERROR_BADF, "write", ""));
                self.pending_io.data_buf.clearRetainingCapacity();
                if (args.len >= 2) {
                    const b = crypto_host.bytesOf(rt, args[1], &self.pending_io.data_buf);
                    if (self.pending_io.data_buf.items.len == 0 and b.len > 0) _ = self.pending_io.data_buf.appendSlice(self.arena, b);
                }
                self.pending_io.ov = .{};
                if (args.len >= 3 and args[2].bits != DynVal.null_val.bits and args[2].bits != DynVal.undefined_val.bits) {
                    self.pending_io.ov.flags = pal_abi.WRITE_FLAG_POSITIONAL;
                    self.pending_io.ov.result_ext = @intCast(@max(0, @as(i64, @intFromFloat(rt.toNumber(args[2])))));
                }
                self.pending_io.kind = .write_fd_op;
                self.abi.write(&self.pending_io.ov, slot.handle, self.pending_io.data_buf.items.ptr, self.pending_io.data_buf.items.len);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "write", ""));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_FSTAT_SYNC => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getFdSlot(fd) orelse return rt.throwException(self.makeSystemError(pal_abi.ERROR_BADF, "fstat", ""));
                const fpath = slot.path orelse return rt.throwException(self.makeSystemError(pal_abi.ERROR_UNSUPPORTED, "fstat", ""));
                self.pending_io.path_buf.clearRetainingCapacity();
                _ = self.pending_io.path_buf.appendSlice(self.arena, fpath);
                self.pending_io.ov = .{};
                self.pending_io.kind = .fstat_fd_op;
                self.abi.path_stat(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, 0, @ptrCast(&self.pending_io.stat_out), @sizeOf(pal_abi.AbiStat));
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_NOENT, "fstat", fpath));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_FTRUNCATE_SYNC => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getFdSlot(fd) orelse return rt.throwException(self.makeSystemError(pal_abi.ERROR_BADF, "ftruncate", ""));
                const sz: i64 = if (args.len >= 2) @intFromFloat(rt.toNumber(args[1])) else 0;
                self.pending_io.ov = .{};
                self.pending_io.kind = .ftruncate_fd_op;
                self.abi.handle_truncate(&self.pending_io.ov, slot.handle, sz);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "ftruncate", ""));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_MKDTEMP_SYNC => {
                self.pending_io.path_buf.clearRetainingCapacity();
                if (args.len >= 1) rt.formatValue(args[0], &self.pending_io.path_buf) else _ = self.pending_io.path_buf.appendSlice(self.arena, "/tmp/node-");
                var rnd: [4]u8 = undefined;
                self.abi.get_random(&rnd, rnd.len);
                const hex = "0123456789abcdef";
                for (rnd) |b| {
                    _ = self.pending_io.path_buf.append(self.arena, hex[b >> 4]);
                    _ = self.pending_io.path_buf.append(self.arena, hex[b & 0xF]);
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .mkdir_op;
                self.abi.path_mkdir(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, 0o700);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "mkdtemp", self.pending_io.path_buf.items));
                    out_val.* = rt.makeString(self.pending_io.path_buf.items);
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_READLINK_SYNC => {
                if (args.len < 1) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = .readlink_op;
                self.abi.path_readlink(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, &self.pending_io.chunk, self.pending_io.chunk.len);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(self.pending_io.last_errno, "readlink", self.pending_io.path_buf.items));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_SYMLINK_SYNC, NID_FS_LINK_SYNC => {
                if (args.len < 2) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                self.pending_io.path2_buf.clearRetainingCapacity();
                rt.formatValue(args[1], &self.pending_io.path2_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = if (nid == NID_FS_SYMLINK_SYNC) .symlink_op else .link_op;
                const fl: u32 = if (nid == NID_FS_SYMLINK_SYNC) 1 else 0;
                self.abi.path_link(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, self.pending_io.path2_buf.items.ptr, self.pending_io.path2_buf.items.len, fl);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, if (nid == NID_FS_SYMLINK_SYNC) "symlink" else "link", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_CHMOD_SYNC => {
                if (args.len < 2) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const mode: u32 = @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1])))));
                self.pending_io.ov = .{};
                self.pending_io.kind = .chmod_op;
                self.abi.path_chmod(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, mode);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "chmod", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_UTIMES_SYNC => {
                if (args.len < 3) return .trap;
                self.pending_io.path_buf.clearRetainingCapacity();
                rt.formatValue(args[0], &self.pending_io.path_buf);
                const a_ms = rt.toNumber(args[1]);
                const m_ms = rt.toNumber(args[2]);
                const a_sec: i64 = @intFromFloat(js_runtime.freestandingFloor(a_ms / 1000.0));
                const a_nsec: u32 = @intFromFloat(@max(0.0, (a_ms - @as(f64, @floatFromInt(a_sec)) * 1000.0) * 1_000_000.0));
                const m_sec: i64 = @intFromFloat(js_runtime.freestandingFloor(m_ms / 1000.0));
                const m_nsec: u32 = @intFromFloat(@max(0.0, (m_ms - @as(f64, @floatFromInt(m_sec)) * 1000.0) * 1_000_000.0));
                self.pending_io.ov = .{};
                self.pending_io.kind = .utimes_op;
                self.abi.path_set_times(&self.pending_io.ov, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len, a_sec, a_nsec, m_sec, m_nsec, 0);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "utimes", self.pending_io.path_buf.items));
                    out_val.* = DynVal.undefined_val;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_FS_COPY_FILE_SYNC, NID_FS_TRUNCATE_SYNC => {
                const sc: []const u8 = if (nid == NID_FS_COPY_FILE_SYNC) "copyFile" else "truncate";
                return rt.throwException(self.makeSystemError(pal_abi.ERROR_UNSUPPORTED, sc, ""));
            },

            // === ASYNC PROMISE FS ===
            NID_FS_READ_FILE => {
                const op = self.allocAsyncOp(.fs_read_file_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                self.abi.path_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, 0);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_WRITE_FILE, NID_FS_APPEND_FILE => {
                const op = self.allocAsyncOp(.fs_write_file_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                if (args.len >= 2) {
                    const b = crypto_host.bytesOf(rt, args[1], &op.data_buf);
                    if (op.data_buf.items.len == 0 and b.len > 0) _ = op.data_buf.appendSlice(self.arena, b);
                }
                const fl: u32 = if (nid == NID_FS_APPEND_FILE)
                    (1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_APPEND)
                else
                    (1 | pal_abi.OPEN_FLAG_CREATE | pal_abi.OPEN_FLAG_TRUNC);
                self.abi.path_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, fl);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_STAT => {
                const op = self.allocAsyncOp(.fs_stat) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const nofollow: u32 = if (args.len >= 2 and rt.isTruthy(args[1])) 1 else 0;
                self.abi.path_stat(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, nofollow, @ptrCast(&op.stat_out), @sizeOf(pal_abi.AbiStat));
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_READDIR => {
                const op = self.allocAsyncOp(.fs_readdir_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                op.with_types = (args.len >= 2 and rt.isTruthy(args[1]));
                self.abi.path_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, pal_abi.OPEN_FLAG_DIRECTORY);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_MKDIR, NID_FS_MKDTEMP => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                if (nid == NID_FS_MKDTEMP) {
                    op.is_mkdtemp = true;
                    var rnd: [4]u8 = undefined;
                    self.abi.get_random(&rnd, rnd.len);
                    const hex = "0123456789abcdef";
                    for (rnd) |b| {
                        _ = op.path_buf.append(self.arena, hex[b >> 4]);
                        _ = op.path_buf.append(self.arena, hex[b & 0xF]);
                    }
                }
                self.abi.path_mkdir(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, 0o777);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_UNLINK, NID_FS_RMDIR, NID_FS_RM => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const fl: u32 = if (nid == NID_FS_RMDIR) pal_abi.PATH_REMOVE_FLAG_DIR else 0;
                self.abi.path_remove(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, fl);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_RENAME => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                if (args.len >= 2) rt.formatValue(args[1], &op.path2_buf);
                self.abi.path_rename(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, op.path2_buf.items.ptr, op.path2_buf.items.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_READLINK => {
                const op = self.allocAsyncOp(.fs_readlink) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                self.abi.path_readlink(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, &op.chunk, op.chunk.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_SYMLINK, NID_FS_LINK => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                if (args.len >= 2) rt.formatValue(args[1], &op.path2_buf);
                self.abi.path_link(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, op.path2_buf.items.ptr, op.path2_buf.items.len, if (nid == NID_FS_SYMLINK) 1 else 0);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_CHMOD => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const mode: u32 = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1]))))) else 0o644;
                self.abi.path_chmod(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, mode);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_OPEN => {
                const op = self.allocAsyncOp(.fs_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const fl = if (args.len >= 2) parseOpenFlags(rt, args[1]) else 0;
                self.abi.path_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, fl);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_READ => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const op = self.allocAsyncOp(.fs_read_fd) orelse return .trap;
                if (self.getFdSlot(fd)) |slot| {
                    const want: usize = if (args.len >= 2) @min(@as(usize, @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1])))))), op.chunk.len) else op.chunk.len;
                    if (args.len >= 3 and args[2].bits != DynVal.null_val.bits and args[2].bits != DynVal.undefined_val.bits) {
                        op.ov.flags = pal_abi.READ_FLAG_POSITIONAL;
                        op.ov.result_ext = @intCast(@max(0, @as(i64, @intFromFloat(rt.toNumber(args[2])))));
                    }
                    self.abi.read(&op.ov, slot.handle, &op.chunk, want);
                } else {
                    op.ov.@"error" = pal_abi.ERROR_BADF;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_WRITE => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const op = self.allocAsyncOp(.fs_write_fd) orelse return .trap;
                if (self.getFdSlot(fd)) |slot| {
                    if (args.len >= 2) {
                        const b = crypto_host.bytesOf(rt, args[1], &op.data_buf);
                        if (op.data_buf.items.len == 0 and b.len > 0) _ = op.data_buf.appendSlice(self.arena, b);
                    }
                    if (args.len >= 3 and args[2].bits != DynVal.null_val.bits and args[2].bits != DynVal.undefined_val.bits) {
                        op.ov.flags = pal_abi.WRITE_FLAG_POSITIONAL;
                        op.ov.result_ext = @intCast(@max(0, @as(i64, @intFromFloat(rt.toNumber(args[2])))));
                    }
                    self.abi.write(&op.ov, slot.handle, op.data_buf.items.ptr, op.data_buf.items.len);
                } else {
                    op.ov.@"error" = pal_abi.ERROR_BADF;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_FSTAT => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getFdSlot(fd) orelse {
                    const p = JsPromise.alloc(&rt.heap) orelse return .trap;
                    _ = JsPromise.settle(&rt.heap, self.arena, p, JsPromise.STATE_REJECTED, self.makeSystemError(pal_abi.ERROR_BADF, "fstat", ""));
                    out_val.* = DynVal.fromGcRef(p);
                    return .completed;
                };
                const fpath = slot.path orelse {
                    const p = JsPromise.alloc(&rt.heap) orelse return .trap;
                    _ = JsPromise.settle(&rt.heap, self.arena, p, JsPromise.STATE_REJECTED, self.makeSystemError(pal_abi.ERROR_UNSUPPORTED, "fstat", ""));
                    out_val.* = DynVal.fromGcRef(p);
                    return .completed;
                };
                const op = self.allocAsyncOp(.fs_stat) orelse return .trap;
                _ = op.path_buf.appendSlice(self.arena, fpath);
                self.abi.path_stat(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, 0, @ptrCast(&op.stat_out), @sizeOf(pal_abi.AbiStat));
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_FTRUNCATE => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const sz: i64 = if (args.len >= 2) @intFromFloat(rt.toNumber(args[1])) else 0;
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (self.getFdSlot(fd)) |slot| {
                    self.abi.handle_truncate(&op.ov, slot.handle, sz);
                } else {
                    op.ov.@"error" = pal_abi.ERROR_BADF;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_UTIMES => {
                const op = self.allocAsyncOp(.fs_void) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const a_ms = if (args.len >= 2) rt.toNumber(args[1]) else 0.0;
                const m_ms = if (args.len >= 3) rt.toNumber(args[2]) else 0.0;
                const a_sec: i64 = @intFromFloat(js_runtime.freestandingFloor(a_ms / 1000.0));
                const a_nsec: u32 = @intFromFloat(@max(0.0, (a_ms - @as(f64, @floatFromInt(a_sec)) * 1000.0) * 1_000_000.0));
                const m_sec: i64 = @intFromFloat(js_runtime.freestandingFloor(m_ms / 1000.0));
                const m_nsec: u32 = @intFromFloat(@max(0.0, (m_ms - @as(f64, @floatFromInt(m_sec)) * 1000.0) * 1_000_000.0));
                self.abi.path_set_times(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, a_sec, a_nsec, m_sec, m_nsec, 0);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_WATCH_OPEN => {
                const op = self.allocAsyncOp(.fs_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                self.abi.path_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, pal_abi.OPEN_FLAG_DIRECTORY);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_WATCH_NEXT => {
                const fd: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const op = self.allocAsyncOp(.fs_watch_read) orelse return .trap;
                if (self.getFdSlot(fd)) |slot| {
                    self.abi.watch_read(&op.ov, slot.handle, &op.chunk, op.chunk.len);
                } else {
                    op.ov.@"error" = pal_abi.ERROR_BADF;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_FS_COPY_FILE, NID_FS_TRUNCATE => {
                const p = JsPromise.alloc(&rt.heap) orelse return .trap;
                const sc: []const u8 = if (nid == NID_FS_COPY_FILE) "copyFile" else "truncate";
                _ = JsPromise.settle(&rt.heap, self.arena, p, JsPromise.STATE_REJECTED, self.makeSystemError(pal_abi.ERROR_UNSUPPORTED, sc, ""));
                out_val.* = DynVal.fromGcRef(p);
                return .completed;
            },

            // === PROCESS ===
            NID_PROC_CWD => {
                var buf: [4096]u8 = undefined;
                const raw = self.abi.get_cwd(&buf, buf.len);
                const n: usize = @intCast(@as(u64, @bitCast(raw)) & 0xFFFF_FFFF);
                const len: usize = if (n > 0 and n <= buf.len) n else 0;
                out_val.* = if (len > 0) rt.makeString(buf[0..len]) else rt.makeString("/");
                return .completed;
            },
            NID_PROC_CHDIR => {
                if (args.len >= 1) {
                    var pbuf: arena_mod.PalVec(u8) = .{};
                    defer pbuf.deinit(self.arena);
                    rt.formatValue(args[0], &pbuf);
                    if (self.abi.set_cwd(pbuf.items.ptr, pbuf.items.len) != 0) {
                        return rt.throwException(self.makePlainError("chdir failed"));
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_PROC_EXIT => {
                const code: i32 = if (args.len >= 1) @intFromFloat(rt.toNumber(args[0])) else 0;
                self.finishExit(code);
                return .trap;
            },
            NID_PROC_WRITE_STDOUT, NID_PROC_WRITE_STDERR => {
                if (args.len >= 1) {
                    var sbuf: arena_mod.PalVec(u8) = .{};
                    defer sbuf.deinit(self.arena);
                    rt.formatValue(args[0], &sbuf);
                    self.writeStream(nid == NID_PROC_WRITE_STDERR, sbuf.items);
                }
                out_val.* = DynVal.true_val;
                return .completed;
            },
            NID_PROC_HRTIME_NS => {
                const now = self.abi.get_time();
                out_val.* = js_runtime.JsRuntime.fromNumber(@floatFromInt(now));
                return .completed;
            },
            NID_PROC_HRTIME_BIGINT => {
                const now: i64 = @intCast(self.abi.get_time() & 0x7FFF_FFFF_FFFF_FFFF);
                out_val.* = DynVal.fromGcRef(JsBigInt.alloc(&rt.heap, now) orelse return .trap);
                return .completed;
            },
            NID_PROC_UPTIME => {
                const now = self.abi.get_time();
                const dt = if (now > self.start_time_ns) now - self.start_time_ns else 0;
                out_val.* = js_runtime.JsRuntime.fromNumber(@as(f64, @floatFromInt(dt)) / 1_000_000_000.0);
                return .completed;
            },
            NID_PROC_IS_TTY => {
                const fd: u32 = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (fd <= 2) {
                    if (self.stdin_is_tty) |v| {
                        out_val.* = DynVal.fromBool(v);
                        return .completed;
                    }
                }
                out_val.* = DynVal.fromBool(self.abi.fd_isatty(fd) != 0);
                return .completed;
            },
            NID_PROC_TTY_SIZE => {
                const fd: u64 = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 1;
                var cols: i32 = @intCast(self.tty_cols);
                var rows: i32 = @intCast(self.tty_rows);
                if (self.stdin_is_tty == null) {
                    const packed_sz = self.abi.tty_get_size(fd);
                    const pcols: i32 = @intCast((packed_sz >> 16) & 0xFFFF);
                    const prows: i32 = @intCast(packed_sz & 0xFFFF);
                    if (pcols > 0) cols = pcols;
                    if (prows > 0) rows = prows;
                }
                const arr = JsArray.alloc(&rt.heap, 2) orelse return .trap;
                _ = JsArray.push(&rt.heap, self.arena, arr, DynVal.fromInt32(if (cols > 0) cols else 80));
                _ = JsArray.push(&rt.heap, self.arena, arr, DynVal.fromInt32(if (rows > 0) rows else 24));
                out_val.* = DynVal.fromGcRef(arr);
                return .completed;
            },
            NID_PROC_TTY_RAW => {
                if (self.stdin_is_tty == null) {
                    const fd: u64 = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                    const raw: u32 = if (args.len >= 2 and rt.isTruthy(args[1])) 1 else 0;
                    self.abi.tty_set_mode(fd, raw);
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_PROC_STDIN_READ => {
                const op = self.allocAsyncOp(.stdin_read) orelse return .trap;
                const want: usize = if (args.len >= 1) @min(@as(usize, @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[0])))))), op.chunk.len) else 4096;
                self.startStdinRead(&op.ov, op.chunk[0..want]);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_SIGNAL_WAIT => {
                const op = self.allocAsyncOp(.signal_wait) orelse return .trap;
                const sig: u32 = if (args.len >= 1) @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 2;
                self.abi.signal_wait(&op.ov, sig);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_INSPECT_PROMISE => {
                if (args.len >= 1) {
                    if (args[0].asGcRef()) |pr| {
                        if (JsPromise.isPromise(&rt.heap, pr)) {
                            const st = JsPromise.state(&rt.heap, pr);
                            const obj = JsObject.alloc(&rt.heap, 4) orelse return .trap;
                            const s_name: []const u8 = if (st == JsPromise.STATE_FULFILLED) "fulfilled" else if (st == JsPromise.STATE_REJECTED) "rejected" else "pending";
                            _ = rt.setPropStr(obj, "state", rt.makeString(s_name));
                            if (st != JsPromise.STATE_PENDING) {
                                _ = rt.setPropStr(obj, "value", JsPromise.value(&rt.heap, pr));
                            }
                            out_val.* = DynVal.fromGcRef(obj);
                            return .completed;
                        }
                    }
                }
                out_val.* = DynVal.null_val;
                return .completed;
            },
            NID_PROC_CHILD_KILL => {
                const cid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const sig: u32 = if (args.len >= 2) @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[1]))))) else 15;
                if (self.getChildSlot(cid)) |c| {
                    if (c.child_h != 0) {
                        self.abi.process_signal(c.child_h, sig);
                        out_val.* = DynVal.true_val;
                        return .completed;
                    }
                }
                out_val.* = DynVal.false_val;
                return .completed;
            },
            NID_PROC_CHILD_SPAWN_SYNC => {
                self.encodeSpawnConfig(rt, args, &self.pending_io.path_buf);
                self.pending_io.in_buf.clearRetainingCapacity();
                if (args.len >= 6 and args[5].bits != DynVal.null_val.bits and args[5].bits != DynVal.undefined_val.bits) {
                    const ib = crypto_host.bytesOf(rt, args[5], &self.pending_io.in_buf);
                    if (self.pending_io.in_buf.items.len == 0 and ib.len > 0) _ = self.pending_io.in_buf.appendSlice(self.arena, ib);
                }
                self.pending_io.spawn_ov = .{};
                self.pending_io.kind = .child_spawn_sync;
                self.abi.process_spawn(&self.pending_io.spawn_ov.header, self.pending_io.path_buf.items.ptr, self.pending_io.path_buf.items.len);
                if (self.pollPendingIo()) {
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    if (failed) return rt.throwException(self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "spawnSync", ""));
                    out_val.* = res;
                    return .completed;
                }
                return .suspend_fiber;
            },
            NID_PROC_CHILD_SPAWN => {
                const op = self.allocAsyncOp(.child_spawn) orelse return .trap;
                self.encodeSpawnConfig(rt, args, &op.path_buf);
                self.abi.process_spawn(&op.spawn_ov.header, op.path_buf.items.ptr, op.path_buf.items.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_CHILD_WAIT => {
                const cid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const op = self.allocAsyncOp(.child_wait) orelse return .trap;
                op.sock_id = @intCast(cid);
                const ch: u64 = if (self.getChildSlot(cid)) |c| c.child_h else 0;
                if (ch == 0) {
                    op.ov.result_ext = 0;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                } else {
                    self.abi.process_wait(&op.ov, ch);
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_CHILD_READ => {
                const cid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const is_err = (args.len >= 2 and rt.isTruthy(args[1]));
                const op = self.allocAsyncOp(.child_read) orelse return .trap;
                op.sock_id = @intCast(cid);
                op.with_types = is_err;
                const h: u64 = if (self.getChildSlot(cid)) |c| (if (is_err) c.err_h else c.out_h) else 0;
                if (h == 0) {
                    op.ov.result_ext = 0;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                } else {
                    self.abi.read(&op.ov, h, &op.chunk, op.chunk.len);
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_CHILD_WRITE => {
                const cid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const op = self.allocAsyncOp(.child_write) orelse return .trap;
                op.sock_id = @intCast(cid);
                op.write_off = 0;
                const in_h: u64 = if (self.getChildSlot(cid)) |c| c.in_h else 0;
                if (in_h == 0) {
                    op.ov.@"error" = pal_abi.ERROR_BADF;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                } else {
                    if (args.len >= 2) {
                        const b = crypto_host.bytesOf(rt, args[1], &op.data_buf);
                        if (op.data_buf.items.len == 0 and b.len > 0) _ = op.data_buf.appendSlice(self.arena, b);
                    }
                    if (op.data_buf.items.len == 0) {
                        op.ov.result_ext = 0;
                        op.ov.flags = pal_abi.FLAG_COMPLETED;
                    } else {
                        self.abi.write(&op.ov, in_h, op.data_buf.items.ptr, op.data_buf.items.len);
                    }
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_PROC_CHILD_CLOSE_IN => {
                const cid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (self.getChildSlot(cid)) |c| {
                    if (c.in_h != 0) {
                        self.abi.handle_close(c.in_h);
                        c.in_h = 0;
                        out_val.* = DynVal.true_val;
                        return .completed;
                    }
                }
                out_val.* = DynVal.false_val;
                return .completed;
            },

            // === TIMERS ===
            NID_TIME_SCHEDULE_TIMER => {
                if (args.len < 1) {
                    out_val.* = DynVal.fromInt32(0);
                    return .completed;
                }
                const ms_i: i32 = if (args.len >= 2) @intFromFloat(rt.toNumber(args[1])) else 0;
                const delay_ms: u32 = if (ms_i > 0) @intCast(ms_i) else 0;
                const repeating = (args.len >= 3 and rt.isTruthy(args[2]));
                var extra_arr = DynVal.null_val;
                if (args.len > 3) {
                    if (JsArray.alloc(&rt.heap, @intCast(args.len - 3))) |a| {
                        for (args[3..]) |av| _ = JsArray.push(&rt.heap, self.arena, a, av);
                        extra_arr = DynVal.fromGcRef(a);
                    }
                }
                const tid = self.next_timer_id;
                self.next_timer_id += 1;
                const t = self.acquireTimer(tid, args[0], extra_arr, delay_ms, repeating, false) orelse return .trap;
                if (!self.timers.append(self.arena, t)) {
                    self.releaseTimer(t);
                    return .trap;
                }
                self.abi.timer_set(&t.ov, delay_ms);
                out_val.* = DynVal.fromInt32(@intCast(tid));
                return .completed;
            },
            NID_TIME_CLEAR_TIMER => {
                if (args.len >= 1) {
                    const tid: u32 = @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0])))));
                    for (self.timers.items) |t| {
                        if (t.id == tid and !t.cancelled) {
                            t.cancelled = true;
                            self.abi.cancel(&t.ov);
                        }
                    }
                    for (self.immediates.items) |t| {
                        if (t.id == tid) t.cancelled = true;
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_TIME_SCHEDULE_IMM => {
                if (args.len < 1) {
                    out_val.* = DynVal.fromInt32(0);
                    return .completed;
                }
                var extra_arr = DynVal.null_val;
                if (args.len > 1) {
                    if (JsArray.alloc(&rt.heap, @intCast(args.len - 1))) |a| {
                        for (args[1..]) |av| _ = JsArray.push(&rt.heap, self.arena, a, av);
                        extra_arr = DynVal.fromGcRef(a);
                    }
                }
                const tid = self.next_timer_id;
                self.next_timer_id += 1;
                const t = self.acquireTimer(tid, args[0], extra_arr, 0, false, true) orelse return .trap;
                if (!self.immediates.append(self.arena, t)) {
                    self.releaseTimer(t);
                    return .trap;
                }
                out_val.* = DynVal.fromInt32(@intCast(tid));
                return .completed;
            },
            NID_TIME_NEXT_TICK => {
                if (args.len >= 1) {
                    var extra_arr = DynVal.null_val;
                    if (args.len > 1) {
                        if (JsArray.alloc(&rt.heap, @intCast(args.len - 1))) |a| {
                            for (args[1..]) |av| _ = JsArray.push(&rt.heap, self.arena, a, av);
                            extra_arr = DynVal.fromGcRef(a);
                        }
                    }
                    _ = self.next_ticks.append(self.arena, .{ .cb = args[0], .args_arr = extra_arr });
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_TIME_SET_REF => {
                if (args.len >= 2) {
                    const tid: u32 = @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0])))));
                    const refed = rt.isTruthy(args[1]);
                    for (self.timers.items) |t| {
                        if (t.id == tid) t.refed = refed;
                    }
                    for (self.immediates.items) |t| {
                        if (t.id == tid) t.refed = refed;
                    }
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_TIME_HAS_REF => {
                var found_ref = false;
                if (args.len >= 1) {
                    const tid: u32 = @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0])))));
                    for (self.timers.items) |t| {
                        if (t.id == tid and !t.cancelled) found_ref = t.refed;
                    }
                    for (self.immediates.items) |t| {
                        if (t.id == tid and !t.cancelled) found_ref = t.refed;
                    }
                }
                out_val.* = DynVal.fromBool(found_ref);
                return .completed;
            },

            // === CRYPTO ===
            NID_CRYPTO_RANDOM_BYTES => {
                const n: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const nb = JsBuffer.alloc(&rt.heap, n) orelse return .trap;
                if (JsBuffer.sliceMut(&rt.heap, nb)) |sl| {
                    if (sl.len > 0) self.abi.get_random(sl.ptr, sl.len);
                }
                const tv = JsTypedView.alloc(&rt.heap, nb, 0, @intCast(n), JsTypedView.KIND_UINT8) orelse return .trap;
                out_val.* = DynVal.fromGcRef(tv);
                return .completed;
            },
            NID_CRYPTO_HASH => {
                if (args.len < 2) return .trap;
                var alg_b: arena_mod.PalVec(u8) = .{};
                defer alg_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                rt.formatValue(args[0], &alg_b);
                const data = crypto_host.bytesOf(rt, args[1], &data_b);
                out_val.* = crypto_host.hashBytes(rt, alg_b.items, data) orelse return rt.throwException(self.makePlainError("Unsupported hash algorithm"));
                return .completed;
            },
            NID_CRYPTO_HMAC => {
                if (args.len < 3) return .trap;
                var alg_b: arena_mod.PalVec(u8) = .{};
                defer alg_b.deinit(self.arena);
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                rt.formatValue(args[0], &alg_b);
                const key = crypto_host.bytesOf(rt, args[1], &key_b);
                const data = crypto_host.bytesOf(rt, args[2], &data_b);
                out_val.* = crypto_host.hmacBytes(rt, alg_b.items, key, data) orelse return rt.throwException(self.makePlainError("Unsupported hmac algorithm"));
                return .completed;
            },
            NID_CRYPTO_PBKDF2 => {
                if (args.len < 5) return .trap;
                var pass_b: arena_mod.PalVec(u8) = .{};
                defer pass_b.deinit(self.arena);
                var salt_b: arena_mod.PalVec(u8) = .{};
                defer salt_b.deinit(self.arena);
                var alg_b: arena_mod.PalVec(u8) = .{};
                defer alg_b.deinit(self.arena);
                const pass = crypto_host.bytesOf(rt, args[0], &pass_b);
                const salt = crypto_host.bytesOf(rt, args[1], &salt_b);
                const iters: u32 = @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[2])))));
                const keylen: usize = @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[3])))));
                rt.formatValue(args[4], &alg_b);
                out_val.* = crypto_host.pbkdf2Bytes(rt, pass, salt, iters, keylen, alg_b.items) orelse return rt.throwException(self.makePlainError("pbkdf2 failed"));
                return .completed;
            },
            NID_CRYPTO_AES_GCM_ENC, NID_CRYPTO_AES_GCM_DEC => {
                if (args.len < 3) return .trap;
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                var iv_b: arena_mod.PalVec(u8) = .{};
                defer iv_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                var aad_b: arena_mod.PalVec(u8) = .{};
                defer aad_b.deinit(self.arena);
                const key = crypto_host.bytesOf(rt, args[0], &key_b);
                const iv = crypto_host.bytesOf(rt, args[1], &iv_b);
                const data = crypto_host.bytesOf(rt, args[2], &data_b);
                const aad: []const u8 = if (args.len >= 4 and args[3].bits != DynVal.undefined_val.bits and args[3].bits != DynVal.null_val.bits) crypto_host.bytesOf(rt, args[3], &aad_b) else "";
                if (nid == NID_CRYPTO_AES_GCM_ENC) {
                    out_val.* = crypto_host.aesGcmEncrypt(rt, key, iv, data, aad) orelse return rt.throwException(self.makePlainError("aesGcmEncrypt failed"));
                } else {
                    out_val.* = crypto_host.aesGcmDecrypt(rt, key, iv, data, aad) orelse return rt.throwException(self.makePlainError("aesGcmDecrypt authentication failed"));
                }
                return .completed;
            },
            NID_CRYPTO_TIMING_SAFE_EQ => {
                if (args.len < 2) return rt.throwException(self.makePlainError("RangeError: length mismatch"));
                out_val.* = DynVal.fromBool(crypto_host.timingSafeEqual(rt, args[0], args[1]));
                return .completed;
            },
            NID_CRYPTO_HKDF => {
                if (args.len < 5) return .trap;
                var alg_b: arena_mod.PalVec(u8) = .{};
                defer alg_b.deinit(self.arena);
                var ikm_b: arena_mod.PalVec(u8) = .{};
                defer ikm_b.deinit(self.arena);
                var salt_b: arena_mod.PalVec(u8) = .{};
                defer salt_b.deinit(self.arena);
                var info_b: arena_mod.PalVec(u8) = .{};
                defer info_b.deinit(self.arena);
                rt.formatValue(args[0], &alg_b);
                const ikm = crypto_host.bytesOf(rt, args[1], &ikm_b);
                const salt = crypto_host.bytesOf(rt, args[2], &salt_b);
                const info = crypto_host.bytesOf(rt, args[3], &info_b);
                const keylen: usize = @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[4])))));
                out_val.* = crypto_host.hkdfBytes(rt, alg_b.items, ikm, salt, info, keylen) orelse return rt.throwException(self.makePlainError("hkdf failed"));
                return .completed;
            },
            NID_CRYPTO_AES_CTR => {
                if (args.len < 3) return .trap;
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                var iv_b: arena_mod.PalVec(u8) = .{};
                defer iv_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                out_val.* = crypto_host.aesCtrCrypt(rt, crypto_host.bytesOf(rt, args[0], &key_b), crypto_host.bytesOf(rt, args[1], &iv_b), crypto_host.bytesOf(rt, args[2], &data_b)) orelse return rt.throwException(self.makePlainError("aesCtr failed"));
                return .completed;
            },
            NID_CRYPTO_AES_CBC_ENC, NID_CRYPTO_AES_CBC_DEC => {
                if (args.len < 3) return .trap;
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                var iv_b: arena_mod.PalVec(u8) = .{};
                defer iv_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                const k = crypto_host.bytesOf(rt, args[0], &key_b);
                const iv = crypto_host.bytesOf(rt, args[1], &iv_b);
                const d = crypto_host.bytesOf(rt, args[2], &data_b);
                out_val.* = (if (nid == NID_CRYPTO_AES_CBC_ENC) crypto_host.aesCbcEncrypt(rt, k, iv, d) else crypto_host.aesCbcDecrypt(rt, k, iv, d)) orelse return rt.throwException(self.makePlainError("aesCbc failed"));
                return .completed;
            },
            NID_CRYPTO_CHACHA_ENC, NID_CRYPTO_CHACHA_DEC => {
                if (args.len < 3) return .trap;
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                var iv_b: arena_mod.PalVec(u8) = .{};
                defer iv_b.deinit(self.arena);
                var data_b: arena_mod.PalVec(u8) = .{};
                defer data_b.deinit(self.arena);
                var aad_b: arena_mod.PalVec(u8) = .{};
                defer aad_b.deinit(self.arena);
                const k = crypto_host.bytesOf(rt, args[0], &key_b);
                const iv = crypto_host.bytesOf(rt, args[1], &iv_b);
                const d = crypto_host.bytesOf(rt, args[2], &data_b);
                const aad: []const u8 = if (args.len >= 4 and args[3].bits != DynVal.undefined_val.bits and args[3].bits != DynVal.null_val.bits) crypto_host.bytesOf(rt, args[3], &aad_b) else "";
                out_val.* = (if (nid == NID_CRYPTO_CHACHA_ENC) crypto_host.chacha20Poly1305Encrypt(rt, k, iv, d, aad) else crypto_host.chacha20Poly1305Decrypt(rt, k, iv, d, aad)) orelse return rt.throwException(self.makePlainError("chacha20-poly1305 failed"));
                return .completed;
            },
            NID_CRYPTO_ED25519_KEYPAIR => {
                var seed: [32]u8 = undefined;
                if (args.len >= 1 and args[0].bits != DynVal.undefined_val.bits and args[0].bits != DynVal.null_val.bits) {
                    var sb: arena_mod.PalVec(u8) = .{};
                    defer sb.deinit(self.arena);
                    const s = crypto_host.bytesOf(rt, args[0], &sb);
                    if (s.len < 32) return rt.throwException(self.makePlainError("Ed25519 seed must be 32 bytes"));
                    @memcpy(&seed, s[0..32]);
                } else {
                    self.abi.get_random(&seed, seed.len);
                }
                out_val.* = crypto_host.ed25519KeypairFromSeed(rt, seed) orelse return .trap;
                return .completed;
            },
            NID_CRYPTO_ED25519_SIGN => {
                if (args.len < 2) return .trap;
                var kb: arena_mod.PalVec(u8) = .{};
                defer kb.deinit(self.arena);
                var mb: arena_mod.PalVec(u8) = .{};
                defer mb.deinit(self.arena);
                out_val.* = crypto_host.ed25519Sign(rt, crypto_host.bytesOf(rt, args[0], &kb), crypto_host.bytesOf(rt, args[1], &mb)) orelse return rt.throwException(self.makePlainError("ed25519Sign failed"));
                return .completed;
            },
            NID_CRYPTO_ED25519_VERIFY => {
                if (args.len < 3) return .trap;
                var pb: arena_mod.PalVec(u8) = .{};
                defer pb.deinit(self.arena);
                var mb: arena_mod.PalVec(u8) = .{};
                defer mb.deinit(self.arena);
                var sb: arena_mod.PalVec(u8) = .{};
                defer sb.deinit(self.arena);
                out_val.* = DynVal.fromBool(crypto_host.ed25519Verify(crypto_host.bytesOf(rt, args[0], &pb), crypto_host.bytesOf(rt, args[1], &mb), crypto_host.bytesOf(rt, args[2], &sb)));
                return .completed;
            },

            // === ZLIB ===
            NID_ZLIB_DEFLATE_RAW, NID_ZLIB_INFLATE_RAW, NID_ZLIB_DEFLATE, NID_ZLIB_INFLATE, NID_ZLIB_GZIP, NID_ZLIB_GUNZIP => {
                if (args.len < 1) return .trap;
                var in_b: arena_mod.PalVec(u8) = .{};
                defer in_b.deinit(self.arena);
                const src = crypto_host.bytesOf(rt, args[0], &in_b);
                var out_b: arena_mod.PalVec(u8) = .{};
                defer out_b.deinit(self.arena);
                const ok = switch (nid) {
                    NID_ZLIB_DEFLATE_RAW => zlib_host.deflateRaw(self.arena, src, &out_b),
                    NID_ZLIB_INFLATE_RAW => zlib_host.inflateRaw(self.arena, src, &out_b),
                    NID_ZLIB_DEFLATE => zlib_host.deflateZlib(self.arena, src, &out_b),
                    NID_ZLIB_INFLATE => zlib_host.inflateZlib(self.arena, src, &out_b),
                    NID_ZLIB_GZIP => zlib_host.gzipCompress(self.arena, src, &out_b),
                    NID_ZLIB_GUNZIP => zlib_host.gunzipDecompress(self.arena, src, &out_b),
                    else => false,
                };
                if (!ok) return rt.throwException(self.makePlainError("zlib error"));
                out_val.* = self.makeUint8Array(out_b.items);
                return .completed;
            },
            NID_ZLIB_UTF8_DECODE => {
                if (args.len < 1) {
                    out_val.* = rt.makeString("");
                    return .completed;
                }
                var in_b: arena_mod.PalVec(u8) = .{};
                defer in_b.deinit(self.arena);
                var src = crypto_host.bytesOf(rt, args[0], &in_b);
                const ignore_bom = (args.len >= 2 and rt.isTruthy(args[1]));
                if (!ignore_bom and src.len >= 3 and src[0] == 0xEF and src[1] == 0xBB and src[2] == 0xBF) {
                    src = src[3..];
                }
                out_val.* = rt.makeString(src);
                return .completed;
            },

            // === NET & TLS ===
            NID_NET_LOOKUP => {
                const op = self.allocAsyncOp(.net_lookup) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                self.abi.net_lookup(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, &op.chunk, op.chunk.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_NET_CONNECT, NID_NET_LISTEN => {
                const op = self.allocAsyncOp(.net_open) orelse return .trap;
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const port: u32 = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1]))))) else 0;
                const flags: u32 = if (nid == NID_NET_CONNECT) 1 else 0; // NET_OPEN_FLAG_CONNECT = 1 << 0
                self.abi.net_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, port, flags);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_NET_ACCEPT => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getSocketSlot(sid) orelse return rt.throwException(self.makePlainError("EBADF: socket closed"));
                const op = self.allocAsyncOp(.net_accept) orelse return .trap;
                op.file_h = slot.handle;
                self.abi.net_accept(&op.ov, slot.handle);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_NET_READ => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getSocketSlot(sid) orelse return rt.throwException(self.makePlainError("EBADF: socket closed"));
                const op = self.allocAsyncOp(.net_read) orelse return .trap;
                op.file_h = slot.handle;
                const want: usize = if (args.len >= 2) @min(@as(usize, @intCast(@max(1, @as(i32, @intFromFloat(rt.toNumber(args[1])))))), op.chunk.len) else op.chunk.len;
                self.abi.read(&op.ov, slot.handle, &op.chunk, want);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_NET_WRITE => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getSocketSlot(sid) orelse return rt.throwException(self.makePlainError("EBADF: socket closed"));
                const op = self.allocAsyncOp(.net_write) orelse return .trap;
                op.file_h = slot.handle;
                if (args.len >= 2) {
                    const b = crypto_host.bytesOf(rt, args[1], &op.data_buf);
                    if (op.data_buf.items.len == 0 and b.len > 0) _ = op.data_buf.appendSlice(self.arena, b);
                }
                self.abi.write(&op.ov, slot.handle, op.data_buf.items.ptr, op.data_buf.items.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_NET_CLOSE => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (self.getSocketSlot(sid)) |slot| {
                    const h = slot.handle;
                    slot.* = .{};
                    for (self.async_ops.items) |op| {
                        if (op.file_h == h) {
                            self.abi.cancel(&op.ov);
                            op.ov.@"error" = pal_abi.ERROR_CANCELED;
                            op.ov.flags = pal_abi.FLAG_COMPLETED;
                        }
                    }
                    self.abi.handle_close(h);
                }
                out_val.* = DynVal.undefined_val;
                return .completed;
            },
            NID_NET_PORT => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (self.getSocketSlot(sid)) |slot| {
                    out_val.* = DynVal.fromInt32(@intCast(slot.bound_port));
                } else {
                    out_val.* = DynVal.fromInt32(0);
                }
                return .completed;
            },
            NID_TLS_CONNECT => {
                const tc = self.arena.create(tls_host.TlsClientConn) orelse return .trap;
                tc.* = .{};
                const tid = self.allocTlsSlot(tc) orelse {
                    self.arena.destroy(tc);
                    return rt.throwException(self.makePlainError("EMFILE: too many TLS connections"));
                };
                const op = self.allocAsyncOp(.tls_tcp_connect) orelse {
                    self.tls_conns.items[tid] = null;
                    self.arena.destroy(tc);
                    return .trap;
                };
                if (args.len >= 1) rt.formatValue(args[0], &op.path_buf);
                const port: u32 = if (args.len >= 2) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[1]))))) else 443;
                if (args.len >= 3 and args[2].bits != DynVal.null_val.bits and args[2].bits != DynVal.undefined_val.bits) {
                    rt.formatValue(args[2], &tc.sni);
                } else {
                    _ = tc.sni.appendSlice(self.arena, op.path_buf.items);
                }
                tc.reject_unauthorized = if (args.len >= 4 and args[3].bits != DynVal.undefined_val.bits) rt.isTruthy(args[3]) else true;
                op.sock_id = @intCast(tid);
                self.abi.net_open(&op.ov, op.path_buf.items.ptr, op.path_buf.items.len, port, 1);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_TLS_UPGRADE => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getSocketSlot(sid) orelse return rt.throwException(self.makePlainError("EBADF: invalid socket"));
                const tc = self.arena.create(tls_host.TlsClientConn) orelse return .trap;
                tc.* = .{ .sock_h = slot.handle };
                const tid = self.allocTlsSlot(tc) orelse {
                    self.arena.destroy(tc);
                    return rt.throwException(self.makePlainError("EMFILE: too many TLS connections"));
                };
                slot.* = .{}; // ownership transferred to TLS conn
                if (args.len >= 2 and args[1].bits != DynVal.null_val.bits and args[1].bits != DynVal.undefined_val.bits) {
                    rt.formatValue(args[1], &tc.sni);
                }
                tc.reject_unauthorized = if (args.len >= 3 and args[2].bits != DynVal.undefined_val.bits) rt.isTruthy(args[2]) else true;
                var rand64: [64]u8 = undefined;
                self.abi.get_random(&rand64, rand64.len);
                _ = tc.startHandshake(self.arena, tc.sni.items, rand64);
                const op = self.allocAsyncOp(.tls_hs_write) orelse {
                    self.tls_conns.items[tid] = null;
                    tc.deinit(self.arena);
                    self.arena.destroy(tc);
                    return .trap;
                };
                op.sock_id = @intCast(tid);
                _ = op.data_buf.appendSlice(self.arena, tc.tx_out.items);
                tc.tx_out.clearRetainingCapacity();
                self.abi.write(&op.ov, tc.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_TLS_READ => {
                const tid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const tc = self.getTlsConn(tid) orelse return rt.throwException(self.makePlainError("EBADF: tls closed"));
                if (tc.rx_plain.items.len > 0) {
                    const p = JsPromise.alloc(&rt.heap) orelse return .trap;
                    const v = self.makeUint8Array(tc.rx_plain.items);
                    tc.rx_plain.clearRetainingCapacity();
                    _ = JsPromise.settle(&rt.heap, self.arena, p, JsPromise.STATE_FULFILLED, v);
                    out_val.* = DynVal.fromGcRef(p);
                    return .completed;
                }
                const op = self.allocAsyncOp(.tls_read) orelse return .trap;
                op.sock_id = @intCast(tid);
                self.abi.read(&op.ov, tc.sock_h, &op.chunk, op.chunk.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_TLS_WRITE => {
                const tid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const tc = self.getTlsConn(tid) orelse return rt.throwException(self.makePlainError("EBADF: tls closed"));
                var plain_b: arena_mod.PalVec(u8) = .{};
                defer plain_b.deinit(self.arena);
                const plain = if (args.len >= 2) crypto_host.bytesOf(rt, args[1], &plain_b) else "";
                const op = self.allocAsyncOp(.tls_write) orelse return .trap;
                op.sock_id = @intCast(tid);
                op.write_off = plain.len;
                if (!tc.encryptAppData(self.arena, plain, &op.data_buf)) {
                    op.ov.@"error" = pal_abi.ERROR_PIPE;
                    op.ov.flags = pal_abi.FLAG_COMPLETED;
                } else {
                    self.abi.write(&op.ov, tc.sock_h, op.data_buf.items.ptr, op.data_buf.items.len);
                }
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_TLS_ACCEPT => {
                const sid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                const slot = self.getSocketSlot(sid) orelse return rt.throwException(self.makePlainError("EBADF: invalid socket for tls.accept"));
                const sock_h = slot.handle;
                slot.* = .{};
                var cert_b: arena_mod.PalVec(u8) = .{};
                defer cert_b.deinit(self.arena);
                const cert_raw = if (args.len >= 2) crypto_host.bytesOf(rt, args[1], &cert_b) else "";
                var cert_der_vec: arena_mod.PalVec(u8) = .{};
                defer cert_der_vec.deinit(self.arena);
                const cert_der = decodePemOrDer(self.arena, cert_raw, &cert_der_vec);
                var key_b: arena_mod.PalVec(u8) = .{};
                defer key_b.deinit(self.arena);
                const key_raw = if (args.len >= 3) crypto_host.bytesOf(rt, args[2], &key_b) else "";
                var key_der_vec: arena_mod.PalVec(u8) = .{};
                defer key_der_vec.deinit(self.arena);
                const key_der = decodePemOrDer(self.arena, key_raw, &key_der_vec);
                var seed: [32]u8 = @splat(0);
                if (key_der.len == 32) {
                    @memcpy(&seed, key_der[0..32]);
                } else if (key_der.len == 48 and key_der[14] == 0x04 and key_der[15] == 0x20) {
                    // PKCS#8 Ed25519 private key DER (16-byte header + 32-byte seed)
                    @memcpy(&seed, key_der[16..48]);
                } else if (key_der.len > 0) {
                    self.abi.handle_close(sock_h);
                    return rt.throwException(self.makePlainError("ERR_TLS_UNSUPPORTED_KEY: TLS server requires raw 32-byte or PKCS#8 Ed25519 private key"));
                } else {
                    self.abi.get_random(&seed, seed.len);
                }
                const tc = self.arena.create(tls_host.TlsClientConn) orelse return .trap;
                tc.* = .{ .sock_h = sock_h };
                const tid = self.allocTlsSlot(tc) orelse {
                    self.abi.handle_close(sock_h);
                    self.arena.destroy(tc);
                    return rt.throwException(self.makePlainError("EMFILE: too many TLS sockets"));
                };
                var rand64: [64]u8 = undefined;
                self.abi.get_random(&rand64, rand64.len);
                _ = tc.startServer(self.arena, cert_der, seed, rand64);
                const op = self.allocAsyncOp(.tls_srv_read_ch) orelse {
                    self.tls_conns.items[tid] = null;
                    tc.deinit(self.arena);
                    self.arena.destroy(tc);
                    return .trap;
                };
                op.sock_id = @intCast(tid);
                self.abi.read(&op.ov, tc.sock_h, &op.chunk, op.chunk.len);
                out_val.* = DynVal.fromGcRef(op.promise_ref);
                return .completed;
            },
            NID_TLS_CLOSE => {
                const tid: usize = if (args.len >= 1) @intCast(@max(0, @as(i32, @intFromFloat(rt.toNumber(args[0]))))) else 0;
                if (self.getTlsConn(tid)) |tc| {
                    for (self.async_ops.items) |op| {
                        if (op.sock_id == tid) {
                            self.abi.cancel(&op.ov);
                            op.ov.@"error" = pal_abi.ERROR_CANCELED;
                            op.ov.flags = pal_abi.FLAG_COMPLETED;
                        }
                    }
                    if (tc.sock_h != 0) self.abi.handle_close(tc.sock_h);
                    tc.deinit(self.arena);
                    self.arena.destroy(tc);
                    self.tls_conns.items[tid] = null;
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

    /// Cooperative stackless async step matching `LinuxGuest.step(budget)`.
    pub fn step(self: *NodeGuest, _: u32) StepStatus {
        if (self.exited or self.phase == .exited) return .exited;

        // Always poll pending async Promise operations and generic Overlapped waits.
        _ = self.pollAsyncOps();
        _ = self.pollOverlappedWaits();
        if (self.exited) return .exited;

        switch (self.phase) {
            .opening_script => {
                if ((@atomicLoad(u32, &self.script_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return .suspended;
                if (self.script_ov.@"error" != 0) {
                    self.writeStream(true, "Error: Cannot find module\n");
                    self.finishExit(1);
                    return .exited;
                }
                self.script_fh = self.script_ov.result_ext;
                self.script_src.clearRetainingCapacity();
                self.script_ov = .{};
                self.phase = .reading_script;
                self.abi.read(&self.script_ov, self.script_fh, &self.script_chunk, self.script_chunk.len);
                return .yielded;
            },
            .reading_script => {
                if ((@atomicLoad(u32, &self.script_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return .suspended;
                if (self.script_ov.@"error" != 0) {
                    self.abi.handle_close(self.script_fh);
                    self.finishExit(1);
                    return .exited;
                }
                const n: usize = @intCast(@min(self.script_ov.result_ext, self.script_chunk.len));
                if (n > 0) {
                    _ = self.script_src.appendSlice(self.arena, self.script_chunk[0..n]);
                    self.script_ov = .{};
                    self.abi.read(&self.script_ov, self.script_fh, &self.script_chunk, self.script_chunk.len);
                    return .yielded;
                }
                self.abi.handle_close(self.script_fh);
                const sp = self.script_path.items;
                const dir = if (std.mem.lastIndexOfAny(u8, sp, "/\\")) |slash| (if (slash == 0) "/" else sp[0..slash]) else ".";
                var body = self.script_src.items;
                if (body.len >= 2 and body[0] == '#' and body[1] == '!') {
                    if (std.mem.indexOfScalar(u8, body, '\n')) |nl| body = body[nl + 1 ..];
                }
                if (std.mem.endsWith(u8, sp, ".mjs")) {
                    // Execute ES Module with `import.meta`, `__esmExports`, and async top-level wrapper
                    const exp_obj = JsObject.alloc(&self.rt.heap, 8) orelse {
                        self.finishExit(1);
                        return .exited;
                    };
                    const meta_obj = JsObject.alloc(&self.rt.heap, 4) orelse {
                        self.finishExit(1);
                        return .exited;
                    };
                    var url_b: arena_mod.PalVec(u8) = .{};
                    defer url_b.deinit(self.arena);
                    _ = url_b.appendSlice(self.arena, "file://");
                    _ = url_b.appendSlice(self.arena, sp);
                    _ = self.rt.setPropStr(meta_obj, "url", self.rt.makeString(url_b.items));
                    _ = self.rt.setPropStr(meta_obj, "filename", self.rt.makeString(sp));
                    _ = self.rt.setPropStr(meta_obj, "dirname", self.rt.makeString(dir));
                    _ = self.rt.setGlobal("__esmExports", DynVal.fromGcRef(exp_obj));
                    _ = self.rt.setGlobal("__importMeta", DynVal.fromGcRef(meta_obj));
                    _ = self.rt.setGlobal("__esmCurDir", self.rt.makeString(dir));
                    self.beginEvalSource(body);
                    return if (self.exited) .exited else .yielded;
                }
                // Wrap CJS script files in CommonJS module scope (`__filename`, `__dirname`, `module`, `exports`, `require`).
                var wrapped: arena_mod.PalVec(u8) = .{};
                defer wrapped.deinit(self.arena);
                _ = wrapped.appendSlice(self.arena, "(function(){ const __filename = ");
                _ = wrapped.append(self.arena, '"');
                for (sp) |ch| {
                    if (ch == '\\' or ch == '"') _ = wrapped.append(self.arena, '\\');
                    _ = wrapped.append(self.arena, ch);
                }
                _ = wrapped.appendSlice(self.arena, "\"; const __dirname = \"");
                for (dir) |ch| {
                    if (ch == '\\' or ch == '"') _ = wrapped.append(self.arena, '\\');
                    _ = wrapped.append(self.arena, ch);
                }
                _ = wrapped.appendSlice(self.arena, "\"; const module = { id: __filename, filename: __filename, exports: {}, loaded: false }; const exports = module.exports; const require = globalThis.__mohabbatMakeRequire(__dirname);\n");
                _ = wrapped.appendSlice(self.arena, body);
                _ = wrapped.appendSlice(self.arena, "\nmodule.loaded = true; })();\n");
                self.beginEvalSource(wrapped.items);
                return if (self.exited) .exited else .yielded;
            },
            .running => {
                if (self.hasMainFiberOvWait()) return .suspended;
                if (self.pending_io.kind != .none) {
                    if (!self.pollPendingIo()) return .suspended;
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    self.rt.active_fiber = &self.fiber;
                    self.rt.active_env = &self.env;
                    if (self.rt.hasSuspendedAsync()) {
                        self.rt.allow_stackless_push = true;
                        defer self.rt.allow_stackless_push = false;
                        self.rt.resumeSuspendedAsync(
                            !failed,
                            if (failed) self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "io", self.pending_io.path_buf.items) else res,
                        );
                        // Wake main fiber if it had parked waiting for `pending_io` to free up.
                        if (self.fiber.state == .suspended) self.fiber.state = .ready;
                        return .yielded;
                    } else if (failed) {
                        const err_v = self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "io", self.pending_io.path_buf.items);
                        if (self.rt.throwException(err_v) == .trap) {
                            if (self.repl_eval_active) {
                                self.finishReplResult(false, 0);
                                self.fiber_active = false;
                                self.phase = self.return_phase;
                                return .yielded;
                            }
                            var ebuf: arena_mod.PalVec(u8) = .{};
                            defer ebuf.deinit(self.arena);
                            self.rt.formatValue(self.rt.last_exception, &ebuf);
                            _ = ebuf.append(self.arena, '\n');
                            self.writeStream(true, ebuf.items);
                            self.finishExit(1);
                            return .exited;
                        }
                        self.fiber.state = .ready;
                    } else {
                        _ = self.fiber.resumeWithHostResult(res.bits);
                    }
                }
                if (!self.rt.awaiting_promise.isNull()) {
                    const pr = self.rt.awaiting_promise;
                    self.rt.drainMicrotasks();
                    if (JsPromise.state(&self.rt.heap, pr) == JsPromise.STATE_PENDING) {
                        return .suspended;
                    }
                    const pval = JsPromise.value(&self.rt.heap, pr);
                    self.rt.awaiting_promise = GcRef.null_ref;
                    _ = self.fiber.resumeWithHostResult(pval.bits);
                }
                self.rt.active_fiber = &self.fiber;
                self.rt.active_env = &self.env;
                self.rt.allow_stackless_push = true;
                const st = despatch.runFiber(&self.env, &self.fiber);
                self.rt.allow_stackless_push = false;
                switch (st) {
                    .suspended => {
                        // Cooperative safepoint budget exhaustion (0xFFFF) with no pending I/O:
                        // stay runnable and yield a turn rather than parking as quiescent.
                        if (self.pending_io.kind == .none and self.rt.awaiting_promise.isNull() and self.fiber.suspend_reason == 0xFFFF) {
                            self.fiber.state = .ready;
                            self.fiber.budget_remaining = 10_000;
                            return .yielded;
                        }
                        return .suspended;
                    },
                    .trapped => {
                        if (self.exited) return .exited;
                        if (self.pending_react) |pr| {
                            self.pending_react = null;
                            const exc = if (self.rt.has_exception) self.rt.last_exception else DynVal.undefined_val;
                            self.rt.has_exception = false;
                            self.rt.finishPromiseReaction(pr.next_p, pr.is_fulfill, pr.is_finally, pr.orig_val, true, exc);
                            self.fiber_active = false;
                            self.phase = self.return_phase;
                            return .yielded;
                        }
                        if (self.repl_eval_active) {
                            self.finishReplResult(false, 0);
                            self.fiber_active = false;
                            self.phase = self.return_phase;
                            return .yielded;
                        }
                        if (self.rt.has_exception) {
                            var ebuf: arena_mod.PalVec(u8) = .{};
                            defer ebuf.deinit(self.arena);
                            self.rt.formatValue(self.rt.last_exception, &ebuf);
                            _ = ebuf.append(self.arena, '\n');
                            self.writeStream(true, ebuf.items);
                        }
                        self.finishExit(1);
                        return .exited;
                    },
                    .completed => {
                        if (self.pending_react) |pr| {
                            self.pending_react = null;
                            self.rt.finishPromiseReaction(pr.next_p, pr.is_fulfill, pr.is_finally, pr.orig_val, false, .{ .bits = self.fiber.return_value });
                        } else if (self.repl_eval_active) {
                            self.finishReplResult(true, self.fiber.return_value);
                        } else if (self.print_result) {
                            var out_b: arena_mod.PalVec(u8) = .{};
                            defer out_b.deinit(self.arena);
                            self.rt.formatValue(.{ .bits = self.fiber.return_value }, &out_b);
                            _ = out_b.append(self.arena, '\n');
                            self.writeStream(false, out_b.items);
                        }
                        self.fiber_active = false;
                        self.phase = self.return_phase;
                        return .yielded;
                    },
                    else => return .yielded,
                }
            },
            .draining_timers => {
                // 0. Poll any `async` function fiber suspended on `pending_io`!
                if (self.rt.hasSuspendedAsync() and self.pending_io.kind != .none) {
                    if (!self.pollPendingIo()) return .suspended;
                    const failed = self.pending_io.failed;
                    const err_code = self.pending_io.last_errno;
                    const res = self.pending_io.result_val;
                    self.pending_io.kind = .none;
                    self.pending_io.completed = false;
                    self.pending_io.failed = false;
                    self.ensureEnvReady();
                    self.rt.active_fiber = &self.fiber;
                    self.rt.active_env = &self.env;
                    self.rt.allow_stackless_push = true;
                    defer self.rt.allow_stackless_push = false;
                    self.rt.resumeSuspendedAsync(
                        !failed,
                        if (failed) self.makeSystemError(if (err_code != 0) err_code else pal_abi.ERROR_IO, "io", self.pending_io.path_buf.items) else res,
                    );
                    if (self.exited) return .exited;
                    return .yielded;
                }
                self.rt.active_fiber = &self.fiber;
                self.rt.active_env = &self.env;
                // 1. Drain process.nextTick queue strictly ahead of Promise microtasks.
                if (self.next_ticks.items.len > 0) {
                    const nt = self.next_ticks.items[0];
                    const rem = self.next_ticks.items.len - 1;
                    if (rem > 0) std.mem.copyForwards(NextTickEntry, self.next_ticks.items[0..rem], self.next_ticks.items[1..]);
                    self.next_ticks.items.len = rem;
                    self.invokeWithArgsArr(nt.cb, nt.args_arr);
                    if (self.exited) return .exited;
                    return .yielded;
                }
                // 2. Drain Promise microtasks one at a time on `self.fiber` so they can suspend!
                if (self.rt.microtasks.items.len > 0) {
                    const mt = self.rt.microtasks.items[0];
                    const rem = self.rt.microtasks.items.len - 1;
                    if (rem > 0) std.mem.copyForwards(js_runtime.Microtask, self.rt.microtasks.items[0..rem], self.rt.microtasks.items[1..]);
                    self.rt.microtasks.items.len = rem;
                    if (self.rt.unpackPromiseReact(mt.cb)) |info| {
                        if (!info.cb.isNonNullGcRef()) {
                            self.rt.settlePromiseAndQueue(info.next_p, info.is_fulfill, mt.arg);
                        } else {
                            self.pending_react = .{
                                .next_p = info.next_p,
                                .is_fulfill = info.is_fulfill,
                                .is_finally = info.is_finally,
                                .orig_val = mt.arg,
                            };
                            const call_args = if (info.is_finally) &[_]DynVal{} else &[_]DynVal{mt.arg};
                            var sync_out: DynVal = DynVal.undefined_val;
                            const prev_exc = self.rt.has_exception;
                            self.rt.has_exception = false;
                            if (!self.beginInvokeOnFiber(info.cb, call_args, .draining_timers, &sync_out)) {
                                self.pending_react = null;
                                const threw = self.rt.has_exception;
                                const exc = self.rt.last_exception;
                                self.rt.has_exception = prev_exc;
                                self.rt.finishPromiseReaction(info.next_p, info.is_fulfill, info.is_finally, mt.arg, threw, if (threw) exc else sync_out);
                            }
                        }
                    } else {
                        const args = [_]DynVal{mt.arg};
                        _ = self.beginInvokeOnFiber(mt.cb, &args, .draining_timers, null);
                    }
                    if (self.exited) return .exited;
                    return .yielded;
                }
                // 3. Drain setImmediate queue.
                while (self.immediates.items.len > 0) {
                    const t = self.immediates.items[0];
                    const rem = self.immediates.items.len - 1;
                    if (rem > 0) std.mem.copyForwards(*PendingTimer, self.immediates.items[0..rem], self.immediates.items[1..]);
                    self.immediates.items.len = rem;
                    const cb = t.callback;
                    const aa = t.args_arr;
                    const was_cancelled = t.cancelled;
                    self.releaseTimer(t);
                    if (was_cancelled) continue;
                    self.invokeWithArgsArr(cb, aa);
                    if (self.exited) return .exited;
                    return .yielded;
                }
                // 4. Drain ready setTimeout/setInterval timers; only ref'd timers keep the loop alive!
                var any_refed_pending = self.async_ops.items.len > 0 or self.ov_waits.items.len > 0;
                var i: usize = 0;
                while (i < self.timers.items.len) {
                    const t = self.timers.items[i];
                    if (t.cancelled) {
                        self.releaseTimer(t);
                        self.timers.items[i] = self.timers.items[self.timers.items.len - 1];
                        self.timers.items.len -= 1;
                        continue;
                    }
                    const flags = @atomicLoad(u32, &t.ov.flags, .acquire);
                    if ((flags & pal_abi.FLAG_COMPLETED) != 0) {
                        const cb = t.callback;
                        const aa = t.args_arr;
                        if (t.repeating) {
                            t.ov = .{};
                            self.abi.timer_set(&t.ov, t.delay_ms);
                        } else {
                            self.releaseTimer(t);
                            self.timers.items[i] = self.timers.items[self.timers.items.len - 1];
                            self.timers.items.len -= 1;
                        }
                        self.invokeWithArgsArr(cb, aa);
                        if (self.exited) return .exited;
                        return .yielded;
                    }
                    if (t.refed) any_refed_pending = true;
                    i += 1;
                }
                if (any_refed_pending) return .suspended;
                if (self.repl_mode) {
                    self.writeStream(false, "> ");
                    self.script_ov = .{};
                    self.phase = .repl_reading;
                    self.startStdinRead(&self.script_ov, &self.script_chunk);
                    return .suspended;
                }
                self.finishExit(self.exit_code);
                return .exited;
            },
            .repl_reading => {
                if ((@atomicLoad(u32, &self.script_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return .suspended;
                if (self.script_ov.@"error" != 0 or self.script_ov.result_ext == 0) {
                    if (self.repl_line.items.len > 0) {
                        _ = self.evalReplLine(self.repl_line.items);
                        self.repl_line.clearRetainingCapacity();
                    }
                    self.finishExit(0);
                    return .exited;
                }
                const n: usize = @intCast(@min(self.script_ov.result_ext, self.script_chunk.len));
                const is_tty = self.isStdinTty();
                var ci: usize = 0;
                while (ci < n) : (ci += 1) {
                    const b = self.script_chunk[ci];
                    // ANSI escape sequence state machine (CSI \x1b[...] and SS3 \x1bO...)
                    if (self.repl_esc_state == 1) {
                        if (b == '[') {
                            self.repl_esc_state = 2;
                            self.repl_csi_param = 0;
                        } else if (b == 'O') {
                            self.repl_esc_state = 3;
                        } else {
                            self.repl_esc_state = 0;
                        }
                        continue;
                    } else if (self.repl_esc_state == 2) {
                        if (b >= '0' and b <= '9') {
                            self.repl_csi_param = self.repl_csi_param *| 10 +| (b - '0');
                            continue;
                        }
                        if (b == ';' or b == '?') continue;
                        const param = self.repl_csi_param;
                        self.repl_esc_state = 0;
                        self.repl_csi_param = 0;
                        switch (b) {
                            'A' => self.handleReplUp(),
                            'B' => self.handleReplDown(),
                            'C' => {
                                if (self.repl_cursor < self.repl_line.items.len) {
                                    self.repl_cursor += 1;
                                    self.redrawReplLine();
                                }
                            },
                            'D' => {
                                if (self.repl_cursor > 0) {
                                    self.repl_cursor -= 1;
                                    self.redrawReplLine();
                                }
                            },
                            'H' => {
                                self.repl_cursor = 0;
                                self.redrawReplLine();
                            },
                            'F' => {
                                self.repl_cursor = self.repl_line.items.len;
                                self.redrawReplLine();
                            },
                            '~' => {
                                if (param == 1 or param == 7) {
                                    self.repl_cursor = 0;
                                    self.redrawReplLine();
                                } else if (param == 4 or param == 8) {
                                    self.repl_cursor = self.repl_line.items.len;
                                    self.redrawReplLine();
                                } else if (param == 3) {
                                    // Delete key
                                    if (self.repl_cursor < self.repl_line.items.len) {
                                        var k = self.repl_cursor;
                                        while (k + 1 < self.repl_line.items.len) : (k += 1) {
                                            self.repl_line.items[k] = self.repl_line.items[k + 1];
                                        }
                                        self.repl_line.items.len -= 1;
                                        self.redrawReplLine();
                                    }
                                }
                            },
                            else => {},
                        }
                        continue;
                    } else if (self.repl_esc_state == 3) {
                        self.repl_esc_state = 0;
                        switch (b) {
                            'A' => self.handleReplUp(),
                            'B' => self.handleReplDown(),
                            'C' => {
                                if (self.repl_cursor < self.repl_line.items.len) {
                                    self.repl_cursor += 1;
                                    self.redrawReplLine();
                                }
                            },
                            'D' => {
                                if (self.repl_cursor > 0) {
                                    self.repl_cursor -= 1;
                                    self.redrawReplLine();
                                }
                            },
                            'H' => {
                                self.repl_cursor = 0;
                                self.redrawReplLine();
                            },
                            'F' => {
                                self.repl_cursor = self.repl_line.items.len;
                                self.redrawReplLine();
                            },
                            else => {},
                        }
                        continue;
                    }

                    if (b == 0x1b) {
                        self.repl_esc_state = 1;
                        continue;
                    } else if (b == 0x04) {
                        // Ctrl+D: exit on empty line, delete char under cursor otherwise
                        if (self.repl_line.items.len == 0) {
                            if (is_tty) self.writeStream(false, "\r\n");
                            self.finishExit(0);
                            return .exited;
                        } else if (self.repl_cursor < self.repl_line.items.len) {
                            var k = self.repl_cursor;
                            while (k + 1 < self.repl_line.items.len) : (k += 1) {
                                self.repl_line.items[k] = self.repl_line.items[k + 1];
                            }
                            self.repl_line.items.len -= 1;
                            self.redrawReplLine();
                        }
                    } else if (b == 0x03) {
                        // Ctrl+C: cancel current line
                        self.repl_line.clearRetainingCapacity();
                        self.repl_cursor = 0;
                        self.repl_hist_idx = self.repl_history.items.len;
                        self.writeStream(false, "^C\r\n> ");
                    } else if (b == 0x01) {
                        // Ctrl+A: Home
                        self.repl_cursor = 0;
                        self.redrawReplLine();
                    } else if (b == 0x05) {
                        // Ctrl+E: End
                        self.repl_cursor = self.repl_line.items.len;
                        self.redrawReplLine();
                    } else if (b == 0x0b) {
                        // Ctrl+K: kill to end of line
                        self.repl_line.items.len = self.repl_cursor;
                        self.redrawReplLine();
                    } else if (b == 0x15) {
                        // Ctrl+U: kill before cursor
                        if (self.repl_cursor > 0) {
                            const rem = self.repl_line.items.len - self.repl_cursor;
                            for (0..rem) |k| self.repl_line.items[k] = self.repl_line.items[self.repl_cursor + k];
                            self.repl_line.items.len = rem;
                            self.repl_cursor = 0;
                            self.redrawReplLine();
                        }
                    } else if (b == 0x17) {
                        // Ctrl+W: delete word before cursor
                        if (self.repl_cursor > 0) {
                            var p = self.repl_cursor;
                            while (p > 0 and self.repl_line.items[p - 1] == ' ') p -= 1;
                            while (p > 0 and self.repl_line.items[p - 1] != ' ') p -= 1;
                            const rem = self.repl_line.items.len - self.repl_cursor;
                            for (0..rem) |k| self.repl_line.items[p + k] = self.repl_line.items[self.repl_cursor + k];
                            self.repl_line.items.len = p + rem;
                            self.repl_cursor = p;
                            self.redrawReplLine();
                        }
                    } else if (b == 0x0c) {
                        // Ctrl+L: clear screen
                        if (is_tty) self.writeStream(false, "\x1b[2J\x1b[H");
                        self.redrawReplLine();
                    } else if (b == 0x09) {
                        // Tab completion
                        if (is_tty) self.handleReplTab();
                    } else if (b == 0x7f or b == 0x08) {
                        if (self.repl_cursor > 0) {
                            var k = self.repl_cursor - 1;
                            while (k + 1 < self.repl_line.items.len) : (k += 1) {
                                self.repl_line.items[k] = self.repl_line.items[k + 1];
                            }
                            self.repl_line.items.len -= 1;
                            self.repl_cursor -= 1;
                            self.redrawReplLine();
                        }
                    } else if (b == '\r' or b == '\n') {
                        if (b == '\r' and ci + 1 < n and self.script_chunk[ci + 1] == '\n') ci += 1;
                        if (is_tty) self.writeStream(false, "\r\n");
                        const should_exit = self.evalReplLine(self.repl_line.items);
                        self.repl_line.clearRetainingCapacity();
                        self.repl_cursor = 0;
                        self.repl_hist_idx = self.repl_history.items.len;
                        if (should_exit) return .exited;
                        if (self.phase == .running) return .yielded;
                        self.writeStream(false, "> ");
                    } else if (b >= 0x20) {
                        if (self.repl_cursor == self.repl_line.items.len) {
                            _ = self.repl_line.append(self.arena, b);
                            self.repl_cursor += 1;
                            if (is_tty) {
                                const ch = [1]u8{b};
                                self.writeStream(false, &ch);
                            }
                        } else {
                            _ = self.repl_line.append(self.arena, 0);
                            var k = self.repl_line.items.len - 1;
                            while (k > self.repl_cursor) : (k -= 1) {
                                self.repl_line.items[k] = self.repl_line.items[k - 1];
                            }
                            self.repl_line.items[self.repl_cursor] = b;
                            self.repl_cursor += 1;
                            self.redrawReplLine();
                        }
                    }
                }
                self.script_ov = .{};
                self.startStdinRead(&self.script_ov, &self.script_chunk);
                return .suspended;
            },
            .reading_stdin_script => {
                const flags = @atomicLoad(u32, &self.script_ov.flags, .acquire);
                if ((flags & pal_abi.FLAG_COMPLETED) == 0) return .suspended;
                const n: usize = if (self.script_ov.@"error" == 0) @intCast(@min(self.script_ov.result_ext, self.script_chunk.len)) else 0;
                if (n > 0) {
                    _ = self.script_src.appendSlice(self.arena, self.script_chunk[0..n]);
                    self.script_ov = .{};
                    self.startStdinRead(&self.script_ov, &self.script_chunk);
                    return .yielded;
                }
                var body = self.script_src.items;
                if (body.len == 0) {
                    self.finishExit(0);
                    return .exited;
                }
                if (body.len >= 2 and body[0] == '#' and body[1] == '!') {
                    if (std.mem.indexOfScalar(u8, body, '\n')) |nl| body = body[nl + 1 ..];
                }
                self.beginEvalSource(body);
                return if (self.exited) .exited else .yielded;
            },
            .uninit, .exited => return .exited,
        }
    }
};

test "NodeGuest boots real self_hosted.js and node_stdlib.js and runs path, url, events, assert, crypto, zlib, and timers" {
    const TestPal = struct {
        var out_buf: [2048]u8 = undefined;
        var out_len: usize = 0;
        var err_buf: [2048]u8 = undefined;
        var err_len: usize = 0;

        fn dummyAlloc(_: usize, _: usize, _: u32) callconv(pal_abi.pal_cc) ?[*]u8 {
            return null;
        }
        fn dummyProtect(_: [*]u8, _: usize, _: u32) callconv(pal_abi.pal_cc) i32 {
            return 0;
        }
        fn dummyFree(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyFlush(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyPanic(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) noreturn {
            @trap();
        }
        fn dummyDebug(_: i32) callconv(pal_abi.pal_cc) void {}
        fn dummyExit(_: i32, _: ?*const pal_abi.ReloadRequest) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyTime() callconv(pal_abi.pal_cc) u64 {
            return 1_000_000_000;
        }
        fn dummyRand(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
            for (0..n) |i| p[i] = @truncate(i +% 1);
        }
        fn dummyStr(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u64 {
            return 0;
        }
        fn dummySetCwd(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyPlat(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyTimer(ov: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyCancel(_: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {}
        fn dummyRead(ov: *pal_abi.Overlapped, _: u64, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyWrite(ov: *pal_abi.Overlapped, h: u64, p: [*]const u8, n: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1) {
                const cp = @min(n, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + cp], p[0..cp]);
                out_len += cp;
            } else if (h == 2) {
                const cp = @min(n, err_buf.len - err_len);
                @memcpy(err_buf[err_len .. err_len + cp], p[0..cp]);
                err_len += cp;
            }
            ov.result_ext = n;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummySeek(ov: *pal_abi.Overlapped, _: u64, _: i64, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyTrunc(ov: *pal_abi.Overlapped, _: u64, _: i64) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyClose(_: u64) callconv(pal_abi.pal_cc) void {}
        fn dummyOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void {
            ov.@"error" = pal_abi.ERROR_NOENT;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.@"error" = pal_abi.ERROR_NOENT;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyLink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyReadlink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyChmod(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyTimes(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: i64, _: u32, _: i64, _: u32, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyRename(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyNetOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: u32) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyNetAccept(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyNetLookup(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyProcSpawn(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyProcWait(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyProcPipe(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyProcSig(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyIsatty(_: u32) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyTtySize(_: u64) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyTtySetSize(_: u64, _: u32, _: u32) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
        fn dummyTtyMode(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummySigWait(_: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyCertVerify(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummySysWait(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
    };
    TestPal.out_len = 0;
    TestPal.err_len = 0;

    const abi: pal_abi.PalAbiTable = .{
        .wasm_bytes = null,
        .wasm_len = 0,
        .kwemu_bytes = null,
        .kwemu_len = 0,
        .alloc_mem = TestPal.dummyAlloc,
        .protect_mem = TestPal.dummyProtect,
        .free_mem = TestPal.dummyFree,
        .flush_icache = TestPal.dummyFlush,
        .host_panic = TestPal.dummyPanic,
        .rusticated_debug = TestPal.dummyDebug,
        .process_exit = TestPal.dummyExit,
        .get_time = TestPal.dummyTime,
        .get_random = TestPal.dummyRand,
        .get_args = TestPal.dummyStr,
        .get_env = TestPal.dummyStr,
        .get_cwd = TestPal.dummyStr,
        .set_cwd = TestPal.dummySetCwd,
        .get_platform_info = TestPal.dummyPlat,
        .timer_set = TestPal.dummyTimer,
        .cancel = TestPal.dummyCancel,
        .read = TestPal.dummyRead,
        .write = TestPal.dummyWrite,
        .seek = TestPal.dummySeek,
        .handle_truncate = TestPal.dummyTrunc,
        .handle_close = TestPal.dummyClose,
        .path_open = TestPal.dummyOpen,
        .dir_read = TestPal.dummyRead,
        .path_stat = TestPal.dummyStat,
        .path_link = TestPal.dummyLink,
        .path_symlink = TestPal.dummyLink,
        .path_readlink = TestPal.dummyReadlink,
        .path_chmod = TestPal.dummyChmod,
        .path_set_times = TestPal.dummyTimes,
        .path_remove = TestPal.dummyOpen,
        .path_mkdir = TestPal.dummyOpen,
        .path_rename = TestPal.dummyRename,
        .net_open = TestPal.dummyNetOpen,
        .net_accept = TestPal.dummyNetAccept,
        .net_lookup = TestPal.dummyNetLookup,
        .net_cert_verify = TestPal.dummyCertVerify,
        .process_spawn = TestPal.dummyProcSpawn,
        .process_pipe = TestPal.dummyProcPipe,
        .process_wait = TestPal.dummyProcWait,
        .process_signal = TestPal.dummyProcSig,
        .signal_wait = TestPal.dummySigWait,
        .tty_set_mode = TestPal.dummyTtyMode,
        .tty_get_size = TestPal.dummyTtySize,
        .tty_set_size = TestPal.dummyTtySetSize,
        .fd_isatty = TestPal.dummyIsatty,
        .system_info_wait = TestPal.dummySysWait,
        .watch_read = TestPal.dummyRead,
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest.deinit();

    const argv = [_][]const u8{
        "node",
        "-e",
        "const path = require('node:path'); const zlib = require('node:zlib'); const crypto = require('node:crypto'); const u = new URL('https://example.com/a?x=1'); const gz = zlib.gzipSync(Buffer.from('hello')); const unz = zlib.gunzipSync(gz).toString('utf8'); const h = crypto.createHash('sha256').update('abc').digest('hex').slice(0, 8); console.log(path.join('/a', 'b') + '|' + u.hostname + '|' + unz + '|' + h);",
    };
    guest.start(&argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        _ = guest.step(10000);
    }
    if (guest.exit_code != 0) {
        std.debug.print("NodeGuest stderr: {s}\n", .{TestPal.err_buf[0..TestPal.err_len]});
    }
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
    try std.testing.expectEqualStrings("/a/b|example.com|hello|ba7816bf\n", TestPal.out_buf[0..TestPal.out_len]);
}

test "NodeGuest supports ESM import/export/import.meta and interactive REPL" {
    const ReplPal = struct {
        var out_buf: [4096]u8 = undefined;
        var out_len: usize = 0;
        var err_buf: [4096]u8 = undefined;
        var err_len: usize = 0;
        var in_pos: usize = 0;
        const in_script = "const a = 21;\na * 2\n_ + 8\n.exit\n";

        fn dummyAlloc(_: usize, _: usize, _: u32) callconv(pal_abi.pal_cc) ?[*]u8 { return null; }
        fn dummyProtect(_: [*]u8, _: usize, _: u32) callconv(pal_abi.pal_cc) i32 { return 0; }
        fn dummyFree(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyFlush(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyPanic(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) noreturn { unreachable; }
        fn dummyDebug(_: i32) callconv(pal_abi.pal_cc) void {}
        fn dummyExit(_: i32, _: ?*const pal_abi.ReloadRequest) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTime() callconv(pal_abi.pal_cc) u64 { return 1_700_000_000_000_000_000; }
        fn dummyRand(buf: [*]u8, len: usize) callconv(pal_abi.pal_cc) void {
            for (0..len) |i| buf[i] = @truncate(i +% 1);
        }
        fn dummyStr(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u64 { return 0; }
        fn dummySetCwd(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyPlat(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTimer(ov: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyCancel(_: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {}
        fn dummyRead(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 0 and in_pos < in_script.len) {
                const nl = std.mem.indexOfScalarPos(u8, in_script, in_pos, '\n') orelse in_script.len;
                const end = @min(in_script.len, nl + 1);
                const n = @min(len, end - in_pos);
                @memcpy(buf[0..n], in_script[in_pos .. in_pos + n]);
                in_pos += n;
                ov.result_ext = n;
            } else {
                ov.result_ext = 0;
            }
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyWrite(ov: *pal_abi.Overlapped, h: u64, buf: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1) {
                const n = @min(len, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + n], buf[0..n]);
                out_len += n;
            } else if (h == 2) {
                const n = @min(len, err_buf.len - err_len);
                @memcpy(err_buf[err_len .. err_len + n], buf[0..n]);
                err_len += n;
            }
            ov.result_ext = len;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummySeek(ov: *pal_abi.Overlapped, _: u64, _: i64, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyTrunc(ov: *pal_abi.Overlapped, _: u64, _: i64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyClose(_: u64) callconv(pal_abi.pal_cc) void {}
        fn dummyOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void { ov.@"error" = 2; ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.@"error" = 2; ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyLink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyReadlink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyChmod(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyTimes(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: i64, _: u32, _: i64, _: u32, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyRename(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetAccept(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetLookup(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcSpawn(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcWait(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcPipe(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcSig(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyIsatty(_: u32) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtySize(_: u64) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtySetSize(_: u64, _: u32, _: u32) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtyMode(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummySigWait(_: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyCertVerify(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummySysWait(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
    };
    ReplPal.out_len = 0;
    ReplPal.err_len = 0;
    ReplPal.in_pos = 0;

    const abi: pal_abi.PalAbiTable = .{
        .wasm_bytes = null, .wasm_len = 0, .kwemu_bytes = null, .kwemu_len = 0,
        .alloc_mem = ReplPal.dummyAlloc, .protect_mem = ReplPal.dummyProtect, .free_mem = ReplPal.dummyFree,
        .flush_icache = ReplPal.dummyFlush, .host_panic = ReplPal.dummyPanic, .rusticated_debug = ReplPal.dummyDebug,
        .process_exit = ReplPal.dummyExit, .get_time = ReplPal.dummyTime, .get_random = ReplPal.dummyRand,
        .get_args = ReplPal.dummyStr, .get_env = ReplPal.dummyStr, .get_cwd = ReplPal.dummyStr,
        .set_cwd = ReplPal.dummySetCwd, .get_platform_info = ReplPal.dummyPlat, .timer_set = ReplPal.dummyTimer,
        .cancel = ReplPal.dummyCancel, .read = ReplPal.dummyRead, .write = ReplPal.dummyWrite,
        .seek = ReplPal.dummySeek, .handle_truncate = ReplPal.dummyTrunc, .handle_close = ReplPal.dummyClose,
        .path_open = ReplPal.dummyOpen, .dir_read = ReplPal.dummyRead, .path_stat = ReplPal.dummyStat,
        .path_link = ReplPal.dummyLink, .path_symlink = ReplPal.dummyLink, .path_readlink = ReplPal.dummyReadlink,
        .path_chmod = ReplPal.dummyChmod, .path_set_times = ReplPal.dummyTimes, .path_remove = ReplPal.dummyOpen,
        .path_mkdir = ReplPal.dummyOpen, .path_rename = ReplPal.dummyRename, .net_open = ReplPal.dummyNetOpen,
        .net_accept = ReplPal.dummyNetAccept, .net_lookup = ReplPal.dummyNetLookup, .net_cert_verify = ReplPal.dummyCertVerify,
        .process_spawn = ReplPal.dummyProcSpawn, .process_pipe = ReplPal.dummyProcPipe, .process_wait = ReplPal.dummyProcWait,
        .process_signal = ReplPal.dummyProcSig, .signal_wait = ReplPal.dummySigWait, .tty_set_mode = ReplPal.dummyTtyMode,
        .tty_get_size = ReplPal.dummyTtySize, .tty_set_size = ReplPal.dummyTtySetSize, .fd_isatty = ReplPal.dummyIsatty,
        .system_info_wait = ReplPal.dummySysWait, .watch_read = ReplPal.dummyRead,
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // 1. Test interactive REPL (-i)
    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest.deinit();
    const repl_argv = [_][]const u8{ "node", "-i" };
    guest.start(&repl_argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        _ = guest.step(10000);
    }
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
    const repl_out = ReplPal.out_buf[0..ReplPal.out_len];
    try std.testing.expect(std.mem.indexOf(u8, repl_out, "42") != null);
    try std.testing.expect(std.mem.indexOf(u8, repl_out, "50") != null);

    // 2. Test ESM import/export + import.meta
    ReplPal.out_len = 0;
    ReplPal.err_len = 0;
    const guest2 = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest2.deinit();
    const esm_argv = [_][]const u8{
        "node",
        "-e",
        "import path from 'node:path'; export const answer = 42; console.log(path.basename('/x/y.mjs') + ':' + answer + ':' + typeof import.meta.url);",
    };
    guest2.start(&esm_argv, &.{});
    steps = 0;
    while (!guest2.exited and steps < 500) : (steps += 1) {
        _ = guest2.step(10000);
    }
    try std.testing.expectEqual(@as(i32, 0), guest2.exit_code);
    try std.testing.expectEqualStrings("y.mjs:42:string\n", ReplPal.out_buf[0..ReplPal.out_len]);
}

test "NodeGuest multi-tick async resumability across nested JS calls, eval, timers, microtasks, and async functions" {
    const SlowPal = struct {
        var out_buf: [2048]u8 = undefined;
        var out_len: usize = 0;
        var err_buf: [2048]u8 = undefined;
        var err_len: usize = 0;

        // Deferred Overlapped queue: ops do NOT complete until `pumpDeferred()` is called!
        const DeferredOp = struct {
            ov: *pal_abi.Overlapped,
            kind: u8, // 1=open, 2=read, 3=timer
            buf: ?[*]u8 = null,
            len: usize = 0,
            read_done: bool = false,
        };
        var pending: [16]DeferredOp = undefined;
        var pending_len: usize = 0;
        var read_off: usize = 0;
        var suspend_count: u32 = 0;
        const slow_payload = "SLOWOK";

        fn pushDeferred(op: DeferredOp) void {
            if (pending_len < pending.len) {
                pending[pending_len] = op;
                pending_len += 1;
            }
        }

        fn pumpDeferred() void {
            if (pending_len == 0) return;
            const op = pending[0];
            for (1..pending_len) |i| pending[i - 1] = pending[i];
            pending_len -= 1;
            if (op.kind == 1) {
                read_off = 0;
                op.ov.result_ext = 55;
                op.ov.@"error" = 0;
                @atomicStore(u32, &op.ov.flags, pal_abi.FLAG_COMPLETED, .release);
            } else if (op.kind == 2) {
                const rem = slow_payload.len - read_off;
                const n = @min(rem, op.len);
                if (n > 0) {
                    @memcpy(op.buf.?[0..n], slow_payload[read_off .. read_off + n]);
                    read_off += n;
                }
                op.ov.result_ext = n;
                op.ov.@"error" = 0;
                @atomicStore(u32, &op.ov.flags, pal_abi.FLAG_COMPLETED, .release);
            } else if (op.kind == 3) {
                op.ov.@"error" = 0;
                @atomicStore(u32, &op.ov.flags, pal_abi.FLAG_COMPLETED, .release);
            }
        }

        fn dummyAlloc(_: usize, _: usize, _: u32) callconv(pal_abi.pal_cc) ?[*]u8 { return null; }
        fn dummyProtect(_: [*]u8, _: usize, _: u32) callconv(pal_abi.pal_cc) i32 { return 0; }
        fn dummyFree(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyFlush(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {}
        fn dummyPanic(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) noreturn { @trap(); }
        fn dummyDebug(_: i32) callconv(pal_abi.pal_cc) void {}
        fn dummyExit(_: i32, _: ?*const pal_abi.ReloadRequest) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTime() callconv(pal_abi.pal_cc) u64 { return 1_000_000_000; }
        fn dummyRand(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void { for (0..n) |i| p[i] = @truncate(i +% 1); }
        fn dummyStr(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u64 { return 0; }
        fn dummySetCwd(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyPlat(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn slowTimer(ov: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void {
            pushDeferred(.{ .ov = ov, .kind = 3 });
        }
        fn dummyCancel(_: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {}
        fn slowRead(ov: *pal_abi.Overlapped, h: u64, p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
            if (h == 55) {
                pushDeferred(.{ .ov = ov, .kind = 2, .buf = p, .len = n });
                return;
            }
            ov.result_ext = 0;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyWrite(ov: *pal_abi.Overlapped, h: u64, p: [*]const u8, n: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1) {
                const cp = @min(n, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + cp], p[0..cp]);
                out_len += cp;
            } else if (h == 2) {
                const cp = @min(n, err_buf.len - err_len);
                @memcpy(err_buf[err_len .. err_len + cp], p[0..cp]);
                err_len += cp;
            }
            ov.result_ext = n;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummySeek(ov: *pal_abi.Overlapped, _: u64, _: i64, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyTrunc(ov: *pal_abi.Overlapped, _: u64, _: i64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyClose(_: u64) callconv(pal_abi.pal_cc) void {}
        fn slowOpen(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, _: u32) callconv(pal_abi.pal_cc) void {
            if (std.mem.eql(u8, p[0..n], "/slow.txt")) {
                pushDeferred(.{ .ov = ov, .kind = 1 });
                return;
            }
            ov.@"error" = pal_abi.ERROR_NOENT;
            ov.flags = pal_abi.FLAG_COMPLETED;
        }
        fn dummyStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.@"error" = 2; ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyLink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyReadlink(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyChmod(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyTimes(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: i64, _: u32, _: i64, _: u32, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyRename(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: u32) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetAccept(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyNetLookup(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcSpawn(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcWait(ov: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcPipe(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummyProcSig(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyIsatty(_: u32) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtySize(_: u64) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtySetSize(_: u64, _: u32, _: u32) callconv(pal_abi.pal_cc) u32 { return 0; }
        fn dummyTtyMode(_: u64, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummySigWait(_: *pal_abi.Overlapped, _: u32) callconv(pal_abi.pal_cc) void {}
        fn dummyCertVerify(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
        fn dummySysWait(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void { ov.flags = pal_abi.FLAG_COMPLETED; }
    };
    SlowPal.out_len = 0;
    SlowPal.err_len = 0;
    SlowPal.pending_len = 0;
    SlowPal.suspend_count = 0;

    const abi: pal_abi.PalAbiTable = .{
        .wasm_bytes = null, .wasm_len = 0, .kwemu_bytes = null, .kwemu_len = 0,
        .alloc_mem = SlowPal.dummyAlloc, .protect_mem = SlowPal.dummyProtect, .free_mem = SlowPal.dummyFree,
        .flush_icache = SlowPal.dummyFlush, .host_panic = SlowPal.dummyPanic, .rusticated_debug = SlowPal.dummyDebug,
        .process_exit = SlowPal.dummyExit, .get_time = SlowPal.dummyTime, .get_random = SlowPal.dummyRand,
        .get_args = SlowPal.dummyStr, .get_env = SlowPal.dummyStr, .get_cwd = SlowPal.dummyStr,
        .set_cwd = SlowPal.dummySetCwd, .get_platform_info = SlowPal.dummyPlat, .timer_set = SlowPal.slowTimer,
        .cancel = SlowPal.dummyCancel, .read = SlowPal.slowRead, .write = SlowPal.dummyWrite,
        .seek = SlowPal.dummySeek, .handle_truncate = SlowPal.dummyTrunc, .handle_close = SlowPal.dummyClose,
        .path_open = SlowPal.slowOpen, .dir_read = SlowPal.slowRead, .path_stat = SlowPal.dummyStat,
        .path_link = SlowPal.dummyLink, .path_symlink = SlowPal.dummyLink, .path_readlink = SlowPal.dummyReadlink,
        .path_chmod = SlowPal.dummyChmod, .path_set_times = SlowPal.dummyTimes, .path_remove = SlowPal.slowOpen,
        .path_mkdir = SlowPal.slowOpen, .path_rename = SlowPal.dummyRename, .net_open = SlowPal.dummyNetOpen,
        .net_accept = SlowPal.dummyNetAccept, .net_lookup = SlowPal.dummyNetLookup, .net_cert_verify = SlowPal.dummyCertVerify,
        .process_spawn = SlowPal.dummyProcSpawn, .process_pipe = SlowPal.dummyProcPipe, .process_wait = SlowPal.dummyProcWait,
        .process_signal = SlowPal.dummyProcSig, .signal_wait = SlowPal.dummySigWait, .tty_set_mode = SlowPal.dummyTtyMode,
        .tty_get_size = SlowPal.dummyTtySize, .tty_set_size = SlowPal.dummyTtySetSize, .fd_isatty = SlowPal.dummyIsatty,
        .system_info_wait = SlowPal.dummySysWait, .watch_read = SlowPal.slowRead,
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest.deinit();

    const js_src =
        \\const fs = require('node:fs');
        \\function h(tag) {
        \\  const v = fs.readFileSync('/slow.txt', 'utf8');
        \\  return tag + ':' + v;
        \\}
        \\function g(tag) { return h(tag); }
        \\function f(tag) { return g(tag); }
        \\console.log(f('deep'));
        \\console.log('eval:' + eval("fs.readFileSync('/slow.txt', 'utf8')"));
        \\Promise.resolve().then(() => {
        \\  console.log('micro:' + fs.readFileSync('/slow.txt', 'utf8'));
        \\});
        \\setTimeout(() => {
        \\  console.log('timer:' + fs.readFileSync('/slow.txt', 'utf8'));
        \\}, 1);
        \\async function af() {
        \\  return 'async:' + fs.readFileSync('/slow.txt', 'utf8');
        \\}
        \\af().then((v) => console.log(v));
        \\console.log('map:' + ['/slow.txt', '/slow.txt'].map((p) => fs.readFileSync(p, 'utf8')).join('+'));
        \\new Set(['/slow.txt']).forEach((p) => console.log('set:' + fs.readFileSync(p, 'utf8')));
        \\const sorted = [2, 1].sort((a, b) => { fs.readFileSync('/slow.txt', 'utf8'); return a - b; });
        \\console.log('sort:' + sorted.join(','));
        \\const holder = {};
        \\Object.defineProperty(holder, 'val', { set(x) { this._v = x + ':' + fs.readFileSync('/slow.txt', 'utf8'); } });
        \\holder.val = 'setprop';
        \\console.log(holder._v);
        \\async function af2() { return 'async2:' + fs.readFileSync('/slow.txt', 'utf8'); }
        \\af2().then((v) => console.log(v));
    ;

    const argv = [_][]const u8{ "node", "-e", js_src };
    guest.start(&argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        const st = guest.step(10000);
        if (st == .suspended) {
            SlowPal.suspend_count += 1;
            SlowPal.pumpDeferred();
        }
    }
    if (guest.exit_code != 0) {
        std.debug.print("SlowPal stderr: {s}\nstdout: {s}\n", .{ SlowPal.err_buf[0..SlowPal.err_len], SlowPal.out_buf[0..SlowPal.out_len] });
    }
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
    // Must have actually suspended across multiple ticks!
    try std.testing.expect(SlowPal.suspend_count >= 5);
    const out = SlowPal.out_buf[0..SlowPal.out_len];
    try std.testing.expect(std.mem.indexOf(u8, out, "deep:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "eval:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "micro:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "timer:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "async:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "map:SLOWOK+SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "set:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "sort:1,2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "setprop:SLOWOK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "async2:SLOWOK\n") != null);

    // 2. Generic Overlapped builtin bridge (sync & async) + String.prototype.replace fn replacer:
    // ZERO custom PendingIoKind state machines; concurrent async fibers suspend independently!
    const GenericOvHost = struct {
        const Item = struct {
            ov: *pal_abi.Overlapped,
            out_buf: [*]u8,
            out_cap: usize,
            tag: [16]u8 = @splat(0),
            tag_len: usize = 0,
        };
        items: [16]Item = undefined,
        len: usize = 0,

        fn onCall(
            ctx: ?*anyopaque,
            rt: *js_runtime.JsRuntime,
            _: u32,
            args: []const DynVal,
            ov: *pal_abi.Overlapped,
            out_buf: [*]u8,
            out_cap: usize,
            out_kind: *OverlappedResultKind,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            out_kind.* = .utf8_string;
            var tb: arena_mod.PalVec(u8) = .{};
            defer tb.deinit(rt.arena);
            if (args.len >= 1) rt.formatValue(args[0], &tb);
            if (self.len < self.items.len) {
                var it: Item = .{ .ov = ov, .out_buf = out_buf, .out_cap = out_cap };
                const cp = @min(tb.items.len, it.tag.len);
                if (cp > 0) @memcpy(it.tag[0..cp], tb.items[0..cp]);
                it.tag_len = cp;
                self.items[self.len] = it;
                self.len += 1;
            }
        }

        fn completeAll(self: *@This()) void {
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                const it = self.items[i];
                const pfx = "OV:";
                var n: usize = 0;
                @memcpy(it.out_buf[0..pfx.len], pfx);
                n += pfx.len;
                @memcpy(it.out_buf[n .. n + it.tag_len], it.tag[0..it.tag_len]);
                n += it.tag_len;
                it.ov.@"error" = 0;
                it.ov.result_ext = n;
                @atomicStore(u32, &it.ov.flags, pal_abi.FLAG_COMPLETED, .release);
            }
            self.len = 0;
        }
    };

    SlowPal.out_len = 0;
    SlowPal.err_len = 0;
    const guest_ov = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest_ov.deinit();
    var ov_host: GenericOvHost = .{};
    try std.testing.expect(guest_ov.registerOverlappedSync("__rustSync", 1, &ov_host, GenericOvHost.onCall));
    try std.testing.expect(guest_ov.registerOverlappedAsync("__rustAsync", 2, &ov_host, GenericOvHost.onCall));

    const ov_js =
        \\console.log('sync=' + __rustSync('one'));
        \\console.log('rep=' + 'a-foo-b'.replace(/foo/g, () => __rustSync('rep')));
        \\async function ca() { return 'ca=' + __rustSync('A'); }
        \\async function cb() { return 'cb=' + __rustSync('B'); }
        \\ca().then((v) => console.log(v));
        \\cb().then((v) => console.log(v));
        \\__rustAsync('P').then((v) => console.log('prom=' + v));
    ;
    const ov_argv = [_][]const u8{ "node", "-e", ov_js };
    guest_ov.start(&ov_argv, &.{});
    var ov_steps: u32 = 0;
    while (!guest_ov.exited and ov_steps < 500) : (ov_steps += 1) {
        const st = guest_ov.step(10000);
        if (st == .suspended) ov_host.completeAll();
    }
    try std.testing.expectEqual(@as(i32, 0), guest_ov.exit_code);
    const ov_out = SlowPal.out_buf[0..SlowPal.out_len];
    try std.testing.expect(std.mem.indexOf(u8, ov_out, "sync=OV:one\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov_out, "rep=a-OV:rep-b\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov_out, "ca=OV:A\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov_out, "cb=OV:B\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov_out, "prom=OV:P\n") != null);

    // 3. Inline fast-path pool reuse: 5,000 inline-completed generic Overlapped calls
    // must allocate exactly ONE pinned `OverlappedWait` slot!
    const InlineOvHost = struct {
        fn onCall(
            _: ?*anyopaque,
            rt: *js_runtime.JsRuntime,
            _: u32,
            args: []const DynVal,
            ov: *pal_abi.Overlapped,
            _: [*]u8,
            _: usize,
            out_kind: *OverlappedResultKind,
        ) void {
            const x: i32 = if (args.len >= 1) @intFromFloat(rt.toNumber(args[0])) else 0;
            out_kind.* = .i32_val;
            ov.@"error" = 0;
            ov.result_ext = @as(u32, @bitCast(x + 1));
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    };
    SlowPal.out_len = 0;
    SlowPal.err_len = 0;
    const guest_fast = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest_fast.deinit();
    try std.testing.expect(guest_fast.registerOverlappedSync("__incInline", 1, null, InlineOvHost.onCall));
    const fast_js =
        \\let s = 0;
        \\for (let i = 0; i < 5000; i++) s = __incInline(s);
        \\console.log('fast=' + s);
    ;
    const fast_argv = [_][]const u8{ "node", "-e", fast_js };
    guest_fast.start(&fast_argv, &.{});
    var fast_steps: u32 = 0;
    while (!guest_fast.exited and fast_steps < 500) : (fast_steps += 1) {
        _ = guest_fast.step(100_000);
    }
    try std.testing.expectEqual(@as(i32, 0), guest_fast.exit_code);
    try std.testing.expectEqualStrings("fast=5000\n", SlowPal.out_buf[0..SlowPal.out_len]);
    try std.testing.expectEqual(@as(u32, 1), guest_fast.ov_wait_allocs);

    // 4. Piped non-TTY stdin script execution (`echo 'console.log(6*7)' | node`)
    const StdinFeed = struct {
        data: []const u8 = "console.log('piped=' + (6 * 7));\n",
        off: usize = 0,
        fn read(ctx: ?*anyopaque, ov: *pal_abi.Overlapped, buf: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const rem = self.data.len - self.off;
            const n = @min(rem, buf.len);
            if (n > 0) {
                @memcpy(buf[0..n], self.data[self.off .. self.off + n]);
                self.off += n;
            }
            ov.@"error" = 0;
            ov.result_ext = n;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
            return true;
        }
    };
    SlowPal.out_len = 0;
    SlowPal.err_len = 0;
    const guest_stdin = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest_stdin.deinit();
    var feed: StdinFeed = .{};
    guest_stdin.stdin_ctx = &feed;
    guest_stdin.stdin_read_fn = StdinFeed.read;
    guest_stdin.stdin_is_tty = false;
    const bare_argv = [_][]const u8{"node"};
    guest_stdin.start(&bare_argv, &.{});
    var s_steps: u32 = 0;
    while (!guest_stdin.exited and s_steps < 500) : (s_steps += 1) {
        _ = guest_stdin.step(100_000);
    }
    try std.testing.expectEqual(@as(i32, 0), guest_stdin.exit_code);
    try std.testing.expectEqualStrings("piped=42\n", SlowPal.out_buf[0..SlowPal.out_len]);

    // 5. Writable `cp.stdin` (`NID_PROC_CHILD_WRITE` + `NID_PROC_CHILD_CLOSE_IN`)
    const ChildEchoPal = struct {
        var out_buf: [4096]u8 = undefined;
        var out_len: usize = 0;
        var err_buf: [4096]u8 = undefined;
        var err_len: usize = 0;

        var pipe_buf: [1024]u8 = undefined;
        var pipe_w: usize = 0;
        var pipe_r: usize = 0;
        var stdin_closed: bool = false;
        var pending_read_ov: ?*pal_abi.Overlapped = null;
        var pending_read_ptr: [*]u8 = undefined;
        var pending_read_cap: usize = 0;
        var pending_wait_ov: ?*pal_abi.Overlapped = null;

        fn reset() void {
            out_len = 0;
            err_len = 0;
            pipe_w = 0;
            pipe_r = 0;
            stdin_closed = false;
            pending_read_ov = null;
            pending_wait_ov = null;
        }

        fn completeOv(ov: *pal_abi.Overlapped, err_code: u32, res_ext: u64) void {
            ov.@"error" = err_code;
            ov.result_ext = res_ext;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }

        fn flushPending() void {
            if (pending_read_ov) |ov| {
                const avail = pipe_w - pipe_r;
                if (avail > 0) {
                    const n = @min(avail, pending_read_cap);
                    @memcpy(pending_read_ptr[0..n], pipe_buf[pipe_r .. pipe_r + n]);
                    pipe_r += n;
                    pending_read_ov = null;
                    completeOv(ov, 0, n);
                } else if (stdin_closed) {
                    pending_read_ov = null;
                    completeOv(ov, 0, 0);
                }
            }
            if (stdin_closed) {
                if (pending_wait_ov) |wov| {
                    pending_wait_ov = null;
                    completeOv(wov, 0, 0);
                }
            }
        }

        fn spawn(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {
            const sov: *pal_abi.ProcessSpawnOverlapped = @fieldParentPtr("header", ov);
            sov.child_handle = 300;
            sov.pty_handle = 0;
            sov.in_handle = 301;
            sov.out_handle = 302;
            sov.err_handle = 303;
            completeOv(ov, 0, 300);
        }

        fn write(ov: *pal_abi.Overlapped, h: u64, ptr: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1) {
                const n = @min(len, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + n], ptr[0..n]);
                out_len += n;
                completeOv(ov, 0, n);
                return;
            }
            if (h == 2) {
                const n = @min(len, err_buf.len - err_len);
                @memcpy(err_buf[err_len .. err_len + n], ptr[0..n]);
                err_len += n;
                completeOv(ov, 0, n);
                return;
            }
            if (h == 301) {
                const n = @min(len, pipe_buf.len - pipe_w);
                @memcpy(pipe_buf[pipe_w .. pipe_w + n], ptr[0..n]);
                pipe_w += n;
                completeOv(ov, 0, n);
                flushPending();
                return;
            }
            completeOv(ov, pal_abi.ERROR_BADF, 0);
        }

        fn read(ov: *pal_abi.Overlapped, h: u64, ptr: [*]u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 303) {
                completeOv(ov, 0, 0);
                return;
            }
            if (h == 302) {
                const avail = pipe_w - pipe_r;
                if (avail > 0) {
                    const n = @min(avail, len);
                    @memcpy(ptr[0..n], pipe_buf[pipe_r .. pipe_r + n]);
                    pipe_r += n;
                    completeOv(ov, 0, n);
                    return;
                }
                if (stdin_closed) {
                    completeOv(ov, 0, 0);
                    return;
                }
                pending_read_ov = ov;
                pending_read_ptr = ptr;
                pending_read_cap = len;
                return;
            }
            completeOv(ov, pal_abi.ERROR_BADF, 0);
        }

        fn wait(ov: *pal_abi.Overlapped, h: u64) callconv(pal_abi.pal_cc) void {
            if (h == 300) {
                if (stdin_closed) {
                    completeOv(ov, 0, 0);
                } else {
                    pending_wait_ov = ov;
                }
                return;
            }
            completeOv(ov, pal_abi.ERROR_BADF, 0);
        }

        fn close(h: u64) callconv(pal_abi.pal_cc) void {
            if (h == 301) {
                stdin_closed = true;
                flushPending();
            }
        }
    };

    ChildEchoPal.reset();
    var child_abi = abi;
    child_abi.process_spawn = ChildEchoPal.spawn;
    child_abi.write = ChildEchoPal.write;
    child_abi.read = ChildEchoPal.read;
    child_abi.process_wait = ChildEchoPal.wait;
    child_abi.handle_close = ChildEchoPal.close;

    const guest_cp = NodeGuest.init(&arena, &child_abi, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest_cp.deinit();

    const cp_js =
        \\const { spawn } = require('child_process');
        \\const cp = spawn('/bin/sh', ['-c', 'cat'], { stdio: ['pipe', 'pipe', 'pipe'] });
        \\let got = '';
        \\cp.stdout.on('data', (c) => { got += c.toString('utf8'); });
        \\cp.on('close', (code) => { console.log('got=' + got.trim() + ':code=' + code); });
        \\cp.stdin.write('hello-');
        \\cp.stdin.end('from-cp-stdin\n');
    ;
    const cp_argv = [_][]const u8{ "node", "-e", cp_js };
    guest_cp.start(&cp_argv, &.{});
    var cp_steps: u32 = 0;
    while (!guest_cp.exited and cp_steps < 500) : (cp_steps += 1) {
        _ = guest_cp.step(100_000);
        ChildEchoPal.flushPending();
    }
    try std.testing.expectEqual(@as(i32, 0), guest_cp.exit_code);
    try std.testing.expectEqualStrings("got=hello-from-cp-stdin:code=0\n", ChildEchoPal.out_buf[0..ChildEchoPal.out_len]);
    try std.testing.expect(ChildEchoPal.stdin_closed);
}

test "NodeGuest: Grand Plan JS core, Date, TypedArrays, BigInt, JSON, stdlib, platform info" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const GrandPal = struct {
        var out_buf: [8192]u8 = undefined;
        var out_len: usize = 0;

        fn reset() void {
            out_len = 0;
        }
        fn getTime() callconv(pal_abi.pal_cc) u64 {
            return 1_750_000_000_000 * 1_000_000; // 2025-06-15T17:46:40.000Z
        }
        fn getPlatformInfo(ptr: [*]u8, len: usize) callconv(pal_abi.pal_cc) u32 {
            if (len < @sizeOf(pal_abi.AbiPlatformInfo)) return pal_abi.ERROR_INVALID;
            const info: *pal_abi.AbiPlatformInfo = @ptrCast(@alignCast(ptr));
            info.* = .{};
            @memcpy(info.hostname[0..9], "test-host");
            @memcpy(info.os_name[0..5], "Linux");
            info.os_version = .{ 6, 8, 1, 0 };
            info.cpu_type = pal_abi.CPU_TYPE_AARCH64;
            info.memory_slots[0].bytes = 2 * 1024 * 1024 * 1024;
            return 0;
        }
        fn write(ov: *pal_abi.Overlapped, h: u64, ptr: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1 or h == 2) {
                const n = @min(len, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + n], ptr[0..n]);
                out_len += n;
            }
            ov.@"error" = 0;
            ov.result_ext = len;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn read(ov: *pal_abi.Overlapped, _: u64, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.@"error" = 0;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn pathStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.@"error" = pal_abi.ERROR_NOENT;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    };

    GrandPal.reset();
    var abi = std.mem.zeroes(pal_abi.PalAbiTable);
    abi.get_time = GrandPal.getTime;
    abi.get_random = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
            for (0..n) |i| p[i] = @truncate(i *% 37 +% 13);
        }
    }.f;
    abi.get_cwd = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
            if (n > 0) p[0] = '/';
            return 1;
        }
    }.f;
    abi.get_platform_info = GrandPal.getPlatformInfo;
    abi.write = GrandPal.write;
    abi.read = GrandPal.read;
    abi.path_stat = GrandPal.pathStat;
    abi.fd_isatty = struct {
        fn f(_: u32) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
    }.f;
    abi.tty_get_size = struct {
        fn f(_: u64) callconv(pal_abi.pal_cc) u32 {
            return (80 << 16) | 24;
        }
    }.f;

    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 8 * 1024 * 1024).?;
    defer guest.deinit();

    const js =
        \\const assert = require('node:assert');
        \\const os = require('node:os');
        \\const crypto = require('node:crypto');
        \\const dns = require('node:dns');
        \\const stream = require('node:stream');
        \\const fs = require('node:fs');
        \\// 1. Real Date.now() & Date setters
        \\assert.strictEqual(Date.now(), 1750000000000);
        \\const d = new Date(Date.UTC(2025, 0, 15, 10, 20, 30, 500));
        \\assert.strictEqual(d.toISOString(), '2025-01-15T10:20:30.500Z');
        \\d.setUTCFullYear(2026);
        \\assert.strictEqual(d.getUTCFullYear(), 2026);
        \\// 2. All 11 TypedArrays
        \\const i16 = new Int16Array([300, -5]);
        \\assert.strictEqual(i16.length, 2);
        \\assert.strictEqual(i16[0], 300);
        \\assert.strictEqual(i16[1], -5);
        \\const f32 = new Float32Array([1.5, -2.5]);
        \\assert.strictEqual(f32[0], 1.5);
        \\const cl = new Uint8ClampedArray([300, -10]);
        \\assert.strictEqual(cl[0], 255);
        \\assert.strictEqual(cl[1], 0);
        \\// 3. BigInt arithmetic & comparisons
        \\assert.strictEqual(10n + 20n, 30n);
        \\assert.strictEqual(50n - 8n, 42n);
        \\assert.strictEqual(6n * 7n, 42n);
        \\assert.strictEqual(100n > 50n, true);
        \\assert.strictEqual((0xffn & 0x0fn), 0x0fn);
        \\// 4. Unbounded apply (>64 args)
        \\const bigCodes = [];
        \\for (let i = 0; i < 120; i++) bigCodes.push(65 + (i % 26));
        \\assert.strictEqual(String.fromCharCode.apply(null, bigCodes).length, 120);
        \\// 5. Strict JSON.parse + JSON.stringify replacer/space/toJSON/cycle
        \\let badJson = false;
        \\try { JSON.parse('1 + 1'); } catch (_) { badJson = true; }
        \\assert.strictEqual(badJson, true);
        \\assert.strictEqual(JSON.stringify({ a: 1, b: 2 }, ['a']), '{"a":1}');
        \\const cyc = {}; cyc.self = cyc;
        \\let cycErr = false;
        \\try { JSON.stringify(cyc); } catch (_) { cycErr = true; }
        \\assert.strictEqual(cycErr, true);
        \\// 6. WeakMap, Reflect, Object.freeze, String positions & replace $&, Map/Set NaN
        \\const wm = new WeakMap(); const kObj = {}; wm.set(kObj, 99);
        \\assert.strictEqual(wm.get(kObj), 99);
        \\Object.freeze(kObj);
        \\assert.strictEqual(Object.isFrozen(kObj), true);
        \\assert.strictEqual('abcabc'.indexOf('a', 1), 3);
        \\assert.strictEqual('hello world'.replace(/world/, '[$&]'), 'hello [world]');
        \\assert.strictEqual([1, NaN, 3].includes(NaN), true);
        \\const m = new Map(); m.set(NaN, 'nan'); assert.strictEqual(m.get(NaN), 'nan');
        \\// 7. URL.searchParams two-way sync + default port normalization
        \\const u = new URL('https://example.com:443/path?a=1');
        \\assert.strictEqual(u.port, '');
        \\u.searchParams.set('b', '2');
        \\assert.strictEqual(u.search, '?a=1&b=2');
        \\// 8. TextDecoder fatal + TextEncoder.encodeInto UTF-16 read
        \\let badUtf8 = false;
        \\try { new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array([0xff, 0xfe])); } catch (_) { badUtf8 = true; }
        \\assert.strictEqual(badUtf8, true);
        \\const encDst = new Uint8Array(4);
        \\const encRes = new TextEncoder().encodeInto('aé', encDst);
        \\assert.strictEqual(encRes.read, 2);
        \\assert.strictEqual(encRes.written, 3);
        \\// 9. os.* from PAL AbiPlatformInfo, crypto.randomInt, console.log %s/%d, Duplex
        \\assert.strictEqual(os.hostname(), 'test-host');
        \\assert.strictEqual(os.machine(), 'aarch64');
        \\assert.strictEqual(os.release(), '6.8.1');
        \\const ri = crypto.randomInt(10, 20);
        \\assert.strictEqual(ri >= 10 && ri < 20, true);
        \\const dup = new stream.Duplex({ write(_c, _e, cb) { cb(); } });
        \\dup.write('x');
        \\assert.strictEqual(dup.read(), null);
        \\// 10. FS error propagation
        \\let enoent = '';
        \\try { fs.statSync('/missing'); } catch (e) { enoent = e.code; }
        \\assert.strictEqual(enoent, 'ENOENT');
        \\// 11. Promise combinators + dns MX ENOSYS
        \\Promise.allSettled([Promise.resolve(1), Promise.reject('e')]).then(async (res) => {
        \\  assert.strictEqual(res[0].status, 'fulfilled');
        \\  assert.strictEqual(res[1].status, 'rejected');
        \\  let mxCode = '';
        \\  try { await dns.promises.resolve('localhost', 'MX'); } catch (e) { mxCode = e.code; }
        \\  assert.strictEqual(mxCode, 'ENOSYS');
        \\  console.log('GRAND_OK %s %d', 'pass', 42);
        \\}).catch((e) => { console.log('PROMISE_ERR:' + (e && e.stack ? e.stack : String(e))); });
    ;
    const argv = [_][]const u8{ "node", "-e", js };
    guest.start(&argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        _ = guest.step(200_000);
    }
    try std.testing.expectEqualStrings("GRAND_OK pass 42\n", GrandPal.out_buf[0..GrandPal.out_len]);
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
}

test "NodeGuest: multi-limb BigInt, Proxy traps, DataView bounds, AES-CBC/CTR/ChaCha20/HKDF/Ed25519 & WebCrypto" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const CapPal = struct {
        var out_buf: [4096]u8 = undefined;
        var out_len: usize = 0;

        fn reset() void {
            out_len = 0;
        }
        fn write(ov: *pal_abi.Overlapped, h: u64, ptr: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1 or h == 2) {
                const n = @min(len, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + n], ptr[0..n]);
                out_len += n;
            }
            ov.@"error" = 0;
            ov.result_ext = len;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    };

    CapPal.reset();
    var abi = std.mem.zeroes(pal_abi.PalAbiTable);
    abi.get_time = struct {
        fn f() callconv(pal_abi.pal_cc) u64 {
            return 1_750_000_000_000 * 1_000_000;
        }
    }.f;
    abi.get_random = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
            for (0..n) |i| p[i] = @truncate(i *% 53 +% 7);
        }
    }.f;
    abi.get_cwd = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
            if (n > 0) p[0] = '/';
            return 1;
        }
    }.f;
    abi.get_platform_info = struct {
        fn f(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u32 {
            return pal_abi.ERROR_UNSUPPORTED;
        }
    }.f;
    abi.write = CapPal.write;
    abi.read = struct {
        fn f(ov: *pal_abi.Overlapped, _: u64, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.@"error" = 0;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    }.f;
    abi.fd_isatty = struct {
        fn f(_: u32) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
    }.f;
    abi.tty_get_size = struct {
        fn f(_: u64) callconv(pal_abi.pal_cc) u32 {
            return (80 << 16) | 24;
        }
    }.f;

    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 8 * 1024 * 1024).?;
    defer guest.deinit();

    const js =
        \\const assert = require('node:assert');
        \\const crypto = require('node:crypto');
        \\// 1. Multi-limb BigInt (> 64-bit)
        \\const big = 2n ** 100n;
        \\assert.strictEqual(big.toString(), '1267650600228229401496703205376');
        \\assert.strictEqual((big + 1n) > big, true);
        \\assert.strictEqual((big * 2n).toString(16), '20000000000000000000000000');
        \\assert.strictEqual(BigInt('1267650600228229401496703205376'), big);
        \\// 2. Proxy traps (get, set, has, deleteProperty, apply)
        \\const target = { a: 10 };
        \\const p = new Proxy(target, {
        \\  get(t, k) { return k in t ? t[k] * 2 : -1; },
        \\  set(t, k, v) { t[k] = v + 1; return true; },
        \\  has(t, k) { return k === 'magic' || (k in t); },
        \\});
        \\assert.strictEqual(p.a, 20);
        \\assert.strictEqual(p.missing, -1);
        \\p.b = 5;
        \\assert.strictEqual(target.b, 6);
        \\assert.strictEqual('magic' in p, true);
        \\const fnP = new Proxy((x) => x + 1, { apply(fn, _t, args) { return fn(args[0]) * 10; } });
        \\assert.strictEqual(fnP(3), 40);
        \\// 3. DataView bounds RangeError + unsigned getBigUint64
        \\const dv = new DataView(new ArrayBuffer(8));
        \\dv.setBigUint64(0, 0xffffffffffffffffn, false);
        \\assert.strictEqual(dv.getBigUint64(0, false).toString(16), 'ffffffffffffffff');
        \\let oob = false;
        \\try { dv.getBigUint64(4, false); } catch (e) { oob = (e.name === 'RangeError'); }
        \\assert.strictEqual(oob, true);
        \\// 4. AES-256-CBC, AES-256-CTR, ChaCha20-Poly1305, HKDF, Ed25519
        \\const key32 = crypto.randomBytes(32);
        \\const iv16 = crypto.randomBytes(16);
        \\const iv12 = crypto.randomBytes(12);
        \\const cbcE = crypto.createCipheriv('aes-256-cbc', key32, iv16);
        \\const cbcCt = Buffer.concat([cbcE.update('hello cbc'), cbcE.final()]);
        \\const cbcD = crypto.createDecipheriv('aes-256-cbc', key32, iv16);
        \\assert.strictEqual(Buffer.concat([cbcD.update(cbcCt), cbcD.final()]).toString('utf8'), 'hello cbc');
        \\const ctrE = crypto.createCipheriv('aes-256-ctr', key32, iv16);
        \\const ctrCt = Buffer.concat([ctrE.update('hello ctr'), ctrE.final()]);
        \\const ctrD = crypto.createDecipheriv('aes-256-ctr', key32, iv16);
        \\assert.strictEqual(Buffer.concat([ctrD.update(ctrCt), ctrD.final()]).toString('utf8'), 'hello ctr');
        \\const ccE = crypto.createCipheriv('chacha20-poly1305', key32, iv12);
        \\ccE.setAAD(Buffer.from('aad'));
        \\const ccCt = Buffer.concat([ccE.update('hello chacha'), ccE.final()]);
        \\const ccTag = ccE.getAuthTag();
        \\const ccD = crypto.createDecipheriv('chacha20-poly1305', key32, iv12);
        \\ccD.setAAD(Buffer.from('aad'));
        \\ccD.setAuthTag(ccTag);
        \\assert.strictEqual(Buffer.concat([ccD.update(ccCt), ccD.final()]).toString('utf8'), 'hello chacha');
        \\const hk = new Uint8Array(crypto.hkdfSync('sha256', 'ikm', 'salt', 'info', 32));
        \\assert.strictEqual(hk.length, 32);
        \\const kp = crypto.generateKeyPairSync('ed25519');
        \\const sig = crypto.sign(null, Buffer.from('msg'), kp.privateKey);
        \\assert.strictEqual(crypto.verify(null, Buffer.from('msg'), kp.publicKey, sig), true);
        \\assert.strictEqual(crypto.verify(null, Buffer.from('bad'), kp.publicKey, sig), false);
        \\// 5. WebCrypto subtle generateKey, exportKey, deriveBits, Ed25519 sign/verify
        \\(async () => {
        \\  const ekp = await crypto.subtle.generateKey({ name: 'Ed25519' }, true, ['sign', 'verify']);
        \\  const esig = await crypto.subtle.sign('Ed25519', ekp.privateKey, new TextEncoder().encode('webcrypto'));
        \\  assert.strictEqual(await crypto.subtle.verify('Ed25519', ekp.publicKey, esig, new TextEncoder().encode('webcrypto')), true);
        \\  const rawPub = await crypto.subtle.exportKey('raw', ekp.publicKey);
        \\  assert.strictEqual(rawPub.byteLength, 32);
        \\  console.log('COMPLETION_OK');
        \\})().catch((e) => console.log('COMPLETION_ERR:' + e));
    ;
    const argv = [_][]const u8{ "node", "-e", js };
    guest.start(&argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        _ = guest.step(200_000);
    }
    try std.testing.expectEqualStrings("COMPLETION_OK\n", CapPal.out_buf[0..CapPal.out_len]);
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
}

test "NodeGuest: dynamic handle tables (>70 fds) & server.listen(0) ephemeral port" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const DynPal = struct {
        var out_buf: [4096]u8 = undefined;
        var out_len: usize = 0;
        var next_h: u64 = 1000;
        var closed_count: u32 = 0;

        fn reset() void {
            out_len = 0;
            next_h = 1000;
            closed_count = 0;
        }
        fn write(ov: *pal_abi.Overlapped, h: u64, ptr: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
            if (h == 1 or h == 2) {
                const n = @min(len, out_buf.len - out_len);
                @memcpy(out_buf[out_len .. out_len + n], ptr[0..n]);
                out_len += n;
            }
            ov.@"error" = 0;
            ov.result_ext = len;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void {
            const h = next_h;
            next_h += 1;
            ov.@"error" = 0;
            ov.result_ext = h;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn pathStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, out_ptr: [*]u8, out_len_b: usize) callconv(pal_abi.pal_cc) void {
            if (out_len_b >= @sizeOf(pal_abi.AbiStat)) {
                const st: *pal_abi.AbiStat = @ptrCast(@alignCast(out_ptr));
                st.* = .{ .size = 123, .kind = 1, .mode = 0o100644 };
            }
            ov.@"error" = 0;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn netOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, port: u32, _: u32) callconv(pal_abi.pal_cc) void {
            const h = next_h;
            next_h += 1;
            ov.@"error" = 0;
            ov.continued = if (port == 0) 49152 else port;
            ov.result_ext = h;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn netAccept(_: *pal_abi.Overlapped, _: u64) callconv(pal_abi.pal_cc) void {
            // stays pending until server.close() cancels it
        }
        fn cancel(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
            ov.@"error" = pal_abi.ERROR_CANCELED;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
        fn handleClose(_: u64) callconv(pal_abi.pal_cc) void {
            closed_count += 1;
        }
    };

    DynPal.reset();
    var abi = std.mem.zeroes(pal_abi.PalAbiTable);
    abi.get_time = struct {
        fn f() callconv(pal_abi.pal_cc) u64 {
            return 1_750_000_000_000 * 1_000_000;
        }
    }.f;
    abi.get_random = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
            for (0..n) |i| p[i] = @truncate(i +% 1);
        }
    }.f;
    abi.get_cwd = struct {
        fn f(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
            if (n > 0) p[0] = '/';
            return 1;
        }
    }.f;
    abi.get_platform_info = struct {
        fn f(_: [*]u8, _: usize) callconv(pal_abi.pal_cc) u32 {
            return pal_abi.ERROR_UNSUPPORTED;
        }
    }.f;
    abi.write = DynPal.write;
    abi.read = struct {
        fn f(ov: *pal_abi.Overlapped, _: u64, _: [*]u8, _: usize) callconv(pal_abi.pal_cc) void {
            ov.@"error" = 0;
            ov.result_ext = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    }.f;
    abi.path_open = DynPal.pathOpen;
    abi.path_stat = DynPal.pathStat;
    abi.net_open = DynPal.netOpen;
    abi.net_accept = DynPal.netAccept;
    abi.cancel = DynPal.cancel;
    abi.handle_close = DynPal.handleClose;
    abi.fd_isatty = struct {
        fn f(_: u32) callconv(pal_abi.pal_cc) u32 {
            return 0;
        }
    }.f;
    abi.tty_get_size = struct {
        fn f(_: u64) callconv(pal_abi.pal_cc) u32 {
            return (80 << 16) | 24;
        }
    }.f;

    const guest = NodeGuest.init(&arena, &abi, arena_mod.TestBacking.vtable(), 8 * 1024 * 1024).?;
    defer guest.deinit();

    const js =
        \\const assert = require('node:assert');
        \\const fs = require('node:fs');
        \\const net = require('node:net');
        \\// 1. Open 75 simultaneous fds (exceeds old fixed [64] limit)
        \\const fds = [];
        \\for (let i = 0; i < 75; i++) fds.push(fs.openSync('/tmp/file_' + i, 'r'));
        \\assert.strictEqual(fds.length, 75);
        \\assert.strictEqual(fds[74] >= 77, true);
        \\const st = fs.fstatSync(fds[74]);
        \\assert.strictEqual(st.size, 123);
        \\for (const fd of fds) fs.closeSync(fd);
        \\// 2. net.createServer().listen(0) reports real ephemeral port from PAL ov.continued
        \\const srv = net.createServer();
        \\srv.listen(0, '127.0.0.1', () => {
        \\  const addr = srv.address();
        \\  assert.strictEqual(addr.port, 49152);
        \\  assert.strictEqual(addr.address, '127.0.0.1');
        \\  srv.close(() => { console.log('DYN_PORT_OK ' + addr.port); });
        \\});
    ;
    const argv = [_][]const u8{ "node", "-e", js };
    guest.start(&argv, &.{});
    var steps: u32 = 0;
    while (!guest.exited and steps < 500) : (steps += 1) {
        _ = guest.step(200_000);
    }
    try std.testing.expectEqualStrings("DYN_PORT_OK 49152\n", DynPal.out_buf[0..DynPal.out_len]);
    try std.testing.expectEqual(@as(i32, 0), guest.exit_code);
    try std.testing.expect(DynPal.closed_count >= 76);
}
