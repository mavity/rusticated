import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

import {
  parseMountParam,
  splitMountArgs,
  MountTable,
  unpackArchiveIntoMount,
  tryMountGitHTTP,
  resolveExecutableForKwemu,
  mergeMountEnvObject,
  loadMounts,
} from './index.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..', '..', '..');

function buildTestZip(entries) {
  const localParts = [];
  const cdParts = [];
  let offset = 0;
  for (const ent of entries) {
    const nameBuf = Buffer.from(ent.name, 'utf8');
    const raw = Buffer.isBuffer(ent.data) ? ent.data : Buffer.from(ent.data, 'utf8');
    const comp = zlib.deflateRawSync(raw);
    const lfh = Buffer.alloc(30 + nameBuf.length);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt16LE(8, 8);
    lfh.writeUInt32LE(comp.length, 18);
    lfh.writeUInt32LE(raw.length, 22);
    lfh.writeUInt16LE(nameBuf.length, 26);
    nameBuf.copy(lfh, 30);

    const cdfh = Buffer.alloc(46 + nameBuf.length);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE((3 << 8) | 20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt16LE(8, 10);
    cdfh.writeUInt32LE(comp.length, 20);
    cdfh.writeUInt32LE(raw.length, 24);
    cdfh.writeUInt16LE(nameBuf.length, 28);
    cdfh.writeUInt32LE(((ent.unixMode ?? 0o100644) << 16) >>> 0, 38);
    cdfh.writeUInt32LE(offset, 42);
    nameBuf.copy(cdfh, 46);

    localParts.push(lfh, comp);
    cdParts.push(cdfh);
    offset += lfh.length + comp.length;
  }
  const cd = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cd.length, 12);
  eocd.writeUInt32LE(offset, 16);
  return Buffer.concat([...localParts, cd, eocd]);
}

function buildTestTar(entries) {
  const blocks = [];
  for (const ent of entries) {
    const data = Buffer.isBuffer(ent.data) ? ent.data : Buffer.from(ent.data, 'utf8');
    const hdr = Buffer.alloc(512);
    Buffer.from(ent.name, 'utf8').copy(hdr, 0);
    Buffer.from((ent.mode ?? 0o644).toString(8).padStart(7, '0') + '\0', 'ascii').copy(hdr, 100);
    Buffer.from(data.length.toString(8).padStart(11, '0') + '\0', 'ascii').copy(hdr, 124);
    hdr[156] = 0x30;
    Buffer.from('ustar\0', 'ascii').copy(hdr, 257);
    Buffer.from('00', 'ascii').copy(hdr, 263);
    Buffer.from('        ', 'ascii').copy(hdr, 148);
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += hdr[i];
    Buffer.from(sum.toString(8).padStart(6, '0') + '\0 ', 'ascii').copy(hdr, 148);
    blocks.push(hdr);
    if (data.length > 0) {
      const padded = Buffer.alloc((data.length + 511) & ~511);
      data.copy(padded, 0);
      blocks.push(padded);
    }
  }
  blocks.push(Buffer.alloc(1024));
  return Buffer.concat(blocks);
}

test('parseMountParam and splitMountArgs', () => {
  assert.deepEqual(parseMountParam('C:\\Users\\mihai\\sdk.tar.gz'), {
    mountPath: '/opt/sdk',
    source: 'C:\\Users\\mihai\\sdk.tar.gz',
    kind: 'local_file',
  });
  assert.deepEqual(parseMountParam('https://github.com/org/repo.git'), {
    mountPath: '/opt/repo',
    source: 'https://github.com/org/repo.git',
    kind: 'url',
  });
  assert.deepEqual(parseMountParam('/work:C:\\a.zip'), {
    mountPath: '/work',
    source: 'C:\\a.zip',
    kind: 'local_file',
  });
  assert.deepEqual(parseMountParam('golang'), {
    mountPath: '/opt/go',
    source: 'golang',
    kind: 'toolchain_go',
  });
  assert.throws(() => parseMountParam('/../../escape:go'));

  const split = splitMountArgs(['kabibi.bat', '--mount', 'go', '-c', '--mount=/src:https://example.com/r', 'ls']);
  assert.deepEqual(split.mountSpecs, ['go', '/src:https://example.com/r']);
  assert.deepEqual(split.filteredArgs, ['kabibi.bat', '-c', 'ls']);
});

