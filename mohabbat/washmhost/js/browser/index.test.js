import { test } from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import fs from 'node:fs';
import path from 'node:path';

const washmhostSource = fs.readFileSync(new URL('./index.js', import.meta.url), 'utf8');
const browserHostContext = vm.createContext({
  AbortController: globalThis.AbortController,
  ArrayBuffer,
  Blob: globalThis.Blob,
  DataView,
  fetch: globalThis.fetch,
  indexedDB: globalThis.indexedDB,
  IDBKeyRange: globalThis.IDBKeyRange,
  Map,
  Promise,
  Response: globalThis.Response,
  setTimeout,
  clearTimeout,
  TextDecoder,
  TextEncoder,
  Uint8Array,
  WebAssembly,
  console
});
vm.runInContext(washmhostSource, browserHostContext, { filename: 'washmhost-browser.js' });

const {
  washmhost,
  loadVegetable,
  normalizeVegetableCandidates,
  getActiveHost,
  HostState,
  AsyncIndexedDBFS,
  resolvePath,
  marshalStat,
  STAT_KIND_FILE,
  STAT_KIND_DIR,
  STAT_KIND_SYMLINK,
  FLAG_COMPLETED,
  READ_FLAG_POSITIONAL,
  wasiSuccess,
  wasiEFBIG,
  wasiENOENT,
  wasiENOTSUP,
  wasiELOOP,
  wasiECANCELED,
  wasiEBADF,
  wasiE2BIG,
  wasiEINVAL,
  wasiEPIPE,
  wasiENOTTY,
  wasiERANGE,
  runEventLoop,
  unpackVegetable,
} = browserHostContext.washmhostExports;

test('Path resolution normalizes relative, root and parent segments', () => {
  assert.equal(resolvePath('/home/user', 'file.txt'), '/home/user/file.txt');
  assert.equal(resolvePath('/home/user', '../etc/hosts'), '/home/etc/hosts');
  assert.equal(resolvePath('/home/user', '/var/log/syslog'), '/var/log/syslog');
  assert.equal(resolvePath('/home/user', '../../../etc/passwd'), '/etc/passwd');
  assert.equal(resolvePath('/', '..'), '/');
});

test('Path resolution preserves leading and trailing whitespace', () => {
  assert.equal(resolvePath('/home/user', ' name '), '/home/user/ name ');
});

test('Browser host script exposes only its documented API', () => {
  assert.ok(browserHostContext.washmhostExports);
  assert.equal(vm.runInContext('typeof HostState', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof resolvePath', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof washmhost', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof evalOverflow', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof __rustica_overflow', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof __rustica_take_overflow', browserHostContext), 'undefined');
  assert.equal(vm.runInContext('typeof WashmhostBrowserMountFS', browserHostContext), 'undefined');
});

test('Overlapped struct marshalling and completion flags', () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = new HostState(mem);

  const ovPtr = 32;
  const opId = host.registerOp(ovPtr);
  assert.equal(host.hasPending(), true);
  assert.equal(host.isOpActive(ovPtr, opId), true);

  host.completeOp(ovPtr, opId, 0, 0, 128);
  assert.equal(host.hasPending(), false);

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovPtr, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovPtr + 4, true), 0); // errorCode = 0
  assert.equal(view.getBigUint64(ovPtr + 8, true), 0n);
  assert.equal(view.getBigUint64(ovPtr + 16, true), 128n); // resultExt = 128
});

test('AbiStat encodes the 112-byte Rusticated stat descriptor', () => {
  const enc = new TextEncoder();
  const content = enc.encode('hello rustica');
  const fileStat = marshalStat({
    type: 'file',
    size: content.length,
    mode: 0o644,
    atimeNs: 1690000000000000000n,
    mtimeNs: 1700000000000000000n
  });

  assert.equal(fileStat.length, 112);
  const view = new DataView(fileStat.buffer);
  assert.equal(view.getUint32(0, true), STAT_KIND_FILE);
  assert.equal(view.getUint32(4, true), 0o100644); // file mode
  assert.equal(view.getBigUint64(16, true), BigInt(content.length));
  assert.equal(view.getBigInt64(24, true), 1700000000000000000n);
  assert.equal(view.getBigInt64(32, true), 1690000000000000000n);

  const dirStat = marshalStat({
    type: 'dir',
    mode: 0o755,
    mtime: 1700000000000
  });
  const dirView = new DataView(dirStat.buffer);
  assert.equal(dirView.getUint32(0, true), STAT_KIND_DIR);
  assert.equal(dirView.getUint32(4, true), 0o040755); // dir mode
  assert.equal(dirView.getBigInt64(24, true), 1700000000000000000n);
  assert.equal(dirView.getBigInt64(32, true), 1700000000000000000n);

  const symlinkStat = marshalStat({ type: 'symlink', mtime: 1700000000000 });
  assert.equal(new DataView(symlinkStat.buffer).getUint32(0, true), STAT_KIND_SYMLINK);
});

test('Async filesystem storage operations and seed tree', async () => {
  const fs = new AsyncIndexedDBFS();
  await fs.init();
  await fs.seed();

  // Root directory exists
  const root = await fs.getEntry('/');
  assert.ok(root);
  assert.equal(root.type, 'dir');

  // Seeded /etc/hosts exists
  const hosts = await fs.getEntry('/etc/hosts');
  assert.ok(hosts);
  assert.equal(hosts.type, 'file');
  assert.ok(hosts.content.length > 0);

  // Write new file
  const enc = new TextEncoder();
  const testData = enc.encode('browser wasm test content');
  await fs.putEntry({
    path: '/tmp/test.txt',
    type: 'file',
    content: testData,
    size: testData.length,
    mode: 0o644,
    mtime: Date.now()
  });

  const readBack = await fs.getEntry('/tmp/test.txt');
  assert.ok(readBack);
  assert.equal(readBack.size, testData.length);

  // Readdir /tmp
  const tmpEntries = await fs.readdir('/tmp');
  assert.equal(tmpEntries.some(e => e.path === '/tmp/test.txt'), true);

  // Remove file
  const removed = await fs.removeEntry('/tmp/test.txt');
  assert.equal(removed, true);
  const notFound = await fs.getEntry('/tmp/test.txt');
  assert.equal(notFound, null);
});

