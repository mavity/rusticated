import { test } from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import tls from 'node:tls';
import { Duplex } from 'node:stream';

const washmhostSource = fs.readFileSync(new URL('./index.js', import.meta.url), 'utf8');
const browserHostContext = vm.createContext({
  AbortController: globalThis.AbortController,
  ArrayBuffer,
  atob: globalThis.atob,
  Blob: globalThis.Blob,
  crypto: globalThis.crypto,
  DataView,
  fetch: globalThis.fetch,
  Headers: globalThis.Headers,
  indexedDB: globalThis.indexedDB,
  IDBKeyRange: globalThis.IDBKeyRange,
  Map,
  Promise,
  ReadableStream: globalThis.ReadableStream,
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
  wasiEADDRINUSE,
  wasiEADDRNOTAVAIL,
  wasiECONNABORTED,
  wasiECONNREFUSED,
  wasiEHOSTUNREACH,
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

test('Cooked stdin translates Enter, edits lines, and echoes input', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const stdoutChunks = [];
  const host = await washmhost({
    test: true,
    memory: mem,
    stdout: (bytes) => stdoutChunks.push(bytes)
  });
  const { env, hostState } = host;
  assert.equal(hostState.rawTtyMode, 0);

  const ovRead = 800;
  env.read(ovRead, 0n, 200, 16);
  hostState.pushStdin('helx');
  assert.equal(hostState.pendingStdinReads.length, 1);
  assert.equal(hostState.stdinBuffer.length, 0);
  hostState.pushStdin('\u007f');
  hostState.pushStdin('lo\r');
  hostState.drainQueue();

  const view = new DataView(mem.buffer);
  assert.equal(view.getUint32(ovRead, true), FLAG_COMPLETED);
  const bytesRead = Number(view.getBigUint64(ovRead + 16, true));
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 200, bytesRead)), 'hello\n');
  assert.equal(
    new TextDecoder().decode(Buffer.concat(stdoutChunks.map((chunk) => Buffer.from(chunk)))),
    'helx\b \blo\r\n'
  );
});

test('Cooked stdin treats Ctrl-D as line commit or EOF and Ctrl-C as SIGINT', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;
  const view = new DataView(mem.buffer);

  const eofRead = 800;
  env.read(eofRead, 0n, 200, 16);
  hostState.pushStdin('\u0004');
  hostState.drainQueue();
  assert.equal(view.getUint32(eofRead, true), FLAG_COMPLETED);
  assert.equal(view.getBigUint64(eofRead + 16, true), 0n);

  const lineRead = 832;
  env.read(lineRead, 0n, 240, 16);
  hostState.pushStdin('draft\u0004');
  hostState.drainQueue();
  const lineLength = Number(view.getBigUint64(lineRead + 16, true));
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 240, lineLength)), 'draft');

  const signalWait = 864;
  env.signal_wait(signalWait, 2);
  hostState.pushStdin('discard\u0003');
  hostState.drainQueue();
  assert.equal(view.getUint32(signalWait, true), FLAG_COMPLETED);
  assert.equal(view.getBigUint64(signalWait + 16, true), 2n);
  assert.equal(hostState.canonicalInputBuffer.length, 0);
});

test('Cooked stdout applies ONLCR across chunks and raw mode passes bytes through', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const stdoutChunks = [];
  const host = await washmhost({
    test: true,
    memory: mem,
    stdout: (bytes) => stdoutChunks.push(bytes)
  });
  const { env, hostState } = host;
  const encoder = new TextEncoder();
  const view = new DataView(mem.buffer);

  const write = (ovPtr, text) => {
    const bytes = encoder.encode(text);
    new Uint8Array(mem.buffer, 200, bytes.length).set(bytes);
    env.write(ovPtr, 1n, 200, bytes.length);
    hostState.drainQueue();
    assert.equal(view.getUint32(ovPtr, true), FLAG_COMPLETED);
  };

  write(800, 'one\r');
  write(832, '\ntwo\n');
  env.tty_set_mode(1n, 1);
  write(864, 'raw\n');
  const rawRead = 896;
  env.read(rawRead, 0n, 300, 8);
  hostState.pushStdin('raw\r');
  hostState.drainQueue();
  const rawLength = Number(view.getBigUint64(rawRead + 16, true));
  assert.equal(new TextDecoder().decode(new Uint8Array(mem.buffer, 300, rawLength)), 'raw\r');
  env.tty_set_mode(1n, 0);

  const output = new TextDecoder().decode(
    Buffer.concat(stdoutChunks.map((chunk) => Buffer.from(chunk)))
  );
  assert.equal(output, 'one\r\ntwo\r\nraw\n');
});

function makeTtyModeKwemuModule() {
  return new WebAssembly.Module(new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0f, 0x03,
    0x60, 0x02, 0x7e, 0x7f, 0x01, 0x7f,
    0x60, 0x00, 0x01, 0x7f,
    0x60, 0x01, 0x7f, 0x00,
    0x02, 0x27, 0x02,
    0x03, 0x65, 0x6e, 0x76, 0x0c,
    0x74, 0x74, 0x79, 0x5f, 0x73, 0x65, 0x74, 0x5f, 0x6d, 0x6f, 0x64, 0x65, 0x00, 0x00,
    0x03, 0x65, 0x6e, 0x76, 0x0c,
    0x70, 0x72, 0x6f, 0x63, 0x65, 0x73, 0x73, 0x5f, 0x65, 0x78, 0x69, 0x74, 0x00, 0x02,
    0x03, 0x02, 0x01, 0x01,
    0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x10, 0x02, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
    0x03, 0x72, 0x75, 0x6e, 0x00, 0x02,
    0x0a, 0x11, 0x01, 0x0f, 0x00, 0x42, 0x01, 0x41, 0x01, 0x10, 0x00,
    0x1a, 0x41, 0x00, 0x10, 0x01, 0x41, 0x00, 0x0b
  ]));
}

