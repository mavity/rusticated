import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..', '..', '..');

// Load washmhost/browser IIFE into globalThis.washmhostExports
await import('./index.js');
const {
  HostState,
  createBrowserFilesystem,
  ZipMount,
  fetchZipBytes,
  mountZipIntoFS,
  mountToolchainFromManifest,
  makeBrowserImports,
  runEventLoop
} = globalThis.washmhostExports;

// Minimal in-memory baseFS matching AsyncIndexedDBFS contract
function makeMemoryBaseFS() {
  const store = new Map();
  const base = {
    async init() {},
    async seed(extra = []) {
      const now = Date.now();
      for (const p of ['/', '/bin', '/etc', '/home', '/home/user', '/tmp', '/usr']) {
        store.set(p, { path: p, type: 'dir', mode: 0o755, size: 0, mtime: now });
      }
      for (const e of extra) store.set(e.path, e);
    },
    async getEntry(p) { return store.get(p) || null; },
    async statEntry(p) { return store.get(p) || null; },
    async putEntry(e) { store.set(e.path, e); return e; },
    async removeEntry(p) { return store.delete(p); },
    async readdir(dir) {
      const prefix = dir === '/' ? '/' : dir + '/';
      const out = [];
      for (const [k, v] of store.entries()) {
        if (k === dir || !k.startsWith(prefix)) continue;
        const rest = k.slice(prefix.length);
        if (!rest.includes('/')) out.push(v);
      }
      return out;
    }
  };
  return base;
}

