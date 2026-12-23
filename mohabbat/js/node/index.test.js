import { test } from 'node:test';
import assert from 'node:assert/strict';
import { HostState, createNodeWashmhost, makeBrainImports, mapErrno, marshalStat, READ_FLAG_POSITIONAL, translatePath, WRITE_FLAG_POSITIONAL } from './index.js';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import tls from 'node:tls';

test('rusticated_debug follows the runtime verbosity setting', () => {
    const previousVerbose = process.env.MOHABBAT_VERBOSE;
    const previousError = console.error;
    const messages = [];
    const { env } = makeBrainImports(new HostState(), []);
    try {
        console.error = (...args) => messages.push(args);
        process.env.MOHABBAT_VERBOSE = '0';
        env.rusticated_debug(1);
        assert.equal(messages.length, 0);

        process.env.MOHABBAT_VERBOSE = '1';
        env.rusticated_debug(1);
        assert.equal(messages.length, 1);
    } finally {
        console.error = previousError;
        if (previousVerbose === undefined) delete process.env.MOHABBAT_VERBOSE;
        else process.env.MOHABBAT_VERBOSE = previousVerbose;
    }
});

async function waitForHostResult(host, memory, ovPtr) {
    for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
        await new Promise(resolve => setTimeout(resolve, 1));
    }
    host.drainQueue();
    return new DataView(memory.buffer).getUint32(ovPtr + 4, true);
}

function writeString(memory, ptr, value) {
    const bytes = new TextEncoder().encode(value);
    new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
    return bytes.length;
}

test('run restores inherited stdin raw mode during cleanup', async () => {
    const stdin = new PassThrough();
    stdin.isTTY = true;
    stdin.isRaw = true;
    stdin.setRawMode = (mode) => { stdin.isRaw = mode; };
    const host = createNodeWashmhost({
        stdin,
        stdout: new PassThrough(),
        stderr: new PassThrough()
    });
    const module = new WebAssembly.Module(new Uint8Array([
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0b, 0x02, 0x60, 0x02, 0x7e, 0x7f, 0x01, 0x7f, 0x60, 0x00, 0x01, 0x7f,
        0x02, 0x14, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x0c,
        0x74, 0x74, 0x79, 0x5f, 0x73, 0x65, 0x74, 0x5f, 0x6d, 0x6f, 0x64, 0x65, 0x00, 0x00,
        0x03, 0x02, 0x01, 0x01,
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x07, 0x10, 0x02, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
        0x03, 0x72, 0x75, 0x6e, 0x00, 0x01,
        0x0a, 0x0d, 0x01, 0x0b, 0x00, 0x42, 0x01, 0x41, 0x00, 0x10, 0x00, 0x1a, 0x41, 0x00, 0x0b
    ]));

    await host.run(module);
    assert.equal(stdin.isRaw, true);
});

test('marshalStat encodes the 112-byte Rusticated stat record', () => {
    const stat = marshalStat({
        mode: 0o100755n,
        size: 123n,
        mtimeNs: -1n,
        atimeNs: 2n,
        ctimeNs: 3n,
        birthtimeNs: 4n,
        nlink: 5n,
        ino: 6n,
        dev: 7n,
        rdev: 8n,
        blksize: 4096n,
        blocks: 9n,
        uid: 10n,
        gid: 11n,
        isFile: () => true,
        isDirectory: () => false,
        isSymbolicLink: () => false,
        isCharacterDevice: () => false,
        isBlockDevice: () => false,
        isFIFO: () => false,
        isSocket: () => false,
    });
    const view = new DataView(stat.buffer, stat.byteOffset, stat.byteLength);
    assert.equal(stat.byteLength, 112);
    assert.equal(view.getUint32(0, true), 1);
    assert.equal(view.getBigUint64(16, true), 123n);
    assert.equal(view.getBigInt64(24, true), -1n);
    assert.equal(view.getBigInt64(32, true), 2n);
    assert.equal(view.getBigInt64(40, true), 3n);
    assert.equal(view.getBigInt64(48, true), 4n);
    assert.equal(view.getBigUint64(56, true), 5n);
    assert.equal(view.getBigUint64(64, true), 6n);
    assert.equal(view.getBigUint64(72, true), 7n);
    assert.equal(view.getBigUint64(80, true), 8n);
    assert.equal(view.getBigInt64(88, true), 4096n);
    assert.equal(view.getBigInt64(96, true), 9n);
    assert.equal(view.getBigUint64(104, true) & (1n << 3n), 1n << 3n);
});

test('marshalStat exposes Windows directory execute bits like the Go host', () => {
    const stat = marshalStat({
        mode: 0o040666n,
        size: 0n,
        mtimeNs: 0n,
        atimeNs: 0n,
        ctimeNs: 0n,
        birthtimeNs: 0n,
        nlink: 1n,
        ino: 1n,
        dev: 1n,
        rdev: 0n,
        blksize: 4096n,
        blocks: 0n,
        uid: 0n,
        gid: 0n,
        isFile: () => false,
        isDirectory: () => true,
        isSymbolicLink: () => false,
        isCharacterDevice: () => false,
        isBlockDevice: () => false,
        isFIFO: () => false,
        isSocket: () => false,
    });
    const view = new DataView(stat.buffer, stat.byteOffset, stat.byteLength);
    const executeBits = view.getUint32(4, true) & 0o111;
    assert.equal(executeBits, process.platform === 'win32' ? 0o111 : 0);
});

test('writeOverlapped sets FLAG_COMPLETED', () => {
    const mem = new WebAssembly.Memory({ initial: 1 });
    const env = new HostState();
    env.memory = mem;
    const opId = env.registerOp(0);
    env.completeOp(0, opId, 0, 0, 42n);
    const view = new DataView(mem.buffer);
    assert.equal(view.getUint32(0, true), 1); // FLAG_COMPLETED
    assert.equal(view.getUint32(4, true), 0); // error
    assert.equal(view.getBigUint64(16, true), 42n); // resultExt
});

test('cancel ends a timer operation with ECANCELED and suppresses late completion', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const ovPtr = 32;

    env.timer_set(ovPtr, 10);
    assert.equal(host.hasPending(), true);
    env.cancel(ovPtr);
    assert.equal(host.hasPending(), false);
    assert.equal(view.getUint32(ovPtr, true), 1);
    assert.equal(view.getUint32(ovPtr + 4, true), 11);

    await new Promise(resolve => setTimeout(resolve, 25));
    host.drainQueue();
    assert.equal(view.getUint32(ovPtr, true), 1);
    assert.equal(view.getUint32(ovPtr + 4, true), 11);
});

test('system_info_wait is cancellable', () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const ovPtr = 32;

    env.system_info_wait(ovPtr);
    assert.equal(host.hasPending(), true);
    env.cancel(ovPtr);
    assert.equal(host.hasPending(), false);
    assert.equal(view.getUint32(ovPtr, true), 1);
    assert.equal(view.getUint32(ovPtr + 4, true), 11);
});

