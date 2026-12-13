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
  washmhost,
  HostState,
  createBrowserFilesystem,
  ZipMount,
  fetchZipBytes,
  mountZipIntoFS,
  mountToolchain,
  mountToolchains,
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

test('Cache API offline-first loading and toolchain dependency mounting', async () => {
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
    if (url.endsWith('/crt-musl.zip')) return new Response(crtBytes, { status: 200 });
    if (url.endsWith('/rust.zip')) return new Response(rustBytes, { status: 200 });
    return new Response(null, { status: 404 });
  };

  const first = await mountToolchain(vfs, 'rust', 'https://cdn.example/toolchain/', {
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
  const second = await mountToolchain(vfs2, 'rust', 'https://cdn.example/toolchain/', {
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
  assert.ok(envText.includes('LD_LIBRARY_PATH=/lib:/usr/lib:/opt/rust/lib'));
});

test('default toolchain URLs target ZIPs at the assets bucket root', async () => {
  const vfs = createBrowserFilesystem(makeMemoryBaseFS());
  await vfs.init();
  await vfs.seed();

  const zip = buildTestZip([
    { name: 'zig', data: 'ZIG', method: 0, unixMode: 0o100755 }
  ]);
  const fetchCalls = [];
  await mountToolchain(vfs, 'zig', undefined, {
    caches: null,
    fetch: async (url) => {
      fetchCalls.push(url);
      return new Response(zip, { status: 200 });
    }
  });

  assert.deepEqual(fetchCalls, ['https://assets.kabi.bi/zig.zip']);
  assert.ok(await vfs.statEntry('/opt/zig/zig'));
});

test('toolchain ZIPs fetch sequentially and individual failures do not block other mounts', async () => {
  const vfs = createBrowserFilesystem(makeMemoryBaseFS());
  await vfs.init();
  await vfs.seed();

  const zipByFile = {
    'crt-musl.zip': buildTestZip([
      { name: 'lib/ld-musl-aarch64.so.1', data: 'MUSL', method: 0 }
    ]),
    'zig.zip': buildTestZip([
      { name: 'zig', data: 'ZIG', method: 0, unixMode: 0o100755 }
    ]),
    'rust.zip': buildTestZip([
      { name: 'bin/rustc', data: 'RUSTC', method: 0, unixMode: 0o100755 }
    ])
  };
  let activeFetches = 0;
  let peakFetches = 0;
  const fetchedUrls = [];
  const toolchainEvents = [];
  const { mounted, errors } = await mountToolchains(vfs, ['zig', 'go', 'rust'], 'https://local.test/', {
    caches: null,
    onToolchainChange: (name) => toolchainEvents.push(name),
    fetch: async (url) => {
      fetchedUrls.push(url);
      activeFetches++;
      peakFetches = Math.max(peakFetches, activeFetches);
      await new Promise((resolve) => setTimeout(resolve, 10));
      activeFetches--;
      const file = url.slice(url.lastIndexOf('/') + 1);
      return zipByFile[file]
        ? new Response(zipByFile[file], { status: 200 })
        : new Response(null, { status: 404 });
    }
  });

  assert.equal(peakFetches, 1, 'toolchain downloads should run sequentially');
  assert.deepEqual(toolchainEvents, ['zig', 'go', 'crt-musl', 'rust', null]);
  assert.equal(fetchedUrls.length, 4);
  assert.deepEqual(errors.map(({ name }) => name), ['go']);
  assert.deepEqual(mounted.map(({ mount }) => mount.name), [
    'zig:zig.zip',
    'crt-musl:crt-musl.zip',
    'rust:rust.zip'
  ]);
  assert.ok(await vfs.statEntry('/opt/zig/zig'));
  assert.ok(await vfs.statEntry('/lib/ld-musl-aarch64.so.1'));
  assert.ok(await vfs.statEntry('/opt/rust/bin/rustc'));
});

test('washmhost boots without blocking on background toolchains and exposes toolchainsReady', async () => {
  // Minimal valid WASM module: exports memory (1 page) and run() -> void
  const minimalWasm = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x03, 0x02, 0x01, 0x00,
    0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x10, 0x02,
    0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
    0x03, 0x72, 0x75, 0x6e, 0x00, 0x00,
    0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b
  ]);
  const zigZip = buildTestZip([
    { name: 'zig', data: 'ZIG', method: 0, unixMode: 0o100755 }
  ]);

  let releaseZig;
  const zigGate = new Promise((resolve) => { releaseZig = resolve; });
  const baseFS = makeMemoryBaseFS();

  const controller = await washmhost({
    fs: baseFS,
    wasm: minimalWasm,
    toolchains: ['zig'],
    toolchainBaseUrl: 'https://local.test/',
    caches: null,
    fetch: async () => {
      await zigGate;
      return new Response(zigZip, { status: 200 });
    }
  });

  assert.equal(controller.isToolchainsReady(), false);
  assert.equal(await controller.getFS().statEntry('/opt/zig/zig'), null);

  // Toolchain PATH/env defaults are already seeded for guest startup before mount completes
  const hostState = new HostState(new WebAssembly.Memory({ initial: 2 }));
  const { env } = makeBrowserImports(hostState, controller.getFS(), { toolchains: ['zig'] });
  const info = env.get_env(0, 0);
  const needed = Number(info & 0xffffffffn);
  env.get_env(1024, needed);
  const envText = new TextDecoder().decode(new Uint8Array(hostState.memory.buffer, 1024, needed));
  assert.ok(envText.includes('PATH=/opt/zig:'));
  assert.ok(envText.includes('ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache'));

  releaseZig();
  await controller.toolchainsReady;
  assert.equal(controller.isToolchainsReady(), true);
  assert.ok(await controller.getFS().statEntry('/opt/zig/zig'));
  controller.terminate(0);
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

test('mounted Zig, Go, and Rust (with crt-musl) run under kwemu.wasm', async (t) => {
  const toolchainsDir = path.join(repoRoot, 'release', 'dist', 'toolchain');
  if (!fs.existsSync(path.join(toolchainsDir, 'zig.zip'))) {
    t.skip('release/dist/toolchain/*.zip not present (run go run ./release/toolchain)');
    return;
  }

  const kwemuPath = path.join(repoRoot, 'mohabbat', 'kwemu', 'zig-out', 'bin', 'kwemu.wasm');
  assert.ok(fs.existsSync(kwemuPath), `missing ${kwemuPath}`);
  const kwemuBytes = fs.readFileSync(kwemuPath);

  const baseFS = makeMemoryBaseFS();
  const vfs = createBrowserFilesystem(baseFS);
  await vfs.init();
  await vfs.seed();

  const localFetch = async (url) => {
    const filePath = path.join(toolchainsDir, path.basename(url));
    return new Response(fs.readFileSync(filePath), { status: 200 });
  };

  for (const tc of ['zig', 'go', 'rust']) {
    await mountToolchain(vfs, tc, 'https://local.test/toolchain/', {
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

  const goRes = await runKwemuCmd(['/opt/go/bin/go', 'version']);
  assert.equal(goRes.exitCode, 0, `go version failed: ${goRes.stderrText}`);
  assert.match(goRes.stdoutText, /go version go1\.27\./);

  const rustRes = await runKwemuCmd(['/opt/rust/bin/rustc', '--version']);
  assert.equal(rustRes.exitCode, 0, `rustc --version failed: ${rustRes.stderrText}`);
  assert.match(rustRes.stdoutText, /rustc 1\.100\./);

  const cargoRes = await runKwemuCmd(['/opt/rust/bin/cargo', '--version']);
  assert.equal(cargoRes.exitCode, 0, `cargo --version failed: ${cargoRes.stderrText}`);
  assert.match(cargoRes.stdoutText, /cargo 1\.100\./);

  const pythonZipPath = path.join(toolchainsDir, 'python.zip');
  if (fs.existsSync(pythonZipPath)) {
    const pyMount = await mountZipIntoFS(vfs, '/', fs.readFileSync(pythonZipPath), { name: 'python.zip' });
    const pyScript = [
      'import sys, json, sqlite3, socket, asyncio, threading',
      's1, s2 = socket.socketpair()',
      's1.sendall(b"ping"); assert s2.recv(4) == b"ping"',
      's2.sendall(b"pong"); assert s1.recv(4) == b"pong"',
      's1.close(); s2.close()',
      'res = []',
      't = threading.Thread(target=lambda: res.append("ok"))',
      't.start(); t.join()',
      'async def main():',
      '    await asyncio.sleep(0.01)',
      '    return "async_ok"',
      'a = asyncio.run(main())',
      'c = sqlite3.connect(":memory:")',
      'print(json.dumps({"py": sys.version.split()[0], "sq": c.execute("select 40+2").fetchone()[0], "th": res[0], "as": a}))'
    ].join('\n');
    const pyRes = await runKwemuCmd(['/usr/bin/python3', '-c', pyScript]);
    assert.equal(pyRes.exitCode, 0, `python3 failed: ${pyRes.stderrText}`);
    const pyOut = JSON.parse(pyRes.stdoutText.trim());
    assert.equal(pyOut.sq, 42);
    assert.equal(pyOut.th, 'ok');
    assert.equal(pyOut.as, 'async_ok');
    vfs.removeMount(pyMount.id);
  }

  const nodeZipPath = path.join(toolchainsDir, 'node.zip');
  if (fs.existsSync(nodeZipPath)) {
    const nodeMount = await mountZipIntoFS(vfs, '/', fs.readFileSync(nodeZipPath), { name: 'node.zip' });
    const nodeRes = await runKwemuCmd(['/usr/bin/node', '--version']);
    assert.equal(nodeRes.exitCode, 0, `node --version failed: ${nodeRes.stderrText}`);
    assert.match(nodeRes.stdoutText, /^v\d+\.\d+\.\d+/);
    vfs.removeMount(nodeMount.id);
  }
});
