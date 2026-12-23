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
    mountPath: '/home/user/myrepo',
    source: 'https://github.com/org/myrepo.git',
    kind: 'url'
  });
  assert.deepEqual(MohabbatMount.parseMountSpec('https://github.com/microsoft/typescript/tree/main'), {
    mountPath: '/home/user/typescript',
    source: 'https://github.com/microsoft/typescript/tree/main',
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

test('bootstrapMounts mounts GitHub repos lazily at /home/user/<repo> via Git Trees API + raw', async () => {
  const added = [];
  const fakeFS = {
    addMount(m) { added.push(m); }
  };

  const calls = [];
  const mockFetch = async (url) => {
    calls.push(url);
    if (url.includes('/info/refs?service=git-upload-pack')) {
      throw new Error(`Should not probe git-upload-pack for github.com: ${url}`);
    }
    if (url === 'https://api.github.com/repos/mavity/rusticated') {
      return {
        ok: true,
        status: 200,
        async json() { return { default_branch: 'main' }; }
      };
    }
    if (url === 'https://api.github.com/repos/mavity/rusticated/git/trees/main') {
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            sha: 'root-sha',
            tree: [
              { path: 'kabibi', type: 'tree', mode: '040000', sha: 'kabibi-sha' },
              { path: 'README.md', type: 'blob', mode: '100644', size: 13 },
              { path: 'latest', type: 'blob', mode: '120000', size: 9 }
            ]
          };
        }
      };
    }
    if (url === 'https://api.github.com/repos/mavity/rusticated/git/trees/kabibi-sha') {
      await new Promise((r) => setTimeout(r, 10));
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            sha: 'kabibi-sha',
            tree: [
              { path: 'run.sh', type: 'blob', mode: '100755', size: 18 }
            ]
          };
        }
      };
    }
    if (url === 'https://raw.githubusercontent.com/mavity/rusticated/main/README.md') {
      const data = Buffer.from('# Rusticated\n');
      return { ok: true, status: 200, async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); } };
    }
    if (url === 'https://raw.githubusercontent.com/mavity/rusticated/main/latest') {
      const data = Buffer.from('README.md');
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
  assert.equal(m.mountPoint, '/home/user/rusticated');
  assert.deepEqual(calls, [
    'https://api.github.com/repos/mavity/rusticated',
    'https://api.github.com/repos/mavity/rusticated/git/trees/main'
  ]);

  // Negative stat in already-loaded root dir must not issue any network request.
  assert.equal(await m.statEntry('/home/user/rusticated/.git'), null);
  assert.equal(calls.length, 2);

  // readdir on root returns shallow entries without fetching raw files or symlink targets.
  const rootEntries = await m.readdir('/home/user/rusticated');
  assert.equal(rootEntries.length, 3);
  assert.equal(calls.length, 2);

  // statEntry on README.md uses cached root metadata (0 extra requests, no content).
  const readmeStat = await m.statEntry('/home/user/rusticated/README.md');
  assert.ok(readmeStat);
  assert.equal(readmeStat.content, undefined);
  assert.equal(readmeStat.size, 13);
  assert.equal(calls.length, 2);

  // statEntry on symlink lazily fetches its target.
  const linkStat = await m.statEntry('/home/user/rusticated/latest');
  assert.ok(linkStat);
  assert.equal(linkStat.type, 'symlink');
  assert.equal(linkStat.target, 'README.md');
  assert.equal(calls.length, 3);

  // Concurrent nested lookups deduplicate the subdirectory tree fetch.
  const [dirList, scriptStat] = await Promise.all([
    m.readdir('/home/user/rusticated/kabibi'),
    m.statEntry('/home/user/rusticated/kabibi/run.sh')
  ]);
  assert.equal(dirList.length, 1);
  assert.equal(scriptStat.mode, 0o755);
  assert.equal(
    calls.filter((u) => u.endsWith('/git/trees/kabibi-sha')).length,
    1
  );

  // getEntry fetches raw bytes on demand without caching content in m.entries.
  const readme = await m.getEntry('/home/user/rusticated/README.md');
  assert.ok(readme);
  assert.equal(Buffer.from(readme.content).toString('utf8'), '# Rusticated\n');
  assert.equal(m.entries.get('/home/user/rusticated/README.md').content, undefined);

  const script = await m.getEntry('/home/user/rusticated/kabibi/run.sh');
  assert.ok(script);
  assert.equal(script.mode, 0o755);
  assert.equal(Buffer.from(script.content).toString('utf8'), '#!/bin/sh\necho ok\n');
  assert.equal(m.entries.get('/home/user/rusticated/kabibi/run.sh').content, undefined);
});