test('Whitebox ABI interface handles overlapped file read/write correctly', async () => {
  const mem = new WebAssembly.Memory({ initial: 2 });
  const stdoutChunks = [];

  const host = await washmhost({
    test: true,
    memory: mem,
    stdout: (c) => stdoutChunks.push(c)
  });

  const { env, hostState, fs } = host;

  // 1. Write to stdout (fd 1)
  const enc = new TextEncoder();
  const msg = enc.encode('Rustica Browser stdout\n');
  const strPtr = 100;
  new Uint8Array(mem.buffer, strPtr, msg.length).set(msg);

  const ovWrite = 500;
  env.write(ovWrite, 1n, strPtr, msg.length);

  // Drain completions
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovWrite, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovWrite + 4, true), 0);
  assert.equal(view.getBigUint64(ovWrite + 16, true), BigInt(msg.length));
  assert.equal(stdoutChunks.length, 1);

  // 2. Open and read /etc/hostname
  await fs.seed();
  const ovOpen = 600;
  const pathPtr = 200;
  const pathBytes = enc.encode('/etc/hostname');
  new Uint8Array(mem.buffer, pathPtr, pathBytes.length).set(pathBytes);

  env.path_open(ovOpen, pathPtr, pathBytes.length, 0, 0);

  // Allow async IndexedDB / storage lookup
  await new Promise(r => setTimeout(r, 20));
  hostState.drainQueue();

  assert.equal(view.getUint32(ovOpen, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovOpen + 4, true), 0);
  const fileHandle = view.getBigUint64(ovOpen + 16, true);
  assert.ok(fileHandle >= 3n);

  // Read from file handle
  const ovRead = 700;
  const readBufPtr = 300;
  env.read(ovRead, fileHandle, readBufPtr, 64);

  hostState.drainQueue();
  assert.equal(view.getUint32(ovRead, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovRead + 4, true), 0);
  const nread = Number(view.getBigUint64(ovRead + 16, true));
  assert.ok(nread > 0);

  const readStr = new TextDecoder().decode(new Uint8Array(mem.buffer, readBufPtr, nread));
  assert.equal(readStr, 'rusticated-browser\n');

  // Close handle
  env.handle_close(fileHandle);
  assert.equal(hostState.getHandle(fileHandle), undefined);
});

test('positioned read preserves browser file position and rejects stream handles', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  await fs.seed();

  const pathBytes = new TextEncoder().encode('/etc/hostname');
  new Uint8Array(mem.buffer, 128, pathBytes.length).set(pathBytes);
  env.path_open(32, 128, pathBytes.length, 0, 0);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  const fileHandle = view.getBigUint64(48, true);

  view.setUint32(96, READ_FLAG_POSITIONAL, true);
  view.setBigUint64(120, 7n, true);
  env.read(96, fileHandle, 256, 3);
  hostState.drainQueue();
  assert.equal(view.getUint32(100, true), 0);
  assert.equal(view.getBigUint64(112, true), 3n);
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 256, 3)), 'ted');
  assert.equal(hostState.getHandle(fileHandle).offset, 0);

  env.read(160, fileHandle, 300, 3);
  hostState.drainQueue();
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 300, 3)), 'rus');

  view.setUint32(160, 1 << 25, true);
  env.read(160, fileHandle, 352, 1);
  hostState.drainQueue();
  assert.equal(view.getUint32(164, true), wasiEINVAL);

  view.setUint32(192, READ_FLAG_POSITIONAL, true);
  view.setBigUint64(216, BigInt(Number.MAX_SAFE_INTEGER) + 1n, true);
  env.read(192, fileHandle, 353, 1);
  hostState.drainQueue();
  assert.equal(view.getUint32(196, true), 61); // WASI EOVERFLOW

  env.read(288, fileHandle, 65534, 4);
  hostState.drainQueue();
  assert.equal(view.getUint32(292, true), wasiEINVAL);

  env.process_pipe(192);
  hostState.drainQueue();
  const handles = view.getBigUint64(208, true);
  const readHandle = handles & 0xffffffffn;
  view.setUint32(224, READ_FLAG_POSITIONAL, true);
  env.read(224, readHandle, 320, 3);
  hostState.drainQueue();
  assert.equal(view.getUint32(228, true), 70); // ESPIPE
});

test('process_pipe creates usable async pipe handles', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;
  const view = new DataView(mem.buffer);

  env.process_pipe(64);
  hostState.drainQueue();
  assert.equal(view.getUint32(64, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(68, true), wasiSuccess);
  const packedHandles = view.getBigUint64(80, true);
  const readHandle = packedHandles & 0xffffffffn;
  const writeHandle = packedHandles >> 32n;
  assert.ok(readHandle >= 3n);
  assert.ok(writeHandle > readHandle);

  const payload = new TextEncoder().encode('pipe-data');
  new Uint8Array(mem.buffer, 256, payload.length).set(payload);
  env.read(96, readHandle, 512, 64);
  assert.equal(hostState.pendingCount, 1);
  env.write(128, writeHandle, 256, payload.length);
  hostState.drainQueue();

  assert.equal(view.getUint32(96, true), FLAG_COMPLETED);
  assert.equal(view.getBigUint64(112, true), BigInt(payload.length));
  assert.equal(view.getUint32(128, true), FLAG_COMPLETED);
  assert.equal(view.getBigUint64(144, true), BigInt(payload.length));
  assert.deepEqual(
    new Uint8Array(mem.buffer, 512, payload.length),
    payload
  );

  env.handle_close(writeHandle);
  env.read(160, readHandle, 600, 64);
  hostState.drainQueue();
  assert.equal(view.getUint32(160, true), FLAG_COMPLETED);
  assert.equal(view.getBigUint64(176, true), 0n);

  env.handle_close(readHandle);
  env.process_pipe(224);
  hostState.drainQueue();
  const secondPackedHandles = view.getBigUint64(240, true);
  const secondReadHandle = secondPackedHandles & 0xffffffffn;
  const secondWriteHandle = secondPackedHandles >> 32n;
  env.handle_close(secondReadHandle);
  env.write(288, secondWriteHandle, 256, payload.length);
  hostState.drainQueue();
  assert.equal(view.getUint32(288, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(292, true), wasiEPIPE);
  env.handle_close(secondWriteHandle);
});

test('dir_read encodes entry type before each NUL-terminated name', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  await fs.seed();
  await fs.putEntry({
    path: '/home/user/example.txt',
    type: 'file',
    content: new Uint8Array(0),
    size: 0,
    mode: 0o644,
    mtime: Date.now()
  });
  await fs.putEntry({
    path: '/home/user/cache',
    type: 'dir',
    size: 0,
    mode: 0o755,
    mtime: Date.now()
  });

  const pathPtr = 32;
  const path = new TextEncoder().encode('/home/user');
  new Uint8Array(mem.buffer, pathPtr, path.length).set(path);
  env.path_open(64, pathPtr, path.length, 0, 0);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  const dirHandle = view.getBigUint64(80, true);
  assert.ok(dirHandle >= 3n);

  env.dir_read(96, dirHandle, 256, 128);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();

  const bytesRead = Number(view.getBigUint64(112, true));
  const entries = [];
  const data = new Uint8Array(mem.buffer, 256, bytesRead);
  for (let offset = 0; offset < data.length;) {
    const type = data[offset++];
    const end = data.indexOf(0, offset);
    assert.notEqual(end, -1);
    entries.push([type, new TextDecoder().decode(data.subarray(offset, end))]);
    offset = end + 1;
  }
  entries.sort((a, b) => a[1].localeCompare(b[1]));
  assert.deepEqual(entries, [[2, 'cache'], [1, 'example.txt']]);
});

