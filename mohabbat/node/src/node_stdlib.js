// Core Node.js & WinterTC stdlib over __rusticated.* native bindings.
(function (global) {
  'use strict';

  const R = global.__rusticated;

  // ── TextEncoder / TextDecoder / Base64 ───────────────────────────────────
  class TextEncoder {
    constructor() { this.encoding = 'utf-8'; }
    encode(str = '') {
      const s = String(str);
      const out = [];
      for (let i = 0; i < s.length; i++) {
        let c = s.charCodeAt(i);
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
          const lo = s.charCodeAt(i + 1);
          if (lo >= 0xDC00 && lo <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
            i++;
          }
        }
        if (c < 0x80) out.push(c);
        else if (c < 0x800) out.push(0xC0 | (c >> 6), 0x80 | (c & 0x3F));
        else if (c < 0x10000) out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
        else out.push(0xF0 | (c >> 18), 0x80 | ((c >> 12) & 0x3F), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
      }
      return new Uint8Array(out);
    }
  }

  class TextDecoder {
    constructor(label = 'utf-8') { this.encoding = String(label).toLowerCase(); }
    decode(input) {
      if (!input) return '';
      const bytes = input instanceof Uint8Array ? input : new Uint8Array(input.buffer || input);
      let out = '';
      for (let i = 0; i < bytes.length; ) {
        const b0 = bytes[i++];
        if (b0 < 0x80) { out += String.fromCharCode(b0); continue; }
        if ((b0 & 0xE0) === 0xC0 && i < bytes.length) {
          out += String.fromCharCode(((b0 & 0x1F) << 6) | (bytes[i++] & 0x3F));
        } else if ((b0 & 0xF0) === 0xE0 && i + 1 < bytes.length) {
          out += String.fromCharCode(((b0 & 0x0F) << 12) | ((bytes[i++] & 0x3F) << 6) | (bytes[i++] & 0x3F));
        } else if ((b0 & 0xF8) === 0xF0 && i + 2 < bytes.length) {
          const cp = ((b0 & 0x07) << 18) | ((bytes[i++] & 0x3F) << 12) | ((bytes[i++] & 0x3F) << 6) | (bytes[i++] & 0x3F);
          const off = cp - 0x10000;
          out += String.fromCharCode(0xD800 + (off >> 10), 0xDC00 + (off & 0x3FF));
        } else {
          out += '\uFFFD';
        }
      }
      return out;
    }
  }

  const B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function bytesToBase64(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i += 3) {
      const a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
      const tri = (a << 16) | (b << 8) | c;
      out += B64_CHARS[(tri >> 18) & 63] + B64_CHARS[(tri >> 12) & 63] +
        (i + 1 < bytes.length ? B64_CHARS[(tri >> 6) & 63] : '=') +
        (i + 2 < bytes.length ? B64_CHARS[tri & 63] : '=');
    }
    return out;
  }
  function base64ToBytes(str) {
    const clean = String(str).replace(/[\s=]+/g, '');
    const out = [];
    for (let i = 0; i < clean.length; i += 4) {
      const a = B64_CHARS.indexOf(clean[i]);
      const b = B64_CHARS.indexOf(clean[i + 1]);
      const c = i + 2 < clean.length ? B64_CHARS.indexOf(clean[i + 2]) : -1;
      const d = i + 3 < clean.length ? B64_CHARS.indexOf(clean[i + 3]) : -1;
      out.push((a << 2) | (b >> 4));
      if (c >= 0) out.push(((b & 15) << 4) | (c >> 2));
      if (d >= 0) out.push(((c & 3) << 6) | d);
    }
    return new Uint8Array(out);
  }
  function btoa(s) {
    const bytes = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i) & 0xFF;
    return bytesToBase64(bytes);
  }
  function atob(s) {
    const bytes = base64ToBytes(s);
    let out = '';
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  const _enc = new TextEncoder();
  const _dec = new TextDecoder();

  // ── Buffer ───────────────────────────────────────────────────────────────
  class Buffer extends Uint8Array {
    static from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        const enc = (encodingOrOffset || 'utf8').toLowerCase();
        if (enc === 'base64') return new Buffer(base64ToBytes(value));
        if (enc === 'hex') {
          const out = new Buffer(Math.floor(value.length / 2));
          for (let i = 0; i < out.length; i++) out[i] = parseInt(value.slice(i * 2, i * 2 + 2), 16);
          return out;
        }
        if (enc === 'latin1' || enc === 'binary') {
          const out = new Buffer(value.length);
          for (let i = 0; i < value.length; i++) out[i] = value.charCodeAt(i) & 0xFF;
          return out;
        }
        return new Buffer(_enc.encode(value));
      }
      if (value instanceof ArrayBuffer) {
        return new Buffer(new Uint8Array(value, encodingOrOffset || 0, length));
      }
      if (ArrayBuffer.isView(value)) {
        return new Buffer(new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
      }
      return new Buffer(value);
    }
    static alloc(size, fill) {
      const b = new Buffer(size);
      if (fill !== undefined) b.fill(typeof fill === 'string' ? fill.charCodeAt(0) : fill);
      return b;
    }
    static allocUnsafe(size) { return new Buffer(size); }
    static isBuffer(obj) { return obj instanceof Buffer; }
    static byteLength(val, encoding) {
      if (typeof val === 'string') return Buffer.from(val, encoding).length;
      return val.byteLength || val.length || 0;
    }
    static concat(list, totalLength) {
      let total = totalLength;
      if (total === undefined) {
        total = 0;
        for (let i = 0; i < list.length; i++) total += list[i].length;
      }
      const out = new Buffer(total);
      let off = 0;
      for (let i = 0; i < list.length && off < total; i++) {
        const chunk = list[i];
        const n = Math.min(chunk.length, total - off);
        out.set(chunk.subarray(0, n), off);
        off += n;
      }
      return out;
    }
    toString(encoding = 'utf8', start = 0, end = this.length) {
      const slice = this.subarray(start, end);
      const enc = String(encoding).toLowerCase();
      if (enc === 'hex') {
        let s = '';
        for (let i = 0; i < slice.length; i++) s += slice[i].toString(16).padStart(2, '0');
        return s;
      }
      if (enc === 'base64') return bytesToBase64(slice);
      if (enc === 'latin1' || enc === 'binary') {
        let s = '';
        for (let i = 0; i < slice.length; i++) s += String.fromCharCode(slice[i]);
        return s;
      }
      return _dec.decode(slice);
    }
    equals(other) {
      if (!other || this.length !== other.length) return false;
      for (let i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
      return true;
    }
  }

  // ── EventEmitter ─────────────────────────────────────────────────────────
  class EventEmitter {
    constructor() { this._events = Object.create(null); }
    on(event, fn) {
      (this._events[event] || (this._events[event] = [])).push(fn);
      return this;
    }
    addListener(event, fn) { return this.on(event, fn); }
    once(event, fn) {
      const wrap = (...args) => { this.off(event, wrap); fn.apply(this, args); };
      wrap._orig = fn;
      return this.on(event, wrap);
    }
    off(event, fn) {
      const list = this._events[event];
      if (!list) return this;
      this._events[event] = list.filter(l => l !== fn && l._orig !== fn);
      return this;
    }
    removeListener(event, fn) { return this.off(event, fn); }
    removeAllListeners(event) {
      if (event === undefined) this._events = Object.create(null);
      else delete this._events[event];
      return this;
    }
    listeners(event) { return (this._events[event] || []).slice(); }
    listenerCount(event) { return (this._events[event] || []).length; }
    emit(event, ...args) {
      const list = this._events[event];
      if (!list || list.length === 0) return false;
      const copy = list.slice();
      for (let i = 0; i < copy.length; i++) copy[i].apply(this, args);
      return true;
    }
  }

  // ── node:path ────────────────────────────────────────────────────────────
  function normalizeParts(parts, allowAboveRoot) {
    const out = [];
    for (let i = 0; i < parts.length; i++) {
      const p = parts[i];
      if (!p || p === '.') continue;
      if (p === '..') {
        if (out.length > 0 && out[out.length - 1] !== '..') out.pop();
        else if (allowAboveRoot) out.push('..');
      } else {
        out.push(p);
      }
    }
    return out;
  }

  const pathMod = {
    sep: '/',
    delimiter: R.sys.platform === 'win32' ? ';' : ':',
    isAbsolute(p) {
      if (!p) return false;
      if (p[0] === '/' || p[0] === '\\') return true;
      return /^[A-Za-z]:[\\/]/.test(p);
    },
    normalize(p) {
      if (!p) return '.';
      const winDrive = /^([A-Za-z]:)[\\/]/.exec(p);
      const isAbs = p[0] === '/' || p[0] === '\\' || !!winDrive;
      const body = winDrive ? p.slice(2) : p;
      const trailing = p.endsWith('/') || p.endsWith('\\');
      const parts = normalizeParts(body.split(/[\\/]+/), !isAbs);
      let res = (winDrive ? winDrive[1] + '/' : isAbs ? '/' : '') + parts.join('/');
      if (!res) res = isAbs ? '/' : '.';
      if (trailing && res !== '/' && !res.endsWith('/')) res += '/';
      return res;
    },
    join(...args) {
      const joined = args.filter(a => a && a.length > 0).join('/');
      return joined ? pathMod.normalize(joined) : '.';
    },
    resolve(...args) {
      let resolved = '';
      let isAbs = false;
      for (let i = args.length - 1; i >= -1 && !isAbs; i--) {
        const p = i >= 0 ? args[i] : R.process.cwd();
        if (!p) continue;
        resolved = resolved ? p + '/' + resolved : p;
        isAbs = pathMod.isAbsolute(p);
      }
      return pathMod.normalize(resolved || '/');
    },
    dirname(p) {
      if (!p) return '.';
      const n = p.replace(/[\\/]+$/, '');
      const idx = Math.max(n.lastIndexOf('/'), n.lastIndexOf('\\'));
      if (idx < 0) return '.';
      if (idx === 0) return '/';
      return n.slice(0, idx);
    },
    basename(p, ext) {
      const n = String(p).replace(/[\\/]+$/, '');
      const idx = Math.max(n.lastIndexOf('/'), n.lastIndexOf('\\'));
      let base = idx >= 0 ? n.slice(idx + 1) : n;
      if (ext && base.endsWith(ext)) base = base.slice(0, -ext.length);
      return base;
    },
    extname(p) {
      const base = pathMod.basename(p);
      const dot = base.lastIndexOf('.');
      return dot <= 0 ? '' : base.slice(dot);
    },
    parse(p) {
      const dir = pathMod.dirname(p);
      const base = pathMod.basename(p);
      const ext = pathMod.extname(p);
      const name = ext ? base.slice(0, -ext.length) : base;
      const root = pathMod.isAbsolute(p) ? '/' : '';
      return { root, dir, base, ext, name };
    },
    format(obj) {
      const dir = obj.dir || obj.root || '';
      const base = obj.base || ((obj.name || '') + (obj.ext || ''));
      return dir ? pathMod.join(dir, base) : base;
    },
  };
  pathMod.posix = pathMod;
  pathMod.win32 = pathMod;

  // ── node:fs & node:fs/promises ───────────────────────────────────────────
  function wrapStats(raw) {
    return {
      size: raw.size,
      mode: raw.mode,
      mtimeMs: raw.mtimeMs,
      atimeMs: raw.atimeMs,
      ctimeMs: raw.ctimeMs,
      birthtimeMs: raw.birthtimeMs,
      mtime: new Date(raw.mtimeMs),
      atime: new Date(raw.atimeMs),
      ctime: new Date(raw.ctimeMs),
      birthtime: new Date(raw.birthtimeMs),
      isFile() { return !!raw._isFile; },
      isDirectory() { return !!raw._isDirectory; },
      isSymbolicLink() { return !!raw._isSymbolicLink; },
    };
  }

  function wrapBufferIfBytes(val) {
    return val instanceof Uint8Array && !(val instanceof Buffer) ? new Buffer(val) : val;
  }

  const fsPromises = {
    async readFile(p, opts) { return wrapBufferIfBytes(await R.fs.readFile(p, opts)); },
    async writeFile(p, data) { return R.fs.writeFile(p, data); },
    async stat(p) { return wrapStats(await R.fs.stat(p)); },
    async lstat(p) { return wrapStats(await R.fs.stat(p)); },
    async readdir(p) { return R.fs.readdir(p); },
    async mkdir(p, opts) { return R.fs.mkdir(p, opts); },
    async unlink(p) { return R.fs.unlink(p); },
    async rm(p) { return R.fs.unlink(p); },
    async rename(a, b) { return R.fs.rename(a, b); },
  };

  function cbWrap(promise, cb) {
    promise.then(v => cb(null, v), e => cb(e));
  }

  const fsMod = {
    promises: fsPromises,
    readFileSync(p, opts) { return wrapBufferIfBytes(R.fs.readFileSync(p, opts)); },
    writeFileSync(p, data) { return R.fs.writeFileSync(p, data); },
    appendFileSync(p, data) { return R.fs.appendFileSync(p, data); },
    statSync(p) { return wrapStats(R.fs.statSync(p)); },
    lstatSync(p) { return wrapStats(R.fs.statSync(p)); },
    existsSync(p) { return R.fs.existsSync(p); },
    readdirSync(p) { return R.fs.readdirSync(p); },
    mkdirSync(p, opts) { return R.fs.mkdirSync(p, opts); },
    unlinkSync(p) { return R.fs.unlinkSync(p); },
    rmSync(p) { return R.fs.unlinkSync(p); },
    renameSync(a, b) { return R.fs.renameSync(a, b); },
    readFile(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.readFile(p, opts), cb);
    },
    writeFile(p, data, opts, cb) {
      if (typeof opts === 'function') { cb = opts; }
      cbWrap(fsPromises.writeFile(p, data), cb);
    },
    stat(p, cb) { cbWrap(fsPromises.stat(p), cb); },
    readdir(p, cb) { cbWrap(fsPromises.readdir(p), cb); },
    mkdir(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.mkdir(p, opts), cb);
    },
    unlink(p, cb) { cbWrap(fsPromises.unlink(p), cb); },
    rename(a, b, cb) { cbWrap(fsPromises.rename(a, b), cb); },
  };

  // ── node:os, node:util, node:assert, node:stream ─────────────────────────
  const osMod = {
    EOL: R.sys.eol,
    platform() { return R.sys.platform; },
    arch() { return R.sys.arch; },
    homedir() { return R.sys.homedir; },
    tmpdir() { return R.sys.tmpdir; },
    hostname() { return R.sys.hostname; },
    cpus() { return [{ model: 'wasm32', speed: 0 }]; },
  };

  function formatValue(v) {
    if (typeof v === 'string') return v;
    if (v instanceof Error) return v.stack || v.message;
    if (v === null) return 'null';
    if (v === undefined) return 'undefined';
    if (typeof v === 'object') {
      try { return JSON.stringify(v); } catch (_) { return String(v); }
    }
    return String(v);
  }

  const utilMod = {
    format(...args) { return args.map(formatValue).join(' '); },
    inspect: formatValue,
    promisify(fn) {
      return function (...args) {
        return new Promise((resolve, reject) => {
          fn.call(this, ...args, (err, val) => (err ? reject(err) : resolve(val)));
        });
      };
    },
    TextEncoder,
    TextDecoder,
  };

  function assertFn(cond, msg) {
    if (!cond) throw new Error(msg || 'AssertionError');
  }
  assertFn.ok = assertFn;
  assertFn.strictEqual = (a, b, msg) => {
    if (!Object.is(a, b)) throw new Error(msg || `Expected ${formatValue(a)} === ${formatValue(b)}`);
  };
  assertFn.notStrictEqual = (a, b, msg) => {
    if (Object.is(a, b)) throw new Error(msg || `Expected ${formatValue(a)} !== ${formatValue(b)}`);
  };
  assertFn.deepStrictEqual = (a, b, msg) => {
    if (JSON.stringify(a) !== JSON.stringify(b)) {
      throw new Error(msg || `Expected ${JSON.stringify(a)} deepStrictEqual ${JSON.stringify(b)}`);
    }
  };
  assertFn.throws = (fn, msg) => {
    let threw = false;
    try { fn(); } catch (_) { threw = true; }
    if (!threw) throw new Error(msg || 'Expected function to throw');
  };

  class Stream extends EventEmitter {
    pipe(dest) {
      this.on('data', chunk => dest.write(chunk));
      this.on('end', () => { if (typeof dest.end === 'function') dest.end(); });
      return dest;
    }
  }
  class Readable extends Stream {
    push(chunk) {
      if (chunk === null) this.emit('end');
      else this.emit('data', chunk);
      return true;
    }
  }
  class Writable extends Stream {
    write(chunk, cb) {
      if (typeof this._write === 'function') this._write(chunk, 'utf8', cb || (() => {}));
      else if (cb) cb();
      return true;
    }
    end(chunk, cb) {
      if (chunk !== undefined && typeof chunk !== 'function') this.write(chunk);
      this.emit('finish');
      if (typeof chunk === 'function') chunk();
      else if (cb) cb();
    }
  }
  class PassThrough extends Writable {
    write(chunk, cb) {
      this.emit('data', chunk);
      if (cb) cb();
      return true;
    }
    end(chunk, cb) {
      if (chunk !== undefined && typeof chunk !== 'function') this.emit('data', chunk);
      this.emit('end');
      this.emit('finish');
      if (typeof chunk === 'function') chunk();
      else if (cb) cb();
    }
  }
  const streamMod = { Stream, Readable, Writable, Duplex: PassThrough, Transform: PassThrough, PassThrough };

  // ── process & console ────────────────────────────────────────────────────
  const processObj = Object.assign(new EventEmitter(), {
    argv: R.process.argv,
    env: R.process.env,
    platform: R.process.platform,
    arch: R.process.arch,
    version: 'v22.0.0-mohabbat',
    versions: { node: '22.0.0-mohabbat', boa: '0.21.1', mohabbat: '0.9.37' },
    cwd: () => R.process.cwd(),
    chdir: (d) => R.process.chdir(d),
    exit: (code = 0) => R.process.exit(code),
    nextTick(fn, ...args) { Promise.resolve().then(() => fn(...args)); },
    hrtime: Object.assign(
      () => {
        const ns = R.process.hrtimeNs();
        const sec = Math.floor(ns / 1e9);
        return [sec, Math.floor(ns - sec * 1e9)];
      },
      { bigint: () => BigInt(Math.floor(R.process.hrtimeNs())) }
    ),
    stdout: { write(chunk) { return R.process.stdoutWrite(String(chunk)); }, isTTY: true },
    stderr: { write(chunk) { return R.process.stderrWrite(String(chunk)); }, isTTY: true },
  });

  const consoleObj = {
    log(...args) { R.process.stdoutWrite(utilMod.format(...args) + '\n'); },
    info(...args) { R.process.stdoutWrite(utilMod.format(...args) + '\n'); },
    debug(...args) { R.process.stdoutWrite(utilMod.format(...args) + '\n'); },
    warn(...args) { R.process.stderrWrite(utilMod.format(...args) + '\n'); },
    error(...args) { R.process.stderrWrite(utilMod.format(...args) + '\n'); },
  };

  // ── Builtin Registry & CommonJS require() ────────────────────────────────
  const builtins = {
    path: pathMod,
    'path/posix': pathMod,
    'path/win32': pathMod,
    events: Object.assign(EventEmitter, { EventEmitter }),
    buffer: { Buffer },
    fs: fsMod,
    'fs/promises': fsPromises,
    os: osMod,
    util: utilMod,
    assert: assertFn,
    stream: streamMod,
    process: processObj,
    timers: { setTimeout, clearTimeout, setInterval, clearInterval, setImmediate, clearImmediate },
  };

  const cjsCache = Object.create(null);

  function tryFile(p) {
    if (R.fs.existsSync(p)) {
      const st = R.fs.statSync(p);
      if (st._isFile) return p;
    }
    return null;
  }

  function resolveFileOrDir(base) {
    const candidates = [base, base + '.js', base + '.cjs', base + '.json'];
    for (let i = 0; i < candidates.length; i++) {
      const hit = tryFile(candidates[i]);
      if (hit) return hit;
    }
    const pkgPath = pathMod.join(base, 'package.json');
    if (tryFile(pkgPath)) {
      try {
        const pkg = JSON.parse(R.fs.readFileSync(pkgPath, 'utf8'));
        if (pkg.main) {
          const hit = resolveFileOrDir(pathMod.join(base, pkg.main));
          if (hit) return hit;
        }
      } catch (_) {}
    }
    const idxCandidates = ['index.js', 'index.cjs', 'index.json'];
    for (let i = 0; i < idxCandidates.length; i++) {
      const hit = tryFile(pathMod.join(base, idxCandidates[i]));
      if (hit) return hit;
    }
    return null;
  }

  function resolveModule(spec, fromDir) {
    const bare = spec.startsWith('node:') ? spec.slice(5) : spec;
    if (Object.prototype.hasOwnProperty.call(builtins, bare)) {
      return { builtin: bare };
    }
    if (spec.startsWith('./') || spec.startsWith('../') || pathMod.isAbsolute(spec)) {
      const target = pathMod.isAbsolute(spec) ? pathMod.normalize(spec) : pathMod.resolve(fromDir, spec);
      const hit = resolveFileOrDir(target);
      if (hit) return { filename: hit };
      throw new Error(`MODULE_NOT_FOUND: Cannot find module '${spec}' from '${fromDir}'`);
    }
    let dir = pathMod.resolve(fromDir);
    for (;;) {
      const candidate = pathMod.join(dir, 'node_modules', spec);
      const hit = resolveFileOrDir(candidate);
      if (hit) return { filename: hit };
      const parent = pathMod.dirname(dir);
      if (parent === dir) break;
      dir = parent;
    }
    throw new Error(`MODULE_NOT_FOUND: Cannot find module '${spec}'`);
  }

  function makeRequire(fromDir) {
    function require(spec) {
      const resolved = resolveModule(spec, fromDir);
      if (resolved.builtin !== undefined) return builtins[resolved.builtin];
      const filename = resolved.filename;
      if (Object.prototype.hasOwnProperty.call(cjsCache, filename)) {
        return cjsCache[filename].exports;
      }
      const mod = { id: filename, filename, exports: {}, loaded: false };
      cjsCache[filename] = mod;
      const source = R.fs.readFileSync(filename, 'utf8');
      if (filename.endsWith('.json')) {
        mod.exports = JSON.parse(source);
        mod.loaded = true;
        return mod.exports;
      }
      const dirname = pathMod.dirname(filename);
      const childReq = makeRequire(dirname);
      const fn = new Function('exports', 'require', 'module', '__filename', '__dirname', source);
      fn(mod.exports, childReq, mod, filename, dirname);
      mod.loaded = true;
      return mod.exports;
    }
    require.cache = cjsCache;
    require.resolve = (spec) => {
      const r = resolveModule(spec, fromDir);
      return r.builtin !== undefined ? 'node:' + r.builtin : r.filename;
    };
    return require;
  }

  builtins.module = {
    createRequire(filename) {
      return makeRequire(pathMod.dirname(pathMod.resolve(String(filename))));
    },
    builtinModules: Object.keys(builtins),
  };

  // ── Install Globals ──────────────────────────────────────────────────────
  global.global = global;
  global.Buffer = Buffer;
  global.TextEncoder = TextEncoder;
  global.TextDecoder = TextDecoder;
  global.atob = atob;
  global.btoa = btoa;
  global.console = consoleObj;
  global.process = processObj;
  global.queueMicrotask = (fn) => { Promise.resolve().then(fn); };
  global.performance = { now: () => R.process.hrtimeNs() / 1e6 };
  global.require = makeRequire(R.process.cwd());
  global.__mohabbatMakeRequire = makeRequire;
})(globalThis);