test('MohabbatBrowser emits Kitty CSI u for Ctrl+Enter, Ctrl+Shift+Enter, Ctrl+[, and Ctrl+]', async () => {
  class FakeNode {
    constructor(tagName) {
      this.tagName = String(tagName || 'div').toUpperCase();
      this.children = [];
      this.parentElement = null;
      this.style = {};
      this.dataset = {};
      this.attributes = {};
      this.listeners = new Map();
    }
    appendChild(child) {
      child.parentElement = this;
      this.children.push(child);
      return child;
    }
    remove() {
      if (!this.parentElement) return;
      const idx = this.parentElement.children.indexOf(this);
      if (idx >= 0) this.parentElement.children.splice(idx, 1);
      this.parentElement = null;
    }
    setAttribute(name, value) { this.attributes[name] = String(value); }
    getAttribute(name) { return this.attributes[name] ?? null; }
    addEventListener(name, fn) { this.listeners.set(name, fn); }
    removeEventListener(name) { this.listeners.delete(name); }
    contains(target) { return target === this || this.children.some((c) => c.contains(target)); }
    getBoundingClientRect() { return { width: 800, height: 600, left: 0, top: 0 }; }
  }

  const fakeDoc = {
    body: new FakeNode('body'),
    title: '',
    createElement: (tag) => new FakeNode(tag),
    getElementById: () => null,
    addEventListener: () => {},
    removeEventListener: () => {}
  };
  const fakeWin = {
    document: fakeDoc,
    navigator: {},
    location: { href: 'http://localhost/' },
    addEventListener: () => {},
    removeEventListener: () => {}
  };

  let customKeyHandler = null;
  const csiHandlers = [];
  const inputs = [];
  class FakeTerminal {
    constructor() {
      this.element = new FakeNode('div');
      this.parser = {
        registerCsiHandler: (spec, cb) => {
          csiHandlers.push({ spec, cb });
          return { dispose() {} };
        }
      };
    }
    loadAddon() {}
    open(container) { container.appendChild(this.element); }
    attachCustomKeyEventHandler(fn) { customKeyHandler = fn; }
    input(data) { inputs.push(data); }
    onData() { return { dispose() {} }; }
    onResize() { return { dispose() {} }; }
    write() {}
    focus() {}
    dispose() {}
  }
  class FakeFitAddon {
    fit() {}
  }

  const prevWindow = global.window;
  const prevDocument = global.document;
  global.window = fakeWin;
  global.document = fakeDoc;
  try {
    const mounted = await MohabbatBrowser.mount({
      parent: new FakeNode('div'),
      Terminal: FakeTerminal,
      FitAddon: FakeFitAddon
    });

    const mkEvent = (key, opts = {}) => ({
      type: 'keydown',
      key,
      code: opts.code || '',
      ctrlKey: Boolean(opts.ctrlKey),
      shiftKey: Boolean(opts.shiftKey),
      altKey: false,
      metaKey: false,
      isComposing: false,
      prevented: false,
      preventDefault() { this.prevented = true; },
      stopPropagation() {}
    });

    // Before Kitty mode is pushed, keys pass through to xterm.js.
    const beforeEnter = mkEvent('Enter', { ctrlKey: true });
    assert.equal(customKeyHandler(beforeEnter), true);
    assert.equal(inputs.length, 0);

    // Push Kitty keyboard mode (CSI > 15 u).
    const pushHandler = csiHandlers.find((h) => h.spec.prefix === '>' && h.spec.final === 'u');
    assert.ok(pushHandler);
    pushHandler.cb([15]);

    const cases = [
      [mkEvent('Enter', { ctrlKey: true }), '\x1b[13;5u'],
      [mkEvent('Enter', { ctrlKey: true, shiftKey: true }), '\x1b[13;6u'],
      [mkEvent('[', { ctrlKey: true, code: 'BracketLeft' }), '\x1b[91;5u'],
      [mkEvent(']', { ctrlKey: true, code: 'BracketRight' }), '\x1b[93;5u']
    ];
    for (const [ev, want] of cases) {
      assert.equal(customKeyHandler(ev), false);
      assert.equal(ev.prevented, true);
      assert.equal(inputs.at(-1), want);
    }

    // Pop Kitty keyboard mode (CSI < 1 u).
    const popHandler = csiHandlers.find((h) => h.spec.prefix === '<' && h.spec.final === 'u');
    assert.ok(popHandler);
    popHandler.cb([1]);

    const afterPop = mkEvent('[', { ctrlKey: true, code: 'BracketLeft' });
    assert.equal(customKeyHandler(afterPop), true);
    assert.equal(inputs.length, cases.length);

    await mounted.dispose();
  } finally {
    global.window = prevWindow;
    global.document = prevDocument;
  }
});