test('tty_set_mode ignores pipe handles and restores inherited child mode on exit', async () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const kwemuModule = makeTtyModeKwemuModule();
  const host = await washmhost({ test: true, memory, cwd: '/home/user', kwemuModule });
  const { env, hostState } = host;
  await host.fs.putEntry({ path: '/home', type: 'dir', mode: 0o755 });
  await host.fs.putEntry({ path: '/home/user', type: 'dir', mode: 0o755 });
  const elf = new Uint8Array(20);
  elf.set([0x7f, 0x45, 0x4c, 0x46, 2, 1]);
  elf[18] = 183;
  await host.fs.putEntry({ path: '/home/user/tty.elf', type: 'file', mode: 0o755, content: elf, size: elf.length });

  const pipeHandle = hostState.allocHandle({ type: 'pipe_r' });
  env.tty_set_mode(pipeHandle, 1);
  assert.equal(hostState.rawTtyMode, 0);

  const spawn = async (stdio) => {
    const config = new TextEncoder().encode(`/home/user/tty.elf\0\0\0\0${stdio.join('\0')}\0\0`);
    new Uint8Array(memory.buffer, 512, config.length).set(config);
    env.process_spawn(64, 512, config.length);
    const view = new DataView(memory.buffer);
    for (let i = 0; i < 100; i++) {
      hostState.drainQueue();
      if ((view.getUint32(64, true) & FLAG_COMPLETED) !== 0) break;
      await new Promise(resolve => setTimeout(resolve, 1));
    }
    assert.equal(view.getUint32(68, true), 0);
    const childHandle = view.getBigUint64(80, true) & 0xffffffffn;
    const child = hostState.getHandle(childHandle);
    for (let i = 0; i < 100 && !child.exited; i++) {
      await new Promise(resolve => setTimeout(resolve, 1));
    }
    assert.equal(child.exited, true);
  };

  await spawn(['pty']);
  assert.equal(hostState.rawTtyMode, 0);

  await spawn(['inherit', 'inherit', 'inherit']);
  assert.equal(hostState.rawTtyMode, 0);

  env.tty_set_mode(1n, 1);
  assert.equal(hostState.rawTtyMode, 1);
  env.tty_set_mode(1n, 0);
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

test('watch_read detects browser VFS changes and supports cancel', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  const bytes = new Uint8Array(mem.buffer);

  await fs.putEntry({ path: '/watchdir', type: 'dir', mode: 0o755, mtime: Date.now() });

  const openOv = 1248;
  const watchOv = 1280;
  const pathPtr = 1400;
  const bufPtr = 2048;
  const bufLen = 512;
  const dirBytes = new TextEncoder().encode('/watchdir');
  bytes.set(dirBytes, pathPtr);

  env.path_open(openOv, pathPtr, dirBytes.length, 0x2000);
  for (let i = 0; i < 50 && hostState.completionQueue.length === 0; i++) {
    await new Promise(resolve => setTimeout(resolve, 5));
  }
  hostState.drainQueue();
  assert.equal(view.getUint32(openOv + 4, true), wasiSuccess);
  const dirHandle = view.getBigUint64(openOv + 16, true);

  // Cancel test
  env.watch_read(watchOv, dirHandle, bufPtr, bufLen);
  assert.equal(hostState.hasPending(), true);
  assert.equal(hostState.cancelOp(watchOv), true);
  assert.equal(hostState.hasPending(), false);
  assert.equal(view.getUint32(watchOv + 4, true), wasiECANCELED);

  // Real VFS mutation test
  view.setUint32(watchOv, 0, true);
  view.setUint32(watchOv + 4, 0, true);
  env.watch_read(watchOv, dirHandle, bufPtr, bufLen);
  await fs.putEntry({ path: '/watchdir/note.txt', type: 'file', content: new TextEncoder().encode('hi'), size: 2, mode: 0o644, mtime: Date.now() });

  for (let i = 0; i < 50 && hostState.completionQueue.length === 0; i++) {
    await new Promise(resolve => setTimeout(resolve, 5));
  }
  assert.ok(hostState.completionQueue.length > 0, 'VFS putEntry should complete watch_read');
  hostState.drainQueue();
  assert.equal(view.getUint32(watchOv, true), FLAG_COMPLETED);
  assert.equal(view.getUint32(watchOv + 4, true), wasiSuccess);
  const written = Number(view.getBigUint64(watchOv + 16, true));
  assert.ok(written >= 16);
  const events = view.getUint32(bufPtr, true);
  const pathLen = view.getUint32(bufPtr + 8, true);
  assert.ok(events !== 0);
  const name = new TextDecoder().decode(bytes.subarray(bufPtr + 16, bufPtr + 16 + pathLen));
  assert.equal(name, 'note.txt');

  env.handle_close(dirHandle);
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
  // Prefer built .html vegetables (current release format), with legacy .sh/.bat fallbacks
  const vegCandidates = [
    path.join('dist', 'kabibi.html'),
    path.join('dist', 'trivial.html'),
    path.join('dist', 'mohab.html'),
    path.join('dist', 'demo.html'),
    'kabibi.html',
    'trivial.html',
    'mohab.html',
    'demo.html',
    path.join('kabibi', 'vscode', 'kabibi.html'),
    'kabibi.sh',
    'trivial.sh',
    'mohab.sh',
    'demo.sh',
    path.join('dist', 'kabibi.sh'),
    path.join('dist', 'trivial.sh'),
    path.join('dist', 'mohab.sh'),
    path.join('dist', 'demo.sh'),
    'trivial.bat',
    'mohab.bat',
    'demo.bat',
    'kabibi.bat',
    path.join('dist', 'trivial.bat'),
    path.join('dist', 'mohab.bat'),
    path.join('dist', 'demo.bat'),
    path.join('dist', 'kabibi.bat')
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

test('loadVegetable tries relative candidate first and falls back to dist, and supports late terminal attachment', async () => {
  assert.deepEqual(Array.from(normalizeVegetableCandidates('kabibi.sh')), ['./kabibi.sh', './dist/kabibi.sh']);
  assert.deepEqual(Array.from(normalizeVegetableCandidates('./kabibi.sh')), ['./kabibi.sh', './dist/kabibi.sh']);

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
    if (url === './kabibi.sh') {
      return { ok: false, status: 404 };
    }
    if (url === './dist/kabibi.sh') {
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

  const controller = await loadVegetable('kabibi.sh', { fetch: fakeFetch });
  assert.deepEqual(requestedUrls, ['./kabibi.sh', './dist/kabibi.sh']);
  assert.equal(getActiveHost(), controller);
  assert.equal(controller.getLoadedWasmURL(), './dist/kabibi.sh');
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
  const kwemuDir = pathMod.resolve(here, '../../kwemu');
  execFileSync('zig', ['build'], { cwd: kwemuDir, stdio: 'inherit' });
  const kwemuBytes = await fsMod.readFile(pathMod.join(kwemuDir, 'zig-out', 'bin', 'kwemu.wasm'));
  const fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-kwemu-'));
  const elfPath = path.join(fixtureDir, 'hello-a64.elf');
  let elfBytes;
  try {
    execFileSync('zig', [
      'cc',
      '-target', 'aarch64-linux-musl',
      '-O2',
      '-static',
      pathMod.join(kwemuDir, 'testdata', 'hello.c'),
      '-o', elfPath
    ], { stdio: 'inherit' });
    elfBytes = await fsMod.readFile(elfPath);
  } finally {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  }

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

// ── Virtual Network (Loopback + Own-IP TCP & HTTP/TLS-MITM Proxy) Tests ──────
function makeAsyncOpHelpers(memory, hostState) {
  const view = new DataView(memory.buffer);
  const enc = new TextEncoder();
  const dec = new TextDecoder();

  const waitOp = async (ovPtr, timeoutMs = 2000) => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      hostState.drainQueue();
      if ((view.getUint32(ovPtr, true) & FLAG_COMPLETED) !== 0) {
        return {
          err: view.getUint32(ovPtr + 4, true),
          cont: view.getBigUint64(ovPtr + 8, true),
          ext: view.getBigUint64(ovPtr + 16, true)
        };
      }
      await new Promise((r) => setTimeout(r, 2));
    }
    throw new Error(`timed out waiting for overlapped op at ${ovPtr}`);
  };

  const resetOv = (ovPtr) => {
    new Uint8Array(memory.buffer, ovPtr, 24).fill(0);
  };

  const writeStr = (ptr, text) => {
    const bytes = enc.encode(text);
    new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
    return bytes.length;
  };

  const readBytes = (ptr, len) => new Uint8Array(memory.buffer, ptr, len).slice();

  return { view, enc, dec, waitOp, resetOv, writeStr, readBytes };
}

test('net_lookup emits binary Rusticated wire format and default env sets HTTP_PROXY/HTTPS_PROXY/NO_PROXY', async () => {
  const memory = new WebAssembly.Memory({ initial: 2 });
  const host = await washmhost({ test: true, memory });
  const { env, hostState } = host;
  const { view, dec, waitOp, resetOv, writeStr, readBytes } = makeAsyncOpHelpers(memory, hostState);

  // Check default env contains proxy defaults
  const packed = env.get_env(0, 0);
  const envLen = Number(packed & 0xffffffffn);
  env.get_env(4096, envLen);
  const envEntries = dec.decode(readBytes(4096, envLen)).split('\0').filter(Boolean);
  assert.ok(envEntries.includes('HTTP_PROXY=http://10.0.0.2:8080'));
  assert.ok(envEntries.includes('HTTPS_PROXY=http://10.0.0.2:8080'));
  assert.ok(envEntries.includes('NO_PROXY=localhost,127.0.0.1,::1,10.0.0.1,rusticated-browser'));

  // Explicit empty HTTP_PROXY is preserved when caller overrides it
  const customHost = await washmhost({ test: true, memory, env: { HTTP_PROXY: '', FOO: 'bar' } });
  const packed2 = customHost.env.get_env(0, 0);
  const envLen2 = Number(packed2 & 0xffffffffn);
  customHost.env.get_env(8192, envLen2);
  const envEntries2 = dec.decode(readBytes(8192, envLen2)).split('\0').filter(Boolean);
  assert.ok(envEntries2.includes('HTTP_PROXY='));
  assert.ok(envEntries2.includes('HTTPS_PROXY=http://10.0.0.2:8080'));

  const lookup = async (name, outLen = 256) => {
    resetOv(64);
    const nLen = writeStr(256, name);
    env.net_lookup(64, 256, nLen, 512, outLen);
    return waitOp(64);
  };

  // localhost -> [totalSize=13][count=1][af=4][127,0,0,1]
  let res = await lookup('localhost');
  assert.equal(res.err, wasiSuccess);
  assert.equal(Number(res.ext), 13);
  assert.equal(view.getUint32(512, true), 13);
  assert.equal(view.getUint32(516, true), 1);
  assert.equal(view.getUint8(520), 4);
  assert.deepEqual(Array.from(readBytes(521, 4)), [127, 0, 0, 1]);

  // rusticated-browser (own IP) -> 10.0.0.1
  res = await lookup('rusticated-browser');
  assert.equal(res.err, wasiSuccess);
  assert.deepEqual(Array.from(readBytes(521, 4)), [10, 0, 0, 1]);

  // proxy -> 10.0.0.2
  res = await lookup('proxy');
  assert.equal(res.err, wasiSuccess);
  assert.deepEqual(Array.from(readBytes(521, 4)), [10, 0, 0, 2]);

  // ::1 -> IPv6 af=6, totalSize=25
  res = await lookup('::1');
  assert.equal(res.err, wasiSuccess);
  assert.equal(Number(res.ext), 25);
  assert.equal(view.getUint8(520), 6);
  assert.equal(readBytes(521, 16)[15], 1);

  // Small buffer still reports required totalSize in resultExt without overflowing
  res = await lookup('proxy', 4);
  assert.equal(res.err, wasiSuccess);
  assert.equal(Number(res.ext), 13);
  assert.equal(view.getUint32(512, true), 13);

  // Unknown external host -> EHOSTUNREACH
  res = await lookup('example.com');
  assert.equal(res.err, wasiEHOSTUNREACH);
});

test('virtual TCP supports servers and clients on wildcard, loopback, and own address', async () => {
  const memory = new WebAssembly.Memory({ initial: 2 });
  const host = await washmhost({ test: true, memory });
  const { env, hostState } = host;
  const { enc, dec, waitOp, resetOv, writeStr, readBytes } = makeAsyncOpHelpers(memory, hostState);

  const openNet = async (ovPtr, addr, port, flags) => {
    resetOv(ovPtr);
    const len = writeStr(256, addr);
    env.net_open(ovPtr, 256, len, port, flags);
    return waitOp(ovPtr);
  };

  // 1. Wildcard listen on ephemeral port 0 -> returns boundPort in continued
  const lnRes = await openNet(64, '', 0, 0);
  assert.equal(lnRes.err, wasiSuccess);
  const listenHandle = lnRes.ext;
  const boundPort = Number(lnRes.cont);
  assert.ok(boundPort >= 49152 && boundPort <= 65535);

  // Connect via own IP (10.0.0.1), loopback IPv4 (127.0.0.1), and uncompressed IPv6 ::1
  for (const targetAddr of ['10.0.0.1', '127.0.0.1', '0000:0000:0000:0000:0000:0000:0000:0001']) {
    resetOv(96);
    env.net_accept(96, listenHandle);

    const connRes = await openNet(128, targetAddr, boundPort, 1);
    assert.equal(connRes.err, wasiSuccess, `connect to ${targetAddr}:${boundPort} should succeed`);
    const clientHandle = connRes.ext;

    const accRes = await waitOp(96);
    assert.equal(accRes.err, wasiSuccess);
    const serverHandle = accRes.ext;

    // Client writes "hello world", server reads in 5-byte chunks (verifies leftover buffering)
    const msg = enc.encode('hello world');
    new Uint8Array(memory.buffer, 512, msg.length).set(msg);
    resetOv(160);
    env.write(160, clientHandle, 512, msg.length);
    assert.equal((await waitOp(160)).err, wasiSuccess);

    resetOv(192);
    env.read(192, serverHandle, 600, 5);
    const r1 = await waitOp(192);
    assert.equal(r1.err, wasiSuccess);
    assert.equal(dec.decode(readBytes(600, Number(r1.ext))), 'hello');

    resetOv(192);
    env.read(192, serverHandle, 600, 32);
    const r2 = await waitOp(192);
    assert.equal(r2.err, wasiSuccess);
    assert.equal(dec.decode(readBytes(600, Number(r2.ext))), ' world');

    // Cancel a pending read, then verify subsequent data is NOT lost
    resetOv(224);
    env.read(224, clientHandle, 700, 32);
    env.cancel(224);
    assert.equal((await waitOp(224)).err, wasiECANCELED);

    const reply = enc.encode('pong!');
    new Uint8Array(memory.buffer, 512, reply.length).set(reply);
    resetOv(160);
    env.write(160, serverHandle, 512, reply.length);
    assert.equal((await waitOp(160)).err, wasiSuccess);

    resetOv(224);
    env.read(224, clientHandle, 700, 32);
    const r3 = await waitOp(224);
    assert.equal(r3.err, wasiSuccess);
    assert.equal(dec.decode(readBytes(700, Number(r3.ext))), 'pong!');

    // Closing server produces EOF (0 bytes) on client, and write fails with EPIPE
    env.handle_close(serverHandle);
    resetOv(224);
    env.read(224, clientHandle, 700, 32);
    const eof = await waitOp(224);
    assert.equal(eof.err, wasiSuccess);
    assert.equal(Number(eof.ext), 0);

    resetOv(160);
    env.write(160, clientHandle, 512, reply.length);
    assert.equal((await waitOp(160)).err, wasiEPIPE);
    env.handle_close(clientHandle);
  }
  env.handle_close(listenHandle);

  // 2. Scope isolation: own-IP listener (10.0.0.1:9100) vs loopback (127.0.0.1:9100)
  const ownLn = await openNet(64, '10.0.0.1', 9100, 0);
  assert.equal(ownLn.err, wasiSuccess);
  // Duplicate own-IP bind -> EADDRINUSE
  assert.equal((await openNet(96, '10.0.0.1', 9100, 0)).err, wasiEADDRINUSE);
  // Wildcard bind on same port -> EADDRINUSE
  assert.equal((await openNet(96, '0.0.0.0', 9100, 0)).err, wasiEADDRINUSE);
  // Loopback connect fails when only own-IP is listening -> ECONNREFUSED
  assert.equal((await openNet(96, '127.0.0.1', 9100, 1)).err, wasiECONNREFUSED);
  // Separate loopback listener on same port succeeds
  const loLn = await openNet(96, '127.0.0.1', 9100, 0);
  assert.equal(loLn.err, wasiSuccess);
  // Binding proxy IP -> EADDRNOTAVAIL
  assert.equal((await openNet(128, '10.0.0.2', 9100, 0)).err, wasiEADDRNOTAVAIL);
  // Connecting to arbitrary external IP -> EHOSTUNREACH
  assert.equal((await openNet(128, '93.184.216.34', 80, 1)).err, wasiEHOSTUNREACH);
  // UDP -> ENOTSUP
  assert.equal((await openNet(128, '127.0.0.1', 9100, 5)).err, wasiENOTSUP);

  // Closing listener wakes pending accept with ECONNABORTED
  resetOv(160);
  env.net_accept(160, ownLn.ext);
  env.handle_close(ownLn.ext);
  assert.equal((await waitOp(160)).err, wasiECONNABORTED);
  env.handle_close(loLn.ext);
});

test('virtual HTTP proxy forwards plain HTTP/1.1 requests to fetch(), strips Content-Encoding, handles keep-alive, 502, and abort on close', async () => {
  const seen = [];
  let abortedInFlight = false;
  const fakeFetch = async (url, init) => {
    seen.push({
      url,
      method: init.method,
      headers: Object.fromEntries(init.headers.entries()),
      body: init.body ? new TextDecoder().decode(init.body) : ''
    });

    if (url === 'http://example.com/stream') {
      const bodyStream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode('chunk-one-'));
          controller.enqueue(new TextEncoder().encode('chunk-two'));
          controller.close();
        }
      });
      return {
        status: 200,
        statusText: 'OK',
        headers: new Headers({
          'Content-Type': 'text/plain',
          'Content-Encoding': 'gzip',
          'Content-Length': '9999',
          'X-Upstream': 'yes'
        }),
        body: bodyStream
      };
    }

    if (url === 'http://example.com/upload') {
      const text = new TextDecoder().decode(init.body);
      return new Response(`echo:${text}`, { status: 201, statusText: 'Created', headers: { 'X-Method': init.method } });
    }

    if (url === 'http://blocked.example/cors') {
      throw new TypeError('Failed to fetch (CORS)');
    }

    if (url === 'http://slow.example/hang') {
      return new Promise((_resolve, reject) => {
        init.signal.addEventListener('abort', () => {
          abortedInFlight = true;
          reject(Object.assign(new Error('Aborted'), { name: 'AbortError' }));
        });
      });
    }

    throw new Error(`unexpected URL ${url}`);
  };

  const memory = new WebAssembly.Memory({ initial: 2 });
  const host = await washmhost({ test: true, memory, fetch: fakeFetch });
  const { env, hostState } = host;
  const { enc, dec, waitOp, resetOv, writeStr, readBytes } = makeAsyncOpHelpers(memory, hostState);

  const connectProxy = async () => {
    resetOv(64);
    const len = writeStr(256, '10.0.0.2');
    env.net_open(64, 256, len, 8080, 1);
    const res = await waitOp(64);
    assert.equal(res.err, wasiSuccess);
    return res.ext;
  };

  const sendAll = async (handle, str) => {
    const bytes = enc.encode(str);
    new Uint8Array(memory.buffer, 1024, bytes.length).set(bytes);
    resetOv(96);
    env.write(96, handle, 1024, bytes.length);
    assert.equal((await waitOp(96)).err, wasiSuccess);
  };

  const readUntilMatch = async (handle, marker) => {
    let acc = '';
    for (let i = 0; i < 64 && !acc.includes(marker); i++) {
      resetOv(128);
      env.read(128, handle, 4096, 4096);
      const r = await waitOp(128);
      assert.equal(r.err, wasiSuccess);
      const n = Number(r.ext);
      if (n === 0) break;
      acc += dec.decode(readBytes(4096, n));
    }
    return acc;
  };

  // 1. Keep-alive connection: GET (streaming, stripped Content-Encoding/Length) then chunked POST
  const h1 = await connectProxy();
  await sendAll(
    h1,
    'GET http://example.com/stream HTTP/1.1\r\n' +
    'Host: example.com\r\n' +
    'Proxy-Connection: keep-alive\r\n' +
    'X-Custom: abc\r\n\r\n'
  );
  const resp1 = await readUntilMatch(h1, '0\r\n\r\n');
  assert.match(resp1, /^HTTP\/1\.1 200 OK\r\n/);
  assert.match(resp1, /x-upstream: yes\r\n/i);
  assert.match(resp1, /Transfer-Encoding: chunked\r\n/i);
  assert.doesNotMatch(resp1, /content-encoding:/i);
  assert.doesNotMatch(resp1, /content-length:/i);
  assert.ok(resp1.includes('a\r\nchunk-one-\r\n9\r\nchunk-two\r\n0\r\n\r\n'));

  await sendAll(
    h1,
    'POST http://example.com/upload HTTP/1.1\r\n' +
    'Host: example.com\r\n' +
    'Transfer-Encoding: chunked\r\n' +
    'Connection: close\r\n\r\n' +
    '5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n'
  );
  const resp2 = await readUntilMatch(h1, '0\r\n\r\n');
  assert.match(resp2, /^HTTP\/1\.1 201 Created\r\n/);
  assert.ok(resp2.includes('echo:hello world'));
  assert.equal(seen[0].headers['x-custom'], 'abc');
  assert.equal(seen[0].headers['proxy-connection'], undefined);
  assert.equal(seen[1].body, 'hello world');
  env.handle_close(h1);

  // 2. fetch() failure -> 502 Bad Gateway
  const h2 = await connectProxy();
  await sendAll(h2, 'GET http://blocked.example/cors HTTP/1.1\r\nHost: blocked.example\r\n\r\n');
  const resp502 = await readUntilMatch(h2, 'Failed to fetch (CORS)');
  assert.match(resp502, /^HTTP\/1\.1 502 Bad Gateway\r\n/);
  env.handle_close(h2);

  // 3. handle_close aborts in-flight fetch()
  const h3 = await connectProxy();
  await sendAll(h3, 'GET http://slow.example/hang HTTP/1.1\r\nHost: slow.example\r\n\r\n');
  await new Promise((r) => setTimeout(r, 20));
  env.handle_close(h3);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(abortedInFlight, true);
});

