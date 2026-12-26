import assert from 'node:assert';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { ReadableStream as WebReadable, TransformStream as WebTransform } from 'node:stream/web';
import test, { mock } from 'node:test';

// 1. import.meta properties
assert.ok(import.meta.url.startsWith('file://'));
assert.ok(import.meta.filename.endsWith('web_and_esm.mjs'));
assert.ok(import.meta.dirname.endsWith('tests'));

// 2. Dynamic import() of builtin + temp ESM + CJS interop + package.json exports
const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'mohabbat-esm-'));
try {
  const helperMjs = path.join(tmpDir, 'helper.mjs');
  await fsp.writeFile(helperMjs, 'export const answer = 42; export default function mul(a, b) { return a * b; }\n');
  const helperMod = await import(helperMjs);
  assert.strictEqual(helperMod.answer, 42);
  assert.strictEqual(helperMod.default(6, 7), 42);

  const cjsFile = path.join(tmpDir, 'legacy.cjs');
  await fsp.writeFile(cjsFile, 'module.exports = { greeting: "hi-from-cjs", double: (x) => x * 2 };\n');
  const cjsMod = await import(cjsFile);
  assert.strictEqual(cjsMod.greeting, 'hi-from-cjs');
  assert.strictEqual(cjsMod.double(21), 42);

  // package.json exports conditional resolution
  const pkgDir = path.join(tmpDir, 'node_modules', 'demo-pkg');
  await fsp.mkdir(pkgDir, { recursive: true });
  await fsp.writeFile(path.join(pkgDir, 'package.json'), JSON.stringify({
    name: 'demo-pkg',
    type: 'module',
    exports: {
      '.': { import: './esm.mjs', require: './cjs.cjs' },
      './sub/*': './sub/*.mjs',
    },
  }));
  await fsp.writeFile(path.join(pkgDir, 'esm.mjs'), 'export const mode = "esm";\n');
  await fsp.writeFile(path.join(pkgDir, 'cjs.cjs'), 'module.exports = { mode: "cjs" };\n');
  await fsp.mkdir(path.join(pkgDir, 'sub'), { recursive: true });
  await fsp.writeFile(path.join(pkgDir, 'sub', 'thing.mjs'), 'export const ok = true;\n');

  const runnerMjs = path.join(tmpDir, 'runner.mjs');
  await fsp.writeFile(runnerMjs, 'import { mode } from "demo-pkg"; import { ok } from "demo-pkg/sub/thing"; export { mode, ok };\n');
  const runnerMod = await import(runnerMjs);
  assert.strictEqual(runnerMod.mode, 'esm');
  assert.strictEqual(runnerMod.ok, true);
} finally {
  await fsp.rm(tmpDir, { recursive: true, force: true });
}

// 3. Blob, File, FormData, Headers, Request, Response
const blob = new Blob(['Hello, ', new Uint8Array([87, 111, 114, 108, 100])], { type: 'text/plain' });
assert.strictEqual(blob.size, 12);
assert.strictEqual(await blob.text(), 'Hello, World');
assert.strictEqual(await blob.slice(7).text(), 'World');

const file = new File(['abc'], 'sample.txt', { type: 'text/plain', lastModified: 1234 });
assert.strictEqual(file.name, 'sample.txt');
assert.strictEqual(file.lastModified, 1234);

const fd = new FormData();
fd.append('k', 'v1');
fd.append('k', 'v2');
assert.deepStrictEqual(fd.getAll('k'), ['v1', 'v2']);

const h = new Headers({ 'Content-Type': 'application/json' });
h.append('X-Test', 'a');
h.append('x-test', 'b');
assert.strictEqual(h.get('content-type'), 'application/json');
assert.strictEqual(h.get('x-test'), 'a, b');

const resp = Response.json({ ok: true }, { status: 201 });
assert.strictEqual(resp.ok, true);
assert.strictEqual(resp.status, 201);
assert.deepStrictEqual(await resp.json(), { ok: true });

// 4. Web Streams (ReadableStream + TransformStream)
const rs = new WebReadable({
  start(c) {
    c.enqueue('foo');
    c.enqueue('bar');
    c.close();
  },
});
const ts = new WebTransform({
  transform(chunk, c) { c.enqueue(chunk.toUpperCase()); },
});
const out = [];
for await (const chunk of rs.pipeThrough(ts)) out.push(chunk);
assert.deepStrictEqual(out, ['FOO', 'BAR']);

// 5. util.parseArgs
const parsed = parseArgs({
  args: ['-v', '--port=8080', '--tag', 'a', '--tag', 'b', '--', '--literal'],
  options: {
    verbose: { type: 'boolean', short: 'v' },
    port: { type: 'string', short: 'p' },
    tag: { type: 'string', multiple: true },
  },
  allowPositionals: true,
});
assert.strictEqual(parsed.values.verbose, true);
assert.strictEqual(parsed.values.port, '8080');
assert.deepStrictEqual(parsed.values.tag, ['a', 'b']);
assert.deepStrictEqual(parsed.positionals, ['--literal']);

// 6. node:test + mock.fn
test('mock and async assertions work', async () => {
  const fn = mock.fn((x) => x + 1);
  assert.strictEqual(fn(41), 42);
  assert.strictEqual(fn.mock.callCount(), 1);
});