test('MohabbatBrowser takePendingMountDirectoryId and mountedDirOp handle directory RPC lifecycle', async () => {
  class FakeNode {
    constructor(tagName) {
      this.tagName = String(tagName || 'div').toUpperCase();
      this.children = [];
      this.parentElement = null;
      this.style = {};
      this.dataset = {};
      this.attributes = {};
      this.listeners = new Map();
    }
    appendChild(child) { child.parentElement = this; this.children.push(child); return child; }
    remove() {
      if (!this.parentElement) return;
      const idx = this.parentElement.children.indexOf(this);
      if (idx >= 0) this.parentElement.children.splice(idx, 1);
      this.parentElement = null;
    }
    setAttribute(name, value) { this.attributes[name] = String(value); }
    addEventListener(name, fn) { this.listeners.set(name, fn); }
    removeEventListener(name) { this.listeners.delete(name); }
    contains(target) { return target === this || this.children.some((c) => c.contains(target)); }
    getBoundingClientRect() { return { width: 800, height: 600, left: 0, top: 0 }; }
  }

  function makeMemDirHandle(name, initialFiles = {}) {
    const files = new Map();
    const dirs = new Map();
    for (const [k, v] of Object.entries(initialFiles)) {
      files.set(k, new Uint8Array(Buffer.from(v, 'utf8')));
    }
    const makeFileHandle = (fname) => ({
      kind: 'file',
      name: fname,
      async getFile() {
        const data = files.get(fname) || new Uint8Array(0);
        return {
          size: data.byteLength,
          lastModified: 1700000000000,
          slice(s, e) {
            const sub = data.subarray(s, e);
            return { async arrayBuffer() { return sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength); } };
          },
          async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); }
        };
      },
      async createWritable() {
        let buf = new Uint8Array(files.get(fname) || 0);
        return {
          async write(arg) {
            if (arg && typeof arg === 'object' && arg.type === 'write') {
              const pos = Number(arg.position || 0);
              const chunk = new Uint8Array(arg.data);
              const next = new Uint8Array(Math.max(buf.length, pos + chunk.length));
              next.set(buf, 0);
              next.set(chunk, pos);
              buf = next;
            } else {
              buf = new Uint8Array(arg);
            }
          },
          async truncate(sz) { buf = buf.slice(0, sz); },
          async close() { files.set(fname, buf); }
        };
      }
    });
    return {
      kind: 'directory',
      name,
      async getDirectoryHandle(dname, opts) {
        if (files.has(dname)) throw Object.assign(new Error('type mismatch'), { name: 'TypeMismatchError' });
        if (!dirs.has(dname)) {
          if (opts && opts.create) dirs.set(dname, makeMemDirHandle(dname));
          else throw Object.assign(new Error('not found'), { name: 'NotFoundError' });
        }
        return dirs.get(dname);
      },
      async getFileHandle(fname, opts) {
        if (dirs.has(fname)) throw Object.assign(new Error('type mismatch'), { name: 'TypeMismatchError' });
        if (!files.has(fname)) {
          if (opts && opts.create) files.set(fname, new Uint8Array(0));
          else throw Object.assign(new Error('not found'), { name: 'NotFoundError' });
        }
        return makeFileHandle(fname);
      },
      async removeEntry(entryName) {
        if (!files.delete(entryName) && !dirs.delete(entryName)) {
          throw Object.assign(new Error('not found'), { name: 'NotFoundError' });
        }
      },
      async *entries() {
        for (const [k, d] of dirs.entries()) yield [k, d];
        for (const k of files.keys()) yield [k, makeFileHandle(k)];
      }
    };
  }

  const fakeDir = makeMemDirHandle('myproj', { 'hello.txt': 'world' });
  const fakeDoc = {
    body: new FakeNode('body'),
    title: '',
    createElement: (tag) => new FakeNode(tag),
    getElementById: () => null,
    addEventListener: () => {},
    removeEventListener: () => {}
  };
  const fakeWin = {
    document: fakeDoc,
    navigator: {},
    location: { href: 'http://localhost/' },
    addEventListener: () => {},
    removeEventListener: () => {},
    showDirectoryPicker: async () => fakeDir
  };
  class FakeTerminal {
    constructor() {
      this.element = new FakeNode('div');
      this.parser = { registerCsiHandler: () => ({ dispose() {} }) };
    }
    loadAddon() {}
    open(container) { container.appendChild(this.element); }
    attachCustomKeyEventHandler() {}
    onData() { return { dispose() {} }; }
    onResize() { return { dispose() {} }; }
    write() {}
    focus() {}
    dispose() {}
  }
  class FakeFitAddon { fit() {} }

  const prevWindow = global.window;
  const prevDocument = global.document;
  global.window = fakeWin;
  global.document = fakeDoc;
  try {
    const mounted = await MohabbatBrowser.mount({
      parent: new FakeNode('div'),
      Terminal: FakeTerminal,
      FitAddon: FakeFitAddon
    });

    assert.equal(await mounted.selectMountDirectory(), 'myproj');
    assert.equal(mounted.selectedMountDirectoryName(), 'myproj');
    const dirId = mounted.takePendingMountDirectoryId();
    assert.ok(dirId);
    assert.equal(mounted.selectedMountDirectoryName(), '');

    const rootStat = await mounted.mountedDirOp(dirId, 'stat', { path: '' });
    assert.equal(rootStat.kind, 2);

    const fileStat = await mounted.mountedDirOp(dirId, 'stat', { path: 'hello.txt' });
    assert.equal(fileStat.kind, 1);
    assert.equal(fileStat.size, 5);

    const rootOpen = await mounted.mountedDirOp(dirId, 'open', { path: '', flags: 0 });
    assert.equal(rootOpen.kind, 2);
    const list = await mounted.mountedDirOp(dirId, 'readdir', { fid: rootOpen.fid });
    assert.deepEqual(list.entries, [{ kind: 1, name: 'hello.txt' }]);
    await mounted.mountedDirOp(dirId, 'close', { fid: rootOpen.fid });

    const fh = await mounted.mountedDirOp(dirId, 'open', { path: 'hello.txt', flags: 2 });
    const rd = await mounted.mountedDirOp(dirId, 'read', { fid: fh.fid, offset: 0, maxLen: 16 });
    assert.equal(Buffer.from(rd.data, 'base64').toString('utf8'), 'world');
    await mounted.mountedDirOp(dirId, 'write', { fid: fh.fid, offset: 0, data: Buffer.from('abc').toString('base64') });
    await mounted.mountedDirOp(dirId, 'truncate', { fid: fh.fid, size: 3 });
    const rd2 = await mounted.mountedDirOp(dirId, 'read', { fid: fh.fid, offset: 0, maxLen: 16 });
    assert.equal(Buffer.from(rd2.data, 'base64').toString('utf8'), 'abc');
    await mounted.mountedDirOp(dirId, 'close', { fid: fh.fid });

    await mounted.mountedDirOp(dirId, 'mkdir', { path: 'sub' });
    assert.equal((await mounted.mountedDirOp(dirId, 'stat', { path: 'sub' })).kind, 2);
    await mounted.mountedDirOp(dirId, 'rename', { oldPath: 'hello.txt', newPath: 'renamed.txt' });
    assert.equal((await mounted.mountedDirOp(dirId, 'stat', { path: 'hello.txt' })).errno, 44);
    assert.equal((await mounted.mountedDirOp(dirId, 'stat', { path: 'renamed.txt' })).kind, 1);
    await mounted.mountedDirOp(dirId, 'remove', { path: 'renamed.txt' });
    assert.equal((await mounted.mountedDirOp(dirId, 'stat', { path: 'renamed.txt' })).errno, 44);

    // Cancel clears pending selection without issuing a dirId
    assert.equal(await mounted.selectMountDirectory(), 'myproj');
    mounted.cancelMountSelection();
    assert.equal(mounted.takePendingMountDirectoryId(), '');

    await mounted.dispose();
  } finally {
    global.window = prevWindow;
    global.document = prevDocument;
  }
});