test('Overlapped stdin buffer fulfills pending read on pushStdin', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;

  const ovRead = 800;
  const readBuf = 200;

  // Read from stdin (fd 0) when buffer is empty -> parked in pendingStdinReads
  env.read(ovRead, 0n, readBuf, 10);
  assert.equal(hostState.pendingStdinReads.length, 1);

  // Now user types
  hostState.pushStdin('hello\n');

  // Completion enqueued
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovRead, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovRead + 4, true), 0);
  const nread = Number(view.getBigUint64(ovRead + 16, true));
  assert.equal(nread, 6);

  const str = new TextDecoder().decode(new Uint8Array(mem.buffer, readBuf, nread));
  assert.equal(str, 'hello\n');
});

test('Overlapped timer_set and cancel mechanics', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;

  // 1. Timer fires
  const ovTimer = 1000;
  env.timer_set(ovTimer, 10);
  assert.equal(hostState.hasPending(), true);

  await new Promise(r => setTimeout(r, 25));
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovTimer, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovTimer + 4, true), 0);

  // 2. Timer cancel
  const ovCancel = 1100;
  env.timer_set(ovCancel, 1000);
  assert.equal(hostState.hasPending(), true);

  env.cancel(ovCancel);
  assert.equal(hostState.hasPending(), false);
  assert.equal(view.getUint32(ovCancel, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovCancel + 4, true), wasiECANCELED);
  await new Promise(r => setTimeout(r, 25));
  hostState.drainQueue();
  assert.equal(view.getUint32(ovCancel, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovCancel + 4, true), wasiECANCELED);
});

test('cancelled network accept closes a late connection without allocating a handle', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  let resolveAccept;
  let closeCount = 0;
  const acceptResult = new Promise(resolve => {
    resolveAccept = resolve;
  });
  const host = await washmhost({
    test: true,
    memory: mem,
    extensions: {
      net: {
        accept: () => acceptResult
      }
    }
  });
  const { env, hostState } = host;
  const ovAccept = 1200;
  const handleCount = hostState.handles.size;
  const view = new DataView(mem.buffer);

  env.net_accept(ovAccept, 3n);
  env.cancel(ovAccept);
  assert.equal(view.getUint32(ovAccept, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovAccept + 4, true), wasiECANCELED);
  resolveAccept({
    close: () => {
      closeCount++;
    }
  });

  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(closeCount, 1);
  assert.equal(hostState.handles.size, handleCount);
  assert.equal(view.getUint32(ovAccept, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovAccept + 4, true), wasiECANCELED);
});

test('cancelled network open closes its connection without allocating a handle', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  let closeCount = 0;
  const proxy = {
    close: () => {
      closeCount++;
    }
  };
  const host = await washmhost({
    test: true,
    memory: mem,
    extensions: {
      net: {
        open: () => proxy
      }
    }
  });
  const { env, hostState } = host;
  const addr = new TextEncoder().encode('localhost');
  new Uint8Array(mem.buffer, 256, addr.length).set(addr);
  const ovOpen = 1280;
  const handleCount = hostState.handles.size;
  const view = new DataView(mem.buffer);

  env.net_open(ovOpen, 256, addr.length, 80, 1);
  env.cancel(ovOpen);
  assert.equal(view.getUint32(ovOpen, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovOpen + 4, true), wasiECANCELED);
  hostState.drainQueue();
  await new Promise(resolve => setTimeout(resolve, 0));

  assert.equal(closeCount, 1);
  assert.equal(hostState.handles.size, handleCount);
  assert.equal(view.getUint32(ovOpen, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovOpen + 4, true), wasiECANCELED);
});

test('Signal dispatching completes signal_wait', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;

  const ovSig1 = 1200;
  const ovSig2 = 1224;
  env.signal_wait(ovSig1, 28); // SIGWINCH
  env.signal_wait(ovSig2, 28); // SIGWINCH (second concurrent waiter)

  assert.equal(hostState.signalWaiters.has(28), true);
  assert.equal(hostState.signalWaiters.get(28).size, 2);

  const completed = hostState.triggerSignal(28);
  assert.equal(completed, 2);

  hostState.drainQueue();
  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovSig1, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovSig1 + 4, true), 0);
  assert.equal(view.getBigUint64(ovSig1 + 16, true), 28n);

  assert.equal(view.getUint32(ovSig2, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(ovSig2 + 4, true), 0);
  assert.equal(view.getBigUint64(ovSig2 + 16, true), 28n);
});

test('system_info_wait is cancellable', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;
  const ovPtr = 1248;

  env.system_info_wait(ovPtr);
  assert.equal(hostState.hasPending(), true);
  assert.equal(hostState.cancelOp(ovPtr), true);
  assert.equal(hostState.hasPending(), false);
  assert.equal(new DataView(mem.buffer).getUint32(ovPtr + 4, true), wasiECANCELED);
});

