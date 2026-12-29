import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

const L = (...args) => process.env.MOHABBAT_VERBOSE === '1' && console.error(...args);

function loadPtyAddon(addonBytes) {
  if (!addonBytes || addonBytes.length === 0) return null;
  const digest = crypto.createHash('sha256').update(addonBytes).digest('hex');
  const addonPath = path.join(os.tmpdir(), `mohabbat-nodepty-${digest}.node`);
  try {
    const fd = fs.openSync(addonPath, 'wx', 0o700);
    try {
      fs.writeFileSync(fd, addonBytes);
    } catch (error) {
      fs.closeSync(fd);
      fs.rmSync(addonPath, { force: true });
      throw error;
    }
    fs.closeSync(fd);
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    const stat = fs.lstatSync(addonPath);
    if (!stat.isFile() || stat.isSymbolicLink()) {
      throw new Error(`PTY addon cache path is not a regular file: ${addonPath}`);
    }
    const cachedBytes = fs.readFileSync(addonPath);
    if (!crypto.timingSafeEqual(
      crypto.createHash('sha256').update(cachedBytes).digest(),
      Buffer.from(digest, 'hex'),
    )) {
      throw new Error(`PTY addon cache integrity check failed: ${addonPath}`);
    }
  }
  return createRequire(process.execPath)(addonPath);
}

function parsePoolToc(pool) {
  if (pool.length < 16) {
    throw new Error('MHBTPOOL header truncated');
  }
  const magic = new TextDecoder().decode(pool.subarray(0, 8));
  if (magic !== 'MHBTPOOL') {
    throw new Error(`Invalid MHBTPOOL magic: ${magic}`);
  }
  const view = new DataView(pool.buffer, pool.byteOffset, pool.byteLength);
  const version = view.getUint32(8, true);
  if (version !== 1) {
    throw new Error(`Unsupported MHBTPOOL version: ${version}`);
  }
  const count = view.getUint32(12, true);
  const tocEnd = 16 + count * 40;
  if (pool.length < tocEnd) {
    throw new Error('MHBTPOOL TOC truncated');
  }
  const entries = new Map();
  const dec = new TextDecoder();
  for (let i = 0; i < count; i++) {
    const base = 16 + i * 40;
    const rawName = pool.subarray(base, base + 32);
    const nul = rawName.indexOf(0);
    const name = dec.decode(nul === -1 ? rawName : rawName.subarray(0, nul));
    const offset = view.getUint32(base + 32, true);
    const length = view.getUint32(base + 36, true);
    if (offset + length > pool.length) {
      throw new Error(`MHBTPOOL entry out of bounds: ${name}`);
    }
    entries.set(name, pool.subarray(offset, offset + length));
  }
  return entries;
}

