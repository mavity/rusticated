const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');

const extensionModule = require('../extension.js');
const extensionPath = path.resolve(__dirname, '..');

class MockUri {
  constructor(fsPath) {
    this.fsPath = fsPath;
    this.path = fsPath.replace(/\\/g, '/');
    this.scheme = 'file';
  }

  static joinPath(base, ...segments) {
    return new MockUri(path.join(base.fsPath, ...segments));
  }

  static file(fsPath) {
    return new MockUri(fsPath);
  }
}

class MockEventEmitter {
  constructor() {
    this.listeners = new Set();
    this.event = (listener) => {
      this.listeners.add(listener);
      return { dispose: () => this.listeners.delete(listener) };
    };
  }

  fire(value) {
    for (const listener of this.listeners) listener(value);
  }
}

function createMockVSCode(workspacePath, registeredTools = new Map()) {
  return {
    UIKind: { Desktop: 1, Web: 2 },
    env: { uiKind: 1 },
    Uri: MockUri,
    EventEmitter: MockEventEmitter,
    TerminalProfile: class { constructor(value) { Object.assign(this, value); } },
    LanguageModelTextPart: class { constructor(value) { this.value = value; } },
    LanguageModelToolResult: class { constructor(value) { this.content = value; } },
    lm: {
      registerTool: (name, tool) => {
        registeredTools.set(name, tool);
        return { dispose() {} };
      }
    },
    commands: {
      registerCommand: () => ({ dispose() {} })
    },
    window: {
      registerTerminalProfileProvider: () => ({ dispose() {} }),
      showTextDocument: async () => {}
    },
    workspace: {
      workspaceFolders: [{
        name: 'project',
        uri: new MockUri(workspacePath)
      }],
      fs: {
        readFile: (uri) => fs.readFile(uri.fsPath)
      },
      openTextDocument: async (uri) => ({ uri })
    }
  };
}

function buildMinimalAarch64Elf(message = 'KWEMU_A64_OK') {
  const msgBytes = Buffer.from(message, 'utf8');
  const code = Buffer.alloc(32);
  code.writeUInt32LE(0xd2800020, 0);                        // mov x0, #1
  code.writeUInt32LE(0x100000e1, 4);                        // adr x1, +28 (msg)
  code.writeUInt32LE((0xd2800002 | (msgBytes.length << 5)) >>> 0, 8); // mov x2, #len
  code.writeUInt32LE(0xd2800808, 12);                       // mov x8, #64 (SYS_write)
  code.writeUInt32LE(0xd4000001, 16);                       // svc #0
  code.writeUInt32LE(0xd2800000, 20);                       // mov x0, #0
  code.writeUInt32LE(0xd2800bc8, 24);                       // mov x8, #94 (SYS_exit_group)
  code.writeUInt32LE(0xd4000001, 28);                       // svc #0

  const ehdrSize = 64;
  const phdrSize = 56;
  const totalSize = ehdrSize + phdrSize + code.length + msgBytes.length;
  const elf = Buffer.alloc(totalSize);

  // ELF64 header
  elf[0] = 0x7f; elf[1] = 0x45; elf[2] = 0x4c; elf[3] = 0x46;
  elf[4] = 2;    // ELFCLASS64
  elf[5] = 1;    // ELFDATA2LSB
  elf[6] = 1;    // EV_CURRENT
  elf.writeUInt16LE(2, 16);             // ET_EXEC
  elf.writeUInt16LE(183, 18);           // EM_AARCH64
  elf.writeUInt32LE(1, 20);             // EV_CURRENT
  elf.writeBigUInt64LE(0x400078n, 24);  // e_entry
  elf.writeBigUInt64LE(64n, 32);        // e_phoff
  elf.writeUInt16LE(ehdrSize, 52);      // e_ehsize
  elf.writeUInt16LE(phdrSize, 54);      // e_phentsize
  elf.writeUInt16LE(1, 56);             // e_phnum

  // PT_LOAD program header
  elf.writeUInt32LE(1, 64);                   // PT_LOAD
  elf.writeUInt32LE(5, 68);                   // PF_R | PF_X
  elf.writeBigUInt64LE(0n, 72);               // p_offset
  elf.writeBigUInt64LE(0x400000n, 80);        // p_vaddr
  elf.writeBigUInt64LE(0x400000n, 88);        // p_paddr
  elf.writeBigUInt64LE(BigInt(totalSize), 96);// p_filesz
  elf.writeBigUInt64LE(BigInt(totalSize), 104);// p_memsz
  elf.writeBigUInt64LE(0x1000n, 112);         // p_align

  code.copy(elf, ehdrSize + phdrSize);
  msgBytes.copy(elf, ehdrSize + phdrSize + code.length);
  return elf;
}

