(function (global) {
  'use strict';

  const LOADER_PARAMS = new Set(['mount', 'flat', 'super_demo', 'artifact', 'wasm']);

  function isWindowsDrivePath(s) {
    return typeof s === 'string' && s.length >= 3 && /^[A-Za-z]:[\\/]/.test(s);
  }

  function hasUrlScheme(s) {
    if (typeof s !== 'string') return false;
    const idx = s.indexOf('://');
    if (idx <= 0) return false;
    return /^[A-Za-z][A-Za-z0-9+.-]*$/.test(s.slice(0, idx));
  }

  function classifySource(source) {
    if (source === 'go' || source === 'golang') return 'toolchain_go';
    if (source === 'rust') return 'toolchain_rust';
    if (source === 'c' || source === 'crt-musl') return 'toolchain_c';
    if (source === 'zig') return 'toolchain_zig';
    if (source === 'python') return 'toolchain_python';
    if (source === 'node') return 'toolchain_node';
    if (hasUrlScheme(source)) return 'url';
    return 'local_file';
  }

  function normalizePosixMountPath(raw) {
    if (!raw || typeof raw !== 'string') {
      throw new Error('InvalidMountPath: empty mount path');
    }
    const parts = [];
    for (const seg of raw.split(/[/\\]+/)) {
      if (!seg || seg === '.') continue;
      if (seg === '..') {
        if (parts.length === 0) {
          throw new Error('InvalidMountPath: mount path cannot escape root');
        }
        parts.pop();
        continue;
      }
      parts.push(seg);
    }
    return parts.length === 0 ? '/' : '/' + parts.join('/');
  }

  function stripCompressionExtensions(name) {
    const exts = [
      '.tar.gz', '.tar.xz', '.tar.zst', '.tar.bz2',
      '.tgz', '.txz', '.tzst', '.tbz2',
      '.zip', '.apk', '.tar', '.gz', '.xz', '.zst', '.bz2', '.git'
    ];
    const lower = name.toLowerCase();
    for (const ext of exts) {
      if (lower.endsWith(ext) && name.length > ext.length) {
        return name.slice(0, name.length - ext.length);
      }
    }
    return name;
  }

  function defaultMountPath(source, kind) {
    switch (kind) {
      case 'toolchain_go': return '/opt/go';
      case 'toolchain_rust': return '/opt/rust';
      case 'toolchain_zig': return '/opt/zig';
      case 'toolchain_c':
      case 'toolchain_python':
      case 'toolchain_node':
        return '/';
      default: {
        if (kind === 'url') {
          const gh = parseGitHubRepoUrl(source);
          if (gh) {
            return '/home/user/' + gh.repo;
          }
        }
        let s = String(source || '');
        if (kind === 'url') {
          const q = s.indexOf('?');
          if (q >= 0) s = s.slice(0, q);
          const h = s.indexOf('#');
          if (h >= 0) s = s.slice(0, h);
        }
        s = s.replace(/[/\\]+$/, '');
        const lastSlash = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
        const base = lastSlash >= 0 ? s.slice(lastSlash + 1) : s;
        const stripped = stripCompressionExtensions(base);
        return '/opt/' + (stripped.length > 0 ? stripped : 'mount');
      }
    }
  }

  function parseMountSpec(param) {
    if (!param || typeof param !== 'string') {
      throw new Error('InvalidMountSpec: empty mount spec');
    }
    let explicitMount = null;
    let sourceRaw = param;
    if (!isWindowsDrivePath(param) && !hasUrlScheme(param)) {
      const colonIdx = param.indexOf(':');
      if (colonIdx >= 0) {
        const left = param.slice(0, colonIdx);
        const right = param.slice(colonIdx + 1);
        if (!left || !right) {
          throw new Error('InvalidMountSpec: empty mount path or source');
        }
        explicitMount = left;
        sourceRaw = right;
      }
    }
    const kind = classifySource(sourceRaw);
    const mountPath = explicitMount
      ? normalizePosixMountPath(explicitMount)
      : defaultMountPath(sourceRaw, kind);
    return {
      mountPath,
      source: sourceRaw,
      kind
    };
  }

  function deriveArgv0(pathname) {
    const raw = String(pathname || '');
    const trimmed = raw.replace(/\/+$/, '');
    const slash = trimmed.lastIndexOf('/');
    const base = slash >= 0 ? trimmed.slice(slash + 1) : trimmed;
    return base || 'vegetable.html';
  }

  function parseUrlParams(search, options = {}) {
    const argv0 = options.argv0 || deriveArgv0(options.pathname);
    const args = [argv0];
    const mounts = [];
    let flat = false;

    const rawSearch = typeof search === 'string' ? search : '';
    const params = new URLSearchParams(rawSearch.startsWith('?') ? rawSearch.slice(1) : rawSearch);

    for (const [key, value] of params.entries()) {
      if (key === 'mount') {
        if (value) mounts.push(parseMountSpec(value));
        continue;
      }
      if (key === 'flat') {
        flat = value !== '0' && value !== 'false';
        continue;
      }
      if (key === 'super_demo') {
        if (value === '0' || value === 'false') flat = true;
        else if (value === '1' || value === 'true') flat = false;
        continue;
      }
      if (LOADER_PARAMS.has(key)) continue;

      if (key === '_' || key === 'arg') {
        args.push(value);
        continue;
      }

      if (value === '') {
        args.push(key.length === 1 ? `-${key}` : `--${key}`);
      } else if (key.length === 1) {
        args.push(`-${key}`, value);
      } else {
        args.push(`--${key}=${value}`);
      }
    }

    return { args, mounts, flat };
  }

  // ── In-memory read-only VFS mount ──────────────────────────────────────────

  class MemoryTreeMount {
    constructor(mountPoint, name) {
      this.mountPoint = normalizePosixMountPath(mountPoint);
      this.name = name || 'memory-mount';
      this.binDirs = [];
      this.env = {};
      this.entries = new Map();
      this.dirs = new Map();
      this._ensureDir(this.mountPoint, Date.now());
    }

    _ensureDir(dirPath, mtime) {
      const norm = normalizePosixMountPath(dirPath);
      if (!this.dirs.has(norm)) {
        this.dirs.set(norm, new Set());
      }
      if (!this.entries.has(norm)) {
        this.entries.set(norm, {
          path: norm,
          type: 'dir',
          mode: 0o755,
          size: 0,
          mtime: mtime || Date.now()
        });
      }
      if (norm !== '/' && norm !== this.mountPoint) {
        const parent = norm.slice(0, norm.lastIndexOf('/')) || '/';
        if (this.covers(parent)) {
          this._ensureDir(parent, mtime);
          this.dirs.get(parent).add(norm);
        }
      }
    }

    addFile(relPath, content, mode = 0o644, mtime = Date.now()) {
      const cleanRel = String(relPath || '').replace(/^\/+/, '');
      if (!cleanRel) return;
      const fullPath = this.mountPoint === '/' ? `/${cleanRel}` : `${this.mountPoint}/${cleanRel}`;
      const norm = normalizePosixMountPath(fullPath);
      const parent = norm.slice(0, norm.lastIndexOf('/')) || '/';
      this._ensureDir(parent, mtime);
      if (this.dirs.has(parent)) {
        this.dirs.get(parent).add(norm);
      }
      const bytes = content instanceof Uint8Array ? content : new Uint8Array(content);
      this.entries.set(norm, {
        path: norm,
        type: 'file',
        mode: mode & 0o777,
        size: bytes.byteLength,
        mtime,
        content: bytes
      });
    }

    addDir(relPath, mode = 0o755, mtime = Date.now()) {
      const cleanRel = String(relPath || '').replace(/^\/+/, '');
      const fullPath = !cleanRel
        ? this.mountPoint
        : (this.mountPoint === '/' ? `/${cleanRel}` : `${this.mountPoint}/${cleanRel}`);
      const norm = normalizePosixMountPath(fullPath);
      this._ensureDir(norm, mtime);
      const ent = this.entries.get(norm);
      if (ent && mode) ent.mode = mode & 0o777;
    }

    covers(path) {
      const norm = normalizePosixMountPath(path);
      return this.mountPoint === '/' || norm === this.mountPoint || norm.startsWith(this.mountPoint + '/');
    }

    hasExactEntry(path) {
      return this.entries.has(normalizePosixMountPath(path));
    }

    async readdir(path) {
      const norm = normalizePosixMountPath(path);
      const children = this.dirs.get(norm);
      if (!children) return [];
      const out = [];
      for (const childPath of children) {
        const ent = this.entries.get(childPath);
        if (ent) out.push(ent);
      }
      return out;
    }

    async getEntry(path) {
      return this.entries.get(normalizePosixMountPath(path)) || null;
    }

    async statEntry(path) {
      return this.getEntry(path);
    }
  }

  // ── Archive & Compression Helpers ──────────────────────────────────────────

  function detectArchiveFormat(bytes) {
    if (!(bytes instanceof Uint8Array)) bytes = new Uint8Array(bytes);
    if (bytes.length >= 4 && bytes[0] === 0x50 && bytes[1] === 0x4b &&
        ((bytes[2] === 3 && bytes[3] === 4) || (bytes[2] === 5 && bytes[3] === 6))) {
      return 'zip';
    }
    if (bytes.length >= 2 && bytes[0] === 0x1f && bytes[1] === 0x8b) {
      return 'gzip';
    }
    if (bytes.length >= 6 && bytes[0] === 0xfd && bytes[1] === 0x37 &&
        bytes[2] === 0x7a && bytes[3] === 0x58 && bytes[4] === 0x5a && bytes[5] === 0x00) {
      return 'xz';
    }
    if (bytes.length >= 4 && bytes[0] === 0x28 && bytes[1] === 0xb5 &&
        bytes[2] === 0x2f && bytes[3] === 0xfd) {
      return 'zstd';
    }
    if (bytes.length >= 263) {
      const magic = new TextDecoder().decode(bytes.subarray(257, 262));
      if (magic === 'ustar') return 'tar';
    }
    return 'unknown';
  }

  async function decompressWithStream(format, bytes) {
    if (typeof DecompressionStream !== 'function') {
      throw new Error(`DecompressionStream('${format}') is not available in this environment`);
    }
    const ds = new DecompressionStream(format);
    const writer = ds.writable.getWriter();
    const writePromise = writer.write(bytes).then(() => writer.close());
    const resp = new Response(ds.readable);
    const [ab] = await Promise.all([resp.arrayBuffer(), writePromise]);
    return new Uint8Array(ab);
  }

  function parseTarOctal(bytes) {
    let str = '';
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      if (b === 0 || b === 32) {
        if (str.length > 0) break;
        continue;
      }
      str += String.fromCharCode(b);
    }
    return str ? parseInt(str, 8) || 0 : 0;
  }

  function parseTarIntoMount(tarBytes, mount, stripComponents = 0) {
    const dec = new TextDecoder();
    let off = 0;
    let nextLongName = null;

    while (off + 512 <= tarBytes.length) {
      const hdr = tarBytes.subarray(off, off + 512);
      off += 512;

      let allZero = true;
      for (let i = 0; i < 512; i++) {
        if (hdr[i] !== 0) { allZero = false; break; }
      }
      if (allZero) break;

      const rawName = dec.decode(hdr.subarray(0, 100)).split('\0')[0];
      const prefix = dec.decode(hdr.subarray(345, 500)).split('\0')[0];
      let fullName = nextLongName !== null
        ? nextLongName
        : (prefix ? `${prefix}/${rawName}` : rawName);
      nextLongName = null;

      const mode = parseTarOctal(hdr.subarray(100, 108)) || 0o644;
      const size = parseTarOctal(hdr.subarray(124, 136));
      const mtime = (parseTarOctal(hdr.subarray(136, 148)) || 0) * 1000 || Date.now();
      const typeFlag = String.fromCharCode(hdr[156] || 48);

      const dataBlocks = Math.ceil(size / 512) * 512;
      const payload = off + size <= tarBytes.length ? tarBytes.subarray(off, off + size) : new Uint8Array(0);
      off += dataBlocks;

      if (typeFlag === 'L') {
        nextLongName = dec.decode(payload).split('\0')[0];
        continue;
      }
      if (typeFlag === 'x' || typeFlag === 'g') {
        continue;
      }

      const parts = fullName.replace(/\\/g, '/').split('/').filter((s) => s && s !== '.' && s !== '..');
      if (parts.length <= stripComponents) continue;
      const rel = parts.slice(stripComponents).join('/');

      if (typeFlag === '5') {
        mount.addDir(rel, mode || 0o755, mtime);
      } else if (typeFlag === '0' || typeFlag === '\0') {
        mount.addFile(rel, payload.slice(), mode || 0o644, mtime);
      }
    }
    return mount;
  }

  async function unpackArchiveToMount(fs, mountPoint, bytes, opts = {}) {
    const raw = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    const fmt = detectArchiveFormat(raw);
    if (fmt === 'zip') {
      const ZipMountCtor = opts.ZipMount || (global.washmhostExports && global.washmhostExports.ZipMount);
      if (!ZipMountCtor) {
        throw new Error('ZipMount unavailable');
      }
      const m = new ZipMountCtor(raw, { mountPoint, name: opts.name || 'zip-mount', stripComponents: opts.stripComponents || 0 });
      fs.addMount(m);
      return m;
    }

    let tarBytes = raw;
    if (fmt === 'gzip') {
      tarBytes = await decompressWithStream('gzip', raw);
    } else if (fmt === 'zstd') {
      if (typeof opts.zstdDecompress !== 'function') {
        throw new Error('zstdDecompress unavailable for .tar.zst mount');
      }
      tarBytes = opts.zstdDecompress(raw);
    } else if (fmt === 'xz') {
      if (typeof opts.xzDecompress !== 'function') {
        throw new Error('XZ archive decompression is not supported in browser ?mount=; use .tar.gz, .tar.zst, .zip, or .tar');
      }
      tarBytes = await opts.xzDecompress(raw);
    } else if (fmt !== 'tar') {
      throw new Error(`Unsupported archive format (${fmt}) for ${opts.name || mountPoint}`);
    }

    const mount = new MemoryTreeMount(mountPoint, opts.name || 'tar-mount');
    parseTarIntoMount(tarBytes, mount, opts.stripComponents || 0);
    fs.addMount(mount);
    return mount;
  }

  // ── Git Smart-HTTP Shallow Clone ───────────────────────────────────────────

  function parseGitAdvertisement(bodyText) {
    let pos = 0;
    let headOid = null;
    let firstBranchOid = null;

    while (pos + 4 <= bodyText.length) {
      const lenHex = bodyText.slice(pos, pos + 4);
      const pktLen = parseInt(lenHex, 16);
      if (Number.isNaN(pktLen)) return null;
      pos += 4;
      if (pktLen === 0) continue;
      if (pktLen < 4 || pos + (pktLen - 4) > bodyText.length) return null;
      const payload = bodyText.slice(pos, pos + (pktLen - 4)).replace(/[\r\n]+$/, '');
      pos += pktLen - 4;
      if (!payload || payload.startsWith('#')) continue;

      const nul = payload.indexOf('\0');
      const refPart = nul >= 0 ? payload.slice(0, nul) : payload;
      const sp = refPart.indexOf(' ');
      if (sp < 0) continue;
      const oid = refPart.slice(0, sp);
      const refName = refPart.slice(sp + 1);
      if (!/^[0-9a-fA-F]{40}$/.test(oid)) continue;

      if (refName === 'HEAD') headOid = oid.toLowerCase();
      else if (!firstBranchOid && refName.startsWith('refs/heads/')) firstBranchOid = oid.toLowerCase();
    }
    return headOid || firstBranchOid;
  }

  function pktLine(payload) {
    const hex = (payload.length + 4).toString(16).padStart(4, '0');
    return hex + payload;
  }

  function buildUploadPackRequest(oidHex) {
    return pktLine(`want ${oidHex} side-band-64k ofs-delta shallow no-progress\n`) +
      pktLine('deepen 1\n') +
      '0000' +
      pktLine('done\n');
  }

  function demuxSideband(respBytes) {
    if (respBytes.length >= 4 &&
        respBytes[0] === 0x50 && respBytes[1] === 0x41 && respBytes[2] === 0x43 && respBytes[3] === 0x4b) {
      return respBytes;
    }
    const chunks = [];
    let total = 0;
    let pos = 0;
    while (pos + 4 <= respBytes.length) {
      const lenHex = String.fromCharCode(respBytes[pos], respBytes[pos + 1], respBytes[pos + 2], respBytes[pos + 3]);
      const pktLen = parseInt(lenHex, 16);
      if (Number.isNaN(pktLen)) break;
      pos += 4;
      if (pktLen === 0) continue;
      if (pktLen < 4 || pos + (pktLen - 4) > respBytes.length) break;
      const payload = respBytes.subarray(pos, pos + (pktLen - 4));
      pos += pktLen - 4;
      if (payload.length > 0 && payload[0] === 1) {
        const data = payload.subarray(1);
        chunks.push(data);
        total += data.length;
      }
    }
    const out = new Uint8Array(total);
    let off = 0;
    for (const c of chunks) {
      out.set(c, off);
      off += c.length;
    }
    return out;
  }

  function applyGitDelta(base, delta) {
    let pos = 0;
    const readVarint = () => {
      let val = 0, shift = 0;
      while (pos < delta.length) {
        const b = delta[pos++];
        val |= (b & 0x7f) << shift;
        if ((b & 0x80) === 0) break;
        shift += 7;
      }
      return val;
    };
    readVarint(); // src size
    const dstSize = readVarint();
    const out = new Uint8Array(dstSize);
    let outPos = 0;
    while (pos < delta.length) {
      const cmd = delta[pos++];
      if (cmd & 0x80) {
        let cpOff = 0, cpSize = 0;
        if (cmd & 0x01) cpOff |= delta[pos++];
        if (cmd & 0x02) cpOff |= delta[pos++] << 8;
        if (cmd & 0x04) cpOff |= delta[pos++] << 16;
        if (cmd & 0x08) cpOff |= delta[pos++] << 24;
        if (cmd & 0x10) cpSize |= delta[pos++];
        if (cmd & 0x20) cpSize |= delta[pos++] << 8;
        if (cmd & 0x40) cpSize |= delta[pos++] << 16;
        if (cpSize === 0) cpSize = 0x10000;
        out.set(base.subarray(cpOff, cpOff + cpSize), outPos);
        outPos += cpSize;
      } else if (cmd > 0) {
        out.set(delta.subarray(pos, pos + cmd), outPos);
        pos += cmd;
        outPos += cmd;
      }
    }
    return out;
  }

  async function sha1HexOfGitObject(typeNum, data) {
    const typeName = typeNum === 1 ? 'commit' : typeNum === 2 ? 'tree' : typeNum === 3 ? 'blob' : 'tag';
    const header = new TextEncoder().encode(`${typeName} ${data.length}\0`);
    const buf = new Uint8Array(header.length + data.length);
    buf.set(header, 0);
    buf.set(data, header.length);
    const digest = await crypto.subtle.digest('SHA-1', buf);
    return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, '0')).join('');
  }

  async function inflateZlibChunk(packBytes, startPos) {
    // Use DecompressionStream('deflate') on a slice; find exact consumed length if needed via pako/raw?
    // Wait: DecompressionStream('deflate') consumes the zlib stream and ignores trailing bytes,
    // OR we can decode zlib header + raw deflate stream. In browser, Response(ds.readable) reads until zlib EOF!
    // To know the exact compressed byte length of the entry in the packfile, we also track bytes or parse RFC 1950/1951?
    // Even simpler: a tiny JS inflate with exact input byte cursor! Let's include a compact RFC1950+1951 inflate (~70 lines)
    // OR let's check if we need exact cursor: yes, packfile entries are packed back-to-back with no length prefix!
    return inflateZlibWithCursor(packBytes, startPos);
  }

  // Compact RFC 1950 + RFC 1951 inflate returning { data: Uint8Array, nextPos: number }
  function inflateZlibWithCursor(buf, startPos) {
    let pos = startPos;
    const cmf = buf[pos++];
    const flg = buf[pos++];
    if ((cmf & 0x0f) !== 8 || ((cmf * 256 + flg) % 31) !== 0) {
      throw new Error('Invalid zlib header in git pack');
    }
    if (flg & 0x20) pos += 4;

    let bitBuf = 0, bitCnt = 0;
    const ensureBits = (n) => {
      while (bitCnt < n) {
        if (pos >= buf.length) throw new Error('Unexpected EOF in deflate stream');
        bitBuf |= buf[pos++] << bitCnt;
        bitCnt += 8;
      }
    };
    const readBits = (n) => {
      ensureBits(n);
      const v = bitBuf & ((1 << n) - 1);
      bitBuf >>>= n;
      bitCnt -= n;
      return v;
    };
    const alignByte = () => {
      const skip = bitCnt & 7;
      bitBuf >>>= skip;
      bitCnt -= skip;
    };

    const buildTree = (lengths) => {
      const maxLen = Math.max(1, ...lengths);
      const blCount = new Int32Array(maxLen + 1);
      for (const l of lengths) if (l > 0) blCount[l]++;
      const nextCode = new Int32Array(maxLen + 1);
      let code = 0;
      for (let bits = 1; bits <= maxLen; bits++) {
        code = (code + blCount[bits - 1]) << 1;
        nextCode[bits] = code;
      }
      const table = new Map();
      for (let sym = 0; sym < lengths.length; sym++) {
        const len = lengths[sym];
        if (len > 0) {
          let c = nextCode[len]++;
          let rev = 0;
          for (let i = 0; i < len; i++) {
            rev = (rev << 1) | (c & 1);
            c >>>= 1;
          }
          table.set((len << 16) | rev, sym);
        }
      }
      return { table, maxLen };
    };

    const readSym = (tree) => {
      let code = 0;
      for (let len = 1; len <= tree.maxLen; len++) {
        code |= readBits(1) << (len - 1);
        const sym = tree.table.get((len << 16) | code);
        if (sym !== undefined) return sym;
      }
      throw new Error('Invalid Huffman code in deflate');
    };

    const fixedLit = (() => {
      const l = new Uint8Array(288);
      l.fill(8, 0, 144); l.fill(9, 144, 256); l.fill(7, 256, 280); l.fill(8, 280, 288);
      return buildTree(l);
    })();
    const fixedDist = (() => {
      const l = new Uint8Array(32).fill(5);
      return buildTree(l);
    })();

    const lenBase = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
    const lenExtra = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
    const distBase = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
    const distExtra = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
    const clOrder = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];

    const out = [];
    let bfinal = 0;
    while (!bfinal) {
      bfinal = readBits(1);
      const btype = readBits(2);
      if (btype === 0) {
        alignByte();
        const len = readBits(16);
        readBits(16); // nlen
        for (let i = 0; i < len; i++) out.push(readBits(8));
      } else {
        let litTree = fixedLit, distTree = fixedDist;
        if (btype === 2) {
          const hlit = readBits(5) + 257;
          const hdist = readBits(5) + 1;
          const hclen = readBits(4) + 4;
          const clLens = new Uint8Array(19);
          for (let i = 0; i < hclen; i++) clLens[clOrder[i]] = readBits(3);
          const clTree = buildTree(clLens);
          const allLens = new Uint8Array(hlit + hdist);
          let idx = 0;
          while (idx < hlit + hdist) {
            const sym = readSym(clTree);
            if (sym < 16) allLens[idx++] = sym;
            else {
              const rep = sym === 16 ? readBits(2) + 3 : sym === 17 ? readBits(3) + 3 : readBits(7) + 11;
              const val = sym === 16 ? allLens[idx - 1] : 0;
              for (let r = 0; r < rep; r++) allLens[idx++] = val;
            }
          }
          litTree = buildTree(allLens.subarray(0, hlit));
          distTree = buildTree(allLens.subarray(hlit));
        }
        while (true) {
          const sym = readSym(litTree);
          if (sym < 256) out.push(sym);
          else if (sym === 256) break;
          else {
            const lIdx = sym - 257;
            const length = lenBase[lIdx] + readBits(lenExtra[lIdx]);
            const dSym = readSym(distTree);
            const dist = distBase[dSym] + readBits(distExtra[dSym]);
            for (let i = 0; i < length; i++) out.push(out[out.length - dist]);
          }
        }
      }
    }
    alignByte();
    // Skip 4-byte adler32 (note: readBits may have buffered bytes into bitBuf)
    pos -= (bitCnt >> 3);
    pos += 4;
    return { data: new Uint8Array(out), nextPos: pos };
  }

  async function unpackGitPackIntoMount(packBytes, headOid, mount) {
    if (packBytes.length < 12 ||
        packBytes[0] !== 0x50 || packBytes[1] !== 0x41 || packBytes[2] !== 0x43 || packBytes[3] !== 0x4b) {
      throw new Error('Invalid git packfile header');
    }
    const view = new DataView(packBytes.buffer, packBytes.byteOffset, packBytes.byteLength);
    const objCount = view.getUint32(8, false);
    let pos = 12;

    const byOffset = new Map();
    const byOid = new Map();

    for (let i = 0; i < objCount; i++) {
      const objStart = pos;
      let b = packBytes[pos++];
      const type = (b >> 4) & 7;
      let size = b & 0x0f;
      let shift = 4;
      while (b & 0x80) {
        b = packBytes[pos++];
        size |= (b & 0x7f) << shift;
        shift += 7;
      }

      let baseObj = null;
      let refOid = null;
      if (type === 6) {
        let ofsByte = packBytes[pos++];
        let backOff = ofsByte & 0x7f;
        while (ofsByte & 0x80) {
          ofsByte = packBytes[pos++];
          backOff = ((backOff + 1) << 7) | (ofsByte & 0x7f);
        }
        baseObj = byOffset.get(objStart - backOff) || null;
      } else if (type === 7) {
        refOid = Array.from(packBytes.subarray(pos, pos + 20)).map((x) => x.toString(16).padStart(2, '0')).join('');
        pos += 20;
        baseObj = byOid.get(refOid) || null;
      }

      const inflated = await inflateZlibChunk(packBytes, pos);
      pos = inflated.nextPos;

      let resolvedType = type;
      let resolvedData = inflated.data;
      if (type === 6 || type === 7) {
        if (!baseObj) throw new Error('Missing base object for git delta');
        resolvedType = baseObj.type;
        resolvedData = applyGitDelta(baseObj.data, inflated.data);
      }

      const oid = await sha1HexOfGitObject(resolvedType, resolvedData);
      const entry = { type: resolvedType, data: resolvedData, oid };
      byOffset.set(objStart, entry);
      byOid.set(oid, entry);
    }

    const commitObj = byOid.get(headOid) || Array.from(byOid.values()).find((o) => o.type === 1);
    if (!commitObj) throw new Error('Git pack missing root commit');
    const commitText = new TextDecoder().decode(commitObj.data);
    const treeMatch = /^tree ([0-9a-f]{40})/m.exec(commitText);
    if (!treeMatch) throw new Error('Git commit missing tree');

    const walkTree = (treeOid, prefix) => {
      const treeObj = byOid.get(treeOid);
      if (!treeObj) return;
      const buf = treeObj.data;
      let p = 0;
      while (p < buf.length) {
        const sp = buf.indexOf(0x20, p);
        const nul = buf.indexOf(0x00, sp + 1);
        if (sp < 0 || nul < 0 || nul + 21 > buf.length) break;
        const modeStr = new TextDecoder().decode(buf.subarray(p, sp));
        const name = new TextDecoder().decode(buf.subarray(sp + 1, nul));
        const childOid = Array.from(buf.subarray(nul + 1, nul + 21)).map((x) => x.toString(16).padStart(2, '0')).join('');
        p = nul + 21;
        const rel = prefix ? `${prefix}/${name}` : name;
        const mode = parseInt(modeStr, 8) || 0o644;
        if (modeStr === '40000' || modeStr === '040000') {
          mount.addDir(rel, 0o755);
          walkTree(childOid, rel);
        } else {
          const blob = byOid.get(childOid);
          if (blob) mount.addFile(rel, blob.data, mode);
        }
      }
    };

    walkTree(treeMatch[1], '');
    return mount;
  }

  async function tryGitClone(fetchFn, fs, mountPoint, baseUrl) {
    const trimmed = baseUrl.replace(/\/+$/, '');
    const candidates = trimmed.endsWith('.git') ? [trimmed] : [trimmed, `${trimmed}.git`];
    for (const candidate of candidates) {
      const probeUrl = `${candidate}/info/refs?service=git-upload-pack`;
      let resp;
      try {
        resp = await fetchFn(probeUrl, {
          method: 'GET',
          headers: { Accept: 'application/x-git-upload-pack-advertisement' }
        });
      } catch (_) {
        continue;
      }
      if (!resp || !resp.ok) continue;
      const ct = resp.headers && resp.headers.get ? (resp.headers.get('content-type') || '') : '';
      if (!ct.startsWith('application/x-git-upload-pack-advertisement')) continue;
      const advText = await resp.text();
      const headOid = parseGitAdvertisement(advText);
      if (!headOid) continue;

      const packResp = await fetchFn(`${candidate}/git-upload-pack`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-git-upload-pack-request' },
        body: buildUploadPackRequest(headOid)
      });
      if (!packResp || !packResp.ok) {
        throw new Error(`git-upload-pack failed (${packResp ? packResp.status : 'network'})`);
      }
      const rawPack = new Uint8Array(await packResp.arrayBuffer());
      const pack = demuxSideband(rawPack);
      const mount = new MemoryTreeMount(mountPoint, `git:${candidate}`);
      await unpackGitPackIntoMount(pack, headOid, mount);
      fs.addMount(mount);
      return mount;
    }
    return null;
  }

  function parseGitHubRepoUrl(rawUrl) {
    let u;
    try {
      u = new URL(rawUrl);
    } catch (_) {
      return null;
    }
    if (u.hostname.toLowerCase() !== 'github.com') return null;
    const parts = u.pathname.replace(/^\/+|\/+$/g, '').split('/').filter(Boolean);
    if (parts.length < 2) return null;
    const owner = parts[0];
    const repo = parts[1].replace(/\.git$/i, '');
    if (!owner || !repo) return null;
    if (parts.length === 2) {
      return { owner, repo, ref: null };
    }
    if (parts[2] === 'tree' && parts.length >= 4) {
      return { owner, repo, ref: parts.slice(3).join('/') };
    }
    return null;
  }

  class GitHubLazyMount {
    constructor(mountPoint, opts) {
      this.mountPoint = normalizePosixMountPath(mountPoint);
      this.owner = opts.owner;
      this.repo = opts.repo;
      this.ref = opts.ref;
      this.encodedRef = opts.ref.split('/').map((s) => encodeURIComponent(s)).join('/');
      this.name = opts.name || `github:${this.owner}/${this.repo}@${this.ref}`;
      this.fetchFn = opts.fetchFn;
      this.apiHeaders = opts.apiHeaders || { Accept: 'application/vnd.github+json' };
      this.binDirs = [];
      this.env = {};
      this.readOnly = true;
      this.entries = new Map();
      this.dirs = new Map();
      this._loadedDirs = new Set();
      this._inflightDirs = new Map();
      this._treeShas = new Map();

      this.entries.set(this.mountPoint, {
        path: this.mountPoint,
        type: 'dir',
        mode: 0o755,
        size: 0,
        mtime: Date.now()
      });
      this.dirs.set(this.mountPoint, new Set());
      if (opts.rootTreeSha) {
        this._treeShas.set(this.mountPoint, opts.rootTreeSha);
      }
      if (Array.isArray(opts.rootEntries)) {
        this._populateDir(this.mountPoint, opts.rootEntries);
      }
    }

    _relPath(normPath) {
      if (normPath === this.mountPoint) return '';
      if (this.mountPoint === '/') return normPath.slice(1);
      return normPath.slice(this.mountPoint.length + 1);
    }

    _joinPath(parentNorm, name) {
      return parentNorm === '/' ? `/${name}` : `${parentNorm}/${name}`;
    }

    _rawUrl(relPath) {
      const encodedPath = relPath.split('/').map((s) => encodeURIComponent(s)).join('/');
      return `https://raw.githubusercontent.com/${encodeURIComponent(this.owner)}/${encodeURIComponent(this.repo)}/${this.encodedRef}/${encodedPath}`;
    }

    _populateDir(dirNorm, items) {
      let childSet = this.dirs.get(dirNorm);
      if (!childSet) {
        childSet = new Set();
        this.dirs.set(dirNorm, childSet);
      }
      const now = Date.now();
      for (const item of items) {
        if (!item || !item.path || item.path.includes('/')) continue;
        const childPath = normalizePosixMountPath(this._joinPath(dirNorm, item.path));
        childSet.add(childPath);
        if (item.type === 'tree') {
          this.entries.set(childPath, {
            path: childPath,
            type: 'dir',
            mode: 0o755,
            size: 0,
            mtime: now
          });
          if (!this.dirs.has(childPath)) this.dirs.set(childPath, new Set());
          if (item.sha) this._treeShas.set(childPath, item.sha);
        } else if (item.mode === '120000') {
          this.entries.set(childPath, {
            path: childPath,
            type: 'symlink',
            mode: 0o777,
            size: Number(item.size || 0),
            mtime: now,
            target: null,
            relPath: this._relPath(childPath)
          });
        } else if (item.type === 'blob') {
          const mode = item.mode === '100755' ? 0o755 : 0o644;
          this.entries.set(childPath, {
            path: childPath,
            type: 'file',
            mode,
            size: Number(item.size || 0),
            mtime: now,
            relPath: this._relPath(childPath)
          });
        }
      }
      this._loadedDirs.add(dirNorm);
    }

    async _ensureDirLoaded(dirNorm) {
      if (this._loadedDirs.has(dirNorm)) return true;
      const inflight = this._inflightDirs.get(dirNorm);
      if (inflight) return inflight;
      const sha = this._treeShas.get(dirNorm);
      if (!sha) return false;

      const promise = (async () => {
        const url = `https://api.github.com/repos/${encodeURIComponent(this.owner)}/${encodeURIComponent(this.repo)}/git/trees/${encodeURIComponent(sha)}`;
        const resp = await this.fetchFn(url, { headers: this.apiHeaders });
        if (!resp || !resp.ok) {
          throw new Error(`GitHub tree fetch failed for ${this.owner}/${this.repo} (${dirNorm}): HTTP ${resp ? resp.status : 'error'}`);
        }
        const json = await resp.json();
        const items = Array.isArray(json && json.tree) ? json.tree : [];
        this._populateDir(dirNorm, items);
        return true;
      })().finally(() => {
        this._inflightDirs.delete(dirNorm);
      });

      this._inflightDirs.set(dirNorm, promise);
      return promise;
    }

    async _ensureAncestorsLoaded(targetNorm) {
      if (targetNorm === this.mountPoint) {
        return this._ensureDirLoaded(this.mountPoint);
      }
      const rel = this._relPath(targetNorm);
      const segs = rel.split('/').filter(Boolean);
      let cur = this.mountPoint;
      for (let i = 0; i < segs.length - 1; i++) {
        const loaded = await this._ensureDirLoaded(cur);
        if (!loaded) return false;
        const next = normalizePosixMountPath(this._joinPath(cur, segs[i]));
        const nextEnt = this.entries.get(next);
        if (!nextEnt || nextEnt.type !== 'dir') return false;
        cur = next;
      }
      return this._ensureDirLoaded(cur);
    }

    async _fetchRawBytes(relPath) {
      const resp = await this.fetchFn(this._rawUrl(relPath));
      if (!resp || !resp.ok) {
        throw new Error(`GitHub raw fetch failed for ${relPath}: HTTP ${resp ? resp.status : 'error'}`);
      }
      return new Uint8Array(await resp.arrayBuffer());
    }

    covers(path) {
      const norm = normalizePosixMountPath(path);
      return this.mountPoint === '/' || norm === this.mountPoint || norm.startsWith(this.mountPoint + '/');
    }

    hasExactEntry(path) {
      return this.entries.has(normalizePosixMountPath(path));
    }

    async statEntry(path) {
      const norm = normalizePosixMountPath(path);
      if (!this.covers(norm)) return null;
      if (norm !== this.mountPoint) {
        const ok = await this._ensureAncestorsLoaded(norm);
        if (!ok) return null;
      }
      const ent = this.entries.get(norm);
      if (!ent) return null;
      if (ent.type === 'symlink') {
        if (ent.target === null) {
          const raw = await this._fetchRawBytes(ent.relPath);
          ent.target = new TextDecoder().decode(raw);
          ent.size = raw.byteLength;
        }
        return {
          path: ent.path,
          type: 'symlink',
          target: ent.target,
          mode: ent.mode,
          size: ent.size,
          mtime: ent.mtime
        };
      }
      return {
        path: ent.path,
        type: ent.type,
        mode: ent.mode,
        size: ent.size,
        mtime: ent.mtime
      };
    }

    async readdir(path) {
      const norm = normalizePosixMountPath(path);
      if (!this.covers(norm)) return null;
      if (norm !== this.mountPoint) {
        const ok = await this._ensureAncestorsLoaded(norm);
        if (!ok) return null;
      }
      const ent = this.entries.get(norm);
      if (!ent || ent.type !== 'dir') return null;
      await this._ensureDirLoaded(norm);
      const children = this.dirs.get(norm);
      if (!children) return [];
      const out = [];
      for (const childPath of children) {
        const child = this.entries.get(childPath);
        if (child) {
          out.push({
            path: child.path,
            type: child.type,
            mode: child.mode,
            size: child.size,
            mtime: child.mtime
          });
        }
      }
      return out;
    }

    async getEntry(path) {
      const norm = normalizePosixMountPath(path);
      if (!this.covers(norm)) return null;
      if (norm !== this.mountPoint) {
        const ok = await this._ensureAncestorsLoaded(norm);
        if (!ok) return null;
      }
      const ent = this.entries.get(norm);
      if (!ent) return null;
      if (ent.type === 'dir') {
        return { path: ent.path, type: 'dir', mode: ent.mode, size: 0, mtime: ent.mtime };
      }
      if (ent.type === 'symlink') {
        return this.statEntry(norm);
      }
      const bytes = await this._fetchRawBytes(ent.relPath);
      return {
        path: ent.path,
        type: 'file',
        mode: ent.mode,
        size: bytes.byteLength,
        mtime: ent.mtime,
        content: bytes
      };
    }
  }

  async function tryGitHubApiMount(fetchFn, fs, mountPoint, baseUrl) {
    const gh = parseGitHubRepoUrl(baseUrl);
    if (!gh) return null;

    const apiHeaders = { Accept: 'application/vnd.github+json' };
    let ref = gh.ref;
    if (!ref) {
      const repoResp = await fetchFn(
        `https://api.github.com/repos/${encodeURIComponent(gh.owner)}/${encodeURIComponent(gh.repo)}`,
        { headers: apiHeaders }
      );
      if (!repoResp || !repoResp.ok) {
        throw new Error(`GitHub repo lookup failed for ${gh.owner}/${gh.repo}: HTTP ${repoResp ? repoResp.status : 'error'}`);
      }
      const repoJson = await repoResp.json();
      ref = (repoJson && repoJson.default_branch) || 'main';
    }

    const treeResp = await fetchFn(
      `https://api.github.com/repos/${encodeURIComponent(gh.owner)}/${encodeURIComponent(gh.repo)}/git/trees/${encodeURIComponent(ref)}`,
      { headers: apiHeaders }
    );
    if (!treeResp || !treeResp.ok) {
      throw new Error(`GitHub tree fetch failed for ${gh.owner}/${gh.repo}@${ref}: HTTP ${treeResp ? treeResp.status : 'error'}`);
    }
    const treeJson = await treeResp.json();
    const entries = Array.isArray(treeJson && treeJson.tree) ? treeJson.tree : [];

    const mount = new GitHubLazyMount(mountPoint, {
      owner: gh.owner,
      repo: gh.repo,
      ref,
      fetchFn,
      apiHeaders,
      rootTreeSha: treeJson && treeJson.sha ? treeJson.sha : null,
      rootEntries: entries
    });

    fs.addMount(mount);
    return mount;
  }

  async function bootstrapMounts(fs, specs, opts = {}) {
    if (!Array.isArray(specs) || specs.length === 0) return [];
    const fetchFn = opts.fetch || (typeof fetch === 'function' ? fetch.bind(globalThis) : null);
    const log = typeof opts.log === 'function' ? opts.log : () => {};
    const results = [];

    for (const spec of specs) {
      if (spec.kind.startsWith('toolchain_')) {
        const tcName = spec.kind.replace('toolchain_', '');
        log(`[mount] mounting toolchain ${tcName} at ${spec.mountPath}...\r\n`);
        if (opts.mountToolchain) {
          await opts.mountToolchain(tcName);
        } else if (global.washmhostExports && typeof global.washmhostExports.mountToolchain === 'function') {
          await global.washmhostExports.mountToolchain(fs, tcName, opts.toolchainBaseUrl, { fetch: fetchFn });
        } else {
          throw new Error(`Toolchain mount unavailable for ${tcName}`);
        }
        results.push(spec);
        continue;
      }

      if (spec.kind === 'local_file') {
        if (isWindowsDrivePath(spec.source) || (!spec.source.startsWith('./') && !spec.source.startsWith('../') && !spec.source.startsWith('/'))) {
          throw new Error(`Local OS paths cannot be fetched from URL ?mount=${spec.source}; use Ctrl+M or /mount to mount a local directory`);
        }
      }

      if (!fetchFn) throw new Error('fetch unavailable for ?mount=');
      log(`[mount] fetching ${spec.source} -> ${spec.mountPath}...\r\n`);

      if (parseGitHubRepoUrl(spec.source)) {
        const ghMount = await tryGitHubApiMount(fetchFn, fs, spec.mountPath, spec.source);
        if (ghMount) {
          results.push(spec);
          continue;
        }
      }

      const gitMount = await tryGitClone(fetchFn, fs, spec.mountPath, spec.source);
      if (gitMount) {
        results.push(spec);
        continue;
      }

      const resp = await fetchFn(spec.source);
      if (!resp || !resp.ok) {
        throw new Error(`Failed to fetch ${spec.source}: HTTP ${resp ? resp.status : 'error'}`);
      }
      const bytes = new Uint8Array(await resp.arrayBuffer());
      await unpackArchiveToMount(fs, spec.mountPath, bytes, {
        name: spec.source,
        zstdDecompress: opts.zstdDecompress,
        xzDecompress: opts.xzDecompress,
        ZipMount: opts.ZipMount
      });
      results.push(spec);
    }

    return results;
  }

  const api = Object.freeze({
    parseUrlParams,
    parseMountSpec,
    normalizePosixMountPath,
    defaultMountPath,
    classifySource,
    stripCompressionExtensions,
    MemoryTreeMount,
    GitHubLazyMount,
    parseGitHubRepoUrl,
    detectArchiveFormat,
    parseTarIntoMount,
    unpackArchiveToMount,
    parseGitAdvertisement,
    buildUploadPackRequest,
    demuxSideband,
    unpackGitPackIntoMount,
    bootstrapMounts
  });

  global.MohabbatMount = api;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  }
})(globalThis);