test('virtual HTTP proxy supports CONNECT + TLS 1.3 MITM (X25519 and P-256 HRR) with net_cert_verify', async () => {
  const requested = [];
  const fakeFetch = async (url, init) => {
    requested.push({ url, method: init.method, auth: init.headers.get('authorization') });
    return new Response(JSON.stringify({ ok: true, url }), {
      status: 200,
      headers: { 'Content-Type': 'application/json' }
    });
  };

  const memory = new WebAssembly.Memory({ initial: 4 });
  const host = await washmhost({ test: true, memory, fetch: fakeFetch });
  const { env, hostState } = host;
  const { view, enc, dec, waitOp, resetOv, writeStr, readBytes } = makeAsyncOpHelpers(memory, hostState);

  const runMitmRoundtrip = async (tlsExtraOpts, pathSuffix) => {
    // Connect to proxy 10.0.0.2:8080
    resetOv(64);
    const addrLen = writeStr(256, '10.0.0.2');
    env.net_open(64, 256, addrLen, 8080, 1);
    const openRes = await waitOp(64);
    assert.equal(openRes.err, wasiSuccess);
    const handle = openRes.ext;

    // Send CONNECT
    const connectReq = enc.encode('CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n');
    new Uint8Array(memory.buffer, 512, connectReq.length).set(connectReq);
    resetOv(96);
    env.write(96, handle, 512, connectReq.length);
    assert.equal((await waitOp(96)).err, wasiSuccess);

    // Read 200 Connection Established
    resetOv(128);
    env.read(128, handle, 1024, 512);
    const connResp = await waitOp(128);
    assert.equal(connResp.err, wasiSuccess);
    assert.equal(dec.decode(readBytes(1024, Number(connResp.ext))), 'HTTP/1.1 200 Connection Established\r\n\r\n');

    // Bridge WASM handle <-> Node Duplex so real OpenSSL tls.connect drives the handshake
    let pumping = false;
    let duplexClosed = false;
    const duplex = new Duplex({
      read() {
        if (pumping || duplexClosed) return;
        pumping = true;
        (async () => {
          try {
            while (!duplexClosed) {
              resetOv(160);
              env.read(160, handle, 8192, 16384);
              const r = await waitOp(160, 5000);
              if (r.err !== wasiSuccess || Number(r.ext) === 0) {
                duplex.push(null);
                break;
              }
              const chunk = Buffer.from(readBytes(8192, Number(r.ext)));
              if (!duplex.push(chunk)) break;
            }
          } finally {
            pumping = false;
          }
        })();
      },
      write(chunk, _encoding, cb) {
        (async () => {
          try {
            const bytes = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
            let off = 0;
            while (off < bytes.length) {
              const take = Math.min(16384, bytes.length - off);
              new Uint8Array(memory.buffer, 32768, take).set(bytes.subarray(off, off + take));
              resetOv(192);
              env.write(192, handle, 32768, take);
              const w = await waitOp(192, 5000);
              if (w.err !== wasiSuccess) throw new Error(`write errno ${w.err}`);
              off += take;
            }
            cb();
          } catch (err) {
            cb(err);
          }
        })();
      },
      final(cb) {
        duplexClosed = true;
        env.handle_close(handle);
        cb();
      }
    });

    const tlsSocket = tls.connect({
      socket: duplex,
      servername: 'api.example.com',
      ALPNProtocols: ['h2', 'http/1.1'],
      rejectUnauthorized: false,
      minVersion: 'TLSv1.3',
      maxVersion: 'TLSv1.3',
      ...tlsExtraOpts
    });

    await new Promise((resolve, reject) => {
      tlsSocket.once('secureConnect', resolve);
      tlsSocket.once('error', reject);
    });

    assert.equal(tlsSocket.getProtocol(), 'TLSv1.3');
    assert.equal(tlsSocket.alpnProtocol, 'http/1.1');

    // Verify net_cert_verify approves the presented MITM cert DER and rejects unrelated DER
    const peerCert = tlsSocket.getPeerCertificate(true);
    assert.ok(peerCert && peerCert.raw && peerCert.raw.length > 0);
    const certDer = new Uint8Array(peerCert.raw);

    const callVerify = async (der) => {
      const nameLen = writeStr(256, 'api.example.com');
      const chainBuf = new Uint8Array(8 + der.length);
      const cv = new DataView(chainBuf.buffer);
      cv.setUint32(0, 1, true);
      cv.setUint32(4, der.length, true);
      chainBuf.set(der, 8);
      new Uint8Array(memory.buffer, 50000, chainBuf.length).set(chainBuf);
      resetOv(224);
      env.net_cert_verify(224, 256, nameLen, 50000, chainBuf.length);
      return waitOp(224);
    };

    const okVerify = await callVerify(certDer);
    assert.equal(okVerify.err, wasiSuccess);
    assert.equal(okVerify.ext, 1n);

    const bogusDer = certDer.slice();
    bogusDer[bogusDer.length - 1] ^= 0xff;
    const badVerify = await callVerify(bogusDer);
    assert.equal(badVerify.err, wasiSuccess);
    assert.equal(badVerify.ext, 0n);

    // Send encrypted HTTP/1.1 request over TLS and read response
    tlsSocket.write(
      `GET ${pathSuffix} HTTP/1.1\r\n` +
      `Host: api.example.com\r\n` +
      `Authorization: Bearer tok123\r\n` +
      `Connection: close\r\n\r\n`
    );

    const chunks = [];
    await new Promise((resolve, reject) => {
      tlsSocket.on('data', (d) => chunks.push(d));
      tlsSocket.once('end', resolve);
      tlsSocket.once('error', reject);
    });
    tlsSocket.destroy();
    duplexClosed = true;
    env.handle_close(handle);

    return Buffer.concat(chunks).toString('utf8');
  };

  // Test 1: Default X25519 key share
  const respX25519 = await runMitmRoundtrip({ ecdhCurve: 'X25519' }, '/v1/ping');
  assert.match(respX25519, /^HTTP\/1\.1 200 OK\r\n/);
  assert.ok(respX25519.includes('"url":"https://api.example.com/v1/ping"'));

  // Test 2: Direct P-256 key share
  const respP256 = await runMitmRoundtrip({ ecdhCurve: 'prime256v1' }, '/v1/p256');
  assert.match(respP256, /^HTTP\/1\.1 200 OK\r\n/);
  assert.ok(respP256.includes('"url":"https://api.example.com/v1/p256"'));

  // Test 3: HelloRetryRequest path (client initially offers secp384r1, server retries to P-256)
  const respHrr = await runMitmRoundtrip({ ecdhCurve: 'secp384r1:prime256v1' }, '/v1/hrr');
  assert.match(respHrr, /^HTTP\/1\.1 200 OK\r\n/);
  assert.ok(respHrr.includes('"url":"https://api.example.com/v1/hrr"'));

  assert.deepEqual(requested, [
    { url: 'https://api.example.com/v1/ping', method: 'GET', auth: 'Bearer tok123' },
    { url: 'https://api.example.com/v1/p256', method: 'GET', auth: 'Bearer tok123' },
    { url: 'https://api.example.com/v1/hrr', method: 'GET', auth: 'Bearer tok123' }
  ]);
});