test('system_info_wait completes when the browser locale changes', async () => {
  const previousNavigator = browserHostContext.navigator;
  const testNavigator = { language: 'en-US' };
  browserHostContext.navigator = testNavigator;

  const mem = new WebAssembly.Memory({ initial: 1 });
  const ovPtr = 1248;
  let hostState = null;

  try {
    const host = await washmhost({ test: true, memory: mem });
    const { env } = host;
    hostState = host.hostState;
    env.system_info_wait(ovPtr);
    testNavigator.language = 'fr-FR';
    for (let attempt = 0; attempt < 100 && hostState.completionQueue.length === 0; attempt++) {
      await new Promise(resolve => setTimeout(resolve, 10));
    }

    assert.ok(hostState.completionQueue.length > 0, 'locale change should enqueue completion');
    hostState.drainQueue();
    const view = new DataView(mem.buffer);
    assert.equal(view.getUint32(ovPtr, true), FLAG_COMPLETED);
    assert.equal(view.getUint32(ovPtr + 4, true), wasiSuccess);
  } finally {
    if (hostState && hostState.hasPending()) hostState.cancelOp(ovPtr);
    if (hostState) hostState.drainQueue();
    if (previousNavigator === undefined) {
      delete browserHostContext.navigator;
    } else {
      browserHostContext.navigator = previousNavigator;
    }
  }
});

test('Parked event loop waits for stdin and exits only on explicit process exit', async () => {
  const hostState = new HostState(new WebAssembly.Memory({ initial: 1 }));
  let runCount = 0;
  const exits = [];
  const loop = runEventLoop(hostState, () => {
    runCount++;
    return 0;
  }, code => exits.push(code));

  await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(exits.length, 0);
  const parkedRunCount = runCount;

  hostState.pushStdin('x');
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.ok(runCount > parkedRunCount);
  assert.equal(exits.length, 0);

  hostState.forcedExitCode = 0;
  hostState.wakeScheduler();
  await loop;
  assert.deepEqual(exits, [0]);
});

test('Parked event loop preserves an explicit exit code when WASM unwinds', async () => {
  const hostState = new HostState(new WebAssembly.Memory({ initial: 1 }));
  const exits = [];
  await runEventLoop(hostState, () => {
    hostState.forcedExitCode = 0;
    throw new WebAssembly.RuntimeError('unreachable');
  }, code => exits.push(code));

  assert.deepEqual(exits, [0]);
});

test('WASM ABI exports metadata and seek imports with expected behavior', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState, fs } = host;

  hostState.cwd = '/home/user';
  const cwdLength = Number(env.get_cwd(0, 0));
  assert.equal(cwdLength, new TextEncoder().encode('/home/user').length);
  env.get_cwd(128, cwdLength);
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 128, cwdLength)), '/home/user');

  for (const name of [
    'seek',
    'tty_set_size',
    'dylib_close',
    'dylib_alloc',
    'dylib_free',
    'dylib_read_mem',
    'dylib_write_mem',
    'dylib_callback_register',
    'net_accept',
    'net_cert_verify',
    'system_info_wait'
  ]) {
    assert.equal(typeof env[name], 'function', `${name} import should be callable`);
  }

  const infoPtr = 128;
  assert.equal(env.get_platform_info(infoPtr, 1264), 0);
  assert.equal(env.get_platform_info(infoPtr, 676), wasiE2BIG);
  const infoView = new DataView(mem.buffer);
  assert.equal(infoView.getUint8(infoPtr + 4), '/'.charCodeAt(0));
  assert.equal(infoView.getUint8(infoPtr + 5), ':'.charCodeAt(0));
  assert.equal(infoView.getUint16(infoPtr + 6, true), 0);
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, infoPtr + 20, 8)), 'browser\0');
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, infoPtr + 548, 10)), '/home/user');

  await fs.seed();
  const pathPtr = 32;
  const path = new TextEncoder().encode('/etc/hostname');
  new Uint8Array(mem.buffer, pathPtr, path.length).set(path);
  env.path_open(600, pathPtr, path.length, 0, 0);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  const fileHandle = view.getBigUint64(616, true);
  assert.ok(fileHandle >= 3n);

  env.seek(700, fileHandle, 7n, 0);
  hostState.drainQueue();
  assert.equal(view.getUint32(700, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(704, true), wasiSuccess);
  assert.equal(view.getBigUint64(716, true), 7n);
});

test('tty_set_size validates handles and delegates standard TTY resizing', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const calls = [];
  const host = await washmhost({
    test: true,
    memory: mem,
    setTtySize: (cols, rows) => calls.push([cols, rows])
  });
  const { env } = host;

  assert.equal(env.tty_set_size(1n, 120, 40), 0);
  assert.deepEqual(calls, [[120, 40]]);
  assert.equal(env.tty_set_size(99n, 120, 40), wasiEBADF);
  assert.equal(env.tty_set_size(1n, 0, 40), wasiEINVAL);

  const noResizeHost = await washmhost({ test: true, memory: mem });
  assert.equal(noResizeHost.env.tty_set_size(1n, 120, 40), wasiENOTTY);
});

