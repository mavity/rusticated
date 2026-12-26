'use strict';

const assert = require('node:assert');
const crypto = require('node:crypto');
const zlib = require('node:zlib');
const net = require('node:net');
const http = require('node:http');
const { Readable, Writable } = require('node:stream');
const { pipeline } = require('node:stream/promises');

async function main() {
  // 1. node:crypto hashes, HMAC, PBKDF2, AES-256-GCM, randomUUID, timingSafeEqual
  assert.strictEqual(
    crypto.createHash('sha256').update('hello').digest('hex'),
    '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824'
  );
  assert.strictEqual(
    crypto.createHash('md5').update('hello').digest('hex'),
    '5d41402abc4b2a76b9719d911017c592'
  );
  assert.strictEqual(
    crypto.createHmac('sha256', 'secret').update('message').digest('hex'),
    '8b5f48702995c1598c573db1e21866a9b825d4a794d169d7060a03605796360b'
  );
  const dk = crypto.pbkdf2Sync('password', 'salt', 100, 32, 'sha256');
  assert.strictEqual(dk.length, 32);

  const key = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from('aad'));
  const ct = Buffer.concat([cipher.update('top secret payload', 'utf8'), cipher.final()]);
  const tag = cipher.getAuthTag();
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
  decipher.setAAD(Buffer.from('aad'));
  decipher.setAuthTag(tag);
  const pt = Buffer.concat([decipher.update(ct), decipher.final()]).toString('utf8');
  assert.strictEqual(pt, 'top secret payload');

  const uuid = crypto.randomUUID();
  assert.match(uuid, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.strictEqual(crypto.timingSafeEqual(Buffer.from('abc'), Buffer.from('abc')), true);
  assert.strictEqual(crypto.timingSafeEqual(Buffer.from('abc'), Buffer.from('abd')), false);

  // WebCrypto global crypto.subtle
  const digestBuf = await globalThis.crypto.subtle.digest('SHA-256', Buffer.from('hello'));
  assert.strictEqual(
    Buffer.from(digestBuf).toString('hex'),
    '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824'
  );
  const hmacKey = await globalThis.crypto.subtle.importKey(
    'raw', Buffer.from('secret'), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']
  );
  const sig = await globalThis.crypto.subtle.sign('HMAC', hmacKey, Buffer.from('message'));
  assert.strictEqual(await globalThis.crypto.subtle.verify('HMAC', hmacKey, sig, Buffer.from('message')), true);

  // 2. node:zlib sync + streaming
  const sample = Buffer.from('Mohabbat pure-Rust zlib compression test! '.repeat(20));
  const gz = zlib.gzipSync(sample);
  assert.ok(gz.length < sample.length);
  assert.deepStrictEqual(zlib.gunzipSync(gz), sample);
  assert.deepStrictEqual(zlib.inflateSync(zlib.deflateSync(sample)), sample);
  assert.deepStrictEqual(zlib.inflateRawSync(zlib.deflateRawSync(sample)), sample);

  const outChunks = [];
  await pipeline(
    Readable.from([sample]),
    zlib.createGzip(),
    zlib.createGunzip(),
    new Writable({ write(c, _e, cb) { outChunks.push(c); cb(); } })
  );
  assert.deepStrictEqual(Buffer.concat(outChunks), sample);

  // 3. node:net IP helpers + TCP loopback echo
  assert.strictEqual(net.isIP('127.0.0.1'), 4);
  assert.strictEqual(net.isIP('::1'), 6);
  assert.strictEqual(net.isIP('not-an-ip'), 0);

  const tcpPort = 39100 + (crypto.randomInt(0, 800));
  const tcpSrv = net.createServer((sock) => {
    sock.on('data', (chunk) => {
      sock.write(Buffer.from('ECHO:' + chunk.toString('utf8')));
      sock.end();
    });
  });
  await new Promise((res, rej) => {
    tcpSrv.on('error', rej);
    tcpSrv.listen(tcpPort, '127.0.0.1', res);
  });
  const tcpReply = await new Promise((res, rej) => {
    const client = net.createConnection(tcpPort, '127.0.0.1');
    const chunks = [];
    client.on('error', rej);
    client.on('connect', () => client.write('ping'));
    client.on('data', (c) => chunks.push(c));
    client.on('end', () => res(Buffer.concat(chunks).toString('utf8')));
  });
  tcpSrv.close();
  assert.strictEqual(tcpReply, 'ECHO:ping');

  // 4. node:http server + global fetch()
  const httpPort = 39900 + (crypto.randomInt(0, 800));
  const httpSrv = http.createServer((req, res) => {
    const body = [];
    req.on('data', (c) => body.push(c));
    req.on('end', () => {
      const payload = Buffer.concat(body).toString('utf8');
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ method: req.method, url: req.url, body: payload }));
    });
  });
  await new Promise((res, rej) => {
    httpSrv.on('error', rej);
    httpSrv.listen(httpPort, '127.0.0.1', res);
  });
  const fetchRes = await fetch(`http://127.0.0.1:${httpPort}/hello?x=1`, {
    method: 'POST',
    headers: { 'X-Custom': 'yes' },
    body: 'from-fetch',
  });
  httpSrv.close();
  assert.strictEqual(fetchRes.status, 200);
  assert.strictEqual(fetchRes.ok, true);
  assert.deepStrictEqual(await fetchRes.json(), {
    method: 'POST',
    url: '/hello?x=1',
    body: 'from-fetch',
  });

  // 5. Half-close (EOF) HTTP server test (mirrors browser virtual-net bridge)
  const hcPort = 40700 + (crypto.randomInt(0, 800));
  const hcSrv = http.createServer((req, res) => {
    setTimeout(() => {
      res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('Hello after half-close!\n');
    }, 5);
  });
  await new Promise((res, rej) => {
    hcSrv.on('error', rej);
    hcSrv.listen(hcPort, '127.0.0.1', res);
  });
  const hcReply = await new Promise((res, rej) => {
    const client = net.createConnection(hcPort, '127.0.0.1');
    const chunks = [];
    client.on('error', rej);
    client.on('connect', () => {
      client.write(`GET / HTTP/1.1\r\nHost: 127.0.0.1:${hcPort}\r\nConnection: close\r\n\r\n`);
    });
    client.on('data', (c) => chunks.push(c));
    client.on('end', () => {
      client.destroy();
      res(Buffer.concat(chunks).toString('utf8'));
    });
  });
  hcSrv.close();
  assert.ok(hcReply.includes('200 OK'));
  assert.ok(hcReply.includes('Hello after half-close!'));
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