test('shallowMounts serves stat/readdir without fetching and lazy-loads on file access', async () => {
  const { zipBytes } = (() => {
    const name = Buffer.from('bin/go', 'utf8');
    const data = Buffer.from('ELF_GO_BIN', 'utf8');
    const lfh = Buffer.alloc(30 + name.length);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt32LE(data.length, 18);
    lfh.writeUInt32LE(data.length, 22);
    lfh.writeUInt16LE(name.length, 26);
    name.copy(lfh, 30);

    const cdfh = Buffer.alloc(46 + name.length);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE((3 << 8) | 20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt32LE(data.length, 20);
    cdfh.writeUInt32LE(data.length, 24);
    cdfh.writeUInt16LE(name.length, 28);
    cdfh.writeUInt32LE((0o100755 << 16) >>> 0, 38);
    cdfh.writeUInt32LE(0, 42);
    name.copy(cdfh, 46);

    const cdOffset = lfh.length + data.length;
    const eocd = Buffer.alloc(22);
    eocd.writeUInt32LE(0x06054b50, 0);
    eocd.writeUInt16LE(1, 8);
    eocd.writeUInt16LE(1, 10);
    eocd.writeUInt32LE(cdfh.length, 12);
    eocd.writeUInt32LE(cdOffset, 16);
    return { zipBytes: Buffer.concat([lfh, data, cdfh, eocd]) };
  })();

  // Minimal WASM module with exported memory and _start() {}
  const minimalWasm = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x03, 0x02, 0x01, 0x00,
    0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x13, 0x02,
    0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
    0x06, 0x5f, 0x73, 0x74, 0x61, 0x72, 0x74, 0x00, 0x00,
    0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b
  ]);

  const fetchedUrls = [];
  const tcEvents = [];
  const host = await washmhost({
    wasm: await WebAssembly.compile(minimalWasm),
    caches: null,
    toolchainBaseUrl: 'https://tc.test/',
    shallowMounts: [
      {
        toolchain: 'go',
        mountPath: '/opt/go',
        entries: [
          { p: '/opt/go/bin', k: 2, m: 0o755 },
          { p: '/opt/go/bin/go', k: 1, m: 0o755, s: 10, t: 1234 }
        ]
      }
    ],
    fetch: async (url) => {
      fetchedUrls.push(url);
      return new Response(zipBytes, { status: 200 });
    }
  });
  host.onToolchainChange((tc) => tcEvents.push(tc));

  assert.equal(fetchedUrls.length, 0);
  assert.equal(host.isToolchainsReady(), true);

  const fs = host.getFS();
  const stat = await fs.statEntry('/opt/go/bin/go');
  assert.equal(stat.type, 'file');
  assert.equal(stat.size, 10);
  assert.equal(stat.mtime, 1234000);
  assert.equal(fetchedUrls.length, 0);

  const entries = await fs.readdir('/opt/go/bin');
  assert.deepEqual(Array.from(entries, (entry) => entry.path), ['/opt/go/bin/go']);
  assert.equal(fetchedUrls.length, 0);

  // Reading the shallow file must trigger a fetch and return the archive's bytes.
  const file = await fs.getEntry('/opt/go/bin/go');
  assert.equal(new TextDecoder().decode(file.content), 'ELF_GO_BIN');
  assert.deepEqual(fetchedUrls, ['https://tc.test/go.zip']);
  assert.deepEqual(tcEvents, ['go', null]);
});