test('Virtual eval dylib evaluates sync, async Promise, handles errors and overflow buffer', async () => {
  const mem = new WebAssembly.Memory({ initial: 2 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;

  // 1. dylib_open("eval")
  const pathPtr = 100;
  const pathBytes = new TextEncoder().encode('eval');
  new Uint8Array(mem.buffer, pathPtr, pathBytes.length).set(pathBytes);
  env.dylib_open(200, pathPtr, pathBytes.length, 0);
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(200, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(204, true), wasiSuccess);
  const libHandle = view.getBigUint64(216, true);
  assert.equal(libHandle, 0xEEEE0001n);

  // 2. dylib_sym(libHandle, "eval")
  const symPtr = 120;
  const symBytes = new TextEncoder().encode('eval');
  new Uint8Array(mem.buffer, symPtr, symBytes.length).set(symBytes);
  env.dylib_sym(240, libHandle, symPtr, symBytes.length);
  hostState.drainQueue();

  assert.equal(view.getUint32(240, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(244, true), wasiSuccess);
  const symHandle = view.getBigUint64(256, true);
  assert.equal(symHandle, 0xEEEE0002n);

  // Helper to execute eval call
  const callEval = async (ovPtr, codeStr, outCap) => {
    const codeBytes = new TextEncoder().encode(codeStr);
    const codePtr = 1000;
    new Uint8Array(mem.buffer, codePtr, codeBytes.length).set(codeBytes);

    const outPtr = 2000;
    const outLenPtr = 3000;
    view.setUint32(outLenPtr, 0, true);

    const argsBase = 4000;
    view.setBigUint64(argsBase + 0, BigInt(codePtr), true);
    view.setBigUint64(argsBase + 8, BigInt(codeBytes.length), true);
    view.setBigUint64(argsBase + 16, BigInt(outPtr), true);
    view.setBigUint64(argsBase + 24, BigInt(outCap), true);
    view.setBigUint64(argsBase + 32, BigInt(outLenPtr), true);

    const resultsPtr = 5000;
    env.dylib_call(ovPtr, symHandle, 0, 0, argsBase, 5, 0n, resultsPtr, 1);
    await new Promise(r => setTimeout(r, 10));
    hostState.drainQueue();

    const err = view.getUint32(ovPtr + 4, true);
    const rc = view.getBigUint64(resultsPtr, true);
    const actualLen = view.getUint32(outLenPtr, true);
    const outText = new TextDecoder().decode(new Uint8Array(mem.buffer, outPtr, Math.min(outCap, actualLen)));
    return { err, rc, actualLen, outText };
  };

  // Test sync evaluation
  const res1 = await callEval(600, '21 + 21', 1024);
  assert.equal(res1.err, wasiSuccess);
  assert.equal(res1.rc, 0n);
  assert.equal(res1.outText, '42');

  // Test async Promise evaluation
  const res2 = await callEval(650, 'Promise.resolve("hello from promise")', 1024);
  assert.equal(res2.err, wasiSuccess);
  assert.equal(res2.rc, 0n);
  assert.equal(res2.outText, 'hello from promise');

  // Test thrown error
  const res3 = await callEval(700, 'throw new Error("boom")', 1024);
  assert.equal(res3.err, wasiSuccess);
  assert.equal(res3.rc, 1n);
  assert.ok(res3.outText.includes('boom'));

  // Test buffer overflow (rc == 2n) and global take overflow
  const longStr = 'x'.repeat(200);
  const res4 = await callEval(750, JSON.stringify(longStr), 10);
  assert.equal(res4.err, wasiSuccess);
  assert.equal(res4.rc, 2n);
  assert.equal(res4.actualLen, 200);
  assert.equal(res4.outText, 'xxxxxxxxxx');
  assert.equal(vm.runInContext('globalThis.washmhostExports.takeEvalOverflow()', browserHostContext), longStr);
});

test('Vegetable unpacker unpacks payload WASM using embedded decompressor', async () => {
  // Use trivial.bat or mohab.bat from repository root
  const vegCandidates = [
    'trivial.bat',
    'mohab.bat',
    'demo.bat',
    'kabibi.bat',
    path.join('release', 'dist', 'trivial.bat'),
    path.join('release', 'dist', 'mohab.bat'),
    path.join('release', 'dist', 'demo.bat'),
    path.join('release', 'dist', 'kabibi.bat')
  ];
  let vegPath = null;
  for (const cand of vegCandidates) {
    const full = path.resolve(process.cwd(), cand);
    if (fs.existsSync(full)) {
      vegPath = full;
      break;
    }
  }

  assert.ok(vegPath, 'At least one vegetable candidate exists in repository');
  const vegData = fs.readFileSync(vegPath);

  const unpackedBuffer = await unpackVegetable(vegData);
  assert.ok(unpackedBuffer instanceof ArrayBuffer);
  assert.ok(unpackedBuffer.byteLength > 0);

  const magic = new Uint8Array(unpackedBuffer, 0, 4);
  assert.deepEqual(Array.from(magic), [0x00, 0x61, 0x73, 0x6D]);

  // Ensure WebAssembly can compile the unpacked module
  const mod = await WebAssembly.compile(unpackedBuffer);
  assert.ok(mod instanceof WebAssembly.Module);
});

test('path_open supports O_TRUNC, O_APPEND, O_EXCL and write slices exact content length', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem, cwd: '/workspace' });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  const enc = new TextEncoder();

  assert.equal(hostState.cwd, '/workspace');

  await fs.putEntry({
    path: '/workspace',
    type: 'dir',
    mode: 0o755,
    mtime: Date.now()
  });

  // 1. Create file with initial 20-byte content via O_CREAT (64)
  const filePath = enc.encode('notes.txt');
  new Uint8Array(mem.buffer, 32, filePath.length).set(filePath);
  env.path_open(100, 32, filePath.length, 64, 0o644);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  const h1 = view.getBigUint64(116, true);
  assert.ok(h1 >= 3n);

  const initialPayload = enc.encode('0123456789abcdefghij');
  new Uint8Array(mem.buffer, 200, initialPayload.length).set(initialPayload);
  env.write(140, h1, 200, initialPayload.length);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  env.handle_close(h1);

  let stored = await fs.getEntry('/workspace/notes.txt');
  assert.equal(stored.size, 20);
  assert.equal(stored.content.length, 20);

  // 2. O_CREAT | O_EXCL (64 | 128 = 192) on existing file fails with EEXIST (20)
  env.path_open(180, 32, filePath.length, 64 | 128, 0o644);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  assert.equal(view.getUint32(184, true), 20); // wasiEEXIST

  // 3. Reopen with O_TRUNC (512) and write 5 bytes -> no stale tail or buffer-doubling padding
  env.path_open(220, 32, filePath.length, 512, 0o644);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  const h2 = view.getBigUint64(236, true);

  const shortPayload = enc.encode('short');
  new Uint8Array(mem.buffer, 200, shortPayload.length).set(shortPayload);
  env.write(260, h2, 200, shortPayload.length);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  env.handle_close(h2);

  stored = await fs.getEntry('/workspace/notes.txt');
  assert.equal(stored.size, 5);
  assert.equal(stored.content.length, 5);
  assert.equal(new TextDecoder().decode(stored.content), 'short');

  // 4. Reopen with O_APPEND (1024) and write 3 bytes -> appends to end
  env.path_open(300, 32, filePath.length, 1024, 0o644);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  const h3 = view.getBigUint64(316, true);

  const appendPayload = enc.encode('-ok');
  new Uint8Array(mem.buffer, 200, appendPayload.length).set(appendPayload);
  env.write(340, h3, 200, appendPayload.length);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();
  env.handle_close(h3);

  stored = await fs.getEntry('/workspace/notes.txt');
  assert.equal(stored.size, 8);
  assert.equal(stored.content.length, 8);
  assert.equal(new TextDecoder().decode(stored.content), 'short-ok');
});

