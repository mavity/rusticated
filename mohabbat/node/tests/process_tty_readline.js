'use strict';

const assert = require('node:assert');
const tty = require('node:tty');
const readline = require('node:readline');
const rlPromises = require('node:readline/promises');
const { PassThrough } = require('node:stream');
const cp = require('node:child_process');

// Top-level spawnSync (where linear-memory sync I/O suspend is active)
const isWin = process.platform === 'win32';
const cmd = isWin ? 'cmd.exe' : '/bin/sh';
const args = isWin ? ['/d', '/s', '/c', 'exit /b 0'] : ['-c', 'exit 0'];
const syncRes = cp.spawnSync(cmd, args);
assert.strictEqual(syncRes.error, undefined);
assert.strictEqual(syncRes.status, 0);

async function main() {
  // 1. node:tty
  assert.strictEqual(typeof tty.isatty(0), 'boolean');
  assert.strictEqual(typeof tty.isatty(1), 'boolean');
  assert.strictEqual(typeof process.stdin.setRawMode, 'function');

  // 2. node:readline line-by-line async iteration
  const pt = new PassThrough();
  const rl = readline.createInterface({ input: pt });
  const linesPromise = (async () => {
    const out = [];
    for await (const line of rl) out.push(line);
    return out;
  })();
  pt.write('first line\r\nsecond ');
  pt.write('line\nthird line');
  pt.end();
  const lines = await linesPromise;
  assert.deepStrictEqual(lines, ['first line', 'second line', 'third line']);

  // 3. node:readline/promises question()
  const qIn = new PassThrough();
  const qOut = new PassThrough();
  let promptSeen = '';
  qOut.on('data', (c) => { promptSeen += c.toString('utf8'); });
  const rlp = rlPromises.createInterface({ input: qIn, output: qOut });
  const ansP = rlp.question('Name? ');
  qIn.write('Mohabbat\n');
  const ans = await ansP;
  rlp.close();
  assert.strictEqual(promptSeen, 'Name? ');
  assert.strictEqual(ans, 'Mohabbat');

  // 4. async child_process.spawn
  const exitCode = await new Promise((resolve, reject) => {
    const child = cp.spawn(cmd, args);
    child.on('error', reject);
    child.on('close', (code) => resolve(code));
  });
  assert.strictEqual(exitCode, 0);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
