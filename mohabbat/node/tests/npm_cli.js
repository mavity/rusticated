'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const zlib = require('node:zlib');
const crypto = require('node:crypto');
const cp = require('node:child_process');

// Build a valid POSIX ustar .tgz buffer from a map of { 'package/file': content }
function makeTgz(files) {
  const blocks = [];
  for (const [name, content] of Object.entries(files)) {
    const data = Buffer.isBuffer(content) ? content : Buffer.from(String(content), 'utf8');
    const hdr = Buffer.alloc(512, 0);
    hdr.write(name, 0, Math.min(100, Buffer.byteLength(name)), 'utf8');
    hdr.write('0000755\0', 100, 8, 'ascii');
    hdr.write('0000000\0', 108, 8, 'ascii');
    hdr.write('0000000\0', 116, 8, 'ascii');
    hdr.write(data.length.toString(8).padStart(11, '0') + '\0', 124, 12, 'ascii');
    hdr.write(Math.floor(Date.now() / 1000).toString(8).padStart(11, '0') + '\0', 136, 12, 'ascii');
    hdr.fill(0x20, 148, 156); // checksum placeholder
    hdr.write('0', 156, 1, 'ascii');
    hdr.write('ustar\0', 257, 6, 'ascii');
    hdr.write('00', 263, 2, 'ascii');
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += hdr[i];
    hdr.write(sum.toString(8).padStart(6, '0') + '\0 ', 148, 8, 'ascii');
    blocks.push(hdr);
    if (data.length > 0) {
      blocks.push(data);
      const rem = data.length % 512;
      if (rem !== 0) blocks.push(Buffer.alloc(512 - rem, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return zlib.gzipSync(Buffer.concat(blocks));
}

function sriSha512(buf) {
  return 'sha512-' + crypto.createHash('sha512').update(buf).digest('base64');
}

const NODE_EXE = path.resolve(process.execPath);

function runNpm(args, cwd) {
  return new Promise((resolve, reject) => {
    const child = cp.spawn(NODE_EXE, ['--mohabbat-npm', ...args], { cwd });
    const out = [];
    const err = [];
    child.stdout.on('data', (c) => out.push(c));
    child.stderr.on('data', (c) => err.push(c));
    child.on('error', reject);
    child.on('close', (code) => {
      resolve({
        code,
        stdout: Buffer.concat(out).toString('utf8'),
        stderr: Buffer.concat(err).toString('utf8'),
      });
    });
  });
}

async function main() {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'mohabbat-npm-test-'));

  // Build mock tarballs
  const leaf1Tgz = makeTgz({
    'package/package.json': JSON.stringify({
      name: 'pkg-leaf',
      version: '1.0.0',
      main: 'index.js',
      scripts: {
        postinstall: 'node postinstall.js',
      },
    }),
    'package/postinstall.js': "require('node:fs').writeFileSync('postinstall.marker', process.env.npm_lifecycle_event + ':' + process.env.npm_package_name);\n",
    'package/index.js': 'module.exports = { ver: "1.0.0" };\n',
  });
  const leaf2Tgz = makeTgz({
    'package/package.json': JSON.stringify({
      name: 'pkg-leaf',
      version: '2.0.0',
      main: 'index.js',
    }),
    'package/index.js': 'module.exports = { ver: "2.0.0" };\n',
  });
  const midTgz = makeTgz({
    'package/package.json': JSON.stringify({
      name: '@scope/pkg-mid',
      version: '1.2.0',
      main: 'index.js',
      bin: { 'mid-cli': './bin/mid.js' },
      dependencies: { 'pkg-leaf': '^1.0.0' },
      scripts: {
        preinstall: 'node preinstall.js',
      },
    }),
    'package/preinstall.js': "require('node:fs').writeFileSync('preinstall.marker', 'ok');\n",
    'package/index.js': 'const leaf = require("pkg-leaf"); module.exports = { mid: true, leafVer: leaf.ver };\n',
    'package/bin/mid.js': '#!/usr/bin/env node\nconsole.log("MID_CLI:" + process.argv.slice(2).join(","));\n',
  });
  const conflictTgz = makeTgz({
    'package/package.json': JSON.stringify({
      name: 'pkg-conflict',
      version: '1.0.0',
      main: 'index.js',
      dependencies: { 'pkg-leaf': '^2.0.0' },
    }),
    'package/index.js': 'const leaf = require("pkg-leaf"); module.exports = { conflictLeaf: leaf.ver };\n',
  });
  const uninstTgz = makeTgz({
    'package/package.json': JSON.stringify({
      name: 'pkg-uninst',
      version: '1.0.0',
      main: 'index.js',
      scripts: {
        preuninstall: 'node preuninstall.js',
      },
    }),
    'package/preuninstall.js': "require('node:fs').writeFileSync(require('node:path').join(process.env.INIT_CWD, 'preuninstall.marker'), process.env.npm_lifecycle_event);\n",
    'package/index.js': 'module.exports = 42;\n',
  });

  const tarballs = {
    '/tgz/pkg-leaf-1.0.0.tgz': leaf1Tgz,
    '/tgz/pkg-leaf-2.0.0.tgz': leaf2Tgz,
    '/tgz/pkg-mid-1.2.0.tgz': midTgz,
    '/tgz/pkg-conflict-1.0.0.tgz': conflictTgz,
    '/tgz/pkg-uninst-1.0.0.tgz': uninstTgz,
  };

  let baseUrl = '';
  const srv = http.createServer((req, res) => {
    if (tarballs[req.url]) {
      const buf = tarballs[req.url];
      res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': String(buf.length) });
      res.end(buf);
      return;
    }
    const packuments = {
      '/pkg-leaf': {
        name: 'pkg-leaf',
        'dist-tags': { latest: '2.0.0' },
        versions: {
          '1.0.0': {
            name: 'pkg-leaf',
            version: '1.0.0',
            dist: { tarball: `${baseUrl}/tgz/pkg-leaf-1.0.0.tgz`, integrity: sriSha512(leaf1Tgz) },
          },
          '2.0.0': {
            name: 'pkg-leaf',
            version: '2.0.0',
            dist: { tarball: `${baseUrl}/tgz/pkg-leaf-2.0.0.tgz`, integrity: sriSha512(leaf2Tgz) },
          },
        },
      },
      '/@scope%2Fpkg-mid': {
        name: '@scope/pkg-mid',
        'dist-tags': { latest: '1.2.0' },
        versions: {
          '1.2.0': {
            name: '@scope/pkg-mid',
            version: '1.2.0',
            bin: { 'mid-cli': './bin/mid.js' },
            dependencies: { 'pkg-leaf': '^1.0.0' },
            dist: { tarball: `${baseUrl}/tgz/pkg-mid-1.2.0.tgz`, integrity: sriSha512(midTgz) },
          },
        },
      },
      '/pkg-conflict': {
        name: 'pkg-conflict',
        'dist-tags': { latest: '1.0.0' },
        versions: {
          '1.0.0': {
            name: 'pkg-conflict',
            version: '1.0.0',
            dependencies: { 'pkg-leaf': '^2.0.0' },
            dist: { tarball: `${baseUrl}/tgz/pkg-conflict-1.0.0.tgz`, integrity: sriSha512(conflictTgz) },
          },
        },
      },
      '/pkg-uninst': {
        name: 'pkg-uninst',
        'dist-tags': { latest: '1.0.0' },
        versions: {
          '1.0.0': {
            name: 'pkg-uninst',
            version: '1.0.0',
            dist: { tarball: `${baseUrl}/tgz/pkg-uninst-1.0.0.tgz`, integrity: sriSha512(uninstTgz) },
          },
        },
      },
    };
    const p = packuments[req.url];
    if (p) {
      const body = Buffer.from(JSON.stringify(p));
      res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': String(body.length) });
      res.end(body);
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });

  const port = 18452;
  await new Promise((resolve) => srv.listen(port, '127.0.0.1', resolve));
  baseUrl = `http://127.0.0.1:${port}`;

  try {
    // 1. npm -v
    const verRes = await runNpm(['-v'], tmpDir);
    assert.strictEqual(verRes.code, 0, verRes.stderr);
    assert.ok(verRes.stdout.includes('mohabbat'));

    // 2. npm init -y
    const initRes = await runNpm(['init', '-y'], tmpDir);
    assert.strictEqual(initRes.code, 0, initRes.stderr);
    const pkg0 = JSON.parse(await fs.readFile(path.join(tmpDir, 'package.json'), 'utf8'));
    assert.strictEqual(pkg0.version, '1.0.0');

    // 3. npm install scoped + nested conflict + lifecycle scripts
    const instRes = await runNpm(['install', '@scope/pkg-mid', 'pkg-conflict', `--registry=${baseUrl}`], tmpDir);
    assert.strictEqual(instRes.code, 0, instRes.stdout + instRes.stderr);

    // Verify lifecycle markers
    const leafMarker = await fs.readFile(path.join(tmpDir, 'node_modules', 'pkg-leaf', 'postinstall.marker'), 'utf8');
    assert.strictEqual(leafMarker, 'postinstall:pkg-leaf');
    const midMarker = await fs.readFile(path.join(tmpDir, 'node_modules', '@scope', 'pkg-mid', 'preinstall.marker'), 'utf8');
    assert.strictEqual(midMarker, 'ok');

    // Verify lockfile v3 & nested conflict resolution
    const lock = JSON.parse(await fs.readFile(path.join(tmpDir, 'package-lock.json'), 'utf8'));
    assert.strictEqual(lock.lockfileVersion, 3);
    assert.strictEqual(lock.packages['node_modules/pkg-leaf'].version, '1.0.0');
    assert.strictEqual(lock.packages['node_modules/pkg-conflict/node_modules/pkg-leaf'].version, '2.0.0');

    // Verify .bin/mid-cli shim was generated
    const binShim = await fs.readFile(path.join(tmpDir, 'node_modules', '.bin', 'mid-cli'), 'utf8');
    assert.ok(binShim.startsWith('#!/usr/bin/env node'), binShim);
    assert.ok(binShim.includes('bin/mid.js'), binShim);

    // Verify require() resolves both hoisted 1.0.0 and nested 2.0.0
    const verifyReq = new Promise((resolve, reject) => {
      const child = cp.spawn(NODE_EXE, [
        '-e',
        'const m = require("@scope/pkg-mid"); const c = require("pkg-conflict"); console.log(JSON.stringify({ m, c }));',
      ], { cwd: tmpDir });
      const out = [];
      const err = [];
      child.stdout.on('data', (d) => out.push(d));
      child.stderr.on('data', (d) => err.push(d));
      child.on('error', reject);
      child.on('close', (code) => resolve({ code, stdout: Buffer.concat(out).toString('utf8'), stderr: Buffer.concat(err).toString('utf8') }));
    });
    const reqOut = await verifyReq;
    assert.strictEqual(reqOut.code, 0, reqOut.stderr);
    assert.deepStrictEqual(JSON.parse(reqOut.stdout.trim()), {
      m: { mid: true, leafVer: '1.0.0' },
      c: { conflictLeaf: '2.0.0' },
    });

    // 4. npm run with pre/post hooks and -- arg forwarding
    await fs.writeFile(path.join(tmpDir, 'pre.js'), "require('node:fs').appendFileSync('build.log', 'PRE:' + process.env.npm_lifecycle_event + '\\n');\n");
    await fs.writeFile(path.join(tmpDir, 'build.js'), "require('node:fs').appendFileSync('build.log', 'BUILD:' + process.argv.slice(2).join('|') + '\\n');\n");
    await fs.writeFile(path.join(tmpDir, 'post.js'), "require('node:fs').appendFileSync('build.log', 'POST:' + process.env.npm_lifecycle_event + '\\n');\n");
    const pkg1 = JSON.parse(await fs.readFile(path.join(tmpDir, 'package.json'), 'utf8'));
    pkg1.scripts.prebuild = 'node pre.js';
    pkg1.scripts.build = 'node build.js';
    pkg1.scripts.postbuild = 'node post.js';
    await fs.writeFile(path.join(tmpDir, 'package.json'), JSON.stringify(pkg1, null, 2));

    const runRes = await runNpm(['run', 'build', '--', 'alpha', 'beta'], tmpDir);
    assert.strictEqual(runRes.code, 0, runRes.stdout + runRes.stderr);
    const buildLog = await fs.readFile(path.join(tmpDir, 'build.log'), 'utf8');
    assert.strictEqual(buildLog, 'PRE:prebuild\nBUILD:alpha|beta\nPOST:postbuild\n');

    // 5. npm view & npm ls
    const viewRes = await runNpm(['view', '@scope/pkg-mid', 'version', `--registry=${baseUrl}`], tmpDir);
    assert.strictEqual(viewRes.code, 0, viewRes.stderr);
    assert.strictEqual(viewRes.stdout.trim(), '1.2.0');

    const lsRes = await runNpm(['ls'], tmpDir);
    assert.strictEqual(lsRes.code, 0, lsRes.stderr);
    assert.ok(lsRes.stdout.includes('@scope/pkg-mid@1.2.0'), lsRes.stdout);
    assert.ok(lsRes.stdout.includes('pkg-leaf@1.0.0'), lsRes.stdout);

    // 6. npm install + npm uninstall with preuninstall hook
    const instUn = await runNpm(['install', 'pkg-uninst', `--registry=${baseUrl}`], tmpDir);
    assert.strictEqual(instUn.code, 0, instUn.stdout + instUn.stderr);
    const unRes = await runNpm(['uninstall', 'pkg-uninst'], tmpDir);
    assert.strictEqual(unRes.code, 0, unRes.stdout + unRes.stderr);
    const preUnMarker = await fs.readFile(path.join(tmpDir, 'preuninstall.marker'), 'utf8');
    assert.strictEqual(preUnMarker, 'preuninstall');
    let stillExists = true;
    try { await fs.stat(path.join(tmpDir, 'node_modules', 'pkg-uninst')); } catch (_) { stillExists = false; }
    assert.strictEqual(stillExists, false);

    // 7. Verify --ignore-scripts skips lifecycle scripts
    await fs.rm(path.join(tmpDir, 'preuninstall.marker'), { force: true });
    const instNoScripts = await runNpm(['install', 'pkg-uninst', '--ignore-scripts', `--registry=${baseUrl}`], tmpDir);
    assert.strictEqual(instNoScripts.code, 0, instNoScripts.stdout + instNoScripts.stderr);
    const unNoScripts = await runNpm(['uninstall', 'pkg-uninst', '--ignore-scripts'], tmpDir);
    assert.strictEqual(unNoScripts.code, 0, unNoScripts.stdout + unNoScripts.stderr);
    let markerAfterIgnore = true;
    try { await fs.stat(path.join(tmpDir, 'preuninstall.marker')); } catch (_) { markerAfterIgnore = false; }
    assert.strictEqual(markerAfterIgnore, false, 'expected --ignore-scripts to skip preuninstall');

    console.log('npm_cli ok');
  } finally {
    await new Promise((resolve) => srv.close(resolve));
    await fs.rm(tmpDir, { recursive: true, force: true }).catch(() => {});
  }
}

main().catch((e) => {
  console.error(e && e.stack ? e.stack : e);
  process.exitCode = 1;
});