test('handle_truncate resizes and persists browser files', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem, cwd: '/workspace' });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  const enc = new TextEncoder();

  await fs.putEntry({
    path: '/workspace',
    type: 'dir',
    mode: 0o755,
    mtime: Date.now()
  });
  const filePath = enc.encode('resize.bin');
  new Uint8Array(mem.buffer, 32, filePath.length).set(filePath);
  const waitForCompletion = async (ovPtr) => {
    for (let attempt = 0; attempt < 100; attempt++) {
      await new Promise(resolve => setTimeout(resolve, 1));
      hostState.drainQueue();
      if ((view.getUint32(ovPtr, true) & FLAG_COMPLETED) !== 0) return view.getUint32(ovPtr + 4, true);
    }
    throw new Error(`timed out waiting for operation at ${ovPtr}`);
  };

  env.path_open(100, 32, filePath.length, 64 | 2, 0o644);
  assert.equal(await waitForCompletion(100), 0);
  const handle = view.getBigUint64(116, true);
  const initial = enc.encode('abc');
  new Uint8Array(mem.buffer, 200, initial.length).set(initial);
  env.write(140, handle, 200, initial.length);
  assert.equal(await waitForCompletion(140), 0);
  assert.equal(hostState.getHandle(handle).offset, 3);

  env.handle_truncate(180, handle, 8n);
  assert.equal(await waitForCompletion(180), 0);
  let stored = await fs.getEntry('/workspace/resize.bin');
  assert.equal(stored.size, 8);
  assert.deepEqual(Array.from(stored.content), [97, 98, 99, 0, 0, 0, 0, 0]);
  assert.equal(hostState.getHandle(handle).offset, 3);

  env.handle_truncate(220, handle, 2n);
  assert.equal(await waitForCompletion(220), 0);
  stored = await fs.getEntry('/workspace/resize.bin');
  assert.equal(stored.size, 2);
  assert.deepEqual(Array.from(stored.content), [97, 98]);
  assert.equal(hostState.getHandle(handle).offset, 3);

  env.handle_truncate(260, handle, -1n);
  assert.equal(await waitForCompletion(260), wasiEINVAL);
  env.handle_truncate(300, handle, BigInt(Number.MAX_SAFE_INTEGER) + 1n);
  assert.equal(await waitForCompletion(300), wasiEFBIG);
  env.handle_truncate(320, 999n, 0n);
  assert.equal(await waitForCompletion(320), wasiEBADF);

  env.path_open(340, 32, filePath.length, 0, 0);
  assert.equal(await waitForCompletion(340), 0);
  const reopened = view.getBigUint64(356, true);
  env.read(380, reopened, 512, 2);
  assert.equal(await waitForCompletion(380), 0);
  assert.equal(view.getBigUint64(396, true), 2n);
  assert.deepEqual(Array.from(new Uint8Array(mem.buffer, 512, 2)), [97, 98]);

  env.handle_close(reopened);
  env.handle_close(handle);
});

test('path_stat prefers fs.statEntry over fs.getEntry when provided', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  let statCalls = 0;
  let getCalls = 0;
  const customFS = {
    async init() {},
    async seed() {},
    async statEntry(p) {
      if (p === '/workspace') {
        return { path: '/workspace', type: 'dir', size: 0, mode: 0o755, mtime: 1700000000000 };
      }
      statCalls++;
      return { path: p, type: 'file', size: 4096, mode: 0o644, mtime: 1700000000000 };
    },
    async getEntry(p) {
      getCalls++;
      return { path: p, type: 'file', content: new Uint8Array(4096), size: 4096, mode: 0o644, mtime: 1700000000000 };
    }
  };

  const host = await washmhost({ test: true, memory: mem, fs: customFS });
  const { env, hostState } = host;
  const view = new DataView(mem.buffer);

  const pBytes = new TextEncoder().encode('/workspace/large.bin');
  new Uint8Array(mem.buffer, 32, pBytes.length).set(pBytes);
  env.path_stat(100, 32, pBytes.length, 0, 200, 112);
  await new Promise(r => setTimeout(r, 0));
  hostState.drainQueue();

  assert.equal(statCalls, 1);
  assert.equal(getCalls, 0);
  assert.equal(view.getUint32(100, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(104, true), wasiSuccess);
  assert.equal(view.getBigUint64(200 + 16, true), 4096n);
  assert.equal(view.getBigUint64(100 + 16, true), 112n);
  assert.ok(browserHostContext.washmhostExports && browserHostContext.washmhostExports.washmhost === washmhost);
});