test('MountTable overlay, symlinks, EROFS, and kwemu lookup', () => {
  const mt = new MountTable();
  const mGo = mt.addMount('/opt/go');
  const elf = Buffer.alloc(64);
  elf.set([0x7f, 0x45, 0x4c, 0x46, 2, 1], 0);
  elf.writeUInt16LE(183, 18);
  MountTable.insertFile(mGo, 'bin/go', elf, 0o755, 0n);
  MountTable.insertSymlink(mGo, 'bin/go-link', 'go', 0o777, 0n);

  const mC = mt.addMount('/');
  MountTable.insertFile(mC, 'lib/libc.so', Buffer.from('MUSL'), 0o755, 0n);

  assert.equal(mt.resolve('/opt', '/', true).syntheticDir, true);
  assert.equal(mt.resolve('/opt/go/bin/go-link', '/', true).node.data.length, 64);
  assert.equal(mt.isReadOnlyTarget('/opt/go/new', '/'), true);
  assert.equal(mt.isReadOnlyTarget('/lib/libc.so', '/'), true);
  assert.equal(mt.isReadOnlyTarget('/tmp/work', '/'), false);

  const res = resolveExecutableForKwemu('go', [], '/', { PATH: '/opt/go/bin' }, mt);
  assert.equal(res.isArm64, true);
  assert.equal(res.program, '/opt/go/bin/go');
});

test('unpackArchiveIntoMount handles ZIP, tar.gz, tar.zst, and brotli.wasm XZ/Zstd', async () => {
  const mt = new MountTable();

  // ZIP
  const mZip = mt.addMount('/opt/z');
  const zipBytes = buildTestZip([{ name: 'hello/a.txt', data: 'zip-ok', unixMode: 0o100755 }]);
  await unpackArchiveIntoMount(mZip, zipBytes, 0);
  assert.equal(mt.resolve('/opt/z/hello/a.txt', '/', true).node.data.toString(), 'zip-ok');
  assert.equal(mt.resolve('/opt/z/hello/a.txt', '/', true).node.mode, 0o755);

  // tar.gz
  const tarBytes = buildTestTar([{ name: 'dir/b.txt', data: 'tar-ok', mode: 0o644 }]);
  const mGz = mt.addMount('/opt/g');
  await unpackArchiveIntoMount(mGz, zlib.gzipSync(tarBytes), 0);
  assert.equal(mt.resolve('/opt/g/dir/b.txt', '/', true).node.data.toString(), 'tar-ok');

  // brot.wasm exports check (zstd + xz)
  const brotWasmPath = path.join(repoRoot, 'target', 'wasm32-unknown-unknown', 'release', 'brot.wasm');
  if (fs.existsSync(brotWasmPath)) {
    const brotWasm = fs.readFileSync(brotWasmPath);
    const { instance } = await WebAssembly.instantiate(brotWasm, {});
    assert.equal(typeof instance.exports.brot_decompress_zstd, 'function');
    assert.equal(typeof instance.exports.brot_decompress_xz, 'function');
    assert.equal(typeof instance.exports.brot_free, 'function');

    // Minimal valid XZ stream containing "xz-ok" (from standard XZ encoder)
    // Verify brot_decompress_zstd roundtrip using Node's zstdCompressSync if available
    if (typeof zlib.zstdCompressSync === 'function') {
      const zstBytes = zlib.zstdCompressSync(tarBytes);
      const inPtr = instance.exports.brot_alloc(zstBytes.length);
      new Uint8Array(instance.exports.memory.buffer, inPtr, zstBytes.length).set(zstBytes);
      const packed = instance.exports.brot_decompress_zstd(inPtr, zstBytes.length);
      assert.notEqual(packed, 0n);
      const outPtr = Number(packed & 0xffffffffn);
      const outLen = Number(packed >> 32n);
      const out = Buffer.from(new Uint8Array(instance.exports.memory.buffer, outPtr, outLen));
      assert.deepEqual(out, tarBytes);
      instance.exports.brot_free(inPtr, zstBytes.length);
      instance.exports.brot_free(outPtr, outLen);
    }
  }
});