test('system_info_wait completes when the system context changes', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const ovPtr = 32;
    const systemContext = { locale: 'en-US', timeZone: 'UTC' };
    const originalDateTimeFormat = Intl.DateTimeFormat;

    Intl.DateTimeFormat = class {
        resolvedOptions() {
            return { ...systemContext };
        }
    };

    try {
        env.system_info_wait(ovPtr);
        systemContext.locale = 'fr-FR';
        for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 10));
        }

        assert.ok(host.completionQueue.length > 0, 'system-info change should enqueue completion');
        host.drainQueue();
        assert.equal(view.getUint32(ovPtr, true), 1);
        assert.equal(view.getUint32(ovPtr + 4, true), 0);
    } finally {
        if (host.hasPending()) host.cancelOp(ovPtr);
        host.drainQueue();
        Intl.DateTimeFormat = originalDateTimeFormat;
    }
});

test('watch_read detects file changes and supports cancel in Node', async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'rusticated-watch-'));
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const bytes = new Uint8Array(memory.buffer);

    const openOv = 32;
    const watchOv = 64;
    const pathPtr = 256;
    const bufPtr = 1024;
    const bufLen = 512;
    const dirBytes = Buffer.from(tmpDir, 'utf8');
    bytes.set(dirBytes, pathPtr);

    let dirHandle = 0n;
    try {
        env.path_open(openOv, pathPtr, dirBytes.length, 0x2000);
        for (let attempt = 0; attempt < 50 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 10));
        }
        host.drainQueue();
        assert.equal(view.getUint32(openOv + 4, true), 0);
        dirHandle = view.getBigUint64(openOv + 16, true);
        assert.ok(dirHandle >= 3n);

        // Test cancel on pending watch_read
        env.watch_read(watchOv, dirHandle, bufPtr, bufLen);
        assert.equal(host.hasPending(), true);
        env.cancel(watchOv);
        assert.equal(host.hasPending(), false);
        assert.equal(view.getUint32(watchOv + 4, true), 11); // ECANCELED

        // Arm real watch_read and create a file in tmpDir
        view.setUint32(watchOv, 0, true);
        view.setUint32(watchOv + 4, 0, true);
        env.watch_read(watchOv, dirHandle, bufPtr, bufLen);
        fs.writeFileSync(path.join(tmpDir, 'hello.txt'), 'world');

        for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 20));
        }
        assert.ok(host.completionQueue.length > 0, 'file creation should complete watch_read');
        host.drainQueue();
        assert.equal(view.getUint32(watchOv, true), 1);
        assert.equal(view.getUint32(watchOv + 4, true), 0);
        const written = Number(view.getBigUint64(watchOv + 16, true));
        assert.ok(written >= 16);
        const events = view.getUint32(bufPtr, true);
        const pathLen = view.getUint32(bufPtr + 8, true);
        assert.ok(events !== 0);
        const name = Buffer.from(bytes.subarray(bufPtr + 16, bufPtr + 16 + pathLen)).toString('utf8');
        assert.equal(name, 'hello.txt');
    } finally {
        if (host.hasPending()) host.cancelOp(watchOv);
        if (dirHandle >= 3n) env.handle_close(dirHandle);
        host.drainQueue();
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('get_platform_info includes the versioned system context', () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const ptr = 128;
    assert.equal(env.get_platform_info(ptr, 1328), 0);
    assert.equal(env.get_platform_info(ptr, 1327), 1);

    const view = new DataView(memory.buffer);
    assert.equal(view.getUint32(ptr + 936, true), 1);
    const decoder = new TextDecoder();
    assert.notEqual(decoder.decode(new Uint8Array(memory.buffer, ptr + 940, 64)).split('\0')[0], '');
});

test('cancel removes listeners for a pending pipe read and marks ECANCELED', () => {
      const memory = new WebAssembly.Memory({ initial: 1 });
      const host = new HostState();
      host.memory = memory;
      const { env } = makeBrainImports(host, []);
      const stream = new PassThrough();
      const handle = host.allocHandle({
          type: 'pipe_r',
          stream,
          leftovers: null,
          onData: null,
          closed: false,
          error: null,
      });
      const view = new DataView(memory.buffer);
      const ovPtr = 32;

      env.read(ovPtr, handle, 256, 4);
      assert.equal(stream.listenerCount('data'), 1);
      env.cancel(ovPtr);

      assert.equal(host.hasPending(), false);
      assert.equal(stream.listenerCount('data'), 0);
      assert.equal(stream.listenerCount('end'), 0);
      assert.equal(stream.listenerCount('error'), 0);
      assert.equal(stream.listenerCount('close'), 0);
      assert.equal(view.getUint32(ovPtr, true), 1);
      assert.equal(view.getUint32(ovPtr + 4, true), 11);
      stream.write(Buffer.from('late'));
      host.drainQueue();
      assert.equal(view.getUint32(ovPtr, true), 1);
      assert.equal(view.getUint32(ovPtr + 4, true), 11);
      assert.deepEqual(Array.from(new Uint8Array(memory.buffer, 256, 4)), [0, 0, 0, 0]);
      stream.destroy();
});

test('cancel pauses stdin and a later read resumes it', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const stream = new PassThrough();
    const host = new HostState({
        stdin: stream,
        stdout: new PassThrough(),
        stderr: new PassThrough(),
    });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);

    env.read(32, 0n, 256, 4);
    assert.equal(stream.readableFlowing, true);
    env.cancel(32);
    assert.equal(stream.listenerCount('data'), 0);
    assert.equal(stream.readableFlowing, false);

    env.read(64, 0n, 260, 4);
    assert.equal(stream.readableFlowing, true);
    stream.write(Buffer.from('data'));
    assert.equal(await waitForHostResult(host, memory, 64), 0);
    assert.equal(view.getUint32(64, true), 1);
    assert.deepEqual(Array.from(new Uint8Array(memory.buffer, 260, 4)), Array.from(Buffer.from('data')));
    stream.destroy();
});

test('cancel removes listeners for a pending network accept', () => {
      const memory = new WebAssembly.Memory({ initial: 1 });
      const host = new HostState();
      host.memory = memory;
      const { env } = makeBrainImports(host, []);
      const server = net.createServer();
      const handle = host.allocHandle({ type: 'server', server });
      const view = new DataView(memory.buffer);
      const ovPtr = 32;

      env.net_accept(ovPtr, handle);
      assert.equal(server.listenerCount('connection'), 1);
      assert.equal(host.getHandle(handle).acceptWaiters.length, 1);
      assert.equal(server.listenerCount('error'), 1);
      env.cancel(ovPtr);

      assert.equal(host.hasPending(), false);
      assert.equal(server.listenerCount('connection'), 1);
      assert.equal(host.getHandle(handle).acceptWaiters.length, 0);
      assert.equal(server.listenerCount('error'), 0);
      host.drainQueue();
      assert.equal(view.getUint32(ovPtr, true), 1);
      assert.equal(view.getUint32(ovPtr + 4, true), 11);
});

