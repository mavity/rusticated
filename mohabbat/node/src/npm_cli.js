'use strict';

(async function mohabbatNpmMain() {
  const fs = require('node:fs/promises');
  const path = require('node:path');
  const crypto = require('node:crypto');
  const zlib = require('node:zlib');
  const os = require('node:os');
  const cp = require('node:child_process');

  const NPM_VERSION = '10.9.0-mohabbat';
  const DEFAULT_REGISTRY = 'https://registry.npmjs.org';
  const INIT_CWD = process.cwd();

  const rawArgv = Array.isArray(globalThis.__mohabbatNpmArgv)
    ? globalThis.__mohabbatNpmArgv.slice()
    : process.argv.slice(2);
  const mode = globalThis.__mohabbatNpmMode === 'npx' ? 'npx' : 'npm';

  // ── Helpers ──────────────────────────────────────────────────────────────
  async function exists(p) {
    try { await fs.stat(p); return true; } catch (_) { return false; }
  }

  async function readJsonSafe(p) {
    try {
      const txt = await fs.readFile(p, 'utf8');
      return JSON.parse(txt);
    } catch (_) {
      return null;
    }
  }

  async function writeJson(p, obj) {
    await fs.writeFile(p, JSON.stringify(obj, null, 2) + '\n', 'utf8');
  }

  function sortObjectKeys(obj) {
    if (!obj || typeof obj !== 'object') return obj;
    const out = {};
    for (const k of Object.keys(obj).sort()) out[k] = obj[k];
    return out;
  }

  function shellQuote(arg, isWin) {
    const s = String(arg);
    if (isWin) {
      if (!/[\s"&|<>^()]/.test(s)) return s;
      return '"' + s.replace(/"/g, '\\"') + '"';
    }
    if (!/[^a-zA-Z0-9_./:@%+=,-]/.test(s)) return s;
    return "'" + s.replace(/'/g, "'\\''") + "'";
  }

  async function findProjectRoot(startDir) {
    let dir = path.resolve(startDir);
    for (;;) {
      if (await exists(path.join(dir, 'package.json'))) return dir;
      const parent = path.dirname(dir);
      if (parent === dir) return path.resolve(startDir);
      dir = parent;
    }
  }

  // ── .npmrc & Registry Config ─────────────────────────────────────────────
  async function loadNpmrc(projectDir) {
    const cfg = { registry: DEFAULT_REGISTRY, tokens: Object.create(null) };
    const envReg = process.env.npm_config_registry || process.env.NPM_CONFIG_REGISTRY;
    const files = [];
    const home = os.homedir();
    if (home) files.push(path.join(home, '.npmrc'));
    if (projectDir) files.push(path.join(projectDir, '.npmrc'));
    for (const f of files) {
      let text = '';
      try { text = await fs.readFile(f, 'utf8'); } catch (_) { continue; }
      for (const rawLine of text.split(/\r?\n/)) {
        const line = rawLine.trim();
        if (!line || line.startsWith('#') || line.startsWith(';')) continue;
        const eq = line.indexOf('=');
        if (eq < 0) continue;
        const key = line.slice(0, eq).trim();
        const val = line.slice(eq + 1).trim().replace(/^["']|["']$/g, '');
        if (key === 'registry' && val) {
          cfg.registry = val.replace(/\/+$/, '');
        } else if (key.endsWith(':_authToken') && val) {
          const hostPrefix = key.slice(0, key.length - ':_authToken'.length).replace(/^\/\//, '').replace(/\/+$/, '');
          cfg.tokens[hostPrefix] = val;
        }
      }
    }
    if (envReg) cfg.registry = envReg.replace(/\/+$/, '');
    return cfg;
  }

  function getAuthTokenForUrl(urlStr, cfg) {
    try {
      const u = new URL(urlStr);
      const hostPort = u.host;
      if (cfg.tokens[hostPort]) return cfg.tokens[hostPort];
      if (cfg.tokens[u.hostname]) return cfg.tokens[u.hostname];
      for (const [k, v] of Object.entries(cfg.tokens)) {
        if ((hostPort + u.pathname).startsWith(k)) return v;
      }
    } catch (_) {}
    return '';
  }

  // ── SemVer 2.0 Parser & Range Matcher ────────────────────────────────────
  const SEMVER_RE = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$/;

  function parseSemver(str) {
    if (typeof str !== 'string') return null;
    const m = SEMVER_RE.exec(str.trim());
    if (!m) return null;
    return {
      major: Number(m[1]),
      minor: Number(m[2]),
      patch: Number(m[3]),
      pre: m[4] ? m[4].split('.').map((p) => (/^\d+$/.test(p) ? Number(p) : p)) : [],
      raw: `${m[1]}.${m[2]}.${m[3]}${m[4] ? '-' + m[4] : ''}`,
    };
  }

  function compareSemver(a, b) {
    if (a.major !== b.major) return a.major - b.major;
    if (a.minor !== b.minor) return a.minor - b.minor;
    if (a.patch !== b.patch) return a.patch - b.patch;
    const ap = a.pre.length, bp = b.pre.length;
    if (ap === 0 && bp === 0) return 0;
    if (ap === 0) return 1;
    if (bp === 0) return -1;
    const len = Math.max(ap, bp);
    for (let i = 0; i < len; i++) {
      if (i >= ap) return -1;
      if (i >= bp) return 1;
      const ai = a.pre[i], bi = b.pre[i];
      if (ai === bi) continue;
      const aNum = typeof ai === 'number', bNum = typeof bi === 'number';
      if (aNum && bNum) return ai - bi;
      if (aNum) return -1;
      if (bNum) return 1;
      return ai < bi ? -1 : 1;
    }
    return 0;
  }

  function parsePartial(str) {
    const s = str.trim().replace(/^v/, '');
    if (!s || s === '*' || s === 'x' || s === 'X') return { major: null, minor: null, patch: null, pre: [] };
    const [main, preStr] = s.split('-', 2);
    const parts = main.split('.');
    const numOrNull = (x) => (x === undefined || x === '*' || x === 'x' || x === 'X' || x === '') ? null : (/^\d+$/.test(x) ? Number(x) : NaN);
    const major = numOrNull(parts[0]);
    const minor = numOrNull(parts[1]);
    const patch = numOrNull(parts[2]);
    if (Number.isNaN(major) || Number.isNaN(minor) || Number.isNaN(patch)) return null;
    const pre = preStr ? preStr.split('+')[0].split('.').map((p) => (/^\d+$/.test(p) ? Number(p) : p)) : [];
    return { major, minor, patch, pre };
  }

  function expandComparatorToken(token) {
    const m = /^(\^|~|>=|<=|>|<|=)?\s*(.+)$/.exec(token.trim());
    if (!m) return null;
    const op = m[1] || '=';
    const p = parsePartial(m[2]);
    if (!p) return null;
    const mk = (major, minor, patch, pre = []) => ({ major, minor, patch, pre });

    if (p.major === null) {
      return [{ op: '>=', ver: mk(0, 0, 0) }];
    }
    if (op === '^') {
      const lo = mk(p.major, p.minor ?? 0, p.patch ?? 0, p.pre);
      let hi;
      if (p.major > 0) hi = mk(p.major + 1, 0, 0, [0]);
      else if (p.minor !== null && p.minor > 0) hi = mk(0, p.minor + 1, 0, [0]);
      else if (p.minor === null) hi = mk(1, 0, 0, [0]);
      else if (p.patch !== null) hi = mk(0, 0, p.patch + 1, [0]);
      else hi = mk(0, 1, 0, [0]);
      return [{ op: '>=', ver: lo }, { op: '<', ver: hi }];
    }
    if (op === '~') {
      const lo = mk(p.major, p.minor ?? 0, p.patch ?? 0, p.pre);
      const hi = p.minor === null ? mk(p.major + 1, 0, 0, [0]) : mk(p.major, p.minor + 1, 0, [0]);
      return [{ op: '>=', ver: lo }, { op: '<', ver: hi }];
    }
    if (op === '=' && (p.minor === null || p.patch === null)) {
      if (p.minor === null) {
        return [{ op: '>=', ver: mk(p.major, 0, 0) }, { op: '<', ver: mk(p.major + 1, 0, 0, [0]) }];
      }
      return [{ op: '>=', ver: mk(p.major, p.minor, 0) }, { op: '<', ver: mk(p.major, p.minor + 1, 0, [0]) }];
    }
    if (op === '>' && (p.minor === null || p.patch === null)) {
      if (p.minor === null) return [{ op: '>=', ver: mk(p.major + 1, 0, 0) }];
      return [{ op: '>=', ver: mk(p.major, p.minor + 1, 0) }];
    }
    if (op === '<=' && (p.minor === null || p.patch === null)) {
      if (p.minor === null) return [{ op: '<', ver: mk(p.major + 1, 0, 0, [0]) }];
      return [{ op: '<', ver: mk(p.major, p.minor + 1, 0, [0]) }];
    }
    return [{ op, ver: mk(p.major, p.minor ?? 0, p.patch ?? 0, p.pre) }];
  }

  function parseRangeClause(clause) {
    const trimmed = clause.trim();
    if (!trimmed || trimmed === '*' || trimmed === 'x' || trimmed === 'X') {
      return [{ op: '>=', ver: { major: 0, minor: 0, patch: 0, pre: [] } }];
    }
    // Hyphen range: A - B
    const hyphen = /^(.+?)\s+-\s+(.+)$/.exec(trimmed);
    if (hyphen) {
      const lo = expandComparatorToken('>=' + hyphen[1]);
      const hi = expandComparatorToken('<=' + hyphen[2]);
      if (!lo || !hi) return null;
      return lo.concat(hi);
    }
    // Normalize spaces after operators (`>= 1.0.0` -> `>=1.0.0`)
    const norm = trimmed.replace(/(>=|<=|>|<|=|\^|~)\s+/g, '$1');
    const tokens = norm.split(/\s+/).filter(Boolean);
    const comps = [];
    for (const tok of tokens) {
      const expanded = expandComparatorToken(tok);
      if (!expanded) return null;
      for (const c of expanded) comps.push(c);
    }
    return comps;
  }

  function testComparator(ver, comp) {
    const cmp = compareSemver(ver, comp.ver);
    switch (comp.op) {
      case '=': return cmp === 0;
      case '>': return cmp > 0;
      case '>=': return cmp >= 0;
      case '<': return cmp < 0;
      case '<=': return cmp <= 0;
      default: return false;
    }
  }

  function satisfiesRange(ver, rangeStr) {
    if (!ver) return false;
    const raw = String(rangeStr || '*').trim();
    if (!raw || raw === '*' || raw === 'latest') return ver.pre.length === 0;
    const clauses = raw.split('||');
    for (const clause of clauses) {
      const comps = parseRangeClause(clause);
      if (!comps || comps.length === 0) continue;
      let ok = true;
      for (const c of comps) {
        if (!testComparator(ver, c)) { ok = false; break; }
      }
      if (!ok) continue;
      if (ver.pre.length > 0) {
        let preAllowed = false;
        for (const c of comps) {
          if (c.ver.pre.length > 0 && c.ver.major === ver.major && c.ver.minor === ver.minor && c.ver.patch === ver.patch) {
            preAllowed = true;
            break;
          }
        }
        if (!preAllowed) continue;
      }
      return true;
    }
    return false;
  }

  function maxSatisfying(versionStrings, rangeStr) {
    let best = null;
    for (const vs of versionStrings) {
      const sv = parseSemver(vs);
      if (!sv) continue;
      if (satisfiesRange(sv, rangeStr)) {
        if (!best || compareSemver(sv, best) > 0) best = sv;
      }
    }
    return best ? best.raw : null;
  }

  // ── Pure-JS POSIX ustar / PAX / GNU LongName Extractor ───────────────────
  function parseTarOctal(buf, off, len) {
    if ((buf[off] & 0x80) !== 0) {
      // GNU base-256 binary size
      let val = 0;
      for (let i = off + 1; i < off + len; i++) val = val * 256 + buf[i];
      return val;
    }
    let s = '';
    for (let i = off; i < off + len; i++) {
      const c = buf[i];
      if (c === 0) break;
      s += String.fromCharCode(c);
    }
    s = s.trim();
    return s ? parseInt(s, 8) || 0 : 0;
  }

  function parseTarString(buf, off, len) {
    let end = off;
    while (end < off + len && buf[end] !== 0) end++;
    return Buffer.from(buf.subarray(off, end)).toString('utf8');
  }

  function parsePaxHeaders(buf) {
    const out = Object.create(null);
    const text = Buffer.from(buf).toString('utf8');
    let pos = 0;
    while (pos < text.length) {
      const sp = text.indexOf(' ', pos);
      if (sp < 0) break;
      const recLen = parseInt(text.slice(pos, sp), 10);
      if (!recLen || recLen <= 0) break;
      const rec = text.slice(sp + 1, pos + recLen);
      const eq = rec.indexOf('=');
      if (eq > 0) {
        const key = rec.slice(0, eq);
        const val = rec.slice(eq + 1).replace(/\n$/, '');
        out[key] = val;
      }
      pos += recLen;
    }
    return out;
  }

  async function extractTarball(tgzBytes, destDir) {
    const tar = zlib.gunzipSync(tgzBytes);
    const absDest = path.resolve(destDir);
    await fs.mkdir(absDest, { recursive: true });

    let pos = 0;
    let globalPax = Object.create(null);
    let nextPax = null;
    let gnuLongName = null;
    let gnuLongLink = null;
    const madeDirs = new Set([absDest]);

    async function ensureDir(d) {
      if (madeDirs.has(d)) return;
      await fs.mkdir(d, { recursive: true });
      madeDirs.add(d);
    }

    while (pos + 512 <= tar.length) {
      // Check for zero block (EOF)
      let allZero = true;
      for (let i = 0; i < 512; i++) {
        if (tar[pos + i] !== 0) { allZero = false; break; }
      }
      if (allZero) break;

      const nameField = parseTarString(tar, pos, 100);
      const mode = parseTarOctal(tar, pos + 100, 8);
      let size = parseTarOctal(tar, pos + 124, 12);
      const typeflag = String.fromCharCode(tar[pos + 156]);
      let linkname = parseTarString(tar, pos + 157, 100);
      const prefix = parseTarString(tar, pos + 345, 155);
      pos += 512;

      const dataEnd = pos + size;
      const dataSlice = tar.subarray(pos, Math.min(dataEnd, tar.length));
      pos += Math.ceil(size / 512) * 512;

      if (typeflag === 'x') {
        nextPax = parsePaxHeaders(dataSlice);
        continue;
      }
      if (typeflag === 'g') {
        globalPax = Object.assign(Object.create(null), globalPax, parsePaxHeaders(dataSlice));
        continue;
      }
      if (typeflag === 'L') {
        gnuLongName = Buffer.from(dataSlice).toString('utf8').replace(/\0+$/, '');
        continue;
      }
      if (typeflag === 'K') {
        gnuLongLink = Buffer.from(dataSlice).toString('utf8').replace(/\0+$/, '');
        continue;
      }

      const pax = nextPax ? Object.assign(Object.create(null), globalPax, nextPax) : globalPax;
      nextPax = null;

      let rawPath = gnuLongName || pax.path || (prefix ? `${prefix}/${nameField}` : nameField);
      gnuLongName = null;
      if (gnuLongLink) { linkname = gnuLongLink; gnuLongLink = null; }
      else if (pax.linkpath) { linkname = pax.linkpath; }
      if (pax.size !== undefined) size = Number(pax.size) || size;

      // Strip leading archive directory component (usually "package/")
      rawPath = rawPath.replace(/\\/g, '/').replace(/^\/+/, '');
      const firstSlash = rawPath.indexOf('/');
      const rel = firstSlash >= 0 ? rawPath.slice(firstSlash + 1) : '';
      if (!rel || rel === '.') continue;

      const target = path.resolve(absDest, rel);
      if (target !== absDest && !target.startsWith(absDest + path.sep) && !target.startsWith(absDest + '/')) {
        throw new Error(`Refusing to extract unsafe tar path: ${rawPath}`);
      }

      if (typeflag === '5') {
        await ensureDir(target);
      } else if (typeflag === '1') {
        // Hard link: strip leading archive dir component and link/copy target
        const cleanLink = linkname.replace(/\\/g, '/').replace(/^\/+/, '');
        const lSlash = cleanLink.indexOf('/');
        const lRel = lSlash >= 0 ? cleanLink.slice(lSlash + 1) : cleanLink;
        const srcTarget = path.resolve(absDest, lRel);
        if (srcTarget.startsWith(absDest + path.sep) || srcTarget.startsWith(absDest + '/')) {
          await ensureDir(path.dirname(target));
          try { await fs.unlink(target); } catch (_) {}
          try { await fs.link(srcTarget, target); } catch (_) {
            try { await fs.copyFile(srcTarget, target); } catch (_2) {}
          }
        }
      } else if (typeflag === '2') {
        await ensureDir(path.dirname(target));
        try { await fs.unlink(target); } catch (_) {}
        try { await fs.symlink(linkname, target); } catch (_) {}
      } else if (typeflag === '0' || typeflag === '\0' || typeflag === '') {
        await ensureDir(path.dirname(target));
        await fs.writeFile(target, dataSlice);
        if ((mode & 0o111) !== 0) {
          try { await fs.chmod(target, 0o755); } catch (_) {}
        }
      }
    }
  }

  // ── Registry Client & ETag Disk Cache ────────────────────────────────────
  const packumentCache = new Map();
  const packumentInFlight = new Map();

  function getPackumentCacheDir() {
    const home = os.homedir();
    if (!home) return '';
    return path.join(home, '.npm', '_cache');
  }

  function encodePkgName(name) {
    if (name.startsWith('@')) {
      return '@' + encodeURIComponent(name.slice(1));
    }
    return encodeURIComponent(name);
  }

  async function fetchPackument(pkgName, cfg, full = false) {
    const cacheKey = `${cfg.registry}|${full ? 'full' : 'abbr'}|${pkgName}`;
    if (packumentCache.has(cacheKey)) return packumentCache.get(cacheKey);
    if (packumentInFlight.has(cacheKey)) return packumentInFlight.get(cacheKey);

    const task = (async () => {
      const url = `${cfg.registry}/${encodePkgName(pkgName)}`;
      const headers = {
        accept: full ? 'application/json' : 'application/vnd.npm.install-v1+json, application/json;q=0.9',
        'user-agent': `npm/${NPM_VERSION} node/${process.version} mohabbat`,
      };
      const token = getAuthTokenForUrl(url, cfg);
      if (token) headers.authorization = `Bearer ${token}`;

      const cacheDir = getPackumentCacheDir();
      let cacheFile = '';
      let cachedEntry = null;
      if (cacheDir) {
        const keyHash = crypto.createHash('sha256').update(cacheKey).digest('hex').slice(0, 24);
        cacheFile = path.join(cacheDir, `${keyHash}.json`);
        cachedEntry = await readJsonSafe(cacheFile);
        if (cachedEntry && cachedEntry.etag && cachedEntry.data) {
          headers['if-none-match'] = cachedEntry.etag;
        }
      }

      const res = await fetch(url, { headers });
      if (res.status === 304 && cachedEntry && cachedEntry.data) {
        packumentCache.set(cacheKey, cachedEntry.data);
        return cachedEntry.data;
      }
      if (!res.ok) {
        throw new Error(`Registry returned HTTP ${res.status} for ${pkgName} (${url})`);
      }
      const data = await res.json();
      packumentCache.set(cacheKey, data);
      const etag = res.headers.get('etag');
      if (cacheDir && cacheFile && etag) {
        try {
          await fs.mkdir(cacheDir, { recursive: true });
          await fs.writeFile(cacheFile, JSON.stringify({ etag, data }), 'utf8');
        } catch (_) {}
      }
      return data;
    })();

    packumentInFlight.set(cacheKey, task);
    try {
      return await task;
    } finally {
      packumentInFlight.delete(cacheKey);
    }
  }

  async function downloadTarball(tarballUrl, dist, cfg) {
    const headers = { 'user-agent': `npm/${NPM_VERSION} node/${process.version} mohabbat` };
    const token = getAuthTokenForUrl(tarballUrl, cfg);
    if (token) headers.authorization = `Bearer ${token}`;
    const res = await fetch(tarballUrl, { headers });
    if (!res.ok) {
      throw new Error(`Failed to download tarball ${tarballUrl}: HTTP ${res.status}`);
    }
    const bytes = Buffer.from(await res.arrayBuffer());
    if (dist && dist.integrity) {
      const m = /^(sha512|sha384|sha256|sha1)-(.+)$/.exec(String(dist.integrity).trim());
      if (m) {
        const digest = crypto.createHash(m[1]).update(bytes).digest('base64');
        if (digest !== m[2]) {
          throw new Error(`Integrity check failed for ${tarballUrl} (expected ${dist.integrity}, got ${m[1]}-${digest})`);
        }
      }
    } else if (dist && dist.shasum) {
      const digest = crypto.createHash('sha1').update(bytes).digest('hex');
      if (digest !== dist.shasum) {
        throw new Error(`Shasum check failed for ${tarballUrl}`);
      }
    }
    return bytes;
  }

  // ── Package Spec Parsing & Dependency Graph Resolution ───────────────────
  function parsePkgSpec(spec) {
    const s = String(spec).trim();
    if (s.startsWith('@')) {
      const at = s.indexOf('@', 1);
      if (at > 0) return { name: s.slice(0, at), range: s.slice(at + 1) };
      return { name: s, range: 'latest' };
    }
    const at = s.indexOf('@');
    if (at > 0) return { name: s.slice(0, at), range: s.slice(at + 1) };
    return { name: s, range: 'latest' };
  }

  function resolveAliasRange(depName, rawRange) {
    const r = String(rawRange || '*').trim();
    if (r.startsWith('npm:')) {
      const inner = parsePkgSpec(r.slice(4));
      return { aliasName: depName, realName: inner.name, range: inner.range };
    }
    return { aliasName: depName, realName: depName, range: r };
  }

  async function resolveVersionMeta(realName, range, cfg, pinnedVersion) {
    const pack = await fetchPackument(realName, cfg, false);
    const versionsObj = pack.versions || {};
    const distTags = pack['dist-tags'] || {};
    let chosen = null;

    if (pinnedVersion && versionsObj[pinnedVersion] && satisfiesRange(parseSemver(pinnedVersion), range)) {
      chosen = pinnedVersion;
    } else if (distTags[range] && versionsObj[distTags[range]]) {
      chosen = distTags[range];
    } else {
      chosen = maxSatisfying(Object.keys(versionsObj), range);
      if (!chosen && (range === '*' || range === 'latest' || !range) && distTags.latest) {
        chosen = distTags.latest;
      }
    }
    if (!chosen || !versionsObj[chosen]) {
      throw new Error(`No matching version found for ${realName}@${range}`);
    }
    return versionsObj[chosen];
  }

  // ── Platform os/cpu Filtering & Parallel BFS Dependency Resolution ───────
  function matchesPlatformList(list, actual) {
    if (!Array.isArray(list) || list.length === 0) return true;
    const positives = [];
    const negatives = [];
    for (const item of list) {
      const s = String(item || '').trim();
      if (!s) continue;
      if (s.startsWith('!')) negatives.push(s.slice(1));
      else positives.push(s);
    }
    if (negatives.includes(actual)) return false;
    if (positives.length > 0 && !positives.includes(actual)) return false;
    return true;
  }

  function isPlatformCompatible(meta) {
    if (!meta) return true;
    if (!matchesPlatformList(meta.os, process.platform)) return false;
    if (!matchesPlatformList(meta.cpu, process.arch)) return false;
    return true;
  }

  // Fast pre-filter for well-known native platform-specific optional packages
  // so we don't even fetch their packuments on non-matching platforms.
  function isForeignOptionalByName(pkgName) {
    const n = String(pkgName || '').toLowerCase();
    const plat = process.platform;
    const arch = process.arch;
    if (n === 'fsevents' && plat !== 'darwin') return true;
    const osTokens = ['darwin', 'linux', 'win32', 'freebsd', 'openbsd', 'netbsd', 'sunos', 'android', 'aix', 'openharmony', 'wasm32'];
    const archTokens = ['x64', 'arm64', 'arm', 'ia32', 'ppc64', 's390x', 'riscv64', 'loong64', 'mips64el', 'wasi'];
    // Prune scoped/suffixed native platform binary packages like @esbuild/*, @rollup/rollup-*, @rolldown/binding-*, @swc/core-*, lightningcss-*
    if (
      n.startsWith('@esbuild/') ||
      n.startsWith('@rollup/rollup-') ||
      n.startsWith('@rolldown/binding-') ||
      n.startsWith('@swc/core-') ||
      n.startsWith('lightningcss-') ||
      n.startsWith('@parcel/watcher-') ||
      n.startsWith('@tailwindcss/oxide-')
    ) {
      const parts = n.split(/[/-]/);
      const mentionedOs = parts.filter((p) => osTokens.includes(p));
      if (mentionedOs.length > 0 && !mentionedOs.includes(plat)) return true;
      const mentionedArch = parts.filter((p) => archTokens.includes(p));
      if (mentionedArch.length > 0 && !mentionedArch.includes(arch)) return true;
    }
    return false;
  }

  // Placement tree: Map<relInstallPath, ResolvedNode>
  // relInstallPath is e.g. "node_modules/lodash" or "node_modules/a/node_modules/b"
  async function resolveDependencyTree(rootDeps, opts, cfg, lockfile, onProgress) {
    const placed = new Map();
    const lockPkgs = (lockfile && lockfile.packages) || {};

    function findVisible(parentRelDir, aliasName) {
      let cur = parentRelDir;
      for (;;) {
        const cand = cur ? `${cur}/node_modules/${aliasName}` : `node_modules/${aliasName}`;
        if (placed.has(cand)) return { relPath: cand, node: placed.get(cand) };
        if (!cur) return null;
        const idx = cur.lastIndexOf('/node_modules/');
        cur = idx >= 0 ? cur.slice(0, idx) : '';
      }
    }

    // Breadth-first wave resolution with parallel packument prefetching.
    let wave = rootDeps.map((item) => ({
      parentRelDir: '',
      parentNode: null,
      aliasName: item.name,
      rawRange: item.range,
      optional: !!item.optional,
      stack: new Set(),
    }));

    while (wave.length > 0) {
      // Prefetch all uncached packuments in this wave concurrently.
      const toPrefetch = new Set();
      for (const req of wave) {
        const { realName } = resolveAliasRange(req.aliasName, req.rawRange);
        if (req.optional && isForeignOptionalByName(realName)) continue;
        const cacheKey = `${cfg.registry}|abbr|${realName}`;
        if (!packumentCache.has(cacheKey)) toPrefetch.add(realName);
      }
      if (toPrefetch.size > 0) {
        const names = Array.from(toPrefetch);
        if (onProgress) onProgress(`resolving (${placed.size} resolved, fetching ${names.length} package${names.length === 1 ? '' : 's'})...`);
        await runPool(names, 8, async (pkgName) => {
          try {
            await fetchPackument(pkgName, cfg, false);
          } catch (_) {
            // Errors are handled per-request below (optional vs required).
          }
        });
      }

      const nextWave = [];
      for (const req of wave) {
        const { realName, range } = resolveAliasRange(req.aliasName, req.rawRange);
        if (req.optional && isForeignOptionalByName(realName)) continue;

        const visible = findVisible(req.parentRelDir, req.aliasName);
        if (visible && visible.node.realName === realName && satisfiesRange(parseSemver(visible.node.version), range)) {
          if (req.parentNode) req.parentNode.children.push(visible.relPath);
          continue;
        }

        const topPath = `node_modules/${req.aliasName}`;
        const targetPath = !placed.has(topPath)
          ? topPath
          : (req.parentRelDir ? `${req.parentRelDir}/node_modules/${req.aliasName}` : topPath);

        const lockEntry = lockPkgs[targetPath];
        const pinned = lockEntry && lockEntry.version && (!lockEntry.name || lockEntry.name === realName)
          ? lockEntry.version
          : null;

        let meta;
        try {
          meta = await resolveVersionMeta(realName, range, cfg, pinned);
        } catch (e) {
          if (req.optional) continue;
          throw e;
        }

        if (req.optional && !isPlatformCompatible(meta)) {
          continue;
        }

        const cycleKey = `${realName}@${meta.version}`;
        if (req.stack.has(cycleKey)) {
          if (req.parentNode) req.parentNode.children.push(targetPath);
          continue;
        }

        const node = {
          relPath: targetPath,
          aliasName: req.aliasName,
          realName,
          version: meta.version,
          dist: meta.dist || {},
          bin: meta.bin || null,
          scripts: meta.scripts || {},
          dependencies: meta.dependencies || {},
          optionalDependencies: meta.optionalDependencies || {},
          peerDependencies: meta.peerDependencies || {},
          peerDependenciesMeta: meta.peerDependenciesMeta || {},
          optional: !!req.optional,
          children: [],
        };
        placed.set(targetPath, node);
        if (req.parentNode) req.parentNode.children.push(targetPath);

        const nextStack = new Set(req.stack);
        nextStack.add(cycleKey);

        for (const [dName, dRange] of Object.entries(node.dependencies)) {
          nextWave.push({
            parentRelDir: targetPath,
            parentNode: node,
            aliasName: dName,
            rawRange: dRange,
            optional: false,
            stack: nextStack,
          });
        }
        for (const [dName, dRange] of Object.entries(node.optionalDependencies)) {
          if (isForeignOptionalByName(dName)) continue;
          nextWave.push({
            parentRelDir: targetPath,
            parentNode: node,
            aliasName: dName,
            rawRange: dRange,
            optional: true,
            stack: nextStack,
          });
        }
        for (const [pName, pRange] of Object.entries(node.peerDependencies)) {
          const peerOpt = !!(node.peerDependenciesMeta[pName] && node.peerDependenciesMeta[pName].optional);
          if (peerOpt) continue;
          const existing = findVisible(targetPath, pName);
          if (!existing) {
            nextWave.push({
              parentRelDir: req.parentRelDir,
              parentNode: node,
              aliasName: pName,
              rawRange: pRange,
              optional: false,
              stack: nextStack,
            });
          }
        }
      }
      wave = nextWave;
    }

    return placed;
  }

  // ── Concurrent Download, Extract & Bin Linking ───────────────────────────
  async function runPool(items, concurrency, worker) {
    let idx = 0;
    const workers = [];
    for (let w = 0; w < Math.min(concurrency, items.length); w++) {
      workers.push((async () => {
        while (idx < items.length) {
          const i = idx++;
          await worker(items[i], i);
        }
      })());
    }
    await Promise.all(workers);
  }

  async function linkPackageBins(projectDir, node) {
    const pkgDir = path.join(projectDir, node.relPath);
    const pkgJson = await readJsonSafe(path.join(pkgDir, 'package.json'));
    const binField = (pkgJson && pkgJson.bin) || node.bin;
    if (!binField) return;
    let binMap;
    if (typeof binField === 'string') {
      const bare = node.aliasName.includes('/') ? node.aliasName.split('/').pop() : node.aliasName;
      binMap = { [bare]: binField };
    } else if (typeof binField === 'object') {
      binMap = binField;
    } else {
      return;
    }
    const nmDir = path.dirname(node.aliasName.startsWith('@') ? path.dirname(pkgDir) : pkgDir);
    const binDir = path.join(nmDir, '.bin');
    await fs.mkdir(binDir, { recursive: true });
    for (const [binName, relTarget] of Object.entries(binMap)) {
      if (!binName || !relTarget) continue;
      const targetAbs = path.resolve(pkgDir, relTarget);
      const shimPath = path.join(binDir, binName);
      const relFromBin = path.relative(binDir, targetAbs).replace(/\\/g, '/');
      const shimSrc = [
        '#!/usr/bin/env node',
        "const path = require('node:path');",
        "const { pathToFileURL } = require('node:url');",
        `const target = path.resolve(__dirname, ${JSON.stringify(relFromBin)});`,
        'if (globalThis.__mohabbatIsEsmFile && globalThis.__mohabbatIsEsmFile(target)) {',
        '  import(pathToFileURL(target).href).catch((e) => { console.error(e); process.exit(1); });',
        '} else {',
        '  require(target);',
        '}',
        '',
      ].join('\n');
      await fs.writeFile(shimPath, shimSrc, 'utf8');
      try { await fs.chmod(shimPath, 0o755); } catch (_) {}
      try { await fs.chmod(targetAbs, 0o755); } catch (_) {}
    }
  }

  // ── Lifecycle & User Script Runner ───────────────────────────────────────
  let cachedShell = null;
  async function resolveShell() {
    if (cachedShell) return cachedShell;
    if (await exists('/bin/sh')) {
      cachedShell = { prog: '/bin/sh', flag: '-c', isWin: false };
      return cachedShell;
    }
    if (process.platform === 'win32') {
      cachedShell = { prog: process.env.COMSPEC || 'cmd.exe', flag: '/c', isWin: true };
      return cachedShell;
    }
    cachedShell = { prog: 'sh', flag: '-c', isWin: false };
    return cachedShell;
  }

  function buildScriptEnv(pkgDir, pkg, event, scriptStr, cfg) {
    const env = Object.assign({}, process.env);
    const sep = path.delimiter;
    const binDirs = [];
    let cur = path.resolve(pkgDir);
    for (;;) {
      binDirs.push(path.join(cur, 'node_modules', '.bin'));
      const parent = path.dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }
    binDirs.push('/.mohabbat/bin');
    const pathKey = Object.keys(env).find((k) => k.toLowerCase() === 'path') || 'PATH';
    env[pathKey] = env[pathKey] ? `${binDirs.join(sep)}${sep}${env[pathKey]}` : binDirs.join(sep);

    env.npm_lifecycle_event = event;
    env.npm_lifecycle_script = scriptStr;
    env.npm_package_name = (pkg && pkg.name) || '';
    env.npm_package_version = (pkg && pkg.version) || '';
    env.npm_package_json = path.join(pkgDir, 'package.json');
    env.npm_execpath = '/.mohabbat/bin/npm';
    env.npm_node_execpath = '/.mohabbat/bin/node';
    env.npm_config_registry = cfg.registry;
    env.INIT_CWD = INIT_CWD;
    return env;
  }

  async function runShellCommand(scriptStr, cwd, env) {
    const sh = await resolveShell();
    const args = sh.isWin ? ['/d', '/s', '/c', scriptStr] : [sh.flag, scriptStr];
    return new Promise((resolve, reject) => {
      const child = cp.spawn(sh.prog, args, { cwd, env });
      if (child.stdout) child.stdout.on('data', (c) => process.stdout.write(c));
      if (child.stderr) child.stderr.on('data', (c) => process.stderr.write(c));
      child.on('error', reject);
      child.on('close', (code) => resolve(code == null ? 1 : code));
    });
  }

  async function runPackageScript(pkgDir, pkg, event, extraArgs, cfg) {
    const scripts = (pkg && pkg.scripts) || {};
    let scriptStr = scripts[event];
    if (!scriptStr) return 0;
    const sh = await resolveShell();
    if (extraArgs && extraArgs.length > 0) {
      scriptStr += ' ' + extraArgs.map((a) => shellQuote(a, sh.isWin)).join(' ');
    }
    process.stdout.write(`\n> ${(pkg && pkg.name) || path.basename(pkgDir)}@${(pkg && pkg.version) || '0.0.0'} ${event}\n> ${scriptStr}\n\n`);
    const env = buildScriptEnv(pkgDir, pkg, event, scriptStr, cfg);
    return await runShellCommand(scriptStr, pkgDir, env);
  }

  async function runInstallLifecycleForDeps(projectDir, placed, cfg, ignoreScripts) {
    if (ignoreScripts) return;
    // Topological leaf-first order
    const visited = new Set();
    const order = [];
    function dfs(relPath) {
      if (visited.has(relPath)) return;
      visited.add(relPath);
      const node = placed.get(relPath);
      if (!node) return;
      for (const ch of node.children) dfs(ch);
      order.push(node);
    }
    for (const relPath of placed.keys()) dfs(relPath);

    for (const node of order) {
      const pkgDir = path.join(projectDir, node.relPath);
      const pkg = await readJsonSafe(path.join(pkgDir, 'package.json'));
      if (!pkg) continue;
      const scripts = pkg.scripts || {};
      const hasBindingGyp = await exists(path.join(pkgDir, 'binding.gyp'));
      if (hasBindingGyp && !scripts.install && !scripts.preinstall && !scripts.postinstall) {
        const msg = `npm warn ${node.realName}@${node.version}: native C/C++ addon (binding.gyp / node-gyp) cannot be compiled in WASM`;
        if (node.optional) {
          process.stderr.write(`${msg} (skipping optional dependency)\n`);
          await fs.rm(pkgDir, { recursive: true, force: true }).catch(() => {});
          continue;
        }
        process.stderr.write(`${msg}\n`);
      }
      for (const hook of ['preinstall', 'install', 'postinstall']) {
        if (!scripts[hook]) continue;
        const code = await runPackageScript(pkgDir, pkg, hook, [], cfg);
        if (code !== 0) {
          if (node.optional) {
            process.stderr.write(`npm warn optional dependency ${node.realName}@${node.version} failed ${hook} (exit ${code}), skipping\n`);
            await fs.rm(pkgDir, { recursive: true, force: true }).catch(() => {});
            break;
          }
          throw new Error(`Lifecycle script '${hook}' failed for ${node.realName}@${node.version} with exit code ${code}`);
        }
      }
    }
  }

  // ── Lockfile (lockfileVersion 3) ─────────────────────────────────────────
  function buildLockfile(rootPkg, placed) {
    const packages = {
      '': {
        name: rootPkg.name || undefined,
        version: rootPkg.version || undefined,
        dependencies: rootPkg.dependencies,
        devDependencies: rootPkg.devDependencies,
        optionalDependencies: rootPkg.optionalDependencies,
      },
    };
    for (const relPath of Array.from(placed.keys()).sort()) {
      const n = placed.get(relPath);
      const entry = {
        version: n.version,
        resolved: n.dist && n.dist.tarball ? n.dist.tarball : undefined,
        integrity: n.dist && n.dist.integrity ? n.dist.integrity : undefined,
      };
      if (n.realName !== n.aliasName) entry.name = n.realName;
      if (n.optional) entry.optional = true;
      if (n.dependencies && Object.keys(n.dependencies).length > 0) entry.dependencies = n.dependencies;
      if (n.bin) entry.bin = n.bin;
      packages[relPath] = entry;
    }
    return {
      name: rootPkg.name || undefined,
      version: rootPkg.version || undefined,
      lockfileVersion: 3,
      requires: true,
      packages,
    };
  }

  // ── Command Implementations ──────────────────────────────────────────────
  async function cmdInit(args) {
    const pkgPath = path.join(INIT_CWD, 'package.json');
    if (await exists(pkgPath)) {
      const existing = await readJsonSafe(pkgPath);
      process.stdout.write(`Using existing ${pkgPath}:\n\n${JSON.stringify(existing, null, 2)}\n`);
      return 0;
    }
    const name = path.basename(INIT_CWD).toLowerCase().replace(/[^a-z0-9._-]+/g, '-') || 'app';
    const pkg = {
      name,
      version: '1.0.0',
      description: '',
      main: 'index.js',
      scripts: {
        test: 'echo "Error: no test specified" && exit 1',
      },
      keywords: [],
      author: '',
      license: 'ISC',
    };
    await writeJson(pkgPath, pkg);
    process.stdout.write(`Wrote to ${pkgPath}:\n\n${JSON.stringify(pkg, null, 2)}\n`);
    return 0;
  }

  async function cmdInstall(args, flags, cfg) {
    const projectDir = await findProjectRoot(INIT_CWD);
    const pkgPath = path.join(projectDir, 'package.json');
    let rootPkg = await readJsonSafe(pkgPath);
    if (!rootPkg) {
      rootPkg = {
        name: path.basename(projectDir).toLowerCase().replace(/[^a-z0-9._-]+/g, '-') || 'app',
        version: '1.0.0',
      };
    }
    const lockPath = path.join(projectDir, 'package-lock.json');
    const lockfile = await readJsonSafe(lockPath);
    const isBareInstall = args.length === 0;

    if (isBareInstall && !flags.ignoreScripts && rootPkg.scripts && rootPkg.scripts.preinstall) {
      const code = await runPackageScript(projectDir, rootPkg, 'preinstall', [], cfg);
      if (code !== 0) return code;
    }

    // Add newly requested specs into rootPkg (unless --no-save)
    const explicitAdded = [];
    for (const spec of args) {
      const parsed = parsePkgSpec(spec);
      const meta = await resolveVersionMeta(parsed.name, parsed.range, cfg, null);
      const saveRange = flags.saveExact ? meta.version : (parsed.range === 'latest' ? `^${meta.version}` : parsed.range);
      explicitAdded.push({ name: parsed.name, version: meta.version, range: saveRange });
      if (!flags.noSave) {
        const bucket = flags.saveDev
          ? 'devDependencies'
          : (flags.saveOptional ? 'optionalDependencies' : 'dependencies');
        rootPkg[bucket] = rootPkg[bucket] || {};
        rootPkg[bucket][parsed.name] = saveRange;
        rootPkg[bucket] = sortObjectKeys(rootPkg[bucket]);
      }
    }

    const rootDeps = [];
    for (const [n, r] of Object.entries(rootPkg.dependencies || {})) {
      rootDeps.push({ name: n, range: r, optional: false });
    }
    if (!flags.omitDev) {
      for (const [n, r] of Object.entries(rootPkg.devDependencies || {})) {
        rootDeps.push({ name: n, range: r, optional: false });
      }
    }
    for (const [n, r] of Object.entries(rootPkg.optionalDependencies || {})) {
      rootDeps.push({ name: n, range: r, optional: true });
    }
    if (flags.noSave) {
      for (const a of explicitAdded) {
        if (!rootDeps.some((d) => d.name === a.name)) {
          rootDeps.push({ name: a.name, range: a.range, optional: false });
        }
      }
    }

    const logProgress = (msg) => {
      if (process.stderr && process.stderr.isTTY) {
        process.stderr.write(`\r\x1b[Knpm ${msg}`);
      }
    };
    const clearProgress = () => {
      if (process.stderr && process.stderr.isTTY) {
        process.stderr.write('\r\x1b[K');
      }
    };

    const placed = await resolveDependencyTree(rootDeps, flags, cfg, isBareInstall ? lockfile : null, logProgress);
    // Sort shallow-to-deep so parent packages are always removed/extracted before
    // nested `.../node_modules/...` children (prevents parent `fs.rm` from racing
    // against a nested child's `fs.mkdir`).
    const nodes = Array.from(placed.values()).sort((a, b) => a.relPath.length - b.relPath.length);
    const toInstall = [];
    for (const node of nodes) {
      const destDir = path.join(projectDir, node.relPath);
      const existingPkg = await readJsonSafe(path.join(destDir, 'package.json'));
      if (existingPkg && existingPkg.version === node.version && existingPkg.name === node.realName) {
        await linkPackageBins(projectDir, node);
        continue;
      }
      if (!node.dist || !node.dist.tarball) {
        throw new Error(`Package ${node.realName}@${node.version} has no dist.tarball URL`);
      }
      toInstall.push(node);
    }

    // Download tarballs concurrently, then extract sequentially parent-first.
    const downloaded = new Map();
    let dlDone = 0;
    if (toInstall.length > 0) {
      logProgress(`downloading 0/${toInstall.length} packages...`);
    }
    await runPool(toInstall, 8, async (node) => {
      try {
        const tgz = await downloadTarball(node.dist.tarball, node.dist, cfg);
        downloaded.set(node.relPath, tgz);
        dlDone++;
        logProgress(`downloading ${dlDone}/${toInstall.length} packages...`);
      } catch (e) {
        if (node.optional) {
          clearProgress();
          process.stderr.write(`npm warn optional dependency ${node.realName}@${node.version} skipped: ${e.message}\n`);
          return;
        }
        throw e;
      }
    });

    let installedCount = 0;
    for (const node of toInstall) {
      const tgz = downloaded.get(node.relPath);
      if (!tgz) continue;
      logProgress(`extracting ${installedCount + 1}/${downloaded.size} (${node.realName})...`);
      const destDir = path.join(projectDir, node.relPath);
      try {
        await fs.rm(destDir, { recursive: true, force: true }).catch(() => {});
        await extractTarball(tgz, destDir);
        await linkPackageBins(projectDir, node);
        installedCount++;
      } catch (e) {
        if (node.optional) {
          clearProgress();
          process.stderr.write(`npm warn optional dependency ${node.realName}@${node.version} skipped: ${e.message}\n`);
          continue;
        }
        throw e;
      }
    }
    clearProgress();

    if (!flags.noSave && (explicitAdded.length > 0 || await exists(pkgPath))) {
      await writeJson(pkgPath, rootPkg);
    }
    if (nodes.length > 0 || await exists(lockPath)) {
      await writeJson(lockPath, buildLockfile(rootPkg, placed));
    }

    await runInstallLifecycleForDeps(projectDir, placed, cfg, flags.ignoreScripts);

    if (isBareInstall && !flags.ignoreScripts && rootPkg.scripts) {
      for (const hook of ['install', 'postinstall', 'prepare']) {
        if (!rootPkg.scripts[hook]) continue;
        const code = await runPackageScript(projectDir, rootPkg, hook, [], cfg);
        if (code !== 0) return code;
      }
    }

    process.stdout.write(`added ${installedCount} package${installedCount === 1 ? '' : 's'} (${nodes.length} total in node_modules)\n`);
    return 0;
  }

  async function cmdUninstall(args, flags, cfg) {
    if (args.length === 0) {
      process.stderr.write('npm uninstall: specify at least one package name\n');
      return 1;
    }
    const projectDir = await findProjectRoot(INIT_CWD);
    const pkgPath = path.join(projectDir, 'package.json');
    const rootPkg = await readJsonSafe(pkgPath);
    let removed = 0;

    for (const raw of args) {
      const name = parsePkgSpec(raw).name;
      const pkgDir = path.join(projectDir, 'node_modules', name);
      const depPkg = await readJsonSafe(path.join(pkgDir, 'package.json'));
      if (depPkg && !flags.ignoreScripts && depPkg.scripts) {
        for (const hook of ['preuninstall', 'uninstall', 'postuninstall']) {
          if (!depPkg.scripts[hook]) continue;
          const code = await runPackageScript(pkgDir, depPkg, hook, [], cfg);
          if (code !== 0) return code;
        }
      }
      if (depPkg && depPkg.bin) {
        const binNames = typeof depPkg.bin === 'string'
          ? [name.includes('/') ? name.split('/').pop() : name]
          : Object.keys(depPkg.bin);
        for (const bn of binNames) {
          await fs.rm(path.join(projectDir, 'node_modules', '.bin', bn), { force: true }).catch(() => {});
        }
      }
      if (await exists(pkgDir)) {
        await fs.rm(pkgDir, { recursive: true, force: true });
        removed++;
      }
      if (rootPkg && !flags.noSave) {
        for (const bucket of ['dependencies', 'devDependencies', 'optionalDependencies']) {
          if (rootPkg[bucket] && Object.prototype.hasOwnProperty.call(rootPkg[bucket], name)) {
            delete rootPkg[bucket][name];
          }
        }
      }
    }

    if (rootPkg && !flags.noSave && await exists(pkgPath)) {
      await writeJson(pkgPath, rootPkg);
    }
    const lockPath = path.join(projectDir, 'package-lock.json');
    const lockfile = await readJsonSafe(lockPath);
    if (lockfile && lockfile.packages) {
      for (const raw of args) {
        const name = parsePkgSpec(raw).name;
        delete lockfile.packages[`node_modules/${name}`];
      }
      if (rootPkg && lockfile.packages['']) {
        lockfile.packages[''].dependencies = rootPkg.dependencies;
        lockfile.packages[''].devDependencies = rootPkg.devDependencies;
        lockfile.packages[''].optionalDependencies = rootPkg.optionalDependencies;
      }
      await writeJson(lockPath, lockfile);
    }

    process.stdout.write(`removed ${removed} package${removed === 1 ? '' : 's'}\n`);
    return 0;
  }

  async function cmdRun(scriptName, extraArgs, cfg, opts = {}) {
    const projectDir = await findProjectRoot(INIT_CWD);
    const rootPkg = await readJsonSafe(path.join(projectDir, 'package.json'));
    if (!rootPkg) {
      process.stderr.write(`npm error: could not read package.json in ${projectDir}\n`);
      return 1;
    }
    const scripts = rootPkg.scripts || {};
    if (!scriptName) {
      const keys = Object.keys(scripts);
      if (keys.length === 0) {
        process.stdout.write('No scripts defined in package.json\n');
      } else {
        process.stdout.write(`Scripts available in ${rootPkg.name || projectDir}:\n`);
        for (const k of keys) {
          process.stdout.write(`  ${k}\n    ${scripts[k]}\n`);
        }
      }
      return 0;
    }

    if (opts.restart) {
      const seq = ['prerestart', 'prestop', 'stop', 'poststop', 'restart', 'prestart', 'start', 'poststart', 'postrestart'];
      for (const ev of seq) {
        if (!scripts[ev]) continue;
        const code = await runPackageScript(projectDir, rootPkg, ev, ev === 'restart' ? extraArgs : [], cfg);
        if (code !== 0) return code;
      }
      return 0;
    }

    if (!scripts[scriptName]) {
      if (scriptName === 'start' && await exists(path.join(projectDir, 'server.js'))) {
        const env = buildScriptEnv(projectDir, rootPkg, 'start', 'node server.js', cfg);
        return await runShellCommand('node server.js', projectDir, env);
      }
      process.stderr.write(`npm error Missing script: "${scriptName}"\n`);
      return 1;
    }

    const pre = `pre${scriptName}`;
    const post = `post${scriptName}`;
    if (scripts[pre]) {
      const code = await runPackageScript(projectDir, rootPkg, pre, [], cfg);
      if (code !== 0) return code;
    }
    const mainCode = await runPackageScript(projectDir, rootPkg, scriptName, extraArgs, cfg);
    if (mainCode !== 0) return mainCode;
    if (scripts[post]) {
      const code = await runPackageScript(projectDir, rootPkg, post, [], cfg);
      if (code !== 0) return code;
    }
    return 0;
  }

  async function cmdLs(flags) {
    const projectDir = await findProjectRoot(INIT_CWD);
    const rootPkg = await readJsonSafe(path.join(projectDir, 'package.json'));
    const maxDepth = flags.depth !== undefined ? flags.depth : 1;
    process.stdout.write(`${(rootPkg && rootPkg.name) || path.basename(projectDir)}@${(rootPkg && rootPkg.version) || '0.0.0'} ${projectDir}\n`);

    async function printTree(dir, depth, prefix) {
      if (depth > maxDepth) return;
      const nmDir = path.join(dir, 'node_modules');
      let entries;
      try { entries = await fs.readdir(nmDir, { withFileTypes: true }); } catch (_) { return; }
      const pkgs = [];
      for (const e of entries) {
        if (e.name.startsWith('.')) continue;
        if (e.name.startsWith('@') && e.isDirectory()) {
          try {
            const scoped = await fs.readdir(path.join(nmDir, e.name), { withFileTypes: true });
            for (const s of scoped) {
              if (s.isDirectory()) pkgs.push({ name: `${e.name}/${s.name}`, dir: path.join(nmDir, e.name, s.name) });
            }
          } catch (_) {}
        } else if (e.isDirectory()) {
          pkgs.push({ name: e.name, dir: path.join(nmDir, e.name) });
        }
      }
      pkgs.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
      for (let i = 0; i < pkgs.length; i++) {
        const last = i === pkgs.length - 1;
        const p = pkgs[i];
        const pj = await readJsonSafe(path.join(p.dir, 'package.json'));
        const ver = pj && pj.version ? pj.version : 'unknown';
        process.stdout.write(`${prefix}${last ? '└── ' : '├── '}${p.name}@${ver}\n`);
        await printTree(p.dir, depth + 1, prefix + (last ? '    ' : '│   '));
      }
    }
    await printTree(projectDir, 1, '');
    return 0;
  }

  async function cmdView(args, cfg) {
    if (args.length === 0) {
      process.stderr.write('npm view: specify a package name\n');
      return 1;
    }
    const parsed = parsePkgSpec(args[0]);
    const field = args[1] || '';
    const pack = await fetchPackument(parsed.name, cfg, true);
    const distTags = pack['dist-tags'] || {};
    const ver = parsed.range === 'latest'
      ? distTags.latest
      : (distTags[parsed.range] || maxSatisfying(Object.keys(pack.versions || {}), parsed.range));
    const meta = (ver && pack.versions && pack.versions[ver]) || pack;
    if (field) {
      const val = field.split('.').reduce((acc, k) => (acc != null ? acc[k] : undefined), meta);
      if (val === undefined) return 0;
      process.stdout.write((typeof val === 'string' ? val : JSON.stringify(val, null, 2)) + '\n');
      return 0;
    }
    process.stdout.write(`${meta.name || parsed.name}@${meta.version || ver || 'unknown'}\n`);
    if (meta.description) process.stdout.write(`${meta.description}\n`);
    if (meta.homepage) process.stdout.write(`homepage: ${meta.homepage}\n`);
    if (meta.license) process.stdout.write(`license: ${typeof meta.license === 'string' ? meta.license : JSON.stringify(meta.license)}\n`);
    if (meta.dist && meta.dist.tarball) process.stdout.write(`tarball: ${meta.dist.tarball}\n`);
    return 0;
  }

  async function cmdExec(args, flags, cfg) {
    if (args.length === 0) {
      process.stderr.write('npx: specify a command or package to execute\n');
      return 1;
    }
    const cmdSpec = args[0];
    const cmdArgs = args.slice(1);
    const parsed = parsePkgSpec(cmdSpec);
    const bareName = parsed.name.includes('/') ? parsed.name.split('/').pop() : parsed.name;

    // 1. Check local ancestor node_modules/.bin
    let cur = path.resolve(INIT_CWD);
    for (;;) {
      const localBin = path.join(cur, 'node_modules', '.bin', bareName);
      if (await exists(localBin)) {
        const env = buildScriptEnv(cur, null, 'npx', cmdSpec, cfg);
        const sh = await resolveShell();
        const cmdLine = [shellQuote(localBin, sh.isWin)].concat(cmdArgs.map((a) => shellQuote(a, sh.isWin))).join(' ');
        return await runShellCommand(cmdLine, INIT_CWD, env);
      }
      const parent = path.dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }

    // 2. Download into temporary cache under $HOME/.npm/_npx/<hash>
    const hash = crypto.createHash('sha256').update(`${cfg.registry}|${cmdSpec}`).digest('hex').slice(0, 16);
    const cacheDir = path.join(os.homedir() || os.tmpdir(), '.npm', '_npx', hash);
    const binPath = path.join(cacheDir, 'node_modules', '.bin', bareName);
    if (!(await exists(binPath))) {
      await fs.mkdir(cacheDir, { recursive: true });
      const placed = await resolveDependencyTree([{ name: parsed.name, range: parsed.range, optional: false }], flags, cfg, null);
      await runPool(Array.from(placed.values()), 4, async (node) => {
        const destDir = path.join(cacheDir, node.relPath);
        const tgz = await downloadTarball(node.dist.tarball, node.dist, cfg);
        await fs.rm(destDir, { recursive: true, force: true }).catch(() => {});
        await extractTarball(tgz, destDir);
        await linkPackageBins(cacheDir, node);
      });
      await runInstallLifecycleForDeps(cacheDir, placed, cfg, flags.ignoreScripts);
    }

    if (!(await exists(binPath))) {
      process.stderr.write(`npx: binary '${bareName}' not found in package '${parsed.name}'\n`);
      return 1;
    }
    const env = buildScriptEnv(cacheDir, null, 'npx', cmdSpec, cfg);
    const sh = await resolveShell();
    const cmdLine = [shellQuote(binPath, sh.isWin)].concat(cmdArgs.map((a) => shellQuote(a, sh.isWin))).join(' ');
    return await runShellCommand(cmdLine, INIT_CWD, env);
  }

  function printHelp() {
    process.stdout.write([
      `npm ${NPM_VERSION} (Mohabbat embedded)`,
      '',
      'Usage: npm <command> [args...]',
      '',
      'Commands:',
      '  init [-y]                   Create a package.json file',
      '  install, i [pkg[@range]...] Install dependencies (-D, -P, -O, -E, --no-save, --ignore-scripts)',
      '  uninstall, rm <pkg...>      Remove dependencies and run uninstall scripts',
      '  run [script] [-- args...]   Run a package.json script with pre/post hooks',
      '  start | test | stop | restart  Run standard lifecycle scripts',
      '  ls [--depth=N]              List installed packages',
      '  view <pkg> [field]          Inspect package metadata from registry',
      '  exec <cmd> [args...]        Execute a package binary (also available as npx)',
      '',
      'Options:',
      '  -v, --version               Print npm version',
      '  -h, --help                  Print this help',
      '  --registry=<url>            Override registry URL',
      '  --ignore-scripts            Skip install/uninstall lifecycle scripts',
      '',
    ].join('\n'));
  }

  // ── Argument Parsing & Dispatch ──────────────────────────────────────────
  const flags = {
    saveDev: false,
    saveProd: false,
    saveOptional: false,
    saveExact: false,
    noSave: false,
    omitDev: false,
    ignoreScripts: false,
    yes: false,
    registry: '',
    depth: undefined,
  };

  let positional = [];
  let passthrough = [];
  let afterDoubleDash = false;

  if (mode === 'npx') {
    let i = 0;
    while (i < rawArgv.length) {
      const a = rawArgv[i];
      if (a === '-y' || a === '--yes') { flags.yes = true; i++; continue; }
      if (a === '--ignore-scripts') { flags.ignoreScripts = true; i++; continue; }
      if (a.startsWith('--registry=')) { flags.registry = a.slice('--registry='.length); i++; continue; }
      if (a === '--registry' && rawArgv[i + 1]) { flags.registry = rawArgv[i + 1]; i += 2; continue; }
      if (a === '--') { i++; break; }
      break;
    }
    positional = ['exec'].concat(rawArgv.slice(i));
  } else {
    for (let i = 0; i < rawArgv.length; i++) {
      const a = rawArgv[i];
      if (afterDoubleDash) { passthrough.push(a); continue; }
      if (a === '--') { afterDoubleDash = true; continue; }
      if (a === '-v' || a === '--version') {
        process.stdout.write(`${NPM_VERSION}\n`);
        process.exitCode = 0;
        return;
      }
      if (a === '-h' || a === '--help') {
        printHelp();
        process.exitCode = 0;
        return;
      }
      if (a === '-D' || a === '--save-dev') { flags.saveDev = true; continue; }
      if (a === '-P' || a === '--save-prod') { flags.saveProd = true; continue; }
      if (a === '-O' || a === '--save-optional') { flags.saveOptional = true; continue; }
      if (a === '-E' || a === '--save-exact') { flags.saveExact = true; continue; }
      if (a === '--no-save') { flags.noSave = true; continue; }
      if (a === '--omit=dev' || a === '--production' || a === '--only=prod') { flags.omitDev = true; continue; }
      if (a === '--ignore-scripts') { flags.ignoreScripts = true; continue; }
      if (a === '-y' || a === '--yes') { flags.yes = true; continue; }
      if (a.startsWith('--registry=')) { flags.registry = a.slice('--registry='.length); continue; }
      if (a === '--registry' && rawArgv[i + 1]) { flags.registry = rawArgv[++i]; continue; }
      if (a.startsWith('--depth=')) { flags.depth = Number(a.slice('--depth='.length)); continue; }
      if (a === '--depth' && rawArgv[i + 1]) { flags.depth = Number(rawArgv[++i]); continue; }
      positional.push(a);
    }
  }

  const cmd = positional[0] || '';
  const rest = positional.slice(1);
  if (!cmd) {
    printHelp();
    process.exitCode = 0;
    return;
  }

  const projectDir = await findProjectRoot(INIT_CWD);
  const cfg = await loadNpmrc(projectDir);
  if (flags.registry) cfg.registry = flags.registry.replace(/\/+$/, '');

  try {
    let code = 0;
    switch (cmd) {
      case 'init':
      case 'create':
        code = await cmdInit(rest);
        break;
      case 'install':
      case 'i':
      case 'add':
        code = await cmdInstall(rest, flags, cfg);
        break;
      case 'uninstall':
      case 'rm':
      case 'remove':
      case 'un':
        code = await cmdUninstall(rest, flags, cfg);
        break;
      case 'run':
      case 'run-script':
        code = await cmdRun(rest[0], rest.slice(1).concat(passthrough), cfg);
        break;
      case 'start':
        code = await cmdRun('start', rest.concat(passthrough), cfg);
        break;
      case 'test':
      case 't':
      case 'tst':
        code = await cmdRun('test', rest.concat(passthrough), cfg);
        break;
      case 'stop':
        code = await cmdRun('stop', rest.concat(passthrough), cfg);
        break;
      case 'restart':
        code = await cmdRun('restart', rest.concat(passthrough), cfg, { restart: true });
        break;
      case 'ls':
      case 'list':
        code = await cmdLs(flags);
        break;
      case 'view':
      case 'info':
      case 'show':
      case 'v':
        code = await cmdView(rest, cfg);
        break;
      case 'exec':
        code = await cmdExec(rest.concat(passthrough), flags, cfg);
        break;
      case 'version':
        process.stdout.write(`${NPM_VERSION}\n`);
        code = 0;
        break;
      case 'help':
        printHelp();
        code = 0;
        break;
      default:
        process.stderr.write(`npm error Unknown command: "${cmd}"\n`);
        code = 1;
        break;
    }
    process.exitCode = code;
  } catch (err) {
    process.stderr.write(`npm error ${err && err.message ? err.message : String(err)}\n`);
    process.exitCode = 1;
  }
})();