test('Desktop extension runs the freshly built checkout vegetable in-process', async (t) => {
  const workspace = await fs.mkdtemp(path.join(os.tmpdir(), 'kabibi-desktop-integration-'));
  t.after(() => fs.rm(workspace, { recursive: true, force: true }));
  const vscode = createMockVSCode(workspace);
  const context = {
    extensionUri: new MockUri(extensionPath),
    subscriptions: []
  };
  const extension = {};
  extensionModule.registerVscodeExtension(extension, vscode);
  extension.activate(context);

  const originalCwd = process.cwd();
  let output = '';
  let resolveExit;
  const exitPromise = new Promise((resolve, reject) => {
    const timer = setTimeout(
      () => reject(new Error(`Timed out waiting for Kabibi. Output:\n${output}`)),
      20000
    );
    resolveExit = (code) => {
      clearTimeout(timer);
      resolve(code);
    };
  });
  const pty = extension.createKabibiPseudoterminal(vscode, context, {
    args: ['kabibi', '-c', 'pwd; cd ..; pwd']
  });
  pty.onDidWrite((chunk) => { output += chunk; });
  pty.onDidClose(resolveExit);
  await pty.open({ columns: 100, rows: 30 });

  assert.equal(await exitPromise, 0, output);
  assert.ok(output.includes(workspace), output);
  assert.ok(output.includes(path.dirname(workspace)), output);
  assert.equal(process.cwd(), originalCwd);
});

test('Desktop extension executes ARM64 ELF binaries via embedded kwemu in terminal and tool bridge', async (t) => {
  const workspace = await fs.mkdtemp(path.join(os.tmpdir(), 'kabibi-desktop-kwemu-'));
  t.after(() => fs.rm(workspace, { recursive: true, force: true }));
  const elfPath = path.join(workspace, 'hello-a64');
  await fs.writeFile(elfPath, buildMinimalAarch64Elf('KWEMU_A64_OK\n'), { mode: 0o755 });

  const tools = new Map();
  const vscode = createMockVSCode(workspace, tools);
  const context = {
    extensionUri: new MockUri(extensionPath),
    subscriptions: []
  };
  const extension = {};
  extensionModule.registerVscodeExtension(extension, vscode);
  extension.activate(context);
  t.after(() => extension.deactivate());

  // 1. Terminal path
  let termOutput = '';
  let resolveExit;
  const exitPromise = new Promise((resolve, reject) => {
    const timer = setTimeout(
      () => reject(new Error(`Timed out waiting for kwemu terminal. Output:\n${termOutput}`)),
      20000
    );
    resolveExit = (code) => {
      clearTimeout(timer);
      resolve(code);
    };
  });
  const pty = extension.createKabibiPseudoterminal(vscode, context, {
    args: ['kabibi', '-c', './hello-a64']
  });
  pty.onDidWrite((chunk) => { termOutput += chunk; });
  pty.onDidClose(resolveExit);
  await pty.open({ columns: 100, rows: 30 });

  assert.equal(await exitPromise, 0, termOutput);
  assert.ok(termOutput.includes('KWEMU_A64_OK'), termOutput);

  // 2. Copilot tool bridge path
  const execTool = tools.get('kabibi_exec');
  assert.ok(execTool, 'kabibi_exec tool should be registered');
  const toolResult = await execTool.invoke({ input: { command: './hello-a64' } });
  const payload = JSON.parse(toolResult.content[0].value);
  assert.equal(payload.exit_code, 0, JSON.stringify(payload));
  assert.ok(String(payload.output || '').includes('KWEMU_A64_OK'), JSON.stringify(payload));
});
