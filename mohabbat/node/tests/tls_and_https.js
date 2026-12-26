'use strict';

const assert = require('node:assert/strict');
const http = require('node:http');
const https = require('node:https');
const net = require('node:net');
const tls = require('node:tls');
const zlib = require('node:zlib');

async function main() {
  assert.strictEqual(typeof tls.connect, 'function');
  assert.strictEqual(typeof tls.TLSSocket, 'function');
  assert.strictEqual(typeof https.request, 'function');
  assert.strictEqual(typeof https.get, 'function');

  // 1. Test fetch() redirect following (302 -> 200) and gzip decompression locally.
  const srv = http.createServer((req, res) => {
    if (req.url === '/redirect') {
      res.writeHead(302, { Location: '/gzip' });
      res.end();
      return;
    }
    if (req.url === '/gzip') {
      const payload = zlib.gzipSync(Buffer.from(JSON.stringify({ ok: true, via: 'gzip-redirect' })));
      res.writeHead(200, {
        'Content-Type': 'application/json',
        'Content-Encoding': 'gzip',
        'Content-Length': String(payload.length),
      });
      res.end(payload);
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });

  const port = 18451;
  await new Promise((resolve) => srv.listen(port, '127.0.0.1', resolve));
  try {
    const resp = await fetch(`http://127.0.0.1:${port}/redirect`);
    assert.strictEqual(resp.status, 200);
    const body = await resp.json();
    assert.deepStrictEqual(body, { ok: true, via: 'gzip-redirect' });
  } finally {
    await new Promise((resolve) => srv.close(resolve));
  }

  // 1b. Verify HTTP/1.1 keep-alive connection reuse across sequential fetch() calls.
  let kaConnections = 0;
  const kaSrv = net.createServer((sock) => {
    kaConnections++;
    let buf = '';
    sock.on('data', (chunk) => {
      buf += chunk.toString('utf8');
      while (buf.includes('\r\n\r\n')) {
        const idx = buf.indexOf('\r\n\r\n');
        const head = buf.slice(0, idx);
        buf = buf.slice(idx + 4);
        const m = /^GET\s+(\S+)/.exec(head);
        const body = JSON.stringify({ path: m ? m[1] : '/', conn: kaConnections });
        sock.write(
          `HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: keep-alive\r\nContent-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`
        );
      }
    });
  });
  const kaPort = 18453;
  await new Promise((resolve) => kaSrv.listen(kaPort, '127.0.0.1', resolve));
  try {
    const r1 = await fetch(`http://127.0.0.1:${kaPort}/one`);
    assert.deepStrictEqual(await r1.json(), { path: '/one', conn: 1 });
    const r2 = await fetch(`http://127.0.0.1:${kaPort}/two`);
    assert.deepStrictEqual(await r2.json(), { path: '/two', conn: 1 });
    assert.strictEqual(kaConnections, 1, 'expected second fetch to reuse pooled keep-alive socket');
  } finally {
    http.globalAgent.destroy();
    await new Promise((resolve) => kaSrv.close(resolve));
  }

  // 2. Live HTTPS test against registry.npmjs.org (pure-Rust rustls + net_cert_verify).
  const res = await fetch('https://registry.npmjs.org/is-odd', {
    headers: { Accept: 'application/vnd.npm.install-v1+json' },
  });
  assert.strictEqual(res.status, 200);
  const meta = await res.json();
  assert.strictEqual(meta.name, 'is-odd');
  assert.ok(meta['dist-tags'] && meta['dist-tags'].latest);

  // Verify mismatched servername is rejected by net_cert_verify before app data is sent.
  let rejected = false;
  try {
    await new Promise((resolve, reject) => {
      const req = https.get({
        hostname: 'registry.npmjs.org',
        port: 443,
        path: '/is-odd',
        servername: 'definitely-not-npmjs.invalid',
      }, () => resolve());
      req.on('error', reject);
    });
  } catch (err) {
    rejected = true;
    assert.ok(String(err.message).length > 0);
  }
  assert.strictEqual(rejected, true, 'expected TLS hostname mismatch to be rejected');

  console.log('tls_and_https ok');
}

main().catch((e) => {
  console.error(e && e.stack ? e.stack : e);
  process.exitCode = 1;
});