test('symbolic links preserve targets, resolve on open, and are removed without following', async () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const fs = new AsyncIndexedDBFS(`RusticatedLinkTest-${Date.now()}-${Math.random()}`);
  const host = await washmhost({ test: true, memory, fs, cwd: '/workspace' });
  const { env, hostState } = host;
  await fs.seed();
  await fs.putEntry({ path: '/workspace', type: 'dir', mode: 0o755 });
  await fs.putEntry({
    path: '/workspace/target',
    type: 'file',
    content: new TextEncoder().encode('link content'),
    size: 12,
    mode: 0o644
  });
  const view = new DataView(memory.buffer);
  const encodeAt = (ptr, value) => {
    const bytes = new TextEncoder().encode(value);
    new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
    return bytes.length;
  };
  const waitForCompletion = async (ovPtr) => {
    for (let attempt = 0; attempt < 100 && view.getUint32(ovPtr, true) !== FLAG_COMPLETED; attempt++) {
      hostState.drainQueue();
      await new Promise(resolve => setTimeout(resolve, 0));
    }
    hostState.drainQueue();
    return view.getUint32(ovPtr + 4, true);
  };

  const targetLen = encodeAt(128, 'target');
  const linkPathLen = encodeAt(160, '/workspace/link');
  env.path_symlink(32, 128, targetLen, 160, linkPathLen, 0);
  assert.equal(await waitForCompletion(32), wasiSuccess);
  assert.equal((await fs.getEntry('/workspace/link')).target, 'target');

  const linkLen = encodeAt(128, '/workspace/link');
  env.path_readlink(64, 128, linkLen, 256, 3);
  assert.equal(await waitForCompletion(64), wasiERANGE);
  assert.equal(view.getBigUint64(80, true), 6n);
  env.path_readlink(96, 128, linkLen, 256, 16);
  assert.equal(await waitForCompletion(96), wasiSuccess);
  assert.equal(new TextDecoder().decode(new Uint8Array(memory.buffer, 256, 6)), 'target');

  env.path_stat(320, 128, linkLen, 1, 512, 112);
  assert.equal(await waitForCompletion(320), wasiSuccess);
  assert.equal(view.getUint32(512, true), STAT_KIND_SYMLINK);
  env.path_stat(360, 128, linkLen, 0, 1120, 112);
  assert.equal(await waitForCompletion(360), wasiSuccess);
  assert.equal(view.getUint32(1120, true), STAT_KIND_FILE);

  await fs.putEntry({ path: '/workspace/dir', type: 'dir', mode: 0o755 });
  await fs.putEntry({
    path: '/workspace/dir/child',
    type: 'file',
    content: new TextEncoder().encode('child'),
    size: 5,
    mode: 0o644
  });
  const dirTargetLen = encodeAt(128, 'dir');
  const dirLinkLen = encodeAt(160, '/workspace/dir-link');
  env.path_symlink(560, 128, dirTargetLen, 160, dirLinkLen, 2);
  assert.equal(await waitForCompletion(560), wasiSuccess);
  const childPathLen = encodeAt(128, '/workspace/dir-link/child');
  env.path_stat(600, 128, childPathLen, 0, 700, 112);
  assert.equal(await waitForCompletion(600), wasiSuccess);
  assert.equal(view.getUint32(700, true), STAT_KIND_FILE);

  await fs.putEntry({ path: '/workspace/loop-a', type: 'symlink', target: 'loop-b', mode: 0o777 });
  await fs.putEntry({ path: '/workspace/loop-b', type: 'symlink', target: 'loop-a', mode: 0o777 });
  const loopPathLen = encodeAt(128, '/workspace/loop-a');
  env.path_stat(640, 128, loopPathLen, 0, 1200, 112);
  assert.equal(await waitForCompletion(640), wasiELOOP);

  const danglingTargetLen = encodeAt(128, 'missing file');
  const danglingLinkLen = encodeAt(160, '/workspace/dangling');
  env.path_symlink(680, 128, danglingTargetLen, 160, danglingLinkLen, 1);
  assert.equal(await waitForCompletion(680), wasiSuccess);
  const danglingPathLen = encodeAt(128, '/workspace/dangling');
  env.path_open(720, 128, danglingPathLen, 64, 0o644);
  assert.equal(await waitForCompletion(720), wasiSuccess);
  const createdHandle = view.getBigUint64(736, true);
  const createdContents = new TextEncoder().encode('created');
  new Uint8Array(memory.buffer, 900, createdContents.length).set(createdContents);
  env.write(760, createdHandle, 900, createdContents.length);
  assert.equal(await waitForCompletion(760), wasiSuccess);
  env.handle_close(createdHandle);
  assert.equal(new TextDecoder().decode((await fs.getEntry('/workspace/missing file')).content), 'created');

  encodeAt(128, '/workspace/link');
  encodeAt(160, '/workspace/link');
  env.path_open(400, 128, linkLen, 0, 0);
  assert.equal(await waitForCompletion(400), wasiSuccess);
  const handle = view.getBigUint64(416, true);
  env.read(440, handle, 800, 32);
  assert.equal(await waitForCompletion(440), wasiSuccess);
  assert.equal(new TextDecoder().decode(new Uint8Array(memory.buffer, 800, 12)), 'link content');
  env.handle_close(handle);

  env.path_link(480, 128, linkLen, 160, linkPathLen, 0);
  assert.equal(await waitForCompletion(480), wasiENOTSUP);
  env.path_remove(520, 160, linkPathLen, 0);
  assert.equal(await waitForCompletion(520), wasiSuccess);
  assert.equal(await fs.getEntry('/workspace/link'), null);
  assert.ok(await fs.getEntry('/workspace/target'));
});

test('path_set_times persists independent atime and mtime values', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const entry = {
    path: '/workspace/times.txt',
    type: 'file',
    content: new Uint8Array(0),
    size: 0,
    mode: 0o644,
    mtime: 1700000000000
  };
  const workspaceDir = { path: '/workspace', type: 'dir', size: 0, mode: 0o755, mtime: 1700000000000 };
  const customFS = {
    async init() {},
    async seed() {},
    async getEntry(p) {
      if (p === '/workspace') return workspaceDir;
      return p === entry.path ? entry : null;
    },
    async putEntry(value) { Object.assign(entry, value); }
  };
  const host = await washmhost({ test: true, memory: mem, fs: customFS });
  const { env, hostState } = host;
  const pathBytes = new TextEncoder().encode(entry.path);
  new Uint8Array(mem.buffer, 32, pathBytes.length).set(pathBytes);

  env.path_set_times(100, 32, pathBytes.length, 1690000000n, 123456789, 1700000000n, 987654321, 0x01 | 0x04);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(new DataView(mem.buffer).getUint32(104, true), wasiSuccess);
  assert.equal(entry.atimeNs, 1690000000123456789n);
  assert.equal(entry.mtimeNs, 1700000000987654321n);

  env.path_set_times(120, 32, pathBytes.length, 0n, 0, 1800000000n, 1, 0x04);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(new DataView(mem.buffer).getUint32(124, true), wasiSuccess);
  assert.equal(entry.atimeNs, 1690000000123456789n);
  assert.equal(entry.mtimeNs, 1800000000000000001n);

  const beforeNowNs = BigInt(Date.now()) * 1_000_000n;
  env.path_set_times(140, 32, pathBytes.length, 0n, 0, 0n, 0, 0x02 | 0x08);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(new DataView(mem.buffer).getUint32(144, true), wasiSuccess);
  assert.ok(entry.atimeNs >= beforeNowNs && entry.atimeNs - beforeNowNs < 5_000_000_000n);
  assert.ok(entry.mtimeNs >= beforeNowNs && entry.mtimeNs - beforeNowNs < 5_000_000_000n);
});

test('path_set_times rejects invalid values and unsupported symlink updates', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const entries = new Map([
    ['/workspace', { path: '/workspace', type: 'dir', size: 0, mode: 0o755, mtime: 1700000000000 }],
    ['/workspace/link', { path: '/workspace/link', type: 'symlink', mtime: 1700000000000 }]
  ]);
  const customFS = {
    async init() {},
    async seed() {},
    async getEntry(p) { return entries.get(p) || null; },
    async putEntry(entry) { entries.set(entry.path, entry); }
  };
  const host = await washmhost({ test: true, memory: mem, fs: customFS });
  const { env, hostState } = host;
  const pathBytes = new TextEncoder().encode('/workspace/link');
  new Uint8Array(mem.buffer, 32, pathBytes.length).set(pathBytes);

  env.path_set_times(100, 32, pathBytes.length, 1n, 1_000_000_000, 0n, 0, 0x01);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(new DataView(mem.buffer).getUint32(104, true), wasiEINVAL);

  env.path_set_times(120, 32, pathBytes.length, 1n, 0, 0n, 0, 0x11);
  await new Promise(resolve => setTimeout(resolve, 0));
  hostState.drainQueue();
  assert.equal(new DataView(mem.buffer).getUint32(124, true), wasiENOTSUP);
});

