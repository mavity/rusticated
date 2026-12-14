import { test } from 'node:test';
import assert from 'node:assert/strict';
import { X509Certificate } from 'node:crypto';
import vm from 'node:vm';
import fs from 'node:fs';
import { MessageChannel } from 'node:worker_threads';

const washmhostSource = fs.readFileSync(new URL('./index.js', import.meta.url), 'utf8');
const netBridgeSource = fs.readFileSync(new URL('./net-bridge.js', import.meta.url), 'utf8');
const swSource = fs.readFileSync(new URL('../../../release/site/port-proxy/sw.js', import.meta.url), 'utf8');

function createHostContext() {
  const ctx = vm.createContext({
    AbortController: globalThis.AbortController,
    ArrayBuffer,
    Blob: globalThis.Blob,
    crypto: globalThis.crypto,
    DataView,
    fetch: globalThis.fetch,
    Headers: globalThis.Headers,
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
  vm.runInContext(washmhostSource, ctx, { filename: 'washmhost-browser.js' });
  return ctx.washmhostExports;
}

function loadNetBridge() {
  const ctx = vm.createContext({
    TextDecoder,
    TextEncoder,
    Uint8Array,
    ArrayBuffer,
    URL,
    console
  });
  vm.runInContext(netBridgeSource, ctx, { filename: 'net-bridge.js' });
  return ctx.MohabbatNetBridge;
}

function loadServiceWorker(netBridge) {
  const ctx = vm.createContext({
    MohabbatNetBridge: netBridge,
    Headers: globalThis.Headers,
    ReadableStream: globalThis.ReadableStream,
    Response: globalThis.Response,
    URL,
    Promise,
    Set,
    Map,
    Uint8Array,
    setTimeout,
    clearTimeout,
    console
  });
  vm.runInContext(swSource, ctx, { filename: 'sw.js' });
  return ctx.createSubdomainServiceWorker;
}

function createMemoryFS() {
  const entries = new Map();
  return {
    async init() {},
    async seed() {},
    async getEntry(p) { return entries.get(p) || null; },
    async putEntry(e) { entries.set(e.path, e); },
    async removeEntry(p) { return entries.delete(p); },
    async readdir(dir) {
      const prefix = dir === '/' ? '/' : `${dir}/`;
      const out = [];
      for (const [k, v] of entries) {
        if (k !== dir && k.startsWith(prefix) && !k.slice(prefix.length).includes('/')) {
          out.push(v);
        }
      }
      return out;
    }
  };
}

class MockBroadcastBus {
  constructor() {
    this.endpoints = new Set();
  }
  createChannel() {
    const listeners = new Set();
    const ch = {
      postMessage: (data) => {
        for (const other of this.endpoints) {
          if (other === ch) continue;
          queueMicrotask(() => other._deliver(data));
        }
      },
      addEventListener: (type, fn) => {
        if (type === 'message') listeners.add(fn);
      },
      removeEventListener: (type, fn) => {
        if (type === 'message') listeners.delete(fn);
      },
      _deliver: (data) => {
        for (const fn of listeners) fn({ data });
      },
      close: () => {
        this.endpoints.delete(ch);
        listeners.clear();
      }
    };
    this.endpoints.add(ch);
    return ch;
  }
}

function makeOpHelpers(memory, hostState) {
  const view = new DataView(memory.buffer);
  const enc = new TextEncoder();
  const dec = new TextDecoder();

  const waitOp = async (ovPtr, timeoutMs = 2000) => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      hostState.drainQueue();
      if ((view.getUint32(ovPtr, true) & 1) !== 0) {
        return {
          err: view.getUint32(ovPtr + 4, true),
          continued: Number(view.getBigUint64(ovPtr + 8, true)),
          ext: view.getBigUint64(ovPtr + 16, true)
        };
      }
      await new Promise((r) => setTimeout(r, 2));
    }
    throw new Error(`Timed out waiting for overlapped operation at ${ovPtr}`);
  };

  const resetOv = (ovPtr) => {
    view.setUint32(ovPtr, 0, true);
    view.setUint32(ovPtr + 4, 0, true);
    view.setBigUint64(ovPtr + 8, 0n, true);
    view.setBigUint64(ovPtr + 16, 0n, true);
  };

  const writeStr = (ptr, str) => {
    const bytes = enc.encode(str);
    new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
    return bytes.length;
  };

  const readBytes = (ptr, len) => new Uint8Array(memory.buffer, ptr, len).slice();

  return { waitOp, resetOv, writeStr, readBytes, enc, dec };
}

