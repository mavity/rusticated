'use strict';

const assert = require('node:assert/strict');
const http = require('node:http');
const https = require('node:https');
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

  // 2. Live HTTPS test against registry.npmjs.org (pure-Rust rustls + net_cert_verify).
  try {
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
  } catch (err) {
    // Allow offline environments where DNS/internet is unavailable without failing the suite.
    const msg = String(err && err.message || err);
    if (!msg.includes('ENOTFOUND') && !msg.includes('ECONNREFUSED') && !msg.includes('errno')) {
      throw err;
    }
  }

  console.log('tls_and_https ok');
}

main().catch((e) => {
  console.error(e && e.stack ? e.stack : e);
  process.exitCode = 1;
});