test('cancel removes a pending child-process exit listener', () => {
      const memory = new WebAssembly.Memory({ initial: 1 });
      const host = new HostState();
      host.memory = memory;
      const { env } = makeBrainImports(host, []);
      const child = new EventEmitter();
      const handle = host.allocHandle({ type: 'child', cp: child });
      const view = new DataView(memory.buffer);
      const ovPtr = 32;

      env.process_wait(ovPtr, handle);
      assert.equal(child.listenerCount('exit'), 1);
      env.cancel(ovPtr);

      assert.equal(host.hasPending(), false);
      assert.equal(child.listenerCount('exit'), 0);
      child.emit('exit', 0, null);
      host.drainQueue();
      assert.equal(view.getUint32(ovPtr, true), 1);
      assert.equal(view.getUint32(ovPtr + 4, true), 11);
});

test('cancel closes pending network opens without allocating handles or completing later', async () => {
      const memory = new WebAssembly.Memory({ initial: 1 });
      const host = new HostState();
      host.memory = memory;
      const { env } = makeBrainImports(host, []);
      const view = new DataView(memory.buffer);
      const addrPtr = 256;
      const addrLen = writeString(memory, addrPtr, '127.0.0.1');
      const handleCount = host.handles.size;
      const ovConnect = 32;
      const ovListen = 64;

      env.net_open(ovConnect, addrPtr, addrLen, 9, 1);
      env.cancel(ovConnect);
      env.net_open(ovListen, addrPtr, addrLen, 0, 0);
      env.cancel(ovListen);

      await new Promise(resolve => setTimeout(resolve, 25));
      host.drainQueue();
      assert.equal(host.hasPending(), false);
      assert.equal(host.handles.size, handleCount);
      for (const ovPtr of [ovConnect, ovListen]) {
          assert.equal(view.getUint32(ovPtr, true), 1);
          assert.equal(view.getUint32(ovPtr + 4, true), 11);
      }
});

test('UDP net_open sends and receives datagrams through ABI handles', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const addrPtr = 256;
    const addrLen = writeString(memory, addrPtr, '127.0.0.1');

    const listenOv = 32;
    env.net_open(listenOv, addrPtr, addrLen, 0, 1 << 2);
    assert.equal(await waitForHostResult(host, memory, listenOv), 0);
    const port = view.getBigUint64(listenOv + 8, true);
    const listenHandle = view.getBigUint64(listenOv + 16, true);
    assert.ok(port > 0n);
    assert.ok(listenHandle > 0n);

    const connectOv = 64;
    env.net_open(connectOv, addrPtr, addrLen, Number(port), 1 | (1 << 2));
    assert.equal(await waitForHostResult(host, memory, connectOv), 0);
    const clientHandle = view.getBigUint64(connectOv + 16, true);
    assert.ok(clientHandle > 0n);

    const payload = new TextEncoder().encode('udp-payload');
    const payloadPtr = 512;
    new Uint8Array(memory.buffer, payloadPtr, payload.length).set(payload);
    const writeOv = 96;
    env.write(writeOv, clientHandle, payloadPtr, payload.length);
    assert.equal(await waitForHostResult(host, memory, writeOv), 0);
    assert.equal(view.getBigUint64(writeOv + 16, true), BigInt(payload.length));

    const readOv = 128;
    const readPtr = 640;
    env.read(readOv, listenHandle, readPtr, payload.length);
    assert.equal(await waitForHostResult(host, memory, readOv), 0);
    assert.equal(view.getBigUint64(readOv + 16, true), BigInt(payload.length));
    assert.deepEqual(
        Array.from(new Uint8Array(memory.buffer, readPtr, payload.length)),
        Array.from(payload),
    );

    env.handle_close(clientHandle);
    env.handle_close(listenHandle);
});

test('multiple concurrent signal waiters are all completed on signal', () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);

    const ovSig1 = 32;
    const ovSig2 = 64;
    env.signal_wait(ovSig1, 28);
    env.signal_wait(ovSig2, 28);

    assert.equal(host.signalWaiters.has(28), true);
    assert.equal(host.signalWaiters.get(28).size, 2);

    host.deliverSignal(28);
    host.drainQueue();

    assert.equal(view.getUint32(ovSig1, true), 1); // FLAG_COMPLETED
    assert.equal(view.getUint32(ovSig1 + 4, true), 0);
    assert.equal(view.getBigUint64(ovSig1 + 16, true), 28n);

    assert.equal(view.getUint32(ovSig2, true), 1);
    assert.equal(view.getUint32(ovSig2 + 4, true), 0);
    assert.equal(view.getBigUint64(ovSig2 + 16, true), 28n);
});