test('Cross-tab virtual TCP connects, exchanges data, and enforces EADDRINUSE / ECONNREFUSED', async () => {
  const bus = new MockBroadcastBus();
  const exportsA = createHostContext();
  const exportsB = createHostContext();

  const memA = new WebAssembly.Memory({ initial: 2 });
  const memB = new WebAssembly.Memory({ initial: 2 });

  const hostA = await exportsA.washmhost({
    test: true,
    memory: memA,
    fs: createMemoryFS(),
    netOptions: {
      broadcastChannel: bus.createChannel(),
      bindProbeTimeoutMs: 15,
      connectTimeoutMs: 120
    }
  });
  const hostB = await exportsB.washmhost({
    test: true,
    memory: memB,
    fs: createMemoryFS(),
    netOptions: {
      broadcastChannel: bus.createChannel(),
      bindProbeTimeoutMs: 15,
      connectTimeoutMs: 120
    }
  });

  const opA = makeOpHelpers(memA, hostA.hostState);
  const opB = makeOpHelpers(memB, hostB.hostState);

  try {
    // 1. ECONNREFUSED when no tab is listening on 8080
    opB.resetOv(0);
    const addrLenB = opB.writeStr(1024, '127.0.0.1');
    hostB.env.net_open(0, 1024, addrLenB, 8080, 1);
    const refused = await opB.waitOp(0);
    assert.equal(refused.err, exportsB.wasiECONNREFUSED);

    // 2. Host A listens on 127.0.0.1:8080
    opA.resetOv(0);
    const addrLenA = opA.writeStr(1024, '127.0.0.1');
    hostA.env.net_open(0, 1024, addrLenA, 8080, 0);
    const listenRes = await opA.waitOp(0);
    assert.equal(listenRes.err, 0);
    const listenerHandle = listenRes.ext;

    // 3. Host B cannot bind the same port/scope -> EADDRINUSE
    opB.resetOv(64);
    hostB.env.net_open(64, 1024, addrLenB, 8080, 0);
    const conflict = await opB.waitOp(64);
    assert.equal(conflict.err, exportsB.wasiEADDRINUSE);

    // 4. Host A calls net_accept; Host B connects to 127.0.0.1:8080
    opA.resetOv(64);
    hostA.env.net_accept(64, listenerHandle);

    opB.resetOv(128);
    hostB.env.net_open(128, 1024, addrLenB, 8080, 1);

    const [acceptRes, connectRes] = await Promise.all([opA.waitOp(64), opB.waitOp(128)]);
    assert.equal(acceptRes.err, 0);
    assert.equal(connectRes.err, 0);
    const serverConn = acceptRes.ext;
    const clientConn = connectRes.ext;

    // 5. Bidirectional TCP byte exchange
    opB.resetOv(192);
    const reqLen = opB.writeStr(2048, 'PING\n');
    hostB.env.write(192, clientConn, 2048, reqLen);
    opA.resetOv(192);
    hostA.env.read(192, serverConn, 2048, 64);

    const [writeRes, readRes] = await Promise.all([opB.waitOp(192), opA.waitOp(192)]);
    assert.equal(writeRes.err, 0);
    assert.equal(readRes.err, 0);
    assert.equal(opA.dec.decode(opA.readBytes(2048, Number(readRes.ext))), 'PING\n');

    opA.resetOv(256);
    const respLen = opA.writeStr(4096, 'PONG\n');
    hostA.env.write(256, serverConn, 4096, respLen);
    opB.resetOv(256);
    hostB.env.read(256, clientConn, 4096, 64);

    const [writeRes2, readRes2] = await Promise.all([opA.waitOp(256), opB.waitOp(256)]);
    assert.equal(writeRes2.err, 0);
    assert.equal(readRes2.err, 0);
    assert.equal(opB.dec.decode(opB.readBytes(4096, Number(readRes2.ext))), 'PONG\n');

    hostB.env.handle_close(clientConn);
    hostA.env.handle_close(serverConn);
    hostA.env.handle_close(listenerHandle);
  } finally {
    hostA.virtualNet.close();
    hostB.virtualNet.close();
  }
});

