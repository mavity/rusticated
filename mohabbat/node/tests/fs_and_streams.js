'use strict';

const assert = require('node:assert');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Readable, Writable, Transform, PassThrough } = require('node:stream');
const { pipeline } = require('node:stream/promises');
const { StringDecoder } = require('node:string_decoder');

async function main() {
  // 1. mkdtempSync + FD-level sync APIs
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'mohabbat-node-fs-'));
  try {
    const fileA = path.join(tmpDir, 'alpha.txt');
    const fd = fs.openSync(fileA, 'w+');
    const written = fs.writeSync(fd, 'Hello, Mohabbat!');
    assert.strictEqual(written, 16);
    const st = fs.fstatSync(fd);
    assert.strictEqual(st.size, 16);
    assert.strictEqual(st.isFile(), true);

    // Positional read from offset 7 ("Mohabbat!")
    const slice = Buffer.alloc(9);
    const nPos = fs.readSync(fd, slice, 0, 9, 7);
    assert.strictEqual(nPos, 9);
    assert.strictEqual(slice.toString('utf8'), 'Mohabbat!');

    // ftruncateSync
    fs.ftruncateSync(fd, 5);
    fs.closeSync(fd);
    assert.strictEqual(fs.readFileSync(fileA, 'utf8'), 'Hello');

    // 2. fs.promises.open FileHandle
    const fileB = path.join(tmpDir, 'beta.txt');
    const fh = await fsp.open(fileB, 'w+');
    await fh.write('0123456789ABCDEF');
    const bufB = Buffer.alloc(6);
    const r = await fh.read(bufB, 0, 6, 10);
    assert.strictEqual(r.bytesRead, 6);
    assert.strictEqual(bufB.toString('utf8'), 'ABCDEF');
    await fh.truncate(10);
    assert.strictEqual((await fh.stat()).size, 10);
    await fh.close();
    assert.strictEqual(await fsp.readFile(fileB, 'utf8'), '0123456789');

    // 3. createReadStream + Transform + createWriteStream via stream/promises.pipeline
    const fileC = path.join(tmpDir, 'gamma.txt');
    const upper = new Transform({
      transform(chunk, _enc, cb) {
        cb(null, Buffer.from(chunk.toString('utf8').toUpperCase()));
      },
      flush(cb) {
        cb(null, Buffer.from('!'));
      },
    });
    await pipeline(
      fs.createReadStream(fileA),
      upper,
      fs.createWriteStream(fileC)
    );
    assert.strictEqual(await fsp.readFile(fileC, 'utf8'), 'HELLO!');

    // Ranged createReadStream
    const chunks = [];
    for await (const c of fs.createReadStream(fileB, { start: 2, end: 5 })) {
      chunks.push(c);
    }
    assert.strictEqual(Buffer.concat(chunks).toString('utf8'), '2345');

    // 4. Writable cork/uncork & backpressure drain
    const collected = [];
    const sink = new Writable({
      highWaterMark: 4,
      write(chunk, _enc, cb) {
        collected.push(chunk.toString('utf8'));
        setTimeout(cb, 1);
      },
    });
    sink.cork();
    assert.strictEqual(sink.write(Buffer.from('ab')), true);
    assert.strictEqual(sink.write(Buffer.from('cd')), false);
    assert.strictEqual(collected.length, 0);
    const drained = new Promise((res) => sink.once('drain', res));
    sink.uncork();
    await drained;
    assert.deepStrictEqual(collected, ['ab', 'cd']);

    // 5. StringDecoder multi-byte UTF-8 split across chunks
    const dec = new StringDecoder('utf8');
    const euro = Buffer.from('€', 'utf8'); // E2 82 AC
    assert.strictEqual(euro.length, 3);
    assert.strictEqual(dec.write(euro.subarray(0, 1)), '');
    assert.strictEqual(dec.write(euro.subarray(1, 2)), '');
    assert.strictEqual(dec.write(euro.subarray(2, 3)), '€');
    assert.strictEqual(dec.end(), '');

    // Base64 carry-over
    const b64 = new StringDecoder('base64');
    const p1 = b64.write(Buffer.from('ab'));
    const p2 = b64.write(Buffer.from('cd'));
    const p3 = b64.end();
    assert.strictEqual(p1 + p2 + p3, Buffer.from('abcd').toString('base64'));
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
