(function (global) {
  'use strict';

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

  function evalPoolScript(entries, dec, name, required) {
    const bytes = entries.get(name);
    if (!bytes) {
      if (required) throw new Error('MHBTPOOL missing ' + name);
      return false;
    }
    (0, eval)(dec.decode(bytes));
    return true;
  }

  global.__mhbtBoot = async function __mhbtBoot(exports) {
    if (!exports) throw new Error('Missing zstd.wasm exports');

    const poolPtr = exports.pool_ptr() >>> 0;
    const poolLen = exports.pool_len() >>> 0;
    const poolView = new Uint8Array(exports.memory.buffer, poolPtr, poolLen);

    const entries = parsePoolToc(poolView);
    const brainWasm = entries.get('brain.wasm');
    if (!brainWasm) {
      throw new Error('MHBTPOOL missing brain.wasm');
    }
    const kwemuWasm = entries.get('ddlj.wasm') || entries.get('kwemu.wasm') || null;
    const nodeWasm = entries.get('node.wasm') || kwemuWasm;
    const dec = new TextDecoder();

    const search = global.location && typeof global.location.search === 'string'
      ? global.location.search
      : '';
    const pathname = global.location && typeof global.location.pathname === 'string'
      ? global.location.pathname
      : '';
    const pageTitle = pathname
      ? (pathname.replace(/\/+$/, '').split('/').pop() || 'Mohabbat').replace(/\.html?$/i, '')
      : 'Mohabbat';

    const defaultIcon = 'data:image/svg+xml,' + encodeURIComponent(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">' +
      '<rect width="64" height="64" rx="14" fill="#0d1117"/>' +
      '<path d="M16 22l12 10-12 10" stroke="#5eead4" stroke-width="5" stroke-linecap="round" stroke-linejoin="round" fill="none"/>' +
      '<path d="M32 42h16" stroke="#5eead4" stroke-width="5" stroke-linecap="round"/>' +
      '</svg>'
    );

    document.open();
    document.write(
      '<!DOCTYPE html><html><head><meta charset="utf-8">' +
      '<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">' +
      '<link rel="icon" type="image/svg+xml" href="' + defaultIcon + '">' +
      '<title>' + pageTitle.replace(/[<>&"]/g, '') + '</title>' +
      '</head><body></body></html>'
    );
    document.close();

    evalPoolScript(entries, dec, 'washmhost-browser.js', true);
    evalPoolScript(entries, dec, 'xterm.js', true);
    evalPoolScript(entries, dec, 'addon-fit.js', true);
    evalPoolScript(entries, dec, 'addon-unicode-graphemes.js', false);
    evalPoolScript(entries, dec, 'addon-webgl.js', false);
    evalPoolScript(entries, dec, 'browser-crt.js', true);
    evalPoolScript(entries, dec, 'browser-terminal.js', true);
    evalPoolScript(entries, dec, 'browser-mount.js', true);

    const xtermCssBytes = entries.get('xterm.css');
    const xtermCss = xtermCssBytes ? dec.decode(xtermCssBytes) : '';

    const parsedUrl = global.MohabbatMount.parseUrlParams(search, { pathname });

    const zstdDecompress = (compBytes) => {
      const inPtr = exports.zstd_alloc(compBytes.length) >>> 0;
      if (!inPtr) throw new Error('zstd_alloc failed during mount');
      new Uint8Array(exports.memory.buffer, inPtr, compBytes.length).set(compBytes);
      const packed = exports.zstd_decompress(inPtr, compBytes.length);
      if (!packed) throw new Error('zstd_decompress failed during mount');
      const outPtr = Number(packed & 0xffffffffn) >>> 0;
      const outLen = Number(packed >> 32n) >>> 0;
      return new Uint8Array(exports.memory.buffer, outPtr, outLen).slice();
    };

    const brainCopy = new Uint8Array(brainWasm.length);
    brainCopy.set(brainWasm);
    let kwemuCopy = null;
    if (kwemuWasm) {
      kwemuCopy = new Uint8Array(kwemuWasm.length);
      kwemuCopy.set(kwemuWasm);
    }
    let nodeCopy = null;
    if (nodeWasm) {
      nodeCopy = new Uint8Array(nodeWasm.length);
      nodeCopy.set(nodeWasm);
    }

    const hostOptions = {
      kwemu: kwemuCopy ? kwemuCopy.buffer : undefined,
      node: nodeCopy ? nodeCopy.buffer : undefined,
      args: parsedUrl.args,
      mounts: []
    };

    const appConfigBytes = entries.get('app-config.json');
    let userlandMounts = false;
    let defaultMounts = [];
    let shallowMounts = [];
    if (appConfigBytes) {
      try {
        const cfg = JSON.parse(dec.decode(appConfigBytes));
        if (cfg && typeof cfg === 'object') {
          if (cfg.userlandMounts === true) {
            userlandMounts = true;
          }
          const addMounts = (list) => {
            if (!Array.isArray(list)) return;
            for (const s of list) {
              if (typeof s !== 'string') continue;
              const trimmed = s.trim();
              if (trimmed !== '' && !defaultMounts.includes(trimmed)) {
                defaultMounts.push(trimmed);
              }
            }
          };
          const addShallow = (list) => {
            if (!Array.isArray(list)) return;
            for (const sm of list) {
              if (!sm || typeof sm !== 'object') continue;
              if (typeof sm.toolchain === 'string' &&
                  shallowMounts.some((existing) => existing && existing.toolchain === sm.toolchain)) {
                continue;
              }
              shallowMounts.push(sm);
            }
          };
          if (!userlandMounts) {
            addMounts(cfg.defaultMounts);
            addMounts(cfg.webDefaultMounts);
            addShallow(cfg.shallowMounts);
            addShallow(cfg.webShallowMounts);
          }
        }
      } catch (err) {
        console.warn('Invalid app-config.json in MHBTPOOL:', err);
      }
    }
    entries.clear();

    if (userlandMounts) {
      // Guest owns --mount / userland mount servers via mount_open/mount_read/mount_reply.
      // Forward any ?mount=... specs in args instead of mounting them on the host.
      const forwardedArgs = Array.isArray(hostOptions.args) ? hostOptions.args.slice() : [];
      for (const spec of parsedUrl.mounts) {
        const raw = spec && (spec.raw || spec.source);
        if (typeof raw === 'string' && raw.length > 0) {
          forwardedArgs.push('--mount=' + raw);
        }
      }
      hostOptions.args = forwardedArgs;
    } else {
      const toolchains = [];
      const customMounts = [];
      if (shallowMounts.length === 0) {
        for (const dm of defaultMounts) {
          const spec = global.MohabbatMount.parseMountSpec(dm);
          if (spec.kind.startsWith('toolchain_')) {
            toolchains.push(spec.kind.replace('toolchain_', ''));
          } else {
            customMounts.push(spec);
          }
        }
      }
      let hasExplicitToolchains = false;
      for (const spec of parsedUrl.mounts) {
        if (spec.kind.startsWith('toolchain_')) {
          hasExplicitToolchains = true;
          const name = spec.kind.replace('toolchain_', '');
          if (!toolchains.includes(name)) toolchains.push(name);
        } else {
          customMounts.push(spec);
        }
      }
      if (shallowMounts.length > 0) {
        hostOptions.shallowMounts = shallowMounts;
      }
      if (toolchains.length > 0) {
        hostOptions.toolchains = toolchains;
        if (!hasExplicitToolchains) {
          hostOptions.backgroundToolchains = true;
        }
      }
      if (customMounts.length > 0) {
        const added = [];
        const collectingFS = {
          addMount(m) { added.push(m); }
        };
        await global.MohabbatMount.bootstrapMounts(collectingFS, customMounts, {
          zstdDecompress,
          ZipMount: global.washmhostExports.ZipMount
        });
        hostOptions.mounts = added;
      }
    }

    await global.MohabbatBrowser.ensureBrowserStyles(document, { xtermCss });

    let useSuperDemo = !parsedUrl.flat &&
      global.MohabbatBrowser.isSuperDemoEnabled(global, { window: global, flat: parsedUrl.flat }) &&
      Boolean(global.MohabbatCRT || global.KabibiBrowserSuperDemo) &&
      global.MohabbatBrowser.isWebGL2Supported(document);

    let deps;
    if (useSuperDemo) {
      deps = await global.MohabbatBrowser.loadBrowserDependencies({ superDemo: true });
      if (!deps.WebglAddon) useSuperDemo = false;
    } else {
      deps = await global.MohabbatBrowser.loadBrowserDependencies({ superDemo: false });
    }

    const mounted = await global.MohabbatBrowser.mount({
      document,
      window: global,
      wasm: brainCopy.buffer,
      hostOptions,
      Terminal: deps.Terminal,
      FitAddon: deps.FitAddon,
      UnicodeGraphemesAddon: deps.UnicodeGraphemesAddon,
      mode: useSuperDemo ? 'super-demo' : 'default',
      flat: parsedUrl.flat,
      superDemoDependencies: useSuperDemo
        ? {
            WebglAddon: deps.WebglAddon,
            flat: parsedUrl.flat,
            document
          }
        : undefined
    });

    global.__kabibiMountedBrowser = mounted;
    return mounted;
  };
})(globalThis);