test('net-bridge parses port origins, serializes requests, decodes chunked/CL responses, and relaxes iframe headers', () => {
  const bridge = loadNetBridge();

  assert.equal(bridge.parsePortOrigin('https://8080.kabi.bi'), 8080);
  assert.equal(bridge.parsePortOrigin('http://3000.localhost:5173'), 3000);
  assert.equal(bridge.parsePortOrigin('https://assets.kabi.bi'), null);
  assert.equal(bridge.parsePortOrigin('https://0.kabi.bi'), null);
  assert.equal(bridge.parsePortOrigin('https://65536.kabi.bi'), null);
  assert.equal(bridge.parsePortOrigin('https://8080.evil.com'), null);

  const rawReq = new TextDecoder().decode(
    bridge.serializeHttpRequest(
      {
        method: 'POST',
        path: '/submit?x=1',
        host: '8080.kabi.bi',
        headers: [['X-Test', 'ok'], ['Connection', 'keep-alive']]
      },
      'hello'
    )
  );
  assert.match(rawReq, /^POST \/submit\?x=1 HTTP\/1\.1\r\n/);
  assert.match(rawReq, /Host: 8080\.kabi\.bi\r\n/);
  assert.match(rawReq, /Connection: close\r\n/);
  assert.match(rawReq, /Content-Length: 5\r\n/);
  assert.ok(rawReq.endsWith('\r\n\r\nhello'));

  // Chunked response split across TCP packets
  let gotHeaders = null;
  const bodyChunks = [];
  let ended = false;
  const parser = bridge.createHttpResponseParser({
    method: 'GET',
    onHeaders: (h) => { gotHeaders = h; },
    onBodyChunk: (c) => bodyChunks.push(c),
    onEnd: () => { ended = true; },
    onError: (err) => assert.fail(err)
  });

  const enc = new TextEncoder();
  parser.push(enc.encode('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Frame-Options: DENY\r\n\r\n5\r\nhel'));
  parser.push(enc.encode('lo\r\n6\r\n world\r\n0\r\n\r\n'));

  assert.equal(gotHeaders.status, 200);
  assert.equal(ended, true);
  assert.equal(new TextDecoder().decode(Buffer.concat(bodyChunks.map((c) => Buffer.from(c)))), 'hello world');

  const relaxed = bridge.sanitizeFramingHeaders(gotHeaders.headers, 'iframe');
  const relaxedXfo = relaxed.find(([k]) => k.toLowerCase() === 'x-frame-options');
  assert.equal(relaxedXfo && relaxedXfo[1], 'SAMEORIGIN');
  const untouched = bridge.sanitizeFramingHeaders(gotHeaders.headers, 'document');
  const untouchedXfo = untouched.find(([k]) => k.toLowerCase() === 'x-frame-options');
  assert.equal(untouchedXfo && untouchedXfo[1], 'DENY');
});

