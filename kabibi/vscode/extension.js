// @ts-check
/// <reference types="node" />
/// <reference lib="webworker" />

(function () {
  'use strict';

  const OPEN_TERMINAL_CMD = 'kabibi_openTerminal';
  const TERMINAL_PROFILE_ID = 'kabibi_terminalProfile';
  const TERMINAL_SHORT_NAME = '🐚︎ Kb';
  const FILE_TYPE_FILE = 1;
  const FILE_TYPE_DIRECTORY = 2;
  const FILE_TYPE_SYMLINK = 64;

  const TOOL_DEFINITIONS = [
    { name: 'kabibi_run', operation: 'run' },
    { name: 'kabibi_run_read', operation: 'run_read' },
    { name: 'kabibi_run_send', operation: 'run_send' }
  ];

  let runtimeModulesPromise = null;
  let nodeWashmhostPromise = null;
  let unpackedBundlePromise = null;
  let developmentVegetablePath = null;
  let toolBridgePromise = null;
  let sharedNodeMountsCache = null;
  let sharedWebToolchainState = null;
  let mountStatusReporter = null;
  const activePseudoterminals = new Set();

  const DEFAULT_TOOLCHAIN_BASE_URL = 'https://assets.kabi.bi/';

  function isNodeExtensionHost(vscode) {
    const isWebUI = vscode.UIKind &&
      vscode.env &&
      vscode.env.uiKind === vscode.UIKind.Web;
    return !isWebUI && typeof process !== 'undefined' &&
      process.versions && process.versions.node;
  }

  function extensionShellArgs(options) {
    const rawArgs = Array.isArray(options && options.args) && options.args.length > 0
      ? options.args.slice()
      : ['kabibi'];
    const args = [];
    for (let i = 0; i < rawArgs.length; i++) {
      const arg = rawArgs[i];
      if (arg === '--mount') {
        i++;
        continue;
      }
      if (typeof arg === 'string' && arg.startsWith('--mount=')) continue;
      args.push(arg);
    }
    if (args.length === 0) args.push('kabibi');
    if (!args.includes('--disable-ai')) args.push('--disable-ai');
    return args;
  }

  function normalizeBaseUrl(baseUrl) {
    const raw = String(baseUrl || DEFAULT_TOOLCHAIN_BASE_URL).trim();
    if (!raw) return DEFAULT_TOOLCHAIN_BASE_URL;
    return raw.endsWith('/') ? raw : `${raw}/`;
  }

  function readKabibiConfig(vscode) {
    const cfg = vscode && vscode.workspace && typeof vscode.workspace.getConfiguration === 'function'
      ? vscode.workspace.getConfiguration('kabibi')
      : null;
    const readArray = (key) => {
      const val = cfg && typeof cfg.get === 'function' ? cfg.get(key) : null;
      if (!Array.isArray(val)) return [];
      return val.map((item) => String(item || '').trim()).filter(Boolean);
    };
    const rawBase = cfg && typeof cfg.get === 'function' ? cfg.get('toolchainBaseUrl') : '';
    return {
      toolchains: readArray('toolchains'),
      toolchainBaseUrl: normalizeBaseUrl(rawBase || DEFAULT_TOOLCHAIN_BASE_URL),
      mounts: readArray('mounts')
    };
  }

  function resolveToolchainNames(names, builtinToolchains) {
    const order = [];
    const visited = new Set();
    const unknown = [];
    const visit = (raw) => {
      const name = String(raw || '').trim().toLowerCase();
      if (!name || visited.has(name)) return;
      const tc = builtinToolchains && builtinToolchains[name];
      if (!tc) {
        unknown.push(name);
        return;
      }
      visited.add(name);
      if (Array.isArray(tc.depends)) {
        for (const dep of tc.depends) visit(dep);
      }
      order.push(name);
    };
    for (const name of names || []) visit(name);
    return { order, unknown };
  }

  function applyEnvLayers(baseEnv, layers, delimiter) {
    const env = { ...baseEnv };
    if (!Array.isArray(layers) || layers.length === 0) return env;
    const setIfMissing = (key, val) => {
      for (const existing of Object.keys(env)) {
        if (existing.toLowerCase() === key.toLowerCase()) return;
      }
      env[key] = String(val);
    };
    const extraBins = [];
    for (const layer of layers) {
      if (!layer) continue;
      if (Array.isArray(layer.binDirs)) {
        for (const bd of layer.binDirs) {
          if (bd && !extraBins.includes(bd)) extraBins.push(bd);
        }
      }
      if (layer.env && typeof layer.env === 'object') {
        for (const [k, v] of Object.entries(layer.env)) {
          setIfMissing(k, v);
        }
      }
    }
    if (extraBins.length > 0) {
      const pathKey = Object.keys(env).find((k) => k.toLowerCase() === 'path') || 'PATH';
      const existingParts = env[pathKey] ? String(env[pathKey]).split(delimiter).filter(Boolean) : [];
      const merged = [];
      for (const part of [...extraBins, ...existingParts]) {
        if (!merged.includes(part)) merged.push(part);
      }
      env[pathKey] = merged.join(delimiter);
    }
    return env;
  }

  function getMountStatusReporter(vscode, context) {
    if (mountStatusReporter) return mountStatusReporter;
    let statusItem = null;
    let outputChannel = null;
    const ensureOutput = () => {
      if (!outputChannel && vscode && vscode.window && typeof vscode.window.createOutputChannel === 'function') {
        outputChannel = vscode.window.createOutputChannel('Kabibi');
        if (context && Array.isArray(context.subscriptions)) context.subscriptions.push(outputChannel);
      }
      return outputChannel;
    };
    const ensureStatus = () => {
      if (!statusItem && vscode && vscode.window && typeof vscode.window.createStatusBarItem === 'function') {
        const alignment = vscode.StatusBarAlignment ? vscode.StatusBarAlignment.Left : 1;
        statusItem = vscode.window.createStatusBarItem(alignment, 50);
        if (context && Array.isArray(context.subscriptions)) context.subscriptions.push(statusItem);
      }
      return statusItem;
    };
    mountStatusReporter = {
      setMounting(name) {
        const item = ensureStatus();
        if (item) {
          item.text = `$(sync~spin) Kabibi: mounting ${name}...`;
          item.tooltip = `Downloading and mounting Kabibi toolchain "${name}"`;
          item.show();
        }
      },
      clear() {
        if (statusItem) statusItem.hide();
      },
      log(message) {
        const out = ensureOutput();
        if (out && typeof out.appendLine === 'function') out.appendLine(message);
      }
    };
    return mountStatusReporter;
  }

  function normalizePath(value) {
    const parts = [];
    for (const segment of String(value || '/').trim().replace(/\\/g, '/').split('/')) {
      if (!segment || segment === '.') continue;
      if (segment === '..') {
        if (parts.length > 0) parts.pop();
      } else {
        parts.push(segment);
      }
    }
    return '/' + parts.join('/');
  }

  function workspaceFolderEntries(folders) {
    const usedNames = new Set();
    return folders.map((folder, index) => {
      const baseName = folder.name || `folder-${index + 1}`;
      let name = baseName;
      let suffix = 2;
      while (usedNames.has(name)) name = `${baseName}-${suffix++}`;
      usedNames.add(name);
      return { folder, name };
    });
  }

  function mapVSCodeFileType(type) {
    if ((type & FILE_TYPE_DIRECTORY) !== 0) return 'dir';
    if ((type & FILE_TYPE_SYMLINK) !== 0) return 'symlink';
    return 'file';
  }

  function isNotFoundError(err) {
    if (!err) return false;
    const code = String(err.code || err.name || '');
    const message = String(err.message || '');
    return code === 'FileNotFound' || code === 'EntryNotFound' ||
      code === 'ENOENT' || code === 'NotFoundError' ||
      message.includes('EntryNotFound') || message.includes('FileNotFound') ||
      message.includes('ENOENT');
  }

  function translateError(err) {
    if (!err) return err;
    if (isNotFoundError(err)) {
      const error = new Error(err.message || 'ENOENT');
      error.code = 'ENOENT';
      return error;
    }
    const code = String(err.code || err.name || '');
    const translated = {
      FileExists: 'EEXIST',
      EntryExists: 'EEXIST',
      FileNotADirectory: 'ENOTDIR',
      EntryNotADirectory: 'ENOTDIR',
      FileIsADirectory: 'EISDIR',
      EntryIsADirectory: 'EISDIR',
      NoPermissions: 'EACCES'
    }[code];
    if (!translated) return err;
    const error = new Error(err.message || translated);
    error.code = translated;
    return error;
  }

  class VSCodeMountedFS {
    constructor(options) {
      if (!options || !options.vscode || !options.baseFS) {
        throw new Error('VSCodeMountedFS requires vscode and baseFS');
      }
      this.vscode = options.vscode;
      this.baseFS = options.baseFS;
      this.mountPoint = normalizePath(options.mountPoint || '/workspace');
      this.modeOverrides = new Map();
    }

    getWorkspaceFolders() {
      const folders = this.vscode.workspace && this.vscode.workspace.workspaceFolders;
      return Array.isArray(folders) ? folders : [];
    }

    getWorkspaceFolderEntries() {
      return workspaceFolderEntries(this.getWorkspaceFolders());
    }

    hasWorkspace() {
      return this.getWorkspaceFolders().length > 0;
    }

    resolveMount(guestPath) {
      const normalized = normalizePath(guestPath);
      const folders = this.getWorkspaceFolders();
      if (folders.length === 0 ||
          (normalized !== this.mountPoint && !normalized.startsWith(this.mountPoint + '/'))) {
        return { kind: 'base', path: normalized };
      }

      const relative = normalized === this.mountPoint
        ? ''
        : normalized.slice(this.mountPoint.length + 1);
      const segments = relative ? relative.split('/').filter(Boolean) : [];
      if (folders.length === 1) {
        const folder = folders[0];
        const uri = segments.length === 0
          ? folder.uri
          : this.vscode.Uri.joinPath(folder.uri, ...segments);
        return { kind: 'vscode', path: normalized, uri, folder, isMountRoot: segments.length === 0 };
      }
      if (segments.length === 0) {
        return { kind: 'multi-root', path: normalized, folders };
      }

      const entry = workspaceFolderEntries(folders).find(({ name }) => name === segments[0]);
      if (!entry) return { kind: 'not-found', path: normalized };
      const rest = segments.slice(1);
      const uri = rest.length === 0
        ? entry.folder.uri
        : this.vscode.Uri.joinPath(entry.folder.uri, ...rest);
      return {
        kind: 'vscode',
        path: normalized,
        uri,
        folder: entry.folder,
        isMountRoot: rest.length === 0
      };
    }

    async init() {
      await this.baseFS.init();
    }

    async seed(extraEntries = []) {
      const now = Date.now();
      const encoder = new TextEncoder();
      const codeHelper =
        '#!/bin/sh\n' +
        'for f in "$@"; do\n' +
        '  case "$f" in /*) p="$f" ;; *) p="$PWD/$f" ;; esac\n' +
        '  printf "globalThis.__kabibiOpenInVSCode && globalThis.__kabibiOpenInVSCode(%s)" "\\"$p\\"" > /dev/eval\n' +
        'done\n';
      const bytes = encoder.encode(codeHelper);
      await this.baseFS.seed([
        { path: this.mountPoint, type: 'dir', mode: 0o755, mtime: now },
        { path: '/bin/code', type: 'file', content: bytes, size: bytes.length, mode: 0o755, mtime: now },
        ...extraEntries
      ]);
      if (!(await this.baseFS.getEntry(this.mountPoint))) {
        await this.baseFS.putEntry({
          path: this.mountPoint,
          type: 'dir',
          mode: 0o755,
          mtime: now
        });
      }
    }

    async statEntry(guestPath) {
      const target = this.resolveMount(guestPath);
      if (target.kind === 'base') return (await this.baseFS.getEntry(target.path)) || null;
      if (target.kind === 'not-found') return null;
      if (target.kind === 'multi-root') {
        return { path: target.path, type: 'dir', size: 0, mode: 0o755, mtime: Date.now() };
      }
      try {
        const stat = await this.vscode.workspace.fs.stat(target.uri);
        const type = mapVSCodeFileType(stat.type);
        return {
          path: target.path,
          type,
          size: Number(stat.size || 0),
          mode: this.modeOverrides.get(target.path) ?? (type === 'dir' ? 0o755 : 0o644),
          mtime: Number(stat.mtime || Date.now())
        };
      } catch (err) {
        if (isNotFoundError(err)) return null;
        throw translateError(err);
      }
    }

    async getEntry(guestPath) {
      const target = this.resolveMount(guestPath);
      if (target.kind === 'base') return this.baseFS.getEntry(target.path);
      if (target.kind === 'not-found') return null;
      if (target.kind === 'multi-root') {
        return { path: target.path, type: 'dir', size: 0, mode: 0o755, mtime: Date.now() };
      }
      try {
        const stat = await this.vscode.workspace.fs.stat(target.uri);
        const type = mapVSCodeFileType(stat.type);
        const mode = this.modeOverrides.get(target.path) ?? (type === 'dir' ? 0o755 : 0o644);
        if (type === 'dir') {
          return {
            path: target.path,
            type,
            size: 0,
            mode,
            mtime: Number(stat.mtime || Date.now())
          };
        }
        const content = new Uint8Array(await this.vscode.workspace.fs.readFile(target.uri));
        return {
          path: target.path,
          type: 'file',
          content,
          size: content.length,
          mode,
          mtime: Number(stat.mtime || Date.now())
        };
      } catch (err) {
        if (isNotFoundError(err)) return null;
        throw translateError(err);
      }
    }

    async putEntry(entry) {
      if (!entry || !entry.path) throw new Error('putEntry requires entry.path');
      const normalized = normalizePath(entry.path);
      const target = this.resolveMount(normalized);
      if (target.kind === 'base') {
        return this.baseFS.putEntry({ ...entry, path: normalized });
      }
      if (target.kind === 'multi-root' || target.kind === 'not-found') {
        const error = new Error('EACCES: cannot write directly to multi-root container');
        error.code = 'EACCES';
        throw error;
      }
      if (typeof entry.mode === 'number') this.modeOverrides.set(normalized, entry.mode);
      try {
        if (entry.type === 'dir') {
          await this.vscode.workspace.fs.createDirectory(target.uri);
          return;
        }
        const raw = entry.content instanceof Uint8Array
          ? entry.content
          : new Uint8Array(entry.content || []);
        const size = typeof entry.size === 'number' && entry.size <= raw.length
          ? entry.size
          : raw.length;
        await this.vscode.workspace.fs.writeFile(target.uri, raw.subarray(0, size));
      } catch (err) {
        throw translateError(err);
      }
    }

    async removeEntry(guestPath) {
      const target = this.resolveMount(guestPath);
      if (target.kind === 'base') return this.baseFS.removeEntry(target.path);
      if (target.kind === 'not-found') return false;
      if (target.kind === 'multi-root' || target.isMountRoot) {
        const error = new Error('EBUSY: cannot remove workspace root');
        error.code = 'EBUSY';
        throw error;
      }
      try {
        await this.vscode.workspace.fs.delete(target.uri, { recursive: false, useTrash: false });
        this.modeOverrides.delete(target.path);
        return true;
      } catch (err) {
        if (isNotFoundError(err)) return false;
        throw translateError(err);
      }
    }

    async renameEntry(sourcePath, destinationPath) {
      const source = this.resolveMount(sourcePath);
      const destination = this.resolveMount(destinationPath);
      if (source.kind === 'vscode' && destination.kind === 'vscode') {
        try {
          await this.vscode.workspace.fs.rename(source.uri, destination.uri, { overwrite: true });
          if (this.modeOverrides.has(source.path)) {
            this.modeOverrides.set(destination.path, this.modeOverrides.get(source.path));
            this.modeOverrides.delete(source.path);
          }
          return true;
        } catch (err) {
          if (isNotFoundError(err)) return false;
          throw translateError(err);
        }
      }
      const entry = await this.getEntry(sourcePath);
      if (!entry) return false;
      entry.path = normalizePath(destinationPath);
      await this.putEntry(entry);
      await this.removeEntry(sourcePath);
      return true;
    }

    async readdir(dirPath) {
      const normalized = normalizePath(dirPath);
      if (normalized === '/') {
        const children = await this.baseFS.readdir('/');
        if (!children.some((child) => child.path === this.mountPoint)) {
          children.push({
            path: this.mountPoint,
            type: 'dir',
            size: 0,
            mode: 0o755,
            mtime: Date.now()
          });
        }
        return children;
      }
      const target = this.resolveMount(normalized);
      if (target.kind === 'base') return this.baseFS.readdir(target.path);
      if (target.kind === 'not-found') {
        const error = new Error('ENOENT');
        error.code = 'ENOENT';
        throw error;
      }
      if (target.kind === 'multi-root') {
        const now = Date.now();
        return workspaceFolderEntries(target.folders).map(({ name }) => ({
          path: `${this.mountPoint}/${name}`,
          type: 'dir',
          size: 0,
          mode: 0o755,
          mtime: now
        }));
      }
      try {
        const pairs = await this.vscode.workspace.fs.readDirectory(target.uri);
        const now = Date.now();
        return pairs.map(([name, fileType]) => {
          const path = `${target.path === '/' ? '' : target.path}/${name}`;
          const type = mapVSCodeFileType(fileType);
          return {
            path,
            type,
            size: 0,
            mode: this.modeOverrides.get(path) ?? (type === 'dir' ? 0o755 : 0o644),
            mtime: now
          };
        });
      } catch (err) {
        throw translateError(err);
      }
    }
  }

  function findDevelopmentVegetable(extensionPath, fsApi, pathApi) {
    if (!extensionPath) return null;
    const fs = fsApi || require('node:fs');
    const path = pathApi || require('node:path');
    const resolvedExtensionPath = path.resolve(extensionPath);
    if (path.basename(resolvedExtensionPath).toLowerCase() !== 'vscode' ||
        path.basename(path.dirname(resolvedExtensionPath)).toLowerCase() !== 'kabibi') {
      return null;
    }
    const repositoryRoot = path.resolve(resolvedExtensionPath, '..', '..');
    if (!fs.existsSync(path.join(repositoryRoot, 'go.mod')) ||
        !fs.existsSync(path.join(resolvedExtensionPath, 'package.json'))) {
      return null;
    }
    return path.join(repositoryRoot, 'dist', 'kabibi.html');
  }

  function decodeBase64Bytes(b64Bytes) {
    const str = new TextDecoder().decode(b64Bytes);
    if (typeof Buffer === 'function') {
      return new Uint8Array(Buffer.from(str, 'base64'));
    }
    const bin = atob(str);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  }

  function decodeBase122h(data) {
    if (!data || data.length === 0) return new Uint8Array(0);
    const forbidden = [0x00, 0x0d, 0x3c];
    const out = new Uint8Array(data.length);
    let outLen = 0;
    let acc = 0;
    let bits = 0;

    const push7 = (v) => {
      acc = (acc << 7) | v;
      bits += 7;
      if (bits >= 8) {
        bits -= 8;
        out[outLen++] = (acc >> bits) & 0xff;
        acc &= (1 << bits) - 1;
      }
    };

    let i = 0;
    while (i < data.length) {
      const b0 = data[i];
      if (b0 < 0x80) {
        i++;
        push7(b0);
        continue;
      }
      if (i + 1 >= data.length) {
        throw new Error(`Truncated UTF-8 in Base122h at ${i}`);
      }
      const b1 = data[i + 1];
      if ((b0 & 0xe0) !== 0xc0 || (b1 & 0xc0) !== 0x80) {
        throw new Error(`Invalid UTF-8 in Base122h at ${i}`);
      }
      const cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f);
      if (cp < 0x100 || cp >= 0x300) {
        throw new Error(`Invalid Base122h code point U+${cp.toString(16)} at ${i}`);
      }
      i += 2;
      const val = cp - 0x100;
      const k = val >> 7;
      const lo = val & 0x7f;
      if (k < 3) {
        push7(forbidden[k]);
        push7(lo);
      } else {
        if (i !== data.length) {
          throw new Error(`Trailing data after Base122h EOF sentinel at ${i}`);
        }
        push7(lo);
      }
    }
    return out.subarray(0, outLen);
  }

  function parseMhbtPoolToc(pool) {
    if (pool.length < 16) throw new Error('MHBTPOOL header truncated');
    const dec = new TextDecoder();
    if (dec.decode(pool.subarray(0, 8)) !== 'MHBTPOOL') {
      throw new Error('Invalid MHBTPOOL magic');
    }
    const view = new DataView(pool.buffer, pool.byteOffset, pool.byteLength);
    if (view.getUint32(8, true) !== 1) throw new Error('Unsupported MHBTPOOL version');
    const count = view.getUint32(12, true);
    if (pool.length < 16 + count * 40) throw new Error('MHBTPOOL TOC truncated');
    const entries = new Map();
    for (let i = 0; i < count; i++) {
      const base = 16 + i * 40;
      const rawName = pool.subarray(base, base + 32);
      const nul = rawName.indexOf(0);
      const name = dec.decode(nul === -1 ? rawName : rawName.subarray(0, nul));
      const offset = view.getUint32(base + 32, true);
      const length = view.getUint32(base + 36, true);
      if (offset + length > pool.length) {
        throw new Error(`MHBTPOOL entry out of bounds: ${name}`);
      }
      entries.set(name, pool.slice(offset, offset + length));
    }
    return entries;
  }

  async function extractMhbtPoolFromBytes(bytes) {
    const len = bytes.length;
    if (len < 64) return null;
    const dec = new TextDecoder();
    if (dec.decode(bytes.subarray(len - 8, len)) !== 'MHBTTAIL') {
      return null;
    }
    if (dec.decode(bytes.subarray(len - 32, len - 24)) !== 'MHBTNODE') {
      throw new Error('Invalid mohabbat vegetable: missing MHBTNODE trailer');
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const poolOff = Number(view.getBigUint64(len - 24, true));
    const poolLen = Number(view.getBigUint64(len - 16, true));
    const zstdOff = Number(view.getBigUint64(len - 48, true));
    const zstdLen = Number(view.getBigUint64(len - 40, true));
    if (poolOff < 0 || poolLen <= 0 || poolOff + poolLen > len - 64) {
      throw new Error('Invalid mohabbat vegetable: pool bounds out of range');
    }
    if (zstdOff < 0 || zstdLen <= 0 || zstdOff + zstdLen > len - 64) {
      throw new Error('Invalid mohabbat vegetable: zstd.wasm bounds out of range');
    }

    const rawZstdSlice = bytes.subarray(zstdOff, zstdOff + zstdLen);
    const isRawWasm = rawZstdSlice.length >= 4 &&
      rawZstdSlice[0] === 0x00 && rawZstdSlice[1] === 0x61 &&
      rawZstdSlice[2] === 0x73 && rawZstdSlice[3] === 0x6d;
    const zstdWasm = isRawWasm ? rawZstdSlice : decodeBase64Bytes(rawZstdSlice);
    const { instance } = await WebAssembly.instantiate(zstdWasm, {
      env: { js_eval: () => {} }
    });
    const { memory, zstd_alloc, zstd_decompress } = instance.exports;
    if (!zstd_alloc || !zstd_decompress || !memory) {
      throw new Error('Vegetable zstd.wasm missing required exports');
    }

    const rawPoolSlice = bytes.subarray(poolOff, poolOff + poolLen);
    const isRawZstd = rawPoolSlice.length >= 4 &&
      rawPoolSlice[0] === 0x28 && rawPoolSlice[1] === 0xb5 &&
      rawPoolSlice[2] === 0x2f && rawPoolSlice[3] === 0xfd;
    const compressedPool = isRawZstd ? rawPoolSlice : decodeBase122h(rawPoolSlice);
    const inPtr = zstd_alloc(compressedPool.length);
    if (!inPtr) {
      throw new Error('Vegetable zstd_alloc failed');
    }
    new Uint8Array(memory.buffer, inPtr >>> 0, compressedPool.length).set(compressedPool);
    const packed = zstd_decompress(inPtr, compressedPool.length);
    if (packed === 0n) {
      throw new Error('Vegetable pool zstd decompression failed');
    }
    const outPtr = Number(packed & 0xFFFFFFFFn);
    const outLen = Number(packed >> 32n);
    const pool = new Uint8Array(memory.buffer, outPtr, outLen);
    return parseMhbtPoolToc(pool);
  }

  async function readKabibiVegetableBytes(vscode, extensionUri, options = {}) {
    const devPath = options.developmentVegetablePath !== undefined
      ? options.developmentVegetablePath
      : developmentVegetablePath;
    if (devPath) {
      const rawBytes = await require('node:fs/promises').readFile(devPath);
      return rawBytes instanceof Uint8Array ? rawBytes : new Uint8Array(rawBytes);
    }
    let lastError = null;
    for (const name of ['kabibi.html', 'kabibi.sh', 'kabibi.exe', 'kabibi.wasm']) {
      try {
        const rawBytes = await vscode.workspace.fs.readFile(
          vscode.Uri.joinPath(extensionUri, name)
        );
        if (rawBytes && rawBytes.byteLength > 0) {
          return rawBytes instanceof Uint8Array ? rawBytes : new Uint8Array(rawBytes);
        }
      } catch (err) {
        lastError = err;
      }
    }
    throw new Error(
      `Unable to read packaged kabibi.html: ${lastError ? lastError.message : 'not found'}`
    );
  }

  async function ensureRuntimeModules(vscode, extensionUri) {
    if (globalThis.washmhostExports) {
      return { washmhostExports: globalThis.washmhostExports };
    }
    if (!runtimeModulesPromise) {
      runtimeModulesPromise = (async () => {
        const bytes = await readKabibiVegetableBytes(vscode, extensionUri);
        const poolEntries = await extractMhbtPoolFromBytes(bytes);
        const browserJsBytes = poolEntries && poolEntries.get('washmhost-browser.js');
        if (!browserJsBytes) {
          throw new Error('kabibi.html MHBTPOOL missing washmhost-browser.js');
        }
        (0, eval)(new TextDecoder('utf-8').decode(browserJsBytes));
        if (!globalThis.washmhostExports) {
          throw new Error('Failed to initialize washmhostExports');
        }
        return { washmhostExports: globalThis.washmhostExports };
      })().catch((err) => {
        runtimeModulesPromise = null;
        throw err;
      });
    }
    return runtimeModulesPromise;
  }

  function materializePoolBinary(name, bytes) {
    const crypto = require('node:crypto');
    const fs = require('node:fs');
    const os = require('node:os');
    const path = require('node:path');
    const hash = crypto.createHash('sha256').update(bytes).digest('hex').slice(0, 12);
    const dir = path.join(os.tmpdir(), `kabibi-vscode-${hash}`);
    fs.mkdirSync(dir, { recursive: true });
    const targetPath = path.join(dir, name);
    try {
      const stat = fs.statSync(targetPath);
      if (stat.size === bytes.byteLength) return targetPath;
    } catch (_) {}
    fs.writeFileSync(targetPath, bytes);
    return targetPath;
  }

  async function ensureNodeWashmhost(poolEntries) {
    if (!nodeWashmhostPromise) {
      nodeWashmhostPromise = (async () => {
        const { pathToFileURL } = require('node:url');
        const nodeJsBytes = poolEntries && poolEntries.get('washmhost-node.js');
        if (!nodeJsBytes) {
          throw new Error('kabibi.html MHBTPOOL missing washmhost-node.js');
        }
        const modulePath = materializePoolBinary('washmhost-node.mjs', nodeJsBytes);
        return import(pathToFileURL(modulePath).href);
      })().catch((err) => {
        nodeWashmhostPromise = null;
        throw new Error(`Unable to load Node washmhost module: ${err.message}`);
      });
    }
    return nodeWashmhostPromise;
  }

  async function unpackKabibiBundleBytes(vscode, extensionUri, washmhostExports, options = {}) {
    const bytes = await readKabibiVegetableBytes(vscode, extensionUri, options);
    let brain;
    let kwemu = null;
    let poolEntries = null;
    if (bytes.length >= 4 &&
        bytes[0] === 0 && bytes[1] === 0x61 && bytes[2] === 0x73 && bytes[3] === 0x6d) {
      brain = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    } else {
      poolEntries = await extractMhbtPoolFromBytes(bytes);
      if (poolEntries) {
        const brainSlice = poolEntries.get('brain.wasm');
        if (!brainSlice) {
          throw new Error('MHBTPOOL missing brain.wasm');
        }
        brain = brainSlice.buffer.slice(brainSlice.byteOffset, brainSlice.byteOffset + brainSlice.byteLength);
        const kwemuSlice = poolEntries.get('kwemu.wasm');
        if (kwemuSlice && kwemuSlice.length > 0) {
          kwemu = kwemuSlice.buffer.slice(kwemuSlice.byteOffset, kwemuSlice.byteOffset + kwemuSlice.byteLength);
        }
      } else if (typeof washmhostExports.unpackVegetableBundle === 'function') {
        const bundle = await washmhostExports.unpackVegetableBundle(bytes);
        brain = bundle.brain;
        kwemu = bundle.kwemu || null;
      } else {
        brain = await washmhostExports.unpackVegetable(bytes);
      }
    }
    let kwemuModule = null;
    if (kwemu && (kwemu instanceof ArrayBuffer || ArrayBuffer.isView(kwemu)) &&
        typeof WebAssembly !== 'undefined' && typeof WebAssembly.compile === 'function') {
      try {
        kwemuModule = await WebAssembly.compile(kwemu);
      } catch (err) {
        console.warn('[Kabibi] Failed to precompile kwemu.wasm:', err);
      }
    }
    return { brain, kwemu, kwemuModule, poolEntries };
  }

  async function loadCachedKabibiBundle(vscode, extensionUri, washmhostExports, options = {}) {
    if (options && options.developmentVegetablePath !== undefined) {
      return unpackKabibiBundleBytes(vscode, extensionUri, washmhostExports, options);
    }
    if (!unpackedBundlePromise) {
      unpackedBundlePromise = unpackKabibiBundleBytes(vscode, extensionUri, washmhostExports, options)
        .catch((err) => {
          unpackedBundlePromise = null;
          throw err;
        });
    }
    return unpackedBundlePromise;
  }

  async function loadCachedKabibiWasm(vscode, extensionUri, washmhostExports, options = {}) {
    const bundle = await loadCachedKabibiBundle(vscode, extensionUri, washmhostExports, options);
    return bundle.brain;
  }

  async function getSharedNodeMounts(vscode, nodeModule, washmhostExports) {
    const config = readKabibiConfig(vscode);
    if (config.mounts.length === 0) {
      return { mounts: null, envLayers: [] };
    }
    const cacheKey = JSON.stringify({
      mounts: config.mounts,
      baseUrl: config.toolchainBaseUrl
    });
    if (sharedNodeMountsCache && sharedNodeMountsCache.key === cacheKey) {
      return sharedNodeMountsCache.promise;
    }
    const promise = (async () => {
      const builtins = (washmhostExports && washmhostExports.BUILTIN_TOOLCHAINS) || {};
      const resolvedSpecs = [];
      const envLayers = [];
      const seenBuiltins = new Set();
      const expandBuiltin = (name) => {
        if (seenBuiltins.has(name)) return;
        const tc = builtins[name];
        if (!tc) return;
        seenBuiltins.add(name);
        if (Array.isArray(tc.depends)) {
          for (const dep of tc.depends) expandBuiltin(dep);
        }
        resolvedSpecs.push(`${tc.mountPoint}:${config.toolchainBaseUrl}${tc.file}`);
        envLayers.push({ binDirs: tc.binDirs || [], env: tc.env || {} });
      };
      for (const spec of config.mounts) {
        const lower = spec.toLowerCase();
        if (builtins[lower]) expandBuiltin(lower);
        else resolvedSpecs.push(spec);
      }
      const mounts = await nodeModule.loadMounts(resolvedSpecs);
      return { mounts, envLayers };
    })().catch((err) => {
      if (sharedNodeMountsCache && sharedNodeMountsCache.key === cacheKey) {
        sharedNodeMountsCache = null;
      }
      throw err;
    });
    sharedNodeMountsCache = { key: cacheKey, promise };
    return promise;
  }

  function getSharedWebToolchains(vscode, context, washmhostExports) {
    const config = readKabibiConfig(vscode);
    const builtins = (washmhostExports && washmhostExports.BUILTIN_TOOLCHAINS) || {};
    const { order, unknown } = resolveToolchainNames(config.toolchains, builtins);
    const cacheKey = JSON.stringify({
      order,
      baseUrl: config.toolchainBaseUrl
    });
    if (sharedWebToolchainState && sharedWebToolchainState.key === cacheKey) {
      return sharedWebToolchainState;
    }
    const envLayers = order.map((name) => ({
      binDirs: builtins[name].binDirs || [],
      env: builtins[name].env || {}
    }));
    const state = {
      key: cacheKey,
      order,
      envLayers,
      mounts: [],
      filesystems: new Set(),
      ready: Promise.resolve({ mounted: [], errors: [] })
    };
    const reporter = getMountStatusReporter(vscode, context);
    for (const name of unknown) {
      reporter.log(`[Kabibi] Unknown toolchain "${name}" ignored.`);
    }
    if (order.length > 0 &&
        typeof washmhostExports.fetchZipBytes === 'function' &&
        typeof washmhostExports.ZipMount === 'function') {
      state.ready = (async () => {
        const mounted = [];
        const errors = [];
        for (const name of order) {
          const tc = builtins[name];
          reporter.setMounting(name);
          try {
            const { bytes, fromCache } = await washmhostExports.fetchZipBytes(
              `${config.toolchainBaseUrl}${tc.file}`,
              {}
            );
            const zipMount = new washmhostExports.ZipMount(bytes, {
              mountPoint: tc.mountPoint,
              name: `${name}:${tc.file}`,
              binDirs: tc.binDirs || [],
              env: tc.env || {}
            });
            state.mounts.push(zipMount);
            for (const fsObj of state.filesystems) {
              try {
                fsObj.addMount(zipMount);
              } catch (_) {}
            }
            mounted.push({ name, fromCache });
            reporter.log(`[Kabibi] Mounted toolchain "${name}" at ${tc.mountPoint}${fromCache ? ' (cached)' : ''}.`);
          } catch (err) {
            errors.push({ name, error: err });
            reporter.log(`[Kabibi] Failed to mount toolchain "${name}": ${err && err.message ? err.message : err}`);
          }
        }
        reporter.clear();
        return { mounted, errors };
      })();
    }
    sharedWebToolchainState = state;
    return state;
  }

  function createProtocolState() {
    const pending = new Map();
    let nextRequestId = 1;
    let closed = false;
    let failure = null;
    let resolveReady;
    let rejectReady;
    const ready = new Promise((resolve, reject) => {
      resolveReady = resolve;
      rejectReady = reject;
    });
    return {
      pending,
      ready,
      isClosed: () => closed,
      setReady: () => resolveReady(),
      setFailure: (err) => {
        if (closed) return;
        closed = true;
        failure = err;
        rejectReady(err);
        for (const request of pending.values()) request.reject(err);
        pending.clear();
      },
      getFailure: () => failure,
      nextID: () => `vscode-${nextRequestId++}`
    };
  }

  function consumeProtocolOutput(state) {
    const decoder = new TextDecoder('utf-8');
    let buffer = '';
    return (bytes) => {
      buffer += typeof bytes === 'string' ? bytes : decoder.decode(bytes, { stream: true });
      const lines = buffer.split(/\r?\n/);
      buffer = lines.pop() || '';
      for (const line of lines) {
        if (!line) continue;
        let response;
        try {
          response = JSON.parse(line);
        } catch (err) {
          state.setFailure(new Error(`Kabibi tool server returned invalid JSON: ${err.message}`));
          continue;
        }
        if (response.type === 'ready') {
          state.setReady();
          continue;
        }
        const request = state.pending.get(response.request_id);
        if (!request) {
          state.setFailure(new Error(
            `Kabibi tool server replied to unknown request ${response.request_id || '(missing ID)'}`
          ));
          continue;
        }
        state.pending.delete(response.request_id);
        if (response.error) request.reject(new Error(response.error));
        else request.resolve(response.result);
      }
    };
  }

  function workspaceCwd(vscode) {
    const folders = vscode.workspace.workspaceFolders || [];
    return folders.length > 0 && folders[0].uri.fsPath
      ? folders[0].uri.fsPath
      : require('node:os').homedir();
  }

  async function createNodeWashmhost(vscode, context, options) {
    const path = require('node:path');
    const { washmhostExports } = await ensureRuntimeModules(vscode, context.extensionUri);
    const bundle = await loadCachedKabibiBundle(vscode, context.extensionUri, washmhostExports);
    const nodeModule = await ensureNodeWashmhost(bundle.poolEntries);
    const addonName = `nodepty-${process.platform}-${process.arch}.node`;
    const addonBytes = bundle.poolEntries && bundle.poolEntries.get(addonName);
    if (!addonBytes) {
      throw new Error(`Node PTY addon is missing from kabibi.html MHBTPOOL: ${addonName}`);
    }
    const addonPath = materializePoolBinary(addonName, addonBytes);
    const { mounts, envLayers } = await getSharedNodeMounts(vscode, nodeModule, washmhostExports);
    let env = {
      ...process.env,
      TERM: 'xterm-256color',
      COLORTERM: 'truecolor',
      HOME: process.env.HOME || require('node:os').homedir()
    };
    if (mounts && typeof nodeModule.mergeMountEnvObject === 'function') {
      env = nodeModule.mergeMountEnvObject(env, mounts.specs);
    }
    if (envLayers.length > 0) {
      env = applyEnvLayers(env, envLayers, path.delimiter);
    }
    const host = nodeModule.createNodeWashmhost({
      args: options.args,
      cwd: workspaceCwd(vscode),
      env,
      mounts,
      kwemuWasm: bundle.kwemuModule || bundle.kwemu || null,
      stdin: options.stdin,
      stdout: options.stdout,
      stderr: options.stderr,
      terminalSize: options.terminalSize,
      terminalHandles: options.terminalHandles,
      ptyAddon: require(addonPath)
    });
    return { host, wasm: bundle.brain };
  }

  function configureNodeTerminalImports(host, getDimensions, setDimensions) {
    const defaultIsatty = host.env.fd_isatty;
    const defaultGetSize = host.env.tty_get_size;
    const defaultSetSize = host.env.tty_set_size;
    const defaultSetMode = host.env.tty_set_mode;
    host.env.process_exit = (code, reqPtr) => {
      if (Number(reqPtr) !== 0) return 52; // ERROR_UNSUPPORTED
      host.exitGuest(code);
      return 0;
    };
    host.env.fd_isatty = (fd) =>
      Number(fd) >= 0 && Number(fd) <= 2 ? 1 : defaultIsatty(fd);
    host.env.tty_get_size = (handle) => {
      if (Number(handle) >= 0 && Number(handle) <= 2) {
        const size = getDimensions();
        return (size.cols << 16) | size.rows;
      }
      return defaultGetSize(handle);
    };
    host.env.tty_set_size = (handle, cols, rows) => {
      if (Number(handle) >= 0 && Number(handle) <= 2) {
        setDimensions(cols, rows);
        return 0;
      }
      return defaultSetSize(handle, cols, rows);
    };
    host.env.tty_set_mode = (handle, mode) => {
      if (BigInt(handle) >= 0n && BigInt(handle) <= 2n) return;
      return defaultSetMode(handle, mode);
    };
  }

  function registerNodeEditorBridge(vscode, cwd) {
    const path = require('node:path');
    globalThis.__kabibiOpenInVSCode = async (guestPath) => {
      try {
        let target = String(guestPath).replace(/\\/g, '/');
        if (/^\/[A-Za-z]:\//.test(target)) target = target.slice(1);
        if (!path.isAbsolute(target)) target = path.resolve(cwd, target);
        const document = await vscode.workspace.openTextDocument(vscode.Uri.file(target));
        await vscode.window.showTextDocument(document, { preview: false });
        return 'ok';
      } catch (err) {
        return String(err && err.message ? err.message : err);
      }
    };
  }

  function registerBrowserEditorBridge(vscode, vfs) {
    globalThis.__kabibiOpenInVSCode = async (guestPath) => {
      try {
        const resolved = vfs.resolveMount(guestPath);
        if (resolved.kind !== 'vscode' || !resolved.uri) return 'not-in-workspace';
        const document = await vscode.workspace.openTextDocument(resolved.uri);
        await vscode.window.showTextDocument(document, { preview: false });
        return 'ok';
      } catch (err) {
        return String(err && err.message ? err.message : err);
      }
    };
  }

  async function createNodeTerminalHost(vscode, context, emitBytes, onExit, cols, rows, args) {
    const { PassThrough, Writable } = require('node:stream');
    const input = new PassThrough();
    const output = new Writable({
      write(chunk, _encoding, callback) {
        try {
          emitBytes(Buffer.from(chunk));
          callback();
        } catch (err) {
          callback(err);
        }
      }
    });
    let terminalCols = cols;
    let terminalRows = rows;
    const runtime = await createNodeWashmhost(vscode, context, {
      args,
      stdin: input,
      stdout: output,
      stderr: output,
      terminalSize: { cols, rows },
      terminalHandles: [0n, 1n, 2n]
    });
    registerNodeEditorBridge(vscode, runtime.host.cwd);
    configureNodeTerminalImports(runtime.host, () => ({
      cols: terminalCols,
      rows: terminalRows
    }), (newCols, newRows) => {
      terminalCols = newCols;
      terminalRows = newRows;
    });
    const runPromise = runtime.host.run(runtime.wasm);
    runPromise.then(
      (code) => onExit(typeof code === 'number' ? code : 0),
      (err) => {
        emitBytes(`\r\n[Kabibi host error: ${err.message}]\r\n`);
        onExit(1);
      }
    );
    return {
      pushStdin: (data) => input.write(data),
      triggerSignal: (signum) => runtime.host.signal(signum),
      setTtySize: (newCols, newRows) => {
        terminalCols = newCols;
        terminalRows = newRows;
        runtime.host.resize(newCols, newRows);
      },
      terminate: () => runtime.host.terminate(0)
    };
  }

  async function createBrowserToolBridge(vscode, context, state) {
    const { washmhostExports } = await ensureRuntimeModules(vscode, context.extensionUri);
    const vfs = new VSCodeMountedFS({
      vscode,
      baseFS: new washmhostExports.AsyncIndexedDBFS('KabibiVSCodeToolFS')
    });
    const bundle = await loadCachedKabibiBundle(vscode, context.extensionUri, washmhostExports);
    const webToolchains = getSharedWebToolchains(vscode, context, washmhostExports);
    const consume = consumeProtocolOutput(state);
    const baseEnv = applyEnvLayers({
      TERM: 'xterm-256color',
      COLORTERM: 'truecolor',
      PATH: '/usr/local/bin:/usr/bin:/bin',
      HOME: '/home/user',
      PWD: vfs.hasWorkspace() ? '/workspace' : '/home/user'
    }, webToolchains.envLayers, ':');
    const host = await washmhostExports.washmhost({
      wasm: bundle.brain,
      kwemu: bundle.kwemu || undefined,
      kwemuModule: bundle.kwemuModule || undefined,
      mounts: webToolchains.mounts.slice(),
      fs: vfs,
      cwd: vfs.hasWorkspace() ? '/workspace' : '/home/user',
      args: ['kabibi', '--disable-ai', '--vscode-tool-server'],
      env: baseEnv,
      stdout: consume,
      stderr: (bytes) => console.error('[Kabibi tool server]', bytes),
      onExit: (code) => {
        if (host && typeof host.getFS === 'function') {
          webToolchains.filesystems.delete(host.getFS());
        }
        if (!state.isClosed()) {
          state.setFailure(new Error(`Kabibi tool server exited with code ${code}`));
        }
      }
    });
    if (host && typeof host.getFS === 'function') {
      webToolchains.filesystems.add(host.getFS());
    }
    return {
      state,
      send: (message) => host.pushStdin(`${JSON.stringify(message)}\n`),
      close: () => {
        if (host && typeof host.getFS === 'function') {
          webToolchains.filesystems.delete(host.getFS());
        }
        host.terminate(0);
      }
    };
  }

  async function createNodeToolBridge(vscode, context, state) {
    const { PassThrough, Writable } = require('node:stream');
    const input = new PassThrough();
    const consume = consumeProtocolOutput(state);
    const stdout = new Writable({
      write(chunk, _encoding, callback) {
        consume(chunk);
        callback();
      }
    });
    const stderr = new Writable({
      write(chunk, _encoding, callback) {
        console.error('[Kabibi tool server]', Buffer.from(chunk).toString('utf8').trimEnd());
        callback();
      }
    });
    const runtime = await createNodeWashmhost(vscode, context, {
      args: ['kabibi', '--disable-ai', '--vscode-tool-server'],
      stdin: input,
      stdout,
      stderr
    });
    registerNodeEditorBridge(vscode, runtime.host.cwd);
    const runPromise = runtime.host.run(runtime.wasm);
    runPromise.then(
      (code) => {
        if (!state.isClosed()) {
          state.setFailure(new Error(`Kabibi tool server exited with code ${code}`));
        }
      },
      (err) => state.setFailure(new Error(`Kabibi tool server failed: ${err.message}`))
    );
    return {
      state,
      send: (message) => input.write(`${JSON.stringify(message)}\n`),
      close: async () => {
        runtime.host.terminate(0);
        await runPromise.catch(() => {});
      }
    };
  }

  async function getToolBridge(vscode, context) {
    if (!toolBridgePromise) {
      const state = createProtocolState();
      toolBridgePromise = (async () => {
        const bridge = isNodeExtensionHost(vscode)
          ? await createNodeToolBridge(vscode, context, state)
          : await createBrowserToolBridge(vscode, context, state);
        await state.ready;
        return bridge;
      })().catch((err) => {
        toolBridgePromise = null;
        throw err;
      });
    }
    return toolBridgePromise;
  }

  async function invokeTool(vscode, context, operation, input, token) {
    if (token && token.isCancellationRequested) {
      throw new Error('Kabibi tool invocation cancelled');
    }
    const bridge = await getToolBridge(vscode, context);
    if (bridge.state.isClosed()) {
      throw bridge.state.getFailure() || new Error('Kabibi tool server is closed');
    }
    const requestId = bridge.state.nextID();
    const response = new Promise((resolve, reject) => {
      bridge.state.pending.set(requestId, { resolve, reject });
    });
    const cancellation = token && token.onCancellationRequested(() => {
      try {
        bridge.send({ type: 'cancel', request_id: requestId });
      } catch (err) {
        const pending = bridge.state.pending.get(requestId);
        bridge.state.pending.delete(requestId);
        if (pending) {
          pending.reject(new Error(`Unable to cancel Kabibi tool invocation: ${err.message}`));
        }
      }
    });
    try {
      bridge.send({ type: 'invoke', request_id: requestId, name: operation, arguments: input });
      if (token && token.isCancellationRequested) {
        bridge.send({ type: 'cancel', request_id: requestId });
      }
      const result = await response;
      const text = typeof result === 'string' ? result : JSON.stringify(result);
      return new vscode.LanguageModelToolResult([
        new vscode.LanguageModelTextPart(text)
      ]);
    } catch (err) {
      bridge.state.pending.delete(requestId);
      throw err;
    } finally {
      if (cancellation) cancellation.dispose();
    }
  }

  function registerLanguageModelTools(vscode, context) {
    const registerTool = vscode.lm && (
      vscode.lm.registerTool || vscode.lm.registerLanguageModelTool
    );
    if (typeof registerTool !== 'function') {
      throw new Error('Kabibi requires the VS Code Language Model Tools API');
    }
    for (const definition of TOOL_DEFINITIONS) {
      const tool = {
        prepareInvocation: (options) => {
          const input = options.input || {};
          let message;
          if (definition.operation === 'run') {
            message = `Run this command: ${input.command || '(empty command)'}`;
            if (input.explanation) message += `\n\nReason: ${input.explanation}`;
          } else {
            message = `${definition.operation} for Kabibi background job ${input.id}`;
          }
          return {
            invocationMessage: `Kabibi: ${definition.operation}`,
            confirmationMessages: {
              title: 'Run Kabibi terminal tool?',
              message
            }
          };
        },
        invoke: (options, token) => invokeTool(
          vscode,
          context,
          definition.operation,
          options.input || {},
          token
        )
      };
      context.subscriptions.push(registerTool.call(vscode.lm, definition.name, tool));
    }
  }

  function createKabibiPseudoterminal(vscode, context, options = {}) {
    const writeEmitter = new vscode.EventEmitter();
    const closeEmitter = new vscode.EventEmitter();
    const decoder = new TextDecoder('utf-8');
    let cols = 80;
    let rows = 24;
    let host = null;
    let closed = false;
    const earlyInputQueue = [];
    let resolveReady;
    let rejectReady;
    const readyPromise = new Promise((resolve, reject) => {
      resolveReady = resolve;
      rejectReady = reject;
    });
    const emitBytes = (bytes) => {
      if (closed) return;
      const text = typeof bytes === 'string'
        ? bytes
        : decoder.decode(bytes, { stream: true });
      if (text) writeEmitter.fire(text);
    };
    const finish = (code) => {
      if (closed) return;
      closed = true;
      closeEmitter.fire(code);
      activePseudoterminals.delete(pseudoterminal);
    };
    const pseudoterminal = {
      onDidWrite: writeEmitter.event,
      onDidClose: closeEmitter.event,
      open: async (dimensions) => {
        if (dimensions) {
          if (dimensions.columns > 0) cols = dimensions.columns;
          if (dimensions.rows > 0) rows = dimensions.rows;
        }
        try {
          const { washmhostExports } = await ensureRuntimeModules(vscode, context.extensionUri);
          const args = extensionShellArgs(options);
          if (isNodeExtensionHost(vscode)) {
            host = await createNodeTerminalHost(
              vscode,
              context,
              emitBytes,
              finish,
              cols,
              rows,
              args
            );
          } else {
            const bundle = await loadCachedKabibiBundle(vscode, context.extensionUri, washmhostExports);
            const webToolchains = getSharedWebToolchains(vscode, context, washmhostExports);
            const vfs = options.vfs || new VSCodeMountedFS({
              vscode,
              baseFS: new washmhostExports.AsyncIndexedDBFS('KabibiVSCodeFS')
            });
            registerBrowserEditorBridge(vscode, vfs);
            const cwd = vfs.hasWorkspace() ? '/workspace' : '/home/user';
            const env = applyEnvLayers({
              TERM: 'xterm-256color',
              COLORTERM: 'truecolor',
              PATH: '/usr/local/bin:/usr/bin:/bin',
              HOME: '/home/user',
              PWD: cwd
            }, webToolchains.envLayers, ':');
            host = await washmhostExports.washmhost({
              wasm: bundle.brain,
              kwemu: bundle.kwemu || undefined,
              kwemuModule: bundle.kwemuModule || undefined,
              mounts: webToolchains.mounts.slice(),
              fs: vfs,
              cwd,
              args,
              env,
              stdout: emitBytes,
              stderr: emitBytes,
              getTtySize: () => ({ cols, rows }),
              setTtySize: (newCols, newRows) => {
                cols = newCols;
                rows = newRows;
              },
              onExit: (code) => {
                if (host && typeof host.getFS === 'function') {
                  webToolchains.filesystems.delete(host.getFS());
                }
                finish(code);
              }
            });
            if (host && typeof host.getFS === 'function') {
              webToolchains.filesystems.add(host.getFS());
            }
          }
          while (earlyInputQueue.length > 0) host.pushStdin(earlyInputQueue.shift());
          resolveReady(host);
        } catch (err) {
          emitBytes(`\r\n[Kabibi boot error: ${err.message || err}]\r\n`);
          rejectReady(err);
          finish(1);
        }
      },
      close: () => {
        if (closed) return;
        if (host) {
          try {
            host.triggerSignal(15);
            host.terminate(0);
          } catch (err) {
            console.error('Unable to close Kabibi terminal host:', err);
          }
        }
        finish(0);
      },
      handleInput: (data) => {
        if (closed) return;
        if (host) host.pushStdin(data);
        else earlyInputQueue.push(data);
      },
      setDimensions: (dimensions) => {
        if (!dimensions) return;
        if (dimensions.columns > 0) cols = dimensions.columns;
        if (dimensions.rows > 0) rows = dimensions.rows;
        if (host) {
          if (host.setTtySize) host.setTtySize(cols, rows);
          else {
            host.triggerSignal(27);
            host.triggerSignal(28);
          }
        }
      },
      getHost: () => host,
      waitReady: () => readyPromise
    };
    activePseudoterminals.add(pseudoterminal);
    return pseudoterminal;
  }

  function registerVscodeExtension(moduleExports, injectedVscode) {
    function activate(context) {
      const vscode = injectedVscode || require('vscode');
      if (isNodeExtensionHost(vscode)) {
        developmentVegetablePath = findDevelopmentVegetable(context.extensionUri.fsPath);
      }
      registerLanguageModelTools(vscode, context);
      context.subscriptions.push(
        vscode.commands.registerCommand(OPEN_TERMINAL_CMD, () => {
          const pty = createKabibiPseudoterminal(vscode, context);
          const terminal = vscode.window.createTerminal({ name: TERMINAL_SHORT_NAME, pty });
          terminal.show();
          return { terminal, pty };
        })
      );
      const provider = {
        provideTerminalProfile: () => {
          const pty = createKabibiPseudoterminal(vscode, context);
          return new vscode.TerminalProfile({
            name: TERMINAL_SHORT_NAME,
            pty,
            isTransient: false
          });
        }
      };
      context.subscriptions.push(
        vscode.window.registerTerminalProfileProvider(TERMINAL_PROFILE_ID, provider)
      );
    }

    async function deactivate() {
      for (const pty of [...activePseudoterminals]) pty.close();
      if (toolBridgePromise) {
        try {
          const bridge = await toolBridgePromise;
          await bridge.close();
        } catch (err) {
          console.error('Unable to close Kabibi tool server:', err);
        }
        toolBridgePromise = null;
      }
    }

    Object.assign(moduleExports, {
      registerVscodeExtension,
      activate,
      deactivate,
      createKabibiPseudoterminal,
      extensionShellArgs,
      findDevelopmentVegetable,
      loadCachedKabibiBundle,
      loadCachedKabibiWasm,
      ensureRuntimeModules,
      registerLanguageModelTools,
      readKabibiConfig,
      applyEnvLayers,
      VSCodeMountedFS,
      workspaceFolderEntries
    });
  }

  const exportsObject = {
    registerVscodeExtension,
    createKabibiPseudoterminal,
    extensionShellArgs,
    findDevelopmentVegetable,
    loadCachedKabibiBundle,
    loadCachedKabibiWasm,
    ensureRuntimeModules,
    registerLanguageModelTools,
    readKabibiConfig,
    applyEnvLayers,
    VSCodeMountedFS,
    normalizePath,
    workspaceFolderEntries,
    configureNodeTerminalImports
  };
  if (typeof module !== 'undefined' && module.exports) {
    registerVscodeExtension(module.exports);
  }
  if (typeof globalThis !== 'undefined') {
    globalThis.KabibiVSCodeExtension = exportsObject;
  }
})();