test('positioned read preserves the handle position and rejects stream handles', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-pread-'));
    const file = path.join(dir, 'data.txt');
    fs.writeFileSync(file, 'abcdef');
    const fd = fs.openSync(file, 'r');
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const handle = host.allocHandle({ type: 'file', fd });
    const view = new DataView(memory.buffer);

    try {
        view.setUint32(32, READ_FLAG_POSITIONAL, true);
        view.setBigUint64(56, 2n, true);
        env.read(32, handle, 256, 3);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        assert.equal(view.getBigUint64(48, true), 3n);
        assert.equal(Buffer.from(memory.buffer, 256, 3).toString(), 'cde');

        env.read(96, handle, 300, 3);
        assert.equal(await waitForHostResult(host, memory, 96), 0);
        assert.equal(Buffer.from(memory.buffer, 300, 3).toString(), 'abc');

        const pipeHandle = host.allocHandle({ type: 'pipe_r' });
        view.setUint32(160, READ_FLAG_POSITIONAL, true);
        env.read(160, pipeHandle, 320, 3);
        assert.equal(view.getUint32(164, true), 70); // ESPIPE

        env.read(192, handle, 65534, 4);
        assert.equal(view.getUint32(196, true), 28); // WASI EINVAL

        view.setUint32(224, 1 << 25, true);
        env.read(224, handle, 360, 1);
        assert.equal(view.getUint32(228, true), 28); // WASI EINVAL

        view.setUint32(256, READ_FLAG_POSITIONAL, true);
        view.setBigUint64(280, BigInt(Number.MAX_SAFE_INTEGER) + 1n, true);
        env.read(256, handle, 361, 1);
        assert.equal(view.getUint32(260, true), 61); // WASI EOVERFLOW
    } finally {
        fs.closeSync(fd);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('positioned write preserves the handle position and zero-fills gaps', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-pwrite-'));
    const file = path.join(dir, 'data.txt');
    fs.writeFileSync(file, 'abc');
    const fd = fs.openSync(file, 'r+');
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const handle = host.allocHandle({ type: 'file', fd, path: file });
    const view = new DataView(memory.buffer);

    try {
        env.seek(32, handle, 1n, 0);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        assert.equal(view.getBigUint64(48, true), 1n);

        view.setUint32(64, WRITE_FLAG_POSITIONAL, true);
        view.setBigUint64(88, 5n, true);
        new Uint8Array(memory.buffer, 256, 1)[0] = 'Z'.charCodeAt(0);
        env.write(64, handle, 256, 1);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        assert.equal(view.getBigUint64(80, true), 1n);
        assert.deepEqual(fs.readFileSync(file), Buffer.from([0x61, 0x62, 0x63, 0, 0, 0x5a]));

        env.seek(96, handle, 0n, 1);
        assert.equal(await waitForHostResult(host, memory, 96), 0);
        assert.equal(view.getBigUint64(112, true), 1n);
    } finally {
        host.handles.delete(handle);
        fs.closeSync(fd);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('seek updates sequential file reads and writes', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-seek-'));
    const file = path.join(dir, 'data.txt');
    fs.writeFileSync(file, 'abcdef');
    const fd = fs.openSync(file, 'r+');
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const handle = host.allocHandle({ type: 'file', fd, path: file });
    const view = new DataView(memory.buffer);
    let appendFd;
    let appendHandle;

    const callAndWait = async (ovPtr, offset, whence, target = handle) => {
        env.seek(ovPtr, target, offset, whence);
        for (let attempt = 0; attempt < 100 &&
            host.completionQueue.length === 0 &&
            (view.getUint32(ovPtr, true) & 1) === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 1));
        }
        host.drainQueue();
        return {
            errno: view.getUint32(ovPtr + 4, true),
            result: view.getBigUint64(ovPtr + 16, true),
        };
    };

    try {
        assert.deepEqual(await callAndWait(32, 2n, 0), { errno: 0, result: 2n });

        env.read(64, handle, 256, 2);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        assert.equal(Buffer.from(memory.buffer, 256, 2).toString(), 'cd');

        assert.deepEqual(await callAndWait(96, -1n, 1), { errno: 0, result: 3n });
        new Uint8Array(memory.buffer, 320, 1)[0] = 'X'.charCodeAt(0);
        env.write(128, handle, 320, 1);
        assert.equal(await waitForHostResult(host, memory, 128), 0);
        assert.equal(fs.readFileSync(file, 'utf8'), 'abcXef');
        assert.deepEqual(await callAndWait(160, 0n, 2), { errno: 0, result: 6n });
        assert.deepEqual(await callAndWait(192, 1n, 2), { errno: 0, result: 7n });

        assert.equal((await callAndWait(224, -1n, 0)).errno, 28); // WASI EINVAL
        assert.equal((await callAndWait(256, 0n, 3)).errno, 28); // WASI EINVAL
        assert.equal((await callAndWait(288, BigInt(Number.MAX_SAFE_INTEGER) + 1n, 0)).errno, 61); // WASI EOVERFLOW
        env.seek(320, 999n, 0n, 0);
        assert.equal(view.getUint32(324, true), 8); // WASI EBADF

        appendFd = fs.openSync(file, 'a+');
        appendHandle = host.allocHandle({ type: 'file', fd: appendFd, path: file, append: true });
        assert.deepEqual(await callAndWait(352, 0n, 0, appendHandle), { errno: 0, result: 0n });
        new Uint8Array(memory.buffer, 512, 1)[0] = 'X'.charCodeAt(0);
        env.write(384, appendHandle, 512, 1);
        assert.equal(await waitForHostResult(host, memory, 384), 0);
        assert.equal(fs.readFileSync(file, 'utf8'), 'abcXefX');
        assert.deepEqual(await callAndWait(416, 0n, 1, appendHandle), { errno: 0, result: 7n });
    } finally {
        host.handles.delete(handle);
        if (appendHandle !== undefined) host.handles.delete(appendHandle);
        fs.closeSync(fd);
        if (appendFd !== undefined) fs.closeSync(appendFd);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('tty_set_size reports handle and terminal support status', () => {
    const handles = new Map();
    const { env } = makeBrainImports({ getHandle: handle => handles.get(handle) }, []);

    assert.equal(env.tty_set_size(999n, 80, 24), 8); // WASI EBADF
    handles.set(1n, { type: 'stdio', stream: { isTTY: false } });
    assert.equal(env.tty_set_size(1n, 80, 24), 59); // WASI ENOTTY
    handles.set(1n, { type: 'stdio', stream: { isTTY: true } });
    assert.equal(env.tty_set_size(1n, 80, 24), 0); // WASI success
    const fileHandle = 3n;
    handles.set(fileHandle, { type: 'file', fd: -1 });
    assert.equal(env.tty_set_size(fileHandle, 80, 24), 59); // WASI ENOTTY
});

test('process_pipe transfers data from its write handle to its read handle', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);

    env.process_pipe(32);
    const handles = view.getBigUint64(48, true);
    const readHandle = handles & 0xFFFF_FFFFn;
    const writeHandle = handles >> 32n;
    const message = Buffer.from('pipe data');
    new Uint8Array(memory.buffer, 512, message.length).set(message);

    try {
        env.write(64, writeHandle, 512, message.length);
        assert.equal(await waitForHostResult(host, memory, 64), 0);

        env.read(96, readHandle, 256, message.length);
        assert.equal(await waitForHostResult(host, memory, 96), 0);
        assert.equal(Buffer.from(memory.buffer, 256, message.length).toString(), message.toString());

        host.freeHandle(writeHandle);
        env.read(128, readHandle, 320, 1);
        assert.equal(await waitForHostResult(host, memory, 128), 0);
        assert.equal(view.getBigUint64(144, true), 0n);
    } finally {
        host.freeHandle(writeHandle);
        host.freeHandle(readHandle);
    }
});

test('process_pipe preserves buffered data and EOF when the writer closes before reading', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);

    env.process_pipe(32);
    const handles = view.getBigUint64(48, true);
    const readHandle = handles & 0xFFFF_FFFFn;
    const writeHandle = handles >> 32n;
    const message = Buffer.from([0, 0x80, 0xff]);
    new Uint8Array(memory.buffer, 512, message.length).set(message);

    try {
        env.write(64, writeHandle, 512, message.length);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        host.freeHandle(writeHandle);

        env.read(96, readHandle, 256, message.length);
        assert.equal(await waitForHostResult(host, memory, 96), 0);
        assert.equal(view.getUint32(96, true), 1);
        assert.deepEqual(Buffer.from(memory.buffer, 256, message.length), message);

        env.read(128, readHandle, 320, 1);
        assert.equal(await waitForHostResult(host, memory, 128), 0);
        assert.equal(view.getUint32(128, true), 1);
        assert.equal(view.getBigUint64(144, true), 0n);
    } finally {
        host.freeHandle(writeHandle);
        host.freeHandle(readHandle);
    }
});

test('process_spawn keeps fd-backed pipe stdio alive until the child closes', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const message = 'child stdio pipe works';
    let readHandle;
    let writeHandle;
    let childHandle;

    try {
        env.process_pipe(32);
        const pipeHandles = view.getBigUint64(48, true);
        readHandle = pipeHandles & 0xFFFF_FFFFn;
        writeHandle = pipeHandles >> 32n;

        const config = Buffer.from([
            process.execPath,
            '-e',
            `process.stdout.write(${JSON.stringify(message)})`,
            '',
            '',
            '',
            'inherit',
            `fd:${writeHandle}`,
            'inherit',
            '',
            '',
        ].join('\0'));
        new Uint8Array(memory.buffer, 1024, config.length).set(config);
        env.process_spawn(64, 1024, config.length);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        childHandle = view.getBigUint64(80, true) & 0xFFFF_FFFFn;

        env.handle_close(writeHandle);
        env.read(96, readHandle, 2048, Buffer.byteLength(message));
        assert.equal(await waitForHostResult(host, memory, 96), 0);
        const readCount = Number(view.getBigUint64(112, true));
        assert.equal(Buffer.from(memory.buffer, 2048, readCount).toString(), message);
    } finally {
        if (writeHandle !== undefined) env.handle_close(writeHandle);
        if (readHandle !== undefined) env.handle_close(readHandle);
        if (childHandle !== undefined) env.handle_close(childHandle);
    }
});