test('Subdomain Service Worker handles cold shell, recursion guard, warm proxy, and brother failover', async () => {
  const bridge = loadNetBridge();
  const createSw = loadServiceWorker(bridge);
  const sw = createSw(
    {
      location: { origin: 'https://8080.kabi.bi' },
      MohabbatNetBridge: bridge
    },
    { shellHtml: '<html><body>OUTER-SHELL</body></html>' }
  );

  const runFetch = (req) => new Promise((resolve) => {
    sw.handleFetch({
      request: req,
      respondWith: (p) => resolve(Promise.resolve(p))
    });
  });

  // 1. Cold navigation returns outer shell
  const coldNav = await runFetch({
    url: 'https://8080.kabi.bi/app',
    method: 'GET',
    mode: 'navigate',
    destination: 'document',
    headers: new Headers()
  });
  assert.equal(coldNav.status, 200);
  assert.match(await coldNav.text(), /OUTER-SHELL/);

  // 2. Cold iframe navigation is blocked from nesting (returns 503)
  const coldIframe = await runFetch({
    url: 'https://8080.kabi.bi/app',
    method: 'GET',
    mode: 'navigate',
    destination: 'iframe',
    headers: new Headers()
  });
  assert.equal(coldIframe.status, 503);

  // 3. Register two cooperating bridge ports
  const mc1 = new MessageChannel();
  const mc2 = new MessageChannel();
  let port2Calls = 0;

  mc1.port1.on('message', (msg) => {
    if (msg.type === 'http-request') {
      mc1.port1.postMessage({
        type: 'http-headers',
        id: msg.id,
        status: 200,
        statusText: 'OK',
        headers: [['Content-Type', 'text/plain'], ['X-Frame-Options', 'DENY']]
      });
      mc1.port1.postMessage({ type: 'http-chunk', id: msg.id, chunk: new TextEncoder().encode('from-brother-1') });
      mc1.port1.postMessage({ type: 'http-end', id: msg.id });
    }
  });
  mc2.port1.on('message', (msg) => {
    if (msg.type === 'http-request') {
      port2Calls++;
      mc2.port1.postMessage({
        type: 'http-headers',
        id: msg.id,
        status: 200,
        statusText: 'OK',
        headers: [['Content-Type', 'text/plain']]
      });
      mc2.port1.postMessage({ type: 'http-chunk', id: msg.id, chunk: new TextEncoder().encode('from-brother-2') });
      mc2.port1.postMessage({ type: 'http-end', id: msg.id });
    }
  });

  try {
    sw.handleMessage({ data: { type: 'register-bridge' }, ports: [mc2.port2] });
    sw.handleMessage({ data: { type: 'register-bridge' }, ports: [mc1.port2] });

    // Warm iframe fetch -> served via brother 1 with relaxed X-Frame-Options
    const warm1 = await runFetch({
      url: 'https://8080.kabi.bi/app',
      method: 'GET',
      mode: 'navigate',
      destination: 'iframe',
      headers: new Headers()
    });
    assert.equal(warm1.status, 200);
    assert.equal(warm1.headers.get('x-frame-options'), 'SAMEORIGIN');
    assert.equal(await warm1.text(), 'from-brother-1');

    // Remove brother 1 -> next request seamlessly fails over to brother 2
    sw.removeBridgePort(mc1.port2);
    const warm2 = await runFetch({
      url: 'https://8080.kabi.bi/next',
      method: 'GET',
      mode: 'cors',
      destination: '',
      headers: new Headers()
    });
    assert.equal(warm2.status, 200);
    assert.equal(await warm2.text(), 'from-brother-2');
    assert.equal(port2Calls, 1);

    // Top-level navigation always returns shell.html even while brother 2 is registered
    const topNav = await runFetch({
      url: 'https://8080.kabi.bi/reload-page',
      method: 'GET',
      mode: 'navigate',
      destination: 'document',
      headers: new Headers()
    });
    assert.equal(topNav.status, 200);
    assert.equal(await topNav.text(), '<html><body>OUTER-SHELL</body></html>');

    // Unregister by bridgeId removes the port cleanly
    const mc3 = new MessageChannel();
    const mc4 = new MessageChannel();
    let mc4GotBody = null;
    mc4.port1.on('message', (msg) => {
      if (msg.type === 'http-request') {
        mc4GotBody = new TextDecoder().decode(msg.body);
        mc4.port1.postMessage({
          type: 'http-headers',
          id: msg.id,
          status: 200,
          statusText: 'OK',
          headers: [['Content-Type', 'text/plain']]
        });
        mc4.port1.postMessage({ type: 'http-chunk', id: msg.id, chunk: new TextEncoder().encode('post-ok') });
        mc4.port1.postMessage({ type: 'http-end', id: msg.id });
      }
    });
    try {
      sw.handleMessage({ data: { type: 'register-bridge', bridgeId: 'b-3' }, ports: [mc3.port2] });
      sw.handleMessage({ data: { type: 'unregister-bridge', bridgeId: 'b-3' } });
      assert.equal(sw.bridgePorts.has(mc3.port2), false);

      // POST body retry across ports does not detach body.buffer
      sw.removeBridgePort(mc2.port2);
      const deadMc = new MessageChannel();
      const swWithShortTimeout = createSw(
        { location: { origin: 'https://8080.kabi.bi' }, fetch: async () => new Response('<html>shell</html>') },
        { shellHtml: '<html>shell</html>', headersTimeoutMs: 25 }
      );
      swWithShortTimeout.handleMessage({ data: { type: 'register-bridge', bridgeId: 'dead' }, ports: [deadMc.port2] });
      swWithShortTimeout.handleMessage({ data: { type: 'register-bridge', bridgeId: 'live' }, ports: [mc4.port2] });
      let retryHandler = null;
      swWithShortTimeout.handleFetch({
        request: {
          url: 'https://8080.kabi.bi/submit',
          method: 'POST',
          mode: 'cors',
          destination: '',
          headers: new Headers(),
          arrayBuffer: async () => new TextEncoder().encode('hello-post').buffer
        },
        respondWith(p) { retryHandler = p; }
      });
      const postRes = await retryHandler;
      assert.equal(postRes.status, 200);
      assert.equal(await postRes.text(), 'post-ok');
      assert.equal(mc4GotBody, 'hello-post');
      deadMc.port1.close();
      deadMc.port2.close();
    } finally {
      mc3.port1.close();
      mc3.port2.close();
      mc4.port1.close();
      mc4.port2.close();
    }
  } finally {
    mc1.port1.close();
    mc1.port2.close();
    mc2.port1.close();
    mc2.port2.close();
  }
});

test('MITM identity includes subjectAltName for DNS and IPv4 hosts', async () => {
  const exports = createHostContext();

  const dnsId = await exports.createMitmIdentity('api.github.com');
  const dnsCert = new X509Certificate(Buffer.from(dnsId.certDer));
  assert.equal(dnsCert.subjectAltName, 'DNS:api.github.com');
  assert.equal(dnsCert.checkHost('api.github.com'), 'api.github.com');
  assert.equal(dnsCert.checkHost('other.example.com'), undefined);

  const ipId = await exports.createMitmIdentity('127.0.0.1');
  const ipCert = new X509Certificate(Buffer.from(ipId.certDer));
  assert.equal(ipCert.subjectAltName, 'IP Address:127.0.0.1');
  assert.equal(ipCert.checkIP('127.0.0.1'), '127.0.0.1');
});