test('shallowMounts on / lazy-loads owned prefixes and keeps loading indicator active across concurrent fetches', async () => {
  const makeZip = (filePath, fileText) => {
    const name = Buffer.from(filePath, 'utf8');
    const data = Buffer.from(fileText, 'utf8');
    const lfh = Buffer.alloc(30 + name.length);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt32LE(data.length, 18);
    lfh.writeUInt32LE(data.length, 22);
    lfh.writeUInt16LE(name.length, 26);
    name.copy(lfh, 30);

    const cdfh = Buffer.alloc(46 + name.length);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE((3 << 8) | 20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt32LE(data.length, 20);
    cdfh.writeUInt32LE(data.length, 24);
    cdfh.writeUInt16LE(name.length, 28);
    cdfh.writeUInt32LE((0o100755 << 16) >>> 0, 38);
    cdfh.writeUInt32LE(0, 42);
    name.copy(cdfh, 46);

    const cdOffset = lfh.length + data.length;
    const eocd = Buffer.alloc(22);
    eocd.writeUInt32LE(0x06054b50, 0);
    eocd.writeUInt16LE(1, 8);
    eocd.writeUInt16LE(1, 10);
    eocd.writeUInt32LE(cdfh.length, 12);
    eocd.writeUInt32LE(cdOffset, 16);
    return Buffer.concat([lfh, data, cdfh, eocd]);
  };

  const minimalWasm = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x03, 0x02, 0x01, 0x00,
    0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x13, 0x02,
    0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
    0x06, 0x5f, 0x73, 0x74, 0x61, 0x72, 0x74, 0x00, 0x00,
    0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b
  ]);

  let releaseZig;
  const zigGate = new Promise((r) => { releaseZig = r; });
  const tcEvents = [];
  const host = await washmhost({
    wasm: await WebAssembly.compile(minimalWasm),
    caches: null,
    toolchainBaseUrl: 'https://tc.test/',
    shallowMounts: [
      { toolchain: 'c', mountPath: '/', entries: [{ p: '/usr/bin', k: 2, m: 0o755 }] },
      { toolchain: 'node', mountPath: '/', entries: [{ p: '/usr/bin', k: 2, m: 0o755 }] },
      { toolchain: 'zig', mountPath: '/opt/zig', entries: [{ p: '/opt/zig/zig', k: 1, m: 0o755, s: 3 }] }
    ],
    fetch: async (url) => {
      if (url.endsWith('/crt-musl.zip')) return new Response(makeZip('usr/include/stdio.h', 'STDIO'), { status: 200 });
      if (url.endsWith('/node.zip')) return new Response(makeZip('usr/lib/node_modules/npm/bin/npm-cli.js', 'NPM_CLI'), { status: 200 });
      if (url.endsWith('/zig.zip')) {
        await zigGate;
        return new Response(makeZip('zig', 'ZIG_BIN'), { status: 200 });
      }
      throw new Error('unexpected url: ' + url);
    }
  });
  host.onToolchainChange((tc) => tcEvents.push(tc));

  const fs = host.getFS();
  const pZig = fs.getEntry('/opt/zig/zig');
  const pNpm = fs.getEntry('/usr/lib/node_modules/npm/bin/npm-cli.js');
  const npmFile = await pNpm;
  assert.equal(new TextDecoder().decode(npmFile.content), 'NPM_CLI');
  // zig is still in flight, so the loading indicator must NOT have transitioned to null yet.
  assert.notEqual(tcEvents[tcEvents.length - 1], null);

  releaseZig();
  const zigFile = await pZig;
  assert.equal(new TextDecoder().decode(zigFile.content), 'ZIG_BIN');
  assert.equal(tcEvents[tcEvents.length - 1], null);
});

