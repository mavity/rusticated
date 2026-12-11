const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { test } = require('node:test');

test('Windows directory stats include execute bits for shell cd', {
  skip: process.platform !== 'win32',
}, async () => {
  const sourceNodeHost = path.resolve(__dirname, '..', '..', '..', 'mohabbat', 'washmhost', 'js', 'node', 'index.js');
  const targetModule = fs.existsSync(sourceNodeHost)
    ? sourceNodeHost
    : path.resolve(__dirname, '..', 'washmhost-node.mjs');
  const { marshalStat } = await import(pathToFileURL(targetModule).href);
  const root = path.parse(process.cwd()).root;
  const stat = fs.statSync(root, { bigint: true });
  const mode = marshalStat(stat).readUInt32LE(4);

  assert.equal(mode & 0o111, 0o111);
});
