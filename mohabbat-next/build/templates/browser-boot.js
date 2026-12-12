(async function () {
  const exports = window.__mhbt;
  delete window.__mhbt;
  if (!exports) throw new Error('Missing __mhbt exports');

  const poolPtr = exports.pool_ptr() >>> 0;
  const poolLen = exports.pool_len() >>> 0;
  const poolCopy = new Uint8Array(poolLen);
  poolCopy.set(new Uint8Array(exports.memory.buffer, poolPtr, poolLen));

  function parsePoolToc(pool) {
    if (pool.length < 16) throw new Error('MHBTPOOL header truncated');
    const dec = new TextDecoder();
    if (dec.decode(pool.subarray(0, 8)) !== 'MHBTPOOL') {
      throw new Error('Invalid MHBTPOOL magic');
    }
    const view = new DataView(pool.buffer, pool.byteOffset, pool.byteLength);
    if (view.getUint32(8, true) !== 1) throw new Error('Unsupported MHBTPOOL version');
    const count = view.getUint32(12, true);
    if (pool.length < 16 + count * 40) throw new Error('MHBTPOOL TOC truncated');
    const entries = new Map();
    for (let i = 0; i < count; i++) {
      const base = 16 + i * 40;
      const rawName = pool.subarray(base, base + 32);
      const nul = rawName.indexOf(0);
      const name = dec.decode(nul === -1 ? rawName : rawName.subarray(0, nul));
      const offset = view.getUint32(base + 32, true);
      const length = view.getUint32(base + 36, true);
      if (offset + length > pool.length) throw new Error('MHBTPOOL entry out of bounds: ' + name);
      entries.set(name, pool.subarray(offset, offset + length));
    }
    return entries;
  }

  const entries = parsePoolToc(poolCopy);
  const browserHostJs = entries.get('washmhost-browser.js');
  const brainWasm = entries.get('brain.wasm');
  if (!browserHostJs || !brainWasm) {
    throw new Error('MHBTPOOL missing washmhost-browser.js or brain.wasm');
  }
  const kwemuWasm = entries.get('kwemu.wasm') || null;
  const xtermCss = entries.get('xterm.css') || null;
  const xtermJs = entries.get('xterm.js') || null;

  document.open();
  document.write(
    '<!DOCTYPE html><html><head><meta charset="utf-8"><title>Mohabbat</title>' +
    '<style>html,body{margin:0;padding:0;height:100%;background:#111;color:#eee;font-family:monospace}' +
    '#term{height:100%;width:100%;padding:8px;box-sizing:border-box;overflow:auto;white-space:pre-wrap}</style>' +
    '</head><body><div id="term"></div></body></html>'
  );
  document.close();

  const dec = new TextDecoder();
  (0, eval)(dec.decode(browserHostJs));

  const termEl = document.getElementById('term');
  let writeOut;
  let controller = null;

  if (xtermJs && xtermCss) {
    const styleEl = document.createElement('style');
    styleEl.textContent = dec.decode(xtermCss);
    document.head.appendChild(styleEl);
    (0, eval)(dec.decode(xtermJs));
    const TermCtor = globalThis.Terminal || (globalThis.window && globalThis.window.Terminal);
    if (TermCtor) {
      const term = new TermCtor({ convertEol: true });
      term.open(termEl);
      term.onData((data) => {
        if (controller) controller.pushStdin(data);
      });
      writeOut = (chunk) => {
        term.write(typeof chunk === 'string' ? chunk : dec.decode(chunk, { stream: true }));
      };
    }
  }

  if (!writeOut) {
    writeOut = (chunk) => {
      const text = typeof chunk === 'string' ? chunk : dec.decode(chunk, { stream: true });
      termEl.textContent += text;
      termEl.scrollTop = termEl.scrollHeight;
    };
    window.addEventListener('keydown', (ev) => {
      if (!controller) return;
      if (ev.key === 'Enter') controller.pushStdin('\n');
      else if (ev.key === 'Backspace') controller.pushStdin('\x7f');
      else if (ev.key.length === 1 && !ev.ctrlKey && !ev.metaKey) controller.pushStdin(ev.key);
    });
  }

  const brainCopy = new Uint8Array(brainWasm.length);
  brainCopy.set(brainWasm);
  let kwemuCopy = null;
  if (kwemuWasm) {
    kwemuCopy = new Uint8Array(kwemuWasm.length);
    kwemuCopy.set(kwemuWasm);
  }

  controller = await globalThis.washmhostExports.washmhost({
    wasm: brainCopy.buffer,
    kwemu: kwemuCopy ? kwemuCopy.buffer : undefined,
    stdout: writeOut,
    stderr: writeOut,
  });
})();