async function run() {
  const isMain = process.argv[1] && (
    process.argv[1] === '-' ||
    process.argv[1] === '[eval]' ||
    import.meta.url === process.argv[1] ||
    (import.meta.url.startsWith('file:') && fileURLToPath(import.meta.url) === fs.realpathSync(process.argv[1]))
  );
  if (!isMain) return;

  const vegPath = process.argv[2];
  const poolOff = Number(process.argv[3]);
  const poolLen = Number(process.argv[4]);
  const zstdOff = Number(process.argv[5]);
  const zstdLen = Number(process.argv[6]);
  const appArgs = process.argv.slice(7);

  if (!vegPath || !Number.isFinite(poolOff) || !Number.isFinite(poolLen) || poolLen <= 0 ||
      !Number.isFinite(zstdOff) || !Number.isFinite(zstdLen) || zstdLen <= 0) {
    console.error('[mohabbat] invalid Node starter arguments');
    process.exit(1);
  }

  L('[starter] vegPath:', vegPath, 'pool:', poolOff, poolLen, 'zstd:', zstdOff, zstdLen);

  const fd = fs.openSync(vegPath, 'r');
  const zstdB64 = Buffer.alloc(zstdLen);
  const encodedPool = Buffer.alloc(poolLen);
  try {
    fs.readSync(fd, zstdB64, 0, zstdLen, zstdOff);
    fs.readSync(fd, encodedPool, 0, poolLen, poolOff);
  } finally {
    fs.closeSync(fd);
  }

  const zstdWasm = Buffer.from(zstdB64.toString('ascii'), 'base64');
  const { instance } = await WebAssembly.instantiate(zstdWasm, { env: { js_eval() {} } });
  const { memory, zstd_alloc, b122_decode_inplace, zstd_decompress } = instance.exports;
  const inPtr = zstd_alloc(encodedPool.length);
  if (!inPtr) {
    console.error('[mohabbat] zstd_alloc failed');
    process.exit(6);
  }
  new Uint8Array(memory.buffer, inPtr >>> 0, encodedPool.length).set(encodedPool);

  const decodedLen = b122_decode_inplace(inPtr, encodedPool.length);
  if (!decodedLen) {
    console.error('[mohabbat] base122h decode failed');
    process.exit(6);
  }

  const packed = zstd_decompress(inPtr, decodedLen);
  if (packed === 0n) {
    console.error('[mohabbat] zstd decompression failed');
    process.exit(7);
  }

  const outPtr = Number(packed & 0xFFFFFFFFn);
  const outLen = Number(packed >> 32n);
  const pool = new Uint8Array(memory.buffer, outPtr, outLen);
  const entries = parsePoolToc(pool);

  const washmhostJs = entries.get('washmhost-node.js');
  const brainWasm = entries.get('brain.wasm');
  if (!washmhostJs || !brainWasm) {
    console.error('[mohabbat] MHBTPOOL missing washmhost-node.js or brain.wasm');
    process.exit(8);
  }
  const kwemuWasm = entries.get('ddlj.wasm') || entries.get('kwemu.wasm') || null;
  const nodeWasm = entries.get('node.wasm') || kwemuWasm;
  const ptyKey = `nodepty-${process.platform}-${process.arch}.node`;
  const ptyBytes = entries.get(ptyKey);
  let ptyAddon = null;
  if (ptyBytes) {
    try {
      ptyAddon = loadPtyAddon(Buffer.from(ptyBytes));
    } catch (error) {
      L('[starter] pty addon load failed:', error);
    }
  }

  const hostCode = new TextDecoder().decode(washmhostJs);
  const base64Code = Buffer.from(hostCode).toString('base64');
  const mod = await import('data:text/javascript;base64,' + base64Code);
  if (!mod.runHost) {
    console.error('[mohabbat] missing runHost in washmhost-node.js');
    process.exit(9);
  }

  let appConfig = null;
  const defaultMountFlags = [];
  const appConfigBytes = entries.get('app-config.json');
  if (appConfigBytes) {
    try {
      const cfg = JSON.parse(new TextDecoder().decode(appConfigBytes));
      if (cfg && typeof cfg === 'object') {
        appConfig = cfg;
        if ((!Array.isArray(cfg.shallowMounts) || cfg.shallowMounts.length === 0) && Array.isArray(cfg.defaultMounts)) {
          for (const dm of cfg.defaultMounts) {
            if (typeof dm === 'string' && dm.trim()) {
              defaultMountFlags.push('--mount=' + dm.trim());
            }
          }
        }
      }
    } catch (_) {}
  }

  const exitCode = await mod.runHost(brainWasm, [vegPath, ...defaultMountFlags, ...appArgs], ptyAddon, {
    kwemuWasm: kwemuWasm ? Buffer.from(kwemuWasm) : null,
    nodeWasm: nodeWasm ? Buffer.from(nodeWasm) : null,
    brotWasm: zstdWasm,
    appConfig,
  });
  if (typeof exitCode === 'number' && exitCode !== 0) {
    process.exitCode = exitCode;
  }
}

run().catch(err => {
  console.error(err);
  process.exit(1);
});
