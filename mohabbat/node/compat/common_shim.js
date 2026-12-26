'use strict';

// Lightweight Node test/common shim for running upstream nodejs/node test/parallel/*
// suites inside mohabbat/node without V8-internal flags or worker_threads.
const assert = require('node:assert');
const path = require('node:path');

const mustCallChecks = [];

function mustCall(fn, exact) {
  if (typeof fn === 'number') { exact = fn; fn = () => {}; }
  if (fn === undefined) fn = () => {};
  if (exact === undefined) exact = 1;
  const ctx = { exact, actual: 0, name: fn.name || '<anonymous>' };
  mustCallChecks.push(ctx);
  return function (...args) {
    ctx.actual++;
    return fn.apply(this, args);
  };
}

function mustCallAtLeast(fn, minimum = 1) {
  if (typeof fn === 'number') { minimum = fn; fn = () => {}; }
  if (fn === undefined) fn = () => {};
  const ctx = { minimum, actual: 0, name: fn.name || '<anonymous>' };
  mustCallChecks.push(ctx);
  return function (...args) {
    ctx.actual++;
    return fn.apply(this, args);
  };
}

function mustNotCall(msg) {
  return function (...args) {
    assert.fail(msg || `Function should not have been called (args: ${args.length})`);
  };
}

function expectsError(settings) {
  return mustCall((err) => {
    assert.throws(() => { throw err; }, settings);
    return true;
  });
}

process.on('exit', (code) => {
  if (code !== 0) return;
  for (const c of mustCallChecks) {
    if (c.exact !== undefined && c.actual !== c.exact) {
      console.error(`Mismatched ${c.name} function calls. Expected exactly ${c.exact}, actual ${c.actual}.`);
      process.exit(1);
    }
    if (c.minimum !== undefined && c.actual < c.minimum) {
      console.error(`Mismatched ${c.name} function calls. Expected at least ${c.minimum}, actual ${c.actual}.`);
      process.exit(1);
    }
  }
});

const commonExports = {
  isWindows: process.platform === 'win32',
  isLinux: process.platform === 'linux',
  isOSX: process.platform === 'darwin',
  isMacOS: process.platform === 'darwin',
  isFreeBSD: process.platform === 'freebsd',
  isAIX: false,
  isSunOS: false,
  isIBMi: false,
  isMainThread: true,
  hasCrypto: true,
  hasIntl: false,
  mustCall,
  mustCallAtLeast,
  mustNotCall,
  mustSucceed(fn, exact) {
    return mustCall(function (err, ...args) {
      assert.ifError(err);
      if (typeof fn === 'function') return fn.apply(this, args);
    }, exact);
  },
  expectsError,
  skip(msg) {
    console.log('1..0 # Skipped: ' + (msg || ''));
    process.exit(0);
  },
  platformTimeout(ms) { return ms; },
  invalidArgTypeHelper(input) {
    if (input == null) return ` Received ${input}`;
    if (typeof input === 'function' && input.name) return ` Received function ${input.name}`;
    if (typeof input === 'object') {
      if (input.constructor && input.constructor.name) return ` Received an instance of ${input.constructor.name}`;
      return ' Received an object';
    }
    return ` Received type ${typeof input} (${typeof input === 'string' ? `'${input}'` : String(input)})`;
  },
  enoughTestMem: true,
  allowGlobals() {},
};

// Pre-populate require.cache for upstream test/common/index.js so `require('../common')`
// inside upstream test/parallel/test-*.js resolves to this shim.
const upstreamCommon = path.resolve(process.cwd(), 'target/node-compat-upstream/test/common/index.js');
require.cache[upstreamCommon] = {
  id: upstreamCommon,
  filename: upstreamCommon,
  exports: commonExports,
  loaded: true,
};