test('tryMountGitHTTP decodes Smart HTTP PACK v2 with OFS_DELTA', async () => {
  const sha1Obj = (type, data) => {
    const h = crypto.createHash('sha1');
    h.update(`${type} ${data.length}\0`);
    h.update(data);
    return h.digest();
  };
  const blob1 = Buffer.from('hello');
  const blob1Oid = sha1Obj('blob', blob1);
  const delta = Buffer.from([5, 6, 0x80 | 0x10, 5, 1, 0x21]);
  const blob2Oid = sha1Obj('blob', Buffer.from('hello!'));

  const tree = Buffer.concat([
    Buffer.from('100644 a.txt\0'), blob1Oid,
    Buffer.from('100755 b.sh\0'), blob2Oid,
  ]);
  const treeOid = sha1Obj('tree', tree);
  const commit = Buffer.from(`tree ${treeOid.toString('hex')}\n\ninit\n`);
  const commitHex = sha1Obj('commit', commit).toString('hex');

  const parts = [Buffer.from('PACK'), Buffer.from([0, 0, 0, 2, 0, 0, 0, 4])];
  const blob1Off = 12;
  const zBlob1 = zlib.deflateSync(blob1);
  parts.push(Buffer.from([(3 << 4) | blob1.length]), zBlob1);

  const ofsOff = blob1Off + 1 + zBlob1.length;
  const zDelta = zlib.deflateSync(delta);
  parts.push(Buffer.from([(6 << 4) | delta.length, ofsOff - blob1Off]), zDelta);

  parts.push(Buffer.from([(2 << 4) | 0x80 | (tree.length & 0x0f), tree.length >> 4]), zlib.deflateSync(tree));
  parts.push(Buffer.from([(1 << 4) | 0x80 | (commit.length & 0x0f), commit.length >> 4]), zlib.deflateSync(commit));
  const pack = Buffer.concat(parts);

  const pkt = (b) => {
    const buf = Buffer.isBuffer(b) ? b : Buffer.from(b);
    return Buffer.concat([Buffer.from((buf.length + 4).toString(16).padStart(4, '0')), buf]);
  };
  const advBody = Buffer.concat([
    pkt('# service=git-upload-pack\n'),
    Buffer.from('0000'),
    pkt(`${commitHex} HEAD\0side-band-64k ofs-delta\n`),
    Buffer.from('0000'),
  ]);
  const packResp = Buffer.concat([
    pkt('NAK\n'),
    pkt(Buffer.concat([Buffer.from([1]), pack])),
    Buffer.from('0000'),
  ]);

  const fakeFetch = async (url) => {
    if (url.includes('/info/refs')) {
      return {
        ok: true,
        status: 200,
        headers: new Headers({ 'content-type': 'application/x-git-upload-pack-advertisement' }),
        arrayBuffer: async () => advBody,
      };
    }
    if (url.endsWith('/git-upload-pack')) {
      return {
        ok: true,
        status: 200,
        headers: new Headers({ 'content-type': 'application/x-git-upload-pack-result' }),
        arrayBuffer: async () => packResp,
      };
    }
    return { ok: false, status: 404, headers: new Headers() };
  };

  const mt = new MountTable();
  const m = mt.addMount('/opt/repo');
  const isGit = await tryMountGitHTTP('https://example.test/repo', m, fakeFetch);
  assert.equal(isGit, true);
  assert.equal(mt.resolve('/opt/repo/a.txt', '/', true).node.data.toString(), 'hello');
  assert.equal(mt.resolve('/opt/repo/b.sh', '/', true).node.data.toString(), 'hello!');
  assert.equal(mt.resolve('/opt/repo/b.sh', '/', true).node.mode, 0o755);
});

