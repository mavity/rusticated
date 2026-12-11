import crypto from 'node:crypto';
import fs, { readlinkSync, realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import process from 'node:process';

const L = (...args) => process.env.MOHABBAT_VERBOSE === '1' && console.error(...args);
const NODE_PTY_ARTIFACTS = {{NODE_PTY_ARTIFACTS}};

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

async function run() {
  L("[starter] run starting");
  const isMain = process.argv[1] && (process.argv[1] === '-' || import.meta.url === process.argv[1] || (import.meta.url.startsWith('file:') && fileURLToPath(import.meta.url) === fs.realpathSync(process.argv[1])));
  if (!isMain) {
    L("[starter] not main");
    return;
  }

  const vegPath = process.argv[2];
  if (!vegPath) {
    console.error("[mohabbat] no vegetable path provided");
    process.exit(1);
  }
  L("[starter] vegPath:", vegPath);

  const fd = fs.openSync(vegPath, 'r');
  const stats = fs.fstatSync(fd);
  const fileSize = stats.size;
  L("[starter] fileSize:", fileSize);
  
  const poolLen = "{{NODE_POOL_LEN}}";
  L("[starter] poolLen:", poolLen);
  if (poolLen === 0) {
    fs.closeSync(fd);
    console.error("[mohabbat] invalid pool length");
    process.exit(4);
  }

  const poolStart = fileSize - poolLen;
  L("[starter] poolStart:", poolStart);
  const compressedData = Buffer.alloc(poolLen);
  fs.readSync(fd, compressedData, 0, poolLen, poolStart);
  fs.closeSync(fd);
  L("[starter] pool read done");

  // Locate the embedded brotli WASM blob in this file
  const sfFd = fs.openSync(vegPath, 'r');
  const wasmLen = "{{NODE_WASM_LEN}}";
  const wasmOff = "{{NODE_WASM_OFF}}";
  L("[starter] wasmOff:", wasmOff, "wasmLen:", wasmLen);
  const wasmBlob = Buffer.alloc(wasmLen);
  fs.readSync(sfFd, wasmBlob, 0, wasmLen, wasmOff);
  fs.closeSync(sfFd);
  L("[starter] wasm blob read done");

  L("[starter] instantiating wasm...");
  const { instance } = await WebAssembly.instantiate(wasmBlob, {});
  L("[starter] wasm instantiated, exports:", Object.keys(instance.exports));
  const { memory, brot_alloc, brot_decompress } = instance.exports;

  L("[starter] decompressing pool of len", compressedData.length, "...");
  const inPtr = brot_alloc(compressedData.length);
  new Uint8Array(memory.buffer, inPtr, compressedData.length).set(compressedData);

  const payloadOff = Number("{{NODE_PAYLOAD_OFF}}");
  const payloadLen = Number("{{NODE_PAYLOAD_LEN}}");
  const uncompressedLen = payloadOff + payloadLen;
  const packed = brot_decompress(inPtr, compressedData.length, uncompressedLen);
  L("[starter] decompress done, packed result:", packed);
  if (packed === 0n) {
    console.error("[mohabbat] brotli decompression failed");
    process.exit(7);
  }

  const outPtr = Number(packed & 0xFFFFFFFFn);
  const outLen = Number(packed >> 32n);
  const pool = new Uint8Array(memory.buffer, outPtr, outLen);

  const washmhostOff = "{{NODE_WASHMHOST_OFF}}";
  const washmhostLen = "{{NODE_WASHMHOST_LEN}}";
  L("[starter] wasmhostOff:", washmhostOff, "wasmhostLen:", washmhostLen);
  const washmhostJs = pool.subarray(washmhostOff, washmhostOff + washmhostLen);

  L("[starter] payloadOff:", payloadOff, "payloadLen:", payloadLen);
  const brainWasm = pool.subarray(payloadOff, payloadOff + payloadLen);
  const kwemuOff = Number("{{NODE_KWEMU_OFF}}");
  const kwemuLen = Number("{{NODE_KWEMU_LEN}}");
  const kwemuWasm = kwemuLen > 0
    ? Buffer.from(pool.subarray(kwemuOff, kwemuOff + kwemuLen))
    : null;
  const ptyLocation = NODE_PTY_ARTIFACTS[`${process.platform}-${process.arch}`];
  const ptyAddonBytes = ptyLocation && ptyLocation[1] > 0
    ? Buffer.from(pool.subarray(ptyLocation[0], ptyLocation[0] + ptyLocation[1]))
    : null;
  let ptyAddon = null;
  try {
    ptyAddon = loadPtyAddon(ptyAddonBytes);
  } catch (error) {
    L("[starter] pty addon load failed:", error);
  }

  const hostCode = new TextDecoder().decode(washmhostJs);
  L("[starter] hostCode starts with:", hostCode.substring(0, 50));
  
  // Reconstruct host module
  // Using dynamic import of data URI to load the ES module
  const base64Code = Buffer.from(hostCode).toString('base64');
  L("[starter] base64Code len:", base64Code.length);
  const mod = await import('data:text/javascript;base64,' + base64Code);
  L("[starter] module imported");
  
  if (!mod.runHost) {
    console.error("[mohabbat] missing runHost in washmhost JS");
    process.exit(8);
  }
  
  await mod.runHost(brainWasm, process.argv.slice(2), ptyAddon, { brotWasm: wasmBlob, kwemuWasm });
}

run().catch(err => {
  console.error(err);
  process.exit(1);
});