test('userland mount_open, mount_read (with EMSGSIZE), mount_reply, cancel, and handle_close unmount in browser', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState } = host;
  const view = new DataView(mem.buffer);
  const bytes = new Uint8Array(mem.buffer);
  const enc = new TextEncoder();

  const flush = () => {
    while (hostState.completionQueue.length > 0) hostState.completionQueue.shift()();
  };

  // mount_open("/mnt/um", MOUNT_FLAG_READONLY)
  const mpBytes = enc.encode('/mnt/um');
  bytes.set(mpBytes, 256);
  env.mount_open(0, 256, mpBytes.length, 1);
  flush();
  assert.equal(view.getUint32(4, true), 0);
  const mountHandle = view.getBigUint64(16, true);
  assert.ok(mountHandle >= 3n);

  // Generic read/write on mount_handle fails with EINVAL (28)
  view.setUint32(32, 0, true);
  env.read(32, mountHandle, 512, 64);
  flush();
  assert.equal(view.getUint32(36, true), 28);
  view.setUint32(32, 0, true);
  env.write(32, mountHandle, 512, 64);
  flush();
  assert.equal(view.getUint32(36, true), 28);

  // Readonly mount rejects path_mkdir with EROFS (69)
  const mkBytes = enc.encode('/mnt/um/sub');
  bytes.set(mkBytes, 300);
  view.setUint32(32, 0, true);
  env.path_mkdir(32, 300, mkBytes.length, 0o755);
  flush();
  assert.equal(view.getUint32(36, true), 69);

  // Caller submits path_stat("/mnt/um/hello.txt")
  const stBytes = enc.encode('/mnt/um/hello.txt');
  bytes.set(stBytes, 300);
  view.setUint32(64, 0, true);
  env.path_stat(64, 300, stBytes.length, 0, 1024, 112);

  // Short mount_read returns EMSGSIZE (35) with required frame size in continued, keeping frame queued
  view.setUint32(96, 0, true);
  env.mount_read(96, mountHandle, 1536, 16);
  flush();
  assert.equal(view.getUint32(100, true), 35);
  const needed = Number(view.getBigUint64(104, true));
  assert.equal(needed, 40 + 'hello.txt'.length);

  // Retry mount_read with sufficient buffer succeeds
  view.setUint32(96, 0, true);
  env.mount_read(96, mountHandle, 1536, 256);
  flush();
  assert.equal(view.getUint32(100, true), 0);
  assert.equal(Number(view.getBigUint64(112, true)), needed);
  const reqId = view.getBigUint64(1536, true);
  assert.equal(bytes[1536 + 36], 1); // MOUNT_OP_STAT

  // Reply with 112-byte AbiStat (size = 99, kind = 1)
  const repPtr = 2048;
  bytes.fill(0, repPtr, repPtr + 24 + 112);
  view.setBigUint64(repPtr, reqId, true);
  view.setBigUint64(repPtr + 8, 0n, true);
  view.setUint32(repPtr + 16, 0, true);
  view.setUint32(repPtr + 20, 112, true);
  view.setUint32(repPtr + 24, 1, true);
  view.setBigUint64(repPtr + 24 + 16, 99n, true);
  view.setUint32(128, 0, true);
  env.mount_reply(128, mountHandle, repPtr, 24 + 112);
  flush();
  assert.equal(view.getUint32(132, true), 0);
  assert.equal(view.getUint32(68, true), 0);
  assert.equal(Number(view.getBigUint64(80, true)), 112);
  assert.equal(view.getBigUint64(1024 + 16, true), 99n);

  // Cancel pending caller op
  view.setUint32(64, 0, true);
  env.path_stat(64, 300, stBytes.length, 0, 1024, 112);
  env.cancel(64);
  flush();
  assert.equal(view.getUint32(68, true), 11);

  // handle_close unmounts and fails pending caller op with ENOENT (44)
  view.setUint32(64, 0, true);
  env.path_stat(64, 300, stBytes.length, 0, 1024, 112);
  env.handle_close(mountHandle);
  flush();
  assert.equal(view.getUint32(68, true), 44);
  assert.equal(hostState.userMounts.length, 0);
});

