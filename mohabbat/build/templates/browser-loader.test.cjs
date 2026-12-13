'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const zlib = require('node:zlib');
const crypto = require('node:crypto');
const path = require('node:path');

const MohabbatMount = require('./browser-mount.js');
const MohabbatCRT = require('./browser-crt.js');
const MohabbatBrowser = require('./browser-terminal.js');

test('parseUrlParams strips loader params and translates CLI flags and positional args', () => {
  const res = MohabbatMount.parseUrlParams('?verbose&mount=go&flat&c=go+version', {
    pathname: '/dist/kabibi.html'
  });
  assert.deepEqual(res.args, ['kabibi.html', '--verbose', '-c', 'go version']);
  assert.equal(res.flat, true);
  assert.equal(res.mounts.length, 1);
  assert.deepEqual(res.mounts[0], {
    mountPath: '/opt/go',
    source: 'go',
    kind: 'toolchain_go'
  });

  const res2 = MohabbatMount.parseUrlParams('?v&_=pos1&arg=pos2&model=gpt-5&super_demo=0');
  assert.deepEqual(res2.args, ['vegetable.html', '-v', 'pos1', 'pos2', '--model=gpt-5']);
  assert.equal(res2.flat, true);
});

test('parseMountSpec matches native mount_args rules', () => {
  assert.deepEqual(MohabbatMount.parseMountSpec('go'), {
    mountPath: '/opt/go',
    source: 'go',
    kind: 'toolchain_go'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('rust'), {
    mountPath: '/opt/rust',
    source: 'rust',
    kind: 'toolchain_rust'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('zig'), {
    mountPath: '/opt/zig',
    source: 'zig',
    kind: 'toolchain_zig'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('c'), {
    mountPath: '/',
    source: 'c',
    kind: 'toolchain_c'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('https://github.com/org/myrepo.git'), {
    mountPath: '/opt/myrepo',
    source: 'https://github.com/org/myrepo.git',
    kind: 'url'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('/work:https://example.com/sdk.tar.gz'), {
    mountPath: '/work',
    source: 'https://example.com/sdk.tar.gz',
    kind: 'url'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('python'), {
    mountPath: '/',
    source: 'python',
    kind: 'toolchain_python'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('node'), {
    mountPath: '/',
    source: 'node',
    kind: 'toolchain_node'
  });
});

function makeTar(files) {
  const blocks = [];
  for (const f of files) {
    const data = Buffer.from(f.content, 'utf8');
    const hdr = Buffer.alloc(512, 0);
    Buffer.from(f.name, 'utf8').copy(hdr, 0);
    Buffer.from('0000644\0', 'ascii').copy(hdr, 100);
    Buffer.from('0000000\0', 'ascii').copy(hdr, 108);
    Buffer.from('0000000\0', 'ascii').copy(hdr, 116);
    Buffer.from(data.length.toString(8).padStart(11, '0') + '\0', 'ascii').copy(hdr, 124);
    Buffer.from('00000000000\0', 'ascii').copy(hdr, 136);
    Buffer.from('        ', 'ascii').copy(hdr, 148);
    hdr[156] = '0'.charCodeAt(0);
    Buffer.from('ustar\0', 'ascii').copy(hdr, 257);
    Buffer.from('00', 'ascii').copy(hdr, 263);
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += hdr[i];
    Buffer.from(sum.toString(8).padStart(6, '0') + '\0 ', 'ascii').copy(hdr, 148);
    blocks.push(hdr);
    if (data.length > 0) {
      blocks.push(data);
      const pad = (512 - (data.length % 512)) % 512;
      if (pad > 0) blocks.push(Buffer.alloc(pad, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return Buffer.concat(blocks);
}

test('unpackArchiveToMount unpacks .tar.gz into MemoryTreeMount', async () => {
  const tar = makeTar([{ name: 'hello.txt', content: 'from-tar-gz\n' }]);
  const gz = zlib.gzipSync(tar);
  const mounts = [];
  const fakeFS = { addMount: (m) => mounts.push(m) };
  await MohabbatMount.unpackArchiveToMount(fakeFS, '/work', new Uint8Array(gz), { name: 'test.tar.gz' });
  assert.equal(mounts.length, 1);
  const ent = await mounts[0].getEntry('/work/hello.txt');
  assert.ok(ent);
  assert.equal(Buffer.from(ent.content).toString('utf8'), 'from-tar-gz\n');
});

function gitObj(typeName, dataBuf) {
  const hdr = Buffer.from(`${typeName} ${dataBuf.length}\0`, 'utf8');
  const full = Buffer.concat([hdr, dataBuf]);
  const oidHex = crypto.createHash('sha1').update(full).digest('hex');
  return { oidHex, oidBytes: Buffer.from(oidHex, 'hex'), data: dataBuf };
}

function encodePackObj(typeNum, dataBuf) {
  const hdr = [];
  let len = dataBuf.length;
  let first = ((typeNum & 7) << 4) | (len & 0x0f);
  len >>= 4;
  if (len > 0) first |= 0x80;
  hdr.push(first);
  while (len > 0) {
    let b = len & 0x7f;
    len >>= 7;
    if (len > 0) b |= 0x80;
    hdr.push(b);
  }
  return Buffer.concat([Buffer.from(hdr), zlib.deflateSync(dataBuf)]);
}

test('unpackGitPackIntoMount unpacks commit, tree, and blob', async () => {
  const blob = gitObj('blob', Buffer.from('hello git\n', 'utf8'));
  const treePayload = Buffer.concat([
    Buffer.from('100644 readme.txt\0', 'utf8'),
    blob.oidBytes
  ]);
  const tree = gitObj('tree', treePayload);
  const commit = gitObj('commit', Buffer.from(`tree ${tree.oidHex}\nauthor a <a> 0 +0000\ncommitter a <a> 0 +0000\n\ninit\n`, 'utf8'));

  const header = Buffer.alloc(12);
  header.write('PACK', 0, 'ascii');
  header.writeUInt32BE(2, 4);
  header.writeUInt32BE(3, 8);
  const body = Buffer.concat([
    header,
    encodePackObj(3, blob.data),
    encodePackObj(2, tree.data),
    encodePackObj(1, commit.data)
  ]);

  const mount = new MohabbatMount.MemoryTreeMount('/repo', 'git:test');
  await MohabbatMount.unpackGitPackIntoMount(new Uint8Array(body), commit.oidHex, mount);
  const ent = await mount.getEntry('/repo/readme.txt');
  assert.ok(ent);
  assert.equal(Buffer.from(ent.content).toString('utf8'), 'hello git\n');
});

test('isSuperDemoEnabled defaults to true and respects ?flat and ?super_demo=0', () => {
  assert.equal(MohabbatBrowser.isSuperDemoEnabled({}, {}), true);
  assert.equal(MohabbatBrowser.isSuperDemoEnabled({}, { window: { location: { search: '?flat' } } }), false);
  assert.equal(MohabbatBrowser.isSuperDemoEnabled({}, { window: { location: { search: '?flat=1' } } }), false);
  assert.equal(MohabbatBrowser.isSuperDemoEnabled({}, { window: { location: { search: '?flat=0' } } }), true);
  assert.equal(MohabbatBrowser.isSuperDemoEnabled({}, { window: { location: { search: '?super_demo=0' } } }), false);
});

test('CRT turn-off animation is skipped when host.hasConsumedStdin() is false', async () => {
  let powerOffCalls = 0;
  let attachedCallbacks = null;
  let consumedStdin = false;

  const fakeHost = {
    hasTerminal: () => false,
    hasConsumedStdin: () => consumedStdin,
    pushStdin: () => {},
    triggerSignal: () => {},
    attachTerminal: (cbs) => { attachedCallbacks = cbs; }
  };

  function FakeTerminal() {
    this.cols = 80;
    this.rows = 24;
    this.element = fakeEl();
    this.unicode = { activeVersion: '6' };
    this.options = {};
    this.open = () => {};
    this.write = () => {};
    this.focus = () => {};
    this.resize = () => {};
    this.dispose = () => {};
    this.loadAddon = () => {};
    this.onData = () => ({ dispose: () => {} });
    this.onResize = () => ({ dispose: () => {} });
    this.attachCustomKeyEventHandler = () => {};
  }
  function FakeFitAddon() {
    this.fit = () => {};
  }

  const fakeEl = () => ({
    style: {},
    dataset: {},
    className: '',
    children: [],
    setAttribute() {},
    appendChild(c) { this.children.push(c); return c; },
    addEventListener() {},
    removeEventListener() {},
    remove() {},
    querySelector() { return null; },
    getBoundingClientRect() { return { width: 800, height: 600 }; }
  });
  const fakeDoc = {
    title: 'test',
    head: fakeEl(),
    body: fakeEl(),
    createElement: () => fakeEl(),
    getElementById: () => null,
    querySelector: () => null,
    addEventListener() {},
    removeEventListener() {}
  };
  const fakeWin = {
    location: { search: '' },
    innerWidth: 800,
    innerHeight: 600,
    addEventListener() {},
    removeEventListener() {}
  };

  // Temporarily stub MohabbatCRT.start to count powerOff calls
  const origStart = MohabbatCRT.start;
  let stubbedPowerOff = false;
  const origGlobalCRT = globalThis.MohabbatCRT;
  globalThis.MohabbatCRT = {
    ...origGlobalCRT,
    start: () => ({
      fitTerminal: () => true,
      resize: () => {},
      isFallback: () => false,
      handleKeyEvent: () => true,
      powerOn: () => {},
      powerOff: () => { powerOffCalls++; stubbedPowerOff = true; return Promise.resolve(); },
      dispose: () => {}
    })
  };
  globalThis.KabibiBrowserSuperDemo = globalThis.MohabbatCRT;

  try {
    const mounted = await MohabbatBrowser.mount({
      document: fakeDoc,
      window: fakeWin,
      host: fakeHost,
      Terminal: FakeTerminal,
      FitAddon: FakeFitAddon,
      mode: 'super-demo',
      superDemoDependencies: { WebglAddon: function () {} }
    });
    assert.ok(attachedCallbacks);

    // 1. Exit without consuming stdin -> powerOff must NOT be called
    consumedStdin = false;
    attachedCallbacks.onExit(0);
    assert.equal(powerOffCalls, 0);
    assert.equal(stubbedPowerOff, false);

    // 2. Exit after consuming stdin -> powerOff MUST be called
    consumedStdin = true;
    attachedCallbacks.onExit(0);
    assert.equal(powerOffCalls, 1);

    await mounted.dispose();
  } finally {
    globalThis.MohabbatCRT = origGlobalCRT;
    globalThis.KabibiBrowserSuperDemo = origGlobalCRT;
    void origStart;
  }
});

test('downloadLoadedArtifact uses .exe on Windows and .sh on Linux/macOS', () => {
  const origNav = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  const origLoc = Object.getOwnPropertyDescriptor(globalThis, 'location');
  const origDoc = Object.getOwnPropertyDescriptor(globalThis, 'document');
  const origExports = globalThis.washmhostExports;

  const anchor = { href: '', download: '', style: {}, clickCalled: false, click() { this.clickCalled = true; }, remove() {} };
  Object.defineProperty(globalThis, 'document', {
    configurable: true,
    value: { body: { appendChild() {} }, createElement: () => anchor }
  });
  Object.defineProperty(globalThis, 'location', {
    configurable: true,
    value: { href: 'https://example.com/dist/demo-go.html?flat' }
  });
  globalThis.washmhostExports = { getActiveHost: () => null };

  try {
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { platform: 'Win32', userAgent: 'Windows' } });
    MohabbatBrowser.downloadLoadedArtifact();
    assert.equal(anchor.download, 'demo-go.exe');
    assert.equal(anchor.clickCalled, true);

    anchor.clickCalled = false;
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { platform: 'Linux x86_64', userAgent: 'Mozilla/5.0 (X11; Linux x86_64)' } });
    MohabbatBrowser.downloadLoadedArtifact();
    assert.equal(anchor.download, 'demo-go.sh');
    assert.equal(anchor.clickCalled, true);

    anchor.clickCalled = false;
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { platform: 'MacIntel', userAgent: 'Mozilla/5.0 (Macintosh)' } });
    MohabbatBrowser.downloadLoadedArtifact();
    assert.equal(anchor.download, 'demo-go.sh');
    assert.equal(anchor.clickCalled, true);
  } finally {
    if (origNav) Object.defineProperty(globalThis, 'navigator', origNav); else delete globalThis.navigator;
    if (origLoc) Object.defineProperty(globalThis, 'location', origLoc); else delete globalThis.location;
    if (origDoc) Object.defineProperty(globalThis, 'document', origDoc); else delete globalThis.document;
    globalThis.washmhostExports = origExports;
  }
});

test('bootstrapMounts falls back to GitHub API + raw when git smart-HTTP is blocked by CORS', async () => {
  const added = [];
  const fakeFS = {
    addMount(m) { added.push(m); }
  };

  const mockFetch = async (url) => {
    if (url.includes('/info/refs?service=git-upload-pack')) {
      throw new TypeError('Failed to fetch');
    }
    if (url === 'https://api.github.com/repos/mavity/rusticated') {
      return {
        ok: true,
        status: 200,
        async json() { return { default_branch: 'main' }; }
      };
    }
    if (url === 'https://api.github.com/repos/mavity/rusticated/git/trees/main?recursive=1') {
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            tree: [
              { path: 'kabibi', type: 'tree', mode: '040000' },
              { path: 'README.md', type: 'blob', mode: '100644' },
              { path: 'kabibi/run.sh', type: 'blob', mode: '100755' }
            ]
          };
        }
      };
    }
    if (url === 'https://raw.githubusercontent.com/mavity/rusticated/main/README.md') {
      const data = Buffer.from('# Rusticated\n');
      return { ok: true, status: 200, async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); } };
    }
    if (url === 'https://raw.githubusercontent.com/mavity/rusticated/main/kabibi/run.sh') {
      const data = Buffer.from('#!/bin/sh\necho ok\n');
      return { ok: true, status: 200, async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); } };
    }
    throw new Error(`Unexpected fetch URL: ${url}`);
  };

  const specs = [MohabbatMount.parseMountSpec('https://github.com/mavity/rusticated')];
  const res = await MohabbatMount.bootstrapMounts(fakeFS, specs, { fetch: mockFetch });
  assert.equal(res.length, 1);
  assert.equal(added.length, 1);

  const m = added[0];
  assert.equal(m.mountPoint, '/opt/rusticated');
  const readme = await m.getEntry('/opt/rusticated/README.md');
  assert.ok(readme);
  assert.equal(Buffer.from(readme.content).toString('utf8'), '# Rusticated\n');
  const script = await m.getEntry('/opt/rusticated/kabibi/run.sh');
  assert.ok(script);
  assert.equal(script.mode, 0o755);
});