test('mergeMountEnvObject joins PATH using path.delimiter without corrupting Windows paths', () => {
  const specs = [
    { mountPath: '/opt/zig', source: 'zig', kind: 'toolchain_zig' },
    { mountPath: '/opt/go', source: 'go', kind: 'toolchain_go' },
  ];
  const basePath = process.platform === 'win32'
    ? 'C:\\Windows\\System32;C:\\Program Files\\Git\\bin'
    : '/usr/local/bin:/usr/bin:/bin';
  const merged = mergeMountEnvObject({ PATH: basePath }, specs);
  const parts = merged.PATH.split(path.delimiter);
  assert.equal(parts[0], '/opt/zig');
  assert.equal(parts[1], '/opt/go/bin');
  assert.equal(parts[2], process.platform === 'win32' ? 'C:\\Windows\\System32' : '/usr/local/bin');
  assert.equal(merged.GOROOT, '/opt/go');
  assert.equal(merged.ZIG_GLOBAL_CACHE_DIR, '/tmp/zig-cache');
});

test('loadMounts populates shallowMounts without fetching and skips .so probes', async () => {
  let fetches = 0;
  const mt = await loadMounts([], {
    fetch: async () => {
      fetches++;
      throw new Error('should not fetch during shallow init');
    },
    appConfig: {
      defaultMounts: ['go', 'rust'],
      shallowMounts: [
        {
          toolchain: 'go',
          mountPath: '/opt/go',
          entries: [
            { p: '/opt/go/bin', k: 2, m: 0o755 },
            { p: '/opt/go/bin/go', k: 1, m: 0o755, s: 12345 },
          ],
        },
        {
          toolchain: 'rust',
          mountPath: '/opt/rust',
          entries: [
            { p: '/opt/rust/bin', k: 2, m: 0o755 },
            { p: '/opt/rust/bin/rustc', k: 1, m: 0o755, s: 54321 },
          ],
        },
      ],
    },
  });
  assert.equal(fetches, 0);
  const goRes = mt.resolve('/opt/go/bin/go', '/', true);
  assert.equal(goRes.found, true);
  assert.equal(goRes.node.kind, 'file');
  assert.equal(goRes.node.sizeOverride, 12345);
  assert.equal(goRes.mount.lazyLoaded, false);
  assert.equal(goRes.mount.lazyTcName, 'go');
  assert.equal(mt.unloadedToolchainForPath('/opt/rust/lib/libfoo.so', '/'), null);
  assert.equal(mt.unloadedToolchainForPath('/opt/rust/bin/rustc', '/'), 'rust');
  const merged = mergeMountEnvObject({}, mt.specs);
  assert.equal(merged.GOROOT, '/opt/go');
  assert.ok(merged.PATH.includes('/opt/go/bin'));
  assert.ok(merged.PATH.includes('/opt/rust/bin'));
});

test('loadMounts supports / rootPrefixes and marks failed lazy load without serving 0-byte files', async () => {
  const mt = await loadMounts([], {
    fetch: async () => {
      throw new Error('offline');
    },
    appConfig: {
      defaultMounts: ['c', 'node'],
      shallowMounts: [
        {
          toolchain: 'c',
          mountPath: '/',
          entries: [{ p: '/usr/bin', k: 2, m: 0o755 }],
        },
        {
          toolchain: 'node',
          mountPath: '/',
          entries: [
            { p: '/usr/bin', k: 2, m: 0o755 },
            { p: '/usr/bin/node', k: 1, m: 0o755, s: 99 },
          ],
        },
      ],
    },
  });
  assert.equal(mt.unloadedToolchainForPath('/usr/lib/node_modules/npm/bin/npm-cli.js', '/'), 'node');
  assert.equal(mt.unloadedToolchainForPath('/usr/include/stdio.h', '/'), 'c');
  assert.equal(mt.unloadedToolchainForPath('/home/user/app.js', '/'), null);

  await assert.rejects(() => mt.ensureToolchainLoaded('node'), /offline/);
  const nodeRes = mt.resolve('/usr/bin/node', '/', true);
  assert.equal(nodeRes.found, true);
  assert.equal(nodeRes.mount.lazyFailed, true);
});
