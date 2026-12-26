'use strict';

const assert = require('node:assert');
const util = require('node:util');
const repl = require('node:repl');

// 1. Basic & ANSI colored util.inspect
assert.strictEqual(util.inspect(null), 'null');
assert.strictEqual(util.inspect(undefined), 'undefined');
assert.strictEqual(util.inspect(-0), '-0');
assert.strictEqual(util.inspect(42n), '42n');
assert.strictEqual(util.inspect('hi\nthere'), "'hi\\nthere'");

const colored = util.inspect({ a: 1, b: 'ok' }, { colors: true });
assert.ok(colored.includes('\u001b[33m1\u001b[39m'));
assert.ok(colored.includes("\u001b[32m'ok'\u001b[39m"));

// 2. Multi-line wrapping & compact: false
const wrapped = util.inspect({ alpha: 1, beta: 2 }, { compact: false });
assert.strictEqual(wrapped, '{\n  alpha: 1,\n  beta: 2\n}');

// 3. Truncation (arrays & strings)
const longArr = [1, 2, 3, 4, 5];
assert.strictEqual(
  util.inspect(longArr, { maxArrayLength: 2 }),
  '[ 1, 2, ... 3 more items ]'
);
assert.strictEqual(
  util.inspect('abcdefghij', { maxStringLength: 4 }),
  "'abcd'... 6 more characters"
);

// 4. Circular references (<ref *1> / [Circular *1])
const circ = { name: 'root' };
circ.self = circ;
const circOut = util.inspect(circ);
assert.ok(circOut.includes('<ref *1>'));
assert.ok(circOut.includes('[Circular *1]'));

// 5. Class instance prefix, null-prototype, Symbol keys, getters, custom inspect
class Box {
  constructor(x) { this.x = x; }
  get doubled() { return this.x * 2; }
}
assert.strictEqual(util.inspect(new Box(3)), 'Box { x: 3 }');
const nullProto = Object.create(null);
nullProto.a = 1;
assert.strictEqual(util.inspect(nullProto), '[Object: null prototype] { a: 1 }');

const sym = Symbol('tag');
assert.strictEqual(util.inspect({ [sym]: 7 }), '{ [Symbol(tag)]: 7 }');

const withGetter = Object.defineProperty({}, 'prop', {
  enumerable: true,
  get() { return 99; },
});
assert.strictEqual(util.inspect(withGetter), '{ prop: [Getter] }');
assert.strictEqual(util.inspect(withGetter, { getters: true }), '{ prop: 99 }');

const customObj = {
  [util.inspect.custom]() { return 'CustomRepr<42>'; },
};
assert.strictEqual(util.inspect(customObj), 'CustomRepr<42>');

// 6. Promise state inspection via native Boa helper
const pending = new Promise(() => {});
const fulfilled = Promise.resolve(42);
const rejected = Promise.reject(new Error('boom'));
rejected.catch(() => {}); // prevent unhandled rejection

assert.strictEqual(util.inspect(pending), 'Promise { <pending> }');
assert.strictEqual(util.inspect(fulfilled), 'Promise { 42 }');
assert.ok(util.inspect(rejected).startsWith('Promise { <rejected> Error: boom'));

// 7. node:repl API & completion helper
assert.strictEqual(typeof repl.start, 'function');
assert.strictEqual(typeof repl.REPLServer, 'function');
assert.strictEqual(typeof repl.Recoverable, 'function');
assert.strictEqual(typeof repl.REPL_MODE_SLOPPY, 'symbol');
assert.strictEqual(typeof repl.REPL_MODE_STRICT, 'symbol');

const srv = repl.start({ prompt: 'test> ' });
assert.strictEqual(srv.getPrompt(), 'test> ');
let ranCustom = false;
srv.defineCommand('hello', {
  help: 'say hello',
  action(arg) { ranCustom = arg === 'world'; },
});
assert.strictEqual(globalThis.__mohabbatReplRunCommand('.hello', 'world'), true);
assert.strictEqual(ranCustom, true);

const dotComp = globalThis.__mohabbatReplComplete('.he');
assert.ok(dotComp.hits.includes('.help'));
assert.ok(dotComp.hits.includes('.hello'));

const reqComp = globalThis.__mohabbatReplComplete("require('node:re");
assert.ok(reqComp.hits.includes('node:repl'));
assert.ok(reqComp.hits.includes('node:readline'));

const propComp = globalThis.__mohabbatReplComplete('Math.sq');
assert.ok(propComp.hits.includes('sqrt'));