test('loadVegetable tries relative candidate first and falls back to release/dist, and supports late terminal attachment', async () => {
  assert.deepEqual(Array.from(normalizeVegetableCandidates('kabibi.bat')), ['./kabibi.bat', './release/dist/kabibi.bat']);
  assert.deepEqual(Array.from(normalizeVegetableCandidates('./kabibi.bat')), ['./kabibi.bat', './release/dist/kabibi.bat']);

  // Minimal valid WASM module exporting memory (1 page) and a no-op run() function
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

  const requestedUrls = [];
  const fakeFetch = async (url) => {
    requestedUrls.push(url);
    if (url === './kabibi.bat') {
      return { ok: false, status: 404 };
    }
    if (url === './release/dist/kabibi.bat') {
      return {
        ok: true,
        status: 200,
        async arrayBuffer() {
          return minimalWasm.buffer.slice(minimalWasm.byteOffset, minimalWasm.byteOffset + minimalWasm.byteLength);
        }
      };
    }
    throw new Error(`unexpected URL ${url}`);
  };

  const controller = await loadVegetable('kabibi.bat', { fetch: fakeFetch });
  assert.deepEqual(requestedUrls, ['./kabibi.bat', './release/dist/kabibi.bat']);
  assert.equal(getActiveHost(), controller);
  assert.equal(controller.getLoadedWasmURL(), './release/dist/kabibi.bat');
  assert.equal(controller.hasTerminal(), false);
  const filesystem = controller.getFS();
  assert.equal(typeof controller.mountDirectory, 'undefined');
  assert.equal(typeof filesystem.mountAt, 'undefined');
  assert.equal(controller.getFS(), filesystem);

  const attachedOut = [];
  let currentSize = { cols: 72, rows: 20 };
  controller.attachTerminal({
    stdout: (bytes) => attachedOut.push(bytes),
    getTtySize: () => currentSize,
    setTtySize: (cols, rows) => { currentSize = { cols, rows }; }
  });
  assert.equal(controller.hasTerminal(), true);
  controller.terminate(0);
});

test('guest filesystem imports use the base filesystem after host startup', async () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory });
  const filesystem = host.fs;
  assert.equal(typeof host.mountDirectory, 'undefined');
  assert.equal(typeof filesystem.mountAt, 'undefined');
  await filesystem.putEntry({ path: '/mnt', type: 'dir' });
  await filesystem.putEntry({ path: '/mnt/work', type: 'dir' });
  assert.equal(host.fs, filesystem);

  const pathBytes = new TextEncoder().encode('/mnt/work');
  new Uint8Array(memory.buffer, 128, pathBytes.length).set(pathBytes);
  host.env.path_open(32, 128, pathBytes.length, 0, 0);
  await new Promise(resolve => setTimeout(resolve, 0));
  host.hostState.drainQueue();

  assert.equal(new DataView(memory.buffer).getUint32(36, true), wasiSuccess);
  assert.equal(typeof host.hostState.getHandle(new DataView(memory.buffer).getBigUint64(48, true)), 'object');
});

test('process_spawn auto-dispatches ARM64 ELF to kwemu.wasm with pipe and pty stdio', async () => {
  const fsMod = await import('node:fs/promises');
  const pathMod = await import('node:path');
  const urlMod = await import('node:url');
  const here = pathMod.dirname(urlMod.fileURLToPath(import.meta.url));
  const kwemuBytes = await fsMod.readFile(pathMod.resolve(here, '../../../kwemu/zig-out/bin/kwemu.wasm'));
  const elfBytes = await fsMod.readFile(pathMod.resolve(here, '../../../kwemu/zig-out/bin/hello-a64.elf'));

  const memory = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory, cwd: '/home/user', kwemu: new Uint8Array(kwemuBytes) });
  await host.fs.putEntry({ path: '/home', type: 'dir', mode: 0o755 });
  await host.fs.putEntry({ path: '/home/user', type: 'dir', mode: 0o755 });
  await host.fs.putEntry({ path: '/home/user/hello-a64.elf', type: 'file', mode: 0o755, content: new Uint8Array(elfBytes), size: elfBytes.length });

  const view = new DataView(memory.buffer);
  const enc = new TextEncoder();
  const waitOp = async (ovPtr) => {
    for (let i = 0; i < 400; i++) {
      host.hostState.drainQueue();
      if ((view.getUint32(ovPtr, true) & FLAG_COMPLETED) !== 0) {
        return {
          err: view.getUint32(ovPtr + 4, true),
          ext: view.getBigUint64(ovPtr + 16, true)
        };
      }
      await new Promise((r) => setTimeout(r, 5));
    }
    throw new Error(`timed out waiting for op at ${ovPtr}`);
  };

  // Build ProcessSpawn config: program\0arg1\0arg2\0\0\0\0null\0pipe\0null\0\0
  const cfg = enc.encode('./hello-a64.elf\0foo\0bar\0\0\0\0null\0pipe\0null\0\0');
  new Uint8Array(memory.buffer, 512, cfg.length).set(cfg);
  host.env.process_spawn(64, 512, cfg.length);
  const spawnRes = await waitOp(64);
  assert.equal(spawnRes.err, 0);
  const childHandle = spawnRes.ext & 0xffffffffn;
  const stdoutPipeHandle = (spawnRes.ext >> 32n) & 0xffffn;
  assert.ok(childHandle > 0n);
  assert.ok(stdoutPipeHandle > 0n);

  // Read stdout from pipe
  let out = '';
  for (;;) {
    new Uint8Array(memory.buffer, 128, 8).fill(0);
    host.env.read(128, stdoutPipeHandle, 2048, 1024);
    const rr = await waitOp(128);
    assert.equal(rr.err, 0);
    const n = Number(rr.ext);
    if (n === 0) break;
    out += new TextDecoder().decode(new Uint8Array(memory.buffer, 2048, n));
  }
  assert.match(out, /Hello from Linux aarch64! argc=3 arg\[1\]=foo arg\[2\]=bar/);

  // Wait for exit code 42
  host.env.process_wait(256, childHandle);
  const waitRes = await waitOp(256);
  assert.equal(waitRes.err, 0);
  assert.equal(waitRes.ext, 42n);
});