test('process_spawn reports missing executables instead of returning a child handle', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const program = path.join(os.tmpdir(), `mohabbat-missing-${process.pid}-${Date.now()}.exe`);
    const config = Buffer.concat([Buffer.from(program), Buffer.from([0, 0, 0, 0])]);
    new Uint8Array(memory.buffer, 1024, config.length).set(config);

    env.process_spawn(32, 1024, config.length);
    const errno = await waitForHostResult(host, memory, 32);

    assert.notEqual(errno, 0);
    assert.equal(host.handles.size, 3);
});

test('path link ABI creates hard links and reports readlink buffer requirements', async (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-links-'));
    const source = path.join(dir, 'source');
    const hardLink = path.join(dir, 'hard-link');
    const target = 'relative target';
    const symbolicLink = path.join(dir, 'symbolic-link');
    fs.writeFileSync(source, 'shared data');

    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    try {
        const sourceLen = writeString(memory, 128, source);
        const hardLen = writeString(memory, 256, hardLink);
        env.path_link(32, 128, sourceLen, 256, hardLen, 0);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        assert.equal(fs.statSync(source).ino, fs.statSync(hardLink).ino);
        assert.equal(fs.readFileSync(hardLink, 'utf8'), 'shared data');

        const sourceSymlink = path.join(dir, 'source-link');
        const followedLink = path.join(dir, 'followed-link');
        try {
            fs.symlinkSync('source', sourceSymlink, 'file');
        } catch (err) {
            if (['EPERM', 'EACCES', 'ENOTSUP'].includes(err.code)) {
                t.skip(`cannot create source symlink on this host: ${err.code}`);
                return;
            }
            throw err;
        }
        const sourceLinkLen = writeString(memory, 1024, sourceSymlink);
        const followedLen = writeString(memory, 1400, followedLink);
        env.path_link(192, 1024, sourceLinkLen, 1400, followedLen, 1);
        assert.equal(await waitForHostResult(host, memory, 192), 0);
        assert.equal(fs.statSync(source).ino, fs.statSync(followedLink).ino);

        const targetLen = writeString(memory, 384, target);
        const symbolicLen = writeString(memory, 512, symbolicLink);
        env.path_symlink(64, 384, targetLen, 512, symbolicLen, 0);
        const symlinkResult = await waitForHostResult(host, memory, 64);
        if ([2, 58, 63].includes(symlinkResult)) {
            t.skip(`host filesystem or policy does not permit symbolic links (errno ${symlinkResult})`);
            return;
        }
        assert.equal(symlinkResult, 0);

        const linkLen = writeString(memory, 128, symbolicLink);
        env.path_readlink(96, 128, linkLen, 640, 3);
        assert.equal(await waitForHostResult(host, memory, 96), 68);
        assert.equal(new DataView(memory.buffer).getBigUint64(112, true), BigInt(Buffer.byteLength(target)));

        env.path_readlink(128, 128, linkLen, 640, 64);
        assert.equal(await waitForHostResult(host, memory, 128), 0);
        const readCount = Number(new DataView(memory.buffer).getBigUint64(144, true));
        assert.equal(Buffer.from(memory.buffer, 640, readCount).toString(), target);

        env.path_link(160, 128, linkLen, 256, hardLen, 2);
        assert.equal(await waitForHostResult(host, memory, 160), 28);
    } finally {
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('path_readlink preserves relative target components', async (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-relative-readlink-'));
    const link = path.join(dir, 'link');
    const target = '../parent/../target';
    try {
        try {
            fs.symlinkSync(target, link, 'file');
        } catch (err) {
            if (['EPERM', 'EACCES', 'ENOTSUP'].includes(err.code)) {
                t.skip(`cannot create symlink on this host: ${err.code}`);
                return;
            }
            throw err;
        }

        const memory = new WebAssembly.Memory({ initial: 1 });
        const host = new HostState();
        host.memory = memory;
        const { env } = makeBrainImports(host, []);
        const pathLen = writeString(memory, 128, link);
        env.path_readlink(32, 128, pathLen, 256, 128);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        const resultLen = Number(new DataView(memory.buffer).getBigUint64(48, true));
        const actualTarget = Buffer.from(memory.buffer, 256, resultLen).toString().replaceAll('\\', '/');
        assert.equal(actualTarget, target);
    } finally {
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('path_chmod follows a symlink and changes target permissions', async (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-chmod-link-'));
    const target = path.join(dir, 'target');
    const link = path.join(dir, 'link');
    fs.writeFileSync(target, 'mode');
    try {
        try {
            fs.symlinkSync(target, link, 'file');
        } catch (err) {
            if (['EPERM', 'EACCES', 'ENOTSUP'].includes(err.code)) {
                t.skip(`cannot create symlink on this host: ${err.code}`);
                return;
            }
            throw err;
        }

        const memory = new WebAssembly.Memory({ initial: 1 });
        const host = new HostState();
        host.memory = memory;
        const { env } = makeBrainImports(host, []);
        const pathLen = writeString(memory, 128, link);
        env.path_chmod(32, 128, pathLen, 0o400);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        assert.equal(fs.statSync(target).mode & 0o222, 0);
    } finally {
        fs.chmodSync(target, 0o600);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('allocHandle assigns incrementing descriptors', () => {
    const env = new HostState();
    const h1 = env.allocHandle({ type: 'file' });
    const h2 = env.allocHandle({ type: 'pipe' });
    assert.equal(h1, 3n);
    assert.equal(h2, 4n);
});

test('path_set_times sets requested timestamps and preserves omitted values', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-times-'));
    const file = path.join(dir, 'times.txt');
    fs.writeFileSync(file, 'timestamps');
    const requestedAtimeNs = 1_700_000_000_123_000_000n;
    let fd;

    const callAndWait = async (ovPtr, flags, atimeSec, atimeNsec, mtimeSec, mtimeNsec) => {
        const encodedPath = new TextEncoder().encode(file);
        new Uint8Array(memory.buffer, 128, encodedPath.length).set(encodedPath);
        env.path_set_times(ovPtr, 128, encodedPath.length, atimeSec, atimeNsec, mtimeSec, mtimeNsec, flags);
        for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 1));
        }
        host.drainQueue();
        return new DataView(memory.buffer).getUint32(ovPtr + 4, true);
    };

    try {
        fd = fs.openSync(file, 'r+');
        assert.equal(await callAndWait(
            32,
            0x01 | 0x04,
            requestedAtimeNs / 1_000_000_000n,
            Number(requestedAtimeNs % 1_000_000_000n),
            1_700_000_100n,
            456_000_000,
        ), 0);
        let stat = fs.fstatSync(fd, { bigint: true });
        assert.ok(
            Math.abs(Number(stat.atimeNs - requestedAtimeNs)) < 10_000_000n,
            `expected requested atime ${requestedAtimeNs}, got ${stat.atimeNs}`,
        );
        assert.ok(Math.abs(Number(stat.mtimeNs - 1_700_000_100_456_000_000n)) < 10_000_000n);

        const priorAtime = stat.atimeNs;
        assert.equal(await callAndWait(64, 0x04, 0n, 0, 1_700_000_200n, 789_000_000), 0);
        stat = fs.fstatSync(fd, { bigint: true });
        assert.ok(
            Math.abs(Number(stat.atimeNs - priorAtime)) < 10_000_000n,
            `expected omitted atime ${priorAtime}, got ${stat.atimeNs}`,
        );
        assert.ok(Math.abs(Number(stat.mtimeNs - 1_700_000_200_789_000_000n)) < 10_000_000n);

        const beforeNowNs = BigInt(Date.now()) * 1_000_000n;
        assert.equal(await callAndWait(80, 0x02 | 0x08, 0n, 0, 0n, 0), 0);
        stat = fs.fstatSync(fd, { bigint: true });
        assert.ok(Math.abs(Number(stat.atimeNs - beforeNowNs)) < 5_000_000_000);
        assert.ok(Math.abs(Number(stat.mtimeNs - beforeNowNs)) < 5_000_000_000);

        assert.equal(await callAndWait(96, 0x01, 1n, 1_000_000_000, 0n, 0), 28);
    } finally {
        if (fd !== undefined) fs.closeSync(fd);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('path_set_times round-trips pre-epoch values or reports unsupported', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-pre-epoch-'));
    const file = path.join(dir, 'times.txt');
    fs.writeFileSync(file, 'timestamps');
    const seconds = BigInt(Math.floor(Date.UTC(1960, 0, 2, 3, 4, 5) / 1000));

    try {
        const before = fs.statSync(file, { bigint: true });
        const encodedPath = new TextEncoder().encode(file);
        new Uint8Array(memory.buffer, 128, encodedPath.length).set(encodedPath);
        env.path_set_times(32, 128, encodedPath.length, seconds, 0, seconds, 0, 0x01 | 0x04);
        const result = await waitForHostResult(host, memory, 32);
        const stat = fs.statSync(file, { bigint: true });
        if (process.platform === 'win32') {
            assert.equal(result, 58); // WASI ENOTSUP
            assert.equal(stat.mtimeNs, before.mtimeNs);
        } else {
            assert.equal(result, 0);
            assert.equal(stat.mtimeNs, seconds * 1_000_000_000n);
        }
    } finally {
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('path_set_times uses lutimes for no-follow symlink updates', async (t) => {
    if (typeof fs.promises.lutimes !== 'function') {
        t.skip('Node runtime does not provide lutimes');
        return;
    }
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-lutimes-'));
    const target = path.join(dir, 'target.txt');
    const link = path.join(dir, 'link.txt');
    try {
        fs.writeFileSync(target, 'target');
        try {
            fs.symlinkSync(target, link, 'file');
        } catch (err) {
            if (['EPERM', 'EACCES', 'ENOTSUP'].includes(err.code)) {
                t.skip(`cannot create symlink on this host: ${err.code}`);
                return;
            }
            throw err;
        }

        const memory = new WebAssembly.Memory({ initial: 1 });
        const host = new HostState();
        host.memory = memory;
        const { env } = makeBrainImports(host, []);
        const encodedPath = new TextEncoder().encode(link);
        new Uint8Array(memory.buffer, 128, encodedPath.length).set(encodedPath);
        env.path_set_times(32, 128, encodedPath.length, 0n, 0, 1_700_000_300n, 500_000_000, 0x04 | 0x10);
        for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 1));
        }
        host.drainQueue();

        const errorCode = new DataView(memory.buffer).getUint32(36, true);
        if (errorCode === 58) {
            t.skip('host filesystem does not support no-follow timestamp updates');
            return;
        }
        assert.equal(errorCode, 0);
        const linkStat = fs.lstatSync(link, { bigint: true });
        const targetStat = fs.statSync(target, { bigint: true });
        assert.ok(Math.abs(Number(linkStat.mtimeNs - 1_700_000_300_500_000_000n)) < 10_000_000);
        assert.notEqual(targetStat.mtimeNs, linkStat.mtimeNs);
    } finally {
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('handle_truncate resizes files and rejects invalid lengths and handles', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState();
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-truncate-'));
    const file = path.join(dir, 'file.bin');
    fs.writeFileSync(file, 'abcdef');
    const fd = fs.openSync(file, 'r+');
    const handle = host.allocHandle({ type: 'file', fd, path: file });
    const view = new DataView(memory.buffer);

    const callAndWait = async (ovPtr, target, length) => {
        env.handle_truncate(ovPtr, target, length);
        for (let attempt = 0; attempt < 100 && host.completionQueue.length === 0; attempt++) {
            await new Promise(resolve => setTimeout(resolve, 1));
        }
        host.drainQueue();
        return view.getUint32(ovPtr + 4, true);
    };

    try {
        const firstByte = Buffer.alloc(1);
        assert.equal(fs.readSync(fd, firstByte, 0, 1, null), 1);
        assert.equal(firstByte.toString(), 'a');

        assert.equal(await callAndWait(32, handle, 3n), 0);
        assert.equal(fs.readFileSync(file, 'utf8'), 'abc');
        const secondByte = Buffer.alloc(1);
        assert.equal(fs.readSync(fd, secondByte, 0, 1, null), 1);
        assert.equal(secondByte.toString(), 'b');

        assert.equal(await callAndWait(64, handle, 7n), 0);
        assert.deepEqual(fs.readFileSync(file), Buffer.from([0x61, 0x62, 0x63, 0, 0, 0, 0]));
        assert.equal(await callAndWait(96, handle, 0n), 0);
        assert.equal(fs.statSync(file).size, 0);
        assert.equal(await callAndWait(128, handle, -1n), 28);
        assert.equal(await callAndWait(160, handle, BigInt(Number.MAX_SAFE_INTEGER) + 1n), 22);
        assert.equal(await callAndWait(192, 999n, 0n), 8);
    } finally {
        host.handles.delete(handle);
        fs.closeSync(fd);
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('Windows path translation preserves native drive and UNC paths', () => {
    if (process.platform !== 'win32') return;
    const cwd = 'D:\\workspace';
    assert.equal(translatePath('C:\\Users\\test\\project', cwd), 'C:\\Users\\test\\project');
    assert.equal(translatePath('\\\\server\\share\\project', cwd), '\\\\server\\share\\project');
    assert.equal(translatePath('/C:/Users/test/project', cwd), 'C:\\Users\\test\\project');
});

test('get_cwd returns the host-native path', () => {
    const cwd = path.resolve(os.tmpdir(), 'washmhost-native-cwd');
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ cwd, listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const ptr = 64;
    const length = Number(env.get_cwd(0, 0));

    env.get_cwd(ptr, length);
    const actual = Buffer.from(memory.buffer, ptr, length).toString();
    assert.equal(actual, cwd);
    if (process.platform === 'win32') assert.match(actual, /^[A-Za-z]:\\/);
});

test('set_cwd rejects missing and non-directory paths without changing cwd', () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-set-cwd-'));
    const file = path.join(root, 'file');
    const child = path.join(root, 'child');
    fs.writeFileSync(file, 'not a directory');
    fs.mkdirSync(child);

    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ cwd: root, listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    try {
        const missingLen = writeString(memory, 128, path.join(root, 'missing'));
        assert.equal(env.set_cwd(128, missingLen), 44); // WASI ENOENT
        assert.equal(host.cwd, root);

        const fileLen = writeString(memory, 128, file);
        assert.equal(env.set_cwd(128, fileLen), 54); // WASI ENOTDIR
        assert.equal(host.cwd, root);

        const childLen = writeString(memory, 128, child);
        assert.equal(env.set_cwd(128, childLen), 0);
        assert.equal(host.cwd, child);
    } finally {
        fs.rmSync(root, { recursive: true, force: true });
    }
});

test('get_env canonicalizes Windows path aliases and omits PWD values', () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({
        env: {
            Path: '%TOOLS%;C:\\Windows',
            Pathext: '.EXE;.BAT',
            Tools: 'C:\\Tools',
            PWD: 'C:\\wrong',
            OLDPWD: 'C:\\old',
            HOME: 'C:\\Users\\test',
        },
        listenProcessSignals: false,
    });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const ptr = 64;
    const size = Number(env.get_env(0, 0) & 0xffffffffn);
    const result = env.get_env(ptr, size);
    const count = Number(result >> 32n);
    const variables = Buffer.from(memory.buffer, ptr, size)
        .toString()
        .split('\0')
        .filter(Boolean);

    assert.equal(variables.length, count);
    assert.ok(!variables.some(value => /^(PWD|OLDPWD)=/i.test(value)));
    const pathKey = process.platform === 'win32' ? 'PATH' : 'Path';
    const pathValue = process.platform === 'win32'
        ? `C:\\Tools${path.delimiter}C:\\Windows`
        : 'C:\\Tools;C:\\Windows';
    assert.ok(variables.includes(`${pathKey}=${pathValue}`));
    const pathExtKey = process.platform === 'win32' ? 'PATHEXT' : 'Pathext';
    assert.ok(variables.includes(`${pathExtKey}=.EXE;.BAT`));
    assert.ok(variables.includes('HOME=C:\\Users\\test'));
});

test('mapErrno matches Go host mappings for network and filesystem errors', () => {
    assert.equal(mapErrno({ code: 'ECONNRESET' }), 15);
    assert.equal(mapErrno({ code: 'ETIMEDOUT' }), 73);
    assert.equal(mapErrno({ code: 'EROFS' }), 69);
    assert.equal(mapErrno({ code: 'EAFNOSUPPORT' }), 5);
    assert.equal(mapErrno({ code: 'ENOSYS' }), 52);
    assert.equal(mapErrno({ code: 'EHOSTUNREACH' }), 29);
});

test('get_random handles requests larger than Web Crypto single-call limit', () => {
    const memory = new WebAssembly.Memory({ initial: 2 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    assert.doesNotThrow(() => env.get_random(128, 70_000));
});

test('get_time exposes sub-millisecond precision', () => {
    const host = new HostState({ listenProcessSignals: false });
    const { env } = makeBrainImports(host, []);
    const first = env.get_time();
    const second = env.get_time();
    assert.ok(first > 0n);
    assert.ok(second > first);
});

test('net_accept returns EBADF for missing handles and EINVAL for non-listeners', () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);

    env.net_accept(32, 999n);
    assert.equal(view.getUint32(36, true), 8);
    env.net_accept(64, 1n);
    assert.equal(view.getUint32(68, true), 28);
});

test('net_accept accepts connections established before the guest starts waiting', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const addrPtr = 256;
    const addrLen = writeString(memory, addrPtr, '127.0.0.1');
    let serverHandle = 0n;
    let acceptedHandle = 0n;
    let client;

    try {
        env.net_open(32, addrPtr, addrLen, 0, 0);
        assert.equal(await waitForHostResult(host, memory, 32), 0);
        const port = Number(view.getBigUint64(40, true));
        serverHandle = view.getBigUint64(48, true);

        client = net.connect({ host: '127.0.0.1', port });
        await new Promise((resolve, reject) => {
            client.once('connect', resolve);
            client.once('error', reject);
        });
        await new Promise(resolve => setImmediate(resolve));

        env.net_accept(64, serverHandle);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        acceptedHandle = view.getBigUint64(80, true);
        assert.ok(acceptedHandle > 0n);
    } finally {
        if (client) client.destroy();
        const serverState = serverHandle ? host.getHandle(serverHandle) : null;
        if (serverState && serverState.pendingConnections) {
            for (const socket of serverState.pendingConnections) socket.destroy();
        }
        if (acceptedHandle) env.handle_close(acceptedHandle);
        if (serverHandle) env.handle_close(serverHandle);
    }
});

test('net_lookup rejects empty names and preserves IPv4-mapped IPv6 literals', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const namePtr = 256;
    const resultPtr = 512;

    const mappedName = '::ffff:192.0.2.1';
    const mappedLength = writeString(memory, namePtr, mappedName);
    env.net_lookup(32, namePtr, mappedLength, resultPtr, 64);
    assert.equal(await waitForHostResult(host, memory, 32), 0);

    const count = view.getUint32(resultPtr + 4, true);
    const families = new Uint8Array(memory.buffer, resultPtr + 8, count);
    let addressOffset = resultPtr + 8 + count;
    const mappedBytes = Buffer.from([
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 1,
    ]);
    let foundMappedAddress = false;
    for (const family of families) {
        const length = family === 4 ? 4 : 16;
        const address = Buffer.from(memory.buffer, addressOffset, length);
        if (family === 6 && address.equals(mappedBytes)) foundMappedAddress = true;
        addressOffset += length;
    }
    assert.ok(foundMappedAddress, 'lookup should encode the IPv4-mapped IPv6 address');

    env.net_lookup(96, namePtr, 0, resultPtr, 64);
    assert.equal(await waitForHostResult(host, memory, 96), 28); // WASI EINVAL
});

test('net_cert_verify maps malformed later DER entries to EINVAL', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const rootPem = tls.rootCertificates[0];
    assert.ok(rootPem);
    const rootDer = Buffer.from(
        rootPem.replace(/-----BEGIN CERTIFICATE-----|-----END CERTIFICATE-----|\s/g, ''),
        'base64',
    );
    const chain = Buffer.alloc(12 + rootDer.length);
    chain.writeUInt32LE(2, 0);
    chain.writeUInt32LE(rootDer.length, 4);
    chain.writeUInt32LE(0, 8);
    rootDer.copy(chain, 12);
    const nameLen = writeString(memory, 128, 'example.com');
    new Uint8Array(memory.buffer, 1024, chain.length).set(chain);

    env.net_cert_verify(32, 128, nameLen, 1024, chain.length);
    assert.equal(await waitForHostResult(host, memory, 32), 28);
});

test('process_spawn rejects a raw Buffer passed as ptyAddon with EIO', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, [], Buffer.from('not-a-loaded-addon'));
    const cfg = Buffer.from(['cmd.exe', '', '', '', 'pty:80,24', ''].join('\0'));
    new Uint8Array(memory.buffer, 256, cfg.length).set(cfg);

    env.process_spawn(32, 256, cfg.length);
    assert.equal(await waitForHostResult(host, memory, 32), 29); // WASI EIO
});

test('path_remove removes an empty directory with flag 0x200', async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-rmdir-'));
    const subDir = path.join(tmpDir, 'empty-dir');
    fs.mkdirSync(subDir);
    try {
        const memory = new WebAssembly.Memory({ initial: 1 });
        const host = new HostState({ listenProcessSignals: false });
        host.memory = memory;
        const { env } = makeBrainImports(host, []);
        const len = writeString(memory, 256, subDir);
        env.path_remove(64, 256, len, 0x200);
        const err = await waitForHostResult(host, memory, 64);
        assert.equal(err, 0);
        assert.equal(fs.existsSync(subDir), false);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('Windows path_stat distinguishes executable files and honors session path_chmod overrides', {
    skip: process.platform !== 'win32',
}, async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'washmhost-win-mode-'));
    const txtFile = path.join(tmpDir, 'plain.txt');
    const shFile = path.join(tmpDir, 'run.sh');
    const shebangFile = path.join(tmpDir, 'noext');
    fs.writeFileSync(txtFile, 'hello');
    fs.writeFileSync(shFile, 'echo hi\n');
    fs.writeFileSync(shebangFile, '#!/bin/sh\necho hi\n');
    try {
        const memory = new WebAssembly.Memory({ initial: 1 });
        const host = new HostState({ listenProcessSignals: false });
        host.memory = memory;
        const { env } = makeBrainImports(host, []);
        const statMode = async (filePath) => {
            const len = writeString(memory, 256, filePath);
            env.path_stat(64, 256, len, 0, 512, 112);
            assert.equal(await waitForHostResult(host, memory, 64), 0);
            return new DataView(memory.buffer, 512, 112).getUint32(4, true);
        };
        assert.equal(await statMode(txtFile), 0o100644);
        assert.equal(await statMode(shFile), 0o100755);
        assert.equal(await statMode(shebangFile), 0o100644);

        const len = writeString(memory, 256, txtFile);
        env.path_chmod(64, 256, len, 0o755);
        assert.equal(await waitForHostResult(host, memory, 64), 0);
        assert.equal(await statMode(txtFile), 0o100755);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('userland mount_open, mount_read (with EMSGSIZE), mount_reply, cancel, and handle_close unmount in Node', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const bytes = new Uint8Array(memory.buffer);

    const flush = () => {
        while (host.completionQueue.length > 0) host.completionQueue.shift()();
    };

    // mount_open("/mnt/um", MOUNT_FLAG_READONLY)
    const mpLen = writeString(memory, 256, '/mnt/um');
    env.mount_open(0, 256, mpLen, 1);
    assert.equal(view.getUint32(4, true), 0);
    const mountHandle = view.getBigUint64(16, true);
    assert.ok(mountHandle >= 3n);

    // Generic read/write on mount_handle fails with EINVAL (28)
    view.setUint32(32, 0, true);
    env.read(32, mountHandle, 512, 64);
    assert.equal(view.getUint32(36, true), 28);
    view.setUint32(32, 0, true);
    env.write(32, mountHandle, 512, 64);
    assert.equal(view.getUint32(36, true), 28);

    // Readonly mount rejects path_mkdir with EROFS (69)
    const mkLen = writeString(memory, 300, '/mnt/um/sub');
    view.setUint32(32, 0, true);
    env.path_mkdir(32, 300, mkLen, 0o755);
    assert.equal(view.getUint32(36, true), 69);

    // Caller submits path_stat("/mnt/um/hello.txt")
    const stPathLen = writeString(memory, 300, '/mnt/um/hello.txt');
    view.setUint32(64, 0, true);
    env.path_stat(64, 300, stPathLen, 0, 1024, 112);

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

    // Build reply with 112-byte AbiStat (size = 77, kind = 1)
    const repPtr = 2048;
    bytes.fill(0, repPtr, repPtr + 24 + 112);
    view.setBigUint64(repPtr, reqId, true);
    view.setBigUint64(repPtr + 8, 0n, true);
    view.setUint32(repPtr + 16, 0, true);
    view.setUint32(repPtr + 20, 112, true);
    view.setUint32(repPtr + 24, 1, true); // STAT_KIND_FILE
    view.setBigUint64(repPtr + 24 + 16, 77n, true); // size
    view.setUint32(128, 0, true);
    env.mount_reply(128, mountHandle, repPtr, 24 + 112);
    flush();
    assert.equal(view.getUint32(132, true), 0);
    assert.equal(view.getUint32(68, true), 0);
    assert.equal(Number(view.getBigUint64(80, true)), 112);
    assert.equal(view.getBigUint64(1024 + 16, true), 77n);

    // Cancel pending caller op and ensure late reply is ignored
    view.setUint32(64, 0, true);
    env.path_stat(64, 300, stPathLen, 0, 1024, 112);
    env.cancel(64);
    assert.equal(view.getUint32(68, true), 11); // ECANCELED

    // handle_close unmounts and fails any pending caller op with ENOENT (44)
    view.setUint32(64, 0, true);
    env.path_stat(64, 300, stPathLen, 0, 1024, 112);
    env.handle_close(mountHandle);
    flush();
    assert.equal(view.getUint32(68, true), 44);
    assert.equal(host.userMounts.length, 0);
});

test('userland mounts appear in parent dir_read, synthesize ancestors, and unmount cleanly in Node', async () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const host = new HostState({ listenProcessSignals: false });
    host.memory = memory;
    const { env } = makeBrainImports(host, []);
    const view = new DataView(memory.buffer);
    const bytes = new Uint8Array(memory.buffer);
    const dec = new TextDecoder();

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

    const mpLen = writeString(memory, 256, '/alpha/beta/gamma');
    env.mount_open(0, 256, mpLen, 0);
    assert.equal(view.getUint32(4, true), 0);
    const mountHandle = view.getBigUint64(16, true);

    // /alpha and /alpha/beta are synthesized as directories via the unified MountTable
    const aLen = writeString(memory, 300, '/alpha');
    view.setUint32(32, 0, true);
    env.path_stat(32, 300, aLen, 0, 1024, 112);
    assert.equal(view.getUint32(36, true), 0);
    assert.equal(view.getUint32(1024, true), 2); // STAT_KIND_DIR

    const bLen = writeString(memory, 300, '/alpha/beta');
    view.setUint32(32, 0, true);
    env.path_open(32, 300, bLen, 0);
    assert.equal(view.getUint32(36, true), 0);
    const betaDir = view.getBigUint64(48, true);

    view.setUint32(64, 0, true);
    env.dir_read(64, betaDir, 2048, 256);
    assert.equal(view.getUint32(68, true), 0);
    const n = Number(view.getBigUint64(80, true));
    assert.deepEqual(decodeDirEntries(2048, n), [{ kind: 2, name: 'gamma' }]);
    env.handle_close(betaDir);

    // Closing the mount removes it from MountTable so /alpha is no longer synthesized
    env.handle_close(mountHandle);
    assert.equal(host.mounts.mounts.length, 0);
    const res = host.mounts.resolve('/alpha', '/', true);
    assert.equal(res.found, false);
});