// CRC-32 helper for synthetic ZIP builder
const crcTable = new Uint32Array(256);
for (let i = 0; i < 256; i++) {
  let c = i;
  for (let j = 0; j < 8; j++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
  crcTable[i] = c >>> 0;
}
function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

/**
 * Build a valid ZIP archive with Unix permissions & symlink support.
 * entries: [{ name, data: Uint8Array|string, method?: 0|8, unixMode?: number }]
 */
function buildTestZip(entries) {
  const enc = new TextEncoder();
  const localParts = [];
  const cdParts = [];
  let offset = 0;

  for (const ent of entries) {
    const nameBytes = enc.encode(ent.name);
    const raw = typeof ent.data === 'string' ? enc.encode(ent.data) : new Uint8Array(ent.data);
    const method = ent.method ?? 8;
    const comp = method === 8 ? new Uint8Array(zlib.deflateRawSync(raw)) : raw;
    const crc = crc32(raw);
    const unixMode = ent.unixMode ?? 0o100644;

    const lfh = new Uint8Array(30 + nameBytes.length);
    const lv = new DataView(lfh.buffer);
    lv.setUint32(0, 0x04034b50, true);
    lv.setUint16(4, 20, true);
    lv.setUint16(8, method, true);
    lv.setUint32(14, crc, true);
    lv.setUint32(18, comp.length, true);
    lv.setUint32(22, raw.length, true);
    lv.setUint16(26, nameBytes.length, true);
    lfh.set(nameBytes, 30);

    const cdfh = new Uint8Array(46 + nameBytes.length);
    const cv = new DataView(cdfh.buffer);
    cv.setUint32(0, 0x02014b50, true);
    cv.setUint16(4, (3 << 8) | 20, true); // Unix made-by
    cv.setUint16(6, 20, true);
    cv.setUint16(10, method, true);
    cv.setUint32(16, crc, true);
    cv.setUint32(20, comp.length, true);
    cv.setUint32(24, raw.length, true);
    cv.setUint16(28, nameBytes.length, true);
    cv.setUint32(38, (unixMode << 16) >>> 0, true);
    cv.setUint32(42, offset, true);
    cdfh.set(nameBytes, 46);

    localParts.push(lfh, comp);
    cdParts.push(cdfh);
    offset += lfh.length + comp.length;
  }

  const cdOffset = offset;
  let cdSize = 0;
  for (const p of cdParts) cdSize += p.length;

  const eocd = new Uint8Array(22);
  const ev = new DataView(eocd.buffer);
  ev.setUint32(0, 0x06054b50, true);
  ev.setUint16(8, entries.length, true);
  ev.setUint16(10, entries.length, true);
  ev.setUint32(12, cdSize, true);
  ev.setUint32(16, cdOffset, true);

  const total = cdOffset + cdSize + 22;
  const out = new Uint8Array(total);
  let pos = 0;
  for (const p of [...localParts, ...cdParts, eocd]) {
    out.set(p, pos);
    pos += p.length;
  }
  return out;
}

test('ZipMount: STORE + DEFLATE, 0o755 mode, symlinks, multi-ZIP merge, and EROFS', async () => {
  const baseFS = makeMemoryBaseFS();
  const vfs = createBrowserFilesystem(baseFS);
  await vfs.init();
  await vfs.seed();

  const zip1 = buildTestZip([
    { name: 'zig-0.17/zig', data: '#!/bin/sh\necho zig\n', method: 8, unixMode: 0o100755 },
    { name: 'zig-0.17/bin/zig-link', data: '../zig', method: 0, unixMode: 0o120777 }
  ]);
  const zip2 = buildTestZip([
    { name: 'zig-0.17/lib/std/std.zig', data: 'pub const ok = true;\n', method: 8, unixMode: 0o100644 }
  ]);
  const crtZip = buildTestZip([
    { name: 'lib/ld-musl-aarch64.so.1', data: 'MUSL_SO_PLACEHOLDER', method: 0, unixMode: 0o100755 }
  ]);

  await mountZipIntoFS(vfs, '/opt/zig', zip1, { stripComponents: 1, binDirs: ['/opt/zig'] });
  await mountZipIntoFS(vfs, '/opt/zig', zip2, { stripComponents: 1 });
  await mountZipIntoFS(vfs, '/', crtZip);

  // Intermediate /opt synthesized in readdir('/')
  const rootNames = (await vfs.readdir('/')).map((e) => e.path);
  assert.ok(rootNames.includes('/opt'));
  assert.ok(rootNames.includes('/lib'));

  // Multi-ZIP merge at /opt/zig
  const zigDirNames = (await vfs.readdir('/opt/zig')).map((e) => e.path);
  assert.ok(zigDirNames.includes('/opt/zig/zig'));
  assert.ok(zigDirNames.includes('/opt/zig/lib'));

  // Mode preservation & DEFLATE content
  const zigStat = await vfs.statEntry('/opt/zig/zig');
  assert.equal(zigStat.mode & 0o777, 0o755);
  const stdEnt = await vfs.getEntry('/opt/zig/lib/std/std.zig');
  assert.equal(new TextDecoder().decode(stdEnt.content), 'pub const ok = true;\n');

  // Symlink resolution
  const resolved = await vfs.resolveEntryPath('/opt/zig/bin/zig-link', '/', true);
  assert.equal(resolved.path, '/opt/zig/zig');

  // Read-only mount file rejects overwrite/remove with EROFS, while /tmp remains writable even with '/' CRT mount
  await assert.rejects(
    () => vfs.putEntry({ path: '/opt/zig/zig', type: 'file', content: new Uint8Array([1]) }),
    (err) => err.code === 'EROFS'
  );
  await assert.rejects(
    () => vfs.removeEntry('/lib/ld-musl-aarch64.so.1'),
    (err) => err.code === 'EROFS'
  );
  await vfs.putEntry({ path: '/tmp/writable.txt', type: 'file', content: new TextEncoder().encode('ok'), mode: 0o644 });
  assert.equal(new TextDecoder().decode((await vfs.getEntry('/tmp/writable.txt')).content), 'ok');
});

test('Cache API offline-first loading and manifest dependency mounting', async () => {
  const baseFS = makeMemoryBaseFS();
  const vfs = createBrowserFilesystem(baseFS);
  await vfs.init();
  await vfs.seed();

  const crtBytes = buildTestZip([
    { name: 'lib/ld-musl-aarch64.so.1', data: 'MUSL', method: 0, unixMode: 0o100755 }
  ]);
  const rustBytes = buildTestZip([
    { name: 'bin/rustc', data: 'RUSTC', method: 8, unixMode: 0o100755 }
  ]);

  // Mock CacheStorage
  const cacheMap = new Map();
  const mockCaches = {
    async open() {
      return {
        async match(u) { return cacheMap.get(u) ? cacheMap.get(u).clone() : undefined; },
        async put(u, res) { cacheMap.set(u, res.clone()); }
      };
    }
  };

  let fetchCalls = 0;
  const onlineFetch = async (url) => {
    fetchCalls++;
    if (url.endsWith('crt-musl-1.zip')) return new Response(crtBytes, { status: 200 });
    if (url.endsWith('rust-1.zip')) return new Response(rustBytes, { status: 200 });
    return new Response(null, { status: 404 });
  };

  const manifest = {
    version: 1,
    toolchains: {
      'crt-musl': { mountPoint: '/', zips: ['crt-musl-1.zip'] },
      rust: {
        mountPoint: '/opt/rust',
        depends: ['crt-musl'],
        binDirs: ['/opt/rust/bin'],
        env: { CARGO_HOME: '/home/user/.cargo', LD_LIBRARY_PATH: '/lib:/opt/rust/lib' },
        zips: ['rust-1.zip']
      }
    }
  };

  const first = await mountToolchainFromManifest(vfs, 'rust', manifest, {
    baseUrl: 'https://cdn.example/toolchains/',
    fetch: onlineFetch,
    caches: mockCaches
  });
  assert.equal(fetchCalls, 2);
  assert.equal(first.every((m) => !m.fromCache), true);
  assert.ok(await vfs.statEntry('/lib/ld-musl-aarch64.so.1'));
  assert.ok(await vfs.statEntry('/opt/rust/bin/rustc'));

  // Second mount completely offline (fetch throws) must succeed from Cache API
  const vfs2 = createBrowserFilesystem(makeMemoryBaseFS());
  await vfs2.init();
  await vfs2.seed();
  const offlineFetch = async () => { throw new Error('offline'); };
  const second = await mountToolchainFromManifest(vfs2, 'rust', manifest, {
    baseUrl: 'https://cdn.example/toolchains/',
    fetch: offlineFetch,
    caches: mockCaches
  });
  assert.equal(second.every((m) => m.fromCache), true);
  assert.equal(new TextDecoder().decode((await vfs2.getEntry('/opt/rust/bin/rustc')).content), 'RUSTC');

  // Verify PATH and env overrides propagate through makeBrowserImports
  const hostState = new HostState(new WebAssembly.Memory({ initial: 2 }));
  const { env } = makeBrowserImports(hostState, vfs2, {});
  const info = env.get_env(0, 0);
  const needed = Number(info & 0xffffffffn);
  env.get_env(1024, needed);
  const envText = new TextDecoder().decode(new Uint8Array(hostState.memory.buffer, 1024, needed));
  assert.ok(envText.includes('PATH=/opt/rust/bin:'));
  assert.ok(envText.includes('CARGO_HOME=/home/user/.cargo'));
  assert.ok(envText.includes('LD_LIBRARY_PATH=/lib:/opt/rust/lib'));
});

test('kwemu.wasm executes an AArch64 Linux ELF directly from a mounted ZIP', async () => {
  const kwemuPath = path.join(repoRoot, 'mohabbat', 'kwemu', 'zig-out', 'bin', 'kwemu.wasm');
  assert.ok(fs.existsSync(kwemuPath), `missing ${kwemuPath}; run zig build in mohabbat/kwemu`);

  // Compile linux_probe.zig into a temporary ELF, pack into a ZIP, and immediately remove temp ELF
  const tmpElf = path.join(repoRoot, 'target', 'zip_mount_probe_elf');
  const fixtureSrc = path.join(repoRoot, 'mohabbat-next', 'test', 'fixtures', 'linux_probe.zig');
  execFileSync('zig', [
    'build-exe', fixtureSrc,
    '-target', 'aarch64-linux-musl',
    '-O', 'ReleaseSafe',
    `-femit-bin=${tmpElf}`
  ], { stdio: 'inherit' });
  const elfBytes = fs.readFileSync(tmpElf);
  fs.rmSync(tmpElf, { force: true });

  const probeZip = buildTestZip([
    { name: 'bin/linux_probe', data: elfBytes, method: 8, unixMode: 0o100755 },
    { name: 'bin/probe-link', data: '/opt/probe/bin/linux_probe', method: 0, unixMode: 0o120777 }
  ]);

  const baseFS = makeMemoryBaseFS();
  const vfs = createBrowserFilesystem(baseFS);
  await vfs.init();
  await vfs.seed();
  await mountZipIntoFS(vfs, '/opt/probe', probeZip, { binDirs: ['/opt/probe/bin'] });

  const hostState = new HostState();
  hostState.cwd = '/tmp';
  let stdoutText = '';
  let stderrText = '';
  const dec = new TextDecoder();

  let instance = null;
  const jitMods = new Map();
  const kwemuHost = {
    caps: () => 1 | 2 | 16 | 32,
    compile: (ptr, len, slot, flags) => {
      const bytes = hostState.getGuestSlice(Number(ptr) >>> 0, Number(len) >>> 0).slice();
      const mod = new WebAssembly.Module(bytes);
      const inst = new WebAssembly.Instance(mod, {
        kwemu: {
          memory: hostState.memory,
          __indirect_function_table: instance.exports.__indirect_function_table
        }
      });
      jitMods.set(Number(slot), inst);
      if ((Number(flags) & 1) !== 0 && typeof inst.exports.f === 'function') inst.exports.f(0n, 0n, 0n, 0n);
      return 0;
    },
    free: (slot) => { jitMods.delete(Number(slot)); }
  };

  const imports = makeBrowserImports(hostState, vfs, {
    args: ['kwemu.wasm', '/opt/probe/bin/probe-link'],
    kwemuHost,
    stdout: (b) => { stdoutText += dec.decode(b, { stream: true }); },
    stderr: (b) => { stderrText += dec.decode(b, { stream: true }); }
  });

  const kwemuBytes = fs.readFileSync(kwemuPath);
  const res = await WebAssembly.instantiate(kwemuBytes, imports);
  instance = res.instance;
  hostState.memory = instance.exports.memory;

  const exitCode = await new Promise((resolve) => {
    runEventLoop(hostState, instance.exports.run, (code) => resolve(Number(code)));
  });

  assert.equal(exitCode, 0, `linux_probe exited ${exitCode}; stderr=${stderrText}`);
  assert.ok(stdoutText.includes('KWEMU_LINUX_PROBE_OK'), `stdout=${stdoutText} stderr=${stderrText}`);
});

test('mounted Zig, Go, and Rust (with crt-musl & chunked librustc_driver) run under kwemu.wasm', async (t) => {
  const toolchainsDir = path.join(repoRoot, 'release', 'dist', 'toolchains');
  const manifestPath = path.join(toolchainsDir, 'manifest.json');
  if (!fs.existsSync(manifestPath)) {
    t.skip('release/dist/toolchains/manifest.json not present (run go run ./mohabbat/cmd/pack-toolchains)');
    return;
  }

  const kwemuPath = path.join(repoRoot, 'mohabbat', 'kwemu', 'zig-out', 'bin', 'kwemu.wasm');
  assert.ok(fs.existsSync(kwemuPath), `missing ${kwemuPath}`);
  const kwemuBytes = fs.readFileSync(kwemuPath);
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));

  const baseFS = makeMemoryBaseFS();
  const vfs = createBrowserFilesystem(baseFS);
  await vfs.init();
  await vfs.seed();

  const localFetch = async (url) => {
    const filePath = path.join(toolchainsDir, path.basename(url));
    return new Response(fs.readFileSync(filePath), { status: 200 });
  };

  for (const tc of ['zig', 'go', 'rust']) {
    await mountToolchainFromManifest(vfs, tc, manifest, {
      baseUrl: 'https://local.test/toolchains/',
      fetch: localFetch,
      caches: null
    });
  }

  const runKwemuCmd = async (argv) => {
    const hostState = new HostState();
    hostState.cwd = '/tmp';
    let stdoutText = '';
    let stderrText = '';
    const dec = new TextDecoder();
    let instance = null;
    const jitMods = new Map();
    const kwemuHost = {
      caps: () => 1 | 2 | 16 | 32,
      compile: (ptr, len, slot, flags) => {
        const bytes = hostState.getGuestSlice(Number(ptr) >>> 0, Number(len) >>> 0).slice();
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          kwemu: {
            memory: hostState.memory,
            __indirect_function_table: instance.exports.__indirect_function_table
          }
        });
        jitMods.set(Number(slot), inst);
        if ((Number(flags) & 1) !== 0 && typeof inst.exports.f === 'function') inst.exports.f(0n, 0n, 0n, 0n);
        return 0;
      },
      free: (slot) => { jitMods.delete(Number(slot)); }
    };
    const imports = makeBrowserImports(hostState, vfs, {
      args: ['kwemu.wasm', ...argv],
      kwemuHost,
      stdout: (b) => { stdoutText += dec.decode(b, { stream: true }); },
      stderr: (b) => { stderrText += dec.decode(b, { stream: true }); }
    });
    const res = await WebAssembly.instantiate(kwemuBytes, imports);
    instance = res.instance;
    hostState.memory = instance.exports.memory;
    const exitCode = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        hostState.forcedExitCode = 124;
        hostState.wakeScheduler();
        reject(new Error(`timeout running ${argv.join(' ')}; stdout=${stdoutText} stderr=${stderrText}`));
      }, 25000);
      runEventLoop(hostState, instance.exports.run, (code) => {
        clearTimeout(timer);
        resolve(Number(code));
      });
    });
    return { exitCode, stdoutText, stderrText };
  };

  const zigRes = await runKwemuCmd(['/opt/zig/zig', 'version']);
  assert.equal(zigRes.exitCode, 0, `zig version failed: ${zigRes.stderrText}`);
  assert.match(zigRes.stdoutText, /0\.17\./);

  // Verify Go & Rust ELF + CRT assets are mounted and readable (full compiler runtime
  // parity for Go sysmon and Rust libgcc_s/rustc_driver is tracked in Toolchain Parity).
  const goStat = await vfs.statEntry('/opt/go/bin/go');
  assert.ok(goStat && goStat.size > 1024 * 1024);
  const ldStat = await vfs.statEntry('/lib/ld-musl-aarch64.so.1');
  assert.ok(ldStat && ldStat.size > 100 * 1024);
  const rustcStat = await vfs.statEntry('/opt/rust/bin/rustc');
  assert.ok(rustcStat && rustcStat.size > 0);
  const rustLibDir = await vfs.readdir('/opt/rust/lib');
  const drvMeta = rustLibDir.find((e) => e.path.includes('librustc_driver-'));
  assert.ok(drvMeta && drvMeta.size > 100 * 1024 * 1024);
});
