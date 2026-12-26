'use strict';

const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const util = require('node:util');
const EventEmitter = require('node:events');

// 1. Error .code on missing file & missing module
let enoentErr = null;
try {
  fs.readFileSync(path.join(os.tmpdir(), '__mohabbat_definitely_missing_file_12345.txt'));
} catch (e) {
  enoentErr = e;
}
assert.ok(enoentErr instanceof Error);
assert.strictEqual(enoentErr.code, 'ENOENT');

let modErr = null;
try {
  require('./__definitely_missing_module_12345');
} catch (e) {
  modErr = e;
}
assert.ok(modErr instanceof Error);
assert.strictEqual(modErr.code, 'MODULE_NOT_FOUND');

// 2. Sync I/O suspension inside self-hosted Array.prototype.map + reentrant guard
const tmpFile = path.join(os.tmpdir(), 'mohabbat_node_core_test_' + Date.now() + '.txt');
fs.writeFileSync(tmpFile, 'hello-mohabbat');
const contents = [tmpFile].map((p) => fs.readFileSync(p, 'utf8'));
assert.deepStrictEqual(contents, ['hello-mohabbat']);
fs.unlinkSync(tmpFile);

let reentrantErr = null;
try {
  JSON.parse('{"a":1}', (k, v) => {
    if (k === 'a') fs.existsSync(tmpFile);
    return v;
  });
} catch (e) {
  reentrantErr = e;
}
assert.ok(reentrantErr && String(reentrantErr.message).includes('ERR_SYNC_IO_IN_REENTRANT_CALLBACK'));

// 3. Buffer binary read/write & encodings
const buf = Buffer.alloc(16);
buf.writeUInt32LE(0x12345678, 0);
buf.writeInt16BE(-1234, 4);
buf.writeDoubleBE(3.141592653589793, 8);
assert.strictEqual(buf.readUInt32LE(0), 0x12345678);
assert.strictEqual(buf.readInt16BE(4), -1234);
assert.strictEqual(buf.readDoubleBE(8), 3.141592653589793);
assert.strictEqual(Buffer.from('hello world').toString('base64url'), 'aGVsbG8gd29ybGQ');
assert.strictEqual(Buffer.from('aGVsbG8gd29ybGQ', 'base64url').toString('utf8'), 'hello world');
assert.strictEqual(Buffer.from('abc').indexOf('b'), 1);
assert.strictEqual(Buffer.from('abc').includes('bc'), true);

// 4. EventEmitter unhandled 'error' throws, prependListener, eventNames
const ee = new EventEmitter();
assert.throws(() => ee.emit('error', new Error('boom')), /boom/);
const order = [];
ee.on('ev', () => order.push('second'));
ee.prependListener('ev', () => order.push('first'));
ee.emit('ev');
assert.deepStrictEqual(order, ['first', 'second']);
assert.deepStrictEqual(ee.eventNames(), ['ev']);

// 5. path.relative, posix vs win32
assert.strictEqual(path.posix.relative('/data/orandea/test/aaa', '/data/orandea/impl/bbb'), '../../impl/bbb');
assert.strictEqual(path.win32.sep, '\\');
assert.strictEqual(path.win32.join('C:\\foo', 'bar', '..', 'baz'), 'C:\\foo\\baz');

// 6. util.format & util.isDeepStrictEqual & assert.deepStrictEqual
assert.strictEqual(util.format('%s=%d (%j) %%', 'x', 42, { a: 1 }), 'x=42 ({"a":1}) %');
assert.strictEqual(util.isDeepStrictEqual({ a: 1, b: 2 }, { b: 2, a: 1 }), true);
assert.strictEqual(util.isDeepStrictEqual(NaN, NaN), true);
assert.strictEqual(util.isDeepStrictEqual(+0, -0), false);
assert.deepStrictEqual(new Map([['a', 1]]), new Map([['a', 1]]));

// 7. Timers return Timeout/Immediate handles + nextTick before Promise microtask before setImmediate
const tickOrder = [];
const imm = setImmediate(() => {
  tickOrder.push('immediate');
  assert.deepStrictEqual(tickOrder, ['sync', 'nextTick', 'microtask', 'immediate']);
});
assert.strictEqual(typeof imm.ref, 'function');
assert.strictEqual(typeof imm.unref, 'function');
assert.strictEqual(imm.hasRef(), true);

const unrefTimer = setTimeout(() => {
  throw new Error('unref timer should not keep loop alive');
}, 60000);
assert.strictEqual(typeof unrefTimer.unref, 'function');
unrefTimer.unref();
assert.strictEqual(unrefTimer.hasRef(), false);

Promise.resolve().then(() => tickOrder.push('microtask'));
process.nextTick(() => tickOrder.push('nextTick'));
tickOrder.push('sync');

// 8. Long loop exceeding VM_BUDGET must yield via timer_set(0) and NOT exit silently
let loopSum = 0;
for (let i = 0; i < 300000; i++) loopSum += 1;
assert.strictEqual(loopSum, 300000);

console.log('CORE_RUNTIME_OK');