test('userland mounts appear in parent dir_read, synthesize ancestors, unmount cleanly, and keep /dev/eval accessible', async () => {
  const mem = new WebAssembly.Memory({ initial: 1 });
  const host = await washmhost({ test: true, memory: mem });
  const { env, hostState, fs } = host;
  const view = new DataView(mem.buffer);
  const bytes = new Uint8Array(mem.buffer);
  const enc = new TextEncoder();
  const dec = new TextDecoder();

  const waitFlush = async () => {
    for (let i = 0; i < 20; i++) {
      while (hostState.completionQueue.length > 0) hostState.completionQueue.shift()();
      await Promise.resolve();
    }
    while (hostState.completionQueue.length > 0) hostState.completionQueue.shift()();
  };

  const decodeDirEntries = (ptr, len) => {
    const out = [];
    let off = 0;
    while (off < len) {
      const kind = bytes[ptr + off++];
      const nul = bytes.indexOf(0, ptr + off);
      if (nul < 0) break;
      out.push({ kind, name: dec.decode(bytes.subarray(ptr + off, nul)) });
      off = nul + 1 - ptr;
    }
    return out;
  };

  const readDirNames = async (dirPath) => {
    const pBytes = enc.encode(dirPath);
    bytes.set(pBytes, 256);
    view.setUint32(0, 0, true);
    env.path_open(0, 256, pBytes.length, 0, 0);
    await waitFlush();
    const err = view.getUint32(4, true);
    if (err !== 0) return { err, entries: [] };
    const dh = view.getBigUint64(16, true);
    view.setUint32(32, 0, true);
    env.dir_read(32, dh, 2048, 2048);
    await waitFlush();
    const rerr = view.getUint32(36, true);
    const n = Number(view.getBigUint64(48, true));
    env.handle_close(dh);
    return { err: rerr, entries: decodeDirEntries(2048, n) };
  };

  const statPath = async (p) => {
    const pBytes = enc.encode(p);
    bytes.set(pBytes, 256);
    view.setUint32(64, 0, true);
    env.path_stat(64, 256, pBytes.length, 0, 1024, 112);
    await waitFlush();
    return {
      err: view.getUint32(68, true),
      kind: view.getUint32(1024, true),
      mode: view.getUint32(1024 + 4, true)
    };
  };

  // Seed a real file inside /home/user so we verify merging, not replacing.
  await fs.putEntry({
    path: '/home/user/existing.txt',
    type: 'file',
    content: enc.encode('hi'),
    size: 2,
    mode: 0o644,
    mtime: Date.now()
  });

  // 1. Mount /home/user/proj and verify it merges into /home/user
  const projPath = enc.encode('/home/user/proj');
  bytes.set(projPath, 256);
  env.mount_open(0, 256, projPath.length, 0);
  await waitFlush();
  assert.equal(view.getUint32(4, true), 0);
  const projHandle = view.getBigUint64(16, true);

  const homeList = await readDirNames('/home/user');
  assert.equal(homeList.err, 0);
  assert.ok(homeList.entries.some((e) => e.name === 'existing.txt'));
  const projEntries = homeList.entries.filter((e) => e.name === 'proj');
  assert.equal(projEntries.length, 1);
  assert.equal(projEntries[0].kind, STAT_KIND_DIR);

  // 2. Mount multi-level /alpha/beta/gamma where neither /alpha nor /alpha/beta exist in IndexedDB
  const deepPath = enc.encode('/alpha/beta/gamma');
  bytes.set(deepPath, 256);
  env.mount_open(0, 256, deepPath.length, 0);
  await waitFlush();
  assert.equal(view.getUint32(4, true), 0);
  const deepHandle = view.getBigUint64(16, true);

  const alphaStat = await statPath('/alpha');
  assert.equal(alphaStat.err, 0);
  assert.equal(alphaStat.kind, STAT_KIND_DIR);

  const betaStat = await statPath('/alpha/beta');
  assert.equal(betaStat.err, 0);
  assert.equal(betaStat.kind, STAT_KIND_DIR);

  const alphaList = await readDirNames('/alpha');
  assert.equal(alphaList.err, 0);
  assert.deepEqual(alphaList.entries, [{ kind: STAT_KIND_DIR, name: 'beta' }]);

  const betaList = await readDirNames('/alpha/beta');
  assert.equal(betaList.err, 0);
  assert.deepEqual(betaList.entries, [{ kind: STAT_KIND_DIR, name: 'gamma' }]);

  // 3. Unmounting removes entries from parent listings and removes synthetic ancestors
  env.handle_close(deepHandle);
  env.handle_close(projHandle);
  await waitFlush();

  const homeAfter = await readDirNames('/home/user');
  assert.equal(homeAfter.entries.some((e) => e.name === 'proj'), false);
  const alphaAfter = await statPath('/alpha');
  assert.equal(alphaAfter.err, wasiENOENT);

  // 4. Mounting at "/" must not shadow /dev/eval
  const rootPath = enc.encode('/');
  bytes.set(rootPath, 256);
  env.mount_open(0, 256, rootPath.length, 0);
  await waitFlush();
  assert.equal(view.getUint32(4, true), 0);
  const rootHandle = view.getBigUint64(16, true);

  const evalStat = await statPath('/dev/eval');
  assert.equal(evalStat.err, 0);
  assert.equal(evalStat.kind, STAT_KIND_FILE);

  const evalPath = enc.encode('/dev/eval');
  bytes.set(evalPath, 256);
  view.setUint32(0, 0, true);
  env.path_open(0, 256, evalPath.length, 2, 0);
  await waitFlush();
  assert.equal(view.getUint32(4, true), 0);
  env.handle_close(view.getBigUint64(16, true));
  env.handle_close(rootHandle);
});

